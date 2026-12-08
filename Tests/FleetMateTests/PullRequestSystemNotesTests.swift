import XCTest
@testable import FleetMateCore

/// Azure DevOps push notes are hidden; other system notes fold into one line each.
final class PullRequestSystemNotesTests: XCTestCase {
    private func note(_ body: String, at seconds: TimeInterval, system: Bool = true) -> PullRequestComment {
        PullRequestComment(id: UUID().uuidString, authorName: "Azure DevOps", body: body,
                           date: Date(timeIntervalSince1970: seconds), isSystem: system)
    }

    func testRefUpdateTextIsRecognised() {
        XCTAssertTrue(PullRequestSystemNotes.isRefUpdateText("The reference refs/heads/feature/example was updated."))
        XCTAssertTrue(PullRequestSystemNotes.isRefUpdateText("<p>The reference refs/heads/main was updated.</p>"))
        XCTAssertFalse(PullRequestSystemNotes.isRefUpdateText("Example User voted 10"))
        XCTAssertTrue(PullRequestSystemNotes.isHiddenThreadType("RefUpdate"))
        XCTAssertFalse(PullRequestSystemNotes.isHiddenThreadType("VoteUpdate"))
    }

    func testEntriesDropPushNotesAndFoldRepeats() {
        let comments = (0..<30).map { note("The reference refs/heads/feature/example was updated.", at: Double($0)) }
            + [note("Example User voted 10", at: 100),
               note("Policy status updated", at: 50),
               note("Policy status updated", at: 120),
               note("Looks good", at: 130, system: false)]
        let entries = PullRequestSystemNotes.entries(comments)
        XCTAssertEqual(entries.map(\.text), ["Policy status updated", "Example User voted 10"])
        XCTAssertEqual(entries.map(\.count), [2, 1])
    }
}
