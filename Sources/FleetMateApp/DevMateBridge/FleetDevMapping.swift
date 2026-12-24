import DevMateCore
import FleetMateCore
import Foundation

/// FleetMate's pull request, commit and run rows in DevMate's shape. The
/// rows FleetMate reads carry fields DevMate's stock providers leave empty:
/// last update, comment counts, reviewer votes, how a pull request involves
/// the signed-in person, and who started a run.
enum FleetDevMapping {
    static func host(_ source: PullRequestSource) -> RepoProviderKind {
        source == .gitHub ? .github : .azureDevOps
    }

    // MARK: Pull requests

    static func pull(_ pr: UnifiedPullRequest, services: FleetDevServices) -> DevPullRequest {
        let host = host(pr.source)
        let remote = "\(pr.container)/\(pr.repository)"
        let reviewers = pr.reviewers.map {
            DevReviewer(name: $0.displayName, vote: DevReviewVote(rawValue: $0.vote.rawValue) ?? .noVote,
                        isRequired: $0.isRequired)
        }
        return DevPullRequest(
            repoID: services.repoID(host, remote: remote), repo: pr.repository, number: pr.number, title: pr.title,
            author: pr.authorName, headBranch: pr.sourceBranch, baseBranch: pr.targetBranch,
            isDraft: pr.state == .draft, checks: DevChecks(), review: review(reviewers), updatedAt: pr.updatedAt,
            url: pr.webUrl, reviewerDetails: reviewers, createdAt: pr.createdAt, state: state(pr.state),
            hasConflicts: pr.hasConflicts, commentCount: pr.commentCount, relations: relations(pr.relations),
            recentComments: pr.recentComments.map {
                DevRecentComment(id: $0.id, author: $0.authorName, body: $0.body, date: $0.date, url: $0.url)
            },
            referencePrefix: pr.source == .azureDevOps ? "!" : "#")
    }

    static func state(_ state: PullRequestState) -> DevPullState {
        switch state {
        case .open: .open
        case .draft: .draft
        case .merged: .merged
        case .closed: .closed
        }
    }

    /// FleetMate's "assigned to me" is a review request; "in my repositories"
    /// says nothing about the person, so it maps to no relation.
    static func relations(_ relations: Set<PullRequestRelation>) -> Set<DevPullRelation> {
        var mapped: Set<DevPullRelation> = []
        for relation in relations {
            switch relation {
            case .createdByMe: mapped.insert(.createdByMe)
            case .assignedToMe: mapped.insert(.reviewRequested)
            case .involved: mapped.insert(.involved)
            case .organization: break
            }
        }
        return mapped
    }

    static func review(_ reviewers: [DevReviewer]) -> DevReviewState {
        if reviewers.contains(where: { $0.vote.isChangeRequest }) { return .changesRequested }
        if reviewers.contains(where: { $0.vote.isApproval }) { return .approved }
        return reviewers.isEmpty ? .none : .required
    }

    // MARK: Commits

    static func commits(_ repos: [RepositoryCommits], services: FleetDevServices) -> [DevCommit] {
        repos.flatMap { repo -> [DevCommit] in
            let host = host(repo.source)
            let remote = "\(repo.container)/\(repo.repository)"
            let id = services.repoID(host, remote: remote)
            return repo.commits.map { commit in
                DevCommit(repoID: id, repo: repo.repository, sha: commit.id, message: commit.message,
                          author: commit.authorName, date: commit.date,
                          url: commit.url ?? commitURL(repo: repo, sha: commit.id), branch: repo.defaultBranch)
            }
        }
    }

    static func commitURL(repo: RepositoryCommits, sha: String) -> String {
        repo.source == .gitHub ? "\(repo.webUrl)/commit/\(sha)" : "\(repo.webUrl)/commit/\(sha)"
    }

    // MARK: Runs

    static func run(_ run: PipelineRun, services: FleetDevServices) -> DevPipelineRun {
        let host = host(run.source)
        let remote = run.repository.map { "\(run.container)/\($0)" } ?? "\(run.container)/"
        return DevPipelineRun(
            repoID: services.repoID(host, remote: remote), repo: run.repository ?? run.container, runID: run.runId,
            title: run.runNumber, pipeline: run.pipelineName, branch: run.branch, event: nil,
            state: state(run.status), isFinished: !run.status.isActive, detail: run.status.displayName,
            startedAt: run.startedAt, updatedAt: run.finishedAt, url: run.webUrl, triggeredBy: run.triggeredBy,
            runNumber: run.runNumber, commitSHA: run.commitSha, definitionID: run.pipelineId,
            isPartial: run.status == .partial)
    }

    static func state(_ status: PipelineRunStatus) -> DevPipelineRun.State {
        switch status {
        case .queued: .queued
        case .running: .running
        case .succeeded: .succeeded
        case .failed: .failed
        case .cancelled: .cancelled
        case .partial: .needsAction
        case .skipped: .skipped
        case .unknown: .queued
        }
    }

    // MARK: Detail

    static func comments(_ comments: [PullRequestComment]) -> [DevPullComment] {
        comments.map {
            DevPullComment(id: $0.id, author: $0.authorName, body: $0.body, date: $0.date, url: $0.url,
                           isSystem: $0.isSystem)
        }
    }

    static func checks(_ checks: [PullRequestCheck]) -> [DevPullCheck] {
        checks.map {
            DevPullCheck(name: $0.name, state: DevPullCheck.State(rawValue: $0.state.rawValue) ?? .neutral,
                         isRequired: $0.isRequired, detailsURL: $0.detailsUrl)
        }
    }

    static func checkCounts(_ checks: [PullRequestCheck]) -> DevChecks {
        var counts = DevChecks()
        for check in checks {
            switch check.state {
            case .success, .neutral: counts.passed += 1
            case .failure: counts.failed += 1
            case .pending: counts.pending += 1
            case .skipped: counts.skipped += 1
            }
        }
        return counts
    }

    /// The files FleetMate read as one unified diff, the form DevMate's
    /// viewer takes.
    static func unifiedDiff(_ files: [DiffFile]) -> String {
        var lines: [String] = []
        for file in files {
            if file.headerLines.isEmpty {
                let path = file.displayPath
                lines += ["diff --git a/\(path) b/\(path)", "--- a/\(path)", "+++ b/\(path)"]
            } else {
                lines += file.headerLines
            }
            for hunk in file.hunks {
                lines.append(hunk.header)
                for line in hunk.lines {
                    switch line.kind {
                    case .context: lines.append(" " + line.content)
                    case .addition: lines.append("+" + line.content)
                    case .deletion: lines.append("-" + line.content)
                    case .noNewline: lines.append("\\ No newline at end of file")
                    }
                }
            }
        }
        return lines.joined(separator: "\n")
    }
}
