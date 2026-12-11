import SwiftUI
import FleetMateCore

/// The app's one link router and the lightbox it opens.
///
/// Every in-app link ends up here: a `fleetmate://` URL from the system (a
/// browser page, a chat message, a link clicked in the Agent terminal, which
/// SwiftTerm hands to the system), a search hit, a dashboard row, or a link
/// clicked inside the lightbox itself. Pull requests, commits and pipeline
/// runs open in the lightbox; work items and issues open in Projects, selected
/// in the list; devices, assets, tickets, people and Reporting pages open in
/// their tab.
extension AppState {

    /// Show what `link` names, in the lightbox when it has a view for it,
    /// otherwise in its tab.
    func follow(_ link: FleetMateLink) {
        if link.opensInLightbox {
            openLightbox(link)
            return
        }
        closeLightbox()
        switch link {
        case .device(let id):
            navigateToDeviceId = id
            navigateToTab = .devices
        case .asset(let id):
            navigateToAssetId = id
            navigateToTab = .inventory
        case .ticket(let id):
            navigateToTicketId = id
            navigateToTab = .tickets
        case .user, .group:
            navigateToTab = .identity
        case .reporting(let target):
            reporting.open(target)
            navigateToTab = .reporting
        case .workItem, .gitHubIssue, .pullRequest, .commit, .azureDevOpsRun, .azureDevOpsPipeline, .gitHubRun:
            break // Opened in the lightbox above.
        }
    }

    // MARK: Lightbox

    /// Present DevMate's lightbox on `link`, or, when it is already up, add
    /// `link` to its trail.
    func openLightbox(_ link: FleetMateLink) {
        guard !AppEdition.current.isTicketsOnly else { return }
        collapseAgentDock(for: .inApp)
        devMate.open(link)
    }

    func closeLightbox() {
        guard let devMate = loadedDevMate else { return }
        devMate.development.closeLightbox()
        devMate.projects.closeLightbox()
    }

    /// Close the lightbox and show `link` in the tab it lives in, with the
    /// list around it.
    func openInHomeTab(_ link: FleetMateLink) {
        closeLightbox()
        switch link {
        case .workItem, .gitHubIssue:
            navigateToTab = .projects
            devMate.openInTab(link)
        case .pullRequest, .commit, .azureDevOpsRun, .azureDevOpsPipeline, .gitHubRun:
            navigateToTab = .development
            devMate.openInTab(link)
        case .device, .asset, .ticket, .user, .group, .reporting:
            follow(link)
        }
    }

    // MARK: Agent dock

    /// Get the Agent terminal out of the way of what a followed link shows.
    func collapseAgentDock(for target: AgentDockLinkRule.Target) {
        if AgentDockLinkRule.hidesDock(dockShowing: terminals.isShowing, target: target) {
            terminals.hide()
        }
    }
}

extension FleetMateLink.Host {
    var repositoryName: String {
        switch self {
        case .azureDevOps(_, let repo), .gitHub(_, let repo): return repo
        }
    }
}

// MARK: - Environment

/// Opens the lightbox from any view: `lightbox.open(.workItem(id: 7264))`.
/// ContentView installs the real one; outside the main window it does nothing.
struct LightboxAction {
    fileprivate let handler: @MainActor (FleetMateLink) -> Void

    init(_ handler: @escaping @MainActor (FleetMateLink) -> Void) {
        self.handler = handler
    }

    @MainActor func open(_ link: FleetMateLink) { handler(link) }
    @MainActor func callAsFunction(_ link: FleetMateLink) { handler(link) }
}

private struct LightboxActionKey: EnvironmentKey {
    static let defaultValue = LightboxAction { _ in }
}

extension EnvironmentValues {
    var lightbox: LightboxAction {
        get { self[LightboxActionKey.self] }
        set { self[LightboxActionKey.self] = newValue }
    }
}
