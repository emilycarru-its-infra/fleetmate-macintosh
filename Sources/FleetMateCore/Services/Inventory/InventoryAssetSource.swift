import Foundation

/// What a backend can do from the Assets view beyond reading. Snipe-IT does
/// all of it; Ledgine does what it has an equivalent for, and the view shows
/// the rest as unavailable rather than guessing.
public struct InventoryCapabilities: Sendable, Equatable {
    /// Edit one field from the detail sidebar.
    public var editFields: Bool
    /// Change the status from the detail sidebar's status picker.
    public var changeStatus: Bool
    /// Check the asset in and out to another person (Re-Allocate).
    public var reallocate: Bool
    /// Dropdown choices for list fields, from the backend's field definitions.
    public var fieldOptions: Bool
    /// Browser cookie sign-in, Snipe-IT's fallback when no audience is set.
    public var browserSignIn: Bool

    public static let snipe = InventoryCapabilities(
        editFields: true, changeStatus: true, reallocate: true, fieldOptions: true, browserSignIn: true)
    public static let ledgine = InventoryCapabilities(
        editFields: true, changeStatus: false, reallocate: false, fieldOptions: false, browserSignIn: false)
}

/// The devices an inventory query (wipe's --location and --model) selected.
public struct InventoryTargets: Equatable, Sendable {
    public var serials: [String]
    /// Selected assets with no serial recorded, which cannot be targeted.
    public var skippedWithoutSerial: Int
    /// Retired, stored, disposed or lost items (or items with no stage), left out.
    public var leftOutRetired: Int
    /// Items in child locations of the matched one, left out: Ledgine targets
    /// only devices recorded at exactly the matched location.
    public var leftOutChildLocations: Int
    /// The matched location's full path, when a location was given.
    public var locationPath: String?
    /// The matched model's name, when a model was given.
    public var modelName: String?

    public init(serials: [String], skippedWithoutSerial: Int = 0, leftOutRetired: Int = 0,
                leftOutChildLocations: Int = 0, locationPath: String? = nil, modelName: String? = nil) {
        self.serials = serials
        self.skippedWithoutSerial = skippedWithoutSerial
        self.leftOutRetired = leftOutRetired
        self.leftOutChildLocations = leftOutChildLocations
        self.locationPath = locationPath
        self.modelName = modelName
    }
}

/// What an inventory query resolved to. A location or model selects only on
/// one exact match; otherwise nothing is selected and up to ten candidates
/// are returned to show. (Snipe-IT keeps its own matching and returns no
/// candidates.)
public enum InventoryTargetLookup: Equatable, Sendable {
    case targets(InventoryTargets)
    case noLocation(String, candidates: [String])
    case ambiguousLocation(String, candidates: [String])
    case noModel(String, candidates: [String])
    case ambiguousModel(String, candidates: [String])

    /// The most candidates a failed lookup lists.
    public static let candidateLimit = 10

    /// A lookup that selected nothing: what to print, the candidates to list
    /// under it, and whether the whole wipe stops.
    public struct Failure: Equatable, Sendable {
        public let message: String
        public let candidates: [String]
        /// On Ledgine a failed lookup stops the wipe even when serials or a
        /// file were given too, so no partial selection goes ahead. Snipe-IT
        /// keeps its long-standing behaviour of carrying on with the rest.
        public let stopsWipe: Bool
    }

    /// Nil when the lookup selected devices. Snipe-IT's wording is unchanged.
    public func failure(backend: InventoryBackend) -> Failure? {
        let name = backend.displayName
        let strict = backend != .snipe
        switch self {
        case .targets:
            return nil
        case .noLocation(let value, let candidates):
            let message = strict
                ? "No \(name) location exactly matches '\(value)'; nothing was selected." + (candidates.isEmpty ? "" : " Closest:")
                : "No \(name) location matches '\(value)'"
            return Failure(message: message, candidates: candidates, stopsWipe: strict)
        case .ambiguousLocation(let value, let candidates):
            return Failure(message: "'\(value)' matches more than one \(name) location; nothing was selected. Give the full path or the id:",
                           candidates: candidates, stopsWipe: strict)
        case .noModel(let value, let candidates):
            let message = strict
                ? "No \(name) model exactly matches '\(value)'; nothing was selected." + (candidates.isEmpty ? "" : " Closest:")
                : "No \(name) model matches '\(value)'"
            return Failure(message: message, candidates: candidates, stopsWipe: strict)
        case .ambiguousModel(let value, let candidates):
            return Failure(message: "'\(value)' matches more than one \(name) model; nothing was selected. Give the id:",
                           candidates: candidates, stopsWipe: strict)
        }
    }
}

/// Asset reads and the few writes the app, the device lookup and the wipe
/// command make, on whichever inventory backend is selected. Rows come back in
/// the Snipe-IT shape the views already render; Ledgine's are mapped into it
/// (`LedgineAssetMapping`), with the item's number as the asset id.
public protocol InventoryAssetSource: AnyObject {
    var backend: InventoryBackend { get }
    var isConfigured: Bool { get }
    var capabilities: InventoryCapabilities { get }
    /// The asset's page in the backend's own web app, when it has one.
    func webUrl(forAssetId id: Int) -> URL?

    func fetchAllAssets() async throws -> [SnipeAsset]
    func fetchAsset(id: Int) async throws -> SnipeAsset?
    func fetchAsset(tag: String) async throws -> SnipeAsset?
    func fetchAsset(serial: String) async throws -> SnipeAsset?
    func searchAssets(_ query: String, limit: Int) async throws -> [SnipeAsset]
    func fetchHistory(assetId: Int) async throws -> [SnipeHistoryEntry]
    func fetchActivity(limit: Int) async throws -> [SnipeActivityLog]
    /// Serials of the assets at a location and/or of a model, each given as
    /// a name (exact match preferred, else the first partial) or an id.
    func targetSerials(location: String?, model: String?) async throws -> InventoryTargetLookup
    /// Write one field; returns an error message, or nil when it was saved.
    func updateField(assetId: Int, field: String, value: String) async throws -> String?
}

public enum InventoryAssetSources {
    /// The source for the selected backend. `snipe` is handed back when Snipe-IT
    /// is selected, so the app keeps one Snipe-IT client (and its SSO cookies);
    /// with Ledgine selected it is never used.
    public static func make(config: FleetMateConfig, snipe: SnipeService? = nil,
                            ledgineTransport: InventoryTransport? = nil) -> InventoryAssetSource {
        switch config.selectedInventoryBackend {
        case .snipe:
            return snipe ?? SnipeService(config: config)
        case .cellarum:
            return LedgineInventoryService(config: config, transport: ledgineTransport)
        }
    }
}

// MARK: - Snipe-IT

extension SnipeService: InventoryAssetSource {
    public var backend: InventoryBackend { .snipe }
    public var capabilities: InventoryCapabilities { .snipe }

    public func webUrl(forAssetId id: Int) -> URL? {
        baseUrl.isEmpty ? nil : URL(string: "\(baseUrl)/hardware/\(id)")
    }

    public func fetchAllAssets() async throws -> [SnipeAsset] { try await getAllAssets() }
    public func fetchAsset(id: Int) async throws -> SnipeAsset? { try await getAsset(id: id) }
    public func fetchAsset(tag: String) async throws -> SnipeAsset? { try await getAssetByTag(tag) }
    public func fetchAsset(serial: String) async throws -> SnipeAsset? { try await getAssetBySerial(serial) }
    public func searchAssets(_ query: String, limit: Int) async throws -> [SnipeAsset] {
        try await getAssets(search: query, limit: limit)
    }
    public func fetchHistory(assetId: Int) async throws -> [SnipeHistoryEntry] {
        try await getAssetHistory(assetId: assetId)
    }
    public func fetchActivity(limit: Int) async throws -> [SnipeActivityLog] {
        try await getActivityLog(limit: limit)
    }

    public func targetSerials(location: String?, model: String?) async throws -> InventoryTargetLookup {
        var locationId: Int?
        if let location {
            if let id = Int(location) { locationId = id } else {
                let matches = try await getLocations().filter { ($0.name ?? "").localizedCaseInsensitiveContains(location) }
                locationId = (matches.first { $0.name?.caseInsensitiveCompare(location) == .orderedSame } ?? matches.first)?.id
            }
            guard locationId != nil else { return .noLocation(location, candidates: []) }
        }
        var modelId: Int?
        if let model {
            if let id = Int(model) { modelId = id } else {
                let matches = try await getModels().filter { ($0.name ?? "").localizedCaseInsensitiveContains(model) }
                modelId = (matches.first { $0.name?.caseInsensitiveCompare(model) == .orderedSame } ?? matches.first)?.id
            }
            guard modelId != nil else { return .noModel(model, candidates: []) }
        }
        let assets = try await getAssets(locationId: locationId, modelId: modelId)
        let serials = assets.compactMap { asset -> String? in
            let serial = (asset.serial ?? "").trimmingCharacters(in: .whitespaces)
            return serial.isEmpty ? nil : asset.serial
        }
        return .targets(InventoryTargets(serials: serials, skippedWithoutSerial: assets.count - serials.count))
    }

    public func updateField(assetId: Int, field: String, value: String) async throws -> String? {
        let response = try await patchAssetField(assetId: assetId, apiField: field, value: value)
        return response.status == "error" ? (response.messages ?? "Update failed") : nil
    }
}
