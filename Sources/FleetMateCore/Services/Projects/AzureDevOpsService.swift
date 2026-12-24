import Foundation
import Yams

/// Azure DevOps service — REST API via URLSession with Bearer token authentication.
/// Token is injected externally by AppState after SSO authentication completes.
/// **NO CLI shelling, NO PAT** — all operations use OAuth2 access tokens.
public class AzureDevOpsService {
    private let config: FleetMateConfig
    private var orgUrl: String
    private var project: String

    // Bearer token (injected by AppState after SSO)
    private var bearerToken: String?
    private var tokenExpiry: Date = .distantPast

    /// Re-acquires a token silently when Azure DevOps rejects the current one.
    ///
    /// The service is handed its token from outside and had no way to recover on
    /// its own: a 401 surfaced to the user as "SSO login required" even while a
    /// silent `az` token was available for the asking. Set by AppState to the SSO
    /// service's refresh; returns the new token and its expiry, or nil.
    public var tokenRefreshHandler: (() async -> (token: String, expiry: Date)?)?

    /// Guards against a burst of concurrent 401s each kicking off its own refresh.
    private var refreshInFlight: Task<Bool, Never>?

    // Caches
    private var sprintCache: [Sprint]?
    private var sprintCacheExpiry: Date = .distantPast
    private var defaultTeamCache: String?
    private var identityCache: DevOpsIdentitySummary?
    /// The project list changes rarely, yet every Development poll fans out
    /// from it; hold it briefly and keep the last good copy through failures.
    private let projectsCache = DevOpsProjectCache()
    private let cacheDuration: TimeInterval

    // URLSession
    private let session: URLSession

    /// Whether at least an organization is configured
    public var isConfigured: Bool {
        !orgUrl.hasSuffix("/") || orgUrl.count > (config.effectiveDevopsBaseUrl + "/").count
    }

    public var baseUrl: String {
        orgUrl
    }

    /// The resolved project name (may be empty until discovery)
    public var resolvedProject: String { project }

    /// Whether we have a valid Bearer token
    public var hasValidToken: Bool {
        guard let token = bearerToken, !token.isEmpty else { return false }
        return Date().addingTimeInterval(60) < tokenExpiry
    }

    /// Whether SSO has ever handed us a token this session, expired or not.
    /// An expired token is a refresh away from working; no token at all
    /// means sign-in has not happened.
    public var hasBearerToken: Bool {
        guard let token = bearerToken else { return false }
        return !token.isEmpty
    }

    /// Make sure the token is usable before a caller decides whether to hit
    /// the API at all. Access tokens from `az` last about an hour; callers
    /// that gated on `hasValidToken` alone stopped asking once it lapsed and
    /// never reached the refresh inside `request`, so the app looked signed
    /// out after sitting idle. Returns whether a valid token is now held.
    /// The current bearer token, refreshed first if it has lapsed — for
    /// tools outside this service, like git, that need the same sign-in.
    public func currentToken() async -> String? {
        guard await ensureValidToken() else { return nil }
        return bearerToken
    }

    @discardableResult
    public func ensureValidToken() async -> Bool {
        if hasValidToken { return true }
        guard hasBearerToken else { return false }
        return await refreshToken()
    }

    /// - Parameter sessionConfiguration: Overrides the default URLSession setup, for tests.
    public init(config: FleetMateConfig, sessionConfiguration: URLSessionConfiguration? = nil) {
        self.config = config
        self.cacheDuration = TimeInterval(config.cacheMinutes * 60)

        // Resolve org: provider-level override > top-level config
        let org = config.tasks?.providers.azdevops?.organization
                  ?? config.devopsOrganization
                  ?? ""
        self.orgUrl = "\(config.effectiveDevopsBaseUrl)/\(org)"

        // Resolve project: provider-level override > top-level config (may be empty — auto-discovered later)
        self.project = config.tasks?.providers.azdevops?.project
                       ?? config.devopsProject
                       ?? ""

        let sessionConfig = sessionConfiguration ?? URLSessionConfiguration.default
        sessionConfig.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: sessionConfig)

        dbg.info("AzDO service init: org=\(org) project=\(self.project.isEmpty ? "(will auto-discover)" : self.project)", category: "azdo")
    }

    // MARK: - Token Management

    /// Set the Bearer token (called by AppState after SSO succeeds)
    public func setBearerToken(_ token: String, expiry: Date) {
        self.bearerToken = token
        self.tokenExpiry = expiry
        // A new token may be a different identity; let the next poll retry.
        projectsCache.resetBackoff()
        dbg.info("AzDO Bearer token set, expires \(expiry)", category: "azdo-auth")
    }

    /// Re-acquire a token through the refresh handler, coalescing concurrent
    /// callers onto one attempt. A board that fans out several requests at once
    /// would otherwise fire a refresh per 401.
    private func refreshToken() async -> Bool {
        if let existing = refreshInFlight {
            return await existing.value
        }
        guard let handler = tokenRefreshHandler else { return false }

        let task = Task<Bool, Never> { [weak self] in
            guard let refreshed = await handler() else {
                dbg.warn("AzDO token refresh failed", category: "azdo-auth")
                return false
            }
            self?.setBearerToken(refreshed.token, expiry: refreshed.expiry)
            return true
        }
        refreshInFlight = task
        let ok = await task.value
        refreshInFlight = nil
        return ok
    }

    /// Clear the Bearer token
    public func clearBearerToken() {
        self.bearerToken = nil
        self.tokenExpiry = .distantPast
        self.sprintCache = nil
        self.defaultTeamCache = nil
        self.identityCache = nil
        projectsCache.clear()
    }

    // MARK: - REST API Helper

    /// Make an authenticated REST API request and decode the JSON response.
    /// Internal (not private) so same-module extensions in other files —
    /// AzureDevOpsService+Queries — can build on it.
    func request<T: Decodable>(
        _ method: String,
        path: String,
        body: Data? = nil,
        contentType: String = "application/json",
        orgLevel: Bool = false,
        forProject: String? = nil,
        allowRetryAfterRefresh: Bool = true
    ) async throws -> T {
        let data = try await requestData(
            method, path: path, body: body, contentType: contentType,
            orgLevel: orgLevel, forProject: forProject,
            allowRetryAfterRefresh: allowRetryAfterRefresh
        )
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Execute a resource operation with the configured Azure DevOps identity.
    public func requestData(
        _ method: String,
        path: String,
        body: Data? = nil,
        contentType: String = "application/json",
        orgLevel: Bool = false,
        forProject: String? = nil,
        releases: Bool = false,
        allowRetryAfterRefresh: Bool = true
    ) async throws -> Data {
        // Refresh proactively when the token is spent. Previously only emptiness
        // was checked, so an expired token was sent anyway and came back 401 —
        // reported to the user as "SSO login required" despite a silent token
        // being one `az` call away.
        if !hasValidToken, bearerToken != nil, allowRetryAfterRefresh {
            _ = await refreshToken()
        }

        guard let token = bearerToken, !token.isEmpty else {
            throw AzDevOpsError.notLoggedIn
        }

        guard Self.isRootedRequestPath(path) else {
            throw AzDevOpsError.invalidUrl(path)
        }

        let root: String
        if releases, var components = URLComponents(string: orgUrl),
           let host = components.host, host.hasSuffix(".azure.com"),
           host.split(separator: ".").first == "dev" {
            components.host = "vsrm." + host
            root = components.string ?? orgUrl
        } else {
            root = orgUrl
        }
        let basePath = orgLevel ? root : "\(root)/\(forProject ?? project)"
        guard let url = URL(string: "\(basePath)\(path)") else {
            throw AzDevOpsError.invalidUrl(path)
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Suppress", forHTTPHeaderField: "X-TFS-FedAuthRedirect")
        if let body = body {
            req.httpBody = body
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }

        dbg.debug("AzDO \(method) \(url.absoluteString)", category: "azdo")

        let (data, response) = try await session.loggedData(for: req, service: "Azure DevOps")

        guard let httpResponse = response as? HTTPURLResponse else {
            throw AzDevOpsError.invalidResponse
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let errBody = String(data: data, encoding: .utf8) ?? ""
            dbg.error("AzDO \(method) \(path) → \(httpResponse.statusCode): \(errBody.prefix(500))", category: "azdo")

            // A 401 here means the token we hold was rejected, which is recoverable:
            // re-acquire silently and replay the request once. Only a refresh that
            // fails is worth telling the user about.
            if httpResponse.statusCode == 401, allowRetryAfterRefresh {
                if await refreshToken() {
                    dbg.info("AzDO retrying \(method) \(path) with a refreshed token", category: "azdo-auth")
                    return try await requestData(
                        method,
                        path: path,
                        body: body,
                        contentType: contentType,
                        orgLevel: orgLevel,
                        forProject: forProject,
                        releases: releases,
                        allowRetryAfterRefresh: false
                    )
                }
                throw AzDevOpsError.notLoggedIn
            }

            // 403 is authenticated-but-forbidden. Reporting it as "SSO login
            // required" sent people to re-authenticate over a permissions problem.
            if httpResponse.statusCode == 403 {
                throw AzDevOpsError.forbidden(message: errBody)
            }
            throw AzDevOpsError.httpError(code: httpResponse.statusCode, message: errBody)
        }

        return data
    }

    /// Make an authenticated request without decoding (for status-check calls)
    private func requestRaw(_ method: String, path: String, orgLevel: Bool = false, forProject: String? = nil) async throws -> (Data, HTTPURLResponse) {
        guard let token = bearerToken, !token.isEmpty else {
            throw AzDevOpsError.notLoggedIn
        }

        let basePath: String
        if orgLevel {
            basePath = orgUrl
        } else {
            let proj = forProject ?? project
            basePath = "\(orgUrl)/\(proj)"
        }
        guard let url = URL(string: "\(basePath)\(path)") else {
            throw AzDevOpsError.invalidUrl(path)
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Suppress", forHTTPHeaderField: "X-TFS-FedAuthRedirect")

        let (data, response) = try await session.loggedData(for: req, service: "Azure DevOps")
        guard let httpResponse = response as? HTTPURLResponse else {
            throw AzDevOpsError.invalidResponse
        }
        return (data, httpResponse)
    }

    // MARK: - Repository files

    /// The current content of one file on the default branch of a repository
    /// in any project of the organization, via the Git items API.
    public func fetchRepositoryFile(project: String, repository: String, path: String) async throws -> String {
        if !hasValidToken { _ = await ensureValidToken() }
        let filePath = path.hasPrefix("/") ? path : "/" + path
        var components = URLComponents()
        components.queryItems = [
            URLQueryItem(name: "path", value: filePath),
            URLQueryItem(name: "includeContent", value: "true"),
            URLQueryItem(name: "api-version", value: "7.1"),
        ]
        let query = components.percentEncodedQuery ?? ""
        let apiPath = "/_apis/git/repositories/\(repository)/items?\(query)"
        let (data, response) = try await requestRaw("GET", path: apiPath, forProject: project)
        guard response.statusCode == 200 else {
            let body = String(data: data, encoding: .utf8) ?? ""
            if response.statusCode == 403 { throw AzDevOpsError.forbidden(message: body) }
            throw AzDevOpsError.httpError(code: response.statusCode, message: body)
        }
        struct Item: Decodable { let content: String? }
        guard let item = try? JSONDecoder().decode(Item.self, from: data), let content = item.content else {
            throw AzDevOpsError.invalidResponse
        }
        return content
    }

    // MARK: - Auth Check

    /// Verify the REST API is accessible with the current token.
    public func verifyAuth() async throws -> Bool {
        do {
            let (_, resp) = try await requestRaw("GET", path: "/_apis/projects?api-version=7.0&$top=1", orgLevel: true)
            let ok = resp.statusCode == 200
            dbg.info("AzDO auth verified: \(ok) (status=\(resp.statusCode))", category: "azdo-auth")
            return ok
        } catch AzDevOpsError.notLoggedIn {
            return false
        } catch {
            dbg.error("AzDO auth verification failed: \(error)", category: "azdo-auth")
            return false
        }
    }

    // MARK: - Work Items

    /// Query work items via WIQL (2-step: query → batch get)
    /// Set orgLevel=true to query across all projects in the organization.
    /// `top` caps the result server-side, so a capped query never batch-fetches
    /// every matching id only to throw most of them away.
    public func queryWorkItems(_ wiql: String, orgLevel: Bool = false, top: Int? = nil) async throws -> [WorkItem] {
        dbg.debug("AzDO queryWorkItems (orgLevel=\(orgLevel), top=\(top.map(String.init) ?? "all")): \(wiql.prefix(120))...", category: "azdo")

        // Step 1: WIQL query returns work item references (IDs only)
        let wiqlBody = try JSONEncoder().encode(["query": wiql])
        let topParam = top.map { "&$top=\($0)" } ?? ""
        let queryResult: WorkItemQueryResult = try await request(
            "POST",
            path: "/_apis/wit/wiql?api-version=7.0\(topParam)",
            body: wiqlBody,
            orgLevel: orgLevel
        )

        guard let refs = queryResult.workItems, !refs.isEmpty else {
            dbg.info("AzDO WIQL query returned 0 items", category: "azdo")
            return []
        }

        // Step 2: Batch get work items by ID (max 200 per request)
        let ids = refs.map { $0.id }
        dbg.info("AzDO WIQL returned \(ids.count) IDs, batch fetching...", category: "azdo")
        return try await getWorkItemsByIds(ids)
    }

    public func getWorkItem(id: Int) async throws -> WorkItem? {
        dbg.debug("AzDO getWorkItem(\(id))", category: "azdo")
        let item: WorkItem = try await request(
            "GET",
            path: "/_apis/wit/workitems/\(id)?$expand=all&api-version=7.0",
            orgLevel: true
        )
        return item
    }

    public func getWorkItemsByIds(_ ids: [Int]) async throws -> [WorkItem] {
        guard !ids.isEmpty else { return [] }
        var allItems: [WorkItem] = []

        // Batch in groups of 200 (Azure DevOps limit)
        for chunk in ids.chunked(into: 200) {
            let idList = chunk.map(String.init).joined(separator: ",")
            let batch: WorkItemBatchResponse = try await request(
                "GET",
                path: "/_apis/wit/workitems?ids=\(idList)&$expand=all&api-version=7.0",
                orgLevel: true
            )
            if let items = batch.value {
                allItems.append(contentsOf: items)
            }
        }

        return allItems
    }

    /// Resolve shared parents in metadata batches, stopping at an Initiative.
    /// Missing or inaccessible parents remain unresolved instead of being guessed.
    public func getInitiativeAncestors(for items: [WorkItem]) async throws -> [WorkItem] {
        var index = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { _, item in item })
        var frontier = items
        var requested = Set(items.map(\.id))
        var ancestors: [WorkItem] = []
        var requestedAncestorCount = 0
        for _ in 0..<16 {
            try Task.checkCancellation()
            let ids = Set(frontier.filter { $0.fields?.workItemType?.lowercased() != "initiative" }
                .compactMap(\.hierarchyParentId)).subtracting(requested).sorted()
            guard !ids.isEmpty else { break }
            let bounded = Array(ids.prefix(max(0, 2000 - requestedAncestorCount)))
            guard !bounded.isEmpty else { break }
            requested.formUnion(bounded)
            requestedAncestorCount += bounded.count
            frontier = []
            for chunk in bounded.chunked(into: 200) {
                let body = try JSONSerialization.data(withJSONObject: [
                    "ids": chunk,
                    "fields": ["System.Id", "System.Title", "System.WorkItemType", "System.Parent"],
                    "errorPolicy": "Omit",
                ])
                let batch: WorkItemBatchResponse = try await request("POST", path: "/_apis/wit/workitemsbatch?api-version=7.0", body: body, orgLevel: true)
                for item in batch.value ?? [] where index[item.id] == nil {
                    index[item.id] = item
                    ancestors.append(item)
                    frontier.append(item)
                }
            }
        }
        return ancestors
    }

    public func getWorkItems(state: String? = nil, type: String? = nil, assignedTo: String? = nil, limit: Int = 50) async throws -> [WorkItem] {
        // Query across all projects at org level — no project filter needed
        var conditions: [String] = []
        if let state = state { conditions.append("[System.State] = '\(escapeWiql(state))'") }
        if let type = type { conditions.append("[System.WorkItemType] = '\(escapeWiql(type))'") }
        if let assignedTo = assignedTo { conditions.append("[System.AssignedTo] = '\(escapeWiql(assignedTo))'") }
        let whereClause = conditions.isEmpty ? "" : " WHERE \(conditions.joined(separator: " AND "))"
        let wiql = "SELECT [System.Id] FROM WorkItems\(whereClause) ORDER BY [System.ChangedDate] DESC"
        let items = try await queryWorkItems(wiql, orgLevel: true, top: limit)
        return Array(items.prefix(limit))
    }

    /// States that mean a work item is finished, across the Agile, Scrum,
    /// Basic and CMMI processes.
    /// States that take a work item off the user's open list. Resolved counts:
    /// the work is done and only awaits closing, so it is not something to do.
    public static let finishedWorkItemStates = ["Closed", "Removed", "Done", "Completed", "Resolved"]

    /// Every open work item assigned to the signed-in user, in every project of
    /// the organization, most recently changed first. `@Me` resolves to the
    /// identity behind the bearer token, so no user name is needed.
    public func getMyOpenWorkItems(limit: Int = 1000) async throws -> [WorkItem] {
        let finished = Self.finishedWorkItemStates.map { "'\($0)'" }.joined(separator: ", ")
        let wiql = """
        SELECT [System.Id] FROM WorkItems \
        WHERE [System.AssignedTo] = @Me \
        AND [System.State] NOT IN (\(finished)) \
        ORDER BY [System.ChangedDate] DESC
        """
        let items = try await queryWorkItems(wiql, orgLevel: true, top: limit)
        // The batch fetch does not promise the query's order.
        return items.sorted { ($0.fields?.changedDate ?? "") > ($1.fields?.changedDate ?? "") }
    }

    public func createWorkItem(_ request: CreateWorkItemRequest) async throws -> WorkItem? {
        dbg.info("AzDO createWorkItem: \(request.title)", category: "azdo")

        // Build JSON Patch operations
        var ops: [[String: Any]] = [
            ["op": "add", "path": "/fields/System.Title", "value": request.title],
        ]
        if let desc = request.description {
            ops.append(["op": "add", "path": "/fields/System.Description", "value": desc])
            // Store the description as Markdown, not HTML — the sheet's
            // editor is plain text and ADO renders the Markdown natively.
            ops.append(["op": "add", "path": "/multilineFieldsFormat/System.Description", "value": "markdown"])
        }
        if let assignee = request.assignedTo {
            ops.append(["op": "add", "path": "/fields/System.AssignedTo", "value": assignee])
        }
        if let priority = request.priority {
            ops.append(["op": "add", "path": "/fields/Microsoft.VSTS.Common.Priority", "value": priority])
        }
        if let iter = request.iterationPath {
            ops.append(["op": "add", "path": "/fields/System.IterationPath", "value": iter])
        }
        if let area = request.areaPath {
            ops.append(["op": "add", "path": "/fields/System.AreaPath", "value": area])
        }
        if let tags = request.tags, !tags.isEmpty {
            ops.append(["op": "add", "path": "/fields/System.Tags", "value": tags.joined(separator: "; ")])
        }

        let body = try JSONSerialization.data(withJSONObject: ops)
        let encodedType = request.type.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? request.type

        let item: WorkItem = try await self.request(
            "POST",
            // 7.1: the multilineFieldsFormat patch path (Markdown
            // descriptions) is not recognized by 7.0.
            path: "/_apis/wit/workitems/$\(encodedType)?api-version=7.1",
            body: body,
            contentType: "application/json-patch+json"
        )
        return item
    }

    public func updateWorkItem(id: Int, request: UpdateWorkItemRequest) async throws -> WorkItem? {
        dbg.info("AzDO updateWorkItem(\(id))", category: "azdo")

        var ops: [[String: Any]] = []
        if let title = request.title {
            ops.append(["op": "replace", "path": "/fields/System.Title", "value": title])
        }
        if let state = request.state {
            ops.append(["op": "add", "path": "/fields/System.State", "value": state])
        }
        if let wiType = request.workItemType {
            ops.append(["op": "add", "path": "/fields/System.WorkItemType", "value": wiType])
        }
        if let assignee = request.assignedTo {
            ops.append(["op": "replace", "path": "/fields/System.AssignedTo", "value": assignee])
        }
        if let priority = request.priority {
            ops.append(["op": "replace", "path": "/fields/Microsoft.VSTS.Common.Priority", "value": priority])
        }
        if let iter = request.iterationPath {
            ops.append(["op": "replace", "path": "/fields/System.IterationPath", "value": iter])
        }
        if let area = request.areaPath {
            ops.append(["op": "replace", "path": "/fields/System.AreaPath", "value": area])
        }
        if let desc = request.description {
            ops.append(["op": "replace", "path": "/fields/System.Description", "value": desc])
        }
        if let tags = request.tags {
            ops.append(["op": "replace", "path": "/fields/System.Tags", "value": tags])
        }
        if let remaining = request.remainingWork {
            ops.append(["op": "replace", "path": "/fields/Microsoft.VSTS.Scheduling.RemainingWork", "value": remaining])
        }
        if let original = request.originalEstimate {
            ops.append(["op": "replace", "path": "/fields/Microsoft.VSTS.Scheduling.OriginalEstimate", "value": original])
        }
        if let completed = request.completedWork {
            ops.append(["op": "replace", "path": "/fields/Microsoft.VSTS.Scheduling.CompletedWork", "value": completed])
        }
        if let repro = request.reproSteps {
            ops.append(["op": "replace", "path": "/fields/Microsoft.VSTS.TCM.ReproSteps", "value": repro])
        }
        if let criteria = request.acceptanceCriteria {
            ops.append(["op": "replace", "path": "/fields/Microsoft.VSTS.Common.AcceptanceCriteria", "value": criteria])
        }
        if let comment = request.comment {
            ops.append(["op": "add", "path": "/fields/System.History", "value": comment])
        }
        if let dueDate = request.dueDate {
            ops.append(["op": "replace", "path": "/fields/Microsoft.VSTS.Scheduling.DueDate", "value": dueDate])
        }

        guard !ops.isEmpty else { return try await getWorkItem(id: id) }

        let body = try JSONSerialization.data(withJSONObject: ops)

        let item: WorkItem = try await self.request(
            "PATCH",
            path: "/_apis/wit/workitems/\(id)?bypassRules=true&api-version=7.0",
            body: body,
            contentType: "application/json-patch+json",
            orgLevel: true
        )
        return item
    }

    /// Applies JSON-patch operations to a work item the way `updateWorkItem`
    /// does, with `bypassRules=true`, for callers that build their own
    /// operations. 7.1 so Markdown multiline fields are accepted.
    public func patchWorkItem(id: Int, operations: [[String: Any]]) async throws {
        guard !operations.isEmpty else { return }
        dbg.info("AzDO patchWorkItem(\(id)) \(operations.count) ops", category: "azdo")
        let body = try JSONSerialization.data(withJSONObject: operations)
        _ = try await requestData(
            "PATCH",
            path: "/_apis/wit/workitems/\(id)?bypassRules=true&api-version=7.1",
            body: body,
            contentType: "application/json-patch+json",
            orgLevel: true
        )
    }

    // MARK: - Sprints / Iterations

    public func getSprints(forceRefresh: Bool = false) async throws -> [Sprint] {
        if !forceRefresh, let cached = sprintCache, Date() < sprintCacheExpiry {
            dbg.debug("AzDO getSprints: using cache (\(cached.count) sprints)", category: "azdo")
            return cached
        }

        dbg.info("AzDO getSprints via REST API", category: "azdo")
        let team = try await getDefaultTeam()
        let encodedTeam = team.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? team

        let response: IterationsResponse = try await request(
            "GET",
            path: "/\(encodedTeam)/_apis/work/teamsettings/iterations?api-version=7.0"
        )

        let sprints = response.value ?? []
        sprintCache = sprints
        sprintCacheExpiry = Date().addingTimeInterval(cacheDuration)
        dbg.info("AzDO getSprints: \(sprints.count) sprints loaded", category: "azdo")
        return sprints
    }

    public func getCurrentSprint() async throws -> Sprint? {
        let sprints = try await getSprints()
        return sprints.first { $0.isCurrent }
    }

    private func getDefaultTeam(project forProject: String? = nil) async throws -> String {
        let proj = forProject ?? project
        if let cached = defaultTeamCache, forProject == nil { return cached }

        struct TeamsResponse: Decodable { let value: [TeamInfo]? }
        struct TeamInfo: Decodable { let name: String; let id: String }

        let response: TeamsResponse = try await request(
            "GET",
            path: "/_apis/projects/\(proj)/teams?api-version=7.0",
            orgLevel: true
        )

        let teams = response.value ?? []
        let defaultTeam = teams.first { $0.name == "\(proj) Team" } ?? teams.first
        let name = defaultTeam?.name ?? proj
        if forProject == nil { defaultTeamCache = name }
        dbg.debug("AzDO default team for '\(proj)': \(name)", category: "azdo")
        return name
    }

    // MARK: - Boards

    /// List all teams in a project
    public func listTeams(project: String? = nil) async throws -> [(name: String, id: String)] {
        let proj = project ?? self.project

        struct TeamsResponse: Decodable { let value: [TeamInfo]? }
        struct TeamInfo: Decodable { let name: String; let id: String }

        let response: TeamsResponse = try await request(
            "GET",
            path: "/_apis/projects/\(proj)/teams?api-version=7.0",
            orgLevel: true
        )
        return (response.value ?? []).map { ($0.name, $0.id) }
    }

    public func getBoards(project: String? = nil) async throws -> [Board] {
        let team = try await getDefaultTeam(project: project)
        return try await getBoards(team: team, project: project)
    }

    /// Get boards for a specific team
    public func getBoards(team: String, project: String? = nil) async throws -> [Board] {
        let encodedTeam = team.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? team

        let response: BoardsResponse = try await request(
            "GET",
            path: "/\(encodedTeam)/_apis/work/boards?api-version=7.0",
            forProject: project
        )
        return response.value ?? []
    }

    /// Get columns for a specific board (returns them in the correct display order).
    public func getBoardColumns(boardName: String, project: String? = nil) async throws -> [BoardColumnDefinition] {
        let team = try await getDefaultTeam(project: project)
        return try await getBoardColumns(boardName: boardName, team: team, project: project)
    }

    /// Get columns for a specific board and team
    public func getBoardColumns(boardName: String, team: String, project: String? = nil) async throws -> [BoardColumnDefinition] {
        let encodedTeam = team.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? team
        let encodedBoard = boardName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? boardName

        let response: BoardColumnsResponse = try await request(
            "GET",
            path: "/\(encodedTeam)/_apis/work/boards/\(encodedBoard)/columns?api-version=7.0",
            forProject: project
        )
        return response.value ?? []
    }

    /// Get all valid work item types for the project's process template.
    public func getWorkItemTypes(project: String? = nil) async throws -> [WorkItemTypeDefinition] {
        let response: WorkItemTypesResponse = try await request(
            "GET",
            path: "/_apis/wit/workitemtypes?api-version=7.0",
            forProject: project
        )
        return (response.value ?? []).filter { !($0.isDisabled ?? false) }
    }

    /// Get valid states for a specific work item type.
    public func getWorkItemTypeStates(type: String, project: String? = nil) async throws -> [WorkItemTypeState] {
        let encodedType = type.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? type
        let response: WorkItemTypeStatesResponse = try await request(
            "GET",
            path: "/_apis/wit/workitemtypes/\(encodedType)/states?api-version=7.0",
            forProject: project
        )
        return response.value ?? []
    }

    /// Move a work item to a board column by setting System.State to the column's mapped state.
    /// Board columns are readonly; the correct way to move items is to update the state
    /// using the column's stateMappings for the given work item type.
    public func moveWorkItemToBoardColumn(id: Int, targetState: String) async throws -> WorkItem? {
        let ops: [[String: Any]] = [
            ["op": "add", "path": "/fields/System.State", "value": targetState]
        ]
        let body = try JSONSerialization.data(withJSONObject: ops)
        let item: WorkItem = try await self.request(
            "PATCH",
            path: "/_apis/wit/workitems/\(id)?api-version=7.0",
            body: body,
            contentType: "application/json-patch+json",
            orgLevel: true
        )
        return item
    }

    // MARK: - Projects

    public func listProjects() async throws -> [DevOpsProject] {
        let now = Date()
        let snapshot = projectsCache.snapshot()
        if let cached = snapshot.projects, now < snapshot.expiresAt { return cached }
        if now < snapshot.retryAfter {
            if let cached = snapshot.projects { return cached }
            throw AzDevOpsError.forbidden(message: "Project list unavailable; retrying after \(snapshot.retryAfter.formatted(date: .omitted, time: .standard))")
        }
        dbg.info("AzDO listProjects via REST API", category: "azdo")

        struct ProjectsResponse: Decodable {
            let value: [DevOpsProject]?
        }

        do {
            let response: ProjectsResponse = try await request(
                "GET",
                path: "/_apis/projects?api-version=7.0",
                orgLevel: true
            )
            let projects = response.value ?? []
            projectsCache.store(projects, now: now)
            return projects
        } catch {
            // Back off instead of failing again on every poll, and say so once.
            let failure = projectsCache.recordFailure(now: now)
            if failure.shouldLog {
                dbg.warn("AzDO listProjects failing; backing off 5 min and using the last good list (\(failure.projects?.count ?? 0) projects)", category: "azdo")
            }
            if let cached = failure.projects { return cached }
            throw error
        }
    }

    /// Auto-discover and set the project. Called after SSO when no project is configured.
    /// Picks the project with the most active work items. Falls back to the first project.
    /// Returns the discovered project name, or nil if none found.
    @discardableResult
    public func discoverProject(retries: Int = 2) async throws -> String? {
        var lastError: Error?
        for attempt in 1...(retries + 1) {
            do {
                let projects = try await listProjects()
                dbg.info("AzDO discoverProject: found \(projects.count) projects: \(projects.map { $0.name }.joined(separator: ", "))", category: "azdo")

                guard !projects.isEmpty else {
                    dbg.warn("AzDO discoverProject: no projects in org", category: "azdo")
                    return nil
                }

                // If only one project, use it directly
                if projects.count == 1 {
                    let picked = projects[0]
                    self.project = picked.name
                    self.defaultTeamCache = nil
                    self.sprintCache = nil
                    dbg.info("AzDO discoverProject: using '\(picked.name)' (only project)", category: "azdo")
                    return picked.name
                }

                // Multiple projects — pick the one with the most active work items
                var bestProject = projects[0].name
                var bestCount = 0
                for p in projects {
                    self.project = p.name
                    let wiql = "SELECT [System.Id] FROM WorkItems WHERE [System.TeamProject] = '\(escapeWiql(p.name))' AND [System.State] <> 'Closed' AND [System.State] <> 'Done' AND [System.State] <> 'Removed'"
                    do {
                        let wiqlBody = try JSONEncoder().encode(["query": wiql])
                        let result: WorkItemQueryResult = try await request("POST", path: "/_apis/wit/wiql?api-version=7.0&$top=1", body: wiqlBody)
                        let count = result.workItems?.count ?? 0
                        dbg.debug("AzDO discoverProject: '\(p.name)' has \(count > 0 ? "items" : "no items")", category: "azdo")
                        if count > bestCount {
                            bestCount = count
                            bestProject = p.name
                        }
                    } catch {
                        dbg.debug("AzDO discoverProject: '\(p.name)' query failed: \(error)", category: "azdo")
                    }
                }

                self.project = bestProject
                self.defaultTeamCache = nil
                self.sprintCache = nil
                dbg.info("AzDO discoverProject: using '\(bestProject)'\(bestCount > 0 ? " (has active items)" : " (fallback)")", category: "azdo")
                return bestProject
            } catch {
                lastError = error
                dbg.warn("AzDO discoverProject attempt \(attempt) failed: \(error)", category: "azdo")
                if attempt <= retries {
                    try await Task.sleep(nanoseconds: UInt64(attempt) * 1_000_000_000)
                }
            }
        }
        throw lastError!
    }

    /// Set the project explicitly (e.g., from user selection or config).
    public func setProject(_ name: String) {
        self.project = name
        self.defaultTeamCache = nil
        self.sprintCache = nil
        dbg.info("AzDO project set to '\(name)'", category: "azdo")
    }

    // MARK: - Error Creation

    public func createFromError(deviceName: String, itemName: String, errorMessage: String, assignedTo: String? = nil, priority: Int = 2) async throws -> WorkItem? {
        let title = "[FleetMate] \(itemName) failed on \(deviceName)"
        let description = """
        <h3>Installation Failure</h3>
        <p><strong>Device:</strong> \(deviceName)</p>
        <p><strong>Package:</strong> \(itemName)</p>
        <p><strong>Error:</strong></p>
        <pre>\(errorMessage)</pre>
        <hr/>
        <p><em>Created automatically by FleetMate</em></p>
        """
        let request = CreateWorkItemRequest(
            title: title,
            type: config.devopsDefaultWorkItemType,
            description: description,
            assignedTo: assignedTo,
            priority: priority,
            tags: ["FleetMate", "AutoGenerated", itemName]
        )
        return try await createWorkItem(request)
    }

    // MARK: - SSO backward-compat shims (referenced by AppState/views)
    public var requiresSsoLogin: Bool { !hasValidToken }
    public var hasSsoToken: Bool { hasValidToken }
    public func setSsoToken(_ token: String, expiry: Date, userId: String?, userName: String?) {
        setBearerToken(token, expiry: expiry)
    }
    /// A request path that starts with one slash and stays on the organisation's host.
    static func isRootedRequestPath(_ path: String) -> Bool {
        Quoting.hasPrefix(path, "/") && !Quoting.hasPrefix(path, "//") && !Quoting.hasPrefix(Quoting.strippingMarks(path), "//")
    }

    public func clearSsoToken() { clearBearerToken() }

// MARK: - WIQL Escaping

    /// Escape a value for safe inclusion in a WIQL string literal.
    /// WIQL uses single-quoted strings; escape `'` as `''`.
    public func escapeWiql(_ value: String) -> String {
        Quoting.doublingApostrophes(value)
    }

    // MARK: - Work Item Comments

    /// Fetch all comments for a work item using the Comments API.
    /// Pass the work item's `teamProject` to ensure correct project-scoped URL.
    public func getComments(workItemId: Int, project: String? = nil) async throws -> [WorkItemComment] {
        dbg.info("AzDO getComments(\(workItemId)) project=\(project ?? self.project)", category: "azdo")
        let response: WorkItemCommentsResponse = try await request(
            "GET",
            path: "/_apis/wit/workitems/\(workItemId)/comments?$expand=all&api-version=7.1-preview.3",
            forProject: project
        )
        return response.comments ?? []
    }

    /// Add a comment to a work item using the Comments API.
    /// Pass the work item's `teamProject` to ensure correct project-scoped URL.
    @discardableResult
    public func addComment(workItemId: Int, text: String, project: String? = nil) async throws -> WorkItemComment {
        dbg.info("AzDO addComment(\(workItemId))", category: "azdo")
        let body = try JSONEncoder().encode(["text": text])
        let comment: WorkItemComment = try await request(
            "POST",
            path: "/_apis/wit/workitems/\(workItemId)/comments?api-version=7.1-preview.3",
            body: body,
            forProject: project
        )
        return comment
    }

    /// Update an existing comment on a work item.
    @discardableResult
    public func updateComment(workItemId: Int, commentId: Int, text: String, project: String? = nil) async throws -> WorkItemComment {
        dbg.info("AzDO updateComment(\(workItemId), comment=\(commentId))", category: "azdo")
        let body = try JSONEncoder().encode(["text": text])
        let comment: WorkItemComment = try await request(
            "PATCH",
            path: "/_apis/wit/workitems/\(workItemId)/comments/\(commentId)?api-version=7.1-preview.3",
            body: body,
            forProject: project
        )
        return comment
    }

    /// Delete a comment from a work item.
    public func deleteComment(workItemId: Int, commentId: Int, project: String? = nil) async throws {
        dbg.info("AzDO deleteComment(\(workItemId), comment=\(commentId))", category: "azdo")
        let (_, resp) = try await requestRaw(
            "DELETE",
            path: "/_apis/wit/workitems/\(workItemId)/comments/\(commentId)?api-version=7.1-preview.3",
            forProject: project
        )
        guard (200...299).contains(resp.statusCode) else {
            throw AzDevOpsError.httpError(code: resp.statusCode, message: "Delete comment failed")
        }
    }

    /// Toggle a reaction on a work item comment.
    /// Uses PUT to add and DELETE to remove.
    @discardableResult
    public func toggleCommentReaction(workItemId: Int, commentId: Int, reactionType: String, add: Bool, project: String? = nil) async throws -> Bool {
        dbg.info("AzDO \(add ? "add" : "remove") reaction '\(reactionType)' on comment \(commentId)", category: "azdo")
        let method = add ? "PUT" : "DELETE"
        let (_, resp) = try await requestRaw(
            method,
            path: "/_apis/wit/workitems/\(workItemId)/comments/\(commentId)/reactions/\(reactionType)?api-version=7.1-preview.1",
            forProject: project
        )
        return (200...299).contains(resp.statusCode)
    }

    // MARK: - Classification Nodes (Area Paths & Iteration Paths)

    /// Fetch all area paths for a project, flattened into path strings.
    public func getAreaPaths(project: String? = nil) async throws -> [String] {
        let node: ClassificationNode = try await request(
            "GET",
            path: "/_apis/wit/classificationnodes/areas?$depth=10&api-version=7.0",
            forProject: project
        )
        return flattenClassificationNode(node)
    }

    /// Fetch all iteration paths for a project, flattened into path strings.
    public func getIterationPaths(project: String? = nil) async throws -> [String] {
        let node: ClassificationNode = try await request(
            "GET",
            path: "/_apis/wit/classificationnodes/iterations?$depth=10&api-version=7.0",
            forProject: project
        )
        return flattenClassificationNode(node)
    }

    /// Recursively flatten a classification node tree into path strings.
    private func flattenClassificationNode(_ node: ClassificationNode, prefix: String = "") -> [String] {
        let currentPath = prefix.isEmpty ? (node.name ?? "") : "\(prefix)\\\(node.name ?? "")"
        var paths = [currentPath]
        if let children = node.children {
            for child in children {
                paths.append(contentsOf: flattenClassificationNode(child, prefix: currentPath))
            }
        }
        return paths
    }

    // MARK: - Team Members

    /// Fetch team members for the default team of a project.
    public func getTeamMembers(project: String? = nil) async throws -> [IdentityRef] {
        let proj = project ?? self.project
        let team = try await getDefaultTeam()
        let encodedTeam = team.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? team
        let encodedProj = proj.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? proj

        struct TeamMembersResponse: Decodable {
            let value: [TeamMemberEntry]?
            let count: Int?
        }
        struct TeamMemberEntry: Decodable {
            let identity: IdentityRef?
        }

        let response: TeamMembersResponse = try await request(
            "GET",
            path: "/_apis/projects/\(encodedProj)/teams/\(encodedTeam)/members?api-version=7.0",
            orgLevel: true
        )
        return (response.value ?? []).compactMap { $0.identity }
    }

    /// Every human member across all of the project's teams, deduped by
    /// uniqueName and sorted by display name. Groups (isContainer) and
    /// non-person identities (build service, service principals, managed
    /// identities — anything without a person-shaped UPN) are filtered out:
    /// the assignee picker should offer people only.
    public func getProjectMembers(project: String? = nil) async throws -> [IdentityRef] {
        let proj = project ?? self.project
        let encodedProj = proj.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? proj

        struct TeamsResponse: Decodable { let value: [TeamEntry]? }
        struct TeamEntry: Decodable { let name: String? }
        struct MembersResponse: Decodable { let value: [MemberEntry]? }
        struct MemberEntry: Decodable { let identity: MemberIdentity? }
        struct MemberIdentity: Decodable {
            let displayName: String?
            let uniqueName: String?
            let id: String?
            let isContainer: Bool?
        }

        let teams: TeamsResponse = try await request(
            "GET",
            path: "/_apis/projects/\(encodedProj)/teams?api-version=7.0",
            orgLevel: true
        )

        var byUnique: [String: IdentityRef] = [:]
        for team in teams.value ?? [] {
            guard let teamName = team.name else { continue }
            let encodedTeam = teamName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? teamName
            do {
                let response: MembersResponse = try await request(
                    "GET",
                    path: "/_apis/projects/\(encodedProj)/teams/\(encodedTeam)/members?api-version=7.0",
                    orgLevel: true
                )
                for entry in response.value ?? [] {
                    guard let identity = entry.identity, identity.isContainer != true else { continue }
                    guard let unique = identity.uniqueName, unique.contains("@") else { continue }
                    let lowered = unique.lowercased()
                    if lowered.hasPrefix("vstfs:") { continue }
                    if (identity.displayName ?? "").localizedCaseInsensitiveContains("build service") { continue }
                    byUnique[lowered] = IdentityRef(
                        displayName: identity.displayName,
                        uniqueName: unique,
                        id: identity.id
                    )
                }
            } catch {
                // A team without boards (TF400499 and friends) shouldn't sink
                // the whole roster.
                continue
            }
        }
        return byUnique.values.sorted {
            ($0.displayName ?? $0.uniqueName ?? "")
                .localizedCaseInsensitiveCompare($1.displayName ?? $1.uniqueName ?? "") == .orderedAscending
        }
    }

    // MARK: - Git Repositories

    /// List all Git repositories in a project.
    public func getRepositories(project: String? = nil) async throws -> [GitRepository] {
        dbg.info("AzDO getRepositories", category: "azdo")
        let response: GitRepositoriesResponse = try await request(
            "GET",
            path: "/_apis/git/repositories?api-version=7.0",
            forProject: project
        )
        return response.value ?? []
    }

    /// List branches (refs/heads) for a repository.
    public func getBranches(repositoryId: String, project: String? = nil) async throws -> [GitRef] {
        dbg.info("AzDO getBranches(\(repositoryId))", category: "azdo")
        let encodedRepoId = repositoryId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repositoryId
        let response: GitRefsResponse = try await request(
            "GET",
            path: "/_apis/git/repositories/\(encodedRepoId)/refs?filter=heads/&api-version=7.0",
            forProject: project
        )
        return response.value ?? []
    }

    /// Create a new branch in a repository from a source branch's latest commit.
    /// - Parameters:
    ///   - repositoryId: The Git repository ID.
    ///   - branchName: Short name for the new branch (without refs/heads/ prefix).
    ///   - sourceObjectId: The commit SHA to branch from.
    ///   - project: Optional project override.
    /// - Returns: The created GitRef, or nil if creation failed.
    public func createBranch(repositoryId: String, branchName: String, sourceObjectId: String, project: String? = nil) async throws -> GitRef? {
        dbg.info("AzDO createBranch(\(branchName)) in \(repositoryId)", category: "azdo")
        let encodedRepoId = repositoryId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repositoryId
        let zeroId = String(repeating: "0", count: 40)
        let refUpdates: [[String: String]] = [
            [
                "name": "refs/heads/\(branchName)",
                "oldObjectId": zeroId,
                "newObjectId": sourceObjectId
            ]
        ]
        let body = try JSONSerialization.data(withJSONObject: refUpdates)
        let response: GitRefsResponse = try await request(
            "POST",
            path: "/_apis/git/repositories/\(encodedRepoId)/refs?api-version=7.0",
            body: body,
            forProject: project
        )
        return response.value?.first
    }

    /// Fetch a single commit by SHA from a repository.
    public func getCommit(repositoryId: String, commitId: String, project: String? = nil) async throws -> GitCommitRef {
        let encodedRepoId = repositoryId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repositoryId
        let encodedCommit = commitId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? commitId
        return try await request(
            "GET",
            path: "/_apis/git/repositories/\(encodedRepoId)/commits/\(encodedCommit)?api-version=7.0",
            forProject: project
        )
    }

    /// One pull request in the queue's unified shape, by project, repository
    /// name and id — what a `fleetmate://pull/…` link names.
    public func getUnifiedPullRequest(project: String, repository: String, id: Int) async throws -> UnifiedPullRequest? {
        let pr = try await getPullRequest(repositoryId: repository, pullRequestId: id, project: project)
        return mapPullRequest(pr, project: project, relation: .involved)
    }

    /// One pipeline run (build) by id, in the Pipelines list's shape.
    public func getPipelineRun(project: String, buildId: Int) async throws -> PipelineRun {
        let encodedProject = project.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? project
        let build: AzdoBuild = try await request("GET", path: "/_apis/build/builds/\(buildId)?api-version=7.0",
                                                 forProject: encodedProject)
        return Self.mapBuild(build, project: project)
    }

    /// A pipeline's most recent run, or nil when it has none — what a
    /// `fleetmate://pipeline/<project>/definition/<id>` link opens.
    public func getLatestPipelineRun(project: String, definitionId: Int) async throws -> PipelineRun? {
        let encodedProject = project.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? project
        let response: AzdoBuilds = try await request(
            "GET",
            path: "/_apis/build/builds?definitions=\(definitionId)&$top=1&queryOrder=queueTimeDescending&api-version=7.0",
            forProject: encodedProject
        )
        return response.value?.first.map { Self.mapBuild($0, project: project) }
    }

    /// Fetch a single pull request by ID.
    public func getPullRequest(repositoryId: String, pullRequestId: Int, project: String? = nil) async throws -> GitPullRequest {
        let encodedRepoId = repositoryId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repositoryId
        return try await request(
            "GET",
            path: "/_apis/git/repositories/\(encodedRepoId)/pullrequests/\(pullRequestId)?api-version=7.0",
            forProject: project
        )
    }

    /// Fetch a single pull request by ID (project-scoped, no repo ID needed).
    public func getPullRequestById(_ pullRequestId: Int, project: String? = nil) async throws -> GitPullRequest {
        return try await request(
            "GET",
            path: "/_apis/git/pullrequests/\(pullRequestId)?api-version=7.0",
            forProject: project
        )
    }

    // MARK: - PR detail (in-app viewer)

    /// Everything the in-app viewer needs: description, commits, comment
    /// threads and per-file red/green diffs. Azure DevOps has no unified-diff
    /// endpoint, so file diffs are computed client-side from the blob contents
    /// at the PR's last merged source/target commits.
    public func getPullRequestDetail(
        repository: String,
        pullRequestId: Int,
        project: String? = nil
    ) async throws -> PullRequestDetail {
        let repo = repository.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repository
        let prBase = "/_apis/git/repositories/\(repo)/pullRequests/\(pullRequestId)"

        let head: AzdoPrHead = try await request("GET", path: "\(prBase)?api-version=7.0", forProject: project)
        let commits: AzdoPrCommitsResponse = try await request("GET", path: "\(prBase)/commits?api-version=7.0", forProject: project)
        let threads: AzdoPrThreadsFull = try await request("GET", path: "\(prBase)/threads?api-version=7.0", forProject: project)

        var files: [DiffFile] = []
        var truncated = false
        if let source = head.lastMergeSourceCommit?.commitId,
           let target = head.lastMergeTargetCommit?.commitId {
            let iterations: AzdoPrIterationsResponse = try await request(
                "GET", path: "\(prBase)/iterations?api-version=7.0", forProject: project
            )
            if let latest = iterations.value.map(\.id).max() {
                let changes: AzdoPrChangesResponse = try await request(
                    "GET",
                    path: "\(prBase)/iterations/\(latest)/changes?api-version=7.0&$compareTo=0",
                    forProject: project
                )
                let fileCap = 40
                let entries = changes.changeEntries ?? []
                truncated = entries.count > fileCap
                for entry in entries.prefix(fileCap) {
                    guard let path = entry.item?.path, entry.item?.isFolder != true else { continue }
                    let changeType = (entry.changeType ?? "").lowercased()
                    let old = changeType.contains("add")
                        ? "" : await itemContent(repo: repo, path: path, commit: target, project: project)
                    let new = changeType.contains("delete")
                        ? "" : await itemContent(repo: repo, path: path, commit: source, project: project)
                    guard old != nil || new != nil else { continue }
                    var file = DiffBuilder.build(
                        fileName: path.hasPrefix("/") ? String(path.dropFirst()) : path,
                        old: old ?? "",
                        new: new ?? ""
                    )
                    if changeType.contains("delete") { file.newPath = "/dev/null" }
                    files.append(file)
                }
            }
        }

        // Push notes ("The reference refs/heads/… was updated.") restate the
        // commit list and pile up on a busy branch, so they are dropped. Only
        // system comments are ever dropped, one at a time: a person's comment
        // stays whatever its thread's (client-settable) type says.
        let comments: [PullRequestComment] = threads.value
            .filter { $0.isDeleted != true }
            .flatMap { thread in
                (thread.comments ?? [])
                    .filter { !($0.content ?? "").isEmpty }
                    .filter { !PullRequestSystemNotes.isPushNote(commentType: $0.commentType, text: $0.content ?? "",
                                                                 threadType: thread.threadType) }
                    .map { comment in
                        PullRequestComment(
                            id: "\(thread.id)-\(comment.id ?? 0)",
                            authorName: comment.author?.displayName ?? "unknown",
                            body: comment.content ?? "",
                            date: PullRequestDateParser.parse(comment.publishedDate),
                            isSystem: comment.commentType == "system"
                        )
                    }
            }
            .sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }

        return PullRequestDetail(
            body: head.description,
            commits: commits.value.map {
                PullRequestCommit(
                    id: $0.commitId,
                    message: $0.comment ?? "",
                    authorName: $0.author?.name,
                    date: PullRequestDateParser.parse($0.author?.date)
                )
            },
            comments: comments,
            files: files,
            truncated: truncated
        )
    }

    /// Text content of one file at one commit, or nil for binary/oversized/
    /// missing. Failures degrade to nil — a single unreadable file shouldn't
    /// sink the whole diff.
    private func itemContent(repo: String, path: String, commit: String, project: String?) async -> String? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "/._-")
        let encodedPath = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        do {
            let item: AzdoItemContent = try await request(
                "GET",
                path: "/_apis/git/repositories/\(repo)/items?path=\(encodedPath)&versionDescriptor.versionType=commit&versionDescriptor.version=\(commit)&includeContent=true&$format=json&api-version=7.0",
                forProject: project
            )
            guard let content = item.content, content.count < 400_000 else { return nil }
            return content
        } catch {
            return nil
        }
    }

    private struct AzdoPrHead: Decodable {
        let description: String?
        let lastMergeSourceCommit: AzdoCommitPointer?
        let lastMergeTargetCommit: AzdoCommitPointer?
    }

    private struct AzdoCommitPointer: Decodable {
        let commitId: String?
    }

    private struct AzdoPrCommitsResponse: Decodable {
        let value: [AzdoPrCommit]
    }

    private struct AzdoPrCommit: Decodable {
        let commitId: String
        let comment: String?
        let author: AzdoSignature?
    }

    private struct AzdoSignature: Decodable {
        let name: String?
        let date: String?
    }

    private struct AzdoPrIterationsResponse: Decodable {
        let value: [AzdoPrIteration]
    }

    private struct AzdoPrIteration: Decodable {
        let id: Int
    }

    private struct AzdoPrChangesResponse: Decodable {
        let changeEntries: [AzdoPrChangeEntry]?
    }

    private struct AzdoPrChangeEntry: Decodable {
        let changeType: String?
        let item: AzdoChangeItem?
    }

    private struct AzdoChangeItem: Decodable {
        let path: String?
        let isFolder: Bool?
    }

    private struct AzdoItemContent: Decodable {
        let content: String?
    }

    private struct AzdoPrThreadsFull: Decodable {
        let value: [AzdoPrThread]
    }

    private struct AzdoPrThread: Decodable {
        let id: Int
        let isDeleted: Bool?
        let comments: [AzdoPrThreadComment]?
        let properties: [String: AzdoThreadProperty]?

        /// The system thread's kind, such as RefUpdate or VoteUpdate.
        var threadType: String? { properties?["CodeReviewThreadType"]?.value }
    }

    /// One thread property, `{"$type": …, "$value": …}`; only text is kept.
    private struct AzdoThreadProperty: Decodable {
        let value: String?

        private enum Keys: String, CodingKey { case value = "$value" }

        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: Keys.self)
            value = (try? container?.decodeIfPresent(String.self, forKey: .value)) ?? nil
        }
    }

    private struct AzdoPrThreadComment: Decodable {
        let id: Int?
        let content: String?
        let commentType: String?
        let publishedDate: String?
        let author: AzdoCommentAuthor?
    }

    private struct AzdoCommentAuthor: Decodable {
        let displayName: String?
    }

    /// Abandon a pull request.
    ///
    /// Reversible in Azure DevOps — an abandoned PR can be reactivated — but it
    /// notifies reviewers, so the UI confirms first.
    @discardableResult
    public func abandonPullRequest(
        repository: String,
        pullRequestId: Int,
        project: String? = nil
    ) async throws -> GitPullRequest {
        dbg.info("AzDO abandonPullRequest(\(repository)#\(pullRequestId))", category: "azdo")
        let encodedRepo = repository.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repository
        let body = try JSONSerialization.data(withJSONObject: ["status": "abandoned"])
        return try await request(
            "PATCH",
            path: "/_apis/git/repositories/\(encodedRepo)/pullrequests/\(pullRequestId)?api-version=7.0",
            body: body,
            forProject: project
        )
    }

    /// Complete (merge) a pull request.
    ///
    /// Two calls: Azure DevOps requires `lastMergeSourceCommit` to be echoed back
    /// on completion, and rejects the request if the source branch has moved
    /// since — so the current value has to be read immediately beforehand.
    ///
    /// `completionOptions` is deliberately omitted. The PR already carries the
    /// merge strategy and delete-source-branch settings chosen when it was
    /// opened, and sending our own would silently override branch policy.
    @discardableResult
    // MARK: - Pipelines (Development tab)

    /// Builds queued since `since` in every project the user can read. Azure
    /// DevOps has no cross-project build list, so this fans out per project.
    public func getRecentPipelineRuns(since: Date, topPerProject: Int = 50) async throws -> [PipelineRun] {
        let projects = try await listProjects()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let minTime = formatter.string(from: since).addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""

        let runs: [PipelineRun] = await withTaskGroup(of: [PipelineRun].self) { group in
            for project in projects {
                let name = project.name
                group.addTask {
                    let encodedProject = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
                    let path = "/_apis/build/builds?minTime=\(minTime)&$top=\(topPerProject)&queryOrder=queueTimeDescending&api-version=7.0"
                    guard let response: AzdoBuilds = try? await self.request("GET", path: path, forProject: encodedProject) else { return [] }
                    return (response.value ?? []).map { Self.mapBuild($0, project: name) }
                }
            }
            var all: [PipelineRun] = []
            for await batch in group { all.append(contentsOf: batch) }
            return all
        }
        dbg.info("AzDO getRecentPipelineRuns → \(runs.count) runs across \(projects.count) projects", category: "azdo")
        return runs.sorted { $0.sortDate > $1.sortDate }
    }

    /// A bounded discovery page for a single cached project.
    public func getRecentPipelineRuns(project: String, since: Date, top: Int = 25) async throws -> [PipelineRun] {
        let date = ISO8601DateFormatter().string(from: since)
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let encoded = project.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? project
        let page: AzdoBuilds = try await request("GET", path: "/_apis/build/builds?minTime=\(date)&$top=\(top)&queryOrder=queueTimeDescending&api-version=7.0", forProject: encoded)
        return (page.value ?? []).map { Self.mapBuild($0, project: project) }
    }

    /// Active builds in a project share one metadata request; logs are never fetched here.
    public func getPipelineRuns(project: String, buildIds: [Int]) async throws -> [PipelineRun] {
        guard !buildIds.isEmpty else { return [] }
        let encoded = project.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? project
        let ids = buildIds.map(String.init).joined(separator: ",")
        let page: AzdoBuilds = try await request("GET", path: "/_apis/build/builds?buildIds=\(ids)&api-version=7.0", forProject: encoded)
        return (page.value ?? []).map { Self.mapBuild($0, project: project) }
    }

    /// The build's timeline (stages, jobs, tasks) with each record's log
    /// text, so the viewer reads like the web UI's log pane.
    public func getPipelineRunLog(project: String, buildId: Int, maxBytesPerRecord: Int = 400_000) async throws -> PipelineRunLog {
        let encodedProject = project.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? project
        let timeline: AzdoTimeline = try await request(
            "GET",
            path: "/_apis/build/builds/\(buildId)/timeline?api-version=7.0",
            forProject: encodedProject
        )
        // Tasks carry the useful text; jobs and stages are containers. Keep
        // the timeline's own order so steps read top to bottom.
        let records = (timeline.records ?? [])
            .filter { $0.log?.id != nil && ($0.type ?? "").lowercased() == "task" }
            .sorted { ($0.order ?? 0) < ($1.order ?? 0) }

        var truncated = false
        var sections: [PipelineRunLog.Section] = []
        for record in records {
            guard let logId = record.log?.id else { continue }
            var text: String
            do {
                let lines: AzdoLogLines = try await request(
                    "GET",
                    path: "/_apis/build/builds/\(buildId)/logs/\(logId)?api-version=7.0",
                    forProject: encodedProject
                )
                text = (lines.value ?? []).joined(separator: "\n")
            } catch {
                text = "(log unavailable: \(error.localizedDescription))"
            }
            if text.utf8.count > maxBytesPerRecord {
                text = String(decoding: text.utf8.suffix(maxBytesPerRecord), as: UTF8.self)
                truncated = true
            }
            sections.append(PipelineRunLog.Section(
                id: record.id ?? String(logId),
                name: record.name ?? "step",
                status: Self.mapBuildStatus(state: record.state, result: record.result),
                text: text,
                identifier: record.identifier
            ))
        }
        return PipelineRunLog(runId: buildId, sections: sections, truncated: truncated)
    }

    /// Queues a fresh build of the same definition on the same branch.
    public func rerunPipeline(project: String, definitionId: Int, branch: String?) async throws -> PipelineRun {
        let encodedProject = project.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? project
        var body: [String: Any] = ["definition": ["id": definitionId]]
        if let branch { body["sourceBranch"] = branch.hasPrefix("refs/") ? branch : "refs/heads/\(branch)" }
        let data = try JSONSerialization.data(withJSONObject: body)
        let build: AzdoBuild = try await request("POST", path: "/_apis/build/builds?api-version=7.0", body: data, forProject: encodedProject)
        return Self.mapBuild(build, project: project)
    }

    public func cancelPipelineRun(project: String, buildId: Int) async throws {
        let encodedProject = project.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? project
        let data = try JSONSerialization.data(withJSONObject: ["status": "cancelling"])
        let _: AzdoBuild = try await request("PATCH", path: "/_apis/build/builds/\(buildId)?api-version=7.0", body: data, forProject: encodedProject)
    }

    // MARK: - Approvals

    /// Pending approvals in a project — ManualValidation tasks and
    /// environment checks alike.
    public func getPendingApprovals(project: String) async throws -> [PipelineApproval] {
        let encoded = project.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? project
        let page: AzdoApprovals = try await request(
            "GET",
            path: "/_apis/pipelines/approvals?state=pending&$expand=steps&api-version=7.1",
            forProject: encoded
        )
        return (page.value ?? []).map { approval in
            PipelineApproval(
                id: approval.id,
                project: project,
                buildId: approval.pipeline?.owner?.id,
                instructions: approval.instructions ?? "",
                createdOn: PullRequestDateParser.parse(approval.createdOn),
                approvers: (approval.steps ?? []).compactMap { $0.assignedApprover?.displayName },
                minRequiredApprovers: approval.minRequiredApprovers
            )
        }
    }

    /// Identifiers of the build's timeline records that have not finished.
    /// A waiting ManualValidation record carries its approval id here.
    public func getOpenTimelineIdentifiers(project: String, buildId: Int) async throws -> Set<String> {
        let encoded = project.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? project
        let timeline: AzdoTimeline = try await request(
            "GET",
            path: "/_apis/build/builds/\(buildId)/timeline?api-version=7.0",
            forProject: encoded
        )
        return Set((timeline.records ?? []).compactMap { record in
            (record.state ?? "").lowercased() == "completed" ? nil : record.identifier?.lowercased()
        })
    }

    /// Where each unfinished approval sits in the build's timeline, keyed by
    /// lowercased approval id: its step, its stage and when it began waiting.
    public func getApprovalPlaces(project: String, buildId: Int) async throws -> [String: ApprovalTimelinePlace] {
        let encoded = project.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? project
        let timeline: AzdoTimeline = try await request(
            "GET",
            path: "/_apis/build/builds/\(buildId)/timeline?api-version=7.0",
            forProject: encoded
        )
        return Self.approvalPlaces(in: timeline.records ?? [])
    }

    private static func approvalPlaces(in records: [AzdoTimeline.Record]) -> [String: ApprovalTimelinePlace] {
        let byId = Dictionary(records.compactMap { record in record.id.map { ($0.lowercased(), record) } }, uniquingKeysWith: { first, _ in first })
        func stage(of record: AzdoTimeline.Record) -> String? {
            var parent = record.parentId.flatMap { byId[$0.lowercased()] }
            var hops = 0
            while let current = parent, hops < 8 {
                if (current.type ?? "").lowercased() == "stage" { return current.name }
                parent = current.parentId.flatMap { byId[$0.lowercased()] }
                hops += 1
            }
            return nil
        }
        var places: [String: ApprovalTimelinePlace] = [:]
        for record in records {
            guard let identifier = record.identifier?.lowercased(), (record.state ?? "").lowercased() != "completed" else { continue }
            places[identifier] = ApprovalTimelinePlace(
                recordId: record.id,
                stepName: record.name,
                stageName: stage(of: record),
                startedAt: PullRequestDateParser.parse(record.startTime)
            )
        }
        return places
    }

    /// Reads the ManualValidation steps of a pipeline's current definition
    /// through the read-only preview, which queues nothing. Timeout and
    /// `onTimeout` live only there; the Approvals API does not report them.
    public func getManualValidationSettings(project: String, pipelineId: Int, branch: String?) async throws -> [ManualValidationSettings] {
        let encoded = project.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? project
        var body: [String: Any] = ["previewRun": true]
        if let branch, !branch.isEmpty {
            body["resources"] = ["repositories": ["self": ["refName": branch.hasPrefix("refs/") ? branch : "refs/heads/\(branch)"]]]
        }
        let data = try JSONSerialization.data(withJSONObject: body)
        let preview: AzdoPipelinePreview = try await request(
            "POST",
            path: "/_apis/pipelines/\(pipelineId)/preview?api-version=7.1",
            body: data,
            forProject: encoded
        )
        return Self.manualValidationSettings(inYaml: preview.finalYaml ?? "")
    }

    static func manualValidationSettings(inYaml yaml: String) -> [ManualValidationSettings] {
        guard let root = try? Yams.load(yaml: yaml) else { return [] }
        var found: [ManualValidationSettings] = []
        func int(_ value: Any?) -> Int? {
            if let number = value as? Int { return number }
            if let text = value as? String { return Int(text) }
            return nil
        }
        func walk(_ node: Any) {
            if let map = node as? [String: Any] {
                if let task = map["task"] as? String, task.hasPrefix("ManualValidation@") {
                    let inputs = map["inputs"] as? [String: Any] ?? [:]
                    let action = (inputs["onTimeout"] as? String)?.lowercased() == "resume" ? ApprovalTimeoutAction.resume : .reject
                    found.append(ManualValidationSettings(
                        instructions: inputs["instructions"] as? String,
                        timeoutMinutes: int(map["timeoutInMinutes"]),
                        onTimeout: action
                    ))
                }
                map.values.forEach(walk)
            } else if let list = node as? [Any] {
                list.forEach(walk)
            }
        }
        walk(root)
        return found
    }

    private struct AzdoPipelinePreview: Decodable { let finalYaml: String? }

    /// Approves or rejects one approval as the signed-in user.
    public func respondToApproval(project: String, approvalId: String, approve: Bool, comment: String) async throws {
        let encoded = project.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? project
        let body: [[String: String]] = [[
            "approvalId": approvalId,
            "status": approve ? "approved" : "rejected",
            "comment": comment,
        ]]
        let data = try JSONSerialization.data(withJSONObject: body)
        let page: AzdoApprovals = try await request(
            "PATCH",
            path: "/_apis/pipelines/approvals?api-version=7.1",
            body: data,
            forProject: encoded
        )
        // When you are not one of its approvers the approval comes back
        // unchanged rather than as an error.
        let expected = approve ? "approved" : "rejected"
        if let status = page.value?.first(where: { $0.id.lowercased() == approvalId.lowercased() })?.status?.lowercased(),
           status != expected {
            throw AzDevOpsError.forbidden(message: "Azure DevOps kept this approval \(status); you may not be one of its approvers.")
        }
    }

    private struct AzdoApprovals: Decodable { let value: [AzdoApproval]? }

    private struct AzdoApproval: Decodable {
        let id: String
        let status: String?
        let instructions: String?
        let createdOn: String?
        let pipeline: Pipeline?
        let steps: [Step]?
        let minRequiredApprovers: Int?
        struct Pipeline: Decodable { let owner: Owner?; struct Owner: Decodable { let id: Int? } }
        struct Step: Decodable { let assignedApprover: Identity?; struct Identity: Decodable { let displayName: String? } }
    }

    private static func mapBuildStatus(state: String?, result: String?) -> PipelineRunStatus {
        switch (state ?? "").lowercased() {
        case "notstarted", "postponed", "pending": return .queued
        case "inprogress", "cancelling": return .running
        case "completed":
            switch (result ?? "").lowercased() {
            case "succeeded": return .succeeded
            case "partiallysucceeded": return .partial
            case "failed": return .failed
            case "canceled", "cancelled": return .cancelled
            case "skipped": return .skipped
            default: return .unknown
            }
        default: return .unknown
        }
    }

    private static func mapBuild(_ build: AzdoBuild, project: String) -> PipelineRun {
        let status = mapBuildStatus(state: build.status, result: build.result)
        return PipelineRun(
            source: .azureDevOps,
            container: project,
            repository: build.repository?.name,
            pipelineName: build.definition?.name ?? "pipeline",
            pipelineId: build.definition?.id,
            runId: build.id,
            runNumber: build.buildNumber ?? String(build.id),
            status: status,
            branch: build.sourceBranch?.replacingOccurrences(of: "refs/heads/", with: ""),
            commitSha: build.sourceVersion,
            triggeredBy: build.requestedFor?.displayName,
            startedAt: PullRequestDateParser.parse(build.startTime ?? build.queueTime),
            finishedAt: PullRequestDateParser.parse(build.finishTime),
            webUrl: build.links?.web?.href ?? ""
        )
    }

    private struct AzdoBuilds: Decodable { let value: [AzdoBuild]? }

    private struct AzdoBuild: Decodable {
        let id: Int
        let buildNumber: String?
        let status: String?
        let result: String?
        let queueTime: String?
        let startTime: String?
        let finishTime: String?
        let sourceBranch: String?
        let sourceVersion: String?
        let definition: Definition?
        let repository: Repo?
        let requestedFor: IdentityRef?
        let links: Links?
        struct Definition: Decodable { let id: Int?; let name: String? }
        struct Repo: Decodable { let name: String? }
        struct Links: Decodable {
            let web: Link?
            struct Link: Decodable { let href: String? }
        }
        enum CodingKeys: String, CodingKey {
            case id, buildNumber, status, result, queueTime, startTime, finishTime
            case sourceBranch, sourceVersion, definition, repository, requestedFor
            case links = "_links"
        }
    }

    private struct AzdoTimeline: Decodable { let records: [Record]?
        struct Record: Decodable {
            let id: String?
            let name: String?
            let type: String?
            let state: String?
            let result: String?
            let order: Int?
            let identifier: String?
            let parentId: String?
            let startTime: String?
            let log: LogRef?
            struct LogRef: Decodable { let id: Int? }
        }
    }

    private struct AzdoLogLines: Decodable { let value: [String]? }

    // MARK: - Commits (Development tab)

    /// Default-branch commits since `since` in every repository of every
    /// project the user can read. One repositories call per project, then
    /// one commits call per repository, fanned out.
    public func getRecentCommits(since: Date, perRepo: Int = 10) async throws -> [RepositoryCommits] {
        let projects = try await listProjects()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let fromDate = formatter.string(from: since)
            .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""

        let repos: [(project: String, repo: GitRepository)] = await withTaskGroup(of: [(String, GitRepository)].self) { group in
            for project in projects {
                let name = project.name
                group.addTask {
                    let list = (try? await self.getRepositories(project: name)) ?? []
                    return list.map { (name, $0) }
                }
            }
            var all: [(String, GitRepository)] = []
            for await batch in group { all.append(contentsOf: batch) }
            return all
        }

        let results: [RepositoryCommits] = await withTaskGroup(of: RepositoryCommits?.self) { group in
            for entry in repos {
                group.addTask {
                    let encodedProject = entry.project.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? entry.project
                    // Over-fetch, then drop pull-request merge commits so a
                    // repository still shows `perRepo` commits that did work.
                    let path = "/_apis/git/repositories/\(entry.repo.id)/commits?searchCriteria.fromDate=\(fromDate)&$top=\(perRepo * 2)&api-version=7.0"
                    guard let response: GitCommitsResponse = try? await self.request("GET", path: path, forProject: encodedProject),
                          let fetched = response.value
                    else { return nil }
                    let commits = Array(fetched.filter {
                        !MergeCommitFilter.isMerge(message: $0.comment ?? "", parentCount: $0.parents?.count)
                    }.prefix(perRepo))
                    guard !commits.isEmpty else { return nil }
                    return RepositoryCommits(
                        source: .azureDevOps,
                        container: entry.project,
                        repository: entry.repo.name,
                        repositoryId: entry.repo.id,
                        webUrl: entry.repo.webUrl ?? "",
                        defaultBranch: entry.repo.defaultBranch.map { $0.replacingOccurrences(of: "refs/heads/", with: "") },
                        commits: commits.map {
                            PullRequestCommit(
                                id: $0.commitId,
                                message: $0.comment ?? "",
                                authorName: $0.author?.name,
                                date: PullRequestDateParser.parse($0.author?.date ?? $0.committer?.date),
                                url: $0.remoteUrl
                            )
                        }
                    )
                }
            }
            var all: [RepositoryCommits] = []
            for await result in group { if let result { all.append(result) } }
            return all
        }
        dbg.info("AzDO getRecentCommits → \(results.count) repos with activity", category: "azdo")
        return results.sorted { $0.latestDate > $1.latestDate }
    }

    /// One commit's message and per-file diffs. Azure DevOps returns paths
    /// and change types but no patch, so each file's text is read at the
    /// commit and at its first parent and diffed locally, the same way the
    /// pull-request viewer does. The bare change list stays as a fallback.
    public func getCommitDetail(repositoryId: String, sha: String, project: String? = nil) async throws -> CommitDetail {
        let encodedProject = project?.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
        async let commitTask: GitCommitRef = request(
            "GET",
            path: "/_apis/git/repositories/\(repositoryId)/commits/\(sha)?api-version=7.0",
            forProject: encodedProject
        )
        async let changesTask: AzdoCommitChanges = request(
            "GET",
            path: "/_apis/git/repositories/\(repositoryId)/commits/\(sha)/changes?$top=500&api-version=7.0",
            forProject: encodedProject
        )
        let commit = try await commitTask
        let changes = try await changesTask
        let list = (changes.changes ?? []).compactMap { change -> CommitChange? in
            guard let path = change.item?.path, change.item?.isFolder != true else { return nil }
            return CommitChange(path: path, changeType: (change.changeType ?? "edit").lowercased())
        }

        let fileCap = 40
        let parent = commit.parents?.first
        let diffed: [(Int, DiffFile)] = await withTaskGroup(of: (Int, DiffFile)?.self) { group in
            for (index, change) in list.prefix(fileCap).enumerated() {
                group.addTask {
                    let type = change.changeType
                    let old: String? = (type.contains("add") || parent == nil) ? nil
                        : await self.itemContent(repo: repositoryId, path: change.path, commit: parent!, project: encodedProject)
                    let new: String? = type.contains("delete") ? nil
                        : await self.itemContent(repo: repositoryId, path: change.path, commit: sha, project: encodedProject)
                    // Nothing readable on either side (binary, too large): leave it to the change list.
                    guard old != nil || new != nil else { return nil }
                    let name = change.path.hasPrefix("/") ? String(change.path.dropFirst()) : change.path
                    var file = DiffBuilder.build(fileName: name, old: old ?? "", new: new ?? "")
                    if type.contains("delete") { file.newPath = "/dev/null" }
                    return (index, file)
                }
            }
            var out: [(Int, DiffFile)] = []
            for await result in group { if let result { out.append(result) } }
            return out
        }
        let files = diffed.sorted { $0.0 < $1.0 }.map(\.1)

        return CommitDetail(
            message: commit.comment ?? "",
            files: files,
            changes: list,
            additions: changes.changeCounts?["Add"] ?? 0,
            deletions: changes.changeCounts?["Delete"] ?? 0,
            truncated: list.count > fileCap
        )
    }

    private struct AzdoCommitChanges: Decodable {
        let changeCounts: [String: Int]?
        let changes: [Change]?
        struct Change: Decodable {
            let changeType: String?
            let item: Item?
            struct Item: Decodable {
                let path: String?
                let isFolder: Bool?
            }
        }
    }

    // MARK: - PR review actions (Code section)

    /// Casts the signed-in user's vote on a pull request. Azure DevOps adds
    /// the caller as a reviewer if they were not one already.
    public func votePullRequest(
        repository: String,
        pullRequestId: Int,
        project: String? = nil,
        vote: PullRequestReviewVote
    ) async throws {
        let identity = await currentIdentity()
        guard let reviewerId = identity.id, !reviewerId.isEmpty else {
            throw AzDevOpsError.httpError(code: 401, message: "Could not resolve your Azure DevOps identity to vote.")
        }
        dbg.info("AzDO votePullRequest(\(repository)#\(pullRequestId), vote=\(vote.rawValue))", category: "azdo")
        let encodedRepo = repository.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repository
        let body = try JSONSerialization.data(withJSONObject: ["vote": vote.rawValue])
        let _: GitPullRequestReviewer = try await request(
            "PUT",
            path: "/_apis/git/repositories/\(encodedRepo)/pullRequests/\(pullRequestId)/reviewers/\(reviewerId)?api-version=7.0",
            body: body,
            forProject: project
        )
    }

    public func approve(repository: String, pullRequestId: Int, project: String? = nil) async throws {
        try await votePullRequest(repository: repository, pullRequestId: pullRequestId, project: project, vote: .approved)
    }

    /// "Waiting for author" is the Azure DevOps vote closest to GitHub's
    /// request-changes review.
    public func requestChanges(repository: String, pullRequestId: Int, project: String? = nil) async throws {
        try await votePullRequest(repository: repository, pullRequestId: pullRequestId, project: project, vote: .waitingForAuthor)
    }

    /// Starts a new top-level comment thread on the pull request.
    public func comment(
        repository: String,
        pullRequestId: Int,
        project: String? = nil,
        text: String
    ) async throws {
        dbg.info("AzDO commentOnPullRequest(\(repository)#\(pullRequestId))", category: "azdo")
        let encodedRepo = repository.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repository
        let body = try JSONSerialization.data(withJSONObject: [
            "comments": [["parentCommentId": 0, "content": text, "commentType": 1]],
            "status": 1
        ])
        let _: AzdoThreadEcho = try await request(
            "POST",
            path: "/_apis/git/repositories/\(encodedRepo)/pullRequests/\(pullRequestId)/threads?api-version=7.0",
            body: body,
            forProject: project
        )
    }

    private struct AzdoThreadEcho: Decodable {
        let id: Int?
    }

    /// Flips a pull request between draft and ready for review.
    public func setReady(
        repository: String,
        pullRequestId: Int,
        project: String? = nil,
        ready: Bool
    ) async throws -> GitPullRequest {
        let isDraft = !ready
        dbg.info("AzDO setReady(\(repository)#\(pullRequestId), ready=\(ready))", category: "azdo")
        let encodedRepo = repository.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repository
        let body = try JSONSerialization.data(withJSONObject: ["isDraft": isDraft])
        return try await request(
            "PATCH",
            path: "/_apis/git/repositories/\(encodedRepo)/pullrequests/\(pullRequestId)?api-version=7.0",
            body: body,
            forProject: project
        )
    }

    /// Branch-policy evaluations for the pull request (build, reviewers,
    /// work-item link, comment resolution), normalized to `PullRequestCheck`.
    public func getChecks(
        repository: String,
        pullRequestId: Int,
        project: String? = nil
    ) async throws -> [PullRequestCheck] {
        let encodedRepo = repository.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repository
        let pr: GitPullRequest = try await request(
            "GET",
            path: "/_apis/git/repositories/\(encodedRepo)/pullrequests/\(pullRequestId)?api-version=7.0",
            forProject: project
        )
        guard let projectId = pr.repository?.project?.id else { return [] }
        let artifact = "vstfs:///CodeReview/CodeReviewId/\(projectId)/\(pullRequestId)"
        let encodedArtifact = artifact.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)?
            .replacingOccurrences(of: "/", with: "%2F") ?? artifact
        let response: AzdoPolicyEvaluations = try await request(
            "GET",
            path: "/_apis/policy/evaluations?artifactId=\(encodedArtifact)&api-version=7.0-preview.1",
            forProject: project
        )
        return (response.value ?? []).compactMap { evaluation in
            let configuration = evaluation.configuration
            let name = configuration?.settings?.displayName
                ?? configuration?.type?.displayName
                ?? "Policy"
            let state: PullRequestCheckState
            switch (evaluation.status ?? "").lowercased() {
            case "approved": state = .success
            case "rejected", "broken": state = .failure
            case "queued", "running": state = .pending
            case "notapplicable": state = .skipped
            default: state = .neutral
            }
            return PullRequestCheck(
                name: name,
                state: state,
                detailsUrl: nil,
                isRequired: configuration?.isBlocking ?? false
            )
        }
    }

    private struct AzdoPolicyEvaluations: Decodable {
        let value: [AzdoPolicyEvaluation]?
    }

    private struct AzdoPolicyEvaluation: Decodable {
        let status: String?
        let configuration: Configuration?
        struct Configuration: Decodable {
            let isBlocking: Bool?
            let type: TypeRef?
            let settings: Settings?
            struct TypeRef: Decodable { let displayName: String? }
            struct Settings: Decodable { let displayName: String? }
        }
    }

    public func completePullRequest(
        repository: String,
        pullRequestId: Int,
        project: String? = nil
    ) async throws -> GitPullRequest {
        dbg.info("AzDO completePullRequest(\(repository)#\(pullRequestId))", category: "azdo")
        let encodedRepo = repository.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repository
        let path = "/_apis/git/repositories/\(encodedRepo)/pullrequests/\(pullRequestId)?api-version=7.0"

        let current: GitPullRequest = try await request("GET", path: path, forProject: project)
        guard let commitId = current.lastMergeSourceCommit?.commitId else {
            throw AzDevOpsError.httpError(
                code: 409,
                message: "Azure DevOps has not produced a merge commit for this pull request yet. "
                    + "This usually means it still has conflicts or the merge is still being evaluated."
            )
        }

        let body = try JSONSerialization.data(withJSONObject: [
            "status": "completed",
            "lastMergeSourceCommit": ["commitId": commitId]
        ])
        return try await request("PATCH", path: path, body: body, forProject: project)
    }

    /// List recent commits for a repository (optionally filtered by branch).
    public func getCommits(repositoryId: String, branch: String? = nil, top: Int = 20, project: String? = nil) async throws -> [GitCommitRef] {
        dbg.info("AzDO getCommits(\(repositoryId))", category: "azdo")
        let encodedRepoId = repositoryId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repositoryId
        var path = "/_apis/git/repositories/\(encodedRepoId)/commits?$top=\(top)&api-version=7.0"
        if let branch = branch {
            let encodedBranch = branch.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? branch
            path += "&searchCriteria.itemVersion.version=\(encodedBranch)"
        }
        let response: GitCommitsResponse = try await request(
            "GET",
            path: path,
            forProject: project
        )
        return response.value ?? []
    }

    /// List pull requests for a repository.
    public func getPullRequests(repositoryId: String, status: String = "all", top: Int = 20, project: String? = nil) async throws -> [GitPullRequest] {
        dbg.info("AzDO getPullRequests(\(repositoryId))", category: "azdo")
        let encodedRepoId = repositoryId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repositoryId
        let response: GitPullRequestsResponse = try await request(
            "GET",
            path: "/_apis/git/repositories/\(encodedRepoId)/pullrequests?searchCriteria.status=\(status)&$top=\(top)&api-version=7.0",
            forProject: project
        )
        return response.value ?? []
    }

    // MARK: - My Pull Requests (organization-wide)

    /// Resolve the signed-in user's Azure DevOps identity. Azure DevOps pull
    /// request search criteria key off the identity GUID, not the UPN.
    public func getConnectionData() async throws -> DevOpsConnectionData {
        try await request("GET", path: "/_apis/connectionData?api-version=7.1-preview", orgLevel: true)
    }

    /// Cached identity of the signed-in user. Returns nils if it cannot be resolved,
    /// which pushes `getMyPullRequests` onto its client-side matching fallback.
    public func currentIdentity() async -> DevOpsIdentitySummary {
        if let cached = identityCache { return cached }
        // With no organization there is nothing to ask; TicketsMate never has one.
        guard config.isDevOpsConfigured else {
            return DevOpsIdentitySummary(id: nil, displayName: nil, account: nil)
        }
        do {
            let data = try await getConnectionData()
            let identity = data.authorizedUser ?? data.authenticatedUser
            let summary = DevOpsIdentitySummary(
                id: identity?.id,
                displayName: identity?.displayName,
                account: identity?.accountName
            )
            dbg.info("AzDO identity: id=\(summary.id ?? "nil") account=\(summary.account ?? "nil")", category: "azdo")
            identityCache = summary
            return summary
        } catch {
            dbg.error("AzDO connectionData failed: \(error)", category: "azdo")
            return DevOpsIdentitySummary(id: nil, displayName: nil, account: nil)
        }
    }

    /// The signed-in user's pull requests across **every project** in the
    /// organization, split into "Created by me" and "Assigned to me" the same way
    /// the Azure DevOps web queue does.
    ///
    /// - Parameters:
    ///   - status: `active`, `completed`, `abandoned`, or `all`.
    ///   - topPerQuery: Page size per project query.
    ///   - includeCommentCounts: Fetch each PR's comment threads. One extra
    ///     request per PR, issued concurrently; skip it for a faster first paint.
    public func getMyPullRequests(
        status: String = "active",
        topPerQuery: Int = 100,
        includeCommentCounts: Bool = true
    ) async throws -> PullRequestQueue {
        let identity = await currentIdentity()
        let projects = try await listProjects()
        dbg.info("AzDO getMyPullRequests across \(projects.count) projects (identity=\(identity.id ?? "unresolved"))", category: "azdo")

        var queue = PullRequestQueue()

        // Fan out per project — each project is an independent REST call.
        let perProject = await withTaskGroup(of: [UnifiedPullRequest].self) { group in
            for project in projects {
                group.addTask {
                    await self.pullRequestsForProject(project.name, identity: identity, status: status, top: topPerQuery)
                }
            }
            var all: [UnifiedPullRequest] = []
            for await result in group { all.append(contentsOf: result) }
            return all
        }

        for pr in perProject { queue.insert(pr) }

        if includeCommentCounts, !queue.pullRequests.isEmpty {
            queue.pullRequests = await withThreadActivity(queue.pullRequests)
        }

        dbg.info("AzDO getMyPullRequests → \(queue.pullRequests.count) PRs", category: "azdo")
        return queue
    }

    /// Fetch one project's slice of the queue. Never throws — a project the user
    /// cannot read should not sink the whole queue.
    /// Every active pull request in every project the user can read — the
    /// Code section's "In my repositories" rows. PRs the user created or
    /// reviews keep those relations; the rest carry `.organization`.
    public func getAllActivePullRequests(topPerProject: Int = 100) async throws -> PullRequestQueue {
        var queue = try await getMyPullRequests(status: "active", topPerQuery: topPerProject)
        let projects = try await listProjects()

        let perProject = await withTaskGroup(of: [UnifiedPullRequest].self) { group in
            for project in projects {
                let name = project.name
                group.addTask {
                    let all = await self.fetchProjectPullRequests(name, criteria: "", status: "active", top: topPerProject)
                    return all.compactMap { self.mapPullRequest($0, project: name, relation: .organization) }
                }
            }
            var collected: [UnifiedPullRequest] = []
            for await batch in group { collected.append(contentsOf: batch) }
            return collected
        }

        // Only PRs the personal queue did not already place get the broad
        // relation; `insert` unions relations, so re-inserting a known PR
        // would wrongly tag it as both mine and merely organizational.
        let known = Set(queue.pullRequests.map(\.id))
        var additions = perProject.filter { !known.contains($0.id) }
        if !additions.isEmpty {
            additions = await withThreadActivity(additions)
            for pr in additions { queue.insert(pr) }
        }
        dbg.info("AzDO getAllActivePullRequests → \(queue.pullRequests.count) PRs", category: "azdo")
        return queue
    }

    private func pullRequestsForProject(
        _ projectName: String,
        identity: DevOpsIdentitySummary,
        status: String,
        top: Int
    ) async -> [UnifiedPullRequest] {
        var byId: [Int: UnifiedPullRequest] = [:]

        func absorb(_ prs: [GitPullRequest], relation: PullRequestRelation) {
            for pr in prs {
                guard let unified = mapPullRequest(pr, project: projectName, relation: relation) else { continue }
                if var existing = byId[pr.pullRequestId] {
                    existing.relations.insert(relation)
                    byId[pr.pullRequestId] = existing
                } else {
                    byId[pr.pullRequestId] = unified
                }
            }
        }

        if let identityId = identity.id, !identityId.isEmpty {
            let encodedId = identityId.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlQueryAllowed) ?? identityId
            async let created = fetchProjectPullRequests(projectName, criteria: "&searchCriteria.creatorId=\(encodedId)", status: status, top: top)
            async let reviewing = fetchProjectPullRequests(projectName, criteria: "&searchCriteria.reviewerId=\(encodedId)", status: status, top: top)
            absorb(await created, relation: .createdByMe)
            absorb(await reviewing, relation: .assignedToMe)
        } else {
            // Identity GUID unavailable — pull the project's PRs and match on the
            // account name we do know.
            let all = await fetchProjectPullRequests(projectName, criteria: "", status: status, top: top)
            let mine = all.filter { matchesMe($0.createdBy, identity: identity) }
            let reviewing = all.filter { pr in
                (pr.reviewers ?? []).contains { reviewer in
                    reviewer.isContainer != true && matchesReviewer(reviewer, identity: identity)
                }
            }
            absorb(mine, relation: .createdByMe)
            absorb(reviewing, relation: .assignedToMe)
        }

        return Array(byId.values)
    }

    /// One PR search against one project. Swallows failures — a project the user
    /// cannot read should not sink the whole queue.
    private func fetchProjectPullRequests(
        _ projectName: String,
        criteria: String,
        status: String,
        top: Int
    ) async -> [GitPullRequest] {
        let encodedProject = projectName.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlPathAllowed) ?? projectName
        do {
            let response: GitPullRequestsResponse = try await request(
                "GET",
                path: "/_apis/git/pullrequests?searchCriteria.status=\(status)\(criteria)&$top=\(top)&api-version=7.0",
                forProject: encodedProject
            )
            return response.value ?? []
        } catch {
            dbg.debug("AzDO PR query failed for \(projectName): \(error)", category: "azdo")
            return []
        }
    }

    private func matchesMe(_ ref: IdentityRef?, identity: DevOpsIdentitySummary) -> Bool {
        guard let ref else { return false }
        if let id = identity.id, let refId = ref.id, id.caseInsensitiveCompare(refId) == .orderedSame { return true }
        if let account = identity.account, let unique = ref.uniqueName,
           account.caseInsensitiveCompare(unique) == .orderedSame { return true }
        if let name = identity.displayName, let display = ref.displayName,
           name.caseInsensitiveCompare(display) == .orderedSame { return true }
        return false
    }

    private func matchesReviewer(_ reviewer: GitPullRequestReviewer, identity: DevOpsIdentitySummary) -> Bool {
        matchesMe(IdentityRef(displayName: reviewer.displayName, uniqueName: reviewer.uniqueName, id: reviewer.id), identity: identity)
    }

    /// Convert an Azure DevOps PR into the unified shape. Returns nil if the
    /// payload is missing the repository context needed to build a web URL.
    private func mapPullRequest(_ pr: GitPullRequest, project: String, relation: PullRequestRelation) -> UnifiedPullRequest? {
        guard let repo = pr.repository?.name else { return nil }
        let projectName = pr.repository?.project?.name ?? project

        let state: PullRequestState
        if pr.isDraft == true {
            state = .draft
        } else {
            switch pr.status?.lowercased() {
            case "completed":  state = .merged
            case "abandoned":  state = .closed
            default:           state = .open
            }
        }

        let reviewers: [PullRequestReviewer] = (pr.reviewers ?? [])
            .filter { $0.isContainer != true }
            .map {
                PullRequestReviewer(
                    id: $0.id ?? $0.displayName ?? UUID().uuidString,
                    displayName: $0.displayName ?? $0.uniqueName ?? "Unknown",
                    vote: .fromAzureDevOps($0.vote),
                    isRequired: $0.isRequired ?? false
                )
            }

        return UnifiedPullRequest(
            source: .azureDevOps,
            number: pr.pullRequestId,
            title: pr.title ?? "(untitled)",
            authorName: pr.createdBy?.displayName ?? pr.createdBy?.uniqueName ?? "Unknown",
            container: projectName,
            repository: repo,
            sourceBranch: pr.sourceBranch ?? "",
            targetBranch: pr.targetBranch ?? "",
            createdAt: PullRequestDateParser.parse(pr.creationDate),
            updatedAt: PullRequestDateParser.parse(pr.closedDate), // refined by thread enrichment
            state: state,
            hasConflicts: pr.hasConflicts,
            reviewers: reviewers,
            webUrl: Self.pullRequestWebUrl(orgUrl: orgUrl, project: projectName, repository: repo, pullRequestId: pr.pullRequestId),
            relations: [relation]
        )
    }

    /// Comment threads carry both the count the queue displays and the only
    /// "last touched" signal the PR list endpoint omits. One concurrent request
    /// per PR fills in both.
    private func withThreadActivity(_ prs: [UnifiedPullRequest]) async -> [UnifiedPullRequest] {
        let summaries = await withTaskGroup(of: (String, ThreadActivity)?.self) { group in
            for pr in prs where pr.source == .azureDevOps {
                group.addTask {
                    guard let activity = await self.threadActivity(pr) else { return nil }
                    return (pr.id, activity)
                }
            }
            var collected: [String: ThreadActivity] = [:]
            for await result in group {
                if let (id, activity) = result { collected[id] = activity }
            }
            return collected
        }

        return prs.map { pr in
            guard let activity = summaries[pr.id] else { return pr }
            var enriched = pr
            enriched.commentCount = activity.commentThreadCount
            enriched.updatedAt = activity.lastActivity
            enriched.recentComments = activity.recentComments
            return enriched
        }
    }

    private struct ThreadActivity {
        let commentThreadCount: Int
        let lastActivity: Date?
        let recentComments: [PullRequestComment]
    }

    /// Human comment threads on a PR and when they were last touched. System
    /// threads (the "added reviewer", "updated branch" noise) are excluded, which
    /// is what makes the count match the one Azure DevOps shows in its queue.
    private func threadActivity(_ pr: UnifiedPullRequest) async -> ThreadActivity? {
        let encodedProject = pr.container.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlPathAllowed) ?? pr.container
        let encodedRepo = pr.repository.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlPathAllowed) ?? pr.repository
        do {
            let response: GitPullRequestThreadsResponse = try await request(
                "GET",
                path: "/_apis/git/repositories/\(encodedRepo)/pullRequests/\(pr.number)/threads?api-version=7.0",
                forProject: encodedProject
            )
            let threads = (response.value ?? []).filter { $0.isDeleted != true }

            let commentThreads = threads.filter { thread in
                (thread.comments ?? []).contains {
                    $0.isDeleted != true && ($0.commentType ?? "text").lowercased() != "system"
                }
            }

            // Every thread counts toward "last touched", including system ones —
            // a pushed commit or a reviewer change is real activity.
            let lastActivity = threads
                .compactMap { PullRequestDateParser.parse($0.lastUpdatedDate ?? $0.publishedDate) }
                .max()

            var recent: [PullRequestComment] = []
            for thread in commentThreads {
                for comment in thread.comments ?? [] where comment.isDeleted != true {
                    guard (comment.commentType ?? "text").lowercased() != "system" else { continue }
                    let body = (comment.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !body.isEmpty else { continue }
                    var link = pr.webUrl
                    if let threadId = thread.id { link += "?discussionId=\(threadId)" }
                    recent.append(PullRequestComment(
                        id: "\(thread.id ?? 0):\(comment.id ?? 0)",
                        authorName: comment.author?.displayName ?? "unknown",
                        body: body,
                        date: PullRequestDateParser.parse(comment.publishedDate),
                        isSystem: false,
                        url: link
                    ))
                }
            }
            recent.sort { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }

            return ThreadActivity(
                commentThreadCount: commentThreads.count,
                lastActivity: lastActivity,
                recentComments: Array(recent.prefix(8))
            )
        } catch {
            return nil
        }
    }

    /// Web URL for a pull request, e.g.
    /// `https://azure-devops.example.com/org/Platform/_git/ReportMate/pullrequest/4821`.
    public static func pullRequestWebUrl(orgUrl: String, project: String, repository: String, pullRequestId: Int) -> String {
        let encodedProject = project.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? project
        let encodedRepo = repository.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? repository
        return "\(orgUrl)/\(encodedProject)/_git/\(encodedRepo)/pullrequest/\(pullRequestId)"
    }

    /// Add an artifact link (commit, branch, PR, etc.) to a work item using JSON Patch.
    /// - Parameters:
    ///   - workItemId: The work item ID.
    ///   - artifactUri: The `vstfs:///` URI for the artifact.
    ///   - linkName: Display name for the link (e.g., "Fixed in Commit").
    ///   - comment: Optional comment for the link.
    public func addWorkItemArtifactLink(workItemId: Int, artifactUri: String, linkName: String, comment: String? = nil) async throws -> WorkItem? {
        dbg.info("AzDO addWorkItemArtifactLink(\(workItemId)) → \(artifactUri)", category: "azdo")

        var attributes: [String: Any] = ["name": linkName]
        if let comment = comment {
            attributes["comment"] = comment
        }

        let ops: [[String: Any]] = [
            [
                "op": "add",
                "path": "/relations/-",
                "value": [
                    "rel": "ArtifactLink",
                    "url": artifactUri,
                    "attributes": attributes
                ] as [String: Any]
            ]
        ]

        let body = try JSONSerialization.data(withJSONObject: ops)
        let item: WorkItem = try await request(
            "PATCH",
            path: "/_apis/wit/workitems/\(workItemId)?api-version=7.0",
            body: body,
            contentType: "application/json-patch+json",
            orgLevel: true
        )
        return item
    }

    /// Build an AzDO artifact URI for a Git commit.
    public static func commitArtifactUri(projectId: String, repositoryId: String, commitId: String) -> String {
        "vstfs:///Git/Commit/\(projectId)%2F\(repositoryId)%2F\(commitId)"
    }

    /// Build an AzDO artifact URI for a Git branch (ref).
    public static func branchArtifactUri(projectId: String, repositoryId: String, branchName: String) -> String {
        let encodedBranch = "GB\(branchName)".addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "GB\(branchName)"
        return "vstfs:///Git/Ref/\(projectId)%2F\(repositoryId)%2F\(encodedBranch)"
    }

    /// Build an AzDO artifact URI for a Pull Request.
    public static func pullRequestArtifactUri(projectId: String, repositoryId: String, pullRequestId: Int) -> String {
        "vstfs:///Git/PullRequestId/\(projectId)%2F\(repositoryId)%2F\(pullRequestId)"
    }
}

// MARK: - Error

public enum AzDevOpsError: Error, LocalizedError {
    case notLoggedIn
    case forbidden(message: String)
    case httpError(code: Int, message: String)
    case invalidUrl(String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .forbidden:
            return "Azure DevOps denied access to this item. Your sign-in is valid but lacks permission for it."
        case .notLoggedIn:
            return "Not authenticated to Azure DevOps. SSO login required."
        case .httpError(let code, let message):
            return "Azure DevOps API error (\(code)): \(message)"
        case .invalidUrl(let path):
            return "Invalid API URL: \(path)"
        case .invalidResponse:
            return "Invalid response from Azure DevOps API"
        }
    }
}

// MARK: - REST API Project Model

public struct DevOpsProject: Decodable, Sendable {
    public let id: String
    public let name: String
    public let state: String?
}

// MARK: - Helpers

extension Array where Element == Int {
    func chunked(into size: Int) -> [[Int]] {
        stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}
