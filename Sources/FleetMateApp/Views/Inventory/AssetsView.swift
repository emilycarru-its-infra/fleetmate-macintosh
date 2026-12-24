import SwiftUI
import FleetMateCore
import AgentsMate

enum AssetSortField: String, CaseIterable {
    // Declaration order is column order, matching FleetMate for Windows.
    case assetTag = "Asset Tag"
    case name = "Name"
    case serial = "Serial"
    case model = "Model"
    case status = "Status"
    case assignedTo = "Assigned To"
    case category = "Category"
    case platform = "Platform"
    case manufacturer = "Manufacturer"
    case usage = "Usage"
    case catalog = "Catalog"
    case area = "Area"
    case location = "Location"
    case lastActivity = "Last Activity"

    /// Date-backed columns sort newest-first by default and compare on their
    /// raw timestamp rather than as display text.
    var isDate: Bool { self == .lastActivity }
}

// MARK: - Asset Filter Categories

enum AssetFilterCategory: String, FilterCategoryProtocol {
    /// The asset's own status name ("Ready to Deploy", "In Repair").
    case status = "Status"
    /// The status type several names share (Deployable, Deployed, Pending,
    /// Archived); what the Asset Status widget counts and its wedges select.
    case statusType = "Status Type"
    case category = "Category"
    case platform = "Platform"
    case manufacturer = "Manufacturer"
    case model = "Model"
    case usage = "Usage"
    case catalog = "Catalog"
    case area = "Area"
    case location = "Location"
    var id: String { rawValue }
}

extension SnipeAsset {
    /// The Status filter's value: the asset's own status name.
    var statusNameFilterValue: String? {
        WidgetFilterMatch.assetStatusNameFilterValue(statusLabel?.name)
    }

    /// The Status Type filter's value: the asset's status type, as the Asset
    /// Status widget counts it, capitalised for the filter list.
    var statusTypeLabel: String {
        WidgetFilterMatch.assetStatusTypeFilterValue(meta: statusLabel?.statusMeta, name: statusLabel?.name)
    }
}

extension FilterState where Category == AssetFilterCategory {
    func buildFromAssets(_ assets: [SnipeAsset]) {
        func extract(_ keyPath: (SnipeAsset) -> String?) -> [String] {
            Array(Set(assets.compactMap(keyPath).filter { !$0.isEmpty })).sorted()
        }
        availableValues[.status] = extract { $0.statusNameFilterValue }
        availableValues[.statusType] = extract { $0.statusTypeLabel }
        availableValues[.category] = extract { $0.category?.name }
        availableValues[.platform] = extract { $0.customFieldByName("Platform")?.value }
        availableValues[.manufacturer] = extract { $0.manufacturer?.name }
        availableValues[.model] = extract { $0.model?.name }
        availableValues[.usage] = extract { $0.usage }
        availableValues[.catalog] = extract { $0.customFieldByName("Catalog")?.value }
        availableValues[.area] = extract { $0.area }
        availableValues[.location] = extract { $0.location?.name }
    }

    func matches(_ asset: SnipeAsset) -> Bool {
        for (category, selected) in selectedValues where !selected.isEmpty {
            let value: String?
            switch category {
            case .status:       value = asset.statusNameFilterValue
            case .statusType:   value = asset.statusTypeLabel
            case .category:     value = asset.category?.name
            case .platform:     value = asset.customFieldByName("Platform")?.value
            case .manufacturer: value = asset.manufacturer?.name
            case .model:        value = asset.model?.name
            case .usage:        value = asset.usage
            case .catalog:      value = asset.customFieldByName("Catalog")?.value
            case .area:         value = asset.area
            case .location:     value = asset.location?.name
            }
            if let v = value, !selected.contains(v) { return false }
            if value == nil { return false }
        }
        return true
    }
}

struct AssetsView: View {
    @EnvironmentObject var appState: AppState
    @State private var isLoading = false
    @State private var searchText = ""
    @State private var sortField: AssetSortField = .lastActivity
    @State private var sortAscending = false
    @State private var selectedAsset: SnipeAsset?
    @State private var selectedAssetIds: Set<Int> = []
    @State private var lastClickedIndex: Int?
    @State private var showReAllocateSheet = false
    /// Row to bring into view after a deep link selects it.
    @State private var scrollTarget: Int?
    /// When a deep link last opened an asset. The click that chose a search
    /// hit can land on the table that replaces the results panel; a row tap
    /// this soon after is that same click, not a new choice.
    @State private var linkOpenedAt: Date = .distantPast

    // Column state
    @State private var columnWidths: [AssetSortField: CGFloat] = [
        .assetTag: 120, .serial: 110, .name: 160, .status: 110, .assignedTo: 150,
        .category: 110, .platform: 100, .manufacturer: 120, .model: 120,
        .usage: 100, .catalog: 100, .area: 100, .location: 120,
        .lastActivity: 140
    ]
    /// Columns the person has hidden, kept across launches as raw names.
    @AppStorage("inventory.hiddenColumns") private var hiddenColumnsRaw = ""
    private var visibleColumns: Set<AssetSortField> {
        get {
            let hidden = Set(hiddenColumnsRaw.split(separator: ",").map(String.init))
            return Set(AssetSortField.allCases.filter { !hidden.contains($0.rawValue) })
        }
        nonmutating set {
            hiddenColumnsRaw = AssetSortField.allCases
                .filter { !newValue.contains($0) }
                .map(\.rawValue)
                .joined(separator: ",")
        }
    }
    @State private var showColumnPicker = false

    // New filter system
    @State private var filters = FilterState<AssetFilterCategory>()
    @State private var showFilters = false

    // Use cached assets from appState
    var assets: [SnipeAsset] { appState.cachedAssets }

    // MARK: - Filtered + Sorted Assets

    var filteredAssets: [SnipeAsset] {
        var result = assets

        // Apply filter panel selections
        if filters.hasActiveFilters {
            result = result.filter { filters.matches($0) }
        }

        // Text search
        if !searchText.isEmpty {
            result = result.filter {
                ($0.name?.localizedCaseInsensitiveContains(searchText) ?? false) ||
                ($0.assetTag?.localizedCaseInsensitiveContains(searchText) ?? false) ||
                ($0.serial?.localizedCaseInsensitiveContains(searchText) ?? false)
            }
        }

        return result.sorted { a, b in
            // Snipe-IT timestamps are "yyyy-MM-dd HH:mm:ss", so the raw string
            // orders the same way the instant does — no parsing needed. Assets
            // with no timestamp sort last in either direction.
            if sortField.isDate {
                let aVal = a.lastActivityDate?.value
                let bVal = b.lastActivityDate?.value
                guard let aVal else { return false }
                guard let bVal else { return true }
                return sortAscending ? aVal < bVal : aVal > bVal
            }

            let aVal: String
            let bVal: String
            switch sortField {
            case .assetTag: aVal = a.assetTag ?? ""; bVal = b.assetTag ?? ""
            case .serial: aVal = a.serial ?? ""; bVal = b.serial ?? ""
            case .name: aVal = a.name ?? ""; bVal = b.name ?? ""
            case .status: aVal = a.statusLabel?.name ?? ""; bVal = b.statusLabel?.name ?? ""
            case .assignedTo: aVal = a.assignedTo?.name ?? ""; bVal = b.assignedTo?.name ?? ""
            case .category: aVal = a.category?.name ?? ""; bVal = b.category?.name ?? ""
            case .platform: aVal = a.customFieldByName("Platform")?.value ?? ""; bVal = b.customFieldByName("Platform")?.value ?? ""
            case .manufacturer: aVal = a.manufacturer?.name ?? ""; bVal = b.manufacturer?.name ?? ""
            case .model: aVal = a.model?.name ?? ""; bVal = b.model?.name ?? ""
            case .usage: aVal = a.usage ?? ""; bVal = b.usage ?? ""
            case .catalog: aVal = a.customFieldByName("Catalog")?.value ?? ""; bVal = b.customFieldByName("Catalog")?.value ?? ""
            case .area: aVal = a.area ?? ""; bVal = b.area ?? ""
            case .location: aVal = a.location?.name ?? ""; bVal = b.location?.name ?? ""
            case .lastActivity: aVal = ""; bVal = ""
            }
            return sortAscending ? aVal.localizedCompare(bVal) == .orderedAscending : aVal.localizedCompare(bVal) == .orderedDescending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if appState.config.isInventoryConfigured { InventoryWidgetsSection(metrics: appState.widgetMetrics) }
            // Content
            if !appState.config.isInventoryConfigured {
                VStack {
                    ContentUnavailableView(
                        "Not Configured",
                        systemImage: "gear.badge.xmark",
                        description: Text(appState.config.usesSnipeInventory
                            ? "Snipe-IT is not configured. Set SNIPE_URL and SNIPE_API_KEY in your config."
                            : "Ledgine is not configured. Set cellarum_url and cellarum_oidc_audience in your config.")
                    )
                    Spacer()
                }
            } else if isLoading && appState.cachedAssets.isEmpty {
                VStack {
                    ProgressView("Loading all assets...")
                        .padding(.top, 50)
                    Spacer()
                }
            } else if filteredAssets.isEmpty && !searchText.isEmpty {
                VStack {
                    ContentUnavailableView.search(text: searchText)
                    Spacer()
                }
                .padding(.top, 30)
            } else if assets.isEmpty {
                VStack {
                    ContentUnavailableView(
                        "No Assets",
                        systemImage: "tray",
                        description: Text("No assets found in \(appState.inventorySource.backend.displayName).")
                    )
                    Spacer()
                }
                .padding(.top, 30)
            } else {
                GeometryReader { geometry in
                    HStack(spacing: 0) {
                        // Asset table (60%)
                        assetTableView
                            .frame(width: selectedAsset != nil ? geometry.size.width * 0.6 : geometry.size.width)

                        // Detail sidebar (40%)
                        if let asset = selectedAsset {
                            Divider()
                            AssetDetailSidebar(
                                asset: asset,
                                inventory: appState.inventorySource,
                                snipeService: appState.snipeService,
                                onClose: { selectedAsset = nil; selectedAssetIds = [] },
                                onReAllocate: { showReAllocateSheet = true },
                                onSaved: { loadAllAssets() }
                            )
                            .frame(width: geometry.size.width * 0.4)
                        }
                    }
                }
            }
        }
        .task {
            if !appState.isAssetsCacheValid || appState.cachedAssets.isEmpty {
                loadAllAssets()
            }
            if !appState.cachedAssets.isEmpty {
                filters.buildFromAssets(appState.cachedAssets)
            }
            consumeInventorySearch(appState.navigateToInventorySearch)
            consumeModuleFilter()
            consumeAssetLink()
        }
        .onChange(of: appState.navigateToAssetId) { _, _ in consumeAssetLink() }
        .onChange(of: appState.navigateToFilter) { _, filter in
            if let filter, !filter.isEmpty {
                filters.selectedValues[.status] = [filter]
                appState.navigateToFilter = nil
            }
        }
        .onChange(of: appState.navigateToInventorySearch) { _, text in
            consumeInventorySearch(text)
        }
        .onChange(of: appState.navigateToModuleFilter) { _, _ in consumeModuleFilter() }
        .onChange(of: selectedAsset?.id) { _, _ in
            appState.agentSelection = selectedAsset.map(AgentSelection.init(asset:))
        }
        .onChange(of: appState.cachedAssets) { _, newAssets in
            filters.buildFromAssets(newAssets)
            // A link that arrived before the cache loaded lands now.
            consumeAssetLink()
        }
        .sheet(isPresented: $showReAllocateSheet) {
            if let asset = selectedAsset, appState.inventorySource.capabilities.reallocate {
                ReAllocateSheet(
                    asset: asset,
                    snipeService: appState.snipeService,
                    onComplete: { updatedAsset in
                        showReAllocateSheet = false
                        // Refresh the cache after re-allocation
                        loadAllAssets()
                    }
                )
            }
        }
        .onAppCommand { command in
            switch command {
            case .refresh:       loadAllAssets()
            case .toggleFilters: showFilters.toggle()
            case .clearFilters:  filters.clearAll()
            default:             break
            }
        }
        .tabSearch(text: $searchText, prompt: "Search assets...")
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                if filters.hasActiveFilters {
                    Button(action: { filters.clearAll() }) {
                        Label("Clear Filters", systemImage: "xmark.circle.fill")
                            .foregroundStyle(.yellow)
                    }
                }

                Button(action: { showFilters.toggle() }) {
                    Label("Filters", systemImage: filters.hasActiveFilters
                        ? "line.3.horizontal.decrease.circle.fill"
                        : "line.3.horizontal.decrease.circle")
                }
                .autoClosingPopover(isPresented: $showFilters, arrowEdge: .bottom) {
                    FilterPanelView(filters: filters)
                }

                Button(action: { loadAllAssets() }) {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isLoading)

                Button(action: { showColumnPicker.toggle() }) {
                    Label("Columns", systemImage: "tablecells.badge.ellipsis")
                }
                .autoClosingPopover(isPresented: $showColumnPicker, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Columns").appFont(.headline).padding(.bottom, 4)
                        ForEach(AssetSortField.allCases, id: \.self) { field in
                            Toggle(field.rawValue, isOn: Binding(
                                get: { visibleColumns.contains(field) },
                                set: { on in
                                    if on { visibleColumns.insert(field) }
                                    else if visibleColumns.count > 1 { visibleColumns.remove(field) }
                                }
                            ))
                            .toggleStyle(.checkbox)
                        }
                    }
                    .padding()
                    .frame(minWidth: 180)
                }
            }
        }
    }

    // Ordered list of visible columns with their current widths
    private var visibleColumnList: [(field: AssetSortField, width: CGFloat)] {
        AssetSortField.allCases
            .filter { visibleColumns.contains($0) }
            .map { ($0, columnWidths[$0] ?? 90) }
    }

    private var assetTableView: some View {
        GeometryReader { geo in
            ScrollView(.horizontal, showsIndicators: false) {
                let cols = visibleColumnList
                let totalW = cols.reduce(0) { $0 + $1.width }
                VStack(spacing: 0) {
                    // Synchronized column headers
                    HStack(spacing: 0) {
                        ForEach(cols, id: \.field) { col in
                            assetColumnHeader(col.field, width: col.width)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(minWidth: max(totalW, geo.size.width))
                    .frame(height: 32)
                    .background(Color.secondary.opacity(0.08))

                    Divider()

                    // Data rows — vertical scroll inside the horizontal scroll so both axes sync
                    ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(filteredAssets.enumerated()), id: \.element.id) { idx, asset in
                                HStack(spacing: 0) {
                                    ForEach(cols, id: \.field) { col in
                                        assetCell(for: col.field, asset: asset)
                                            .frame(width: col.width - 12, alignment: .leading)
                                            .padding(.leading, 10)
                                            .padding(.trailing, 2)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .frame(minWidth: max(totalW, geo.size.width))
                                .frame(height: 28)
                                .background(
                                    selectedAssetIds.contains(asset.id)
                                        ? Color.accentColor.opacity(0.2)
                                        : (idx % 2 == 1 ? Color.secondary.opacity(0.04) : Color.clear)
                                )
                                .contentShape(Rectangle())
                                .gesture(TapGesture().modifiers(.command).onEnded {
                                    if selectedAssetIds.contains(asset.id) {
                                        selectedAssetIds.remove(asset.id)
                                        if selectedAsset?.id == asset.id {
                                            selectedAsset = selectedAssetIds.isEmpty ? nil : filteredAssets.first { selectedAssetIds.contains($0.id) }
                                        }
                                    } else {
                                        selectedAssetIds.insert(asset.id)
                                        selectedAsset = asset
                                    }
                                    lastClickedIndex = idx
                                })
                                .gesture(TapGesture().modifiers(.shift).onEnded {
                                    let anchor = lastClickedIndex ?? 0
                                    let range = min(anchor, idx)...max(anchor, idx)
                                    for i in range {
                                        if i < filteredAssets.count {
                                            selectedAssetIds.insert(filteredAssets[i].id)
                                        }
                                    }
                                    selectedAsset = asset
                                })
                                .onTapGesture {
                                    guard Date().timeIntervalSince(linkOpenedAt) > 0.5 else { return }
                                    selectedAssetIds = [asset.id]
                                    selectedAsset = asset
                                    lastClickedIndex = idx
                                }
                                .contextMenu {
                                    let targets = selectedAssetIds.contains(asset.id)
                                        ? filteredAssets.filter { selectedAssetIds.contains($0.id) } : [asset]
                                    AgentContextMenuItems(targets.map { AgentContext.asset($0, webBase: appState.inventoryWebBase, backend: appState.inventorySource.backend) })
                                }
                                .agentContextDrag { .asset(asset, webBase: appState.inventoryWebBase, backend: appState.inventorySource.backend) }
                                Divider().padding(.leading, 8)
                            }
                        }
                    }
                    .onChange(of: scrollTarget) { _, target in
                        guard let target else { return }
                        withAnimation { proxy.scrollTo(target, anchor: .center) }
                        scrollTarget = nil
                    }
                    }
                    .frame(height: max(100, geo.size.height - 33))
                    .frame(minWidth: max(totalW, geo.size.width))
                }
            }
            .focusable()
            // Keyboard focus without the blue AppKit ring around the whole pane.
            .focusEffectDisabled()
            .onKeyPress(.upArrow) { moveAssetSelection(by: -1); return .handled }
            .onKeyPress(.downArrow) { moveAssetSelection(by: 1); return .handled }
        }
    }

    private func moveAssetSelection(by offset: Int) {
        let list = filteredAssets
        guard !list.isEmpty else { return }
        guard let current = selectedAsset,
              let currentIndex = list.firstIndex(where: { $0.id == current.id }) else {
            selectedAsset = list.first
            if let first = list.first {
                selectedAssetIds = [first.id]
                lastClickedIndex = 0
            }
            return
        }
        let newIndex = min(max(currentIndex + offset, 0), list.count - 1)
        selectedAsset = list[newIndex]
        selectedAssetIds = [list[newIndex].id]
        lastClickedIndex = newIndex
    }

    @ViewBuilder
    private func assetColumnHeader(_ field: AssetSortField, width: CGFloat) -> some View {
        HStack(spacing: 0) {
            Button(action: {
                if sortField == field { sortAscending.toggle() }
                else { sortField = field; sortAscending = !field.isDate }
            }) {
                HStack(spacing: 3) {
                    Text(field.rawValue)
                        .fontWeight(.semibold)
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if sortField == field {
                        Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                            .appFont(.caption2)
                            .foregroundColor(.accentColor)
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: width - 12, alignment: .leading)
                .padding(.leading, 10)
                .padding(.trailing, 2)
            }
            .buttonStyle(.plain)
            ColumnResizeHandle(field: field, columnWidths: $columnWidths)
        }
        .frame(width: width)
    }

    @ViewBuilder
    private func assetCell(for field: AssetSortField, asset: SnipeAsset) -> some View {
        switch field {
        case .assetTag:
            Text(asset.assetTag ?? "-")
                .appFont(.body, design: .monospaced)
                .lineLimit(1)
        case .serial:
            Text(asset.serial ?? "-")
                .appFont(.body, design: .monospaced)
                .lineLimit(1)
        case .name:
            Text(asset.displayName ?? "-").lineLimit(1)
        case .status:
            StatusBadge(status: asset.statusLabel)
        case .assignedTo:
            Text(asset.assignedTo?.name?.htmlDecoded ?? "-").lineLimit(1)
        case .category:
            Text(asset.category?.name ?? "-").lineLimit(1)
        case .platform:
            Text(asset.customFieldByName("Platform")?.value ?? "-").lineLimit(1)
        case .manufacturer:
            Text(asset.manufacturer?.name ?? "-").lineLimit(1)
        case .model:
            Text(asset.model?.name ?? "-").lineLimit(1)
        case .usage:
            Text(asset.usage ?? "-").lineLimit(1)
        case .catalog:
            Text(asset.customFieldByName("Catalog")?.value ?? "-").lineLimit(1)
        case .area:
            Text(asset.area ?? "-").lineLimit(1)
        case .location:
            Text(asset.location?.name?.htmlDecoded ?? "-").lineLimit(1)
        case .lastActivity:
            Text(asset.lastActivityDate?.formatted ?? "-").lineLimit(1)
        }
    }

    /// Land a global-search hit: drop the query into the search field, select
    /// the matching asset and open its sidebar — arriving filtered but
    /// unselected left the detail pane closed.
    private func consumeInventorySearch(_ text: String?) {
        guard let text, !text.isEmpty else { return }
        searchText = text
        appState.navigateToInventorySearch = nil
        let exact = appState.cachedAssets.first {
            $0.serial?.caseInsensitiveCompare(text) == .orderedSame ||
            $0.assetTag?.caseInsensitiveCompare(text) == .orderedSame ||
            $0.displayName?.caseInsensitiveCompare(text) == .orderedSame
        }
        let loose = exact ?? appState.cachedAssets.first {
            ($0.serial?.localizedCaseInsensitiveContains(text) ?? false) ||
            ($0.assetTag?.localizedCaseInsensitiveContains(text) ?? false) ||
            ($0.displayName?.localizedCaseInsensitiveContains(text) ?? false)
        }
        if let hit = loose {
            selectedAsset = hit
            selectedAssetIds = [hit.id]
        }
    }

    /// Open the asset a deep link names — from Recent Activity or global
    /// search. Search text and filters are cleared so the selected row is
    /// actually in the table, and the table scrolls to it. When the cache is
    /// still loading the link waits; an asset the cache lacks is fetched.
    private func consumeAssetLink() {
        guard let id = appState.navigateToAssetId else { return }
        if let hit = appState.cachedAssets.first(where: { $0.id == id }) {
            appState.navigateToAssetId = nil
            open(hit)
            return
        }
        guard !appState.cachedAssets.isEmpty else { return }
        appState.navigateToAssetId = nil
        Task {
            if let fetched = try? await appState.inventorySource.fetchAsset(id: id) {
                open(fetched)
            }
        }
    }

    private func open(_ asset: SnipeAsset) {
        searchText = ""
        filters.clearAll()
        selectedAsset = asset
        selectedAssetIds = [asset.id]
        lastClickedIndex = filteredAssets.firstIndex { $0.id == asset.id }
        scrollTarget = asset.id
        linkOpenedAt = Date()
    }

    /// Apply a dashboard widget's deep-linked filter (a status wedge or
    /// category bar). A status wedge is a status type, so it lands on the
    /// Status Type filter and selects every asset of that type; the Status
    /// filter keeps the individual status names.
    private func consumeModuleFilter() {
        guard let link = appState.navigateToModuleFilter, link.tab == .inventory,
              let category = AssetFilterCategory(rawValue: link.category) else { return }
        appState.navigateToModuleFilter = nil
        filters.selectedValues[category] = Set(WidgetFilterMatch.matchingValues(
            link.value, in: filters.availableValues[category]))
    }

    private func loadAllAssets() {
        guard appState.config.isInventoryConfigured else { 
            print("[AssetsView] Inventory not configured")
            return 
        }

        print("[AssetsView] Loading assets...")
        Task {
            isLoading = true
            defer { isLoading = false }

            do {
                let fetchedAssets = try await appState.inventorySource.fetchAllAssets()
                print("[AssetsView] Loaded \(fetchedAssets.count) assets")
                appState.updateAssetsCache(fetchedAssets)
            } catch {
                let reason = AssetsLoadFailure.reason(error)
                dbg.error("Failed to load assets: \(reason)", category: "snipe")
                appState.assetsLoadError = reason
                appState.errorMessage = "Failed to load assets: \(reason)"
            }
        }
    }
}

// MARK: - Field Group Taxonomy

/// One asset-detail section, mirroring the fork's field-group taxonomy.
struct AssetFieldGroup {
    let slug: String
    let title: String
    let symbol: String
    /// Identifier-style values render monospaced.
    let mono: Bool
    /// Field names in this group, in the render order the web app uses —
    /// the client-side mirror of the fork's taxonomy, used when the API
    /// doesn't say.
    let fields: [String]
}

/// The six groups the Snipe-IT fork seeds, in its render order
/// (`database/migrations/2026_06_18_120000_seed_asset_field_groups.php`).
/// The server's `field_group` slug on each custom field wins when present, so
/// admin re-grouping flows through without an app update; this mirror only
/// decides where a field lands when the API predates the transformer change.
private let assetFieldGroups: [AssetFieldGroup] = [
    AssetFieldGroup(
        slug: "inventory", title: "Inventory", symbol: "clipboard", mono: false,
        // Usage and Area are native columns since the fork's F2 migration; the
        // card renders them itself, they no longer arrive as custom fields.
        fields: ["Device Management Service", "Fleet", "Catalog"]
    ),
    AssetFieldGroup(
        slug: "specs", title: "Specs", symbol: "cpu", mono: false,
        fields: ["Platform", "Colour", "Display", "Display Resolution", "Memory",
                 "Storage", "Chip", "CPU", "GPU", "NPU", "Architecture",
                 "Cellular", "Version"]
    ),
    AssetFieldGroup(
        // The live instance folds Platform and DMS into other groups; this
        // card only appears when the server's field_group says otherwise.
        slug: "management", title: "Management", symbol: "laptopcomputer", mono: false,
        fields: []
    ),
    AssetFieldGroup(
        slug: "networking", title: "Networking", symbol: "network", mono: false,
        fields: ["Hostname", "Address", "Driver", "Queue(s)", "Virtual Queue",
                 "Toner Contract", "Options"]
    ),
    AssetFieldGroup(
        slug: "procurement", title: "Procurement", symbol: "dollarsign.circle", mono: false,
        // The lease/purchasing cluster is native too; only fields still backed
        // by custom fields belong here.
        fields: ["License Type"]
    ),
    AssetFieldGroup(
        slug: "identity", title: "Identity", symbol: "touchid", mono: true,
        fields: ["Entra ID", "Intune ID", "Defender ID", "Object ID", "Micro ID",
                 "Identifier", "IMEI", "Enrollment Status"]
    ),
]

private let hiddenFields = Set(["Username"])

// MARK: - Asset Detail Sidebar

enum AssetDetailPane: String {
    case details, history
}

struct AssetDetailSidebar: View {
    @EnvironmentObject private var appState: AppState
    let asset: SnipeAsset
    /// The selected backend: reads, history and field edits go here.
    let inventory: InventoryAssetSource
    /// Snipe-IT's own extras (status labels, field options, status change),
    /// used only while Snipe-IT is the selected backend.
    let snipeService: SnipeService
    let onClose: () -> Void
    let onReAllocate: () -> Void
    let onSaved: () -> Void

    // Edit state
    @State private var editStatusId: Int? = nil
    @State private var hasEdits = false
    @State private var isSaving = false
    @State private var saveError: String? = nil
    @State private var saveSucceeded = false

    // Loaded option lists
    @State private var loadedStatusLabels: [SnipeStatusLabel] = []
    /// Listbox custom fields' options, keyed by db column — so editing a
    /// dropdown field offers its real choices instead of a text field.
    @State private var fieldListboxOptions: [String: [String]] = [:]

    /// Details or History, kept while moving between assets so a run through
    /// several assets' histories stays on History.
    @AppStorage("assetDetailPane") private var pane: AssetDetailPane = .details

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Hero header: what the asset IS, at a glance — icon, name, the two
            // identifiers everyone copies, and where it stands. The old header
            // was a name and a tag; every other fact was buried in the rows.
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: categorySymbol)
                        .appFont(fixed: 27)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 56, height: 56)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))

                    VStack(alignment: .leading, spacing: 3) {
                        Text(asset.displayName ?? "Unnamed Asset")
                            .appFont(.title2, weight: .semibold)
                            .lineLimit(2)
                        if let model = asset.model?.name {
                            Text(model)
                                .appFont(.body)
                                .foregroundColor(.secondary)
                        }
                    }

                    Spacer()

                    Picker("", selection: $pane) {
                        Text("Details").tag(AssetDetailPane.details)
                        Text("History").tag(AssetDetailPane.history)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()

                    AgentContextButton(.asset(asset, webBase: appState.inventoryWebBase, backend: inventory.backend))

                    if asset.assignedTo != nil || asset.statusLabel?.statusMeta == "deployable" {
                        // Shown but disabled where the backend cannot do it
                        // from FleetMate, so it is clear the action exists.
                        Button(action: onReAllocate) {
                            Label("Re-Allocate", systemImage: "person.2.arrow.trianglehead.counterclockwise")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!inventory.capabilities.reallocate)
                        .help(inventory.capabilities.reallocate
                              ? "Check the asset in and out to another person"
                              : "Re-allocation is not available from FleetMate on \(inventory.backend.displayName) yet")
                    }
                    if let url = inventory.webUrl(forAssetId: asset.id) {
                        Button(action: {
                            NSWorkspace.shared.open(url)
                        }) {
                            Label("Open in \(inventory.backend.displayName)", systemImage: "globe")
                                .labelStyle(.iconOnly)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Open in \(inventory.backend.displayName)")
                    }
                    Button(action: onClose) {
                        Label("Close", systemImage: "xmark")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Close")
                }

                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 10) {
                        // Identity line: tag and serial as copyable chips,
                        // status pill — what every lookup starts with.
                        HStack(spacing: 8) {
                            if let tag = asset.assetTag {
                                identityChip(tag, help: "Copy asset tag")
                            }
                            if let serial = asset.serial {
                                identityChip(serial, help: "Copy serial number")
                            }
                            StatusBadge(status: asset.statusLabel)
                            Spacer(minLength: 0)
                        }

                        if asset.assignedTo?.name != nil || asset.location?.name != nil {
                            HStack(spacing: 14) {
                                // An asset checked out to a room is not
                                // "assigned to a person named R404" — when the
                                // assignee IS a location, the person line would
                                // duplicate the pin line verbatim.
                                let assignedToLocation = asset.assignedTo?.type == "location"
                                if let who = asset.assignedTo?.name, !assignedToLocation {
                                    Label(who, systemImage: "person.fill")
                                        .appFont(.callout)
                                        .foregroundColor(.secondary)
                                }
                                if let place = asset.location?.name ?? (assignedToLocation ? asset.assignedTo?.name : nil) {
                                    Label(place, systemImage: "mappin.and.ellipse")
                                        .appFont(.callout)
                                        .foregroundColor(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                        }

                        heroLifecycle
                    }

                    Spacer(minLength: 0)

                    // The photo lives under the action buttons, in what was
                    // dead space — as the manufacturer ships it: no frame, no
                    // rounding, no border.
                    assetPhoto
                }
            }
            .padding()

            Divider()

            if pane == .history {
                AssetHistoryView(assetId: asset.id, inventory: inventory)
                    .frame(maxHeight: .infinity)
            } else {
            // Scrollable detail, in priority order: state and people first,
            // classification and dates second, the machine itself third,
            // money fourth, everything else after.
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    // Inventory spans the left; Status and Assignment stack on
                    // the right beside it.
                    HStack(alignment: .top, spacing: 12) {
                        groupCard("inventory")
                        VStack(alignment: .leading, spacing: 12) {
                            statusCard
                            if asset.assignedTo != nil {
                                assignmentCard
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }

                    HStack(alignment: .top, spacing: 12) {
                        hardwareCard
                        groupCard("procurement")
                    }

                    groupCard("management")

                    // Networking is short, Identity is GUID-wide — share a row
                    // roughly 30/70 (Identity spans two of three grid columns).
                    Grid(horizontalSpacing: 12, verticalSpacing: 12) {
                        GridRow {
                            groupCard("networking")
                            groupCard("identity")
                                .gridCellColumns(2)
                        }
                    }

                    if let notes = asset.notes, !notes.isEmpty {
                        sectionCard("Notes", systemImage: "note.text") {
                            Text(notes)
                                .appFont(.callout)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    // Other custom fields (unmapped)
                    let otherFields = unmappedCustomFields
                    if !otherFields.isEmpty {
                        sectionCard("Other", systemImage: "square.grid.2x2") {
                            ForEach(otherFields, id: \.key) { fieldName, field in
                                detailRow(fieldName, value: field.value, copyable: true)
                            }
                        }
                    }

                    metadataCard

                    HandbookRelatedSection(knowledge: appState.knowledge, terms: handbookTerms)

                    // Save button
                    if hasEdits {
                        HStack {
                            Button(action: saveChanges) {
                                if isSaving {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Text("Save Changes")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isSaving)

                            if saveSucceeded {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                            }
                            if let error = saveError {
                                Text(error)
                                    .appFont(.caption)
                                    .foregroundColor(.orange)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.horizontal)
                    }
                }
                .padding()
            }
            }
        }
        .background(Color(NSColor.controlBackgroundColor))
        .task {
            await loadDropdownOptions()
        }
        .onChange(of: asset.id) { _, _ in
            resetEditState()
            Task { await loadDropdownOptions() }
        }
    }

    /// Words that describe this asset to the Handbook: what it is, what runs
    /// it, which fleet it is in.
    private var handbookTerms: [String] {
        let model = asset.model?.name ?? ""
        // "MacBook Air (M1, 2020)" → "MacBook Air": the family, not the year.
        let family = model.components(separatedBy: "(").first?.trimmingCharacters(in: .whitespaces) ?? ""
        return [family,
                asset.category?.name,
                asset.customFieldByName("Platform")?.value,
                asset.customFieldByName("Device Management Service")?.value,
                asset.customFieldByName("Fleet")?.value]
            .compactMap { $0 }
    }

    // MARK: - Custom Field Grouping

    /// Group slug for a field: the server's word when the fork's API sends
    /// `field_group`, else the mirrored seed taxonomy, else "other".
    private func groupSlug(for name: String, field: SnipeCustomField) -> String {
        if let slug = field.fieldGroup, !slug.isEmpty { return slug }
        return assetFieldGroups.first(where: { $0.fields.contains(name) })?.slug ?? "other"
    }

    private func customFields(in group: AssetFieldGroup) -> [(key: String, value: SnipeCustomField)] {
        guard let customFields = asset.customFields else { return [] }
        return customFields
            .filter {
                groupSlug(for: $0.key, field: $0.value) == group.slug
                    && !hiddenFields.contains($0.key)
            }
            .sorted { a, b in
                // Canonical (web) order first; fields the mirror doesn't know
                // sort after, alphabetically.
                let ia = group.fields.firstIndex(of: a.key) ?? Int.max
                let ib = group.fields.firstIndex(of: b.key) ?? Int.max
                return ia == ib ? a.key < b.key : ia < ib
            }
    }

    /// The fork's lease / purchasing cluster, in the web's render order. These
    /// were `_snipeit_*` custom fields until the F2 migration promoted them to
    /// native `assets` columns and dropped the custom fields — reading them out
    /// of `custom_fields` is why the card had gone empty.
    private var procurementRows: [(label: String, value: String?, editKey: String?)] {
        [
            ("Ownership Type", asset.ownershipType, "ownership_type"),
            ("Lease Contract ID", asset.leaseContractId, "lease_contract_id"),
            ("Lease Contract Name", asset.leaseContractName, "lease_contract_name"),
            ("Lease End Date", asset.leaseEndDate?.formatted, "lease_end_date"),
            ("Lease Rent", asset.leaseRent?.formatted, "lease_rent"),
            ("Buyout Cost", asset.buyoutCost?.formatted, "buyout_cost"),
            ("Invoice Number", asset.invoiceNumber, "invoice_number"),
            ("PO Number", asset.poNumber, "po_number"),
            ("Warranty/Soft Cost", asset.warrantySoftCost?.formatted, "warranty_soft_cost"),
            ("Decommission Date", asset.decommissionDate?.formatted, "decommission_date"),
            ("Book Value", asset.leaseBookValue?.formatted ?? asset.bookValue, nil),
            ("Purchase Cost", asset.purchaseCost, "purchase_cost"),
            ("Purchase Date", asset.purchaseDate?.formatted, "purchase_date"),
        ]
    }

    private var unmappedCustomFields: [(key: String, value: SnipeCustomField)] {
        guard let customFields = asset.customFields else { return [] }
        return customFields.sorted(by: { $0.key < $1.key })
            .filter {
                groupSlug(for: $0.key, field: $0.value) == "other"
                    && !($0.value.value?.isEmpty ?? true)
                    && !hiddenFields.contains($0.key)
            }
    }

    // MARK: - Hero pieces

    /// SF Symbol for the asset's category, so the header says "a desktop"
    /// before a single row is read.
    private var categorySymbol: String {
        let category = (asset.category?.name ?? "").lowercased()
        if category.contains("laptop") { return "laptopcomputer" }
        if category.contains("display") || category.contains("monitor") { return "display" }
        if category.contains("desktop") { return "desktopcomputer" }
        if category.contains("tablet") || category.contains("ipad") { return "ipad" }
        if category.contains("phone") { return "iphone" }
        if category.contains("printer") { return "printer" }
        if category.contains("server") { return "server.rack" }
        if category.contains("network") || category.contains("switch") || category.contains("router") { return "network" }
        if category.contains("camera") { return "camera" }
        if category.contains("audio") || category.contains("speaker") { return "hifispeaker" }
        return "shippingbox"
    }

    private func identityChip(_ value: String, help: String) -> some View {
        Button(action: { copyToClipboard(value) }) {
            HStack(spacing: 5) {
                Text(value)
                    .appFont(.callout, design: .monospaced)
                Image(systemName: "doc.on.doc")
                    .appFont(fixed: 11)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: - Prioritized cards

    private var statusCard: some View {
        sectionCard("Status", systemImage: "circle.dashed") {
            if !loadedStatusLabels.isEmpty {
                HStack(alignment: .top) {
                    Text("Status")
                        .appFont(.callout)
                        .foregroundColor(.secondary)
                        .frame(width: 110, alignment: .leading)
                    Picker("", selection: Binding(
                        get: { editStatusId ?? asset.statusLabel?.id ?? 0 },
                        set: { editStatusId = $0; hasEdits = true }
                    )) {
                        ForEach(loadedStatusLabels, id: \.id) { label in
                            Text(label.name ?? "Unknown").tag(label.id)
                        }
                    }
                    .labelsHidden()
                    Spacer()
                }
            } else {
                detailRow("Status", value: asset.statusLabel?.name)
            }
            detailRow("Status Type", value: asset.statusLabel?.statusMeta)
        }
    }

    private var assignmentCard: some View {
        sectionCard("Assignment", systemImage: "person.2") {
            detailRow("Assigned To", value: asset.assignedTo?.name)
            detailRow("Email", value: asset.assignedTo?.email, copyable: true)
            detailRow("Employee #", value: asset.assignedTo?.employeeNumber)
        }
    }

    /// Identity rows plus the specs-group fields, one card — Hardware and
    /// Specs were two names for the same thing (Snipe's group is being renamed
    /// to Hardware to match). The headline numbers stay in the tiles.
    private var hardwareCard: some View {
        sectionCard("Hardware", systemImage: "desktopcomputer") {
            detailRow("Serial", value: asset.serial, copyable: true, mono: true, editKey: "serial")
            detailRow("Model", value: asset.model?.name)
            detailRow("Category", value: asset.category?.name)
            detailRow("Manufacturer", value: asset.manufacturer?.name)
            if let specs = assetFieldGroups.first(where: { $0.slug == "specs" }) {
                ForEach(customFields(in: specs), id: \.key) { fieldName, field in
                    detailRow(fieldName, value: field.value, copyable: true,
                              editKey: field.field, alwaysShow: true)
                }
            }
        }
    }

    /// One taxonomy group as a card. Every field of the asset's fieldset
    /// shows, empty ones as "—" — the web renders empty rows, and hiding them
    /// made the two apps disagree about what a device even has.
    @ViewBuilder
    private func groupCard(_ slug: String) -> some View {
        if let group = assetFieldGroups.first(where: { $0.slug == slug }) {
            let fields = customFields(in: group)
            if !fields.isEmpty || slug == "procurement" || slug == "inventory" {
                sectionCard(group.title, systemImage: group.symbol) {
                    if slug == "procurement" {
                        ForEach(procurementRows, id: \.label) { row in
                            detailRow(row.label, value: row.value, copyable: true,
                                      editKey: row.editKey, alwaysShow: true,
                                      labelWidth: 150)
                        }
                    }
                    ForEach(fields, id: \.key) { fieldName, field in
                        detailRow(fieldName, value: field.value, copyable: true,
                                  mono: group.mono, editKey: field.field, alwaysShow: true)
                        // Web order: Location sits between Catalog and Usage
                        // in the Inventory card.
                        if slug == "inventory" && fieldName == "Catalog" {
                            detailRow("Location", value: asset.rtdLocation?.name, alwaysShow: true)
                        }
                    }
                    if slug == "inventory" {
                        // Native since the F2 migration, like the lease cluster.
                        detailRow("Usage", value: asset.leaseUsage, copyable: true,
                                  editKey: "lease_usage", alwaysShow: true)
                        detailRow("Area", value: asset.leaseArea, copyable: true,
                                  editKey: "lease_area", alwaysShow: true)
                    }
                }
            }
        }
    }

    // MARK: - Photo / Overview / Lifecycle

    /// The asset's photo, exactly as it comes — no frame, no rounding, no
    /// border. Only occupies space when the image actually loads.
    @ViewBuilder
    private var assetPhoto: some View {
        if let image = asset.image, let url = URL(string: image) {
            AsyncImage(url: url) { phase in
                if case .success(let img) = phase {
                    img.resizable()
                        .scaledToFit()
                        .frame(maxHeight: 112)
                }
            }
        }
    }

    /// Dates, flags and record info in one card — the old Overview rows
    /// (checkout/audit/EOL, every row always visible so a missing audit reads
    /// as "not audited") merged with the record metadata.
    private var metadataCard: some View {
        sectionCard("Metadata", systemImage: "cylinder.split.1x2") {
            detailRow("Last Checkout", value: asset.lastCheckout?.formatted, alwaysShow: true)
            detailRow("Expected Checkin", value: asset.expectedCheckin?.formatted, alwaysShow: true)
            detailRow("Last Audit", value: asset.lastAuditDate?.formatted, alwaysShow: true)
            detailRow("Next Audit", value: asset.nextAuditDate?.formatted, alwaysShow: true)
            detailRow("Supplier", value: asset.supplier?.name, alwaysShow: true)
            detailRow("Device EOL", value: deviceEolText, alwaysShow: true)
            detailRow("BYOD", value: (asset.byod ?? false) ? "Yes" : "No")
            detailRow("Requestable", value: (asset.requestable ?? false) ? "Yes" : "No")
            detailRow("Created", value: asset.createdAt?.formatted)
            detailRow("Updated", value: asset.updatedAt?.formatted)
        }
    }

    /// "2028-05-15 — 1 year 9 months from now", like the web's EOL row.
    private var deviceEolText: String? {
        guard let formatted = asset.assetEolDate?.formatted else { return nil }
        guard let eolDate = asset.assetEolDate?.parsed else { return formatted }
        let now = Date()
        let parts = Calendar.current.dateComponents([.year, .month], from: min(now, eolDate), to: max(now, eolDate))
        var span: [String] = []
        if let y = parts.year, y > 0 { span.append("\(y) year\(y == 1 ? "" : "s")") }
        if let m = parts.month, m > 0 { span.append("\(m) month\(m == 1 ? "" : "s")") }
        guard !span.isEmpty else { return formatted }
        let suffix = eolDate > now ? "from now" : "ago"
        return "\(formatted) — \(span.joined(separator: " ")) \(suffix)"
    }

    /// EOL and warranty progress as a compact hero widget — how far through
    /// its life the machine is belongs next to its name, not below the fold.
    @ViewBuilder
    private var heroLifecycle: some View {
        let purchase = asset.purchaseDate?.parsed
        let eolBar = lifecycleFraction(from: purchase, to: asset.assetEolDate?.parsed)
        let warrantyBar = lifecycleFraction(from: purchase, to: asset.warrantyExpires?.parsed)
        if eolBar != nil || warrantyBar != nil {
            VStack(alignment: .leading, spacing: 6) {
                if let fraction = eolBar, let eolDate = asset.assetEolDate?.parsed {
                    LifecycleBar(
                        title: "Device EOL",
                        trailing: "\(monthsBetween(Date(), eolDate)) months left · \(Int(fraction * 100))%",
                        fraction: fraction
                    )
                }
                if let fraction = warrantyBar {
                    LifecycleBar(
                        title: "Warranty",
                        trailing: "\(asset.warrantyExpires?.formatted ?? "") · \(Int(fraction * 100))%",
                        fraction: fraction
                    )
                }
            }
            .frame(maxWidth: 340)
            .padding(.top, 4)
        }
    }

    /// Elapsed share of the purchase→milestone span, clamped to 0…1.
    private func lifecycleFraction(from start: Date?, to end: Date?) -> Double? {
        guard let start, let end, end > start else { return nil }
        return min(max(Date().timeIntervalSince(start) / end.timeIntervalSince(start), 0), 1)
    }

    private func monthsBetween(_ a: Date, _ b: Date) -> Int {
        abs(Calendar.current.dateComponents([.month], from: a, to: b).month ?? 0)
    }

    // MARK: - Cards

    @ViewBuilder
    private func sectionCard(_ title: String, systemImage: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .appFont(.caption)
                    .foregroundColor(.secondary)
                Text(title)
                    .appFont(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundColor(.secondary)
            }
            content()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(12)
        .background(Color.secondary.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.12), lineWidth: 1)
        )
    }

    /// One field row. `editKey` is the API key a PATCH writes ("serial", or a
    /// custom field's `_snipeit_*` column) — rows without one aren't editable.
    /// `alwaysShow` keeps empty fields visible as "—", the way the web shows
    /// every row of the fieldset.
    @ViewBuilder
    private func detailRow(_ label: String, value: String?, copyable: Bool = false,
                           mono: Bool = false, editKey: String? = nil, alwaysShow: Bool = false,
                           labelWidth: CGFloat = 110) -> some View {
        if alwaysShow || !(value?.isEmpty ?? true) {
            DetailFieldRow(
                label: label,
                value: value ?? "",
                copyable: copyable,
                mono: mono,
                editKey: editable(editKey),
                // Snipe's field type decides the editor: a listbox edits as
                // the dropdown it is on the web, not as free text.
                options: editKey.flatMap { fieldListboxOptions[$0] },
                labelWidth: labelWidth,
                onSave: editable(editKey) == nil ? nil : { key, newValue in
                    await saveField(key, newValue)
                }
            )
        }
    }

    /// The edit key when the selected backend can write that field.
    private func editable(_ key: String?) -> String? {
        guard let key, inventory.capabilities.editFields else { return nil }
        if inventory.backend == .snipe { return key }
        return LedgineAssetMapping.canEdit(field: key) ? key : nil
    }

    /// PATCH one field; returns an error message or nil on success.
    private func saveField(_ apiField: String, _ value: String) async -> String? {
        do {
            if let message = try await inventory.updateField(assetId: asset.id, field: apiField, value: value) {
                return message
            }
            onSaved()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Edit / Save

    private func resetEditState() {
        editStatusId = nil
        hasEdits = false
        isSaving = false
        saveError = nil
        saveSucceeded = false
    }

    private func loadDropdownOptions() async {
        // Status labels and field options are Snipe-IT's; with another
        // backend the status shows read-only and fields edit as text.
        guard inventory.capabilities.changeStatus || inventory.capabilities.fieldOptions else {
            loadedStatusLabels = []
            fieldListboxOptions = [:]
            return
        }
        do {
            loadedStatusLabels = try await snipeService.getStatusLabels()
        } catch {
            print("[AssetDetailSidebar] Failed to load status labels: \(error)")
        }
        do {
            let defs = try await snipeService.getFieldDefinitions()
            var options: [String: [String]] = [:]
            for def in defs {
                if let column = def.dbColumnName,
                   (def.type ?? "").lowercased() == "listbox",
                   let values = def.fieldValuesArray, !values.isEmpty {
                    options[column] = values
                }
            }
            fieldListboxOptions = options
        } catch {
            print("[AssetDetailSidebar] Failed to load field definitions: \(error)")
        }
    }

    private func saveChanges() {
        guard hasEdits else { return }
        Task {
            isSaving = true
            saveError = nil
            saveSucceeded = false
            defer { isSaving = false }

            do {
                var request = SnipeAssetUpdateRequest()
                if let statusId = editStatusId {
                    request.statusId = statusId
                }
                let response = try await snipeService.updateAsset(assetId: asset.id, request: request)
                if response.status == "error" {
                    saveError = response.messages ?? "Update failed"
                } else {
                    saveSucceeded = true
                    hasEdits = false
                    onSaved()
                }
            } catch {
                saveError = error.localizedDescription
            }
        }
    }
}

// MARK: - Detail Field Row

/// A label/value row whose actions live behind hover: copy, and — when the
/// field has an API key — a pencil that swaps the value for an inline editor.
/// Always-visible action buttons on thirty rows read as noise; hover keeps the
/// data as the surface and the verbs one gesture away.
struct DetailFieldRow: View {
    let label: String
    let value: String
    var copyable = false
    var mono = false
    var editKey: String? = nil
    /// Listbox choices — when present, editing offers Snipe's dropdown
    /// instead of free text, matching the field's type on the web.
    var options: [String]? = nil
    /// Width of the label column. Procurement widens it — its names are long
    /// enough to wrap at the default — so its values still line up in a column
    /// beside the labels, the way Hardware's do.
    var labelWidth: CGFloat = 110
    /// Returns an error message, or nil on success.
    var onSave: ((String, String) async -> String?)? = nil

    @State private var hovered = false
    @State private var isEditing = false
    @State private var draft = ""
    @State private var isSaving = false
    @State private var saveError: String? = nil
    /// Value shown after a successful save, until the parent's reload catches
    /// up — without it the row snaps back to the stale value for a beat.
    @State private var savedOverride: String? = nil

    private var displayValue: String { savedOverride ?? value }

    var body: some View {
        HStack(alignment: .top) {
            Text(label)
                .appFont(.callout)
                .foregroundColor(.secondary)
                .frame(width: labelWidth, alignment: .leading)

            if isEditing {
                // Controls sit LEFT of the editor — cancel outermost, save
                // adjacent to the field — and center-aligned with it, so they
                // don't float off the field's baseline.
                HStack(alignment: .center, spacing: 6) {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(action: cancel) {
                            Image(systemName: "xmark.circle")
                                .appFont(fixed: 14)
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Cancel")
                        Button(action: commit) {
                            Image(systemName: "checkmark.circle.fill")
                                .appFont(fixed: 14)
                                .foregroundColor(.green)
                        }
                        .buttonStyle(.plain)
                        .help("Save")
                    }

                    if let options, !options.isEmpty {
                        // The field IS a dropdown in Snipe; edit it as one.
                        Picker("", selection: $draft) {
                            if !draft.isEmpty && !options.contains(draft) {
                                Text(draft).tag(draft)
                            }
                            Text("—").tag("")
                            ForEach(options, id: \.self) { option in
                                Text(option).tag(option)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    } else {
                        TextField("", text: $draft)
                            .textFieldStyle(.roundedBorder)
                            .appFont(.callout, design: mono ? .monospaced : .default)
                            .onSubmit { commit() }
                            .onExitCommand { cancel() }
                    }
                }
            } else {
                Text(displayValue.isEmpty ? "—" : displayValue)
                    .appFont(.callout, design: mono ? .monospaced : .default)
                    .foregroundColor(displayValue.isEmpty ? .secondary : .primary)
                    .textSelection(.enabled)

                if copyable && !displayValue.isEmpty {
                    Button(action: {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(displayValue, forType: .string)
                    }) {
                        Image(systemName: "doc.on.doc")
                            .appFont(.caption)
                    }
                    .buttonStyle(.plain)
                    .help("Copy")
                    .opacity(hovered ? 1 : 0)
                }
                if editKey != nil, onSave != nil {
                    Button(action: {
                        draft = displayValue
                        saveError = nil
                        isEditing = true
                    }) {
                        // Big enough to read as a button — the caption-sized
                        // glyph was a faint scratch nobody would click.
                        Image(systemName: "pencil")
                            .appFont(fixed: 13, weight: .semibold)
                            .foregroundColor(Color.primary.opacity(0.75))
                    }
                    .buttonStyle(.plain)
                    .help("Edit")
                    .opacity(hovered ? 1 : 0)
                }
                if let saveError {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .appFont(.caption)
                        .foregroundColor(.orange)
                        .help(saveError)
                }
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .onChange(of: value) { _, _ in savedOverride = nil }
    }

    private func commit() {
        guard let editKey, let onSave, !isSaving else { return }
        let newValue = draft
        isSaving = true
        Task {
            let error = await onSave(editKey, newValue)
            isSaving = false
            saveError = error
            if error == nil {
                savedOverride = newValue
                isEditing = false
            }
        }
    }

    private func cancel() {
        isEditing = false
        saveError = nil
    }
}

// MARK: - Lifecycle Bar

/// One progress line of the Lifecycle card: title left, milestone right, and
/// a bar showing how much of the span has elapsed — amber while running,
/// red once overdue.
struct LifecycleBar: View {
    let title: String
    let trailing: String
    let fraction: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .appFont(.callout, weight: .medium)
                Spacer()
                Text(trailing)
                    .appFont(.caption)
                    .foregroundColor(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.15))
                    Capsule()
                        .fill(fraction >= 1 ? Color.orange : Color.orange)
                        .frame(width: max(geo.size.width * fraction, 4))
                }
            }
            .frame(height: 6)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Re-Allocate Sheet

struct ReAllocateSheet: View {
    let asset: SnipeAsset
    let snipeService: SnipeService
    let onComplete: (SnipeAsset?) -> Void

    @State private var searchText = ""
    @State private var users: [SnipeUser] = []
    @State private var selectedUser: SnipeUser?
    @State private var isSearching = false
    @State private var isProcessing = false
    @State private var errorMessage: String?
    @State private var note = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack {
                Text("Re-Allocate Asset")
                    .appFont(.headline)
                Spacer()
                Button("Cancel") { dismiss() }
            }

            // Asset info
            HStack(spacing: 12) {
                Image(systemName: "desktopcomputer")
                    .appFont(.title2)
                    .foregroundColor(.blue)
                VStack(alignment: .leading) {
                    Text(asset.name ?? "Unnamed")
                        .fontWeight(.medium)
                    Text(asset.assetTag ?? "")
                        .appFont(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(10)
            .background(Color.secondary.opacity(0.1))
            .cornerRadius(8)

            if let currentUser = asset.assignedTo?.name {
                HStack {
                    Label("Currently assigned to:", systemImage: "person")
                    Text(currentUser)
                        .fontWeight(.medium)
                }
                .appFont(.caption)
            }

            Divider()

            // User search
            Text("Assign to:")
                .appFont(.subheadline)
                .fontWeight(.semibold)

            HStack {
                AgentsSearchField(text: $searchText, prompt: "Search users by name or username...", controlSize: .small, onSubmit: { searchUsers() })
                Button("Search") { searchUsers() }
                    .disabled(searchText.isEmpty || isSearching)
            }
            .padding(8)

            if isSearching {
                ProgressView("Searching...")
            } else if !users.isEmpty {
                List(users, selection: $selectedUser) { user in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(user.fullName)
                                .fontWeight(.medium)
                            Text(user.username ?? "")
                                .appFont(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        if let dept = user.department?.name {
                            Text(dept)
                                .appFont(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                    .tag(user)
                }
                .frame(maxHeight: 200)
                .listStyle(.plain)
            }

            // Note
            TextField("Note (optional)", text: $note)
                .textFieldStyle(.roundedBorder)

            if let error = errorMessage {
                Text(error)
                    .appFont(.caption)
                    .foregroundColor(.orange)
            }

            Spacer()

            // Action buttons
            HStack {
                Spacer()
                Button("Re-Allocate") {
                    performReAllocation()
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedUser == nil || isProcessing)
            }

            if isProcessing {
                HStack {
                    ProgressView()
                        .controlSize(.small)
                    Text("Processing re-allocation...")
                        .appFont(.caption)
                }
            }
        }
        .padding()
        .frame(minWidth: 450, minHeight: 500)
    }

    private func searchUsers() {
        guard !searchText.isEmpty else { return }
        Task {
            isSearching = true
            defer { isSearching = false }
            do {
                users = try await snipeService.getUsers(search: searchText)
            } catch {
                errorMessage = "Failed to search users: \(error.localizedDescription)"
            }
        }
    }

    private func performReAllocation() {
        guard let targetUser = selectedUser else { return }
        Task {
            isProcessing = true
            errorMessage = nil
            defer { isProcessing = false }

            do {
                let noteText = "Re-allocated via FleetMate\(note.isEmpty ? "" : ": \(note)")"
                print("[ReAllocate] Starting: asset=\(asset.id) → user=\(targetUser.id) (\(targetUser.username ?? "?"))")

                // Step 1: Check in the asset only if it is currently assigned to someone
                if asset.assignedTo != nil {
                    print("[ReAllocate] Checking in asset \(asset.id)...")
                    let checkinReq = SnipeCheckinRequest(note: noteText)
                    let checkinResult = try await snipeService.checkinAsset(assetId: asset.id, request: checkinReq)
                    print("[ReAllocate] Checkin: status=\(checkinResult.status) msg=\(checkinResult.messages ?? "nil")")
                    if checkinResult.status == "error" {
                        errorMessage = "Check-in failed: \(checkinResult.messages ?? "Unknown error")"
                        return
                    }
                }

                // Step 2: Check out to new user (checkout_to_type required by Snipe-IT)
                print("[ReAllocate] Checking out asset \(asset.id) to user \(targetUser.id)...")
                let checkoutReq = SnipeCheckoutRequest(
                    assignedUser: targetUser.id,
                    checkoutToType: "user",
                    note: noteText
                )
                let result = try await snipeService.checkoutAsset(assetId: asset.id, request: checkoutReq)
                print("[ReAllocate] Checkout: status=\(result.status) msg=\(result.messages ?? "nil")")

                if result.status == "error" {
                    errorMessage = "Checkout failed: \(result.messages ?? "Unknown error")"
                } else {
                    onComplete(result.payload)
                }
            } catch {
                print("[ReAllocate] Error: \(error)")
                errorMessage = "Re-allocation failed: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Status Badge

struct StatusBadge: View {
    let status: SnipeStatusRef?

    var body: some View {
        let color: Color = {
            switch status?.statusMeta {
            case "deployed": return .green
            case "deployable": return .blue
            case "pending": return .yellow
            case "archived": return .gray
            default: return .secondary
            }
        }()

        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(status?.name ?? "Unknown")
                .appFont(.callout)
        }
    }
}

// MARK: - Column Resize Handle

struct ColumnResizeHandle: View {
    let field: AssetSortField
    @Binding var columnWidths: [AssetSortField: CGFloat]
    @State private var isHovering = false
    @State private var isDragging = false
    @State private var startWidth: CGFloat = 0

    var body: some View {
        Rectangle()
            .fill(isDragging ? Color.accentColor : Color.secondary.opacity(isHovering ? 0.5 : 0.25))
            .frame(width: isDragging ? 2 : 1)
            .frame(maxHeight: .infinity)
            .padding(.horizontal, 4.5)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 4, coordinateSpace: .global)
                    .onChanged { value in
                        if !isDragging {
                            isDragging = true
                            startWidth = columnWidths[field] ?? 90
                        }
                        columnWidths[field] = max(40, startWidth + value.translation.width)
                    }
                    .onEnded { _ in
                        isDragging = false
                        startWidth = 0
                    }
            )
            .onHover { inside in
                isHovering = inside
                if inside { NSCursor.resizeLeftRight.push() }
                else { NSCursor.pop() }
            }
            .frame(width: 10)
    }
}

#if DEBUG
#Preview {
    AssetsView()
        .environmentObject(AppState())
}
#endif
