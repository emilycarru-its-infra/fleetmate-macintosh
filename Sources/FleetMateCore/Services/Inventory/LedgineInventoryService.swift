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

    /// The devices a wipe's --location and --model select, strictly:
    ///
    /// - A location or model is a UUID, or exactly one case-insensitive exact
    ///   match on its name (or, for a location, its full path) among every
    ///   row Ledgine's search returns. No match or several select nothing and
    ///   return up to ten candidates; a partial match never selects.
    /// - Ledgine's location filter includes child locations. Only items
    ///   recorded at exactly the matched location are kept; the rest are
    ///   counted as left out.
    /// - Retired, disposed and lost items, and items with no stage, are left
    ///   out and counted.
    /// - Every list is read to the end; an error on any page throws, so a
    ///   partial selection is never returned.
    public func targetSerials(location: String?, model: String?) async throws -> InventoryTargetLookup {
        var query: [URLQueryItem] = []
        var locationId: String?
        var locationPath: String?
        var modelName: String?
        if let location {
            switch try await match(location, in: "locations", names: ["name", "path"]) {
            case .one(let row):
                locationId = LedgineAssetMapping.string(row["id"])
                locationPath = LedgineAssetMapping.string(row["path"]) ?? LedgineAssetMapping.string(row["name"])
            case .none(let candidates):
                return .noLocation(location, candidates: candidates.map(Self.locationLabel))
            case .several(let candidates):
                return .ambiguousLocation(location, candidates: candidates.map(Self.locationLabel))
            }
            guard let locationId else { return .noLocation(location, candidates: []) }
            query.append(URLQueryItem(name: "location", value: locationId))
        }
        if let model {
            switch try await match(model, in: "models", names: ["name"]) {
            case .one(let row):
                guard let id = LedgineAssetMapping.string(row["id"]) else { return .noModel(model, candidates: []) }
                modelName = LedgineAssetMapping.string(row["name"])
                query.append(URLQueryItem(name: "model", value: id))
            case .none(let candidates):
                return .noModel(model, candidates: candidates.map(Self.modelLabel))
            case .several(let candidates):
                return .ambiguousModel(model, candidates: candidates.map(Self.modelLabel))
            }
        }

        let items = try await allPages("items", query: query)
        var targets = InventoryTargets(serials: [], locationPath: locationPath, modelName: modelName)
        for item in items {
            if let locationId {
                let at = LedgineAssetMapping.string((item["location"] as? [String: Any])?["id"])
                guard at?.lowercased() == locationId.lowercased() else {
                    targets.leftOutChildLocations += 1
                    continue
                }
            }
            let status = item["status"] as? [String: Any]
            let group = LedgineAssetMapping.string(status?["group"]) ?? ""
            guard let stage = LedgineAssetMapping.string(status?["stage"]),
                  !Self.endOfLifeStages.contains(stage), !Self.archivedGroups.contains(group) else {
                targets.leftOutRetired += 1
                continue
            }
            guard let serial = LedgineAssetMapping.string(item["serial"]) else {
                targets.skippedWithoutSerial += 1
                continue
            }
            targets.serials.append(serial)
        }
        return .targets(targets)
    }

    /// Stages whose items are never wipe targets.
    static let endOfLifeStages: Set<String> = ["retired", "disposed", "lost"]
    /// Status groups whose items are never wipe targets either: an item put in
    /// storage has an in-stock stage, though it has left service.
    static let archivedGroups: Set<String> = ["Archived", "Storage"]

    private enum Match {
        case one([String: Any])
        case none([[String: Any]])
        case several([[String: Any]])
    }

    /// A UUID read directly, else the one row whose name (or path) equals the
    /// value ignoring case, among every page of the collection's search.
    private func match(_ value: String, in collection: String, names: [String]) async throws -> Match {
        let wanted = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if UUID(uuidString: wanted) != nil {
            guard let row = try await object("\(collection)/\(wanted)") else { return .none([]) }
            return .one(row)
        }
        let rows = try await allPages(collection, query: [URLQueryItem(name: "q", value: wanted)])
        let exact = rows.filter { row in
            names.contains { (LedgineAssetMapping.string(row[$0]) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(wanted) == .orderedSame }
        }
        switch exact.count {
        case 1: return .one(exact[0])
        case 0: return .none(Array(rows.prefix(InventoryTargetLookup.candidateLimit)))
        default: return .several(Array(exact.prefix(InventoryTargetLookup.candidateLimit)))
        }
    }

    private static func locationLabel(_ row: [String: Any]) -> String {
        LedgineAssetMapping.string(row["path"]) ?? LedgineAssetMapping.string(row["name"]) ?? "(unnamed location)"
    }

    private static func modelLabel(_ row: [String: Any]) -> String {
        let name = LedgineAssetMapping.string(row["name"]) ?? "(unnamed model)"
        guard let maker = LedgineAssetMapping.string((row["manufacturer"] as? [String: Any])?["name"]) else { return name }
        return "\(name) (\(maker))"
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
            // A page that is not a list is an error, never an empty page: a
            // short read must not pass for the end of the list.
            guard let page = try JSONSerialization.jsonObject(with: response.data) as? [[String: Any]] else {
                throw InventoryApiError.rejected(body: "\(path) did not return a list")
            }
            rows += page
            offset += page.count
            if page.count < Self.pageSize { break }
            if let total = response.totalCount, offset >= total { break }
        }
        return rows
    }
}
