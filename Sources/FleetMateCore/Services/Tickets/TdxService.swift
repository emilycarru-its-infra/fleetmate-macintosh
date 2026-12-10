import Foundation
import Alamofire

/// Why a TDX call couldn't be made at all.
public enum TdxAuthError: LocalizedError {
    /// No usable credential. With the service account gone, this means SSO
    /// hasn't completed — every call used to return an empty list instead,
    /// which read as "TeamDynamix has no tickets" and hid the real cause.
    case notAuthenticated

    public var errorDescription: String? {
        switch self {
        case .notAuthenticated:
            return "Not signed in to TeamDynamix. Sign in with SSO to load tickets."
        }
    }
}

/// Why an image in a feed entry could not be shown.
public enum TdxBodyImageError: LocalizedError {
    case refused(URL)
    case notAnImage(URL)
    case tooLarge(URL)

    public var errorDescription: String? {
        switch self {
        case .refused: return "Only https images from public hosts are loaded."
        case .notAnImage: return "The server did not return an image."
        case .tooLarge: return "The image is larger than the app will load."
        }
    }
}

/// A flag set from a network callback and read after the stream ends.
private final class OneWayFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// TeamDynamix (TDX) service for ticket management
/// Uses JWT authentication via SSO, username/password, or BEID
public class TdxService {
    private let config: FleetMateConfig
    private let session: Session
    private var cachedToken: String?
    private var tokenExpiry: Date = .distantPast
    
    // SSO authentication state
    private var ssoToken: String?
    private var ssoTokenExpiry: Date = .distantPast
    private var ssoUserId: String?
    private var ssoUserName: String?

    // Cookie-based SSO (when JWT is unavailable)
    private var ssoCookies: [HTTPCookie]?
    private var cookieSession: Session?
    /// The test override, kept so the anonymous image session uses it too.
    private let imageSessionConfiguration: URLSessionConfiguration?

    /// Why the last SSO sign-in was refused, when its identity could not be
    /// confirmed as the signed-in user's. While set, no credential is offered at all — not the service
    /// account either — until a sign-in as the right person succeeds.
    public private(set) var refusedSsoReason: String?

    // Reference data caches
    private var statusCache: [Int: String] = [:]
    private var typeCache: [Int: String] = [:]
    private var priorityCache: [Int: String] = [:]
    private var formCache: [(id: Int, name: String)] = []
    private var sourceCache: [TdxLookupItem] = []
    private var accountCache: [TdxLookupItem] = []
    private var groupCache: [TdxLookupItem] = []
    private var serviceCache: [TdxLookupItem] = []
    private var refDataExpiry: Date = .distantPast
    private var eligibleCache: [String: (items: [TdxEligibleAssignment], expiry: Date)] = [:]
    private let cacheDuration: TimeInterval

    public var isConfigured: Bool {
        return config.isTdxConfigured
    }

    public var baseUrl: String {
        let raw = (config.tdxBaseUrl ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // Auto-append /TDWebApi if the URL is just the hostname (no API path)
        if !raw.isEmpty && !raw.contains("/TDWebApi") && !raw.hasSuffix("/api") {
            return "\(raw)/TDWebApi"
        }
        return raw
    }

    public var ticketInboxEndpoint: String { config.tdxTicketsUrl() }
    
    /// Returns true if SSO authentication is active and valid
    public var isSsoAuthenticated: Bool {
        guard let token = ssoToken, !token.isEmpty else { return false }
        return Date() < ssoTokenExpiry
    }

    /// True when the held SSO token is a real API JWT rather than a marker for
    /// a scraped web session. Only a JWT can be sent as a Bearer credential.
    public var hasUserJwt: Bool {
        guard let token = ssoToken, Date() < ssoTokenExpiry else { return false }
        return token.hasPrefix("eyJ") && token.split(separator: ".").count == 3
    }

    /// True when SSO produced a signed-in web session instead of a JWT.
    ///
    /// Cookie auth is just as much the operator's own identity as a JWT is —
    /// the credential rides on `cookieSession` rather than an Authorization
    /// header, which is the only difference that matters here.
    public var hasUserCookieSession: Bool {
        guard let token = ssoToken, Date() < ssoTokenExpiry else { return false }
        return token == Self.cookieAuthMarker && cookieSession != nil
    }

    /// Who writes will be attributed to: the signed-in person, or the service
    /// account. Surfaced so the UI can say which, rather than implying one.
    public var actingIdentityIsUser: Bool { hasUserJwt || hasUserCookieSession }

    /// Stands in for a token when the session is carried by cookies.
    static let cookieAuthMarker = "cookie-auth"
    
    /// The authenticated SSO user's display name
    public var authenticatedUserName: String? {
        return isSsoAuthenticated ? ssoUserName : nil
    }
    
    /// The authenticated SSO user's ID
    public var authenticatedUserId: String? {
        return isSsoAuthenticated ? ssoUserId : nil
    }
    
    /// Returns true if SSO authentication is required based on config
    public var requiresSsoLogin: Bool {
        let method = config.tdxAuthMethod
        switch method {
        case .browserSSO:
            return !isSsoAuthenticated
        case .auto:
            // SSO preferred, but can fall back to service account
            return false
        case .serviceAccount, .userPassword:
            return false
        }
    }
    
    /// Returns true if SSO should be attempted (based on config)
    public var shouldAttemptSso: Bool {
        let method = config.tdxAuthMethod
        return method == .browserSSO || method == .auto
    }

    /// - Parameter sessionConfiguration: Overrides the default URLSession setup.
    ///   Tests pass a configuration carrying a stub `URLProtocol` so every call
    ///   below runs its real code path without reaching the network.
    public init(config: FleetMateConfig, sessionConfiguration: URLSessionConfiguration? = nil) {
        self.config = config
        self.imageSessionConfiguration = sessionConfiguration
        self.cacheDuration = TimeInterval(config.cacheMinutes * 60)

        let configuration = sessionConfiguration ?? {
            let c = URLSessionConfiguration.default
            c.timeoutIntervalForRequest = 60
            return c
        }()
        self.session = Session(configuration: configuration, activityService: "Tickets")
    }
    
    // MARK: - SSO Authentication
    
    /// Set SSO token from external SSO login flow
    public func setSsoToken(_ token: String, expiry: Date, userId: String? = nil, userName: String? = nil) {
        self.ssoToken = token
        self.ssoTokenExpiry = expiry
        self.ssoUserId = userId
        self.ssoUserName = userName
        self.refusedSsoReason = nil
    }

    /// Set SSO cookies for cookie-based auth (when JWT is unavailable)
    public func setSsoCookies(_ cookies: [HTTPCookie], userName: String? = nil, expiry: Date? = nil) {
        self.ssoCookies = cookies
        self.ssoUserName = userName
        self.refusedSsoReason = nil
        self.ssoTokenExpiry = expiry ?? Date().addingTimeInterval(23 * 60 * 60) // 23h
        self.ssoToken = "cookie-auth" // marker so SSO appears valid

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.httpCookieAcceptPolicy = .always
        configuration.httpShouldSetCookies = true
        configuration.httpCookieStorage = HTTPCookieStorage.shared
        for cookie in cookies {
            configuration.httpCookieStorage?.setCookie(cookie)
        }
        self.cookieSession = Session(configuration: configuration, activityService: "Tickets")
    }

    /// Clear SSO authentication state
    public func clearSsoToken() {
        self.ssoToken = nil
        self.ssoTokenExpiry = .distantPast
        self.ssoUserId = nil
        self.ssoUserName = nil
        self.ssoCookies = nil
        self.cookieSession = nil
    }

    /// Refuse SSO because the session's identity failed the check: drop
    /// every held credential and stop offering any, service account included.
    public func refuseSso(reason: String) {
        clearSsoToken()
        cachedToken = nil
        tokenExpiry = .distantPast
        refusedSsoReason = reason
    }

    // MARK: - Shared session

    /// Reads the session saved in the keychain, which the app window and the
    /// background helper share. Nil (the default) turns reloading off — a
    /// build run from outside /Applications, or a test.
    public var sharedSessionLoader: (() -> TdxSessionCache?)?
    /// The address a shared session must be verified for to be adopted.
    public var sharedSessionUpn: String?
    /// Called after a shared session replaced the one held in memory.
    public var onSharedSessionAdopted: ((TdxSessionCache) -> Void)?
    private var lastSharedReload: Date = .distantPast

    /// When the held user session expires, or nil when there is none.
    public var userSessionExpiry: Date? {
        guard let token = ssoToken, !token.isEmpty, ssoTokenExpiry > .distantPast else { return nil }
        return ssoTokenExpiry
    }

    /// True when a user session is held with at least `margin` left.
    public func hasUsableUserSession(now: Date = Date(),
                                     margin: TimeInterval = TdxRenewalSchedule.standard.expiryMargin) -> Bool {
        guard let token = ssoToken, !token.isEmpty else { return false }
        return ssoTokenExpiry > now.addingTimeInterval(margin)
    }

    /// Adopt the shared session when it is good and outlasts the one held
    /// here — the other process may have renewed it. Throttled to one
    /// keychain read every few seconds unless `force` is set.
    @discardableResult
    public func reloadSharedSession(now: Date = Date(), force: Bool = false) -> Bool {
        guard refusedSsoReason == nil, let loader = sharedSessionLoader else { return false }
        guard force || now.timeIntervalSince(lastSharedReload) >= 5 else { return false }
        lastSharedReload = now
        guard let cached = loader() else { return false }
        guard cached.isAdoptable(expectedUpn: sharedSessionUpn, baseUrl: config.tdxBaseUrl, now: now) else {
            return false
        }
        if hasUsableUserSession(now: now), cached.expiry <= ssoTokenExpiry { return false }

        if cached.token.hasPrefix("eyJ"), cached.token.split(separator: ".").count == 3 {
            setSsoToken(cached.token, expiry: cached.expiry, userId: cached.userId, userName: cached.userName)
        } else {
            let cookies = cached.cookies.compactMap(\.httpCookie)
            guard !cookies.isEmpty else { return false }
            for cookie in cookies { HTTPCookieStorage.shared.setCookie(cookie) }
            setSsoCookies(cookies, userName: cached.userName, expiry: cached.expiry)
        }
        dbg.info("TDX adopted the shared session (expires in \(Int(cached.expiry.timeIntervalSince(now)))s)", category: "tdx-auth")
        onSharedSessionAdopted?(cached)
        return true
    }

    // MARK: - Authentication

    private func getAccessToken() async throws -> String? {
        let authMethod = config.tdxAuthMethod
        if let reason = refusedSsoReason {
            dbg.warn("TDX sign-in refused, no credential offered: \(reason)", category: "tdx-auth")
            return nil
        }
        // The other process may hold a newer session than this one: the
        // helper renews on its own schedule. Read it before deciding there
        // is no credential.
        if !hasUsableUserSession() {
            reloadSharedSession()
        }
        dbg.debug("TDX getAccessToken (method=\(authMethod), ssoValid=\(ssoToken != nil && Date() < ssoTokenExpiry))", category: "tdx-auth")
        
        // Prefer the signed-in operator's own session whenever we hold one,
        // including under `.auto`. Writes are then attributed to the person who
        // made them instead of the API service account.
        //
        // This used to be browser-SSO-only, because the "SSO token" could be a
        // value scraped from a TDNext web session, and the API answers 400 to
        // that as a Bearer credential. So the two shapes worth having are
        // checked by name rather than by "is non-empty": a real JWT from
        // `/api/auth/loginsso`, and a cookie session. Anything else still falls
        // through. See the TDX auth-ceiling notes.
        if hasUserJwt {
            dbg.info("TDX using SSO user token (expires in \(Int(ssoTokenExpiry.timeIntervalSinceNow))s)", category: "tdx-auth")
            return ssoToken
        }

        // A cookie session is the operator too. Dropping through to the service
        // account here is what made an interactive sign-in appear to succeed
        // and then post every comment as "Inventory API Automations" anyway.
        if hasUserCookieSession {
            dbg.info("TDX using SSO cookie session (expires in \(Int(ssoTokenExpiry.timeIntervalSinceNow))s)", category: "tdx-auth")
            return ssoToken
        }

        if authMethod == .browserSSO {
            // Explicitly opted into acting as yourself — falling back to the
            // service account here would silently misattribute every write.
            if let token = ssoToken, !token.isEmpty, Date() < ssoTokenExpiry {
                dbg.info("TDX using SSO session token", category: "tdx-auth")
                return token
            }
            dbg.warn("TDX browserSSO required but no valid SSO token", category: "tdx-auth")
            return nil
        }
        
        // Check cached service account / password token
        if let token = cachedToken, Date() < tokenExpiry {
            dbg.debug("TDX using cached service token", category: "tdx-auth")
            return token
        }
        
        // For SSO-only mode, don't fall back to service account
        if authMethod == .browserSSO {
            return nil
        }

        // Try admin login first (BEID + WebServicesKey)
        if authMethod == .serviceAccount || authMethod == .auto {
            if let beid = config.tdxBeid, let webServicesKey = config.tdxWebServicesKey,
               !beid.isEmpty, !webServicesKey.isEmpty {
                dbg.info("TDX trying admin login (BEID)", category: "tdx-auth")
                let loginUrl = "\(baseUrl)/api/auth/loginadmin"
                let body: [String: String] = [
                    "BEID": beid,
                    "WebServicesKey": webServicesKey
                ]

                if let token = try? await authenticate(url: loginUrl, body: body) {
                    cachedToken = token
                    tokenExpiry = Date().addingTimeInterval(23 * 60 * 60) // 23 hours
                    dbg.info("TDX admin login OK (\(token.count) chars)", category: "tdx-auth")
                    return token
                } else {
                    dbg.warn("TDX admin login failed", category: "tdx-auth")
                }
            }
        }

        // Fallback to regular login (if configured for password auth)
        if authMethod == .userPassword || authMethod == .auto {
            guard let username = config.tdxUsername, let password = config.tdxPassword,
                  !username.isEmpty, !password.isEmpty else {
                dbg.warn("TDX credentials not configured", category: "tdx-auth")
                return nil
            }

            let loginUrl = "\(baseUrl)/api/auth/login"
            let body: [String: String] = [
                "UserName": username,
                "Password": password
            ]

            if let token = try? await authenticate(url: loginUrl, body: body) {
                cachedToken = token
                tokenExpiry = Date().addingTimeInterval(23 * 60 * 60)
                return token
            }
        }

        return nil
    }

    private func authenticate(url: String, body: [String: String]) async throws -> String? {
        return try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, method: .post, parameters: body, encoding: JSONEncoding.default)
                .validate()
                .responseString { response in
                    switch response.result {
                    case .success(let token):
                        let cleanToken = token.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                        continuation.resume(returning: cleanToken)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
        }
    }

    private func headers() async -> HTTPHeaders? {
        guard let token = try? await getAccessToken() else { return nil }
        if token == "cookie-auth" {
            // Cookie-based auth — cookies are on the session, no Bearer needed
            return [
                "Content-Type": "application/json",
                "Accept": "application/json"
            ]
        }
        return [
            "Authorization": "Bearer \(token)",
            "Content-Type": "application/json"
        ]
    }

    /// The Alamofire session to use — cookie session when available, otherwise default
    private var activeSession: Session {
        cookieSession ?? session
    }

    // MARK: - Ticket workflows

    /// Bind workflow requests directly to the operator's session. Calling the
    /// general auth resolver after an expiry check could choose a service
    /// account if SSO expires while that async resolver is being scheduled.
    private func workflowHeaders() throws -> HTTPHeaders {
        guard refusedSsoReason == nil else { throw TdxAuthError.notAuthenticated }
        if !hasUsableUserSession() { reloadSharedSession() }
        if let token = ssoToken, Date() < ssoTokenExpiry,
           token.hasPrefix("eyJ"), token.split(separator: ".").count == 3 {
            return ["Authorization": "Bearer \(token)", "Content-Type": "application/json"]
        }
        if hasUserCookieSession {
            return ["Content-Type": "application/json", "Accept": "application/json"]
        }
        throw TdxAuthError.notAuthenticated
    }

    public func getWorkflow(ticketId: Int) async throws -> TdxWorkflow? {
        let headers = try workflowHeaders()
        return try await workflowResponse(activeSession.request(
            config.tdxTicketsUrl("\(ticketId)/workflow"), headers: headers), as: TdxWorkflow?.self)
    }

    public func getWorkflowActions(ticketId: Int, stepId: UUID) async throws -> [TdxWorkflowAction] {
        let headers = try workflowHeaders()
        let actions = try await workflowResponse(activeSession.request(
            config.tdxTicketsUrl("\(ticketId)/workflow/actions"),
            parameters: ["stepId": stepId.uuidString], headers: headers), as: [TdxWorkflowAction]?.self)
        return actions ?? []
    }

    @discardableResult
    public func performWorkflowAction(ticketId: Int, request: TdxWorkflowActionRequest) async throws -> TdxWorkflowActionResult {
        let headers = try workflowHeaders()
        let result = try await workflowResponse(activeSession.request(
            config.tdxTicketsUrl("\(ticketId)/workflow/approve"), method: .post,
            parameters: request, encoder: JSONParameterEncoder.default, headers: headers),
            as: TdxWorkflowActionResult.self)
        try result.validate()
        return result
    }

    /// Replacing a workflow is one PUT, never a remove followed by an assign.
    public func assignWorkflow(ticketId: Int, definitionId: Int, expected: TdxWorkflow?) async throws {
        guard definitionId > 0 else { throw TdxWorkflowError.actionFailed("Choose a workflow first.") }
        let current = try await getWorkflow(ticketId: ticketId)
        guard current == expected else {
            throw TdxWorkflowError.actionFailed("The workflow changed while this window was open. Close it and review the current workflow.")
        }
        let headers = try workflowHeaders()
        let updated = try await workflowResponse(activeSession.request(
            config.tdxTicketsUrl("\(ticketId)/workflow"), method: .put,
            parameters: ["newWorkflowId": String(definitionId), "allowRemoveExisting": expected == nil ? "false" : "true"],
            encoding: URLEncoding.queryString, headers: headers), as: TdxTicket.self)
        guard updated.id == ticketId else {
            throw TdxWorkflowError.actionFailed("The server response could not be verified. Refresh the ticket before trying again.")
        }
    }

    public func getTicketTasks(ticketId: Int, eligiblePredecessorsOnly: Bool = false) async throws -> [TdxTicketTask] {
        let headers = try workflowHeaders()
        let tasks = try await workflowResponse(activeSession.request(
            config.tdxTicketsUrl("\(ticketId)/tasks"),
            parameters: eligiblePredecessorsOnly ? ["isEligiblePredecessor": "true"] : nil,
            headers: headers), as: [TdxTicketTask]?.self) ?? []
        guard tasks.allSatisfy({ $0.ticketId == ticketId && $0.id > 0 }) else {
            throw TdxWorkflowError.actionFailed("The server returned tasks for a different ticket. Refresh and try again.")
        }
        return tasks
    }

    public func getTicketTask(ticketId: Int, taskId: Int) async throws -> TdxTicketTask {
        let headers = try workflowHeaders()
        let task = try await workflowResponse(activeSession.request(
            config.tdxTicketsUrl("\(ticketId)/tasks/\(taskId)"), headers: headers), as: TdxTicketTask.self)
        guard task.id == taskId && task.ticketId == ticketId else {
            throw TdxWorkflowError.actionFailed("The task is no longer available on this ticket.")
        }
        return task
    }

    public func getTicketTaskFeed(ticketId: Int, taskId: Int) async throws -> [TdxFeedEntry] {
        let headers = try workflowHeaders()
        return try await workflowResponse(activeSession.request(
            config.tdxTicketsUrl("\(ticketId)/tasks/\(taskId)/feed"), headers: headers), as: [TdxFeedEntry]?.self) ?? []
    }

    public func getTaskGroups() async throws -> [TdxLookupItem] {
        let headers = try workflowHeaders()
        let body: [String: Any] = ["IsActive": true, "MaxResults": 1000]
        let groups = try await workflowResponse(activeSession.request(
            config.tdxGlobalUrl("groups/search"), method: .post,
            parameters: body, encoding: JSONEncoding.default, headers: headers), as: [TdxGroupItem]?.self) ?? []
        return lookupItems(groups.map { ($0.id, $0.name) })
    }

    public func searchTaskPeople(searchText: String) async throws -> [TdxPerson] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let headers = try workflowHeaders()
        return try await workflowResponse(activeSession.request(
            config.tdxPeopleUrl("lookup"), parameters: ["searchText": query, "maxResults": "10"],
            headers: headers), as: [TdxPerson]?.self) ?? []
    }

    public func getTaskFeedReplies(entryId: Int) async throws -> [TdxFeedEntry] {
        let headers = try workflowHeaders()
        let entry = try await workflowResponse(activeSession.request(
            config.tdxGlobalUrl("feed/\(entryId)"), headers: headers), as: TdxFeedEntry.self)
        guard entry.id == entryId else { throw TdxWorkflowError.actionFailed("The activity entry is no longer available.") }
        return entry.replyList
    }

    @discardableResult
    public func createTicketTask(ticketId: Int, values: TdxTaskValues) async throws -> TdxTicketTask {
        try values.validate()
        let headers = try workflowHeaders()
        let task = try await workflowResponse(activeSession.request(
            config.tdxTicketsUrl("\(ticketId)/tasks"), method: .post,
            parameters: values, encoder: JSONParameterEncoder.default, headers: headers), as: TdxTicketTask.self)
        guard task.ticketId == ticketId && task.id > 0 && task.isStandard else {
            throw TdxWorkflowError.actionFailed("The created task response could not be verified. Refresh before trying again.")
        }
        return task
    }

    @discardableResult
    public func editTicketTask(ticketId: Int, expected: TdxTicketTask, values: TdxTaskValues) async throws -> TdxTicketTask {
        try values.validate()
        guard expected.isStandard, values.predecessorId != expected.id else {
            throw TdxWorkflowError.actionFailed("Only standard tasks can be edited, and a task cannot depend on itself.")
        }
        try await checkCurrentTask(ticketId: ticketId, expected: expected)
        let headers = try workflowHeaders()
        let task = try await workflowResponse(activeSession.request(
            config.tdxTicketsUrl("\(ticketId)/tasks/\(expected.id)"), method: .put,
            parameters: values, encoder: JSONParameterEncoder.default, headers: headers), as: TdxTicketTask.self)
        guard task.id == expected.id && task.ticketId == ticketId else {
            throw TdxWorkflowError.actionFailed("The updated task response could not be verified. Refresh before trying again.")
        }
        return task
    }

    public func updateTicketTask(ticketId: Int, expected: TdxTicketTask, update: TdxTaskUpdate) async throws {
        try update.validate()
        try await checkCurrentTask(ticketId: ticketId, expected: expected)
        if update.percentComplete != nil && !expected.isActive && expected.percentComplete < 100 {
            throw TdxWorkflowError.actionFailed("This task is waiting for its predecessor to finish.")
        }
        let headers = try workflowHeaders()
        let entry = try await workflowResponse(activeSession.request(
            config.tdxTicketsUrl("\(ticketId)/tasks/\(expected.id)/feed"), method: .post,
            parameters: update, encoder: JSONParameterEncoder.default, headers: headers), as: TdxFeedEntry.self)
        guard let id = entry.id, id > 0 else {
            throw TdxWorkflowError.actionFailed("The task update could not be verified. Refresh before trying again.")
        }
    }

    public func deleteTicketTask(ticketId: Int, expected: TdxTicketTask) async throws {
        guard expected.isStandard else { throw TdxWorkflowError.actionFailed("Only standard tasks can be deleted.") }
        try await checkCurrentTask(ticketId: ticketId, expected: expected)
        let headers = try workflowHeaders()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            activeSession.request(config.tdxTicketsUrl("\(ticketId)/tasks/\(expected.id)"), method: .delete, headers: headers)
                .validate().responseData { response in
                    if let status = response.response?.statusCode, !(200..<300).contains(status) {
                        continuation.resume(throwing: TdxWorkflowError.requestFailed(status))
                    } else {
                        continuation.resume(with: response.result.map { _ in () }.mapError { $0 as Error })
                    }
                }
        }
        let remaining = try await getTicketTasks(ticketId: ticketId)
        guard !remaining.contains(where: { $0.id == expected.id }) else {
            throw TdxWorkflowError.actionFailed("The task is still present. Refresh to review its current state.")
        }
    }

    @discardableResult
    public func applyTaskTemplate(ticketId: Int, request: TdxTaskTemplateRequest) async throws -> [TdxTicketTask] {
        guard request.taskTemplateId > 0, (0...2).contains(request.startDateSource) else {
            throw TdxWorkflowError.actionFailed("Choose a task template and start date source.")
        }
        let headers = try workflowHeaders()
        let tasks = try await workflowResponse(activeSession.request(
            config.tdxTicketsUrl("\(ticketId)/tasks/applytemplate"), method: .post,
            parameters: request, encoder: JSONParameterEncoder.default, headers: headers), as: [TdxTicketTask]?.self) ?? []
        guard tasks.allSatisfy({ $0.ticketId == ticketId && $0.id > 0 }) else {
            throw TdxWorkflowError.actionFailed("The template response could not be verified. Refresh before trying again.")
        }
        return tasks
    }

    private func checkCurrentTask(ticketId: Int, expected: TdxTicketTask) async throws {
        let current = try await getTicketTask(ticketId: ticketId, taskId: expected.id)
        guard current == expected else {
            throw TdxWorkflowError.actionFailed("This task changed while the window was open. Close it and review the current task.")
        }
    }

    private func workflowResponse<Value: Decodable & Sendable>(_ request: DataRequest, as type: Value.Type) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            request.validate().responseDecodable(of: type) { response in
                if let status = response.response?.statusCode, !(200..<300).contains(status) {
                    continuation.resume(throwing: TdxWorkflowError.requestFailed(status))
                    return
                }
                continuation.resume(with: response.result.mapError { $0 as Error })
            }
        }
    }

    // MARK: - Tickets

    public func searchTickets(search: TicketSearchRequest? = nil, maxResults: Int = 50) async throws -> [TdxTicket] {
        dbg.info("TDX searchTickets (maxResults=\(maxResults))", category: "tdx")
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }

        var request = search ?? TicketSearchRequest()
        request.maxResults = maxResults

        let url = config.tdxTicketsUrl("search")

        return try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, method: .post, parameters: request, encoder: JSONParameterEncoder.default, headers: headers)
                .validate()
                .responseDecodable(of: [TdxTicket].self) { response in
                    switch response.result {
                    case .success(let tickets):
                        continuation.resume(returning: tickets)
                    case .failure(let error):
                        // Log response body for 400 errors to help diagnose
                        if let data = response.data, let statusCode = response.response?.statusCode, statusCode == 400 {
                            let responseBody = String(data: data, encoding: .utf8) ?? "(unable to decode)"
                            dbg.warn("TDX 400 Bad Request from search: \(responseBody)", category: "tdx")
                        }
                        continuation.resume(throwing: error)
                    }
                }
        }
    }

    public func getTicket(id: Int) async throws -> TdxTicket? {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }

        let url = config.tdxTicketsUrl("\(id)")

        return try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, headers: headers)
                .validate()
                .responseDecodable(of: TdxTicket.self) { response in
                    switch response.result {
                    case .success(let ticket):
                        continuation.resume(returning: ticket)
                    case .failure(let error):
                        if case .responseValidationFailed(reason: .unacceptableStatusCode(code: 404)) = error {
                            continuation.resume(returning: nil)
                        } else {
                            continuation.resume(throwing: error)
                        }
                    }
                }
        }
    }

    /// Create a ticket.
    ///
    /// TDX takes the notification choices as query parameters, not body fields —
    /// putting them in the payload silently sends nothing to anyone.
    public func createTicket(
        request: CreateTicketRequest,
        notifyRequestor: Bool = false,
        notifyResponsible: Bool = false,
        allowRequestorCreation: Bool = false
    ) async throws -> TdxTicket? {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }

        var createRequest = request

        // Apply defaults
        if createRequest.typeId == 0 {
            createRequest.typeId = config.tdxDefaultTypeId ?? 0
        }
        if createRequest.statusId == nil {
            createRequest.statusId = config.tdxDefaultStatusId
        }
        if createRequest.priorityId == nil {
            createRequest.priorityId = config.tdxDefaultPriorityId
        }
        if createRequest.sourceId == nil {
            createRequest.sourceId = config.tdxDefaultSourceId
        }
        if createRequest.accountId == nil {
            createRequest.accountId = config.tdxDefaultAccountId
        }

        let query = "?NotifyRequestor=\(notifyRequestor)"
            + "&NotifyResponsible=\(notifyResponsible)"
            + "&AllowRequestorCreation=\(allowRequestorCreation)"
        let url = config.tdxTicketsUrl() + query
        dbg.info("TDX createTicket → POST \(url)", category: "tdx")

        return try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, method: .post, parameters: createRequest, encoder: JSONParameterEncoder.default, headers: headers)
                .validate()
                .responseDecodable(of: TdxTicket.self) { response in
                    switch response.result {
                    case .success(let ticket):
                        continuation.resume(returning: ticket)
                    case .failure(let error):
                        if let data = response.data {
                            let body = String(data: data, encoding: .utf8) ?? "(unreadable)"
                            dbg.warn("TDX createTicket failed (\(response.response?.statusCode ?? 0)): \(body)", category: "tdx")
                        }
                        continuation.resume(throwing: error)
                    }
                }
        }
    }

    /// Unwrap an optional that was boxed by `as Any`.
    ///
    /// Callers build the sparse update dictionary with `dict["X"] = someInt? as Any`,
    /// which stores `Optional<Int>.none` rather than dropping the key.
    /// `JSONSerialization` rejects that value outright, so a cleared field would
    /// throw before the request was ever sent. Clearing a field is legitimate —
    /// it becomes an explicit JSON null.
    private static func jsonValue(_ value: Any) -> Any {
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .optional else { return value }
        guard let wrapped = mirror.children.first else { return NSNull() }
        return jsonValue(wrapped.value)
    }

    public func updateTicket(id: Int, updates: [String: Any], notifyNewResponsible: Bool = false) async throws -> TdxTicket? {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }

        var url = config.tdxTicketsUrl("\(id)")
        if notifyNewResponsible {
            url += "?notifyNewResponsible=true"
        }
        dbg.info("TDX PATCH updateTicket \(id) fields: \(updates.keys.sorted())", category: "tdx")

        // TDX's PATCH takes an RFC 6902 JsonPatchDocument — an *array* of
        // operations, not an object of field/value pairs. Posting the bare
        // dictionary is what produced:
        //   "patch must not be null. Errors: The JsonPatchDocument was
        //    malformed and could not be parsed."
        let operations: [[String: Any]] = updates
            .sorted { $0.key < $1.key }
            .map { ["op": "replace", "path": "/\($0.key)", "value": Self.jsonValue($0.value)] }

        var request = try URLRequest(url: url, method: .patch, headers: headers)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: operations)

        return try await withCheckedThrowingContinuation { continuation in
            activeSession.request(request)
                .validate()
                .responseDecodable(of: TdxTicket.self) { response in
                    switch response.result {
                    case .success(let ticket):
                        continuation.resume(returning: ticket)
                    case .failure(let error):
                        if let data = response.data {
                            let body = String(data: data, encoding: .utf8) ?? "(unreadable)"
                            dbg.warn("TDX PATCH updateTicket \(id) error (\(response.response?.statusCode ?? 0)): \(body)", category: "tdx")
                        }
                        continuation.resume(throwing: error)
                    }
                }
        }
    }

    /// Update a ticket using a full TicketUpdateRequest (required fields included to avoid 400).
    /// Uses POST — TDX's PATCH is really a full replace and POST is the reliable method.
    public func updateTicket(id: Int, request: TicketUpdateRequest, notifyNewResponsible: Bool = false) async throws -> TdxTicket? {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }

        var url = config.tdxTicketsUrl("\(id)")
        if notifyNewResponsible {
            url += "?notifyNewResponsible=true"
        }
        dbg.info("TDX updateTicket \(id) → POST \(url)", category: "tdx")

        return try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, method: .post, parameters: request, encoder: JSONParameterEncoder.default, headers: headers)
                .validate()
                .responseDecodable(of: TdxTicket.self) { response in
                    switch response.result {
                    case .success(let ticket):
                        continuation.resume(returning: ticket)
                    case .failure(let error):
                        if let data = response.data {
                            let body = String(data: data, encoding: .utf8) ?? "(unreadable)"
                            dbg.warn("TDX updateTicket \(id) error (\(response.response?.statusCode ?? 0)): \(body)", category: "tdx")
                        }
                        continuation.resume(throwing: error)
                    }
                }
        }
    }

    // MARK: - Feed (Comments)

    /// A ticket's activity feed.
    ///
    /// - Parameter includeReplies: Fetch the bodies of threaded replies. The
    ///   feed collection reports `RepliesCount` but always sends `Replies: []`,
    ///   so without this pass no thread ever renders — only `GET /api/feed/{id}`
    ///   carries the replies themselves. Costs one extra request per threaded
    ///   entry, issued concurrently.
    public func getTicketFeed(ticketId: Int, includeReplies: Bool = true) async throws -> [TdxFeedEntry] {
        let feed = try await fetchFeed(ticketId: ticketId)
        guard includeReplies else { return feed }
        return await hydrateReplies(in: feed)
    }

    /// Replace entries that have unloaded replies with copies carrying them.
    private func hydrateReplies(in feed: [TdxFeedEntry]) async -> [TdxFeedEntry] {
        let pending = feed.filter { $0.hasUnloadedReplies }
        guard !pending.isEmpty else { return feed }
        dbg.debug("TDX hydrating replies for \(pending.count) feed entries", category: "tdx")

        let loaded: [Int: [TdxFeedEntry]] = await withTaskGroup(of: (Int, [TdxFeedEntry])?.self) { group in
            for entry in pending {
                guard let id = entry.id else { continue }
                group.addTask {
                    guard let full = try? await self.getFeedEntry(id: id) else { return nil }
                    return (id, full.replyList)
                }
            }
            var result: [Int: [TdxFeedEntry]] = [:]
            for await item in group {
                if let (id, replies) = item { result[id] = replies }
            }
            return result
        }

        return feed.map { entry in
            guard let id = entry.id, let replies = loaded[id], !replies.isEmpty else { return entry }
            return entry.withReplies(replies)
        }
    }

    private func fetchFeed(ticketId: Int) async throws -> [TdxFeedEntry] {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }

        let url = config.tdxTicketsUrl("\(ticketId)/feed")
        dbg.debug("TDX getTicketFeed → GET \(url)", category: "tdx")

        return try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, headers: headers)
                .validate()
                .responseData { dataResponse in
                    if let data = dataResponse.data {
                        do {
                            let feed = try JSONDecoder().decode([TdxFeedEntry].self, from: data)
                            dbg.debug("TDX feed decoded: \(feed.count) entries", category: "tdx")
                            continuation.resume(returning: feed)
                        } catch {
                            dbg.error("TDX feed decode error: \(error)", category: "tdx")
                            continuation.resume(throwing: error)
                        }
                    } else if let error = dataResponse.error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: [])
                    }
                }
        }
    }

    /// Post a top-level comment on a ticket, returning the created feed entry.
    ///
    /// Throws rather than reporting failure as a `false` return: a swallowed
    /// failure here looks exactly like a successful post that the feed hasn't
    /// caught up with yet.
    @discardableResult
    public func addComment(
        ticketId: Int,
        comment: String,
        isPrivate: Bool = false,
        isRichHtml: Bool = false,
        notifyEmails: [String]? = nil
    ) async throws -> TdxFeedEntry? {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }

        let request = CreateFeedEntryRequest(
            comments: comment,
            isPrivate: isPrivate,
            isRichHtml: isRichHtml,
            notify: notifyEmails
        )

        let url = config.tdxTicketsUrl("\(ticketId)/feed")

        return try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, method: .post, parameters: request, encoder: JSONParameterEncoder.default, headers: headers)
                .validate()
                .responseDecodable(of: TdxFeedEntry.self) { response in
                    switch response.result {
                    case .success(let entry):
                        continuation.resume(returning: entry)
                    case .failure(let error):
                        if let data = response.data {
                            let body = String(data: data, encoding: .utf8) ?? "(unreadable)"
                            dbg.warn("TDX addComment \(ticketId) failed (\(response.response?.statusCode ?? 0)): \(body)", category: "tdx")
                        }
                        continuation.resume(throwing: error)
                    }
                }
        }
    }

    // MARK: - Feed Replies

    /// Post a threaded reply under a feed entry — `POST /api/feed/{id}/replies`,
    /// added in TeamDynamix 12.3.
    ///
    /// The request is TDX's `FeedReplyRequest`, which holds only `Body`: a reply
    /// cannot be private on its own, notify anyone, or carry files (those go on
    /// the ticket). Replies only hang off top-level entries, so a reply to a
    /// reply is posted to that reply's parent.
    ///
    /// Before 12.3 there was no such route — `OPTIONS /api/feed/{id}` answered
    /// `GET,DELETE`, and the ticket feed POST ignored every parent field — which
    /// is why the UI used to quote into a new top-level comment instead.
    ///
    /// - Parameter isRichHtml: false sends `body` as plain text, escaped into
    ///   the HTML TDX reads every reply body as.
    @discardableResult
    public func replyToFeedEntry(entryId: Int, body: String, isRichHtml: Bool = false) async throws -> TdxFeedEntry {
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TdxFeedReplyError.emptyBody
        }
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }

        let request = TdxFeedReplyRequest(text: body, isRichHtml: isRichHtml)
        let url = config.tdxGlobalUrl("feed/\(entryId)/replies")
        dbg.info("TDX replyToFeedEntry → POST \(url)", category: "tdx")

        return try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, method: .post, parameters: request, encoder: JSONParameterEncoder.default, headers: headers)
                .validate()
                .responseDecodable(of: TdxFeedEntry.self) { response in
                    switch response.result {
                    case .success(let reply):
                        continuation.resume(returning: reply)
                    case .failure(let error):
                        let status = response.response?.statusCode ?? 0
                        let detail = response.data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                        dbg.warn("TDX replyToFeedEntry \(entryId) failed (\(status)): \(detail)", category: "tdx")
                        continuation.resume(throwing: status == 0 ? error : TdxFeedReplyError.requestFailed(status))
                    }
                }
        }
    }

    /// Delete a threaded reply — `DELETE /api/feed/{id}/replies/{replyId}`
    /// (12.3+). TDX replaces its content with a deletion notice; it cannot be
    /// restored. Needs one of the Delete feed-entry permissions.
    public func deleteFeedReply(entryId: Int, replyId: Int) async throws {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }

        let url = config.tdxGlobalUrl("feed/\(entryId)/replies/\(replyId)")
        dbg.info("TDX deleteFeedReply → DELETE \(url)", category: "tdx")

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            activeSession.request(url, method: .delete, headers: headers)
                .validate()
                .responseData(emptyResponseCodes: [200, 204]) { response in
                    switch response.result {
                    case .success:
                        continuation.resume()
                    case .failure(let error):
                        let status = response.response?.statusCode ?? 0
                        dbg.warn("TDX deleteFeedReply \(entryId)/\(replyId) failed (\(status))", category: "tdx")
                        continuation.resume(throwing: status == 0 ? error : TdxFeedReplyError.requestFailed(status))
                    }
                }
        }
    }

    // MARK: - Attachments

    /// Download an attachment's bytes.
    ///
    /// Attachments are listed inline on the ticket; this fetches the content
    /// each one points at via its `ContentUri`.
    public func downloadAttachment(id: String) async throws -> Data? {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }

        let url = config.tdxGlobalUrl("attachments/\(id)/content")
        dbg.info("TDX downloadAttachment → GET \(url)", category: "tdx")

        return try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, headers: headers)
                .validate()
                .responseData { response in
                    switch response.result {
                    case .success(let data):
                        continuation.resume(returning: data)
                    case .failure(let error):
                        dbg.warn("TDX attachment \(id) failed (\(response.response?.statusCode ?? 0))", category: "tdx")
                        continuation.resume(throwing: error)
                    }
                }
        }
    }

    /// Upload a file to a ticket.
    ///
    /// TDX's feed endpoint takes no attachments, so a comment's files go to the
    /// ticket itself — the same place the web UI puts them — and appear in its
    /// Attachments list. `isPrivate` hides the file from the client portal.
    @discardableResult
    public func uploadAttachment(
        ticketId: Int,
        fileName: String,
        data: Data,
        mimeType: String? = nil,
        isPrivate: Bool = false
    ) async throws -> TdxAttachment? {
        guard var headers = await headers() else { throw TdxAuthError.notAuthenticated }

        let form = TdxMultipartForm(fileName: fileName, data: data, mimeType: mimeType)
        headers.update(name: "Content-Type", value: form.contentType)
        headers.update(name: "Accept", value: "application/json")

        let url = config.tdxTicketsUrl("\(ticketId)/attachments?isPrivate=\(isPrivate)")
        dbg.info("TDX uploadAttachment → POST \(url) (\(data.count) bytes)", category: "tdx")

        return try await withCheckedThrowingContinuation { continuation in
            activeSession.upload(form.body, to: url, method: .post, headers: headers)
                .validate()
                .responseData { response in
                    switch response.result {
                    case .success(let body):
                        // The attachment record is a convenience; a 200 whose
                        // body doesn't decode still means the file landed.
                        continuation.resume(returning: try? JSONDecoder().decode(TdxAttachment.self, from: body))
                    case .failure(let error):
                        let status = response.response?.statusCode ?? 0
                        let detail = response.data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                        dbg.warn("TDX uploadAttachment \(ticketId) failed (\(status)): \(detail)", category: "tdx")
                        continuation.resume(throwing: TdxUploadError(fileName: fileName, statusCode: status,
                                                                     detail: detail, underlying: error))
                    }
                }
        }
    }

    /// Download an attachment into a temporary file and return its path, ready
    /// to hand to Quick Look or the Finder.
    public func stageAttachment(_ attachment: TdxAttachment) async throws -> URL? {
        guard let data = try await downloadAttachment(id: attachment.id) else { return nil }

        // Keep the original filename so the right app opens it, but scope it to
        // a per-attachment directory so two files named image001.png don't
        // overwrite each other.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FleetMate-Attachments/\(attachment.id)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let fileURL = directory.appendingPathComponent(attachment.displayName)
        try data.write(to: fileURL, options: .atomic)
        // Mark it as downloaded, so Gatekeeper checks it before it opens.
        TdxImageStaging.quarantine(fileURL)
        return fileURL
    }

    // MARK: - Images in feed bodies

    /// Fetched feed images, keyed by URL, so scrolling a long feed or
    /// reopening a ticket doesn't fetch the same screenshot again.
    private let bodyImageCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    /// Loads images that are not on the TDX host. Ephemeral and cookieless,
    /// so nothing of the TDX session can ride along to a third party.
    private lazy var anonymousImageSession: Session = {
        let configuration = (imageSessionConfiguration?.copy() as? URLSessionConfiguration) ?? .ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 30
        return Session(configuration: configuration, activityService: "Tickets")
    }()

    /// Resolves an external image's host before it is fetched. Tests swap in
    /// a canned answer so they never depend on real DNS.
    var externalHostResolver: @Sendable (String) -> [TdxResolvedAddress]? = { TdxImageAuthPolicy.systemResolve($0) }

    /// The largest image a feed entry may pull down. A var so tests can
    /// exercise the limit without megabytes of fixture.
    var bodyImageByteLimit = 25 * 1024 * 1024

    /// Fetch an image embedded in a feed entry's HTML.
    ///
    /// An image on the TDX host goes through the signed-in session — cookies,
    /// or the bearer token when SSO produced a JWT — and may only redirect
    /// within that host. An image anywhere else loads anonymously, and only
    /// from a public https host (`TdxImageAuthPolicy.mayLoadExternal`); the
    /// caller decides whether the user has agreed to load it at all. The body
    /// is streamed and abandoned as soon as it passes the size limit, and a
    /// declared Content-Length over the limit is refused before any of it is
    /// read. The bytes must sniff as an image: a sign-in page served in its
    /// place is an error, not a picture.
    public func fetchBodyImage(_ url: URL) async throws -> Data {
        let key = url.absoluteString as NSString
        if let cached = bodyImageCache.object(forKey: key) { return cached as Data }

        let tdxBase = URL(string: baseUrl)
        let credentialed = TdxImageAuthPolicy.sendsTdxCredentials(to: url, tdxBase: tdxBase)
        if !credentialed {
            // The literal check first, then a lookup off the caller's thread:
            // every address the host resolves to must be public.
            guard TdxImageAuthPolicy.mayLoadExternal(url) else { throw TdxBodyImageError.refused(url) }
            let resolve = externalHostResolver
            let allowed = await Task.detached(priority: .userInitiated) {
                TdxImageAuthPolicy.mayLoadExternal(url, resolve: resolve)
            }.value
            guard allowed else { throw TdxBodyImageError.refused(url) }
        }

        var headers: HTTPHeaders = ["Accept": "image/*"]
        if credentialed, hasUserJwt, let token = ssoToken {
            headers.add(name: "Authorization", value: "Bearer \(token)")
        }

        let resolve = externalHostResolver
        let redirector = Redirector(behavior: .modify { _, request, _ in
            guard let next = request.url else { return nil }
            let allowed = credentialed
                ? TdxImageAuthPolicy.mayFollowRedirect(to: next, tdxBase: tdxBase)
                : TdxImageAuthPolicy.mayLoadExternal(next, resolve: resolve)
            return allowed ? request : nil
        })

        let limit = bodyImageByteLimit
        let declaredTooLarge = OneWayFlag()
        let session = credentialed ? activeSession : anonymousImageSession
        let request = session.streamRequest(url, headers: headers)
            .redirect(using: redirector)
            .validate(statusCode: 200..<300)
            // Validators run only once the body is in; a declared length
            // over the limit has to be refused as the headers arrive.
            .onHTTPResponse(on: .global(qos: .userInitiated)) { response, decide in
                let tooLarge = response.expectedContentLength > Int64(limit)
                if tooLarge { declaredTooLarge.set() }
                decide(tooLarge ? .cancel : .allow)
            }

        var data = Data()
        var contentType: String?
        for await stream in request.streamTask().streamingData() {
            switch stream.event {
            case .stream(let result):
                guard case .success(let chunk) = result else { continue }
                data.append(chunk)
                if data.count > limit {
                    request.cancel()
                    dbg.warn("TDX feed image passed \(limit) bytes; abandoned", category: "tdx")
                    throw TdxBodyImageError.tooLarge(url)
                }
            case .complete(let completion):
                if declaredTooLarge.isSet { throw TdxBodyImageError.tooLarge(url) }
                if let error = completion.error {
                    dbg.warn("TDX feed image failed (\(completion.response?.statusCode ?? 0))", category: "tdx")
                    throw error
                }
                contentType = completion.response?.value(forHTTPHeaderField: "Content-Type")
            }
        }

        guard TdxImageAuthPolicy.looksLikeImage(data, contentType: contentType) else {
            dbg.warn("TDX feed image was not an image (\(contentType ?? "no type"), \(data.count) bytes)", category: "tdx")
            throw TdxBodyImageError.notAnImage(url)
        }
        bodyImageCache.setObject(data as NSData, forKey: key, cost: data.count)
        return data
    }

    /// Fetch a single feed entry with its replies.
    public func getFeedEntry(id: Int) async throws -> TdxFeedEntry? {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }

        let url = config.tdxGlobalUrl("feed/\(id)")

        return try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, headers: headers)
                .validate()
                .responseDecodable(of: TdxFeedEntry.self) { response in
                    switch response.result {
                    case .success(let entry):
                        continuation.resume(returning: entry)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
        }
    }

    // MARK: - People Search

    /// Search for people in TDX by name or email
    public func searchPeople(searchText: String, maxResults: Int = 10) async throws -> [TdxPerson] {
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }

        let encoded = searchText.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? searchText
        let url = config.tdxPeopleUrl("lookup?searchText=\(encoded)&maxResults=\(maxResults)")
        dbg.debug("TDX searchPeople → GET \(url)", category: "tdx")

        return try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, headers: headers)
                .validate()
                .responseDecodable(of: [TdxPerson].self) { response in
                    switch response.result {
                    case .success(let people):
                        continuation.resume(returning: people)
                    case .failure(let error):
                        dbg.warn("TDX searchPeople failed: \(error.localizedDescription)", category: "tdx")
                        continuation.resume(returning: [])
                    }
                }
        }
    }

    /// People and groups the ticketing application accepts as a ticket's
    /// responsible, matching `searchText`.
    ///
    /// This is TDX's own eligibility rule — the list its web Responsible
    /// picker draws from — rather than the whole people directory: users who
    /// hold the ticketing application, and the groups that can own its
    /// tickets. TDX answers at most five matches per search, so the picker
    /// searches as you type. Answers are cached per search for the reference
    /// data lifetime, since the eligible set changes only with app access.
    public func searchEligibleResponsibles(searchText: String) async throws -> [TdxEligibleAssignment] {
        let key = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let cached = eligibleCache[key], Date() < cached.expiry { return cached.items }
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }

        let encoded = key.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? key
        let items: [TdxEligibleAssignment] = try await get(
            config.tdxTicketsUrl("resources?searchText=\(encoded)"), headers: headers)
        eligibleCache[key] = (items, Date().addingTimeInterval(cacheDuration))
        return items
    }

    /// Find the TDX person record for an email address.
    ///
    /// This is how the app learns who "me" is. TDX's Web API has no inbound SSO
    /// path, so the session is always a service account and cannot report the
    /// human driving it — the signed-in Entra identity supplies the address and
    /// TDX maps it back to a UID.
    public func findPerson(email: String) async throws -> TdxPerson? {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let matches = try await searchPeople(searchText: trimmed, maxResults: 10)
        return matches.first {
            ($0.primaryEmail ?? "").compare(trimmed, options: .caseInsensitive) == .orderedSame
        }
    }

    // MARK: - Reference Data

    public func getStatuses() async throws -> [Int: String] {
        if !statusCache.isEmpty && Date() < refDataExpiry {
            return statusCache
        }

        guard let headers = await headers() else {
            // Serve the last-known values when we have them, but an empty
            // cache means we never authenticated — that is a failure, not
            // a tenant with no statuses.
            if statusCache.isEmpty { throw TdxAuthError.notAuthenticated }
            return statusCache
        }

        // Must be the ticketing app, not `tdxAppId` — that is usually the Assets
        // app, and asking it for ticket statuses is a 400.
        let url = config.tdxTicketsUrl("statuses")

        let statuses: [TdxStatusItem] = try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, headers: headers)
                .validate()
                .responseDecodable(of: [TdxStatusItem].self) { response in
                    switch response.result {
                    case .success(let items):
                        continuation.resume(returning: items)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
        }

        statusCache = Dictionary(uniqueKeysWithValues: statuses.map { ($0.id, $0.name ?? "Status \($0.id)") })
        refDataExpiry = Date().addingTimeInterval(cacheDuration)

        return statusCache
    }

    public func getTypes() async throws -> [Int: String] {
        if !typeCache.isEmpty && Date() < refDataExpiry {
            return typeCache
        }

        guard let headers = await headers() else {
            // Serve the last-known values when we have them, but an empty
            // cache means we never authenticated — that is a failure, not
            // a tenant with no typees.
            if typeCache.isEmpty { throw TdxAuthError.notAuthenticated }
            return typeCache
        }

        let url = config.tdxTicketsUrl("types")

        let types: [TdxTypeItem] = try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, headers: headers)
                .validate()
                .responseDecodable(of: [TdxTypeItem].self) { response in
                    switch response.result {
                    case .success(let items):
                        continuation.resume(returning: items)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
        }

        typeCache = Dictionary(uniqueKeysWithValues: types.map { ($0.id, $0.name ?? "Type \($0.id)") })

        return typeCache
    }

    public func getPriorities() async throws -> [Int: String] {
        if !priorityCache.isEmpty && Date() < refDataExpiry {
            return priorityCache
        }

        guard let headers = await headers() else {
            // Serve the last-known values when we have them, but an empty
            // cache means we never authenticated — that is a failure, not
            // a tenant with no priorityes.
            if priorityCache.isEmpty { throw TdxAuthError.notAuthenticated }
            return priorityCache
        }

        let url = config.tdxTicketsUrl("priorities")

        let priorities: [TdxPriorityItem] = try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, headers: headers)
                .validate()
                .responseDecodable(of: [TdxPriorityItem].self) { response in
                    switch response.result {
                    case .success(let items):
                        continuation.resume(returning: items)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
        }

        priorityCache = Dictionary(uniqueKeysWithValues: priorities.map { ($0.id, $0.name ?? "Priority \($0.id)") })

        return priorityCache
    }

    public func getForms() async throws -> [(id: Int, name: String)] {
        if !formCache.isEmpty && Date() < refDataExpiry {
            return formCache
        }

        guard let headers = await headers() else {
            // Serve the last-known values when we have them, but an empty
            // cache means we never authenticated — that is a failure, not
            // a tenant with no formes.
            if formCache.isEmpty { throw TdxAuthError.notAuthenticated }
            return formCache
        }

        let appId = config.tdxTicketingAppId ?? config.tdxAppId ?? 0
        let url = "\(baseUrl)/api/\(appId)/tickets/forms"

        let forms: [TdxFormItem] = try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, headers: headers)
                .validate()
                .responseDecodable(of: [TdxFormItem].self) { response in
                    switch response.result {
                    case .success(let items):
                        continuation.resume(returning: items)
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
        }

        var result: [(id: Int, name: String)] = []
        for form in forms {
            if let name = form.name, !name.isEmpty, form.active != false {
                result.append((id: form.id, name: name))
            }
        }
        formCache = result.sorted { $0.name < $1.name }

        return formCache
    }

    /// Ticket sources ("Staff Created", "Client Portal", …).
    public func getSources() async throws -> [TdxLookupItem] {
        if !sourceCache.isEmpty && Date() < refDataExpiry { return sourceCache }
        guard let headers = await headers() else {
            // Serve the last-known values when we have them, but an empty
            // cache means we never authenticated — that is a failure, not
            // a tenant with no sourcees.
            if sourceCache.isEmpty { throw TdxAuthError.notAuthenticated }
            return sourceCache
        }

        let items: [TdxSourceItem] = try await get(config.tdxTicketsUrl("sources"), headers: headers)
        sourceCache = lookupItems(items.filter { $0.isActive != false }.map { ($0.id, $0.name) })
        return sourceCache
    }

    /// Accounts / departments — the ticket's Acct/Dept field.
    public func getAccounts() async throws -> [TdxLookupItem] {
        if !accountCache.isEmpty && Date() < refDataExpiry { return accountCache }
        guard let headers = await headers() else {
            // Serve the last-known values when we have them, but an empty
            // cache means we never authenticated — that is a failure, not
            // a tenant with no accountes.
            if accountCache.isEmpty { throw TdxAuthError.notAuthenticated }
            return accountCache
        }

        // Accounts is a search endpoint, not a list one; an empty filter with
        // IsActive returns the full active set.
        let body: [String: Any] = ["IsActive": true, "MaxResults": 1000]
        let items: [TdxAccountItem] = try await post(config.tdxGlobalUrl("accounts/search"), body: body, headers: headers)
        accountCache = lookupItems(items.map { ($0.id, $0.name) })
        return accountCache
    }

    // MARK: - Ticket People

    /// The people listed as contacts on a ticket (the web UI's People tab).
    public func getTicketContacts(ticketId: Int) async throws -> [TdxPerson] {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }
        return try await get(config.tdxTicketsUrl("\(ticketId)/contacts"), headers: headers)
    }

    /// Add a person to a ticket's contacts.
    public func addTicketContact(ticketId: Int, uid: String) async throws {
        try await sendWithoutBody(config.tdxTicketsUrl("\(ticketId)/contacts/\(uid)"), method: .post)
    }

    /// Remove a person from a ticket's contacts.
    public func removeTicketContact(ticketId: Int, uid: String) async throws {
        try await sendWithoutBody(config.tdxTicketsUrl("\(ticketId)/contacts/\(uid)"), method: .delete)
    }

    /// The members of a group, each carrying whether group notifications reach them.
    public func getGroupMembers(groupId: Int) async throws -> [TdxPerson] {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }
        return try await get(config.tdxGlobalUrl("groups/\(groupId)/members"), headers: headers)
    }

    /// One person by UID.
    public func getPerson(uid: String) async throws -> TdxPerson? {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }
        return try? await get(config.tdxPeopleUrl(uid), headers: headers)
    }

    private func sendWithoutBody(_ url: String, method: HTTPMethod) async throws {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            activeSession.request(url, method: method, headers: headers)
                .validate()
                .response { response in
                    if let error = response.error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
        }
    }

    /// Responsible groups.
    public func getGroups() async throws -> [TdxLookupItem] {
        if !groupCache.isEmpty && Date() < refDataExpiry { return groupCache }
        guard let headers = await headers() else {
            // Serve the last-known values when we have them, but an empty
            // cache means we never authenticated — that is a failure, not
            // a tenant with no groupes.
            if groupCache.isEmpty { throw TdxAuthError.notAuthenticated }
            return groupCache
        }

        let body: [String: Any] = ["IsActive": true, "MaxResults": 1000]
        let items: [TdxGroupItem] = try await post(config.tdxGlobalUrl("groups/search"), body: body, headers: headers)
        groupCache = lookupItems(items.map { ($0.id, $0.name) })
        return groupCache
    }

    /// Services, labelled by their full category path where TDX supplies one.
    public func getServices() async throws -> [TdxLookupItem] {
        if !serviceCache.isEmpty && Date() < refDataExpiry { return serviceCache }
        guard let headers = await headers() else {
            // Serve the last-known values when we have them, but an empty
            // cache means we never authenticated — that is a failure, not
            // a tenant with no servicees.
            if serviceCache.isEmpty { throw TdxAuthError.notAuthenticated }
            return serviceCache
        }

        let items: [TdxServiceItem] = try await get(config.tdxGlobalUrl("services"), headers: headers)
        serviceCache = lookupItems(items.filter { $0.isActive != false }
            .map { ($0.id, $0.compositeName ?? $0.name) })
        return serviceCache
    }

    /// Ticket types as picker items (the `getTypes` dictionary loses ordering).
    public func getTypeItems() async throws -> [TdxLookupItem] {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }
        let items: [TdxTypeItem] = try await get(config.tdxTicketsUrl("types"), headers: headers)
        return lookupItems(items.map { ($0.id, $0.name) })
    }

    private func lookupItems(_ pairs: [(Int, String?)]) -> [TdxLookupItem] {
        pairs.compactMap { id, name in
            guard let name, !name.isEmpty else { return nil }
            return TdxLookupItem(id: id, name: name)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: - Assets

    /// Search assets by external id first, then by free text, as FleetMate
    /// for Windows does. TDX returns partial records from search.
    public func searchAssets(_ text: String?, maxResults: Int = 50) async throws -> [TdxAsset] {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }
        let url = config.tdxAssetsUrl("search")
        let query = text?.trimmingCharacters(in: .whitespaces) ?? ""
        var body: [String: Any] = ["MaxResults": maxResults]
        if !query.isEmpty { body["ExternalIDs"] = [query] }
        var assets: [TdxAsset] = try await post(url, body: body, headers: headers)
        if assets.isEmpty, !query.isEmpty {
            assets = try await post(url, body: ["SearchText": query, "MaxResults": maxResults], headers: headers)
        }
        return assets
    }

    public func getAsset(id: Int) async throws -> TdxAsset? {
        guard let headers = await headers() else { throw TdxAuthError.notAuthenticated }
        return try? await get(config.tdxAssetsUrl("\(id)"), headers: headers)
    }

    // MARK: - Request Plumbing

    private func get<T: Decodable>(_ url: String, headers: HTTPHeaders) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, headers: headers)
                .validate()
                .responseDecodable(of: T.self) { response in
                    continuation.resume(with: response.result.mapError { $0 as Error })
                }
        }
    }

    private func post<T: Decodable>(_ url: String, body: [String: Any], headers: HTTPHeaders) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            activeSession.request(url, method: .post, parameters: body, encoding: JSONEncoding.default, headers: headers)
                .validate()
                .responseDecodable(of: T.self) { response in
                    continuation.resume(with: response.result.mapError { $0 as Error })
                }
        }
    }
}
