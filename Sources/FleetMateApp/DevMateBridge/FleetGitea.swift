import DevMateCore
import DevMateGitea
import FleetMateCore
import Foundation

/// Gitea for DevMate's Projects view. DevMate's provider reads the issues;
/// creating, editing, closing and deleting go through FleetMate's own Gitea
/// provider, so they keep working as they did.
struct FleetGitea: ProjectsProvider {
    let stock: GiteaProjectsProvider
    let writer: GiteaTaskProvider
    /// `owner/repo`, the one repository FleetMate's Gitea settings name.
    let repository: String

    init?(config: FleetMateConfig) {
        let gitea = config.tasks?.providers.gitea ?? GiteaProviderConfig()
        guard gitea.enabled, let address = gitea.url, let host = URL(string: address), host.scheme == "https",
              let owner = gitea.owner, !owner.isEmpty, let repo = gitea.repo, !repo.isEmpty else { return nil }
        repository = "\(owner)/\(repo)"
        let token = gitea.token
        stock = GiteaProjectsProvider(host: host, repositories: [repository], token: {
            if let token, !token.isEmpty { return token }
            return ProcessInfo.processInfo.environment["GITEA_TOKEN"]
        })
        writer = GiteaTaskProvider(config: config)
    }

    var vocabulary: ProjectsVocabulary { stock.vocabulary }
    var features: ProjectFeatures { stock.features.union([.create, .edit, .closeReopen, .delete]) }
    var closeReasons: [WorkCloseReason] { stock.closeReasons }
    var laneProvider: LaneItemProvider? { stock.laneProvider }

    func allowsImage(_ url: URL?) -> Bool { stock.allowsImage(url) }
    func reference(for item: DMWorkItem) -> String { stock.reference(for: item) }
    func currentPerson() async throws -> String? { try await stock.currentPerson() }
    func items(in container: String) async throws -> [DMWorkItem] { try await stock.items(in: container) }
    func items(in container: String, options: WorkListOptions) async throws -> WorkListResult {
        try await stock.items(in: container, options: options)
    }
    func item(container: String, number: Int) async throws -> DMWorkItem { try await stock.item(container: container, number: number) }
    func links(for item: DMWorkItem) async throws -> [WorkLink] { try await stock.links(for: item) }
    func metadata(for container: String) async throws -> WorkMetadata { try await stock.metadata(for: container) }
    func comment(_ body: String, on item: DMWorkItem) async throws { try await stock.comment(body, on: item) }
    func boards() async throws -> [WorkBoardSummary] { try await stock.boards() }
    func board(id: String) async throws -> WorkBoard { try await stock.board(id: id) }
    func move(_ card: WorkBoardCard, on board: WorkBoard, to column: WorkBoardColumn) async throws {
        try await stock.move(card, on: board, to: column)
    }
    func savedQueries() async throws -> [WorkQuerySummary] { try await stock.savedQueries() }
    func run(_ query: WorkQuerySummary) async throws -> [DMWorkItem] { try await stock.run(query) }
    func results(of query: WorkQuerySummary) async throws -> WorkQueryResult { try await stock.results(of: query) }
    func itemReference(for url: URL) -> DMWorkItemReference? { stock.itemReference(for: url) }

    private func ready() async throws {
        guard try await writer.authenticate() else { throw FleetDevError("Gitea sign-in failed. Check its token in Settings.") }
    }

    func create(_ draft: WorkItemDraft) async throws -> Int? {
        try await ready()
        let task = try await writer.createTask(request: CreateTaskRequest(
            title: draft.title, description: draft.body.isEmpty ? nil : draft.body,
            assignees: draft.people.isEmpty ? nil : draft.people, labels: draft.tags.isEmpty ? nil : draft.tags,
            bucket: draft.plan, priority: draft.priority))
        return Int(task.id)
    }

    func apply(_ change: WorkItemChange, to item: DMWorkItem) async throws {
        try await ready()
        var request = UpdateTaskRequest(title: change.title, description: change.body)
        if !change.addTags.isEmpty || !change.removeTags.isEmpty {
            var names = item.tags.map(\.name).filter { !change.removeTags.contains($0) }
            for name in change.addTags where !names.contains(name) { names.append(name) }
            request.labels = names
        }
        if !change.addPeople.isEmpty || !change.removePeople.isEmpty {
            var people = item.people.map(\.id).filter { !change.removePeople.contains($0) }
            for person in change.addPeople where !people.contains(person) { people.append(person) }
            request.assignees = people
        }
        if case .set(let plan) = change.plan { request.bucket = plan }
        switch change.state {
        case .close: request.state = .closed
        case .reopen: request.state = .open
        case nil: break
        }
        _ = try await writer.updateTask(taskId: String(item.number), request: request)
    }

    func delete(_ item: DMWorkItem) async throws {
        try await ready()
        guard try await writer.deleteTask(taskId: String(item.number)) else {
            throw FleetDevError("Gitea did not delete \(reference(for: item)).")
        }
    }
}
