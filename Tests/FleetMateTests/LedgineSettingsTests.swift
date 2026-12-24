import XCTest
import Yams
@testable import FleetMateCore

/// Where Ledgine's settings are read from.
final class LedgineSettingsTests: XCTestCase {
    func testAManagedProfileSelectsLedgine() {
        var managed = FleetMateConfig()
        FleetMateConfig.apply(credentials: [
            "inventoryBackend": "ledgine", "ledgineUrl": "https://a.example.com", "ledgineOidcAudience": "api://a",
        ], into: &managed)
        XCTAssertEqual(managed.selectedInventoryBackend, .ledgine)
        XCTAssertTrue(managed.isLedgineConfigured)
    }

    func testAConfigFileSelectsLedgine() throws {
        // A complete file decodes; a partial one goes through the fallback reader.
        for base in [try YAMLEncoder().encode(FleetMateConfig()), ""] {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).yaml")
            defer { try? FileManager.default.removeItem(at: file) }
            try (base + "inventory_backend: ledgine\nledgine_url: https://a.example.com\nledgine_oidc_audience: api://a\n")
                .write(to: file, atomically: true, encoding: .utf8)
            var config = FleetMateConfig()
            if base.isEmpty {
                XCTAssertNil(FleetMateConfig.loadFromFile(path: file.path))
                FleetMateConfig.loadConfigDictionary(path: file.path, into: &config)
            } else {
                config = try XCTUnwrap(FleetMateConfig.loadFromFile(path: file.path))
            }
            XCTAssertEqual(config.selectedInventoryBackend, .ledgine)
            XCTAssertEqual(config.ledgineUrl, "https://a.example.com")
            XCTAssertEqual(config.ledgineOidcAudience, "api://a")
        }
    }
}
