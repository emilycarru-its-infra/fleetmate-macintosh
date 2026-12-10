import DevMateAzure
import DevMateCore
import FleetMateCore
import Foundation

/// Azure DevOps for DevMate's Development tab. DevMate's own provider does
/// the pull request viewer and its actions over the REST API, signed in with
/// FleetMate's token. The lists come from FleetMate's org-wide reads, which
/// fill in what DevMate's lists leave empty: each row's last update, comment
/// count, reviewer votes and how it involves the signed-in person. Runs are
/// rerun, cancelled and read by project, since a build names no repository.
///
/// Completing a pull request never bypasses branch policies.
struct FleetAzureDevelopment: DevelopmentProvider {
    let services: FleetDevServices
    let stock: AzureDevelopmentProvider
    let rotation = FleetRunRotation()

    init(services: FleetDevServices) {
        self.services = services
        let cli = AzureCLI(organization: services.devOpsOrganizationURL, executable: nil,
                           tokenProvider: { try services.azureToken() })
        stock = AzureDevelopmentProvider(cli: cli, token: { try await services.azureTokenAsync() })
    }

    var kind: RepoProviderKind { .azureDevOps }
    var capabilities: ProviderCapabilities { stock.capabilities }
    var mergeMethods: [DevMergeMethod] { stock.mergeMethods }
    func allowsImage(_ url: URL?) -> Bool { stock.allowsImage(url) }

    private var devOps: AzureDevOpsService { services.devOps }

    /// The project a row's repository belongs to: the part of its remote
    /// before the slash. A run's remote may be `Project/` alone.
    static func project(of repo: DevRepo) throws -> String {
        guard let first = (repo.remote ?? "").split(separator: "/", omittingEmptySubsequences: false).first,
              !first.isEmpty else { throw FleetDevError("\(repo.name) names no Azure DevOps project.") }
        return String(first)
    }

    static func repository(of repo: DevRepo) -> String? {
        let parts = (repo.remote ?? "").split(separator: "/").map(String.init)
        return parts.count >= 2 ? parts.last : nil
    }

    private func signedIn() async -> Bool {
        services.isDevOpsConfigured ? await devOps.ensureValidToken() : false
    }

    // MARK: Lists

    func pullRequests(in repo: DevRepo) throws -> [DevPullRequest] { [] }
    func commits(in repo: DevRepo) throws -> [DevCommit] { [] }
    func commits(in repo: DevRepo, since date: Date?) throws -> [DevCommit] { [] }

    /// Registry repositories have no reads of their own: their runs come
    /// with discovery and the rotation below, as every other repository's do.
    func runs(in repo: DevRepo) throws -> [DevPipelineRun] { [] }

    /// FleetMate's rotation, between discoveries: two projects and the active
    /// runs of two projects per refresh.
    func refreshDiscoveredRuns() async throws -> [DevPipelineRun]? {
        try await rotatedRuns()
    }

    private func rotatedRuns() async throws -> [DevPipelineRun] {
        guard services.isDevOpsConfigured, rotation.claimTick() else { return [] }
        let since = Date().addingTimeInterval(-FleetGitHubDevelopment.runWindow)
        let devOps = devOps
        let projects = rotation.nextSources()
        let active = rotation.nextActiveByProject()
        let found: [PipelineRun] = try await { () async throws -> [PipelineRun] in
            guard await devOps.ensureValidToken() else { throw FleetDevError("Sign in to Azure DevOps to see its runs.") }
            var rows: [PipelineRun] = []
            for project in projects {
                rows += try await devOps.getRecentPipelineRuns(project: project, since: since)
            }
            for group in active {
                rows += try await devOps.getPipelineRuns(project: group.project, buildIds: group.ids)
            }
            return rows
        }()
        rotation.note(found)
        return found.map { FleetDevMapping.run($0, services: services) }
    }

    func discoverPulls() async throws -> [DevPullRequest]? {
        guard services.isDevOpsConfigured else { return nil }
        guard await signedIn() else { throw FleetDevError("Sign in to Azure DevOps to see its pull requests.") }
        let queue = try await devOps.getAllActivePullRequests()
        if queue.pullRequests.isEmpty, let first = queue.errors.first { throw FleetDevError(first.message) }
        return queue.pullRequests.map { FleetDevMapping.pull($0, services: services) }
    }

    func discoverCommits(since date: Date?) async throws -> [DevCommit]? {
        guard services.isDevOpsConfigured else { return nil }
        guard await signedIn() else { throw FleetDevError("Sign in to Azure DevOps to see its commits.") }
        let since = date ?? Date().addingTimeInterval(-FleetGitHubDevelopment.commitWindow)
        return FleetDevMapping.commits(try await devOps.getRecentCommits(since: since), services: services)
    }

    func discoverRuns() async throws -> [DevPipelineRun]? {
        guard services.isDevOpsConfigured else { return nil }
        guard await signedIn() else { throw FleetDevError("Sign in to Azure DevOps to see its runs.") }
        let since = Date().addingTimeInterval(-FleetGitHubDevelopment.runWindow)
        var rows: [PipelineRun] = []
        let projects = try await devOps.listProjects().map(\.name)
        for project in projects {
            try Task.checkCancellation()
            rows += try await devOps.getRecentPipelineRuns(project: project, since: since)
        }
        rotation.discovered(sources: projects, runs: rows)
        return rows.map { FleetDevMapping.run($0, services: services) }
    }

    func viewer() throws -> DevViewer? {
        let devOps = devOps
        let identity = try FleetBlocking.run(timeout: 20) { await devOps.currentIdentity() }
        let names = [identity.displayName, identity.account]
        return names.compactMap({ $0 }).isEmpty ? try stock.viewer() : DevViewer(names: names)
    }

    // MARK: Runs

    func rerun(_ run: DevPipelineRun, in repo: DevRepo, failedOnly: Bool) throws {
        let project = try Self.project(of: repo)
        guard let definition = run.definitionID else { throw FleetDevError("This run names no pipeline to queue again.") }
        let devOps = devOps
        let branch = run.branch
        _ = try FleetBlocking.run { try await devOps.rerunPipeline(project: project, definitionId: definition, branch: branch) }
        rotation.expedite()
    }

    func cancel(_ run: DevPipelineRun, in repo: DevRepo) throws {
        let project = try Self.project(of: repo)
        let devOps = devOps
        try FleetBlocking.run { try await devOps.cancelPipelineRun(project: project, buildId: run.runID) }
        rotation.expedite()
    }

    func log(of run: DevPipelineRun, in repo: DevRepo) throws -> String {
        let project = try Self.project(of: repo)
        let devOps = devOps
        let log = try FleetBlocking.run(timeout: 120) { try await devOps.getPipelineRunLog(project: project, buildId: run.runID) }
        return log.sections.map { "##[group]\($0.name)\n\($0.text)\n##[endgroup]" }.joined(separator: "\n")
    }

    func runDetail(for run: DevPipelineRun, in repo: DevRepo) -> (any RunDetailProvider)? {
        guard let project = try? Self.project(of: repo) else { return nil }
        let services = services
        return AzureRunDetail(organization: services.devOpsOrganizationURL, project: project, buildID: run.runID,
                              token: { try await services.azureTokenAsync() })
    }

    func latestRun(definition: String, in repo: DevRepo) throws -> DevPipelineRun? {
        let project = try Self.project(of: repo)
        guard let id = Int(definition) else { return try stock.latestRun(definition: definition, in: repo) }
        let devOps = devOps
        let run = try FleetBlocking.run(timeout: 25) { try await devOps.getLatestPipelineRun(project: project, definitionId: id) }
        return run.map { FleetDevMapping.run($0, services: services) }
    }

    func pendingApprovals(for runs: [DevPipelineRun], in repo: DevRepo) async throws -> [Int: [RunApproval]] {
        var found: [Int: [RunApproval]] = [:]
        for run in runs where !run.isFinished {
            guard let detail = runDetail(for: run, in: repo) else { continue }
            if let approvals = try? await detail.approvals(), !approvals.isEmpty { found[run.runID] = approvals }
        }
        return found
    }

    // MARK: Pull requests

    /// DevMate's viewer, with the diff read from the server when there is no
    /// local clone to diff in.
    func detail(of pull: DevPullRequest, in repo: DevRepo) throws -> DevPullDetail {
        var detail = try stock.detail(of: pull, in: repo)
        guard detail.diff.isEmpty, !detail.diffIsWithheld, let name = Self.repository(of: repo) else { return detail }
        let project = try Self.project(of: repo)
        let devOps = devOps
        let number = pull.number
        if let server = try? FleetBlocking.run(timeout: 60, {
            try await devOps.getPullRequestDetail(repository: name, pullRequestId: number, project: project)
        }) {
            detail.diff = FleetDevMapping.unifiedDiff(server.files)
            detail.truncated = detail.truncated || server.truncated
        }
        return detail
    }

    func perform(_ action: DevPullAction, on pull: DevPullRequest, in repo: DevRepo) throws {
        try stock.perform(action, on: pull, in: repo)
    }

    func risk(of pull: DevPullRequest, in repo: DevRepo) throws -> PullRequestRisk { try stock.risk(of: pull, in: repo) }
    func checkOut(_ request: SafeLaneRequest, in repo: DevRepo) throws -> URL { try stock.checkOut(request, in: repo) }
    func mergedHeads(in repo: DevRepo, base: String) throws -> Set<String> { try stock.mergedHeads(in: repo, base: base) }

    // MARK: Commits

    func commitDiff(of commit: DevCommit, in repo: DevRepo) throws -> String? {
        if let local = try? stock.commitDiff(of: commit, in: repo), !local.isEmpty { return local }
        guard let name = Self.repository(of: repo) else { return nil }
        let project = try Self.project(of: repo)
        let devOps = devOps
        let sha = commit.sha
        let detail = try FleetBlocking.run(timeout: 60) {
            try await devOps.getCommitDetail(repositoryId: name, sha: sha, project: project)
        }
        return detail.files.isEmpty ? nil : FleetDevMapping.unifiedDiff(detail.files)
    }

    func commitChanges(of commit: DevCommit, in repo: DevRepo) throws -> [DevCommitChange] {
        guard let name = Self.repository(of: repo) else { return try stock.commitChanges(of: commit, in: repo) }
        let project = try Self.project(of: repo)
        let devOps = devOps
        let sha = commit.sha
        let detail = try FleetBlocking.run(timeout: 60) {
            try await devOps.getCommitDetail(repositoryId: name, sha: sha, project: project)
        }
        return detail.changes.map { DevCommitChange(path: $0.path, kind: FleetGitHubDevelopment.changeKind($0.changeType)) }
    }

    // MARK: Links

    func item(at address: DevItemAddress, in repo: DevRepo) throws -> DevLinkedItem {
        let parts = address.remote.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let project = parts.first ?? ""
        let devOps = devOps
        switch address.kind {
        case .pull where parts.count >= 2:
            guard let number = Int(address.item) else { throw SingleItemUnsupported() }
            let name = parts[parts.count - 1]
            if let found = (try? FleetBlocking.run(timeout: 25, {
                try await devOps.getUnifiedPullRequest(project: project, repository: name, id: number)
            })) ?? nil {
                return .pull(FleetDevMapping.pull(found, services: services))
            }
            return try stock.item(at: address, in: repo)
        case .run:
            guard let id = Int(address.item), !project.isEmpty else { throw SingleItemUnsupported() }
            let run = try FleetBlocking.run(timeout: 25) { try await devOps.getPipelineRun(project: project, buildId: id) }
            return .run(FleetDevMapping.run(run, services: services))
        default:
            return try stock.item(at: address, in: repo)
        }
    }
}
