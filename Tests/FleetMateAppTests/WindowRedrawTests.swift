import AgentsMate
import Combine
import XCTest
@testable import FleetMateApp

/// The window is rebuilt only for what its own views read from the lane store. Every name is made up.
@MainActor
final class WindowRedrawTests: XCTestCase {
    private func store() -> AgentLaneStore {
        AgentLaneStore(configuration: .init(termProgram: "T", sessionFileDirectory: nil),
                       backends: [CommandLaneBackend(id: "t", displayName: "T", command: "")],
                       statusFeed: nil, defaults: UserDefaults(suiteName: "window-redraw-\(UUID().uuidString)")!)
    }

    func testAStoreChangeTheWindowDoesNotReadDoesNotRebuildIt() {
        let store = store()
        var changes = 0
        let hold = store.windowChanges.sink { changes += 1 }
        defer { hold.cancel() }
        store.paletteVisible = true
        store.paletteVisible = false
        store.defaultRepositoryOrder = ["a", "b"]
        store.objectWillChange.send()
        XCTAssertEqual(changes, 0)
    }

    func testTheDockFillingTheWindowStillDoes() {
        let store = store()
        var changes = 0
        let hold = store.windowChanges.sink { changes += 1 }
        defer { hold.cancel() }
        store.dockMaximized.toggle()
        XCTAssertEqual(changes, 1)
        store.dockMaximized = store.dockMaximized
        XCTAssertEqual(changes, 1, "the same value again is not a change")
    }

    func testTheFirstSessionAndTheLastStillDo() {
        let store = store()
        var changes = 0
        let hold = store.windowChanges.sink { changes += 1 }
        defer { hold.cancel() }
        _ = store.add(AgentLane(id: "a", title: "a", directory: URL(fileURLWithPath: "/w/a"), backendID: "t", isClosable: true),
                      open: false, origin: .system)
        XCTAssertEqual(changes, 1)
        _ = store.add(AgentLane(id: "b", title: "b", directory: URL(fileURLWithPath: "/w/b"), backendID: "t", isClosable: true),
                      open: false, origin: .system)
        XCTAssertEqual(changes, 1, "a second session leaves the window as it was")
    }
}
