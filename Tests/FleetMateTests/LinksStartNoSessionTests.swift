import Foundation
import XCTest

/// A link from outside the app can come from any page or program, so what it reaches may show a lane but never start
/// or continue a session: no Resume, no openAction, no new lane.
final class LinksStartNoSessionTests: XCTestCase {
    private let forbidden = [".resume", "openAction", "openNewLane", "lanes.add", "lanes.open", "terminals.", "sendAgentReport"]

    private func body(of signature: String, in path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: signature), "\(signature) in \(path)").upperBound
        let end = source.range(of: "\n    }\n", range: start..<source.endIndex)?.lowerBound ?? source.endIndex
        return String(source[start..<end])
    }

    func testTheLinkHandlersReachNoSession() throws {
        let handler0 = try body(of: "func open(_ url: URL)", in: "Sources/FleetMateApp/FleetMateApp.swift")
        for word in forbidden { XCTAssertFalse(handler0.contains(word), "Sources/FleetMateApp/FleetMateApp.swift: \(word)") }
        let handler1 = try body(of: "func follow(_ link: FleetMateLink)", in: "Sources/FleetMateApp/AppState+Lightbox.swift")
        for word in forbidden { XCTAssertFalse(handler1.contains(word), "Sources/FleetMateApp/AppState+Lightbox.swift: \(word)") }
    }
}
