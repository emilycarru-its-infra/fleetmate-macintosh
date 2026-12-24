import XCTest
import Yams
@testable import FleetMateCore

/// The names Ledgine's settings had before, read until EarlierSettingNames.lastDay.
final class EarlierSettingNamesTests: XCTestCase {
    private func day(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    func testEverySettingIsReadUnderItsNameNow() {
        let before = day(2027, 1, 31, hour: 23)
        XCTAssertEqual(
            EarlierSettingNames.renamed([
                "cellarum_url": "a", "cellarumOidcAudience": "b", "CELLARUM_API_KEY": "c", "snipeUrl": "d",
                "inventoryBackend": " Cellarum ",
            ], on: before),
            ["ledgine_url": "a", "ledgineOidcAudience": "b", "LEDGINE_API_KEY": "c", "snipeUrl": "d", "inventoryBackend": "ledgine"])
        // The name used now wins, unless it was left empty.
        XCTAssertEqual(
            EarlierSettingNames.renamed(["cellarumUrl": "old", "ledgineUrl": "new"], on: before), ["ledgineUrl": "new"])
        XCTAssertEqual(
            EarlierSettingNames.renamed(["cellarumUrl": "old", "ledgineUrl": ""], on: before), ["ledgineUrl": "old"])
    }

    func testTheyStopAfterTheLastDay() {
        let settings = ["cellarum_url": "a", "inventory_backend": "cellarum"]
        XCTAssertEqual(EarlierSettingNames.renamed(settings, on: day(2027, 2, 1, hour: 0)), settings)
        XCTAssertNil(InventoryBackend.parse("cellarum"))
    }

    func testAManagedProfileAndAConfigFileWrittenEarlierStillWork() throws {
        try XCTSkipUnless(EarlierSettingNames.areRead(), "The earlier names have ended; remove EarlierSettingNames.")
        var managed = FleetMateConfig()
        FleetMateConfig.apply(credentials: [
            "inventoryBackend": "cellarum", "cellarumUrl": "https://a.example.com", "cellarumOidcAudience": "api://a",
        ], into: &managed)
        XCTAssertEqual(managed.selectedInventoryBackend, .ledgine)
        XCTAssertTrue(managed.isLedgineConfigured)

        // A complete file decodes; a partial one goes through the fallback reader.
        for base in [try YAMLEncoder().encode(FleetMateConfig()), ""] {
            for prefix in ["ledgine", "cellarum"] {
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).yaml")
                defer { try? FileManager.default.removeItem(at: file) }
                try (base + "inventory_backend: \(prefix)\n\(prefix)_url: https://a.example.com\n\(prefix)_oidc_audience: api://a\n")
                    .write(to: file, atomically: true, encoding: .utf8)
                var config = FleetMateConfig()
                if base.isEmpty {
                    XCTAssertNil(FleetMateConfig.loadFromFile(path: file.path))
                    FleetMateConfig.loadConfigDictionary(path: file.path, into: &config)
                } else {
                    config = try XCTUnwrap(FleetMateConfig.loadFromFile(path: file.path))
                }
                XCTAssertEqual(config.selectedInventoryBackend, .ledgine, prefix)
                XCTAssertEqual(config.ledgineUrl, "https://a.example.com", prefix)
                XCTAssertEqual(config.ledgineOidcAudience, "api://a", prefix)
            }
        }
    }
}
