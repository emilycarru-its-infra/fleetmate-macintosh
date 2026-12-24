import DevMateCore
import DevMateUI
import FleetMateCore
import SwiftUI

/// The Development tab: DevMate's view, its controls in a header so the
/// window toolbar keeps FleetMate's own search.
struct FleetDevelopmentTab: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var devMate: FleetDevMate

    var body: some View {
        let development = devMate.development
        DMDevelopmentView(model: development, controls: .paneWithoutSearch)
            // The window toolbar's Graphs button (⌥⌘G) shows and hides them.
            .devMateGraphsButtonHidden()
            .onDevOpsSignIn(appState) { development.refreshIfOlder(than: 0) }
            // The toolbar's search field filters the tab (⌘F), as every tab's does.
            .tabSearch(text: Binding(get: { development.search }, set: { development.search = $0 }),
                       prompt: development.segment == .repos
                           ? "Filter files, Return searches contents" : "Filter \(development.segment.rawValue)") {
                // Return in Repos searches file contents, as DevMate's own field does.
                if development.segment == .repos {
                    RepoWorkspaceView.submitSearch(development.search, model: development.repos)
                }
            }
    }
}

/// The Projects tab: DevMate's view, with the Handbook reminder above Mine
/// and Planner/Markdown sync when either is set up.
struct FleetProjectsTab: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var devMate: FleetDevMate
    @State private var isSyncing = false
    @State private var syncMessage: String?

    private var syncEnabled: Bool {
        appState.config.tasks?.planner != nil || appState.config.tasks?.markdown != nil
    }

    var body: some View {
        ProjectsView(model: devMate.projects, controls: .paneWithoutSearch) {
            HandbookReminderCard(model: appState.handbookReminders)
                .onAppear { appState.handbookReminders.load(appState: appState) }
        }
        .id(ObjectIdentifier(devMate.projects))
        .devMateGraphsButtonHidden()
        .tabSearch(text: Binding(get: { devMate.projects.query.search }, set: { devMate.projects.query.search = $0 }),
                   prompt: "Search work items or #id")
        .onDevOpsSignIn(appState) { Task { await devMate.loadProjectList() } }
        .toolbar {
            if syncEnabled {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: sync) {
                        Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(isSyncing)
                    .help("Sync tasks to Planner / Markdown")
                }
            }
        }
        .alert("Sync Complete", isPresented: Binding(get: { syncMessage != nil }, set: { if !$0 { syncMessage = nil } })) {
            Button("OK") { syncMessage = nil }
        } message: {
            Text(syncMessage ?? "")
        }
    }

    /// Open tasks from every provider, read through FleetMate's own task
    /// providers, to Planner and to Markdown, as the old tab did.
    private func sync() {
        Task {
            isSyncing = true
            defer { isSyncing = false }
            do {
                let config = try FleetMateConfig.load()
                let registry = await appState.makeTaskRegistry(config: config)
                var filter = TaskFilter()
                filter.limit = 500
                let openTasks = await registry.listTasks(filter: filter).filter { $0.state != .closed }
                var messages: [String] = []
                let planner = PlannerSyncService(config: config)
                if await planner.isEnabled, try await planner.authenticate() {
                    messages.append(try await planner.syncTasks(openTasks).message)
                }
                let markdown = MarkdownSyncService(config: config)
                if await markdown.isEnabled {
                    messages.append(try await markdown.syncBidirectional(providerTasks: openTasks).message)
                }
                syncMessage = messages.isEmpty
                    ? "No sync destinations configured. Enable Planner or Markdown sync in your config."
                    : messages.joined(separator: "\n")
            } catch {
                syncMessage = "Sync failed: \(error.localizedDescription)"
            }
        }
    }
}

/// DevMate's lightboxes over the whole window, the Agent dock included.
struct FleetDevMateLightboxes: ViewModifier {
    let devMate: FleetDevMate?
    func body(content: Content) -> some View {
        if let devMate {
            FleetDevMateLightboxHost(devMate: devMate, content: content)
        } else {
            content
        }
    }
}

private struct FleetDevMateLightboxHost<Content: View>: View {
    @ObservedObject var devMate: FleetDevMate
    let content: Content
    var body: some View {
        content.devMateLightboxes(development: devMate.development, projects: devMate.projects)
    }
}
