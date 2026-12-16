import XCTest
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
        config.cellarumUrl = "https://ledgine.example.com"
        config.cellarumOidcAudience = "api://00000000-0000-0000-0000-000000000000"
        return config
    }

    /// Records every request and answers from a closure keyed on the call.
    final class FakeTransport: InventoryTransport, @unchecked Sendable {
        struct Call { let method: String; let path: String; let query: [String: [String]]; let body: Data?; let headers: [String: String] }
        let backend: InventoryBackend = .cellarum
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

    func testBackendAcceptsLedgineAsAnAliasOfCellarum() throws {
        XCTAssertEqual(InventoryBackend.parse(nil), .snipe)
        XCTAssertEqual(InventoryBackend.parse(""), .snipe)
        XCTAssertEqual(InventoryBackend.parse("snipe"), .snipe)
        XCTAssertEqual(InventoryBackend.parse("Snipe-IT"), .snipe)
        XCTAssertEqual(InventoryBackend.parse("snipeit"), .snipe)
        XCTAssertEqual(InventoryBackend.parse("cellarum"), .cellarum)
        XCTAssertEqual(InventoryBackend.parse("ledgine"), .cellarum)
        XCTAssertEqual(InventoryBackend.parse("  Ledgine "), .cellarum)
        XCTAssertNil(InventoryBackend.parse("other"))
        XCTAssertEqual(InventoryBackend.cellarum.displayName, "Ledgine")

        XCTAssertEqual(try InventoryBackend.configured(ledgineConfig("ledgine")), .cellarum)
        XCTAssertEqual(try InventoryBackend.configured(ledgineConfig("cellarum")), .cellarum)
        XCTAssertEqual(try InventoryBackend.configured(snipeConfig()), .snipe)
        var unknown = snipeConfig()
        unknown.inventoryBackend = "other"
        XCTAssertThrowsError(try InventoryBackend.configured(unknown)) { error in
            XCTAssertTrue(error.localizedDescription.contains("ledgine"))
        }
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
        for backend in ["ledgine", "cellarum"] {
            let config = ledgineConfig(backend)
            XCTAssertFalse(config.usesSnipeInventory)
            XCTAssertFalse(config.isSnipeConfigured, "Snipe-IT must not count as configured with \(backend) selected")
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
    }

    func testLedgineNeedsAUrlAndTheAudienceOrAKey() {
        var config = ledgineConfig()
        config.cellarumOidcAudience = nil
        XCTAssertFalse(config.isLedgineConfigured)
        XCTAssertFalse(config.isInventoryConfigured)
        config.cellarumApiKey = "example-scoped-key"
        XCTAssertTrue(config.isLedgineConfigured)
        config.cellarumUrl = nil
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
        XCTAssertEqual(source.backend, .cellarum)
        XCTAssertEqual(source.capabilities, .ledgine)
        XCTAssertNil(source.webUrl(forAssetId: 1042))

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

    func testWipeTargetsResolveLocationAndModelByName() async throws {
        let fake = FakeTransport()
        fake.answer = { call in
            switch call.path {
            case "locations":
                return Self.json([
                    ["id": "aaaaaaaa-0000-0000-0000-000000000001", "name": "Room 1010", "path": "Campus / Room 1010"],
                    ["id": "aaaaaaaa-0000-0000-0000-000000000002", "name": "Room 101", "path": "Campus / Room 101"],
                ])
            case "models":
                return Self.json([["id": "bbbbbbbb-0000-0000-0000-000000000001", "name": "Example Book 14"]])
            default:
                return Self.json([Self.item(number: 1), Self.item(number: 2, serial: nil), Self.item(number: 3, serial: "SERIAL-0003")])
            }
        }
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let result = try await source.targetSerials(location: "room 101", model: "Example Book")
        XCTAssertEqual(result, .serials(["SERIAL-0001", "SERIAL-0003"], skippedWithoutSerial: 1))

        XCTAssertEqual(fake.calls.map(\.path), ["locations", "models", "items"])
        XCTAssertEqual(fake.calls[0].query["q"], ["room 101"])
        let items = fake.calls[2]
        XCTAssertEqual(items.query["location"], ["aaaaaaaa-0000-0000-0000-000000000002"], "The exact name wins over the first hit")
        XCTAssertEqual(items.query["model"], ["bbbbbbbb-0000-0000-0000-000000000001"])
    }

    func testWipeTargetsTakeAnIdAndReportNoMatch() async throws {
        let fake = FakeTransport()
        let source = LedgineInventoryService(config: ledgineConfig(), transport: fake)
        let id = "aaaaaaaa-0000-0000-0000-000000000009"
        _ = try await source.targetSerials(location: id, model: nil)
        XCTAssertEqual(fake.calls.map(\.path), ["items"], "An id needs no search")
        XCTAssertEqual(fake.calls.first?.query["location"], [id])

        let none = try await source.targetSerials(location: "Nowhere", model: nil)
        XCTAssertEqual(none, .noLocation("Nowhere"))
        let noModel = try await source.targetSerials(location: nil, model: "Nothing")
        XCTAssertEqual(noModel, .noModel("Nothing"))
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
        config.cellarumUrl = nil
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
        let context = AgentContext.asset(asset, webBase: "https://inventory.example.com", backend: .cellarum)
        XCTAssertNil(context.url)
        XCTAssertEqual(context.source, "Ledgine")
        XCTAssertTrue(context.markdown.contains("fleetmate inventory assets find-tag --id LT-0001"))
        XCTAssertFalse(context.markdown.contains("fleetmate snipe"))
    }
}
