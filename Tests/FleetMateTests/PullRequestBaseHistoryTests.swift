import XCTest
@testable import FleetMateCore

/// Approving or merging is refused once the base branch no longer holds the commit the pull request was compared with.
final class PullRequestBaseHistoryTests: XCTestCase {
    func testABranchThatOnlyAdvancedStillHoldsTheCommit() {
        XCTAssertTrue(GitHubPullRequestService.holdsBase(compareStatus: "ahead"))
        XCTAssertTrue(GitHubPullRequestService.holdsBase(compareStatus: "identical"))
    }

    func testARewrittenBranchDoesNot() {
        for status in ["diverged", "behind", ""] {
            XCTAssertFalse(GitHubPullRequestService.holdsBase(compareStatus: status), status)
        }
    }

    func testTheBranchNameIsEscapedInTheRequest() {
        XCTAssertEqual(GitHubPullRequestService.comparePath(owner: "example", repo: "app", sha: "abc123", branch: "release/a?b#c"),
                       "/repos/example/app/compare/abc123...release/a%3Fb%23c?per_page=1")
    }
}
