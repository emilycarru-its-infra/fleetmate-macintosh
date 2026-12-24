import Foundation

// MARK: - Ledgine Asset (Unified)

/// A Ledgine item conforming to UnifiedAsset. It carries the item mapped into
/// the Snipe-IT shape (`LedgineAssetMapping`), as SnipeUnifiedAsset carries
/// its Snipe-IT row, so either provider's rows render the same way.
public struct LedgineUnifiedAsset: UnifiedAsset, Sendable {
    public let id: String
    public let provider: String = "ledgine"
    public let assetTag: String?
    public let serial: String?
    public let name: String
    public let model: String?
    public let manufacturer: String?
    public let category: String?
    public let status: String?
    public let assignedTo: String?
    public let location: String?
    public let purchaseDate: Date?
    public let warrantyExpires: Date?
    public let lastCheckIn: Date?
    /// Nil: FleetMate does not know where Ledgine's web app is served.
    public let externalUrl: String? = nil

    /// The item as the Snipe-IT views render it; `id` is the item's number.
    public let rawAsset: SnipeAsset

    public init(from asset: SnipeAsset) {
        id = String(asset.id)
        assetTag = asset.assetTag
        serial = asset.serial
        name = asset.name ?? asset.assetTag ?? "Unknown"
        model = asset.model?.name
        manufacturer = asset.manufacturer?.name
        category = asset.category?.name
        status = asset.statusLabel?.name
        assignedTo = asset.assignedTo?.name ?? asset.assignedTo?.username
        location = asset.location?.name ?? asset.rtdLocation?.name
        purchaseDate = asset.purchaseDate?.parsed
        warrantyExpires = asset.warrantyExpires?.parsed
        lastCheckIn = asset.lastAuditDate?.parsed
        rawAsset = asset
    }
}

// MARK: - Ledgine Asset Provider

/// Ledgine asset provider implementing AssetProvider, over the same
/// `LedgineInventoryService` the app and CLI use.
public actor LedgineAssetProvider: AssetProvider {
    public typealias AssetType = LedgineUnifiedAsset

    private let service: LedgineInventoryService

    public nonisolated let providerId: String = "ledgine"
    public nonisolated let providerName: String = "Ledgine"

    public var isEnabled: Bool { service.isConfigured }

    public init(config: FleetMateConfig, transport: InventoryTransport? = nil) {
        service = LedgineInventoryService(config: config, transport: transport)
    }

    public func authenticate() async throws -> Bool {
        do {
            _ = try await service.signedInPerson()
            return true
        } catch {
            throw ProviderError.unauthorized
        }
    }

    public func listAssets(filter: AssetFilter?) async throws -> [LedgineUnifiedAsset] {
        var rows: [LedgineUnifiedAsset]
        if let search = filter?.searchText, !search.isEmpty {
            rows = try await service.searchAssets(search, limit: filter?.limit ?? LedgineInventoryService.pageSize)
                .map(LedgineUnifiedAsset.init(from:))
        } else {
            rows = try await service.fetchAllAssets().map(LedgineUnifiedAsset.init(from:))
        }
        if filter?.includeArchived != true {
            rows = rows.filter { $0.rawAsset.statusLabel?.statusMeta != "archived" }
        }
        if let category = filter?.category {
            rows = rows.filter { $0.category?.lowercased() == category.lowercased() }
        }
        if let status = filter?.status {
            rows = rows.filter { $0.status?.lowercased() == status.lowercased() }
        }
        if let location = filter?.location {
            rows = rows.filter { $0.location?.lowercased() == location.lowercased() }
        }
        if let assignedTo = filter?.assignedTo {
            rows = rows.filter { $0.assignedTo?.lowercased().contains(assignedTo.lowercased()) ?? false }
        }
        if let limit = filter?.limit, rows.count > limit { rows = Array(rows.prefix(limit)) }
        return rows
    }

    public func getAsset(assetId: String) async throws -> LedgineUnifiedAsset? {
        guard let number = Int(assetId) else {
            throw ProviderError.invalidRequest("Invalid asset number: \(assetId)")
        }
        return try await service.fetchAsset(id: number).map(LedgineUnifiedAsset.init(from:))
    }

    public func searchAssets(query: String, limit: Int) async throws -> [LedgineUnifiedAsset] {
        try await service.searchAssets(query, limit: limit).map(LedgineUnifiedAsset.init(from:))
    }

    public func getAssetBySerial(serialNumber: String) async throws -> LedgineUnifiedAsset? {
        try await service.fetchAsset(serial: serialNumber).map(LedgineUnifiedAsset.init(from:))
    }

    public func getAssetByTag(assetTag: String) async throws -> LedgineUnifiedAsset? {
        try await service.fetchAsset(tag: assetTag).map(LedgineUnifiedAsset.init(from:))
    }

    public func listLocations() async throws -> [AssetLocation] {
        try await service.records("locations").compactMap { row in
            guard let id = LedgineAssetMapping.string(row["id"]) else { return nil }
            let address = ["address_line1", "address_line2", "city", "region", "postal_code"]
                .compactMap { LedgineAssetMapping.string(row[$0]) }
                .joined(separator: ", ")
            return AssetLocation(id: id, name: LedgineAssetMapping.string(row["name"]) ?? "Unknown",
                                 address: address.isEmpty ? nil : address)
        }
    }

    public func listCategories() async throws -> [AssetCategory] {
        try await service.records("classes").compactMap { row in
            guard let id = LedgineAssetMapping.string(row["id"]) else { return nil }
            return AssetCategory(id: id, name: LedgineAssetMapping.string(row["name"]) ?? "Unknown",
                                 type: LedgineAssetMapping.string(row["key"]))
        }
    }

    public func listStatuses() async throws -> [AssetStatus] {
        try await service.records("statuses").compactMap { row in
            guard let id = LedgineAssetMapping.string(row["id"]) else { return nil }
            let type: AssetStatus.StatusType
            switch LedgineAssetMapping.statusMeta(forStage: LedgineAssetMapping.string(row["stage"])) {
            case "deployed": type = .deployed
            case "pending": type = .pending
            case "undeployable": type = .undeployable
            case "archived": type = .archived
            default: type = .deployable
            }
            return AssetStatus(id: id, name: LedgineAssetMapping.string(row["name"]) ?? "Unknown", type: type)
        }
    }
}

// MARK: - Selection

public enum InventoryAssetProviders {
    /// The asset provider for the selected inventory backend: Snipe-IT by
    /// default, Ledgine when `inventory_backend` is ledgine or cellarum.
    public static func make(config: FleetMateConfig, ledgineTransport: InventoryTransport? = nil) -> AnyAssetProvider {
        switch config.selectedInventoryBackend {
        case .snipe: return AnyAssetProvider(SnipeAssetProvider(config: config))
        case .cellarum: return AnyAssetProvider(LedgineAssetProvider(config: config, transport: ledgineTransport))
        }
    }
}

// MARK: - Lookup

public enum InventoryAssetLookup {
    /// A device by serial, then asset tag, then the first search hit: the
    /// order `fleetmate device` has always tried.
    public static func find(_ query: String, in source: InventoryAssetSource) async throws -> SnipeAsset? {
        if let asset = try await source.fetchAsset(serial: query) { return asset }
        if let asset = try await source.fetchAsset(tag: query) { return asset }
        return try await source.searchAssets(query, limit: 500).first
    }
}
