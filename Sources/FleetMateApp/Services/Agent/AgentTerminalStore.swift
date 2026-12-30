import AppKit
import Combine
import AgentsMate
import FleetMateCore
import AgentsMateStatus

/// A command a terminal session can start with.
struct AgentLaunch: Hashable {
    /// Empty runs the person's login shell.
    var command: String
    /// Working directory; nil follows the selected repository or agent workspace.
    var directory: String?

    static let shell = AgentLaunch(command: "", directory: nil)
    /// What a session runs when neither the person nor a profile chose.
    static let defaultCommand = "codex"

    /// The commands offered in the new-session menu and in Settings.
    static let presets: [(label: String, command: String)] = [
        ("Shell", ""),
        ("Claude", "claude"),
        ("Codex", "codex"),
        ("Codex (workspace)", "codex --sandbox workspace-write --ask-for-approval on-request"),
        ("Claude (remote)", "claude-remote"),
        ("Codex (remote)", "codex-remote"),
    ]

    /// The presets whose command is installed on this Mac, so a person
    /// without the remote wrappers (or without an agent) is not offered them.
    /// Shell is always there.
    static var installedPresets: [(label: String, command: String)] {
        presets.filter { $0.command.isEmpty || isInstalled($0.command) }
    }

    /// Whether `command`'s program is in one of the folders a login shell
    /// puts on PATH. The app's own PATH lacks them, so look directly.
    static func isInstalled(_ command: String) -> Bool {
        guard let program = command.split(separator: " ").first.map(String.init) else { return true }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folders = ["\(home)/.local/bin", "\(home)/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        return folders.contains { FileManager.default.isExecutableFile(atPath: "\($0)/\(program)") }
    }

    /// Whether `command` starts Codex or Claude Code.
    static func isAgent(_ command: String) -> Bool {
        guard let program = command.split(separator: " ").first else { return false }
        return ["codex", "claude"].contains((String(program) as NSString).lastPathComponent)
    }

    var label: String {
        let base = Self.presets.first { $0.command == command }?.label
            ?? command.split(separator: " ").first.map(String.init) ?? "Shell"
        guard let directory else { return base }
        return "\(base) · \((directory as NSString).lastPathComponent)"
    }
}

/// FleetMate's agent terminal: the AgentsMate lane store and dock, plus what
/// only FleetMate knows: the brief and context handed to each agent, the
/// Repos workspace generated from the repository registry, the workspaces
/// file shared with the CLI, and the agent CLI updater.
///
/// Every session is an AgentsMate lane. The person's own sessions are lanes
/// they can close; each Repos workspace entry is a lane too, which closing
/// detaches but keeps while it is still in that workspace.
@MainActor
final class AgentTerminalStore: ObservableObject {
    /// The lanes, their terminals, the sidebar's sections and the dock.
    let lanes: AgentLaneStore
    let updater = AgentCliUpdateModel()
    let workspace = AgentWorkspace()
    let contextPath: String
    /// Lets the pull request ledger look up Azure DevOps links with the
    /// app's own sign-in; AppState fills it in when it wires the terminal.
    let pullRequestSource: AzureDevOpsPullRequestSource
    /// The FleetMate reference every agent gets, regenerated when the
    /// installed `fleetmate` CLI changes.
    let brief: AgentBriefStore
    var subscriptions = Set<AnyCancellable>()

    /// What ⌘T and an empty panel open. Kept current by the window.
    var defaultLaunch: AgentLaunch { resolveDefaultLaunch?() ?? .shell }
    var resolveDefaultLaunch: (() -> AgentLaunch)?
    /// What the agent is told about where the person is in FleetMate.
    var whereabouts: ((String) -> AgentWhereabouts)?
    /// Where a session starts when nothing chose a folder.
    var startDirectory: (() -> String)?
    /// Show the Repos tab, where a repository is cloned. Set by AppState.
    var showRepos: (() -> Void)?
    @Published private(set) var workspaceError: String?
    /// The View menu asked to save the open sessions; the panel asks for the name.
    @Published var savingWorkspaceRequested = false

    static let labels = AgentsModeLabels(listTitle: "Sessions", laneNoun: "session")
    /// The id of the Message Agent window scene.
    static let messageWindowID = AgentMessageWindow.defaultID
    /// How each session row is laid out: each row leads with its summary,
    /// with the session's name in semibold beneath.
    static let rowStyle: LaneRowStyle = .summaryFirst
    /// The backend a Repos row with no command of its own starts on: the
    /// default agent from Settings, read when it starts.
    static let followsDefaultID = "fleetmate.default"

    /// What FleetMate knows about each Repos row, by lane id.
    private struct Row {
        var directory: String
        var entryId: String?
        var label: String?
        var followsDefault: Bool
    }
    private var rows: [AgentLane.ID: Row] = [:]
    /// The folders whose sessions are FleetMate's, for the Detached section:
    /// the repositories the Repos workspace lists, their worktrees, and the
    /// agent workspace (see `AgentLaneScope`).
    let laneFolders = LaneFolders()
    /// The repository behind each Repos row, by lane id, as `RepoKey.id`.
    private var repoIds: [AgentLane.ID: String] = [:]
    private var restored = false

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FleetMate", isDirectory: true)
        // Owner-only: the brief and selection files describe the person's work.
        try? PrivateFile.ensureDirectory(dir.path)
        contextPath = dir.appendingPathComponent("agent-context.json").path
        brief = AgentBriefStore(directory: dir)
        // Clear the previous run before a session can open.
        try? FileManager.default.removeItem(at: brief.sessionDirectory)
        let pullRequestSource = AzureDevOpsPullRequestSource()
        self.pullRequestSource = pullRequestSource
        // Built before the store, not in a closure, since a closure here would capture self
        // before every stored property is set.
        var laneConfiguration: AgentLaneStore.Configuration = .init(termProgram: "FleetMate",
                                 environment: [AgentBrief.contextVariable: contextPath],
                                 baseFontSize: Self.scaledBaseFontSize(),
                                 scrollback: 50_000,
                                 shortcuts: .all,
                                 defaultsPrefix: "agentTerminal.",
                                 highlightsOrphans: true,
                                 // Closing a session's row leaves its agent running, so the
                                 // same conversation stays reachable from other terminals.
                                 // Stop Agent on the row's menu ends it.
                                 sessionFileDirectory: brief.sessionDirectory,
                                 cycleSkipsUnstarted: true,
                                 showsRowMetadata: true,
                                 notifies: !AppEdition.current.isTicketsOnly,
                                 summaryModel: "haiku",
                                 usageSources: Self.usageSources,
                                 rowStyle: Self.rowStyle,
                                 messageWindowID: Self.messageWindowID,
                                 pullRequestResolvers: [AzureDevOpsPullRequestResolver(source: pullRequestSource)],
                                 // Mirror the rows between Macs through the hub without handing
                                 // them to agent-lanes-restore, which would start every one.
                                 sharedLanes: SharedLaneSettings.automatic(restores: false),
                                 // At launch, ask the hub and every lane Mac what is
                                 // running, so the session the window opens on is
                                 // reattached wherever it runs: by the id
                                 // agent-lane-bindings ties to the lane, never by name.
                                 hostSessions: HostSessionsConfiguration(bindingsCommand: "agent-lane-bindings"),
                                 // One heading per repository, in the rendered
                                 // registry's order until the person sets their own.
                                 defaultRepositoryOrder: AgentAppsRepoRegistry.loadCurrent()?.orderedPaths ?? [],
                                 // A lane in a repository the registry marks shared can be
                                 // listed by another app too; only the app the person last
                                 // worked in notifies about it.
                                 isLaneShared: { lane in
                                     AgentAppsRepoRegistry.loadCurrent()?.isShared(directory: lane.directory?.path) ?? false
                                 },
                                 // The agent workspace is FleetMate's own folder, so the New
                                 // Session menus start the default agent there in one click.
                                 mainFolder: AgentWorkspace().root,
                                 mainFolderName: "FleetMate")
        // A specialised app holds its own sessions over the general ones on this Mac.
        laneConfiguration.attachPriority = 20
        lanes = AgentLaneStore(
            configuration: laneConfiguration,
            backends: [CommandLaneBackend(id: Self.followsDefaultID, displayName: "Default Agent", command: "")],
            statusFeed: LaneStatusFeed(sources: [ClaudeAgentsStatusSource()].compactMap { $0 },
                                       presenceSources: [TmuxPresenceSource()]))
        lanes.register(Self.backgroundBackend(folders: laneFolders))
        resetFrozenSectionOrderOnce()
        // A saved or shared list from before the registry cannot bring back a
        // session from another app's folders.
        let scopeFolders = laneFolders
        // A Codex row run by tmux closes once its own session is proved ended,
        // for example after /exit; it never starts a session.
        lanes.configuration.closesLaneWhenSessionEnds = { @Sendable _ in true }
        lanes.configuration.sessionScope = { @Sendable directory, host in
            scopeFolders.current.contains(directory: directory, host: host)
        }
        lanes.windowChanges.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
        lanes.onNewLane = { [weak self] in self?.open(self?.defaultLaunch ?? .shell, origin: .person) }   // the New Lane command
        // A notification, the inbox or Jump to Unread brings the terminal up.
        lanes.onShowLane = { [weak self] _ in self?.lanes.showDock() }
        // Choosing an icon on a repository row saves it with the repository, so
        // the Repos tab shows it too. A session the person opened keeps
        // AgentsMate's own storage.
        lanes.onIconChange = { [weak self] lane, icon, tint in
            guard let repoId = self?.repoIds[lane.id] else { return }
            RepoIcons.shared.set(icon.map { RepoIconChoice(icon: $0.stringValue, tint: tint) }, for: repoId)
        }
        RepoIcons.shared.$choices.dropFirst().receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyRepoIcons(adopting: false) }
            .store(in: &subscriptions)
        lanes.willStartLane = { [weak self] lane in self?.prepare(lane) ?? lane }
        // Agent › Reopen As and each row's menu: the same agent again,
        // the persistent lanes, then the agents run in the row's folder. Each
        // kind has AgentsMate's shortcut (⌥⌘R, ⇧⌘C, ⇧⌘X, ⌥⇧⌘C, ⌥⇧⌘X), which
        // the sessions take only while a terminal or the list has the keyboard.
        let choices: [(title: String, command: String, kind: LaneReopenChoice.Kind)] = [
            ("Claude (remote)", "claude-remote", .claudeRemote), ("Codex (remote)", "codex-remote", .codexRemote),
            ("Claude (direct)", "claude", .claudeDirect), ("Codex (direct)", "codex", .codexDirect),
        ]
        lanes.configuration.reopenChoices = [.sameAgent()] + choices.map { choice in
            LaneReopenChoice(choice.title, backendID: backendID(for: choice.command), kind: choice.kind)
        }
        // Settings › Agent › New Sessions and the near-limit switch may pick
        // either agent, but only for a work folder (AgentFolderPolicy).
        lanes.configuration.allowedAgents = [.claude, .codex]
        lanes.configuration.agentAllowedForFolder = { @Sendable _, folder in AgentFolderPolicy.allowsCurrent(folder, registryFile: AgentAppsRepoRegistry.currentPath.map { URL(fileURLWithPath: $0) }) }
        // The menus' Default Agent is the one a new session runs here.
        lanes.defaultNewSessionBackendID = { [weak self] in
            guard let self else { return nil }
            return self.backendID(for: self.defaultLaunch.command)
        }
        // The Repos rows are the app's own: a sidebar reset keeps them. They
        // stay the person's to close, and a close reaches every Mac.
        lanes.isAppListedRow = { [weak self] lane in self?.rows[lane.id] != nil }
        lanes.willCloseLane = { [weak self] lane, attached in
            guard let self, let row = self.rows[lane.id] else { return .remove }
            // A running repository row detaches and stays; an idle one goes.
            return attached && self.baselineKeys.contains(row.entryId ?? row.directory) ? .keepRow : .remove
        }
        lanes.didCloseLane = { [weak self] lane, decision in
            guard let self else { return }
            self.brief.removeSessionBrief(id: lane.id)
            if decision == .remove, self.rows.removeValue(forKey: lane.id) != nil { self.persistBaselineRows() }
        }
        // A rename, pin, move or reorder of a repository row goes back to the
        // Repos workspace, so the next sync keeps it.
        lanes.$layout.dropFirst().removeDuplicates()
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.persistBaselineRows() }
            .store(in: &subscriptions)
        let brief = brief
        Task.detached(priority: .utility) { brief.refresh() }
        updater.start()
        // Follow the app's text size as it changes (Settings, View › Zoom).
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                let size = Self.scaledBaseFontSize()
                if self?.lanes.configuration.baseFontSize != size { self?.lanes.configuration.baseFontSize = size }
            }
            .store(in: &subscriptions)
    }

    /// The usage meters at the sidebar's foot are AgentsMate's. Settings ›
    /// Agent only says which Mac to read Claude's limits from; blank is this
    /// one. Read at launch.
    static var usageSources: [any AgentUsageSource] {
        AgentUsageSources.standard(claudeHost: UserDefaults.standard.string(forKey: AgentSettingsKey.usageHost))
    }

    /// The fallback workspace is independent of any repository checkout.
    static func workspaceDirectory() -> String { AgentWorkspace().root.path }

    /// 12 pt at FleetMate's text size; ⌘+ / ⌘- in a terminal add to it.
    static func scaledBaseFontSize() -> CGFloat {
        let scale = UserDefaults.standard.object(forKey: AppFontScale.storageKey) as? Double ?? AppFontScale.default
        return (12 * CGFloat(AppFontScale.clamp(scale))).rounded()
    }

    // MARK: Backends

    /// The backend for a command, registered the first time it is used.
    /// Remote wrappers attach persistent lanes and get the folder as their
    /// argument; everything else runs in the folder and drops to a shell
    /// when it ends.
    func backendID(for command: String) -> String {
        let command = command.trimmingCharacters(in: .whitespaces)
        let id = "cmd:" + command
        if lanes.backend(id: id) == nil { lanes.register(makeBackend(id: id, command: command)) }
        return id
    }

    private func makeBackend(id: String, command: String) -> CommandLaneBackend {
        let program = command.split(separator: " ").first.map { (String($0) as NSString).lastPathComponent } ?? ""
        let name = AgentLaunch.presets.first { $0.command == command }?.label ?? (program.isEmpty ? "Shell" : program)
        if program.hasSuffix("-remote") {
            // A duplicate asks the wrapper for a second lane in the folder
            // (`-n 2`); the wrappers name it "<folder>-2", Codex's with "cx-".
            let isCodex = program.hasPrefix("codex")
            let prefix = isCodex ? "cx-" : ""
            return .tmuxLane(id: id, displayName: name, command: command,
                             statusAgent: isCodex ? "codex" : "claude",
                             sessionIDFile: isCodex ? nil : { @Sendable lane in Self.claudeLaneIDFile(lane) },
                             stopCommand: isCodex ? nil : { @Sendable lane in Self.claudeLaneStopCommand(lane) },
                             variantFlag: "-n",
                             variantStatusName: { @Sendable lane in
                                 lane.variant.map { _ in Self.laneSessionName(lane, prefix: prefix) }
                             },
                             tmuxSessions: Self.tmuxSessions(program: program, folders: laneFolders))
        }
        var line = command
        // FleetMate keeps the CLIs current, so Codex must not update itself mid-session.
        if program == "codex", updater.isEnabled { line = line.replacingOccurrences(of: "codex", with: "codex -c check_for_update_on_startup=false", options: .anchored) }
        var backend = CommandLaneBackend(id: id, displayName: name, command: line, returnsToShell: !command.isEmpty)
        backend.extraDirectories = [workspace.root.path, brief.sessionDirectory.path]
        // Every hook Codex finds comes from the owner's own repos, so a lane starts without the review prompt.
        backend.codexBypassesHookTrust = true
        return backend
    }

    /// Which tmux sessions are this wrapper's lanes, so the ones with no row
    /// show under Detached. Either wrapper's session counts only when it
    /// works in one of FleetMate's folders (`AgentLaneScope`): the same
    /// wrappers run lanes for other apps and terminals too. The Codex
    /// wrapper names every lane's session "cx-<folder>[-<variant>]"; the
    /// Claude wrapper's carry no prefix of their own, named lanes
    /// ("-n boards") included. Codex's "cx-" sessions stay with Codex.
    ///
    /// A Claude row's session is named after its folder, as the wrapper
    /// names it, so the row also claims the Claude Code background session
    /// the wrapper starts now, which `backgroundBackend` lists.
    nonisolated static func tmuxSessions(program: String, folders: LaneFolders) -> TmuxLaneSessions {
        if program.hasPrefix("codex") {
            return TmuxLaneSessions(prefixes: ["cx-"], isRelevant: { @Sendable session in
                session.name.hasPrefix("cx-") && folders.contains(session)
            }, sessionName: TmuxLaneSessions.folderSessionName(prefix: "cx-"))
        }
        return TmuxLaneSessions(isRelevant: { @Sendable session in
                                    !session.name.hasPrefix("cx-") && folders.contains(session)
                                },
                                sessionName: { @Sendable lane in laneSessionName(lane, prefix: "") })
    }

    /// The session a lane wrapper names for a lane started from FleetMate:
    /// the prefix, the folder's name in lower case with spaces and dots as
    /// dashes, and "-<variant>" for a second lane in the folder.
    nonisolated static func laneSessionName(_ lane: AgentLane, prefix: String) -> String {
        let base = (lane.path as NSString).lastPathComponent.lowercased()
            .replacingOccurrences(of: " ", with: "-").replacingOccurrences(of: ".", with: "-")
        return prefix + base + (lane.variant.map { "-" + $0 } ?? "")
    }

    /// The file the Claude wrapper keeps the id of a lane's background
    /// session in, so the row holds that session (and Detached leaves it
    /// out) whatever the session is called. Read on this Mac only: a lane
    /// on another Mac keeps its file there.
    nonisolated static func claudeLaneIDFile(_ lane: AgentLane) -> URL? {
        ClaudeLaneIDFile.url(lane: laneSessionName(lane, prefix: ""), in: ClaudeLaneIDFile.directory())
    }

    /// Stop ends a Claude lane whichever kind of session holds it: the tmux
    /// session of older lanes, or the Claude Code background session the
    /// wrapper starts now. Each conversation is kept.
    nonisolated static func claudeLaneStopCommand(_ lane: AgentLane) -> [String] {
        ["sh", "-c", #"tmux kill-session -t "=$1" 2>/dev/null; claude stop "$1" 2>/dev/null; exit 0"#,
         "sh", laneSessionName(lane, prefix: "")]
    }

    /// Claude Code background sessions working in FleetMate's folders, so
    /// the ones no row attaches show under Detached. It attaches one by name
    /// with `claude attach` and stops it with `claude stop`.
    nonisolated static func backgroundBackend(folders: LaneFolders) -> ClaudeBackgroundLaneBackend {
        var backend = ClaudeBackgroundLaneBackend(id: "claude-bg", displayName: "Claude (background)")
        backend.isRelevant = { @Sendable session in folders.contains(session) }
        return backend
    }

    /// Set the folders whose sessions are FleetMate's, and look for Detached
    /// sessions again when they change.
    func updateLaneFolders() {
        if laneFolders.set(laneScope(baseline: workspaceFile.baseline)) { lanes.sweepForDetachedSessions() }
    }

    /// The folders whose sessions are FleetMate's. The rendered registry says
    /// which folders are this app's. The Repos workspace is every tracked
    /// checkout, so it is only the fallback.
    private func laneScope(baseline: TerminalWorkspace?) -> AgentLaneScope {
        AgentAppsRepoRegistry.loadCurrent().map {
            AgentLaneScope(registry: $0, hub: AgentHosts.load()?.hub?.name, workspaceRoot: workspace.root.path)
        } ?? AgentLaneScope(baseline: baseline, workspaceRoot: workspace.root.path)
    }

    /// Get a lane ready to start: settle a row that follows the default,
    /// write its brief, and hand it FleetMate's environment.
    private func prepare(_ lane: AgentLane) -> AgentLane {
        var lane = lane
        if lane.backendID == Self.followsDefaultID { lane.backendID = backendID(for: defaultLaunch.command) }
        routeToHost(&lane)
        brief.refresh()
        do {
            try workspace.prepare()
            workspaceError = nil
        } catch {
            workspaceError = "Could not prepare the agent workspace: \(error.localizedDescription)"
        }
        let directory = lane.path
        let place = whereabouts?(directory) ?? AgentWhereabouts(module: "FleetMate", workingDirectory: directory)
        let paths = brief.writeSessionBrief(id: lane.id, whereabouts: place)
        let command = (lanes.backend(id: lane.backendID) as? CommandLaneBackend)?.command ?? ""
        let program = command.split(separator: " ").first.map { (String($0) as NSString).lastPathComponent } ?? ""
        lane.promptFile = program == "codex" ? URL(fileURLWithPath: paths.codexValuePath)
            : program == "claude" ? URL(fileURLWithPath: paths.briefPath) : nil
        var env = [AgentBrief.briefVariable: paths.briefPath,
                   "FLEETMATE_WORKSPACE": workspace.root.path,
                   "FLEETMATE_INSTRUCTIONS": workspace.instructionsURL.path]
        if let file = lanes.sessionFile(for: lane.id) { env["FLEETMATE_SESSION"] = file.path }
        if updater.isEnabled {
            env["DISABLE_AUTOUPDATER"] = "1"
            if AgentLaunch.isAgent(command) { updater.updateIfStale() }
        }
        lane.environment = env
        // The person's own sessions report through AGENTSMATE_LANE.
        if !program.hasSuffix("-remote") { lane.statusMatch = .lane(lane.id) }
        return lane
    }

    /// A lane in a repository whose host is another machine starts, resumes
    /// and attaches there, through the remote wrapper for its agent, never as
    /// a local agent here. The hosts come from the registry and `hosts.conf`.
    /// A lane the person already sent to a host keeps it. A shell stays local,
    /// and so does a lane when this Mac has no wrapper to reach the host.
    private func routeToHost(_ lane: inout AgentLane) {
        guard let hosts = AgentHosts.load(),
              let route = LaneHostRouting.route(directory: lane.path, registry: AgentAppsRepoRegistry.loadCurrent(),
                                               selfName: hosts.selfName, hub: hosts.hub?.name,
                                               laneHosts: Set(hosts.laneHosts.map(\.name))),
              let current = lanes.backend(id: lane.backendID) as? CommandLaneBackend,
              let remote = LaneHostRouting.remoteCommand(for: current.command) else { return }
        let alreadyRemote = current.command.trimmingCharacters(in: .whitespaces) == remote
        guard alreadyRemote || AgentLaunch.isInstalled(remote) else { return }
        if !alreadyRemote { lane.backendID = backendID(for: remote) }
        if lane.host == nil { lane.host = route.laneHost }
    }

    // MARK: Sessions

    /// Open a session the person can close, beside the selected one's
    /// section. `show` false leaves the panel as it is, so a session started
    /// at launch waits behind the toolbar button.
    @discardableResult
    func open(_ launch: AgentLaunch, focus: Bool = true, show: Bool = true, start: Bool = true, origin: LaneChangeOrigin) -> AgentLane.ID {
        let directory = launch.directory.map { ($0 as NSString).expandingTildeInPath }
            ?? startDirectory?() ?? Self.workspaceDirectory()
        let section = lanes.selected.flatMap { rows[$0.id] == nil ? lanes.layout.section(of: $0.lane) : nil }
        // One resolved folder for the agent check and the session itself.
        let folder = AgentLaneStore.canonicalFolder(URL(fileURLWithPath: directory, isDirectory: true))
        var backend = backendID(for: launch.command)
        // A new session on the default agent follows Settings › Agent ›
        // New Sessions and moves off an agent near its usage limit; an
        // agent picked by name does not.
        if launch.command == defaultLaunch.command {
            backend = lanes.newSessionPlan(preferring: backend, in: folder).backendID
        }
        let lane = AgentLane(id: UUID().uuidString, title: launch.label, directory: folder,
                             backendID: backend, isClosable: true, section: section)
        lanes.add(lane, focus: focus, open: start, origin: origin)
        // A session the person starts from a page opens docked beside it.
        if show, origin != .person || !lanes.dockAgent(lane.id) { lanes.showDock() }
        return lane.id
    }

    var isShowing: Bool { lanes.dockVisible && !lanes.lanes.isEmpty }
    var isVisible: Bool { lanes.dockVisible }
    var isMaximized: Bool {
        get { lanes.dockMaximized }
        set { lanes.dockMaximized = newValue }
    }
    var selected: AgentLaneSession? { lanes.selected }
    var hasOwnSessions: Bool { lanes.lanes.contains { rows[$0.id] == nil } }

    /// Show the panel. With nothing chosen yet, the first repository row
    /// opens; a session in FleetMate's own folder starts only when there are
    /// no repositories to work in.
    func show(defaultLaunch: AgentLaunch) {
        if lanes.selected != nil {
            lanes.showDock()
        } else if let first = lanes.displayOrder.first(where: { rows[$0.id] != nil }) {
            lanes.showDock()
            // Showing the panel is not choosing a lane: whatever reappears was recorded when the person opened it.
            lanes.open(first.id, origin: .system)
        } else {
            open(defaultLaunch, origin: .system)
        }
    }

    /// Show the agent docked beside the page, for something to paste into it; with none chosen yet, the panel.
    func showDocked(defaultLaunch: AgentLaunch) {
        if lanes.selected == nil || !lanes.dockAgent() { show(defaultLaunch: defaultLaunch) }
    }

    /// Whether the tracked or synced repositories gave the list any rows.
    var hasRepoRows: Bool { !rows.isEmpty }

    /// Open the panel filling the window. Its Restore Panel button, ⇧⌘↩
    /// and View › Terminal Split View put it under the tab instead.
    func expand(defaultLaunch: AgentLaunch) {
        lanes.dockMaximized = true
        show(defaultLaunch: defaultLaunch)
    }

    func hide() { lanes.hideDock() }

    func toggle(defaultLaunch: AgentLaunch) {
        if isShowing { hide() } else { expand(defaultLaunch: defaultLaunch) }
    }

    /// Whether a terminal has the keyboard in the key window.
    var hasKeyboardFocus: Bool { isShowing && NSApp.keyWindow?.firstResponder is AgentTerminalView }
    func adjustFont(by points: CGFloat) { lanes.adjustFont(by: points) }
    func resetFont() { lanes.resetFont() }

    /// Put `text` into a running agent's input without pressing Return,
    /// selecting that session. Returns false when no agent takes it; the
    /// caller copies the text instead.
    @discardableResult
    func insert(_ text: String) -> Bool {
        let order = [lanes.selected].compactMap { $0 } + lanes.displayOrder.compactMap { lanes.sessions[$0.id] }
        guard let session = order.first(where: { $0.programIsForeground && $0.view.acceptsBracketedPaste }) else { return false }
        // The person's Send to Agent: docked beside the page it came from.
        if !lanes.dockAgent(session.id) {
            lanes.open(session.id, origin: .person)
            lanes.showDock()
        }
        return session.send(text)
    }

    func terminateAll() {
        saveRestore()
        lanes.detachAll()
        try? FileManager.default.removeItem(at: brief.sessionDirectory)
    }

    // MARK: Workspaces file

    @Published private(set) var workspaceFile = TerminalWorkspaceFile() {
        // Detached follows the repositories the Repos workspace lists.
        didSet { if workspaceFile.baseline != oldValue.baseline { updateLaneFolders() } }
    }
    @Published private(set) var workspaceFileError: String?

    func reloadWorkspaces() {
        do {
            let file = try TerminalWorkspaceStore.load()
            if file != workspaceFile { workspaceFile = file }
            workspaceFileError = nil
        } catch {
            workspaceFileError = "Could not read \(TerminalWorkspaceStore.abbreviate(TerminalWorkspaceStore.defaultPath)): \(error.localizedDescription)"
        }
    }

    private func writeWorkspaces(_ change: (inout TerminalWorkspaceFile) -> Void) {
        reloadWorkspaces()
        guard workspaceFileError == nil else { return }
        var file = workspaceFile
        change(&file)
        do {
            try TerminalWorkspaceStore.save(file)
            workspaceFile = file
        } catch {
            workspaceFileError = "Could not save the workspaces: \(error.localizedDescription)"
        }
    }

    private func command(of lane: AgentLane) -> String {
        if lane.backendID == Self.followsDefaultID { return defaultLaunch.command }
        return String(lane.backendID.dropFirst("cmd:".count))
    }

    private func entry(for lane: AgentLane, onlyCustomName: Bool = true) -> TerminalWorkspace.Session {
        let session = lanes.sessions[lane.id]
        let row = rows[lane.id]
        let directory = row?.directory ?? session?.currentDirectory ?? lane.path
        return TerminalWorkspace.Session(
            name: lanes.layout.names[lane.id], label: row?.label,
            command: row?.followsDefault == true ? nil : command(of: lane),
            directory: TerminalWorkspaceStore.abbreviate(directory),
            pinned: lanes.layout.pinned.contains(lane.id) ? true : nil,
            id: row?.entryId)
    }

    /// The sessions open now, by section, as a workspace named `name`.
    func snapshot(named name: String) -> TerminalWorkspace {
        let sections = lanes.groups.filter { !$0.isPinned }.map { group in
            TerminalWorkspace.Section(
                name: group.section ?? "Sessions",
                collapsed: group.section.map { lanes.layout.collapsed.contains($0) } == true ? true : nil,
                sessions: group.lanes.map { entry(for: $0) })
        }
        let pinned = lanes.groups.first { $0.isPinned }?.lanes ?? []
        var all = sections
        for lane in pinned {
            let name = lanes.layout.section(of: lane) ?? "Sessions"
            if let index = all.firstIndex(where: { $0.name == name }) { all[index].sessions.append(entry(for: lane)) }
            else { all.append(.init(name: name, sessions: [entry(for: lane)])) }
        }
        return TerminalWorkspace(name: name, show: true, fullWindow: isMaximized && isVisible ? true : nil, sections: all)
    }

    func saveWorkspace(named name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let workspace = snapshot(named: name)
        writeWorkspaces { $0.upsert(workspace) }
    }

    func deleteWorkspace(named name: String) { writeWorkspaces { $0.remove(named: name) } }
    func setOpenAtLaunch(_ name: String?) { writeWorkspaces { $0.openAtLaunch = name } }

    /// Open a workspace's sessions beside any already open; one open with the
    /// same name, command and folder is not opened twice.
    func open(workspace: TerminalWorkspace, show: Bool? = nil, origin: LaneChangeOrigin) {
        var first: AgentLane.ID?
        for section in workspace.sections {
            let name = section.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let sectionName = name == "Sessions" ? nil : name
            if let sectionName {
                lanes.addSection(sectionName)
                if section.collapsed == true { lanes.layout.collapsed.insert(sectionName) }
            }
            for saved in section.sessions {
                let wanted = saved.command ?? (workspace.source == TerminalWorkspaceBaseline.source ? defaultLaunch.command : "")
                let directory = saved.directory.map { TerminalWorkspaceStore.expand($0) }
                let title = saved.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                let already = lanes.lanes.contains { lane in
                    command(of: lane) == wanted && lanes.layout.names[lane.id] == title
                        && (directory == nil || LaneStatusMatch.normalizedPath(lane.path) == LaneStatusMatch.normalizedPath(directory!))
                }
                if already { continue }
                let id = open(AgentLaunch(command: wanted, directory: directory), focus: false, show: false, start: false, origin: .system)
                if let title, !title.isEmpty { lanes.rename(id, to: title) }
                lanes.move(id, to: sectionName)
                if saved.pinned == true { lanes.setPinned(id, true) }
                if first == nil { first = id }
            }
        }
        if first == nil && show == nil { return }
        // The person opening a workspace from the menu starts its first session; one opened at launch is only shown.
        if let first { lanes.open(first, focus: true, origin: origin, intent: origin == .person ? .resume : .select) }
        if show ?? workspace.show ?? true {
            lanes.showDock()
            isMaximized = workspace.fullWindow ?? false
        }
    }

    // MARK: Restore at relaunch

    /// Reopen sessions at launch (Settings › Agent). Default on.
    var restoresSessions: Bool {
        UserDefaults.standard.object(forKey: AgentSettingsKey.restoreSessions) as? Bool ?? true
    }

    /// Put the sessions open when FleetMate last quit back in the list,
    /// waiting to start, with agents set to resume their conversation.
    func restoreLastSessions() {
        guard !AppEdition.current.isTicketsOnly, restoresSessions, !restored,
              let restore = workspaceFile.restore else { return }
        restored = true
        var first: AgentLane.ID?
        for section in restore.sections {
            let name = section.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            for saved in section.sessions {
                let command = saved.command ?? ""
                let directory = saved.directory.map { TerminalWorkspaceStore.expand($0) }
                if let directory, !laneFolders.current.contains(directory: directory) { continue }
                // A repository row resumes when next chosen.
                if let directory, let (id, _) = rows.first(where: {
                    $0.value.directory == TerminalWorkspaceBaseline.normalized(directory) && $0.value.entryId == saved.id
                }) {
                    lanes.sessions[id]?.resumeOnStart = saved.resume == true
                    continue
                }
                // A session left in FleetMate's own folder is not brought
                // back while there are repositories to work in instead.
                if hasRepoRows, directory == nil
                    || TerminalWorkspaceBaseline.normalized(directory!) == TerminalWorkspaceBaseline.normalized(Self.workspaceDirectory()) {
                    continue
                }
                let id = open(AgentLaunch(command: command, directory: directory), focus: false, show: false, start: false, origin: .system)
                if let title = saved.name, !title.isEmpty { lanes.rename(id, to: title) }
                lanes.move(id, to: name == "Sessions" ? nil : name)
                if saved.pinned == true { lanes.setPinned(id, true) }
                lanes.sessions[id]?.resumeOnStart = saved.resume == true
                if first == nil { first = id }
            }
        }
        // ⌃` brings the first one back, resuming, rather than a new session.
        if lanes.selected == nil, let first { lanes.selectedID = first }
    }

    /// Record the running sessions for the next launch.
    private func saveRestore() {
        guard !AppEdition.current.isTicketsOnly, restoresSessions else { return }
        let running = lanes.displayOrder.filter { lanes.sessions[$0.id]?.isAttached == true }
        var sections: [TerminalWorkspace.Section] = []
        for lane in running {
            let name = lanes.layout.section(of: lane) ?? "Sessions"
            var saved = entry(for: lane)
            saved.command = command(of: lane)
            saved.resume = AgentResume.command(saved.command ?? "") != nil ? true : nil
            if let index = sections.firstIndex(where: { $0.name == name }) { sections[index].sessions.append(saved) }
            else { sections.append(.init(name: name, sessions: [saved])) }
        }
        let restore = TerminalWorkspace(name: "Last Sessions", sections: sections)
        writeWorkspaces { $0.restore = sections.isEmpty ? nil : restore }
    }

    // MARK: Repos workspace

    /// The registry's checkouts the Repos tab knows and shows.
    private func repoCheckouts() -> [TerminalWorkspaceBaseline.Checkout] {
        let store = RepoRegistryStore()
        guard let document = try? store.load() else { return [] }
        return TerminalWorkspaceBaseline.checkouts(
            from: document, excluding: TerminalWorkspaceBaseline.hiddenRepoIds(registryPath: store.registryPath))
    }

    var hasRepoCheckouts: Bool { !repoCheckouts().isEmpty }

    /// The Repos workspace's sessions as rows know them: an added session
    /// by its id, the rest by folder as compared.
    private var baselineKeys: Set<String> {
        Set((workspaceFile.baseline?.sections ?? []).flatMap(\.sessions).compactMap(\.rowKey))
    }

    private static func rowID(directory: String, entryId: String?) -> AgentLane.ID {
        "repo:" + (entryId ?? directory)
    }

    /// Keep the Repos workspace in step with the tracked repositories and
    /// show it in the list: one section per host, one row per repository,
    /// each starting in its folder the first time it is chosen.
    func syncBaseline() {
        guard !AppEdition.current.isTicketsOnly else { return }
        reloadWorkspaces()
        guard workspaceFileError == nil else { return }
        var file = workspaceFile
        if file.syncBaseline(with: repoCheckouts(), defaultCommand: defaultLaunch.command) {
            do {
                try TerminalWorkspaceStore.save(file)
                workspaceFile = file
            } catch {
                workspaceFileError = "Could not save the workspaces: \(error.localizedDescription)"
            }
        }
        updateLaneFolders()
        applyBaselineToList()
        watchRegistry()
    }

    /// Add a lane for every Repos workspace session not in the list yet and
    /// take out rows, not yet started, whose session left the workspace.
    private func applyBaselineToList() {
        let scope = laneFolders.current
        let wanted = Set((workspaceFile.baseline?.sections ?? []).flatMap(\.sessions)
            .filter { scope.contains(directory: $0.directory) }.compactMap(\.rowKey))
        for (id, row) in rows where !wanted.contains(row.entryId ?? row.directory) && lanes.sessions[id]?.isStarted != true {
            rows.removeValue(forKey: id)
            lanes.close(id, origin: .system)   // a row left the workspace
        }
        let repoIdByDirectory = repoIdsByDirectory()
        let repoNameByDirectory = repoNamesByDirectory()
        defer {
            applyRepoIcons(adopting: true)
            dropEmptyHostSections()
        }
        for section in workspaceFile.baseline?.sections ?? [] {
            let name = section.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            // A section is not added to the list's saved order: that order
            // is the person's own, and one written here froze the sections in
            // the order they were first seen, ahead of the default
            // (RepositoryDefaultOrder). Each lane names its section already.
            if section.collapsed == true, Self.markBaselineSectionSeen(name) { lanes.layout.collapsed.insert(name) }
            for saved in section.sessions {
                guard let directory = saved.directory, scope.contains(directory: directory) else { continue }
                let key = TerminalWorkspaceBaseline.normalized(directory)
                let id = Self.rowID(directory: key, entryId: saved.id)
                guard rows[id] == nil else { continue }
                let path = TerminalWorkspaceStore.expand(directory)
                if saved.id == nil, let repoId = repoIdByDirectory[key] { repoIds[id] = repoId }
                rows[id] = Row(directory: key, entryId: saved.id, label: saved.label, followsDefault: saved.command == nil)
                let lane = AgentLane(id: id, title: saved.label ?? repoNameByDirectory[key] ?? (path as NSString).lastPathComponent,
                                     directory: URL(fileURLWithPath: path, isDirectory: true),
                                     backendID: saved.command.map(backendID(for:)) ?? Self.followsDefaultID,
                                     isClosable: true, section: name)
                lanes.add(lane, focus: false, open: false, origin: .system)
                // The workspace says where a repository row goes; a section
                // the list remembers from before it was regrouped gives way.
                if let assigned = lanes.layout.assignments[id], assigned != name { lanes.move(id, to: name) }
                if let title = saved.name?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
                   lanes.layout.names[id] == nil { lanes.rename(id, to: title) }
                if saved.pinned == true { lanes.setPinned(id, true) }
                lanes.sessions[id]?.resumeOnStart = saved.resume == true
            }
        }
    }

    private static let seenSectionsKey = "agentTerminal.baselineSectionsSeen"

    /// Whether `name` is a section the Repos workspace brings for the first
    /// time here, so its collapsed state applies once and the person's later
    /// choice stands.
    private static func markBaselineSectionSeen(_ name: String) -> Bool {
        var seen = UserDefaults.standard.stringArray(forKey: seenSectionsKey) ?? []
        guard !seen.contains(name) else { return false }
        seen.append(name)
        UserDefaults.standard.set(seen, forKey: seenSectionsKey)
        return true
    }

    private static let defaultSectionOrderKey = "agentTerminal.sectionOrderDefaulted.v1"

    /// Once, give up a saved section order so the default shows: earlier
    /// builds saved every section in the order first seen (alphabetical by
    /// project, GitHub owners among them), which outranked the default. A
    /// section the person arranges afterwards is saved and kept.
    func resetFrozenSectionOrderOnce() {
        guard !UserDefaults.standard.bool(forKey: Self.defaultSectionOrderKey) else { return }
        UserDefaults.standard.set(true, forKey: Self.defaultSectionOrderKey)
        if !lanes.layout.sections.isEmpty { lanes.layout.sections = [] }
    }

    /// The one-section-per-host headings an older build made, once
    /// regrouping by project and owner has left them empty.
    private func dropEmptyHostSections() {
        let hosts = [RepoProvider.azureDevOps, .gitHub].map(TerminalWorkspaceBaseline.sectionTitle)
        for name in hosts where lanes.layout.sections.contains(name)
            && !lanes.lanes.contains(where: { lanes.layout.section(of: $0) == name }) {
            lanes.removeSection(name)
        }
    }

    /// Each registry repository's own name (its remote's, not its folder's) by folder, so a row with no label
    /// is titled the same on every Mac.
    private func repoNamesByDirectory() -> [String: String] {
        guard let document = try? RepoRegistryStore().load() else { return [:] }
        var out: [String: String] = [:]
        for entry in document.entries {
            let name = entry.key.displayName.split(separator: "/").last.map(String.init) ?? entry.key.displayName
            if !name.isEmpty { out[TerminalWorkspaceBaseline.normalized(entry.path)] = name }
        }
        return out
    }

    /// Registry id of each tracked checkout, by its folder as compared.
    private func repoIdsByDirectory() -> [String: String] {
        guard let document = try? RepoRegistryStore().load() else { return [:] }
        var out: [String: String] = [:]
        for entry in document.entries { out[TerminalWorkspaceBaseline.normalized(entry.path)] = entry.key.id }
        return out
    }

    /// Give each repository row the icon and colour chosen for its repository.
    /// A choice made on the row before the repository had one is adopted.
    private func applyRepoIcons(adopting: Bool) {
        let icons = RepoIcons.shared
        for (laneId, repoId) in repoIds where rows[laneId] != nil {
            if let choice = icons.choice(for: repoId) {
                let icon = LaneIcon(choice.icon)
                guard lanes.layout.icons[laneId] != icon?.stringValue
                        || lanes.layout.tints[laneId]?.uppercased() != choice.tint?.uppercased() else { continue }
                lanes.setIcon(icon, tint: choice.tint, for: laneId)
            } else if adopting, let stored = lanes.layout.icons[laneId], LaneIcon(stored) != nil {
                icons.set(RepoIconChoice(icon: stored, tint: lanes.layout.tints[laneId]), for: repoId)
            } else if lanes.layout.icons[laneId] != nil || lanes.layout.tints[laneId] != nil {
                lanes.setIcon(nil, tint: nil, for: laneId)
            }
        }
    }

    /// Write the list's repository rows back to the Repos workspace: their
    /// names, pins, sections and order, and the absence of removed rows.
    private func persistBaselineRows() {
        guard workspaceFile.baselineIndex != nil, !rows.isEmpty || workspaceFile.baseline?.sessionCount ?? 0 > 0 else { return }
        let out = lanes.displayOrder.compactMap { lane -> TerminalWorkspaceBaseline.Row? in
            guard let row = rows[lane.id] else { return nil }
            return TerminalWorkspaceBaseline.Row(
                id: row.entryId, directory: TerminalWorkspaceStore.abbreviate(lane.path),
                label: row.label, section: lanes.layout.section(of: lane) ?? "Sessions",
                name: lanes.layout.names[lane.id] ?? "",
                pinned: lanes.layout.pinned.contains(lane.id),
                command: row.followsDefault ? nil : command(of: lane))
        }
        // Rows outside this app's registry are not listed, and stay in the
        // file, so changing the registry back brings them back as they were.
        let scope = laneFolders.current
        let kept = (workspaceFile.baseline?.sections ?? []).flatMap { section in
            section.sessions.compactMap { saved -> TerminalWorkspaceBaseline.Row? in
                guard let directory = saved.directory, !scope.contains(directory: directory) else { return nil }
                return TerminalWorkspaceBaseline.Row(id: saved.id, directory: directory, label: saved.label,
                                                     section: section.name, name: saved.name ?? "",
                                                     pinned: saved.pinned == true, command: saved.command)
            }
        }
        var order = lanes.sectionNames
        for row in kept where !order.contains(row.section) { order.append(row.section) }
        let collapsed = lanes.layout.collapsed
        writeWorkspaces { file in
            guard let index = file.baselineIndex else { return }
            TerminalWorkspaceBaseline.write(out + kept, sections: order, collapsed: collapsed, to: &file.workspaces[index])
        }
    }

    private var registryWatch: Timer?
    private var registryModified: RegistryStamp?

    /// Sync again whenever the repository registry changes.
    private func watchRegistry() {
        registryModified = registryModificationDate()
        guard registryWatch == nil else { return }
        registryWatch = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let modified = self.registryModificationDate()
                if modified != self.registryModified { self.syncBaseline() }
            }
        }
    }

    /// The tracked repositories' registry and the rendered agent-apps
    /// registry, which decides the folders whose sessions are FleetMate's. The
    /// second is written by another tool, so a running app must follow it.
    private func registryModificationDate() -> RegistryStamp {
        RegistryStamp(files: [RepoRegistryStore.defaultRegistryPath, AgentAppsRepoRegistry.currentPath])
    }

    /// Rebuild the Repos workspace from the checkouts now, keeping its name
    /// and place; every other workspace is left alone. Returns the Repos rows
    /// the list holds afterwards. When the rebuilt workspace would list no row
    /// here, nothing is written and it fails, so a sidebar reset closes nothing.
    @discardableResult
    func regenerateBaselineWorkspace() -> SidebarRegeneration {
        guard var baseline = TerminalWorkspaceBaseline.make(from: repoCheckouts()) else {
            let message = "No repositories are checked out yet. Clone one in Development › Repos."
            workspaceFileError = message
            return .failed(message)
        }
        guard laneScope(baseline: baseline).listedSessionCount(in: baseline) > 0 else {
            let message = "None of the \(baseline.sessionCount) checked-out repositories is one of FleetMate's, "
                + "so the Repos workspace was left as it was."
            workspaceFileError = message
            return .failed(message)
        }
        writeWorkspaces { file in
            file.generateFromRepos = nil
            if let index = file.baselineIndex {
                baseline.name = file.workspaces[index].name
                file.workspaces[index] = baseline
            } else {
                file.workspaces.insert(baseline, at: 0)
            }
        }
        for (id, _) in rows where lanes.sessions[id]?.isStarted != true {
            rows.removeValue(forKey: id)
            lanes.close(id, origin: .system)   // a row left the workspace
        }
        updateLaneFolders()
        applyBaselineToList()
        // The rows just closed and added again, and any an earlier close took
        // away, are not taken away again by a close the shared list remembers.
        let loaded = Set(rows.keys)
        lanes.forgetSharedCloses(of: loaded)
        return .loaded(loaded)
    }

    /// Add checkouts the Repos workspace lacks, keeping every edit to it.
    func addMissingReposToBaseline() {
        let checkouts = repoCheckouts()
        guard !checkouts.isEmpty else {
            workspaceFileError = "No repositories are checked out yet. Clone one in Development › Repos."
            return
        }
        writeWorkspaces { file in
            file.generateFromRepos = nil
            if let index = file.baselineIndex {
                TerminalWorkspaceBaseline.addMissing(checkouts, to: &file.workspaces[index])
            } else if let baseline = TerminalWorkspaceBaseline.make(from: checkouts) {
                file.workspaces.insert(baseline, at: 0)
            }
        }
        applyBaselineToList()
    }
}

/// UserDefaults keys for the person's own agent settings. Unset falls back to
/// the managed defaults in FleetMateConfig.
enum AgentSettingsKey {
    static let command = "agentCommand"
    static let autoStart = "agentAutoStart"
    static let repos = "agentRepos"
    static let panelHeight = "agentPanelHeight"
    /// The terminal was last open filling the window rather than split.
    static let lastFullWindow = "agentTerminalLastFullWindow"
    /// Session list filters, sort and search in the terminal's sidebar.
    /// The session list's width, dragged at its divider.
    static let listWidth = "agentTerminalListWidth"
    static let filterActive = "agentTerminalFilterActive"
    static let filterRunning = "agentTerminalFilterRunning"
    static let filterPaused = "agentTerminalFilterPaused"
    static let sortMode = "agentTerminalSortMode"
    /// Points the terminal's text is above or below the app's text size.
    static let fontOffset = "agentTerminalFontOffset"
    /// Keep codex and claude at their latest versions. Default on.
    static let keepClisCurrent = "agentKeepClisCurrent"
    /// Reopen the sessions open at quit, agents resuming. Default on.
    static let restoreSessions = "agentRestoreSessions"
    /// An ssh destination whose status line writes Claude's usage cache, for
    /// a Mac whose sessions all run their agents there. Empty reads this Mac's.
    static let usageHost = "agentUsageHost"
}

/// Folders that the Detached rules read off the main actor, kept current by
/// the store.
final class LaneFolders: @unchecked Sendable {
    private let lock = NSLock()
    private var folders = AgentLaneScope()

    var current: AgentLaneScope { lock.withLock { folders } }

    /// Whether a session works in one of the folders.
    func contains(_ session: DiscoveredSession) -> Bool {
        current.contains(directory: session.directory, host: session.host)
    }

    /// Returns whether the folders changed.
    @discardableResult
    func set(_ new: AgentLaneScope) -> Bool {
        lock.withLock {
            guard folders != new else { return false }
            folders = new
            return true
        }
    }
}
