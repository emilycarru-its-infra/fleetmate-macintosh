import Foundation
import XCTest
@testable import FleetMateCore

final class AutopilotResetWipeTests: XCTestCase {
    func testAutopilotResetKeepsEnrollmentAndRemovesUserData() {
        let body = WipeOptions.autopilotReset.requestBody(for: .windows)
        XCTAssertEqual(body["keepEnrollmentData"] as? Bool, true)
        XCTAssertEqual(body["keepUserData"] as? Bool, false)
        XCTAssertNil(body["useProtectedWipe"])
        XCTAssertEqual(body.count, 2)
    }
}

/// `wipe --location` and `--model` on Snipe-IT act on whatever Snipe-IT still
/// answers, which may be a list that stopped changing.
final class SnipeTargetListCheckTests: XCTestCase {
    func testALocationWipeFromSnipeIsRefusedUntilTheListIsAccepted() {
        let check = SnipeTargetListCheck.check(backend: .snipe, fromInventory: true, confirm: true, accepted: false)
        XCTAssertEqual(check?.refused, true)
        XCTAssertEqual(check?.lines.last?.contains("--accept-snipe-list"), true)
    }

    func testAnAcceptedSnipeListStillCarriesTheWarning() {
        let check = SnipeTargetListCheck.check(backend: .snipe, fromInventory: true, confirm: true, accepted: true)
        XCTAssertEqual(check?.refused, false)
        XCTAssertEqual(check?.lines.count, 1)
        XCTAssertEqual(check?.lines.first?.contains("Snipe-IT"), true)
    }

    func testADryRunFromSnipeWarnsAndGoesOn() {
        let check = SnipeTargetListCheck.check(backend: .snipe, fromInventory: true, confirm: false, accepted: false)
        XCTAssertEqual(check?.refused, false)
    }

    func testSerialsGivenByHandAreNotHeldBack() {
        for confirm in [true, false] {
            XCTAssertNil(SnipeTargetListCheck.check(backend: .snipe, fromInventory: false, confirm: confirm, accepted: false))
        }
    }

    func testAnUnreadableBackendValueReadsSnipeAndIsHeldBack() {
        var config = FleetMateConfig()
        for value in ["ledgin", "other", "", nil] as [String?] {
            config.inventoryBackend = value
            let check = SnipeTargetListCheck.check(config: config, fromInventory: true, confirm: true, accepted: false)
            XCTAssertEqual(check?.refused, true, "inventory_backend \(value ?? "unset")")
        }
        config.inventoryBackend = "ledgine"
        XCTAssertNil(SnipeTargetListCheck.check(config: config, fromInventory: true, confirm: true, accepted: false))
    }

    func testALedgineListIsNotHeldBack() {
        XCTAssertNil(SnipeTargetListCheck.check(backend: .ledgine, fromInventory: true, confirm: true, accepted: false))
    }
}
