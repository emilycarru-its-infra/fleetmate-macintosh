import DevMateCore
import DevMateGitHub
import FleetMateCore
import Foundation

/// GitHub for DevMate's Development tab, read through FleetMate's own GitHub
/// services: the token chain, the GraphQL searches that find every open pull
/// request across the owners, and the rate-limit gate. Nothing here needs
/// the `gh` command except checking a pull request out in a lane, which
/// DevMate's own provider does.
struct FleetGitHubDevelopment: DevelopmentProvider {
    let services: FleetDevServices
    /// DevMate's provider, for the lane checkout and its risk check.
    let stock: GitHubDevelopmentProvider
    let state: FleetGitHubState
    let rotation = FleetRunRotation()

    /// How far back Commits and Pipelines look, as FleetMate always has.
    static let commitWindow: TimeInterval = 14 * 24 * 3600
    static let runWindow: TimeInterval = 7 * 24 * 3600

    init(services: FleetDevServices, defaultOwner: String) {
        self.services = services
        self.stock = GitHubDevelopmentProvider(defaultOwner: defaultOwner, tokenProvider: { [services] in services.gitHubToken() })
        self.state = FleetGitHubState()
    }

    var kind: RepoProviderKind { .github }
    var capabilities: ProviderCapabilities { [.pullRequests, .commits, .pipelines] }
    var mergeMethods: [DevMergeMethod] { [.squash, .merge, .rebase] }
    func allowsImage(_ url: URL?) -> Bool { stock.allowsImage(url) }

    private var config: GitHubProviderConfig { services.gitHubConfig }
    private var pulls: GitHubPullRequestService { GitHubPullRequestService(config: config) }
    private var actions: GitHubActionsService { GitHubActionsService(config: config) }

    static func isMissingToken(_ message: String) -> Bool { message.contains("No GitHub authentication token") }

    /// `owner/name` of a registry or stand-in repository.
    static func address(_ repo: DevRepo) throws -> (owner: String, name: String) {
        let parts = (repo.remote ?? "").split(separator: "/").map(String.init)
        guard parts.count == 2 else { throw FleetDevError("\(repo.name) has no GitHub owner and name.") }
        return (parts[0], parts[1])
    }

    // MARK: Lists

    /// FleetMate lists every open pull request org-wide in `discoverPulls`,
    /// so a registry repository adds nothing of its own.
    func pullRequests(in repo: DevRepo) throws -> [DevPullRequest] { [] }
    func commits(in repo: DevRepo) throws -> [DevCommit] { [] }
    func commits(in repo: DevRepo, since date: Date?) throws -> [DevCommit] { [] }

    /// Registry repositories have no reads of their own: their runs come
    /// with discovery and the rotation below, as every other repository's do.
    func runs(in repo: DevRepo) throws -> [DevPipelineRun] { [] }

    /// FleetMate's rotation, between discoveries: two discovered repositories
    /// and two active runs per refresh, wherever they are.
    func refreshDiscoveredRuns() async throws -> [DevPipelineRun]? {
        try await rotatedRuns()
    }

    private func rotatedRuns() async throws -> [DevPipelineRun] {
        guard rotation.claimTick() else { return [] }
        let since = Date().addingTimeInterval(-Self.runWindow)
        let actions = actions
        let repos = rotation.nextSources().compactMap { key -> (owner: String, name: String)? in
            let parts = key.split(separator: "/").map(String.init)
            return parts.count == 2 ? (parts[0], parts[1]) : nil
        }
        let targets = rotation.nextActive()
        let found: [PipelineRun] = try await { () async throws -> [PipelineRun] in
            var rows: [PipelineRun] = []
            if !repos.isEmpty {
                let result = await actions.getRecentRuns(repositories: repos, since: since)
                if let error = result.error, !Self.isMissingToken(error) { throw FleetDevError(error) }
                rows += result.runs
            }
            for run in targets {
                guard let name = run.repository else { continue }
                if let fresh = try? await actions.getRun(owner: run.container, repo: name, runId: run.runId) { rows.append(fresh) }
            }
            return rows
        }()
        rotation.note(found)
        return found.map { FleetDevMapping.run($0, services: services) }
    }

    func discoverPulls() async throws -> [DevPullRequest]? {
        let service = pulls
        let owners = await viewerOwners(service)
        let configured = [config.owner, config.organization].compactMap { $0 }
        let queue = await service.getOpenPullRequests(owners: configured + owners)
        let errors = queue.errors.map(\.message).filter { !Self.isMissingToken($0) }
        if queue.pullRequests.isEmpty, let first = errors.first { throw FleetDevError(first) }
        return queue.pullRequests.map { FleetDevMapping.pull($0, services: services) }
    }

    func discoverCommits(since date: Date?) async throws -> [DevCommit]? {
        let service = pulls
        let owners = await viewerOwners(service)
        let configured = [config.owner, config.organization].compactMap { $0 }
        let since = date ?? Date().addingTimeInterval(-Self.commitWindow)
        do {
            let repos = try await service.getRecentCommits(owners: configured + owners, since: since)
            return FleetDevMapping.commits(repos, services: services)
        } catch where Self.isMissingToken(error.localizedDescription) {
            return []
        }
    }

    func discoverRuns() async throws -> [DevPipelineRun]? {
        let actions = actions
        let since = Date().addingTimeInterval(-Self.runWindow)
        do {
            let repos = try await actions.getRecentRepositories()
            let result = await actions.getRecentRuns(repositories: repos, since: since)
            if let error = result.error, result.runs.isEmpty, !Self.isMissingToken(error) { throw FleetDevError(error) }
            rotation.discovered(sources: repos.map { "\($0.owner)/\($0.name)" }, runs: result.runs)
            return result.runs.map { FleetDevMapping.run($0, services: services) }
        } catch where Self.isMissingToken(error.localizedDescription) {
            return []
        }
    }

    private func viewerOwners(_ service: GitHubPullRequestService) async -> [String] {
        if let known = state.owners { return known }
        let found = (try? await service.getViewerOwners()) ?? []
        state.owners = found
        return found
    }

    func viewer() throws -> DevViewer? {
        let config = config
        let login = try? FleetBlocking.run(timeout: 20) { try await GitHubProjectsService(config: config).getViewer().login }
        guard let login else { return nil }
        return DevViewer(names: [login])
    }

    // MARK: Runs

    func rerun(_ run: DevPipelineRun, in repo: DevRepo, failedOnly: Bool) throws {
        let (owner, name) = try Self.address(repo)
        let actions = actions
        try FleetBlocking.run { try await actions.rerun(owner: owner, repo: name, runId: run.runID) }
        rotation.expedite()
    }

    func cancel(_ run: DevPipelineRun, in repo: DevRepo) throws {
        let (owner, name) = try Self.address(repo)
        let actions = actions
        try FleetBlocking.run { try await actions.cancel(owner: owner, repo: name, runId: run.runID) }
        rotation.expedite()
    }

    func log(of run: DevPipelineRun, in repo: DevRepo) throws -> String {
        let (owner, name) = try Self.address(repo)
        let actions = actions
        let log = try FleetBlocking.run(timeout: 120) { try await actions.getRunLog(owner: owner, repo: name, runId: run.runID) }
        return log.sections.map { "##[group]\($0.name)\n\($0.text)\n##[endgroup]" }.joined(separator: "\n")
    }

    func runDetail(for run: DevPipelineRun, in repo: DevRepo) -> (any RunDetailProvider)? {
        guard let remote = repo.remote else { return nil }
        let actions = actions
        return GitHubRunDetail(repository: remote, runID: run.runID) { path in
            try await actions.readText(path: "/" + path)
        }
    }

    // MARK: Pull requests

    func detail(of pull: DevPullRequest, in repo: DevRepo) throws -> DevPullDetail {
        let (owner, name) = try Self.address(repo)
        let service = pulls
        let number = pull.number
        let (detail, checks) = try FleetBlocking.run { () -> (PullRequestDetail, [PullRequestCheck]) in
            async let detail = service.getPullRequestDetail(owner: owner, repo: name, number: number)
            async let checks = service.getChecks(owner: owner, repo: name, number: number)
            return (try await detail, (try? await checks) ?? [])
        }
        let commits = detail.commits.map {
            DevCommit(repoID: repo.id, repo: repo.name, sha: $0.id, message: $0.message, author: $0.authorName,
                      date: $0.date, url: $0.url ?? "https://github.com/\(owner)/\(name)/commit/\($0.id)")
        }
        var result = DevPullDetail(body: detail.body ?? "", headSHA: detail.headSHA ?? "",
                                   baseRef: detail.baseRef ?? pull.baseBranch ?? "", baseSHA: detail.baseSHA ?? "",
                                   commits: commits, comments: FleetDevMapping.comments(detail.comments),
                                   diff: FleetDevMapping.unifiedDiff(detail.files), truncated: detail.truncated)
        result.checks = FleetDevMapping.checks(checks)
        return result
    }

    /// Re-reads the pull request and refuses when its head moved, it now
    /// merges into another branch, or that branch was rewritten since, the
    /// guarantee DevMate's actions rely on.
    private func verify(owner: String, name: String, number: Int, headSHA: String, baseRef: String, baseSHA: String?) throws {
        let service = pulls
        let current = try FleetBlocking.run { try await service.getPullRequestDetail(owner: owner, repo: name, number: number) }
        if let head = current.headSHA, !headSHA.isEmpty, head != headSHA {
            throw FleetDevError("The pull request has new commits since it was read. Look again before acting.")
        }
        if let base = current.baseRef, !baseRef.isEmpty, base != baseRef {
            throw FleetDevError("The pull request now merges into \(base). Look again before acting.")
        }
        guard let baseSHA else { return }
        let branch = baseRef.isEmpty ? current.baseRef ?? "" : baseRef
        guard !baseSHA.isEmpty, !branch.isEmpty else {
            throw FleetDevError("The commit this pull request was compared with could not be read, so nothing was sent. Read it again.")
        }
        guard try FleetBlocking.run({ try await service.branch(branch, holds: baseSHA, owner: owner, repo: name) }) else {
            throw FleetDevError("\(branch) was rewritten since the pull request was read, so nothing was sent. Read it again.")
        }
    }

    func perform(_ action: DevPullAction, on pull: DevPullRequest, in repo: DevRepo) throws {
        let (owner, name) = try Self.address(repo)
        let service = pulls
        let number = pull.number
        switch action {
        case .approve(let head, let base, let baseSHA):
            try verify(owner: owner, name: name, number: number, headSHA: head, baseRef: base, baseSHA: baseSHA)
            try FleetBlocking.run { try await service.approve(owner: owner, repo: name, number: number) }
        case .requestChanges(let body, let head, let base, let baseSHA):
            try verify(owner: owner, name: name, number: number, headSHA: head, baseRef: base, baseSHA: baseSHA)
            try FleetBlocking.run { try await service.requestChanges(owner: owner, repo: name, number: number, body: body) }
        case .comment(let body):
            try FleetBlocking.run { try await service.comment(owner: owner, repo: name, number: number, body: body) }
        case .markReady:
            try FleetBlocking.run { try await service.setReady(owner: owner, repo: name, number: number, ready: true) }
        case .convertToDraft:
            try FleetBlocking.run { try await service.setReady(owner: owner, repo: name, number: number, ready: false) }
        case .merge(let method, let head, let base, let baseSHA):
            try verify(owner: owner, name: name, number: number, headSHA: head, baseRef: base, baseSHA: baseSHA)
            let mapped: PullRequestMergeMethod
            switch method {
            case .squash: mapped = .squash
            case .merge: mapped = .merge
            case .rebase: mapped = .rebase
            case .pullRequestSettings: throw FleetDevError("GitHub has no pull request merge settings to use.")
            }
            try FleetBlocking.run {
                try await service.merge(owner: owner, repo: name, number: number, method: mapped, headSHA: head)
            }
        case .close:
            try FleetBlocking.run { try await service.close(owner: owner, repo: name, number: number) }
        }
    }

    func risk(of pull: DevPullRequest, in repo: DevRepo) throws -> PullRequestRisk { try stock.risk(of: pull, in: repo) }
    func checkOut(_ request: SafeLaneRequest, in repo: DevRepo) throws -> URL { try stock.checkOut(request, in: repo) }
    func mergedHeads(in repo: DevRepo, base: String) throws -> Set<String> { try stock.mergedHeads(in: repo, base: base) }

    // MARK: Commits

    func commitDiff(of commit: DevCommit, in repo: DevRepo) throws -> String? {
        let (owner, name) = try Self.address(repo)
        let service = pulls
        let sha = commit.sha
        let detail = try FleetBlocking.run { try await service.getCommitDetail(owner: owner, repo: name, sha: sha) }
        return detail.files.isEmpty ? nil : FleetDevMapping.unifiedDiff(detail.files)
    }

    func commitChanges(of commit: DevCommit, in repo: DevRepo) throws -> [DevCommitChange] {
        let (owner, name) = try Self.address(repo)
        let service = pulls
        let sha = commit.sha
        let detail = try FleetBlocking.run { try await service.getCommitDetail(owner: owner, repo: name, sha: sha) }
        return detail.changes.map { DevCommitChange(path: $0.path, kind: FleetGitHubDevelopment.changeKind($0.changeType)) }
    }

    static func changeKind(_ type: String) -> DevCommitChange.Kind {
        switch type.lowercased() {
        case "added", "add": .added
        case "removed", "delete", "deleted": .removed
        case "renamed", "rename": .renamed
        case "modified", "edit", "changed": .modified
        default: .other
        }
    }

    // MARK: Links

    func item(at address: DevItemAddress, in repo: DevRepo) throws -> DevLinkedItem {
        let parts = address.remote.split(separator: "/").map(String.init)
        guard parts.count == 2 else { throw SingleItemUnsupported() }
        let (owner, name) = (parts[0], parts[1])
        switch address.kind {
        case .pull:
            guard let number = Int(address.item) else { throw SingleItemUnsupported() }
            let service = pulls
            guard let found = try FleetBlocking.run(timeout: 25, {
                try await service.getPullRequest(owner: owner, repo: name, number: number)
            }) else { throw FleetDevError("GitHub has no pull request \(address.remote)#\(number).") }
            return .pull(FleetDevMapping.pull(found, services: services))
        case .run:
            guard let id = Int(address.item) else { throw SingleItemUnsupported() }
            let actions = actions
            let run = try FleetBlocking.run(timeout: 25) { try await actions.getRun(owner: owner, repo: name, runId: id) }
            return .run(FleetDevMapping.run(run, services: services))
        case .commit:
            let service = pulls
            let sha = address.item
            let detail = try FleetBlocking.run(timeout: 25) { try await service.getCommitDetail(owner: owner, repo: name, sha: sha) }
            return .commit(DevCommit(repoID: repo.id, repo: name, sha: sha, message: detail.message, author: nil,
                                     date: nil, url: "https://github.com/\(owner)/\(name)/commit/\(sha)"))
        case .pipeline:
            throw SingleItemUnsupported()
        }
    }
}

/// What the GitHub adapter remembers between calls: the owners the person
/// belongs to, and when each repository's runs were last read.
final class FleetGitHubState: @unchecked Sendable {
    private let lock = NSLock()
    private var cachedOwners: [String]?

    var owners: [String]? {
        get { lock.withLock { cachedOwners } }
        set { lock.withLock { cachedOwners = newValue } }
    }
}
