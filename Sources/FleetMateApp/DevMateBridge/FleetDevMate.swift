import AppKit
import Combine
import DevMateAzure
import DevMateCore
import DevMateGitHub
import DevMateUI
import FleetMateCore
import SwiftUI

/// FleetMate's Development and Projects tabs, as DevMate's views over
/// FleetMate's own services. Owns both models, keeps them across tab
/// switches, and fills DevMate's slots with what only FleetMate has: the
/// Handbook, links to devices, tickets and people, the agent terminal and
/// the `fleetmate` command lines.
@MainActor
final class FleetDevMate: ObservableObject {
    let services: FleetDevServices
    let registry: FleetRepoRegistry
    let development: DMDevelopmentModel
    @Published private(set) var projects: ProjectsModel
    private(set) var azureProjects: FleetAzureProjects?
    private weak var appState: AppState?
    private var projectsKey = ""
    /// The project each linked work item was found in.
    private var workItemProjects: [Int: String] = [:]
    /// The last global search's hits, by result id.
    var searchHits: [String: DevLightboxItem] = [:]
    var issueHits: [String: DMWorkItem.ID] = [:]
    private var lightboxWatch: AnyCancellable?
    private var projectsLightboxWatch: AnyCancellable?

    /// How far back Commits look, as FleetMate always has.
    static let commitWindow: TimeInterval = 14 * 24 * 3600
    /// Pull requests and commits read again every fifteen minutes; the inbox
    /// on DevMate's five-minute poll; runs on the pipeline policy.
    static let refreshInterval: TimeInterval = 900

    init(appState: AppState) {
        self.appState = appState
        let services = FleetDevServices(devOps: appState.devOpsService, config: appState.config)
        self.services = services
        registry = FleetRepoRegistry()
        services.setRegistry(registry.source.snapshot.catalog.repos)

        let box = WeakBox<FleetDevMate>()
        let owner = Self.gitHubOwner(appState.config)
        let providers: [any DevelopmentProvider] = [
            FleetGitHubDevelopment(services: services, defaultOwner: owner),
            FleetAzureDevelopment(services: services),
        ]
        let send: DevAgentSend = { contexts in box.value?.sendToAgent(contexts) }
        let slots = DevelopmentSlots(
            sendRunToAgent: { run, text in box.value?.sendRunReport(text, for: run) },
            itemAddress: { url in box.value?.address(for: url) },
            sendToAgent: send,
            pullDetailSidebar: { pull in AnyView(FleetPullHandbook(knowledge: appState.knowledge, pull: pull)) },
            routeLink: { url in box.value?.routeForeign(url) ?? false })
        let repoSlots = RepoWorkspaceSlots(sendToAgent: send, registry: registry.writer)
        development = DMDevelopmentModel(
            providers: providers, source: registry.source,
            cache: DiskCache(namespace: "fleetmate-development"),
            repoSlots: repoSlots, slots: slots,
            notifications: FleetNotifications(services: services))
        projects = ProjectsModel(provider: CompositeProjectsProvider(hosts: []),
                                 configuration: ProjectsConfiguration(containers: []))
        box.value = self

        development.commitWindow = Self.commitWindow
        development.usesPipelineRefreshPolicy = true
        development.extraSkillFolders = skillFolders()
        development.onOpenCheckout = { [weak self] _, _, folder in self?.openShell(at: folder) }
        registry.onChange = { [weak self] in
            guard let self else { return }
            self.services.setRegistry(self.registry.source.snapshot.catalog.repos)
            self.development.repos.reloadRecords()
        }
        // Back and Forward in the window toolbar follow the lightbox trail.
        lightboxWatch = development.$lightbox.sink { [weak appState] _ in appState?.objectWillChange.send() }
        rebuildProjects(projectList: nil)
    }

    // MARK: Configuration

    /// After a settings save or a new Azure DevOps sign-in service.
    func update(devOps: AzureDevOpsService, config: FleetMateConfig) {
        services.update(devOps: devOps, config: config)
        development.extraSkillFolders = skillFolders()
        rebuildProjects(projectList: nil)
        Task { await loadProjectList() }
    }

    func start() {
        guard !AppEdition.current.isTicketsOnly else { return }
        // The Handbook and skills copies are configured by now.
        development.extraSkillFolders = skillFolders()
        development.startBackgroundRefresh(every: Self.refreshInterval)
        Task { await loadProjectList() }
    }

    /// The folders chosen in Settings ▸ Skills.
    static let skillFolderStore = SkillFolderStore(key: "fleetmate.skillFolders")

    /// The agents hub, then the folders chosen in Settings.
    func skillFolders() -> [DMSkillCatalog.ExtraFolder] {
        let hub = appState?.knowledge.hubFolder.map { DMSkillCatalog.ExtraFolder(source: "Agents hub", folder: $0) }
        return (hub.map { [$0] } ?? []) + Self.skillFolderStore.load()
    }

    static func gitHubOwner(_ config: FleetMateConfig) -> String {
        let github = config.tasks?.providers.github
        return github?.organization ?? github?.owner ?? ""
    }

    /// Every project in the organization, so Projects lists and creates in
    /// all of them as the old tab did.
    func loadProjectList() async {
        guard services.isDevOpsConfigured, await services.devOps.ensureValidToken(),
              let list = try? await services.devOps.listProjects().map(\.name), !list.isEmpty else { return }
        rebuildProjects(projectList: list)
    }

    private func rebuildProjects(projectList: [String]?) {
        let config = services.config
        var azureNames = projectList ?? []
        if let project = config.devopsProject, !project.isEmpty, !azureNames.contains(project) {
            azureNames.insert(project, at: 0)
        }
        let github = config.tasks?.providers.github ?? GitHubProviderConfig()
        let owner = Self.gitHubOwner(config)
        let gitHubRepos = gitHubContainers(config: github, owner: owner)
        let gitea = FleetGitea(config: config)
        let key = [azureNames.joined(separator: ","), github.enabled ? owner : "", gitHubRepos.joined(separator: ","),
                   gitea?.repository ?? ""].joined(separator: "|")
        guard key != projectsKey else { return }
        projectsKey = key

        var hosts: [ProjectsHostSource] = []
        var azure: FleetAzureProjects?
        if config.isDevOpsConfigured {
            let provider = FleetAzureProjects(services: services, projects: azureNames)
            azure = provider
            hosts.append(ProjectsHostSource(name: "Azure DevOps", kind: .azureDevOps, provider: provider,
                                            containers: azureNames))
        }
        if github.enabled, !owner.isEmpty {
            hosts.append(ProjectsHostSource(name: "GitHub", kind: .github,
                                            provider: GitHubProjectsProvider(gh: GitHubCLI(owner: owner),
                                                                             tokenProvider: { [services] in services.gitHubToken() }),
                                            containers: gitHubRepos))
        }
        if let gitea {
            hosts.append(ProjectsHostSource(name: "Gitea", provider: gitea, containers: [gitea.repository]))
        }
        azureProjects = azure

        var configuration = ProjectsConfiguration(
            containers: hosts.flatMap(\.containers),
            defaultContainer: config.devopsProject,
            defaultsPrefix: "fleetmate.projects.",
            cache: DiskCache(namespace: "fleetmate-projects"),
            rollupType: "Initiative",
            preferredBoard: "Initiatives",
            listLimit: FleetAzureProjects.listLimit,
            orgWideList: true)
        if let azure {
            let areas = azure.queryAreas
            configuration.queryGroupKey = { areas.group(for: $0) }
        }
        let provider = CompositeProjectsProvider(hosts: hosts)
        configuration.imageLoader = { url in
            guard let request = try? await provider.authorize(URLRequest(url: url)),
                  let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return data
        }
        configuration.branchLinkComment = { _, _ in "Created from FleetMate" }
        // Group By on the board: Columns first, then the work-item fields.
        configuration.boardGroupings = BoardGrouping.builtIn

        let model = ProjectsModel(provider: provider, configuration: configuration)
        model.onSendToAgent = { [weak self] contexts in self?.sendToAgent(contexts) }
        model.onOpenForeign = { [weak self] url in self?.routeForeign(url) ?? false }
        // A work item opened from anywhere shows in the Projects tab, selected
        // in its list, and Back returns to the tab the person was on.
        model.onShowProjects = { [weak appState] in appState?.navigateToTab = .projects }
        model.onAuthRequired = { [weak self] in await self?.signInToDevOps() ?? false }
        projects = model
        projectsLightboxWatch = model.$lightbox.sink { [weak appState] _ in appState?.objectWillChange.send() }
        primeQueryAreas(azure)
    }

    /// The GitHub repositories Projects lists issues from: the configured
    /// one, then the tracked checkouts under the owner.
    private func gitHubContainers(config: GitHubProviderConfig, owner: String) -> [String] {
        var names: [String] = []
        if let repo = config.repo, !repo.isEmpty { names.append(repo) }
        for repo in registry.source.snapshot.catalog.repos where repo.provider == .github {
            let parts = (repo.remote ?? "").split(separator: "/").map(String.init)
            if parts.count == 2, parts[0].caseInsensitiveCompare(owner) == .orderedSame, !names.contains(parts[1]) {
                names.append(parts[1])
            }
        }
        return names
    }

    /// Reads, in the background, only the shared queries whose area is not
    /// yet known or whose text has changed since, so the Queries list is
    /// grouped by area without running every query at each launch.
    private func primeQueryAreas(_ azure: FleetAzureProjects?) {
        guard let azure else { return }
        Task.detached(priority: .utility) {
            guard let queries = try? await azure.savedQueries() else { return }
            for query in queries.prefix(60) where !azure.queryAreas.isKnown(query) {
                _ = try? await azure.results(of: query)
            }
        }
    }

    private func signInToDevOps() async -> Bool {
        guard let appState else { return false }
        if await appState.devOpsService.ensureValidToken() { return true }
        appState.attemptSilentDevOpsSso()
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(500))
            if appState.devOpsService.hasValidToken { return true }
        }
        return false
    }

    // MARK: Links

    /// A FleetMate link DevMate has no view for: devices, assets, tickets,
    /// people and Reporting go to their tab.
    func routeForeign(_ url: URL) -> Bool {
        guard let appState else { return false }
        let scheme = url.scheme?.lowercased()
        let link: FleetMateLink?
        if scheme == FleetMateLink.scheme || scheme == AppEdition.current.linkScheme {
            link = try? FleetMateLink.parse(url)
        } else if case .workItem? = try? FleetMateLink.parseWeb(url) {
            // A work item's web address, such as one in a pull request's
            // description, opens here rather than going out to the system.
            link = try? FleetMateLink.parseWeb(url)
        } else {
            link = nil
        }
        guard let link else { return false }
        if open(link) { return true }
        appState.follow(link)
        return true
    }

    /// The DevMate address a `fleetmate://` link names.
    func address(for url: URL) -> (DevItemAddress, RepoProviderKind)? {
        guard let link = try? FleetMateLink.parse(url) else { return nil }
        return Self.address(for: link)
    }

    static func address(for link: FleetMateLink) -> (DevItemAddress, RepoProviderKind)? {
        func split(_ host: FleetMateLink.Host) -> (String, RepoProviderKind) {
            switch host {
            case .azureDevOps(let project, let repo): ("\(project)/\(repo)", .azureDevOps)
            case .gitHub(let owner, let repo): ("\(owner)/\(repo)", .github)
            }
        }
        switch link {
        case .pullRequest(let host, let number):
            let (remote, kind) = split(host)
            return (DevItemAddress(kind: .pull, remote: remote, item: String(number)), kind)
        case .commit(let host, let sha):
            let (remote, kind) = split(host)
            return (DevItemAddress(kind: .commit, remote: remote, item: sha), kind)
        case .azureDevOpsRun(let project, let runId):
            return (DevItemAddress(kind: .run, remote: "\(project)/", item: String(runId)), .azureDevOps)
        case .azureDevOpsPipeline(let project, let definitionId):
            return (DevItemAddress(kind: .pipeline, remote: "\(project)/", item: String(definitionId)), .azureDevOps)
        case .gitHubRun(let owner, let repo, let runId):
            return (DevItemAddress(kind: .run, remote: "\(owner)/\(repo)", item: String(runId)), .github)
        default:
            return nil
        }
    }

    /// Opens a pull request, commit or run link in DevMate's lightbox, and a
    /// work item or issue in the Projects tab, selected in its list. False
    /// for any other link.
    @discardableResult
    func open(_ link: FleetMateLink) -> Bool {
        switch link {
        case .workItem(let id):
            Task { [weak self] in
                guard let self else { return }
                let container = await azureContainer(forWorkItem: id)
                projects.openLightbox(DMWorkItemReference(container: container, number: id).id)
            }
            return true
        case .gitHubIssue(_, let repo, let number):
            projects.openLightbox(container: repo, number: number)
            return true
        default:
            guard let (address, host) = Self.address(for: link) else { return false }
            development.openLightbox(.address(address, host: host))
            return true
        }
    }

    /// The project a work item belongs to. A link carries only the id, which
    /// is unique across the organization, so the item says which project
    /// holds it (System.TeamProject); the default project stands in when it
    /// cannot be read.
    private func azureContainer(forWorkItem id: Int) async -> String {
        if let known = workItemProjects[id] { return known }
        let fallback = services.config.devopsProject ?? projects.configuration.containers.first ?? ""
        guard let project = try? await services.devOps.getWorkItem(id: id)?.fields?.teamProject,
              !project.isEmpty else { return fallback }
        workItemProjects[id] = project
        return project
    }

    /// Opens the link's item in its tab, with the list around it.
    func openInTab(_ link: FleetMateLink) {
        switch link {
        case .workItem(let id):
            Task { _ = await projects.select(reference: "#\(id)") }
        case .gitHubIssue(let owner, let repo, let number):
            Task { _ = await projects.select(reference: "\(owner)/\(repo)#\(number)") }
        default:
            if let (address, host) = Self.address(for: link) { development.openLink(address, host: host) }
        }
    }

    // MARK: Agent

    /// Hands DevMate's context to the agent terminal in FleetMate's own form,
    /// with the `fleetmate` command lines that fetch or act on each item.
    /// It is pasted and never sent.
    func sendToAgent(_ contexts: [DevAgentContext]) {
        guard let appState, !AppEdition.current.isTicketsOnly else { return }
        appState.sendToAgent(contexts.map(Self.fleetContext))
    }

    func sendRunReport(_ text: String, for run: DevPipelineRun) {
        guard let appState else { return }
        let folder = registry.source.snapshot.catalog.repos.first { $0.id == run.repoID }
            .map { ($0.path as NSString).expandingTildeInPath }
        appState.sendAgentReport(text, checkout: folder)
    }

    private func openShell(at folder: URL) {
        guard let appState else { return }
        let id = appState.terminals.open(AgentLaunch(command: "", directory: folder.path), focus: true, show: true,
                                         origin: .person)
        appState.terminals.lanes.open(id, focus: true, origin: .person)
    }

    static func fleetContext(_ context: DevAgentContext) -> AgentContext {
        let kind: AgentContext.Kind = switch context.kind {
        case .pullRequest: .pullRequest
        case .commit: .commit
        case .pipelineRun: .pipelineRun
        case .workItem: .workItem
        case .query: .query
        case .repository: .repository
        case .file: .file
        }
        let fields = context.fields.map { AgentContext.Field($0.label, $0.value) }
        let value = { (label: String) in context.fields.first { $0.label == label }?.value }
        let isAzure = context.source == "Azure DevOps"
        var commands: [AgentContext.Command] = []
        switch context.kind {
        case .workItem:
            let id = (value("ID") ?? "").split(separator: "#").last.map(String.init) ?? ""
            if isAzure, !id.isEmpty {
                commands = [
                    .init("show the work item", FleetMateCommandLine.make("devops", "item", id)),
                    .init("comment or change state", FleetMateCommandLine.make("devops", "update", id, "--comment", "<text>")),
                ]
            } else if !id.isEmpty {
                commands = [.init("show the issue", FleetMateCommandLine.make("tasks", "show", "github", id))]
            }
        case .query:
            if let id = value("Query ID") {
                commands = [
                    .init("run the query", FleetMateCommandLine.make("devops", "queries", id)),
                    .init("results as JSON", FleetMateCommandLine.make("devops", "queries", id, "--json")),
                ]
            }
        case .pullRequest:
            commands = [.init("your open pull requests",
                              FleetMateCommandLine.make("prs", "--source", isAzure ? "azdo" : "github"))]
            if let repo = context.repo {
                commands.append(.init("the repository's recent commits", FleetMateCommandLine.make("repos", "log", repo)))
            }
        case .commit:
            if let repo = context.repo {
                commands = [.init("recent commits", FleetMateCommandLine.make("repos", "log", repo))]
            }
        case .pipelineRun, .repository, .file:
            break
        }
        return AgentContext(kind: kind, title: context.title, source: context.source, project: context.repo,
                            url: context.url, fields: fields, commands: commands)
    }
}

/// The Handbook pages about a pull request's repository, beside its detail.
struct FleetPullHandbook: View {
    @ObservedObject var knowledge: KnowledgeStore
    let pull: DevPullRequest

    var body: some View {
        HandbookRelatedSection(knowledge: knowledge, terms: [pull.repo, pull.repo.replacingOccurrences(of: "/", with: " ")])
    }
}

/// Lets a closure built before `self` exists reach it afterwards.
final class WeakBox<T: AnyObject> {
    weak var value: T?
}

/// DevMate's Development and Projects menus and shortcuts. They act on the
/// tab in front, through DevMate's focused values.
struct FleetDevMateCommands: Commands {
    var body: some Commands {
        DevelopmentCommands()
        ProjectsCommands()
    }
}

// MARK: - Lightbox history for Back and Forward (⌘[ / ⌘])

extension FleetDevMate {
    /// Nil while neither lightbox is up.
    var lightboxCanGoBack: Bool? {
        if let trail = projects.lightbox { return trail.canGoBack }
        return development.lightbox?.canGoBack
    }

    var lightboxCanGoForward: Bool? {
        if let trail = projects.lightbox { return trail.canGoForward }
        return development.lightbox?.canGoForward
    }

    /// True when a lightbox was up to take the step.
    func lightboxBack() -> Bool {
        if projects.lightbox != nil { projects.lightboxBack(); return true }
        if development.lightbox != nil { development.lightbox?.back(); return true }
        return false
    }

    func lightboxForward() -> Bool {
        if projects.lightbox != nil { projects.lightboxForward(); return true }
        if development.lightbox != nil { development.lightbox?.forward(); return true }
        return false
    }
}
