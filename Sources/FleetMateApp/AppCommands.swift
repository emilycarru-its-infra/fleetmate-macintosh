import SwiftUI
import AgentsMate
import AppKit
import FleetMateCore
import DevMateUI

// MARK: - Command bus

/// An action a menu command asks the frontmost tab to perform.
///
/// Menu commands live in the `App` scene, which has no route into the state of
/// whichever tab view is on screen. Rather than hoist every view's `@State` up
/// to `AppState` just to reach it from a menu, commands are broadcast and the
/// visible tab picks up the ones it understands. Only one tab view exists at a
/// time (`ContentView.tabContent` switches wholesale), so there is no ambiguity
/// about who responds.
enum AppCommand: Equatable {
    case refresh
    case newItem
    case find
    case toggleFilters
    case clearFilters
    case showListView
    case showBoardView
    case showInbox
    case scan
    case selectOnline
}

/// A command plus a unique token.
///
/// The token is what makes pressing ⌘R twice in a row register as two refreshes
/// — without it the published value would be unchanged the second time and
/// `onChange` would never fire.
struct AppCommandRequest: Equatable {
    let id = UUID()
    let command: AppCommand
}

private struct AppCommandReceiver: ViewModifier {
    @EnvironmentObject var appState: AppState
    let handler: (AppCommand) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: appState.pendingCommand) { _, request in
            guard let request else { return }
            handler(request.command)
        }
    }
}

extension View {
    /// Handle menu commands aimed at this tab. Ignore the ones that don't apply.
    func onAppCommand(_ handler: @escaping (AppCommand) -> Void) -> some View {
        modifier(AppCommandReceiver(handler: handler))
    }
}

// MARK: - Menus

struct FleetMateCommands: Commands {
    @ObservedObject var appState: AppState
    /// The run view in the focused window; while it has the keyboard, Back,
    /// Forward and Find act on it.
    @FocusedValue(\.runDetailModel) private var runDetail
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var editorFocus = TicketEditorFocus.shared
    @AppStorage(AppFontScale.storageKey) private var fontScale: Double = AppFontScale.default
    @AppStorage(DiffLayout.storageKey) private var diffLayout: DiffLayout = .split

    /// The settings slider's own step, so the menu and the slider always land
    /// on the same values.
    private let zoomStep = AppFontScale.step

    private var selectedTab: AppTab { appState.selectedTab }

    private var enabledTabs: [AppTab] {
        AppTab.enabledTabs(config: appState.config, modules: appState.modules)
    }

    /// A run's outline is on screen, so Back and Forward step through what was
    /// read there before they leave the tab.
    private var runDetailHasKeyboard: Bool {
        runDetail != nil && appState.selectedTab == .development && appState.development.segment == .pipelines
    }

    var body: some Commands {
        RunDetailCommands(navigation: false)
        TicketFormatCommands()
        CommandGroup(after: .appSettings) {
            Button("Sign In to TeamDynamix…") { appState.signInToTdxInteractively() }
                .disabled(!appState.config.isTdxConfigured)
        }
        CommandGroup(before: .windowList) {
            Button("Activity Log") { openWindow(id: ActivityLogView.windowId) }
                .keyboardShortcut("l", modifiers: [.command, .option])
            Divider()
        }

        CommandGroup(replacing: .newItem) {
            Button(newItemTitle) { appState.perform(.newItem) }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!canCreateInSelectedTab)
        }

        // Cut/Copy/Paste/Select All are already here — AppKit supplies them and
        // routes them down the responder chain. A hand-rolled Select All used to
        // sit alongside, giving the Edit menu two identical items.
        CommandGroup(after: .pasteboard) {
            Divider()

            Button("Find") {
                if let runDetail, appState.selectedTab == .development, appState.development.segment == .pipelines,
                   runDetail.selection != nil {
                    runDetail.requestFind()
                } else {
                    appState.tabSearchFocusRequest += 1
                }
            }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(!hasSearchField && runDetail?.selection == nil)
            // Command-K is Link while a rich text editor has the keyboard, so
            // Search Everything gives it up for that time.
            if editorFocus.richActive {
                Button("Search Everything") { appState.globalSearchFocusRequest += 1 }
            } else {
                Button("Search Everything") { appState.globalSearchFocusRequest += 1 }
                    .keyboardShortcut("k", modifiers: .command)
            }
        }

        if !AppEdition.current.isTicketsOnly {
            CommandMenu("Manage") {
                Button("Scan Room") { appState.perform(.scan) }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(selectedTab != .manage)
                Button("Select All Online") { appState.perform(.selectOnline) }
                    .keyboardShortcut("a", modifiers: [.command, .option])
                    .disabled(selectedTab != .manage)
            }
        }

        CommandGroup(before: .toolbar) {
            // While a terminal has the keyboard, Back and Forward move through
            // the sessions visited, and the tab keys through the sessions,
            // as zoom acts on the terminal's text below.
            Button("Back") {
                if terminalHasKeyboard, lanes.canGoBack { lanes.goBack() }
                else if runDetailHasKeyboard, runDetail?.canGoBack == true { runDetail?.goBack() }
                else { appState.goBack() }
            }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!appState.canGoBack && !lanes.canGoBack && !(runDetailHasKeyboard && runDetail?.canGoBack == true))
            Button("Forward") {
                if terminalHasKeyboard, lanes.canGoForward { lanes.goForward() }
                else if runDetailHasKeyboard, runDetail?.canGoForward == true { runDetail?.goForward() }
                else { appState.goForward() }
            }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!appState.canGoForward && !lanes.canGoForward && !(runDetailHasKeyboard && runDetail?.canGoForward == true))

            Divider()

            ForEach(Array(AppTab.editionTabs().enumerated()), id: \.element.id) { index, tab in
                Button(tab.rawValue) { appState.selectedTab = tab }
                    .keyboardShortcut(tabShortcut(index), modifiers: .command)
                    .disabled(!tab.isEnabled(config: appState.config, modules: appState.modules))
            }

            Divider()

            Button("Go to Next Tab") { terminalHasKeyboard ? lanes.cycle(by: 1) : cycleTab(by: 1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Go to Previous Tab") { terminalHasKeyboard ? lanes.cycle(by: -1) : cycleTab(by: -1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])

            Divider()

            Button("as List") { appState.perform(.showListView) }
                .keyboardShortcut("1", modifiers: [.command, .option])
                .disabled(!hasListAndBoard)
            Button("as Board") { appState.perform(.showBoardView) }
                .keyboardShortcut("2", modifiers: [.command, .option])
                .disabled(!hasListAndBoard)
            Button("Inbox") { appState.perform(.showInbox) }
                .keyboardShortcut("3", modifiers: [.command, .option])
                .disabled(!hasListAndBoard)

            Divider()

            // Pull request and commit changes, side by side or inline.
            if !AppEdition.current.isTicketsOnly {
                Picker("Diff Layout", selection: $diffLayout) {
                    ForEach(DiffLayout.allCases) { layout in
                        Text(layout.title).tag(layout)
                    }
                }
                Divider()
            }

            if !AppEdition.current.isTicketsOnly {
                Menu("Sort Queries By") {
                    QuerySortMenuItems()
                }
                .disabled(selectedTab != .projects || !appState.config.isDevOpsConfigured)
                // Development › Pulls grouped by repository. The model lives on
                // AppState, so these act on it directly.
                Button("Expand All Groups") { appState.development.setAllPullGroups(collapsed: false) }
                    .disabled(selectedTab != .development)
                Button("Collapse All Groups") { appState.development.setAllPullGroups(collapsed: true) }
                    .disabled(selectedTab != .development)

                Divider()
            }

            Button("Show Filters") { appState.perform(.toggleFilters) }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(!hasFilterPanel)
            Button("Clear Filters") { appState.perform(.clearFilters) }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(!hasFilters)

            Divider()

            Button("Refresh") { appState.perform(.refresh) }
                .keyboardShortcut("r", modifiers: .command)

            Divider()

            if !AppEdition.current.isTicketsOnly {
                AgentTerminalMenuItems(terminals: appState.terminals,
                                       defaultLaunch: { appState.agentDefaultLaunch })
                Button("Terminal Split View") {
                    AgentTerminalDock.splitView(appState.terminals, defaultLaunch: appState.agentDefaultLaunch)
                }
                Button("New Terminal Session") { appState.terminals.open(appState.agentDefaultLaunch, origin: .person) }
                    .keyboardShortcut("t", modifiers: .command)
                Button("Terminal Full Window") {
                    let terminals = appState.terminals
                    if terminals.selected == nil { terminals.open(appState.agentDefaultLaunch, origin: .person) }
                    terminals.lanes.showDock()
                    terminals.isMaximized.toggle()
                }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                AgentWorkspaceMenuItems(terminals: appState.terminals)

                Divider()
            }

            // While a terminal has the keyboard, zoom acts on the terminal's
            // own text, as in Terminal; elsewhere on the whole app.
            Button("Zoom In") {
                if appState.terminals.hasKeyboardFocus { appState.terminals.adjustFont(by: 1) }
                else { setScale(fontScale + zoomStep) }
            }
                .keyboardShortcut("+", modifiers: .command)
            Button("Zoom Out") {
                if appState.terminals.hasKeyboardFocus { appState.terminals.adjustFont(by: -1) }
                else { setScale(fontScale - zoomStep) }
            }
                .keyboardShortcut("-", modifiers: .command)
            Button("Actual Size") {
                if appState.terminals.hasKeyboardFocus { appState.terminals.resetFont() }
                else { fontScale = AppFontScale.default }
            }
                .keyboardShortcut("0", modifiers: .command)
        }

        // The Agent menu is AgentsMate's, the same in every app: the lanes,
        // moving between them, and the selected one's own menu. Back and
        // Forward, ⌘1–⌘9 and text size stay with the app's own commands above.
        if !AppEdition.current.isTicketsOnly {
            // Agents mode on ⇧⌘A is bound here, once: the switcher's Agents segment
            // carries no shortcut of its own.
            AgentLaneCommands(store: lanes, menuTitle: "Agent", labels: AgentTerminalStore.labels,
                              numberShortcuts: false, fontCommands: false, historyCommands: false,
                              agentsMode: AgentsModeSwitch(isOn: { appState.terminals.isShowing }, store: lanes) {
                                  appState.terminals.toggle(defaultLaunch: appState.agentDefaultLaunch)
                              }) {
                lanes.showDock()
            }
        }
    }

    // MARK: Per-tab capability

    /// Name what ⌘N will actually make, so the File menu isn't a bare "New".
    private var newItemTitle: String {
        switch selectedTab {
        case .tickets:  "New Ticket…"
        case .projects: "New Work Item…"
        default:        "New"
        }
    }

    private var canCreateInSelectedTab: Bool {
        selectedTab == .tickets || selectedTab == .projects
    }

    /// Every tab has a search field — the Dashboard's is the global
    /// cross-system search in its header.
    private var hasSearchField: Bool { true }

    private var hasFilterPanel: Bool {
        [.devices, .inventory, .tickets].contains(selectedTab)
    }

    /// Projects has no filter popover but does have filters to clear.
    private var hasFilters: Bool {
        hasFilterPanel || selectedTab == .projects
    }

    private var hasListAndBoard: Bool {
        selectedTab == .tickets
    }

    // MARK: Actions

    private func tabShortcut(_ index: Int) -> KeyEquivalent {
        KeyEquivalent(Character("\(index + 1)"))
    }

    private var lanes: AgentLaneStore { appState.terminals.lanes }
    /// TicketsMate has no agent terminal, so its keys always act on the app.
    private var terminalHasKeyboard: Bool {
        !AppEdition.current.isTicketsOnly && appState.terminals.hasKeyboardFocus
    }

    private func cycleTab(by offset: Int) {
        let tabs = enabledTabs
        guard !tabs.isEmpty else { return }
        let current = tabs.firstIndex(of: selectedTab) ?? 0
        let next = (current + offset + tabs.count) % tabs.count
        appState.selectedTab = tabs[next]
    }

    private func setScale(_ value: Double) {
        fontScale = AppFontScale.clamp((value / AppFontScale.step).rounded() * AppFontScale.step)
    }
}
