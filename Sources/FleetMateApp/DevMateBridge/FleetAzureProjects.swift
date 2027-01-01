import DevMateAzure
import DevMateCore
import FleetMateCore
import Foundation

/// Azure DevOps work items for DevMate's Projects view. DevMate's provider
/// reads and writes over the REST API with FleetMate's sign-in token. Every
/// change to an item's fields, including a board move and Delete, goes
/// through FleetMate's service with `bypassRules=true`, as FleetMate's own
/// editor always has, so a field rule never blocks an edit the person made.
struct FleetAzureProjects: ProjectsProvider {
    let stock: AzureProjectsProvider
    let services: FleetDevServices
    let queryAreas = FleetQueryAreas()

    init(services: FleetDevServices, projects: [String]) {
        self.services = services
        let cli = AzureCLI(organization: services.devOpsOrganizationURL, executable: nil,
                           tokenProvider: { try services.azureToken() })
        var stock = AzureProjectsProvider(cli: cli, projects: projects, teams: .all)
        // FleetMate offers only boards whose columns map states, and shows
        // the most recently changed items first while the rest arrive.
        stock.onlyBoardsWithStateMappings = true
        stock.listLimit = FleetAzureProjects.listLimit
        self.stock = stock
    }

    /// How many items a list shows first. Every other one follows, page by page.
    static let listLimit = 500

    var vocabulary: ProjectsVocabulary { stock.vocabulary }
    var features: ProjectFeatures { stock.features }
    var closeReasons: [WorkCloseReason] { stock.closeReasons }
    var laneProvider: LaneItemProvider? { stock.laneProvider }

    func allowsImage(_ url: URL?) -> Bool { stock.allowsImage(url) }
    func reference(for item: DMWorkItem) -> String { stock.reference(for: item) }
    func currentPerson() async throws -> String? { try await stock.currentPerson() }
    func currentPeople() async throws -> Set<String> { try await stock.currentPeople() }
    func closeReasons(for item: DMWorkItem) -> [WorkCloseReason] { stock.closeReasons(for: item) }
    func laneProvider(for item: DMWorkItem) -> LaneItemProvider? { stock.laneProvider(for: item) }
    func items(in container: String) async throws -> [DMWorkItem] { try await stock.items(in: container) }
    func item(container: String, number: Int) async throws -> DMWorkItem { try await stock.item(container: container, number: number) }
    func items(numbered numbers: [Int], in container: String) async throws -> [DMWorkItem] {
        try await stock.items(numbered: numbers, in: container)
    }
    func links(for item: DMWorkItem) async throws -> [WorkLink] { try await stock.links(for: item) }
    func metadata(for container: String) async throws -> WorkMetadata { try await stock.metadata(for: container) }
    func create(_ draft: WorkItemDraft) async throws -> Int? { try await stock.create(draft) }
    func comment(_ body: String, on item: DMWorkItem) async throws { try await stock.comment(body, on: item) }
    func boards() async throws -> [WorkBoardSummary] { try await stock.boards() }
    func board(id: String) async throws -> WorkBoard { try await stock.board(id: id) }
    /// The shared queries of the project FleetMate resolved, as the old tab
    /// listed them; every project's when none is resolved yet.
    func savedQueries() async throws -> [WorkQuerySummary] {
        let all = try await stock.savedQueries()
        let project = services.devOps.resolvedProject
        guard !project.isEmpty else { return all }
        let mine = all.filter { $0.container?.caseInsensitiveCompare(project) == .orderedSame }
        return mine.isEmpty ? all : mine
    }
    func run(_ query: WorkQuerySummary) async throws -> [DMWorkItem] {
        let items = try await stock.run(query)
        queryAreas.record(items, for: query)
        return items
    }
    func results(of query: WorkQuerySummary) async throws -> WorkQueryResult {
        let result = try await stock.results(of: query)
        queryAreas.record(result.rows.map(\.item), for: query)
        return result
    }
    func itemReference(for url: URL) -> DMWorkItemReference? { stock.itemReference(for: url) }
    func assignedItems() async throws -> [DMWorkItem] { try await stock.assignedItems() }
    func items(in container: String, options: WorkListOptions) async throws -> WorkListResult {
        try await stock.items(in: container, options: options)
    }
    func allItems(options: WorkListOptions) async throws -> WorkListResult { try await stock.allItems(options: options) }
    func pages(of scope: WorkListScope, options: WorkListOptions) -> WorkListPages { stock.pages(of: scope, options: options) }
    /// The Map reads a whole branch, and what waits for what, in one request each.
    func descendants(of item: DMWorkItem) async throws -> [DMWorkItem]? { try await stock.descendants(of: item) }
    func dependencies() async throws -> WorkDependencies { try await stock.dependencies() }
    func fieldSchema(for item: DMWorkItem) async throws -> [WorkFieldDescriptor] { try await stock.fieldSchema(for: item) }
    func relations(for item: DMWorkItem) async throws -> [WorkRelation] { try await stock.relations(for: item) }
    func attachments(for item: DMWorkItem) async throws -> [WorkAttachment] { try await stock.attachments(for: item) }
    func authorize(_ request: URLRequest) async throws -> URLRequest { try await stock.authorize(request) }
    func linkCandidates(for item: DMWorkItem, matching query: String) async throws -> [WorkLink] {
        try await stock.linkCandidates(for: item, matching: query)
    }
    func addLink(_ link: WorkLink, to item: DMWorkItem) async throws { try await stock.addLink(link, to: item) }
    func editComment(_ comment: WorkComment, body: String, on item: DMWorkItem) async throws {
        try await stock.editComment(comment, body: body, on: item)
    }
    func deleteComment(_ comment: WorkComment, on item: DMWorkItem) async throws {
        try await stock.deleteComment(comment, on: item)
    }
    func react(_ reaction: String, to comment: WorkComment, on item: DMWorkItem) async throws {
        try await stock.react(reaction, to: comment, on: item)
    }
    func mention(_ person: WorkPerson) -> String { stock.mention(person) }
    func comment(_ body: String, mentions: [WorkPerson], on item: DMWorkItem) async throws {
        try await stock.comment(body, mentions: mentions, on: item)
    }
    func createBranch(_ request: WorkBranchRequest, for item: DMWorkItem) async throws {
        try await stock.createBranch(request, for: item)
    }
    func createBoard(title: String, owner: String?) async throws -> WorkBoardSummary {
        try await stock.createBoard(title: title, owner: owner)
    }

    // MARK: Writes with bypassRules

    func apply(_ change: WorkItemChange, to item: DMWorkItem) async throws {
        let operations = FleetWorkItemPatch.operations(change, current: item, workflow: stock.workflow)
        do {
            try await services.devOps.patchWorkItem(id: item.number, operations: operations)
        } catch where change.ifRevision != nil && FleetWorkItemPatch.isRevisionRefusal(error) {
            throw WorkItemChangedError()
        }
    }

    /// Azure DevOps has no delete for a person's work item: it is set to
    /// Removed, as FleetMate's Delete always did.
    func delete(_ item: DMWorkItem) async throws {
        try await apply(WorkItemChange(setFields: [WorkFieldKey.state: "Removed"]), to: item)
    }

    func move(_ card: WorkBoardCard, on board: WorkBoard, to column: WorkBoardColumn) async throws {
        guard let number = Int(card.id) else { throw FleetDevError("That card is not a work item.") }
        guard column.acceptsDrops else { throw FleetDevError("Cards cannot be moved into \(column.name).") }
        let operations: [[String: Any]]
        if let type = card.item?.kind, let state = board.stateMappings[type]?[column.name] {
            operations = [["op": "add", "path": "/fields/System.State", "value": state]]
        } else if let field = board.context["columnField"] {
            operations = [["op": "add", "path": "/fields/" + field, "value": column.name]]
        } else {
            throw FleetDevError("The board has no column field.")
        }
        try await services.devOps.patchWorkItem(id: number, operations: operations)
    }
}

/// A DevMate change to a work item as Azure DevOps JSON-patch operations,
/// the same operations DevMate's provider writes.
enum FleetWorkItemPatch {
    static let fieldNames: [String: String] = [
        WorkFieldKey.state: "System.State", WorkFieldKey.reason: "System.Reason",
        WorkFieldKey.kind: "System.WorkItemType", WorkFieldKey.priority: "Microsoft.VSTS.Common.Priority",
        WorkFieldKey.area: "System.AreaPath", WorkFieldKey.iteration: "System.IterationPath",
        WorkFieldKey.dueDate: "Microsoft.VSTS.Scheduling.DueDate",
        WorkFieldKey.effortOriginal: "Microsoft.VSTS.Scheduling.OriginalEstimate",
        WorkFieldKey.effortRemaining: "Microsoft.VSTS.Scheduling.RemainingWork",
        WorkFieldKey.effortCompleted: "Microsoft.VSTS.Scheduling.CompletedWork",
        WorkFieldKey.reproSteps: "Microsoft.VSTS.TCM.ReproSteps",
        WorkFieldKey.acceptanceCriteria: "Microsoft.VSTS.Common.AcceptanceCriteria",
    ]
    static let markdownFields: Set<String> = ["System.Description", "Microsoft.VSTS.TCM.ReproSteps",
                                              "Microsoft.VSTS.Common.AcceptanceCriteria"]
    static let numberFields: Set<String> = ["Microsoft.VSTS.Common.Priority", "Microsoft.VSTS.Scheduling.OriginalEstimate",
                                            "Microsoft.VSTS.Scheduling.RemainingWork",
                                            "Microsoft.VSTS.Scheduling.CompletedWork"]

    static func name(for key: String) -> String? { fieldNames[key] ?? (key.contains(".") ? key : nil) }

    static func fieldOperations(_ key: String, _ value: String) -> [[String: Any]] {
        guard let name = name(for: key) else { return [] }
        if value.isEmpty { return [["op": "add", "path": "/fields/" + name, "value": NSNull()]] }
        var operations: [[String: Any]] = []
        if markdownFields.contains(name) {
            operations.append(["op": "add", "path": "/multilineFieldsFormat/" + name, "value": "Markdown"])
        }
        let typed: Any
        if numberFields.contains(name), let number = Double(value) {
            typed = number == number.rounded() ? Int(number) as Any : number as Any
        } else if key == WorkFieldKey.dueDate, let date = WorkFieldKey.parseDate(value) {
            typed = WorkFieldKey.format(date)
        } else {
            typed = value
        }
        operations.append(["op": "add", "path": "/fields/" + name, "value": typed])
        return operations
    }

    static func operations(_ change: WorkItemChange, current item: DMWorkItem, workflow: AzureWorkflow) -> [[String: Any]] {
        var operations: [[String: Any]] = []
        func set(_ field: String, _ value: String) {
            operations.append(["op": "add", "path": "/fields/" + field, "value": value])
        }
        if let title = change.title { set("System.Title", title) }
        if let body = change.body {
            operations.append(["op": "add", "path": "/multilineFieldsFormat/System.Description", "value": "Markdown"])
            set("System.Description", body)
        }
        if !change.addTags.isEmpty || !change.removeTags.isEmpty {
            var names = item.tags.map(\.name).filter { !change.removeTags.contains($0) }
            for name in change.addTags where !names.contains(name) { names.append(name) }
            set("System.Tags", names.joined(separator: "; "))
        }
        if let person = change.addPeople.first {
            set("System.AssignedTo", person)
        } else if item.people.contains(where: { change.removePeople.contains($0.id) }) {
            set("System.AssignedTo", "")
        }
        if case .set(let path) = change.plan { set("System.IterationPath", path) }
        if change.setFields[WorkFieldKey.state] == nil {
            switch change.state {
            case .close: set("System.State", workflow.closedState)
            case .reopen: set("System.State", workflow.reopenState)
            case nil: break
            }
        }
        for (key, value) in change.setFields.sorted(by: { $0.key < $1.key }) {
            operations += fieldOperations(key, value)
        }
        // The server applies nothing when the item has moved past this version.
        if let revision = change.ifRevision, !operations.isEmpty {
            operations.insert(["op": "test", "path": "/rev", "value": revision], at: 0)
        }
        return operations
    }

    /// Whether a save was refused because someone else changed the item first.
    static func isRevisionRefusal(_ error: Error) -> Bool {
        guard case AzDevOpsError.httpError(let code, let message) = error else { return false }
        return code == 412 || message.contains("VS403351") || message.contains("changed by someone else") || message.contains("/rev")
    }
}

/// The heading a shared query is listed under, as FleetMate always grouped
/// them: the area most of its results sit in (the second part of the area
/// path, "Project\Team\Sub" giving "Team"), or the "Heading - Name"
/// convention before it has run, or General.
///
/// What a query's results said is kept between launches, against the
/// query's text, so a query is read for its area once and again only after
/// someone edits it.
final class FleetQueryAreas: @unchecked Sendable {
    private struct Entry: Codable { var area: String; var text: String? }
    static let defaultsKey = "fleetmate.projects.queryAreas"
    private let lock = NSLock()
    private let defaults: UserDefaults
    private var entries: [String: Entry]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        entries = defaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    func record(_ items: [DMWorkItem], for query: WorkQuerySummary) {
        var counts: [String: Int] = [:]
        for area in items.compactMap(\.area) where !area.isEmpty {
            let parts = area.split(separator: "\\")
            counts[String(parts.count >= 2 ? parts[1] : parts[0]), default: 0] += 1
        }
        guard let best = counts.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key else { return }
        let data: Data? = lock.withLock {
            entries[query.id] = Entry(area: best, text: query.text)
            return try? JSONEncoder().encode(entries)
        }
        if let data { defaults.set(data, forKey: Self.defaultsKey) }
    }

    /// Whether the query's area is known for its current text.
    func isKnown(_ query: WorkQuerySummary) -> Bool {
        lock.withLock { entries[query.id].map { $0.text == query.text } ?? false }
    }

    func group(for query: WorkQuerySummary) -> String {
        if let known = lock.withLock({ entries[query.id]?.area }) { return known }
        for separator in [" - ", " \u{2014} "] {
            if let range = query.title.range(of: separator) { return String(query.title[..<range.lowerBound]) }
        }
        return "General"
    }
}
