import DevMateCore
import FleetMateCore
import Foundation

/// The GitHub inbox behind DevMate's Inbox button, read and changed through
/// FleetMate's notification service and token chain.
struct FleetNotifications: NotificationsProvider {
    let services: FleetDevServices

    var kind: RepoProviderKind { .github }
    private var service: GitHubNotificationService { GitHubNotificationService(config: services.gitHubConfig) }

    func notifications(includeRead: Bool, limit: Int) async throws -> [DevNotification] {
        do {
            return try await service.getNotifications(includeRead: includeRead, limit: limit).map(Self.map)
        } catch where error.localizedDescription.contains("No GitHub authentication token") {
            throw FleetDevError("Sign in to GitHub (gh auth login) to see your inbox.")
        }
    }

    func markRead(_ notification: DevNotification) async throws { try await service.markRead(threadId: notification.id) }
    func markDone(_ notification: DevNotification) async throws { try await service.markDone(threadId: notification.id) }
    func unsubscribe(_ notification: DevNotification) async throws { try await service.unsubscribe(threadId: notification.id) }
    func markAllRead() async throws { try await service.markAllRead() }

    static func map(_ row: GitHubNotification) -> DevNotification {
        DevNotification(id: row.id, reason: reason(row.reason), unread: row.unread, updatedAt: row.updatedAt,
                        title: row.subjectTitle, subject: DevNotificationSubject(raw: row.subjectType.rawValue),
                        subjectAPIURL: row.subjectApiUrl, repository: row.repository,
                        repositoryWebURL: row.repositoryWebUrl)
    }

    static func reason(_ reason: GitHubNotificationReason) -> DevNotificationReason {
        switch reason {
        case .assign: .assign
        case .author: .author
        case .comment: .comment
        case .ciActivity: .ciActivity
        case .invitation: .invitation
        case .manual: .manual
        case .memberFeatureRequested: .other("member_feature_requested")
        case .mention: .mention
        case .reviewRequested: .reviewRequested
        case .securityAlert: .securityAlert
        case .stateChange: .stateChange
        case .subscribed: .subscribed
        case .teamMention: .teamMention
        case .other(let raw): .other(raw)
        }
    }
}
