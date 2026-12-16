import Foundation

/// Asset reads and field edits against Ledgine, for the Assets view, the
/// device lookup, the activity feed and the wipe command's inventory query.
///
/// It signs in the way `fleetmate inventory` does on Ledgine: a bearer token
/// for `cellarum_oidc_audience` minted off the operator's own sign-in, or the
/// scoped key when no audience is set. No other secret is involved, and
/// nothing here talks to Snipe-IT.
public final class LedgineInventoryService: InventoryAssetSource, @unchecked Sendable {
    public let backend: InventoryBackend = .cellarum
    public let capabilities: InventoryCapabilities = .ledgine
    /// Ledgine lists at most this many rows a page.
    static let pageSize = 500

    private let transport: InventoryTransport?
    private let setupProblem: String?

    public init(config: FleetMateConfig, transport: InventoryTransport? = nil) {
        if let transport {
            self.transport = transport
            setupProblem = nil
        } else {
            do {
                self.transport = try InventoryApi(config: config, backend: .cellarum)
                setupProblem = nil
            } catch {
                self.transport = nil
                setupProblem = error.localizedDescription
            }
        }
    }

    public var isConfigured: Bool { transport != nil }

    /// No link: FleetMate knows Ledgine's API root, not where its web app is
    /// served, so it offers no "Open in" button rather than guess one.
    public func webUrl(forAssetId id: Int) -> URL? { nil }

    // MARK: Reads

    public func fetchAllAssets() async throws -> [SnipeAsset] {
        LedgineAssetMapping.assets(from: try await allPages("items"))
    }

    public func fetchAsset(id: Int) async throws -> SnipeAsset? {
        guard let item = try await object("items/\(id)") else { return nil }
        return LedgineAssetMapping.asset(from: item)
    }

    public func fetchAsset(tag: String) async throws -> SnipeAsset? {
        try await lookup([URLQueryItem(name: "tag", value: tag)])
    }

    public func fetchAsset(serial: String) async throws -> SnipeAsset? {
        try await lookup([URLQueryItem(name: "serial", value: serial)])
    }

    public func searchAssets(_ query: String, limit: Int) async throws -> [SnipeAsset] {
        let rows = try await list("items", query: [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: String(min(max(limit, 1), Self.pageSize))),
        ])
        return LedgineAssetMapping.assets(from: rows)
    }

    public func fetchHistory(assetId: Int) async throws -> [SnipeHistoryEntry] {
        let rows = try await list("items/\(assetId)/events", query: [URLQueryItem(name: "limit", value: String(Self.pageSize))])
        return rows.compactMap(LedgineAssetMapping.historyEntry(from:))
    }

    public func fetchActivity(limit: Int) async throws -> [SnipeActivityLog] {
        let rows = try await list("events", query: [
            URLQueryItem(name: "subject_type", value: "item"),
            URLQueryItem(name: "limit", value: String(min(max(limit, 1), Self.pageSize))),
        ])
        return rows.compactMap(LedgineAssetMapping.activity(from:))
    }

    public func targetSerials(location: String?, model: String?) async throws -> InventoryTargetLookup {
        var query: [URLQueryItem] = []
        if let location {
            guard let id = try await resolve(location, in: "locations", names: ["name", "path"]) else {
                return .noLocation(location)
            }
            query.append(URLQueryItem(name: "location", value: id))
        }
        if let model {
            guard let id = try await resolve(model, in: "models", names: ["name"]) else {
                return .noModel(model)
            }
            query.append(URLQueryItem(name: "model", value: id))
        }
        let items = try await allPages("items", query: query)
        var serials: [String] = []
        for item in items {
            guard let serial = LedgineAssetMapping.string(item["serial"]) else { continue }
            serials.append(serial)
        }
        return .serials(serials, skippedWithoutSerial: items.count - serials.count)
    }

    // MARK: Writes

    /// PATCH one field. Ledgine takes a change only with the item's current
    /// entity tag, so the item is read first and its ETag sent as If-Match.
    public func updateField(assetId: Int, field: String, value: String) async throws -> String? {
        guard let body = LedgineAssetMapping.patchBody(field: field, value: value) else {
            return "This field cannot be edited from FleetMate on Ledgine."
        }
        let transport = try ready()
        let current = try await transport.perform("GET", path: "items/\(assetId)", query: [], body: nil, headers: [:])
        guard let etag = current.etag, !etag.isEmpty else {
            return "Ledgine did not return a version for this item, so the change was not sent."
        }
        let data = try JSONSerialization.data(withJSONObject: body)
        _ = try await transport.perform("PATCH", path: "items/\(assetId)", query: [], body: data,
                                        headers: ["If-Match": etag, "Content-Type": "application/json"])
        return nil
    }

    // MARK: Plumbing

    private func ready() throws -> InventoryTransport {
        guard let transport else {
            throw InventoryApiError.notConfigured(.cellarum, setupProblem ?? "set cellarum_url and cellarum_oidc_audience.")
        }
        return transport
    }

    /// A location or model id: the value itself when it is a UUID, else the
    /// row whose name matches exactly (ignoring case), else the first row the
    /// search returned.
    private func resolve(_ value: String, in collection: String, names: [String]) async throws -> String? {
        if UUID(uuidString: value) != nil { return value }
        let rows = try await list(collection, query: [
            URLQueryItem(name: "q", value: value),
            URLQueryItem(name: "limit", value: String(Self.pageSize)),
        ])
        let exact = rows.first { row in
            names.contains { (LedgineAssetMapping.string(row[$0]) ?? "").caseInsensitiveCompare(value) == .orderedSame }
        }
        return LedgineAssetMapping.string((exact ?? rows.first)?["id"])
    }

    private func lookup(_ query: [URLQueryItem]) async throws -> SnipeAsset? {
        guard let item = try await object("items/lookup", query: query) else { return nil }
        return LedgineAssetMapping.asset(from: item)
    }

    /// One object, or nil on 404.
    private func object(_ path: String, query: [URLQueryItem] = []) async throws -> [String: Any]? {
        do {
            let response = try await ready().perform("GET", path: path, query: query, body: nil, headers: [:])
            return try JSONSerialization.jsonObject(with: response.data) as? [String: Any]
        } catch InventoryApiError.http(let status, _) where status == 404 {
            return nil
        }
    }

    /// Who the operator is to Ledgine: the sign-in and status probe.
    public func signedInPerson() async throws -> String? {
        guard let me = try await object("me") else { return nil }
        let person = me["person"] as? [String: Any]
        return LedgineAssetMapping.string(person?["name"]) ?? LedgineAssetMapping.string(person?["email"])
    }

    /// Counts for `fleetmate status`: every item, those in use, in stock and
    /// retired (Ledgine's stages behind Snipe-IT's deployed, ready and
    /// archived), and the locations.
    public struct StatusCounts: Sendable, Equatable {
        public let total: Int
        public let inUse: Int
        public let inStock: Int
        public let retired: Int
        public let locations: Int
    }

    public func statusCounts() async throws -> StatusCounts {
        func count(_ path: String, _ query: [URLQueryItem] = []) async throws -> Int {
            let response = try await ready().perform("GET", path: path, query: query + [URLQueryItem(name: "limit", value: "1")],
                                                     body: nil, headers: [:])
            if let total = response.totalCount { return total }
            return try await allPages(path, query: query).count
        }
        let stage = { (value: String) in URLQueryItem(name: "stage", value: value) }
        return StatusCounts(
            total: try await count("items"),
            inUse: try await count("items", [stage("in_use")]),
            inStock: try await count("items", [stage("in_stock")]),
            retired: try await count("items", [stage("retired"), stage("disposed"), stage("lost")]),
            locations: try await count("locations"))
    }

    /// One page of a list, for the asset provider's reference lists.
    func records(_ path: String, query: [URLQueryItem] = []) async throws -> [[String: Any]] {
        try await list(path, query: query + [URLQueryItem(name: "limit", value: String(Self.pageSize))])
    }

    private func list(_ path: String, query: [URLQueryItem]) async throws -> [[String: Any]] {
        let response = try await ready().perform("GET", path: path, query: query, body: nil, headers: [:])
        return (try JSONSerialization.jsonObject(with: response.data) as? [[String: Any]]) ?? []
    }

    /// Every row of a list, a page at a time, until a short page or the
    /// reported total.
    private func allPages(_ path: String, query: [URLQueryItem] = []) async throws -> [[String: Any]] {
        var rows: [[String: Any]] = []
        var offset = 0
        while true {
            let response = try await ready().perform("GET", path: path, query: query + [
                URLQueryItem(name: "limit", value: String(Self.pageSize)),
                URLQueryItem(name: "offset", value: String(offset)),
            ], body: nil, headers: [:])
            let page = (try JSONSerialization.jsonObject(with: response.data) as? [[String: Any]]) ?? []
            rows += page
            offset += page.count
            if page.count < Self.pageSize { break }
            if let total = response.totalCount, offset >= total { break }
        }
        return rows
    }
}
