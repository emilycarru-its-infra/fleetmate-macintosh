import XCTest
import Yams
@testable import FleetMateCore

/// The inventory backend switch, the Ledgine asset source and its mapping into
/// the Snipe-IT shapes the app renders. Ledgine is answered by a fake
/// transport and Snipe-IT is never reached: nothing here calls a live system.
final class LedgineInventoryTests: XCTestCase {

    // MARK: Fixtures

    private func snipeConfig() -> FleetMateConfig {
        var config = FleetMateConfig()
        config.snipeUrl = "https://inventory.example.com"
        config.snipeApiKey = "example-key"
        return config
    }

    private func ledgineConfig(_ backend: String = "ledgine") -> FleetMateConfig {
        var config = snipeConfig()
        config.inventoryBackend = backend
        config.ledgineUrl = "https://ledgine.example.com"
        config.ledgineOidcAudience = "api://00000000-0000-0000-0000-000000000000"
        return config
    }

    /// Records every request and answers from a closure keyed on the call.
    final class FakeTransport: InventoryTransport, @unchecked Sendable {
        struct Call { let method: String; let path: String; let query: [String: [String]]; let body: Data?; let headers: [String: String] }
        let backend: InventoryBackend = .ledgine
        var calls: [Call] = []
        var answer: (Call) -> InventoryApi.Response = { _ in InventoryApi.Response(status: 200, data: Data("[]".utf8)) }

        func perform(_ method: String, path: String, query: [URLQueryItem], body: Data?,
                     headers: [String: String]) async throws -> InventoryApi.Response {
            var q: [String: [String]] = [:]
            for item in query { q[item.name, default: []].append(item.value ?? "") }
            let call = Call(method: method, path: path, query: q, body: body, headers: headers)
            calls.append(call)
            let response = answer(call)
            guard (200..<300).contains(response.status) else {
                throw InventoryApiError.http(status: response.status, body: "")
            }
            return response
        }
    }

    private static func json(_ object: Any, etag: String? = nil, total: Int? = nil) -> InventoryApi.Response {
        InventoryApi.Response(status: 200, data: try! JSONSerialization.data(withJSONObject: object), etag: etag, totalCount: total)
    }

    private static let notFound = InventoryApi.Response(status: 404, data: Data())

    private static func item(number: Int, serial: String? = "SERIAL-0001", tag: String = "LT-0001") -> [String: Any] {
        var item: [String: Any] = [
            "id": "11111111-1111-1111-1111-111111111111",
            "number": number,
            "asset_tag": tag,
            "name": "Example laptop",
            "class": ["id": "22222222-2222-2222-2222-222222222222", "key": "laptop", "name": "Laptop", "url_segment": "device"],
            "status": ["id": "33333333-3333-3333-3333-333333333333", "name": "Deployed", "stage": "in_use", "domain_id": "44444444-4444-4444-4444-444444444444"],
            "model": ["id": "55555555-5555-5555-5555-555555555555", "name": "Example Book 14", "manufacturer": ["name": "Example Co"]],
            "location": ["id": "66666666-6666-6666-6666-666666666666", "name": "Room 101", "path": "Campus / Room 101"],
            "home_location": ["name": "Store room"],
            "assignee": ["id": "77777777-7777-7777-7777-777777777777", "name": "Example Person", "email": "person@example.com", "username": "eperson"],
            "purchase_date": "2024-09-01",
            "warranty_end": "2027-09-01",
            "created_at": "2024-09-02T10:00:00Z",
            "updated_at": "2026-01-05T12:30:00Z",
            "memory_gb": 16,
            "cpu": "Example 8-core",
            "hostname": "example-host",
            "usage": "Assigned",
            "area": "Example area",
            "requestable": false,
            "attributes": ["chassis_colour": "Silver", "empty": ""],
        ]
        item["serial"] = serial
        return item
    }

    // MARK: Backend switch

    func testTheBackendIsReadByName() throws {
        XCTAssertEqual(InventoryBackend.parse(nil), .snipe)
        XCTAssertEqual(InventoryBackend.parse(""), .snipe)
        XCTAssertEqual(InventoryBackend.parse("snipe"), .snipe)
        XCTAssertEqual(InventoryBackend.parse("Snipe-IT"), .snipe)
        XCTAssertEqual(InventoryBackend.parse("snipeit"), .snipe)
        XCTAssertEqual(InventoryBackend.parse("ledgine"), .ledgine)
        XCTAssertEqual(InventoryBackend.parse("  Ledgine "), .ledgine)
        XCTAssertNil(InventoryBackend.parse("other"))
        XCTAssertEqual(InventoryBackend.ledgine.displayName, "Ledgine")

        XCTAssertEqual(try InventoryBackend.configured(ledgineConfig()), .ledgine)
        XCTAssertEqual(try InventoryBackend.configured(snipeConfig()), .snipe)
        var unknown = snipeConfig()
        unknown.inventoryBackend = "other"
        XCTAssertThrowsError(try InventoryBackend.configured(unknown)) { error in
            XCTAssertTrue(error.localizedDescription.contains("ledgine"))
        }
    }

    func testManagedSettingsAreRead() {
        var config = FleetMateConfig()
        FleetMateConfig.apply(credentials: [
            "ledgineUrl": "https://api.example.com", "ledgineOidcAudience": "api://new", "ledgineWebUrl": "https://web.example.com",
        ], into: &config)
        XCTAssertEqual(config.ledgineUrl, "https://api.example.com")
        XCTAssertEqual(config.ledgineOidcAudience, "api://new")
        XCTAssertEqual(config.ledgineWebUrl, "https://web.example.com")
    }

    func testSnipeStaysTheDefaultAndConfigured() {
        let config = snipeConfig()
        XCTAssertEqual(config.selectedInventoryBackend, .snipe)
        XCTAssertTrue(config.usesSnipeInventory)
        XCTAssertTrue(config.isSnipeConfigured)
        XCTAssertTrue(config.isInventoryConfigured)
        XCTAssertTrue(FleetModule.inventory.isConfigured(config))
        XCTAssertNil(SnipeService.notSelectedMessage(config))
        XCTAssertTrue(SnipeService(config: config).isConfigured)
        XCTAssertTrue(InventoryAssetSources.make(config: config) is SnipeService)
        XCTAssertEqual(SnipeService(config: config).webUrl(forAssetId: 5)?.absoluteString, "https://inventory.example.com/hardware/5")
    }

    func testLedgineSelectedTurnsSnipeOff() {
        let config = ledgineConfig()
        XCTAssertFalse(config.usesSnipeInventory)
        XCTAssertFalse(config.isSnipeConfigured, "Snipe-IT must not count as configured with Ledgine selected")
        XCTAssertTrue(config.isLedgineConfigured)
        XCTAssertTrue(config.isInventoryConfigured)
        XCTAssertTrue(FleetModule.inventory.isConfigured(config))

        let snipe = SnipeService(config: config)
        XCTAssertFalse(snipe.isConfigured)
        XCTAssertFalse(snipe.shouldAttemptSso)

        let message = SnipeService.notSelectedMessage(config)
        XCTAssertNotNil(message)
        XCTAssertTrue(message?.contains("not selected") == true)
    }

    func testLedgineNeedsAUrlAndTheAudienceOrAKey() {
        var config = ledgineConfig()
        config.ledgineOidcAudience = nil
        XCTAssertFalse(config.isLedgineConfigured)
        XCTAssertFalse(config.isInventoryConfigured)
        config.ledgineApiKey = "example-scoped-key"
        XCTAssertTrue(config.isLedgineConfigured)
        config.ledgineUrl = nil
        XCTAssertFalse(config.isLedgineConfigured)
    }

    // MARK: No Snipe-IT call with Ledgine selected

    func testSnipeClientRefusesEveryCallBeforeSendingWhenLedgineIsSelected() async {
        let snipe = SnipeService(config: ledgineConfig())
        do {
            _ = try await snipe.getAllAssets()
            XCTFail("A Snipe-IT call went ahead with Ledgine selected")
        } catch {
            XCTAssertEqual(error as? SnipeServiceError, .notSelected)
        }
        do {
            _ = try await snipe.getActivityLog(limit: 5)
            XCTFail("A Snipe-IT call went ahead with Ledgine selected")
        } catch {
            XCTAssertEqual(error as? SnipeServiceError, .notSelected)
        }
    }

    func testLedgineSelectionHandsOutLedgineSourceAndProvider() async {
        let config = ledgineConfig()
        let fake = FakeTransport()
        let source = InventoryAssetSources.make(config: config, snipe: SnipeService(config: snipeConfig()), ledgineTransport: fake)
        XCTAssertFalse(source is SnipeService)
        XCTAssertEqual(source.backend, .ledgine)
        XCTAssertEqual(source.capabilities, .ledgine)
        XCTAssertNil(source.webUrl(forAssetId: 1042), "No web address is configured, so no link is guessed")
        var linked = config
        linked.ledgineWebUrl = "https://assets.example.com/"
        XCTAssertEqual(InventoryAssetSources.make(config: linked, ledgineTransport: fake).webUrl(forAssetId: 1042)?.absoluteString,
                       "https://assets.example.com/lookup?q=1042")

        let provider = InventoryAssetProviders.make(config: config, ledgineTransport: fake)
        let providerId = await provider.providerId
        XCTAssertEqual(providerId, "ledgine")
        let snipeProviderId = await InventoryAssetProviders.make(config: snipeConfig()).providerId
        XCTAssertEqual(snipeProviderId, "snipe")
    }

    func testEveryLedgineReadGoesToLedgineOnly() async throws {
        let fake = FakeTransport()
        fake.answer = { call in
            switch call.path {
            case "items/lookup": return Self.notFound
            case "items/1042": return Self.json(Self.item(number: 1042))
            case "items/1042/events", "events": return Self.json([])
            default: return Self.json([Self.item(number: 1042)])
            }
        }
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        _ = try await source.fetchAllAssets()
        _ = try await source.fetchAsset(id: 1042)
        _ = try await source.fetchAsset(serial: "SERIAL-0001")
        _ = try await source.searchAssets("example", limit: 10)
        _ = try await source.fetchHistory(assetId: 1042)
        _ = try await source.fetchActivity(limit: 50)

        let snipeRoutes = ["hardware", "reports/activity", "statuslabels", "users"]
        for call in fake.calls {
            XCTAssertFalse(snipeRoutes.contains { call.path.hasPrefix($0) }, "Snipe-IT route \(call.path) reached")
        }
        XCTAssertEqual(fake.calls.map(\.path), ["items", "items/1042", "items/lookup", "items", "items/1042/events", "events"])
        XCTAssertEqual(fake.calls.last?.query["subject_type"], ["item"])
    }

    // MARK: Ledgine source

    private static func editable(openLoan: Bool = true) -> [String: Any] {
        var item = item(number: 1042)
        item["domain_id"] = "44444444-4444-4444-4444-444444444444"
        item["class_id"] = "22222222-2222-2222-2222-222222222222"
        if openLoan { item["open_loan"] = ["id": "88888888-8888-8888-8888-888888888888", "checked_out_at": "2026-01-05T12:30:00Z"] }
        return item
    }

    private static func body(_ call: FakeTransport.Call?) -> [String: String] {
        call?.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] } ?? [:]
    }

    func testStatusesAreTheItemsDomainsAndAChangeCarriesItsVersion() async throws {
        let fake = FakeTransport()
        fake.answer = { call in
            switch (call.method, call.path) {
            case ("GET", "statuses"): return Self.json([["id": "status-a", "name": "Deployed"], ["id": "status-b", "name": "Storage"]])
            default: return Self.json(Self.editable(), etag: "W/\"7\"")
            }
        }
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let statuses = try await source.statuses(forAssetId: 1042)
        XCTAssertEqual(statuses.map(\.name), ["Deployed", "Storage"])
        XCTAssertEqual(fake.calls.last?.query["domain"], ["44444444-4444-4444-4444-444444444444"])

        let message = try await source.changeStatus(assetId: 1042, statusId: "status-b")
        XCTAssertNil(message)
        XCTAssertEqual(fake.calls.last?.method, "PATCH")
        XCTAssertEqual(fake.calls.last?.path, "items/1042")
        XCTAssertEqual(fake.calls.last?.headers["If-Match"], "W/\"7\"")
        XCTAssertEqual(Self.body(fake.calls.last), ["status_id": "status-b"])
    }

    func testHandingADeviceOverChecksItInFirstOnlyWhenItIsOut() async throws {
        let shown = try XCTUnwrap(LedgineAssetMapping.asset(from: Self.editable()))
        let person = InventoryPerson(id: "99999999-9999-9999-9999-999999999999", name: "Another Example")
        for out in [true, false] {
            let fake = FakeTransport()
            fake.answer = { _ in Self.json(Self.editable(openLoan: out)) }
            let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
            let message = try await source.reallocate(asset: shown, to: person, note: "Handed over")
            XCTAssertNil(message)
            let posts = fake.calls.filter { $0.method == "POST" }
            XCTAssertEqual(posts.map(\.path), out ? ["items/1042/checkin", "items/1042/checkout"] : ["items/1042/checkout"])
            XCTAssertEqual(Self.body(posts.last), ["person_id": person.id, "note": "Handed over"])
        }
    }

    func testARefusalIsShownInLedginesOwnWords() async throws {
        func said(_ body: String) -> String { LedgineInventoryService.reason(InventoryApiError.http(status: 409, body: body)) }
        XCTAssertEqual(said(#"{"detail": "That item is on loan."}"#), "That item is on loan.")
        XCTAssertEqual(said(#"{"detail": [{"loc": ["body"], "msg": "Field required"}, {"msg": "Too long"}]}"#), "Field required; Too long")
        XCTAssertEqual(said("Bad gateway"), "HTTP 409: Bad gateway")
        XCTAssertEqual(said(#"{"detail": {}}"#), #"HTTP 409: {"detail": {}}"#)
    }

    func testTimesAreShownAsLocalTimes() {
        let zone = TimeZone(identifier: "America/Vancouver")!
        for raw in ["2026-01-05T20:30:00Z", "2026-01-05T20:30:00.123Z", "2026-01-05T20:30:00.123456+00:00"] {
            XCTAssertEqual(LedgineAssetMapping.localTime(raw, in: zone), "2026-01-05 12:30 PM")
        }
        XCTAssertEqual(LedgineAssetMapping.localTime("2026-01-05", in: zone), "2026-01-05")
    }

    func testAFailedCheckInStopsTheHandOver() async throws {
        let shown = try XCTUnwrap(LedgineAssetMapping.asset(from: Self.editable()))
        let fake = FakeTransport()
        fake.answer = { call in
            call.method == "GET" ? Self.json(Self.editable()) : InventoryApi.Response(status: 403, data: Data())
        }
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let message = try await source.reallocate(asset: shown, to: InventoryPerson(id: "p", name: "Example"), note: "")
        XCTAssertTrue(message?.hasPrefix("Check-in failed") == true)
        XCTAssertEqual(fake.calls.map(\.path), ["items/1042", "items/1042/checkin"])
    }

    func testListChoicesComeFromTheClassAndTheDomain() async throws {
        let fake = FakeTransport()
        fake.answer = { call in
            if call.path.hasPrefix("classes/") {
                return Self.json(["fields": [["key": "ownership", "label": "Ownership", "type": "select", "options": ["Owned", "Leased"]],
                                             ["key": "imei2", "label": "IMEI 2", "type": "text"]]])
            }
            if call.path.hasPrefix("domains/") {
                return Self.json(["config": ["item_values": ["usage": ["Assigned", "Shared"], "area": []]]])
            }
            return Self.json(Self.editable())
        }
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let options = try await source.fieldOptions(forAssetId: 1042)
        XCTAssertEqual(options, ["attributes.ownership": ["Owned", "Leased"], "usage": ["Assigned", "Shared"], "lease_usage": ["Assigned", "Shared"]])
        XCTAssertTrue(options.keys.allSatisfy(LedgineAssetMapping.canEdit(field:)), "Every list offered can be written")
    }

    func testPeopleAreSearchedAmongThoseStillActive() async throws {
        let fake = FakeTransport()
        fake.answer = { _ in Self.json([["id": "p1", "name": "Example Person", "username": "eperson", "department": "Library"]]) }
        let people = try await LedgineInventoryService(config: ledgineConfig(), transport: fake).searchPeople("example")
        XCTAssertEqual(people, [InventoryPerson(id: "p1", name: "Example Person", username: "eperson", department: "Library")])
        XCTAssertEqual(fake.calls.last?.path, "people")
        XCTAssertEqual(fake.calls.last?.query["active"], ["true"])
    }

    func testAllAssetsReadsEveryPage() async throws {
        let fake = FakeTransport()
        fake.answer = { call in
            let offset = Int(call.query["offset"]?.first ?? "0") ?? 0
            let count = offset == 0 ? LedgineInventoryService.pageSize : 3
            return Self.json((0..<count).map { Self.item(number: offset + $0 + 1) })
        }
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let assets = try await source.fetchAllAssets()
        XCTAssertEqual(assets.count, LedgineInventoryService.pageSize + 3)
        XCTAssertEqual(fake.calls.map { $0.query["offset"]?.first }, ["0", "500"])
        XCTAssertEqual(fake.calls.first?.query["limit"], ["500"])
    }

    func testTheInventoryTabAsksLedgineForItsClassesOnly() async throws {
        let fake = FakeTransport()
        fake.answer = { call in
            guard call.path == "items" else {
                return Self.json([["id": "c-laptop", "name": "Laptop"], ["id": "c-port", "name": "Network port"],
                                  ["id": "c-display", "name": "Display"], ["id": "c-tablet", "name": "Graphics Tablet"],
                                  ["id": "c-lower", "name": "desktop"], ["id": "c-desktop", "name": "Desktop"],
                                  ["id": "c-laptop-2", "name": "Laptop"]])
            }
            let offset = Int(call.query["offset"]?.first ?? "0") ?? 0
            return Self.json((0..<(offset == 0 ? LedgineInventoryService.pageSize : 2)).map { Self.item(number: offset + $0 + 1) })
        }
        let assets = try await LedgineInventoryService(config: ledgineConfig(), transport: fake).fetchInventoryAssets()
        XCTAssertEqual(assets.count, LedgineInventoryService.pageSize + 2)
        XCTAssertEqual(fake.calls.map(\.path), ["classes", "items", "items"])
        for call in fake.calls.dropFirst() {
            XCTAssertEqual(call.query["class"], ["c-laptop", "c-display", "c-desktop", "c-laptop-2"])
        }
    }

    func testTheInventoryTabNeverFallsBackToEveryAsset() async {
        let fake = FakeTransport()
        fake.answer = { _ in Self.json([["id": "c-port", "name": "Network port"]]) }
        do {
            _ = try await LedgineInventoryService(config: ledgineConfig(), transport: fake).fetchInventoryAssets()
            XCTFail("No class matched, yet assets were returned")
        } catch {
            XCTAssertEqual(fake.calls.map(\.path), ["classes"], "Items were never requested")
        }
    }

    func testLookupByTagAndMissingSerial() async throws {
        let fake = FakeTransport()
        fake.answer = { call in
            call.query["tag"] != nil ? Self.json(Self.item(number: 7, tag: "LT-0007")) : Self.notFound
        }
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let byTag = try await source.fetchAsset(tag: "LT-0007")
        XCTAssertEqual(byTag?.id, 7)
        XCTAssertEqual(fake.calls.last?.path, "items/lookup")
        XCTAssertEqual(fake.calls.last?.query["tag"], ["LT-0007"])
        let bySerial = try await source.fetchAsset(serial: "NOPE")
        XCTAssertNil(bySerial)
    }

    func testDeviceLookupTriesSerialThenTagThenSearch() async throws {
        let fake = FakeTransport()
        fake.answer = { call in
            if call.path == "items/lookup" { return call.query["tag"] != nil ? Self.json(Self.item(number: 9)) : Self.notFound }
            return Self.json([])
        }
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let asset = try await InventoryAssetLookup.find("LT-0009", in: source)
        XCTAssertEqual(asset?.id, 9)
        XCTAssertEqual(fake.calls.map { $0.query.keys.sorted() }, [["serial"], ["tag"]])
    }

    // MARK: Mapping

    func testItemMapsIntoTheAssetShape() throws {
        let asset = try XCTUnwrap(LedgineAssetMapping.asset(from: Self.item(number: 1042)))
        XCTAssertEqual(asset.id, 1042)
        XCTAssertEqual(asset.assetTag, "LT-0001")
        XCTAssertEqual(asset.serial, "SERIAL-0001")
        XCTAssertEqual(asset.name, "Example laptop")
        XCTAssertEqual(asset.model?.name, "Example Book 14")
        XCTAssertEqual(asset.manufacturer?.name, "Example Co")
        XCTAssertEqual(asset.category?.name, "Laptop")
        XCTAssertEqual(asset.statusLabel?.name, "Deployed")
        XCTAssertEqual(asset.statusLabel?.statusMeta, "deployed")
        XCTAssertEqual(asset.location?.name, "Room 101")
        XCTAssertEqual(asset.rtdLocation?.name, "Store room")
        XCTAssertEqual(asset.assignedTo?.name, "Example Person")
        XCTAssertEqual(asset.assignedTo?.email, "person@example.com")
        XCTAssertEqual(asset.assignedTo?.type, "user")
        XCTAssertEqual(asset.purchaseDate?.value, "2024-09-01")
        XCTAssertEqual(asset.warrantyExpires?.value, "2027-09-01")
        XCTAssertEqual(asset.updatedAt?.value, "2026-01-05T12:30:00Z")
        XCTAssertEqual(asset.usage, "Assigned")
        XCTAssertEqual(asset.area, "Example area")
        XCTAssertEqual(asset.requestable, false)
        XCTAssertNil(asset.image, "Ledgine's model image needs its sign-in, so it is not shown")

        let memory = try XCTUnwrap(asset.customFieldByName("Memory (GB)"))
        XCTAssertEqual(memory.value, "16")
        XCTAssertEqual(memory.field, "memory_gb")
        XCTAssertEqual(memory.fieldGroup, "specs")
        XCTAssertEqual(asset.customFieldByName("CPU")?.field, "cpu")
        XCTAssertEqual(asset.customFieldByName("Hostname")?.fieldGroup, "networking")
        XCTAssertEqual(asset.customFieldByName("Chassis Colour")?.field, "attributes.chassis_colour")
        XCTAssertNil(asset.customFieldByName("Empty"), "An empty attribute is not shown as a value")
    }

    func testItemWithoutAnAssigneeOrModelLeavesThemEmpty() throws {
        var item = Self.item(number: 3, serial: nil)
        item["assignee"] = NSNull()
        item["model"] = NSNull()
        item["status"] = ["name": "Ready", "stage": "in_stock"]
        let asset = try XCTUnwrap(LedgineAssetMapping.asset(from: item))
        XCTAssertNil(asset.assignedTo)
        XCTAssertNil(asset.model)
        XCTAssertNil(asset.manufacturer)
        XCTAssertNil(asset.serial)
        XCTAssertEqual(asset.statusLabel?.statusMeta, "deployable")
    }

    func testAnythingCheckedOutIsDeployedAsInSnipe() throws {
        var item = Self.item(number: 4)
        item["assignee"] = NSNull()
        item["status"] = ["name": "Active", "stage": "in_stock"]
        let loans: [([String: Any], String, String)] = [
            (["person": ["name": "Example Person"]], "Example Person", "user"),
            (["person": NSNull(), "location": ["name": "Room 101"]], "Room 101", "location"),
            (["location": NSNull(), "target_item": ["asset_tag": "EXAMPLE-002"]], "EXAMPLE-002", "asset"),
        ]
        for (loan, name, type) in loans {
            item["open_loan"] = loan
            let asset = try XCTUnwrap(LedgineAssetMapping.asset(from: item))
            XCTAssertEqual(asset.assignedTo?.name, name)
            XCTAssertEqual(asset.assignedTo?.type, type)
            XCTAssertEqual(asset.statusLabel?.statusMeta, "deployed")
            XCTAssertEqual(asset.statusLabel?.name, "Active", "The status keeps its own name")
        }
        item["open_loan"] = NSNull()
        let free = try XCTUnwrap(LedgineAssetMapping.asset(from: item))
        XCTAssertNil(free.assignedTo)
        XCTAssertEqual(free.statusLabel?.statusMeta, "deployable")
    }

    func testItemWithoutANumberIsSkipped() {
        var item = Self.item(number: 1)
        item.removeValue(forKey: "number")
        XCTAssertNil(LedgineAssetMapping.asset(from: item))
    }

    func testStagesMapToSnipeStatusMeta() {
        XCTAssertEqual(LedgineAssetMapping.statusMeta(forStage: "in_stock"), "deployable")
        XCTAssertEqual(LedgineAssetMapping.statusMeta(forStage: "in_use"), "deployed")
        XCTAssertEqual(LedgineAssetMapping.statusMeta(forStage: "ordered"), "pending")
        XCTAssertEqual(LedgineAssetMapping.statusMeta(forStage: "in_repair"), "undeployable")
        for stage in ["retired", "disposed", "lost"] {
            XCTAssertEqual(LedgineAssetMapping.statusMeta(forStage: stage), "archived")
        }
        XCTAssertNil(LedgineAssetMapping.statusMeta(forStage: "something-new"))
    }

    func testEventMapsIntoAHistoryRow() throws {
        let event: [String: Any] = [
            "id": 501,
            "type": "item.status_changed",
            "occurred_at": "2026-01-05T12:30:00Z",
            "actor_kind": "person",
            "actor": ["id": "77777777-7777-7777-7777-777777777777", "name": "Example Person"],
            "subject_type": "item",
            "subject_id": "11111111-1111-1111-1111-111111111111",
            "data": ["status": ["Ready", "Deployed"], "note": "Handed over", "ignored": ["nested": true]],
            "target": ["kind": "person", "id": "88888888-8888-8888-8888-888888888888", "name": "Other Person"],
        ]
        let row = try XCTUnwrap(LedgineAssetMapping.historyEntry(from: event))
        XCTAssertEqual(row.id, 501)
        XCTAssertEqual(row.actionType, "status changed")
        XCTAssertEqual(row.createdBy?.name, "Example Person")
        XCTAssertEqual(row.target?.name, "Other Person")
        XCTAssertEqual(row.target?.type, "user")
        XCTAssertEqual(row.when?.value, "2026-01-05T12:30:00Z")
        XCTAssertEqual(row.changes, [
            SnipeFieldChange(field: "Note", old: "", new: "Handed over"),
            SnipeFieldChange(field: "Status", old: "Ready", new: "Deployed"),
        ])
    }

    func testEventMapsIntoAnActivityRow() throws {
        let event: [String: Any] = [
            "id": 9, "type": "item.checked_out", "occurred_at": "2026-01-05T12:30:00Z",
            "actor_kind": "system", "subject_type": "item", "subject_name": "LT-0001 · Example laptop",
            "item": ["id": "11111111-1111-1111-1111-111111111111", "number": 1042, "asset_tag": "LT-0001"],
            "data": [String: Any](),
        ]
        let row = try XCTUnwrap(LedgineAssetMapping.activity(from: event))
        XCTAssertEqual(row.id, 9)
        XCTAssertEqual(row.actionType, "checked out")
        XCTAssertEqual(row.admin?.name, "Ledgine")
        XCTAssertEqual(row.item?.id, 1042)
        XCTAssertEqual(row.item?.type, "asset")
        XCTAssertEqual(row.item?.name, "LT-0001 · Example laptop")
        XCTAssertEqual(row.createdAt?.value, "2026-01-05T12:30:00Z")
    }

    // MARK: Field edits

    func testPatchBodies() throws {
        XCTAssertEqual(LedgineAssetMapping.patchBody(field: "serial", value: " SERIAL-NEW ")?["serial"] as? String, "SERIAL-NEW")
        XCTAssertEqual(LedgineAssetMapping.patchBody(field: "memory_gb", value: "32")?["memory_gb"] as? Int, 32)
        XCTAssertNil(LedgineAssetMapping.patchBody(field: "memory_gb", value: "lots"))
        XCTAssertTrue(LedgineAssetMapping.patchBody(field: "notes", value: "")?["notes"] is NSNull)
        XCTAssertEqual(LedgineAssetMapping.patchBody(field: "lease_usage", value: "Shared")?["usage"] as? String, "Shared")
        let attributes = LedgineAssetMapping.patchBody(field: "attributes.chassis_colour", value: "Black")?["attributes"] as? [String: Any]
        XCTAssertEqual(attributes?["chassis_colour"] as? String, "Black")
        XCTAssertNil(LedgineAssetMapping.patchBody(field: "asset_tag", value: ""), "Ledgine refuses to clear a tag")
        XCTAssertNil(LedgineAssetMapping.patchBody(field: "_snipeit_mac_address_1", value: "x"))
        XCTAssertNil(LedgineAssetMapping.patchBody(field: "status_id", value: "x"))
        XCTAssertTrue(LedgineAssetMapping.canEdit(field: "hostname"))
        XCTAssertFalse(LedgineAssetMapping.canEdit(field: "purchase_cost"))
    }

    func testFieldEditSendsTheETagAsIfMatch() async throws {
        let fake = FakeTransport()
        fake.answer = { _ in Self.json(Self.item(number: 1042), etag: "\"v7\"") }
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let failure = try await source.updateField(assetId: 1042, field: "serial", value: "SERIAL-NEW")
        XCTAssertNil(failure)
        XCTAssertEqual(fake.calls.map(\.method), ["GET", "PATCH"])
        XCTAssertEqual(fake.calls.map(\.path), ["items/1042", "items/1042"])
        let patch = try XCTUnwrap(fake.calls.last)
        XCTAssertEqual(patch.headers["If-Match"], "\"v7\"")
        let body = try XCTUnwrap(patch.body.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(body["serial"] as? String, "SERIAL-NEW")
        XCTAssertEqual(body.count, 1)
    }

    func testFieldEditWithoutAnETagSendsNothing() async throws {
        let fake = FakeTransport()
        fake.answer = { _ in Self.json(Self.item(number: 1042)) }
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let failure = try await source.updateField(assetId: 1042, field: "serial", value: "SERIAL-NEW")
        XCTAssertNotNil(failure)
        XCTAssertEqual(fake.calls.map(\.method), ["GET"])
    }

    func testUneditableFieldIsRefusedWithoutARequest() async throws {
        let fake = FakeTransport()
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let failure = try await source.updateField(assetId: 1042, field: "purchase_cost", value: "100")
        XCTAssertNotNil(failure)
        XCTAssertTrue(fake.calls.isEmpty)
    }

    // MARK: Wipe targeting (lookups only; the wipe itself is never run)

    private static let roomId = "aaaaaaaa-0000-0000-0000-000000000002"
    private static let childId = "aaaaaaaa-0000-0000-0000-000000000003"
    private static let modelId = "bbbbbbbb-0000-0000-0000-000000000001"

    private static func location(_ id: String, _ name: String, _ path: String) -> [String: Any] {
        ["id": id, "name": name, "path": path]
    }

    private static func target(number: Int, serial: String?, stage: String? = "in_use", group: String? = nil, at locationId: String = roomId) -> [String: Any] {
        var row = item(number: number, serial: serial)
        row["location"] = ["id": locationId, "name": "Room 101", "path": "Campus / Room 101"]
        var status = row["status"] as! [String: Any]
        status["stage"] = stage
        status["group"] = group
        row["status"] = status
        return row
    }

    /// Answers locations, models and items from fixed lists, paged by limit and offset.
    private func wipeFake(locations: [[String: Any]] = [], models: [[String: Any]] = [],
                          items: [[String: Any]] = [], failOn: ((FakeTransport.Call) -> Bool)? = nil) -> FakeTransport {
        let fake = FakeTransport()
        fake.answer = { call in
            if failOn?(call) == true { return InventoryApi.Response(status: 500, data: Data()) }
            let rows: [[String: Any]]
            switch call.path {
            case "locations": rows = locations
            case "models": rows = models
            case "items": rows = items
            default:
                if call.path.hasPrefix("locations/") {
                    let id = String(call.path.dropFirst("locations/".count))
                    return locations.first { ($0["id"] as? String) == id }.map { Self.json($0) } ?? Self.notFound
                }
                return Self.notFound
            }
            let limit = Int(call.query["limit"]?.first ?? "") ?? rows.count
            let offset = Int(call.query["offset"]?.first ?? "") ?? 0
            let page = Array(rows.dropFirst(offset).prefix(limit))
            return Self.json(page, total: rows.count)
        }
        return fake
    }

    private func targets(_ lookup: InventoryTargetLookup, file: StaticString = #filePath, line: UInt = #line) -> InventoryTargets? {
        guard case .targets(let found) = lookup else {
            XCTFail("Expected targets, got \(lookup)", file: file, line: line)
            return nil
        }
        return found
    }

    func testWipeTargetsTakeTheOneExactNameAmongPartialMatches() async throws {
        let fake = wipeFake(
            locations: [
                Self.location("aaaaaaaa-0000-0000-0000-000000000001", "Room 1010", "Campus / Room 1010"),
                Self.location(Self.roomId, "Room 101", "Campus / Room 101"),
            ],
            models: [["id": Self.modelId, "name": "Example Book 14", "manufacturer": ["name": "Example Co"]]],
            items: [Self.target(number: 1, serial: "SERIAL-0001"), Self.target(number: 2, serial: nil),
                    Self.target(number: 3, serial: "SERIAL-0003")])
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let found = targets(try await source.targetSerials(location: "room 101", model: "example book 14"))
        XCTAssertEqual(found, InventoryTargets(serials: ["SERIAL-0001", "SERIAL-0003"], skippedWithoutSerial: 1,
                                               locationPath: "Campus / Room 101", modelName: "Example Book 14"))
        XCTAssertEqual(fake.calls.map(\.path), ["locations", "models", "items"])
        XCTAssertEqual(fake.calls[0].query["q"], ["room 101"])
        XCTAssertEqual(fake.calls[2].query["location"], [Self.roomId])
        XCTAssertEqual(fake.calls[2].query["model"], [Self.modelId])
    }

    func testWipeTargetsMatchTheFullPathExactly() async throws {
        let fake = wipeFake(
            locations: [
                Self.location("aaaaaaaa-0000-0000-0000-000000000001", "Room 101", "North campus / Room 101"),
                Self.location(Self.roomId, "Room 101", "Campus / Room 101"),
            ],
            items: [Self.target(number: 1, serial: "SERIAL-0001")])
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let found = targets(try await source.targetSerials(location: "CAMPUS / ROOM 101", model: nil))
        XCTAssertEqual(found?.locationPath, "Campus / Room 101")
        XCTAssertEqual(fake.calls.last?.query["location"], [Self.roomId])
    }

    func testWipeTargetsSelectNothingWhenTwoLocationsMatchExactly() async throws {
        let fake = wipeFake(locations: [
            Self.location("aaaaaaaa-0000-0000-0000-000000000001", "Room 101", "North campus / Room 101"),
            Self.location(Self.roomId, "Room 101", "Campus / Room 101"),
            Self.location("aaaaaaaa-0000-0000-0000-000000000004", "Room 1010", "Campus / Room 1010"),
        ])
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let result = try await source.targetSerials(location: "Room 101", model: nil)
        XCTAssertEqual(result, .ambiguousLocation("Room 101", candidates: ["North campus / Room 101", "Campus / Room 101"]))
        XCTAssertFalse(fake.calls.contains { $0.path == "items" }, "Nothing is selected on an ambiguous name")
    }

    func testWipeTargetsNeverFallBackToAPartialMatch() async throws {
        let rows = (0..<15).map { Self.location(String(format: "aaaaaaaa-0000-0000-0000-%012d", $0 + 100), "Room 10\($0)", "Campus / Room 10\($0)") }
        let fake = wipeFake(locations: rows)
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let result = try await source.targetSerials(location: "Room 1", model: nil)
        guard case .noLocation(let value, let candidates) = result else { return XCTFail("Expected no match, got \(result)") }
        XCTAssertEqual(value, "Room 1")
        XCTAssertEqual(candidates.count, InventoryTargetLookup.candidateLimit, "Candidates are capped at ten")
        XCTAssertEqual(candidates.first, "Campus / Room 100", "Candidates show the full path")
        XCTAssertFalse(fake.calls.contains { $0.path == "items" })
    }

    func testWipeTargetsFindAnExactMatchOnALaterSearchPage() async throws {
        var rows = (0..<500).map { Self.location(String(format: "aaaaaaaa-0000-0000-0000-%012d", $0 + 1000), "Lab \($0)", "Campus / Lab \($0)") }
        rows.append(Self.location(Self.roomId, "Lab", "Campus / Lab"))
        let fake = wipeFake(locations: rows, items: [Self.target(number: 1, serial: "SERIAL-0001")])
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let found = targets(try await source.targetSerials(location: "Lab", model: nil))
        XCTAssertEqual(found?.serials, ["SERIAL-0001"])
        XCTAssertEqual(fake.calls.filter { $0.path == "locations" }.map { $0.query["offset"] ?? [] }, [["0"], ["500"]])
        XCTAssertEqual(fake.calls.last?.query["location"], [Self.roomId])
    }

    func testWipeTargetsMatchModelsByNameNotManufacturer() async throws {
        let fake = wipeFake(models: [
            ["id": "bbbbbbbb-0000-0000-0000-000000000009", "name": "Example Desk 1", "manufacturer": ["name": "Example Book"]],
        ])
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let result = try await source.targetSerials(location: nil, model: "Example Book")
        XCTAssertEqual(result, .noModel("Example Book", candidates: ["Example Desk 1 (Example Book)"]))
        XCTAssertFalse(fake.calls.contains { $0.path == "items" }, "A manufacturer-only match selects nothing")

        let two = wipeFake(models: [
            ["id": "bbbbbbbb-0000-0000-0000-000000000001", "name": "Example Book", "manufacturer": ["name": "Example Co"]],
            ["id": "bbbbbbbb-0000-0000-0000-000000000002", "name": "example book", "manufacturer": ["name": "Other Co"]],
        ])
        let ambiguous = try await LedgineInventoryService(config: ledgineConfig(), transport: two)
            .targetSerials(location: nil, model: "Example Book")
        XCTAssertEqual(ambiguous, .ambiguousModel("Example Book", candidates: ["Example Book (Example Co)", "example book (Other Co)"]))
    }

    func testWipeTargetsKeepOnlyTheExactLocationNotItsChildren() async throws {
        let fake = wipeFake(
            locations: [Self.location(Self.roomId, "Building A", "Campus / Building A")],
            items: [Self.target(number: 1, serial: "SERIAL-0001"),
                    Self.target(number: 2, serial: "SERIAL-0002", at: Self.childId),
                    Self.target(number: 3, serial: "SERIAL-0003", at: Self.childId)])
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let found = targets(try await source.targetSerials(location: "Campus / Building A", model: nil))
        XCTAssertEqual(found?.serials, ["SERIAL-0001"])
        XCTAssertEqual(found?.leftOutChildLocations, 2)
        XCTAssertEqual(found?.locationPath, "Campus / Building A")
    }

    func testWipeTargetsLeaveOutRetiredDisposedAndLostItems() async throws {
        let fake = wipeFake(models: [["id": Self.modelId, "name": "Example Book 14"]], items: [
            Self.target(number: 1, serial: "SERIAL-0001"),
            Self.target(number: 2, serial: "SERIAL-0002", stage: "retired"),
            Self.target(number: 3, serial: "SERIAL-0003", stage: "disposed"),
            Self.target(number: 4, serial: "SERIAL-0004", stage: "lost"),
            Self.target(number: 5, serial: "SERIAL-0005", stage: nil),
            Self.target(number: 6, serial: "SERIAL-0006", stage: "in_stock"),
        ])
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let found = targets(try await source.targetSerials(location: nil, model: "Example Book 14"))
        XCTAssertEqual(found?.serials, ["SERIAL-0001", "SERIAL-0006"])
        XCTAssertEqual(found?.leftOutRetired, 4)
        XCTAssertEqual(found?.leftOutChildLocations, 0, "Without a location nothing is left out for place")
    }

    func testWipeTargetsLeaveOutStoredItemsAndStagesItDoesNotKnow() async throws {
        let fake = wipeFake(models: [["id": Self.modelId, "name": "Example Book 14"]], items: [
            Self.target(number: 1, serial: "SERIAL-0001", stage: "in_stock", group: "Active"),
            Self.target(number: 2, serial: "SERIAL-0002", stage: "in_stock", group: "Storage"),
            Self.target(number: 3, serial: "SERIAL-0003", stage: "in_stock", group: "Archived"),
            Self.target(number: 4, serial: "SERIAL-0004", stage: "in_stock", group: "storage"),
            Self.target(number: 5, serial: "SERIAL-0005", stage: "a_later_stage", group: "Active"),
        ])
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let found = targets(try await source.targetSerials(location: nil, model: "Example Book 14"))
        XCTAssertEqual(found?.serials, ["SERIAL-0001"])
        XCTAssertEqual(found?.leftOutRetired, 4)
    }

    func testWipeTargetsReturnNothingWhenAnItemsPageFails() async throws {
        let rows = (0..<700).map { Self.target(number: $0, serial: "SERIAL-\($0)") }
        let fake = wipeFake(locations: [Self.location(Self.roomId, "Room 101", "Campus / Room 101")], items: rows,
                            failOn: { $0.path == "items" && $0.query["offset"] == ["500"] })
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        do {
            let result = try await source.targetSerials(location: "Room 101", model: nil)
            XCTFail("A failed page must not return targets, got \(result)")
        } catch {}
        XCTAssertEqual(fake.calls.filter { $0.path == "items" }.count, 2)
    }

    func testWipeTargetsReturnNothingWhenASearchPageFails() async throws {
        let rows = (0..<600).map { Self.location(String(format: "aaaaaaaa-0000-0000-0000-%012d", $0 + 1000), "Lab \($0)", "Campus / Lab \($0)") }
        let fake = wipeFake(locations: rows, items: [Self.target(number: 1, serial: "SERIAL-0001")],
                            failOn: { $0.path == "locations" && $0.query["offset"] == ["500"] })
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        do {
            _ = try await source.targetSerials(location: "Lab 1", model: nil)
            XCTFail("A failed search page must not select anything")
        } catch {}
        XCTAssertFalse(fake.calls.contains { $0.path == "items" })
    }

    func testWipeTargetsReadAUuidDirectly() async throws {
        let fake = wipeFake(locations: [Self.location(Self.roomId, "Room 101", "Campus / Room 101")],
                            items: [Self.target(number: 1, serial: "SERIAL-0001")])
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let found = targets(try await source.targetSerials(location: Self.roomId, model: nil))
        XCTAssertEqual(fake.calls.map(\.path), ["locations/\(Self.roomId)", "items"], "An id needs no search")
        XCTAssertEqual(found?.locationPath, "Campus / Room 101")

        let unknown = try await source.targetSerials(location: "aaaaaaaa-0000-0000-0000-000000000099", model: nil)
        XCTAssertEqual(unknown, .noLocation("aaaaaaaa-0000-0000-0000-000000000099", candidates: []))
    }

    func testAFailedLedgineLookupStopsTheWipeButSnipeCarriesOn() {
        let none = InventoryTargetLookup.noLocation("Nowhere", candidates: ["Campus / Nowhere else"])
        let ledgine = none.failure(backend: .ledgine)
        XCTAssertEqual(ledgine?.stopsWipe, true, "Ledgine stops even when serials or a file were given too")
        XCTAssertEqual(ledgine?.candidates, ["Campus / Nowhere else"])
        XCTAssertTrue(ledgine?.message.contains("exactly matches 'Nowhere'") == true)
        for lookup in [InventoryTargetLookup.ambiguousLocation("x", candidates: []), .noModel("x", candidates: []),
                       .ambiguousModel("x", candidates: [])] {
            XCTAssertEqual(lookup.failure(backend: .ledgine)?.stopsWipe, true)
        }
        let snipe = InventoryTargetLookup.noLocation("Nowhere", candidates: []).failure(backend: .snipe)
        XCTAssertEqual(snipe, .init(message: "No Snipe-IT location matches 'Nowhere'", candidates: [], stopsWipe: false))
        XCTAssertNil(InventoryTargetLookup.targets(InventoryTargets(serials: [])).failure(backend: .ledgine))
    }

    // MARK: Status and sign-in

    func testStatusCountsUseTheTotalCount() async throws {
        let fake = FakeTransport()
        fake.answer = { call in
            let stages = call.query["stage"] ?? []
            let total: Int
            switch (call.path, stages) {
            case ("locations", _): total = 12
            case (_, ["in_use"]): total = 40
            case (_, ["in_stock"]): total = 8
            case (_, ["retired", "disposed", "lost"]): total = 2
            default: total = 50
            }
            return Self.json([Any](), total: total)
        }
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let counts = try await source.statusCounts()
        XCTAssertEqual(counts, .init(total: 50, inUse: 40, inStock: 8, retired: 2, locations: 12))
        XCTAssertTrue(fake.calls.allSatisfy { $0.query["limit"] == ["1"] })
    }

    func testSignedInPersonReadsMe() async throws {
        let fake = FakeTransport()
        fake.answer = { _ in Self.json(["person": ["id": "77777777-7777-7777-7777-777777777777", "name": "Example Person"],
                                        "platform_admin": false, "oversight": false, "domains": [Any]()]) }
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let who = try await source.signedInPerson()
        XCTAssertEqual(who, "Example Person")
        XCTAssertEqual(fake.calls.map(\.path), ["me"])
    }

    func testUnconfiguredLedgineThrowsInsteadOfCalling() async {
        var config = ledgineConfig()
        config.ledgineUrl = nil
        let source = LedgineInventoryService(config: config)
        XCTAssertFalse(source.isConfigured)
        do {
            _ = try await source.fetchAllAssets()
            XCTFail("An unconfigured Ledgine source returned assets")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Ledgine"))
        }
    }

    // MARK: Provider and sign-in model

    func testProviderListsReferenceData() async throws {
        let fake = FakeTransport()
        fake.answer = { call in
            switch call.path {
            case "statuses": return Self.json([["id": "s1", "name": "Ready", "stage": "in_stock"], ["id": "s2", "name": "Gone", "stage": "disposed"]])
            case "classes": return Self.json([["id": "c1", "name": "Laptop", "key": "laptop"]])
            case "locations": return Self.json([["id": "l1", "name": "Room 101", "city": "Example City"]])
            default: return Self.json([Self.item(number: 1), Self.item(number: 2)])
            }
        }
        let provider = LedgineAssetProvider(config: ledgineConfig(), transport: fake)
        let statuses = try await provider.listStatuses()
        XCTAssertEqual(statuses.map(\.type), [.deployable, .archived])
        let classes = try await provider.listCategories()
        XCTAssertEqual(classes.first?.type, "laptop")
        let locations = try await provider.listLocations()
        XCTAssertEqual(locations.first?.address, "Example City")
        let assets = try await provider.listAssets(filter: AssetFilter(limit: 1))
        XCTAssertEqual(assets.count, 1)
        XCTAssertEqual(assets.first?.provider, "ledgine")
        XCTAssertNil(assets.first?.externalUrl)
    }

    func testLedgineSignInIsItsOwnSystem() {
        XCTAssertEqual(AuthSystemId.ledgine.displayName, "Ledgine")
        XCTAssertEqual(AuthSystemId.ledgine.category, .inventory)
        let config = ledgineConfig()
        XCTAssertEqual(AuthProviderGrouping.provider(for: .ledgine, config: config), .browserSso)
        XCTAssertEqual(AuthProviderGrouping.methodDescription(for: .ledgine, config: config), "OIDC bearer")
    }

    func testAgentContextUsesTheInventoryCommandOnLedgine() throws {
        let asset = try XCTUnwrap(LedgineAssetMapping.asset(from: Self.item(number: 1042)))
        let context = AgentContext.asset(asset, webBase: "https://inventory.example.com", backend: .ledgine)
        XCTAssertEqual(context.url, "https://inventory.example.com/lookup?q=1042")
        XCTAssertNil(AgentContext.asset(asset, webBase: nil, backend: .ledgine).url)
        XCTAssertEqual(context.source, "Ledgine")
        XCTAssertTrue(context.markdown.contains("fleetmate inventory assets find-tag --id LT-0001"))
        XCTAssertFalse(context.markdown.contains("fleetmate snipe"))
    }

    // MARK: What a Ledgine request needs beyond Snipe-IT's

    private static func domains(_ slugs: [String]) -> [[String: Any]] {
        slugs.enumerated().map { index, slug in
            ["id": "0000000\(index)-0000-4000-8000-000000000000", "slug": slug, "name": "The \(slug)"]
        }
    }

    func testAListIsReadInTheOnlyDomainThePersonSees() async throws {
        let api = FakeTransport()
        api.answer = { _ in Self.json(Self.domains(["lab"])) }
        let path = try await LedgineRequest.fillDomain("deployment-waves?domain_id={domain}", query: [], name: nil, api)
        XCTAssertEqual(path, "deployment-waves?domain_id=00000000-0000-4000-8000-000000000000")
        XCTAssertEqual(api.calls.map(\.path), ["domains"])
    }

    func testSeveralDomainsNeedOneNamed() async throws {
        let api = FakeTransport()
        api.answer = { _ in Self.json(Self.domains(["lab", "press"])) }
        do {
            _ = try await LedgineRequest.domainId(nil, api)
            XCTFail("A domain was guessed")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("lab, press"), error.localizedDescription)
        }
        let bySlug = try await LedgineRequest.domainId("Press", api)
        let byName = try await LedgineRequest.domainId("the lab", api)
        XCTAssertEqual(bySlug, "00000001-0000-4000-8000-000000000000")
        XCTAssertEqual(byName, "00000000-0000-4000-8000-000000000000")
        do {
            _ = try await LedgineRequest.domainId("other", api)
            XCTFail("An unknown domain was accepted")
        } catch { XCTAssertTrue(error.localizedDescription.contains("other")) }
    }

    func testADomainGivenAsAQueryIsLeftAlone() async throws {
        let api = FakeTransport()
        let path = try await LedgineRequest.fillDomain(
            "lease-buyouts?domain_id={domain}", query: [URLQueryItem(name: "domain_id", value: "x")], name: nil, api)
        XCTAssertEqual(path, "lease-buyouts")
        XCTAssertTrue(api.calls.isEmpty)
    }

    func testAChangeCarriesTheVersionOrIsNotMade() async throws {
        let api = FakeTransport()
        api.answer = { _ in Self.json([:] as [String: Any], etag: "W/\"a-3\"") }
        let headers = try await LedgineRequest.versionHeaders("maintenances/a", api)
        XCTAssertEqual(headers, ["If-Match": "W/\"a-3\""])
        api.answer = { _ in Self.json([:] as [String: Any]) }
        do {
            _ = try await LedgineRequest.versionHeaders("maintenances/a", api)
            XCTFail("A change without a version was allowed")
        } catch { XCTAssertTrue(error.localizedDescription.contains("nothing was changed")) }
    }
}
