import DevMateAzure
import DevMateCore
import FleetMateCore
import XCTest
@testable import FleetMateApp

/// A save made from an older copy of a work item is refused, never written over someone else's change.
final class WorkItemRevisionTests: XCTestCase {
    private let item = DMWorkItem(container: "Example", number: 7, title: "Old title", isOpen: true, url: "https://example.com/7")

    private func operations(_ change: WorkItemChange) -> [[String: Any]] {
        FleetWorkItemPatch.operations(change, current: item, workflow: AzureWorkflow())
    }

    func testTheVersionIsTestedBeforeAnythingIsWritten() {
        let found = operations(WorkItemChange(title: "New title", ifRevision: 12))
        XCTAssertEqual(found.first?["op"] as? String, "test")
        XCTAssertEqual(found.first?["path"] as? String, "/rev")
        XCTAssertEqual(found.first?["value"] as? Int, 12)
        XCTAssertEqual(found.count, 2)
    }

    func testAChangeWithoutAVersionIsSentAsBefore() {
        XCTAssertEqual(operations(WorkItemChange(title: "New title")).map { $0["op"] as? String }, ["add"])
    }

    func testAnEmptyChangeSendsNothing() {
        XCTAssertTrue(operations(WorkItemChange(ifRevision: 12)).isEmpty)
    }

    func testOnlyARefusedVersionReadsAsChangedElsewhere() {
        XCTAssertTrue(FleetWorkItemPatch.isRevisionRefusal(
            AzDevOpsError.httpError(code: 400, message: "VS403351: Test Operation for path /rev failed")))
        XCTAssertTrue(FleetWorkItemPatch.isRevisionRefusal(AzDevOpsError.httpError(code: 412, message: "")))
        XCTAssertFalse(FleetWorkItemPatch.isRevisionRefusal(AzDevOpsError.httpError(code: 400, message: "TF401320: Rule error")))
        XCTAssertFalse(FleetWorkItemPatch.isRevisionRefusal(AzDevOpsError.notLoggedIn))
    }
}
