import Foundation

/// Asset reads and field edits against Ledgine, for the Assets view, the
/// device lookup, the activity feed and the wipe command's inventory query.
///
/// It signs in the way `fleetmate inventory` does on Ledgine: a bearer token
/// for `ledgine_oidc_audience` minted off the operator's own sign-in, or the
/// scoped key when no audience is set. No other secret is involved, and
/// nothing here talks to Snipe-IT.
public final class LedgineInventoryService: InventoryAssetSource, @unchecked Sendable {
    public let backend: InventoryBackend = .ledgine
    public let capabilities: InventoryCapabilities = .ledgine
    /// Ledgine lists at most this many rows a page.
    static let pageSize = 500

    private let transport: InventoryTransport?
    private let setupProblem: String?
    private let webBase: String

    public init(config: FleetMateConfig, transport: InventoryTransport? = nil) {
        webBase = Self.webBase(config)
        if let transport {
            self.transport = transport
            setupProblem = nil
        } else {
            do {
                self.transport = try InventoryApi(config: config, backend: .ledgine)
                setupProblem = nil
            } catch {
                self.transport = nil
                setupProblem = error.localizedDescription
            }
        }
    }

    public var isConfigured: Bool { transport != nil }

    /// Ledgine's web lookup, which opens the item with this number. The web app
    /// is not always served beside the API, so the link needs
    /// `ledgine_web_url`; without it there is no "Open in" button rather than
    /// a guessed address.
    public func webUrl(forAssetId id: Int) -> URL? {
        Self.webUrl(base: webBase, assetId: id)
    }

    public static func webUrl(base: String?, assetId: Int) -> URL? {
        let trimmed = (base ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        return trimmed.isEmpty ? nil : URL(string: "\(trimmed)/lookup?q=\(assetId)")
    }

    private static func webBase(_ config: FleetMateConfig) -> String { config.ledgineWebUrl ?? "" }

    // MARK: Reads

    public func fetchAllAssets() async throws -> [SnipeAsset] {
        LedgineAssetMapping.assets(from: try await allPages("items"))
    }

    /// Items are filtered by class id, so the names are looked up first. A
    /// class can exist in several domains; every one with the name counts.
    /// With no match this throws: a request without the filter would list
    /// every asset Ledgine holds.
    public func fetchInventoryAssets() async throws -> [SnipeAsset] {
        let ids = try await allPages("classes").compactMap { row -> String? in
            guard let name = LedgineAssetMapping.string(row["name"]), InventoryScope.classNames.contains(name) else { return nil }
            return LedgineAssetMapping.string(row["id"])
        }
        guard !ids.isEmpty else {
            throw InventoryApiError.rejected(
                body: "no class is named \(InventoryScope.classNames.sorted().joined(separator: ", "))")
        }
        return LedgineAssetMapping.assets(from: try await allPages("items", query: ids.map {
            URLQueryItem(name: "class", value: $0)
        }))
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
    /// - Only items in a stage of a device in service are kept. Retired,
    ///   disposed and lost items, items with no stage or one FleetMate does
    ///   not know, and stored or archived ones are left out and counted.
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
                  Self.inServiceStages.contains(stage), !Self.archivedGroups.contains(group.lowercased()) else {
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

    /// The only stages whose items a wipe may select. A stage added to Ledgine
    /// later is left out until it is listed here.
    static let inServiceStages: Set<String> = ["ordered", "in_stock", "in_use", "in_repair"]
    /// Status groups whose items are never wipe targets, whatever their stage:
    /// an item in storage can have an in-stock stage though it has left
    /// service. A group is typed by hand, so its case does not matter.
    static let archivedGroups: Set<String> = ["archived", "storage"]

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
        return try await patch(assetId: assetId, body: body)
    }

    private func patch(assetId: Int, body: [String: Any]) async throws -> String? {
        let transport = try ready()
        let current = try await transport.perform("GET", path: "items/\(assetId)", query: [], body: nil, headers: [:])
        guard let etag = current.etag, !etag.isEmpty else {
            return "Ledgine did not return a version for this item, so the change was not sent."
        }
        let data = try JSONSerialization.data(withJSONObject: body)
        do {
            _ = try await transport.perform("PATCH", path: "items/\(assetId)", query: [], body: data,
                                            headers: ["If-Match": etag, "Content-Type": "application/json"])
        } catch { return Self.reason(error) }
        return nil
    }

    /// Ledgine's own sentence for a refusal, without the JSON it came in.
    static func reason(_ error: Error) -> String {
        guard case InventoryApiError.http(_, let body) = error,
              let answer = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] else {
            return error.localizedDescription
        }
        if let detail = LedgineAssetMapping.string(answer["detail"]) { return detail }
        let problems = (answer["detail"] as? [[String: Any]] ?? []).compactMap { LedgineAssetMapping.string($0["msg"]) }
        return problems.isEmpty ? error.localizedDescription : problems.joined(separator: "; ")
    }

    /// The statuses of the item's own domain: another domain's cannot be set on it.
    public func statuses(forAssetId id: Int) async throws -> [InventoryStatus] {
        guard let item = try await object("items/\(id)"),
              let domain = LedgineAssetMapping.string(item["domain_id"]) else { return [] }
        return try await list("statuses", query: [URLQueryItem(name: "domain", value: domain)]).compactMap { row in
            guard let id = LedgineAssetMapping.string(row["id"]) else { return nil }
            return InventoryStatus(id: id, name: LedgineAssetMapping.string(row["name"]) ?? "Unknown")
        }
    }

    public func changeStatus(assetId: Int, statusId: String) async throws -> String? {
        try await patch(assetId: assetId, body: ["status_id": statusId])
    }

    /// The select fields of the item's class, and the domain's own lists for
    /// usage, catalog and area.
    public func fieldOptions(forAssetId id: Int) async throws -> [String: [String]] {
        guard let item = try await object("items/\(id)") else { return [:] }
        var options: [String: [String]] = [:]
        if let classId = LedgineAssetMapping.string(item["class_id"]), let itemClass = try await object("classes/\(classId)") {
            options = LedgineAssetMapping.fieldOptions(classFields: itemClass["fields"])
        }
        if let domainId = LedgineAssetMapping.string(item["domain_id"]), let domain = try await object("domains/\(domainId)") {
            options.merge(LedgineAssetMapping.fieldOptions(domainConfig: domain["config"])) { _, list in list }
        }
        return options
    }

    public func searchPeople(_ query: String) async throws -> [InventoryPerson] {
        let rows = try await list("people", query: [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "active", value: "true"),
            URLQueryItem(name: "limit", value: String(Self.pageSize)),
        ])
        return rows.compactMap { row in
            guard let id = LedgineAssetMapping.string(row["id"]), let name = LedgineAssetMapping.string(row["name"]) else { return nil }
            return InventoryPerson(id: id, name: name,
                                   username: LedgineAssetMapping.string(row["username"]) ?? LedgineAssetMapping.string(row["email"]),
                                   department: LedgineAssetMapping.string(row["department"]))
        }
    }

    /// The item is read first: Ledgine checks in only an item with an open
    /// loan, and the list may be older than the last checkout.
    public func reallocate(asset: SnipeAsset, to person: InventoryPerson, note: String) async throws -> String? {
        guard let item = try await object("items/\(asset.id)") else { return "Ledgine no longer has this item." }
        let transport = try ready()
        func send(_ step: String, _ body: [String: Any]) async throws {
            _ = try await transport.perform("POST", path: "items/\(asset.id)/\(step)", query: [],
                                            body: try JSONSerialization.data(withJSONObject: body),
                                            headers: ["Content-Type": "application/json"])
        }
        if item["open_loan"] is [String: Any] {
            do { try await send("checkin", ["note": note]) } catch {
                return "Check-in failed: \(Self.reason(error))"
            }
        }
        do { try await send("checkout", ["person_id": person.id, "note": note]) } catch {
            return "Checkout failed: \(Self.reason(error))"
        }
        return nil
    }

    // MARK: Plumbing

    private func ready() throws -> InventoryTransport {
        guard let transport else {
            throw InventoryApiError.notConfigured(.ledgine, setupProblem ?? "set ledgine_url and ledgine_oidc_audience.")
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
