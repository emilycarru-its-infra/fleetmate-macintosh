import Foundation
import Alamofire

public enum GraphServiceError: Error, CustomStringConvertible {
    case notAuthenticated
    case notFound(String)

    public var description: String {
        switch self {
        case .notAuthenticated: return "Not authenticated to Microsoft Graph"
        case .notFound(let what): return "Not found: \(what)"
        }
    }
}

/// Microsoft Graph service for Intune devices and Entra ID users/groups
/// Uses Azure CLI SSO for authentication on macOS
public class GraphService {
    private let config: FleetMateConfig
    private let session: Session
    private var cachedToken: String?
    private var tokenExpiry: Date = .distantPast

    // Caches
    private var userCache: [String: (user: EntraUser, expiry: Date)] = [:]
    private var groupCache: [String: (group: EntraGroup, expiry: Date)] = [:]
    private let cacheDuration: TimeInterval

    let baseUrl = "https://graph.microsoft.com/v1.0"
    let betaBaseURL = "https://graph.microsoft.com/beta"
    private let graphResourceId = "https://graph.microsoft.com"

    // Transport: by default every Graph call runs inside an `aze` session (the
    // domain identity's token never leaves Azure). Set the environment variable
    // FLEETMATE_GRAPH_TRANSPORT=direct to fall back to a local Alamofire request
    // with an `az`-minted delegated token (dev / break-glass).
    private let useAze: Bool
    private let azeTransport: AzeGraphTransport
    private static let graphDecoder = JSONDecoder()

    public var isConfigured: Bool {
        return config.isGraphConfigured
    }

    public init(config: FleetMateConfig) {
        self.config = config
        self.cacheDuration = TimeInterval(config.cacheMinutes * 60)

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        self.session = Session(configuration: configuration)

        self.useAze = config.graphUsesAze
        self.azeTransport = AzeGraphTransport()
    }

    // MARK: - Session warming

    /// Pre-warm the elevation sessions Graph uses (Intune → devices, Entra →
    /// identity) so the container cold start is paid at launch, not on the
    /// first user action. No-op in direct mode. Best-effort and concurrent.
    @discardableResult
    public func warmElevationSessions() async -> Bool {
        guard useAze else { return false }
        return await withTaskGroup(of: Bool.self) { group in
            for domain in [GraphDomain.devices, GraphDomain.identity] {
                group.addTask { await self.azeTransport.warm(domain) }
            }
            var allWarmed = true
            for await warmed in group { allWarmed = allWarmed && warmed }
            return allWarmed
        }
    }

    // MARK: - Authentication

    private func getAccessToken() async throws -> String? {
        if let token = cachedToken, Date() < tokenExpiry {
            return token
        }

        // Use Azure CLI SSO
        let result = await ProcessRunner.run(
            "az",
            ["account", "get-access-token", "--resource", graphResourceId, "--query", "accessToken", "-o", "tsv"],
            timeout: ProcessRunner.azTimeout
        )
        guard result.succeeded else {
            print("Azure CLI failed to get token. Run 'az login' first. \(result.stderr)")
            return nil
        }

        let token = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }

        cachedToken = token
        tokenExpiry = Date().addingTimeInterval(55 * 60) // 55 minutes

        return token
    }

    func headers() async -> HTTPHeaders? {
        // In aze mode auth happens inside the session — return a non-nil empty
        // header set so existing `guard let headers` call sites pass through.
        if useAze { return [:] }
        guard let token = try? await getAccessToken() else { return nil }
        return [
            "Authorization": "Bearer \(token)",
            "Content-Type": "application/json"
        ]
    }

    /// Graph's hard ceiling for `$top` on directory collections.
    ///
    /// Asking for more is not merely capped — the request fails outright with
    /// `Request_UnsupportedQuery` ("Invalid page size specified"), so a caller
    /// wanting 1000 groups gets zero of them.
    private static let maxGraphPageSize = 999

    /// Page size for a request that wants `limit` results in total.
    ///
    /// This is a *page* size, not a cap on the result: every paged call here
    /// follows `@odata.nextLink` until it reaches `limit`.
    func pageSize(for limit: Int) -> Int {
        min(limit, config.graphPageSize, Self.maxGraphPageSize)
    }

    // MARK: - Intune Devices

    public func getManagedDevices(filter: String? = nil, limit: Int = 100) async throws -> [IntuneDevice] {
        guard let headers = await headers() else { return [] }

        var url = "\(baseUrl)/deviceManagement/managedDevices?$top=\(pageSize(for: limit))"
        if let filter = filter {
            url += "&$filter=\(ODataFilter.encode(filter))"
        }

        var allDevices: [IntuneDevice] = []

        while let currentUrl = URL(string: url), allDevices.count < limit {
            let response: IntuneDeviceListResponse = try await fetch(url: currentUrl.absoluteString, headers: headers)
            allDevices.append(contentsOf: response.value)

            if let nextLink = response.nextLink {
                url = nextLink
            } else {
                break
            }
        }

        return Array(allDevices.prefix(limit))
    }

    public func getDeviceBySerial(_ serialNumber: String) async throws -> IntuneDevice? {
        let filter = ODataFilter.equals("serialNumber", serialNumber)
        let devices = try await getManagedDevices(filter: filter, limit: 1)
        return devices.first
    }

    public func getDeviceByName(_ deviceName: String) async throws -> IntuneDevice? {
        let filter = ODataFilter.equals("deviceName", deviceName)
        let devices = try await getManagedDevices(filter: filter, limit: 1)
        return devices.first
    }

    public func getMacOSLocalAdminCredential(
        serialNumber: String
    ) async throws -> MacOSLocalAdminCredential {
        let escapedSerialNumber = Quoting.doublingApostrophes(serialNumber)
        let devices = try await getManagedDevices(
            filter: "serialNumber eq '\(escapedSerialNumber)'",
            limit: 2
        )
        let device = try MacOSLAPSLookup.resolveDevice(
            from: devices,
            serialNumber: serialNumber
        )

        guard let headers = await headers() else {
            throw GraphServiceError.notAuthenticated
        }
        let url = "\(betaBaseURL)/deviceManagement/managedDevices/\(device.id)/retrieveMacOSManagedDeviceLocalAdminAccountDetail"
        let response: MacOSLocalAdminCredentialResponse = try await fetch(
            url: url,
            headers: headers
        )
        guard let password = response.value.adminAccountPassword, !password.isEmpty else {
            throw MacOSLAPSLookupError.passwordUnavailable
        }
        return MacOSLocalAdminCredential(
            adminAccountPassword: password,
            passwordLastRotatedDateTime: response.value.passwordLastRotatedDateTime
        )
    }

    public func searchDevices(_ query: String, limit: Int = 50) async throws -> [IntuneDevice] {
        let filter = "startswith(deviceName, \(ODataFilter.literal(query)))"
        return try await getManagedDevices(filter: filter, limit: limit)
    }

    public func getDeviceCompliance(deviceId: String) async throws -> [DeviceCompliancePolicyState] {
        guard let headers = await headers() else { return [] }

        let url = "\(baseUrl)/deviceManagement/managedDevices/\(deviceId)/deviceCompliancePolicyStates"
        let response: CompliancePolicyStatesResponse = try await fetch(url: url, headers: headers)
        return response.value
    }

    /// Per-setting evaluation of one compliance policy on one device.
    public func getCompliancePolicySettingStates(deviceId: String, policyId: String) async throws -> [CompliancePolicySettingState] {
        guard let headers = await headers() else { return [] }
        let url = "\(baseUrl)/deviceManagement/managedDevices/\(deviceId)/deviceCompliancePolicyStates/\(policyId)/settingStates"
        let response: CompliancePolicySettingStatesResponse = try await fetch(url: url, headers: headers)
        return response.value
    }

    /// The policy definition with its non-compliance actions and assignments.
    /// Needs DeviceManagementConfiguration.Read.All.
    public func getCompliancePolicyDefinition(policyId: String) async throws -> CompliancePolicyDefinition {
        guard let headers = await headers() else { throw GraphServiceError.notAuthenticated }
        let expand = "scheduledActionsForRule($expand=scheduledActionConfigurations),assignments"
        let url = "\(baseUrl)/deviceManagement/deviceCompliancePolicies/\(policyId)?$expand=\(expand)"
        let data = try await fetchData(url: url, headers: headers)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GraphServiceError.notFound("compliance policy \(policyId)")
        }
        return CompliancePolicyDefinition(json: json)
    }

    public func getNonCompliantDevices(limit: Int = 100) async throws -> [IntuneDevice] {
        let filter = "complianceState eq 'noncompliant'"
        return try await getManagedDevices(filter: filter, limit: limit)
    }

    // MARK: - Device Details

    public func getDeviceGroupMemberships(_ azureADDeviceId: String) async throws -> [DeviceGroupMembership] {
        guard let headers = await headers() else { return [] }

        // Intune's azureADDeviceId is the Entra `deviceId` property, NOT the
        // directory object id that /devices/{id} takes — address by alternate
        // key or Graph 404s for every single device.
        let url = "\(baseUrl)/devices(deviceId='\(azureADDeviceId)')/memberOf"
        let response: DeviceMemberOfResponse = try await fetch(url: url, headers: headers)
        return response.value
    }

    public func getDetectedApps(_ managedDeviceId: String) async throws -> [DetectedApp] {
        guard let headers = await headers() else { return [] }

        let url = "\(baseUrl)/deviceManagement/managedDevices/\(managedDeviceId)/detectedApps"
        let response: DetectedAppsResponse = try await fetch(url: url, headers: headers)
        return response.value
    }

    // MARK: - Mobile Apps

    public func getMobileApps(limit: Int = 100) async throws -> [MobileApp] {
        guard let headers = await headers() else { return [] }

        var url = "\(baseUrl)/deviceAppManagement/mobileApps?$top=\(pageSize(for: limit))"
        var allApps: [MobileApp] = []

        while let currentUrl = URL(string: url), allApps.count < limit {
            let response: MobileAppsResponse = try await fetch(url: currentUrl.absoluteString, headers: headers)
            allApps.append(contentsOf: response.value)

            if let nextLink = response.nextLink {
                url = nextLink
            } else {
                break
            }
        }

        return Array(allApps.prefix(limit))
    }

    public func searchMobileApps(_ query: String, limit: Int = 50) async throws -> [MobileApp] {
        guard let headers = await headers() else { return [] }

        let filter = "contains(displayName, \(ODataFilter.literal(query)))"
        let escapedFilter = ODataFilter.encode(filter)
        let url = "\(baseUrl)/deviceAppManagement/mobileApps?$filter=\(escapedFilter)&$top=\(limit)"

        let response: MobileAppsResponse = try await fetch(url: url, headers: headers)
        return response.value
    }

    // MARK: - Device Actions

    public func syncDevices(_ deviceIds: [String]) async throws -> [BulkActionResult] {
        guard let headers = await headers() else { return [] }

        return await ActivityLog.shared.perform("Sync devices", service: "Microsoft Graph", serials: ActivityLog.shared.serials(forDeviceIds: deviceIds)) {
        await withTaskGroup(of: BulkActionResult.self) { group in
            for deviceId in deviceIds {
                group.addTask {
                    let url = "\(self.baseUrl)/deviceManagement/managedDevices/\(deviceId)/syncDevice"
                    do {
                        try await self.postAction(url: url, headers: headers)
                        return BulkActionResult(deviceId: deviceId, success: true)
                    } catch {
                        return BulkActionResult(deviceId: deviceId, success: false, error: error.localizedDescription)
                    }
                }
            }
            var results: [BulkActionResult] = []
            for await result in group { results.append(result) }
            return results
        }
        }
    }

    public func rebootDevices(_ deviceIds: [String]) async throws -> [BulkActionResult] {
        guard let headers = await headers() else { return [] }

        return await ActivityLog.shared.perform("Restart devices", service: "Microsoft Graph", serials: ActivityLog.shared.serials(forDeviceIds: deviceIds)) {
        await withTaskGroup(of: BulkActionResult.self) { group in
            for deviceId in deviceIds {
                group.addTask {
                    let url = "\(self.baseUrl)/deviceManagement/managedDevices/\(deviceId)/rebootNow"
                    do {
                        try await self.postAction(url: url, headers: headers)
                        return BulkActionResult(deviceId: deviceId, success: true)
                    } catch {
                        return BulkActionResult(deviceId: deviceId, success: false, error: error.localizedDescription)
                    }
                }
            }
            var results: [BulkActionResult] = []
            for await result in group { results.append(result) }
            return results
        }
        }
    }

    public func remoteLockDevices(_ deviceIds: [String], pin: String? = nil) async throws -> [BulkActionResult] {
        guard let headers = await headers() else { return [] }

        return await ActivityLog.shared.perform("Lock devices", service: "Microsoft Graph", serials: ActivityLog.shared.serials(forDeviceIds: deviceIds)) {
        await withTaskGroup(of: BulkActionResult.self) { group in
            for deviceId in deviceIds {
                group.addTask {
                    let url = "\(self.baseUrl)/deviceManagement/managedDevices/\(deviceId)/remoteLock"
                    do {
                        if let pin = pin {
                            try await self.postAction(url: url, body: ["pin": pin], headers: headers)
                        } else {
                            try await self.postAction(url: url, headers: headers)
                        }
                        return BulkActionResult(deviceId: deviceId, success: true)
                    } catch {
                        return BulkActionResult(deviceId: deviceId, success: false, error: error.localizedDescription)
                    }
                }
            }
            var results: [BulkActionResult] = []
            for await result in group { results.append(result) }
            return results
        }
        }
    }

    /// Factory-reset devices. The request body is trimmed to the keys the given
    /// platform accepts — see `WipeOptions.requestBody(for:)`. `.other` sends
    /// only `keepEnrollmentData`/`keepUserData`, which every platform takes.
    public func wipeDevices(
        _ deviceIds: [String],
        options: WipeOptions = WipeOptions(),
        platform: DevicePlatform = .other
    ) async throws -> [BulkActionResult] {
        try await wipeDevices(deviceIds.map { (id: $0, platform: platform) }, options: options)
    }

    /// Factory-reset devices whose platforms are already known, so a mixed
    /// macOS/Windows selection still gets the right options per device.
    public func wipeDevices(_ devices: [IntuneDevice], options: WipeOptions = WipeOptions()) async throws -> [BulkActionResult] {
        try await wipeDevices(devices.map { (id: $0.id, platform: $0.platform) }, options: options)
    }

    private func wipeDevices(_ targets: [(id: String, platform: DevicePlatform)], options: WipeOptions) async throws -> [BulkActionResult] {
        guard let headers = await headers() else { return [] }

        return await ActivityLog.shared.perform("Erase devices", service: "Microsoft Graph", serials: ActivityLog.shared.serials(forDeviceIds: targets.map(\.id))) {
        await withTaskGroup(of: BulkActionResult.self) { group in
            for target in targets {
                group.addTask {
                    let url = "\(self.baseUrl)/deviceManagement/managedDevices/\(target.id)/wipe"
                    do {
                        try await self.postAction(url: url, body: options.requestBody(for: target.platform), headers: headers)
                        return BulkActionResult(deviceId: target.id, success: true)
                    } catch {
                        return BulkActionResult(deviceId: target.id, success: false, error: error.localizedDescription)
                    }
                }
            }
            var results: [BulkActionResult] = []
            for await result in group { results.append(result) }
            return results
        }
        }
    }

    /// Retire devices — removes company data and unenrolls, leaving personal
    /// data intact (POST .../retire).
    public func retireDevices(_ deviceIds: [String]) async throws -> [BulkActionResult] {
        guard let headers = await headers() else { return [] }

        return await ActivityLog.shared.perform("Retire devices", service: "Microsoft Graph", serials: ActivityLog.shared.serials(forDeviceIds: deviceIds)) {
        await withTaskGroup(of: BulkActionResult.self) { group in
            for deviceId in deviceIds {
                group.addTask {
                    let url = "\(self.baseUrl)/deviceManagement/managedDevices/\(deviceId)/retire"
                    do {
                        try await self.postAction(url: url, headers: headers)
                        return BulkActionResult(deviceId: deviceId, success: true)
                    } catch {
                        return BulkActionResult(deviceId: deviceId, success: false, error: error.localizedDescription)
                    }
                }
            }
            var results: [BulkActionResult] = []
            for await result in group { results.append(result) }
            return results
        }
        }
    }

    // MARK: - Proactive Remediations

    private struct DeviceHealthScriptRef: Decodable { let id: String }

    private static func utcParts() -> (date: String, time: String, stamp: String) {
        let f = DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        let date = f.string(from: Date())
        f.dateFormat = "HH:mm:ss"
        let time = f.string(from: Date())
        return (date, time, "\(date) \(time)")
    }

    /// Create a proactive remediation (deviceHealthScript) and assign it to a
    /// group with a run-once schedule. Returns the new script id.
    @discardableResult
    public func deployRemediation(displayName: String, detectionScript: String, remediationScript: String, group groupNameOrId: String, description: String? = nil) async throws -> String {
        guard let headers = await headers() else { throw GraphServiceError.notAuthenticated }
        guard let groupId = try await resolveGroupId(groupNameOrId) else {
            throw GraphServiceError.notFound("group \(groupNameOrId)")
        }

        let createBody: [String: Any] = [
            "displayName": displayName,
            "description": description ?? "Deployed by FleetMate",
            "publisher": "FleetMate",
            "runAsAccount": "system",
            "enforceSignatureCheck": false,
            "runAs32Bit": false,
            "detectionScriptContent": Data(detectionScript.utf8).base64EncodedString(),
            "remediationScriptContent": Data(remediationScript.utf8).base64EncodedString(),
        ]
        let created: DeviceHealthScriptRef = try await post(url: "\(baseUrl)/deviceManagement/deviceHealthScripts", body: createBody, headers: headers)

        let now = GraphService.utcParts()
        let assignBody: [String: Any] = [
            "deviceHealthScriptAssignments": [[
                "target": [
                    "@odata.type": "#microsoft.graph.groupAssignmentTarget",
                    "groupId": groupId,
                ],
                "runRemediationScript": true,
                "runSchedule": [
                    "@odata.type": "#microsoft.graph.deviceHealthScriptRunOnceSchedule",
                    "date": now.date,
                    "time": now.time,
                    "useUtc": true,
                ],
            ]],
        ]
        try await postAction(url: "\(baseUrl)/deviceManagement/deviceHealthScripts/\(created.id)/assign", body: assignBody, headers: headers)
        return created.id
    }

    /// Deploy the Cimian push trigger remediation to a group — a proactive
    /// remediation that writes `.cimian.headless` on target Windows devices to
    /// force an immediate managed software update run.
    @discardableResult
    public func deployCimianPushRemediation(group groupNameOrId: String) async throws -> String {
        let stamp = GraphService.utcParts().stamp
        let detectionScript = """
        # Cimian Push - Detection Script
        # Exit 0 = remediation needed (trigger file does not exist)
        # Exit 1 = no action needed (trigger file already exists or MSU is running)

        $triggerFile = 'C:\\ProgramData\\ManagedInstalls\\.cimian.headless'
        $msuProcess = Get-Process -Name 'managedsoftwareupdate' -ErrorAction SilentlyContinue

        if ($msuProcess) {
            Write-Output 'managedsoftwareupdate is already running'
            exit 1
        }

        if (Test-Path $triggerFile) {
            $age = (Get-Date) - (Get-Item $triggerFile).LastWriteTime
            if ($age.TotalMinutes -lt 5) {
                Write-Output 'Trigger file exists and is recent'
                exit 1
            }
        }

        Write-Output 'Cimian push trigger needed'
        exit 0
        """
        let remediationScript = """
        # Cimian Push - Remediation Script
        # Creates .cimian.headless trigger file for CimianWatcher to pick up

        $managedInstallsDir = 'C:\\ProgramData\\ManagedInstalls'
        $triggerFile = Join-Path $managedInstallsDir '.cimian.headless'

        if (-not (Test-Path $managedInstallsDir)) {
            New-Item -ItemType Directory -Path $managedInstallsDir -Force | Out-Null
        }

        $content = @"
        Bootstrap triggered at: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        Mode: Headless
        Triggered by: FleetMate Intune Push
        "@

        Set-Content -Path $triggerFile -Value $content -Force
        Write-Output "Cimian push trigger created at $triggerFile"

        $svc = Get-Service -Name 'CimianWatcher' -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne 'Running') {
            Start-Service -Name 'CimianWatcher' -ErrorAction SilentlyContinue
            Write-Output 'CimianWatcher service was stopped, started it'
        }
        """
        return try await deployRemediation(
            displayName: "Cimian Push Trigger - \(stamp)",
            detectionScript: detectionScript,
            remediationScript: remediationScript,
            group: groupNameOrId,
            description: "FleetMate-initiated Cimian push trigger. Creates .cimian.headless to force an immediate managed software update run.")
    }

    // MARK: - Entra Users

    public func getUser(_ userPrincipalNameOrId: String, includeGroups: Bool = false) async throws -> EntraUser? {
        let cacheKey = userPrincipalNameOrId.lowercased()
        if let cached = userCache[cacheKey], Date() < cached.expiry {
            return cached.user
        }

        guard let headers = await headers() else { return nil }

        let escapedId = userPrincipalNameOrId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? userPrincipalNameOrId
        // Graph returns almost none of the inspector fields (incl. accountEnabled)
        // by default, so request them explicitly.
        let url = "\(baseUrl)/users/\(escapedId)?$select=\(EntraUser.inspectorSelect)"

        var user: EntraUser = try await fetch(url: url, headers: headers)

        if includeGroups {
            user.memberOf = try await getUserGroups(userPrincipalNameOrId)
        }

        userCache[cacheKey] = (user, Date().addingTimeInterval(cacheDuration))
        return user
    }

    /// The user's manager (nil when none / not permitted). The manager endpoint
    /// 404s when a user has no manager, which surfaces as a thrown error here.
    public func getUserManager(_ userPrincipalNameOrId: String) async throws -> EntraUserRef? {
        guard let headers = await headers() else { return nil }
        let escapedId = userPrincipalNameOrId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? userPrincipalNameOrId
        let url = "\(baseUrl)/users/\(escapedId)/manager?$select=id,displayName,userPrincipalName,jobTitle"
        return try? await fetch(url: url, headers: headers) as EntraUserRef
    }

    /// Devices the user has registered / signed in to (Entra device objects).
    public func getUserDevices(_ userPrincipalNameOrId: String) async throws -> [EntraDevice] {
        guard let headers = await headers() else { return [] }
        let escapedId = userPrincipalNameOrId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? userPrincipalNameOrId
        var url = "\(baseUrl)/users/\(escapedId)/registeredDevices"
        var devices: [EntraDevice] = []
        while URL(string: url) != nil {
            let response: EntraDeviceListResponse = try await fetch(url: url, headers: headers)
            devices.append(contentsOf: response.value)
            if let nextLink = response.nextLink { url = nextLink } else { break }
        }
        return devices
    }

    public func getUserGroups(_ userPrincipalNameOrId: String) async throws -> [EntraGroup] {
        guard let headers = await headers() else { return [] }

        let escapedId = userPrincipalNameOrId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? userPrincipalNameOrId
        var url = "\(baseUrl)/users/\(escapedId)/memberOf"
        var groups: [EntraGroup] = []

        while let _ = URL(string: url) {
            let response: UserMemberOfResponse = try await fetch(url: url, headers: headers)

            for obj in response.value where obj.isGroup {
                groups.append(EntraGroup(
                    id: obj.id,
                    displayName: obj.displayName,
                    description: obj.description,
                    mail: nil,
                    mailEnabled: nil,
                    securityEnabled: nil,
                    groupTypes: nil
                ))
            }

            if let nextLink = response.nextLink {
                url = nextLink
            } else {
                break
            }
        }

        return groups
    }

    public func searchUsers(_ query: String, limit: Int = 25) async throws -> [EntraUser] {
        guard let headers = await headers() else { return [] }

        let q = ODataFilter.literal(query)
        let filter = "startswith(displayName, \(q)) or startswith(userPrincipalName, \(q)) or startswith(mail, \(q))"
        let escapedFilter = ODataFilter.encode(filter)
        // Explicit $select so the row's enabled/disabled state is correct.
        let url = "\(baseUrl)/users?$filter=\(escapedFilter)&$top=\(limit)&$select=\(EntraUser.rowSelect)"

        let response: EntraUserListResponse = try await fetch(url: url, headers: headers)
        return response.value
    }

    public func checkGroupMembership(user userPrincipalNameOrId: String, group groupNameOrId: String) async throws -> Bool {
        guard let headers = await headers() else { return false }

        // Get group ID if name was provided
        var groupId = groupNameOrId
        if UUID(uuidString: groupNameOrId) == nil {
            guard let group = try await getGroupByName(groupNameOrId) else { return false }
            groupId = group.id ?? ""
        }

        // Get user
        guard let user = try await getUser(userPrincipalNameOrId) else { return false }

        let url = "\(baseUrl)/users/\(user.id ?? "")/checkMemberGroups"
        let body: [String: Any] = ["groupIds": [groupId]]

        let response: CheckMemberGroupsResponse = try await post(url: url, body: body, headers: headers)
        return response.value.contains(groupId)
    }

    // MARK: - Entra Groups

    public func getGroupByName(_ displayName: String) async throws -> EntraGroup? {
        let cacheKey = displayName.lowercased()
        if let cached = groupCache[cacheKey], Date() < cached.expiry {
            return cached.group
        }

        guard let headers = await headers() else { return nil }

        let filter = ODataFilter.equals("displayName", displayName)
        let escapedFilter = ODataFilter.encode(filter)
        let url = "\(baseUrl)/groups?$filter=\(escapedFilter)"

        let response: EntraGroupListResponse = try await fetch(url: url, headers: headers)
        if let group = response.value.first {
            groupCache[cacheKey] = (group, Date().addingTimeInterval(cacheDuration))
            return group
        }
        return nil
    }

    public func getGroupById(_ groupId: String) async throws -> EntraGroup? {
        guard let headers = await headers() else { return nil }

        let url = "\(baseUrl)/groups/\(groupId)"
        return try await fetch(url: url, headers: headers)
    }

    public func getGroupMembers(_ groupNameOrId: String, limit: Int = 100) async throws -> [EntraUser] {
        guard let headers = await headers() else { return [] }

        // Get group ID if name was provided
        var groupId = groupNameOrId
        if UUID(uuidString: groupNameOrId) == nil {
            guard let group = try await getGroupByName(groupNameOrId) else { return [] }
            groupId = group.id ?? ""
        }

        var url = "\(baseUrl)/groups/\(groupId)/members?$top=\(pageSize(for: limit))"
        var members: [EntraUser] = []

        while let _ = URL(string: url), members.count < limit {
            let response: GroupMembersResponse = try await fetch(url: url, headers: headers)
            members.append(contentsOf: response.value)

            if let nextLink = response.nextLink {
                url = nextLink
            } else {
                break
            }
        }

        return Array(members.prefix(limit))
    }

    /// User members of a group, transitively — users in nested subgroups are
    /// included, devices are excluded by the OData cast. Lean projection: just
    /// what a list row needs; the inspector fetches the full profile on demand.
    public func getGroupUserMembersTransitive(_ groupNameOrId: String, limit: Int = 5000) async throws -> [EntraUser] {
        guard let headers = await headers() else { return [] }

        var groupId = groupNameOrId
        if UUID(uuidString: groupNameOrId) == nil {
            guard let group = try await getGroupByName(groupNameOrId) else { return [] }
            groupId = group.id ?? ""
        }

        let select = "$select=id,displayName,userPrincipalName,mail,accountEnabled,jobTitle,department"
        var url = "\(baseUrl)/groups/\(groupId)/transitiveMembers/microsoft.graph.user?\(select)&$top=\(pageSize(for: limit))"
        var users: [EntraUser] = []

        while URL(string: url) != nil, users.count < limit {
            let response: GroupMembersResponse = try await fetch(url: url, headers: headers)
            users.append(contentsOf: response.value)
            if let nextLink = response.nextLink { url = nextLink } else { break }
        }

        return Array(users.prefix(limit))
    }

    /// User members for many groups in one `$batch` round trip per 20 — the
    /// fallback when there is no single umbrella group to walk transitively.
    /// Failed sub-requests are skipped, mirroring the device batch above.
    public func getGroupUserMembersBatch(_ groupIds: [String]) async throws -> [String: [EntraUser]] {
        guard !groupIds.isEmpty, let headers = await headers() else { return [:] }

        var results: [String: [EntraUser]] = [:]
        for chunk in stride(from: 0, to: groupIds.count, by: 20).map({ Array(groupIds[$0..<min($0 + 20, groupIds.count)]) }) {
            let requests: [[String: Any]] = chunk.map { id in
                ["id": id, "method": "GET",
                 "url": "/groups/\(id)/members/microsoft.graph.user?$select=id,displayName,userPrincipalName,mail,accountEnabled,jobTitle,department&$top=999"]
            }
            let response: GroupUserMembersBatchResponse = try await post(
                url: "\(baseUrl)/$batch", body: ["requests": requests], headers: headers
            )
            for item in response.responses where item.status == 200 {
                results[item.id] = item.body?.value ?? []
            }
        }
        return results
    }

    private struct GroupUserMembersBatchResponse: Decodable {
        let responses: [Item]

        struct Item: Decodable {
            let id: String
            let status: Int
            let body: GroupMembersResponse?

            enum CodingKeys: String, CodingKey { case id, status, body }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                id = try c.decode(String.self, forKey: .id)
                status = try c.decode(Int.self, forKey: .status)
                // Error bodies aren't user lists — absence, not a throw.
                body = try? c.decodeIfPresent(GroupMembersResponse.self, forKey: .body)
            }
        }
    }

    public func getGroupDeviceMembers(_ groupId: String, limit: Int = 100) async throws -> [EntraDevice] {
        guard let headers = await headers() else { return [] }

        var url = "\(baseUrl)/groups/\(groupId)/members/microsoft.graph.device?$top=\(pageSize(for: limit))"
        var devices: [EntraDevice] = []

        while let _ = URL(string: url), devices.count < limit {
            let response: EntraDeviceListResponse = try await fetch(url: url, headers: headers)
            devices.append(contentsOf: response.value)

            if let nextLink = response.nextLink {
                url = nextLink
            } else {
                break
            }
        }

        return Array(devices.prefix(limit))
    }

    /// Device members for many groups in one round trip per 20 groups, via
    /// Graph `$batch`. Through the aze transport every request is a full
    /// container exec serialized per domain, so batching is the difference
    /// between seconds and minutes when warming a whole tab's groups.
    /// Failed sub-requests are skipped — callers treat absence as "not loaded".
    public func getGroupDeviceMembersBatch(_ groupIds: [String]) async throws -> [String: [EntraDevice]] {
        guard !groupIds.isEmpty, let headers = await headers() else { return [:] }

        var results: [String: [EntraDevice]] = [:]
        for chunk in stride(from: 0, to: groupIds.count, by: 20).map({ Array(groupIds[$0..<min($0 + 20, groupIds.count)]) }) {
            let requests: [[String: Any]] = chunk.map { id in
                ["id": id, "method": "GET",
                 "url": "/groups/\(id)/members/microsoft.graph.device?$top=999"]
            }
            let response: GroupMembersBatchResponse = try await post(
                url: "\(baseUrl)/$batch", body: ["requests": requests], headers: headers
            )
            for item in response.responses where item.status == 200 {
                results[item.id] = item.body?.value ?? []
            }
        }
        return results
    }

    private struct GroupMembersBatchResponse: Decodable {
        let responses: [Item]

        struct Item: Decodable {
            let id: String
            let status: Int
            let body: EntraDeviceListResponse?

            enum CodingKeys: String, CodingKey { case id, status, body }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                id = try c.decode(String.self, forKey: .id)
                status = try c.decode(Int.self, forKey: .status)
                // Error bodies aren't device lists — absence, not a throw.
                body = try? c.decodeIfPresent(EntraDeviceListResponse.self, forKey: .body)
            }
        }
    }

    public func searchGroups(_ query: String, limit: Int = 999) async throws -> [EntraGroup] {
        guard let headers = await headers() else { return [] }

        let filter = "startswith(displayName, \(ODataFilter.literal(query)))"
        let escapedFilter = ODataFilter.encode(filter)
        var url = "\(baseUrl)/groups?$filter=\(escapedFilter)&$top=\(pageSize(for: limit))"

        // Paginate: a prefix like "Devices-" matches far more than one page, and
        // the caller filters the full set client-side (so e.g. "Shared-" can match
        // "Devices-Shared-*").
        var groups: [EntraGroup] = []
        while URL(string: url) != nil, groups.count < limit {
            let response: EntraGroupListResponse = try await fetch(url: url, headers: headers)
            groups.append(contentsOf: response.value)
            if let nextLink = response.nextLink { url = nextLink } else { break }
        }
        return Array(groups.prefix(limit))
    }

    // MARK: - Entra Writes (group membership, user state)

    /// Resolve a group name or id to its object id (passes ids through).
    private func resolveGroupId(_ groupNameOrId: String) async throws -> String? {
        if UUID(uuidString: groupNameOrId) != nil { return groupNameOrId }
        return try await getGroupByName(groupNameOrId)?.id
    }

    /// Resolve a user UPN or id to its object id (passes ids through).
    private func resolveUserId(_ userPrincipalNameOrId: String) async throws -> String? {
        if UUID(uuidString: userPrincipalNameOrId) != nil { return userPrincipalNameOrId }
        return try await getUser(userPrincipalNameOrId)?.id
    }

    /// Add a directory object (user or device) to a group.
    public func addGroupMember(group groupNameOrId: String, objectId: String) async throws {
        guard let headers = await headers() else { throw GraphServiceError.notAuthenticated }
        guard let groupId = try await resolveGroupId(groupNameOrId) else {
            throw GraphServiceError.notFound("group \(groupNameOrId)")
        }
        let url = "\(baseUrl)/groups/\(groupId)/members/$ref"
        let body: [String: Any] = ["@odata.id": "\(baseUrl)/directoryObjects/\(objectId)"]
        try await postAction(url: url, body: body, headers: headers)
    }

    /// Remove a directory object from a group.
    public func removeGroupMember(group groupNameOrId: String, objectId: String) async throws {
        guard let headers = await headers() else { throw GraphServiceError.notAuthenticated }
        guard let groupId = try await resolveGroupId(groupNameOrId) else {
            throw GraphServiceError.notFound("group \(groupNameOrId)")
        }
        let url = "\(baseUrl)/groups/\(groupId)/members/\(objectId)/$ref"
        try await deleteAction(url: url, headers: headers)
    }

    /// Enable or disable a user account (PATCH accountEnabled).
    public func setUserAccountEnabled(_ userPrincipalNameOrId: String, enabled: Bool) async throws {
        guard let headers = await headers() else { throw GraphServiceError.notAuthenticated }
        guard let userId = try await resolveUserId(userPrincipalNameOrId) else {
            throw GraphServiceError.notFound("user \(userPrincipalNameOrId)")
        }
        let url = "\(baseUrl)/users/\(userId)"
        try await patchAction(url: url, body: ["accountEnabled": enabled], headers: headers)
    }

    // MARK: - Private Helpers

    // Every Graph request, over either transport, passes through these and is
    // listed in the Activity Log.

    func fetchData(url: String, headers: HTTPHeaders, extraHeaders: [String: String] = [:]) async throws -> Data {
        try await logged("GET", url) { try await transportFetchData(url: url, headers: headers, extraHeaders: extraHeaders) }
    }

    func fetch<T: Decodable>(url: String, headers: HTTPHeaders, extraHeaders: [String: String] = [:]) async throws -> T {
        let value: T = try await logged("GET", url) { try await transportFetch(url: url, headers: headers, extraHeaders: extraHeaders) }
        if let list = value as? IntuneDeviceListResponse {
            for device in list.value { ActivityLog.shared.remember(serial: device.serialNumber, forDeviceId: device.id) }
        }
        return value
    }

    func postAction(url: String, body: [String: Any]? = nil, headers: HTTPHeaders) async throws {
        try await logged("POST", url) { try await transportPostAction(url: url, body: body, headers: headers) }
    }

    func patchAction(url: String, body: [String: Any], headers: HTTPHeaders) async throws {
        try await logged("PATCH", url) { try await transportPatchAction(url: url, body: body, headers: headers) }
    }

    func deleteAction(url: String, headers: HTTPHeaders) async throws {
        try await logged("DELETE", url) { try await transportDeleteAction(url: url, headers: headers) }
    }

    func post<T: Decodable>(url: String, body: [String: Any], headers: HTTPHeaders) async throws -> T {
        try await logged("POST", url) { try await transportPost(url: url, body: body, headers: headers) }
    }

    private func logged<T>(_ method: String, _ url: String, _ work: () async throws -> T) async throws -> T {
        let started = Date()
        do {
            let value = try await work()
            ActivityLog.shared.record(service: "Microsoft Graph", method: method, url: URL(string: url), status: nil,
                                      startedAt: started, duration: Date().timeIntervalSince(started))
            return value
        } catch {
            ActivityLog.shared.record(service: "Microsoft Graph", method: method, url: URL(string: url), status: nil,
                                      startedAt: started, duration: Date().timeIntervalSince(started),
                                      failure: ActivityLog.describe(error))
            throw error
        }
    }

    private func transportFetchData(url: String, headers: HTTPHeaders, extraHeaders: [String: String]) async throws -> Data {
        if useAze {
            return try await azeTransport.send(GraphRequest(method: .get, url: url, headers: extraHeaders))
        }
        var headers = headers
        for (name, value) in extraHeaders { headers.add(name: name, value: value) }
        return try await GraphThrottle.withRetry("GET \(url)") {
            try await withCheckedThrowingContinuation { continuation in
                session.request(url, headers: headers)
                    .validate()
                    .responseData { response in
                        switch response.result {
                        case .success(let data): continuation.resume(returning: data)
                        case .failure(let error):
                            continuation.resume(throwing: GraphThrottle.classify(response.response, error: error))
                        }
                    }
            }
        }
    }

    private func transportFetch<T: Decodable>(url: String, headers: HTTPHeaders, extraHeaders: [String: String]) async throws -> T {
        if useAze {
            let data = try await azeTransport.send(GraphRequest(method: .get, url: url, headers: extraHeaders))
            return try GraphService.graphDecoder.decode(T.self, from: data)
        }
        var headers = headers
        for (name, value) in extraHeaders { headers.add(name: name, value: value) }
        return try await GraphThrottle.withRetry("GET \(url)") {
            try await withCheckedThrowingContinuation { continuation in
                session.request(url, headers: headers)
                    .validate()
                    .responseDecodable(of: T.self) { response in
                        switch response.result {
                        case .success(let value):
                            continuation.resume(returning: value)
                        case .failure(let error):
                            continuation.resume(throwing: GraphThrottle.classify(response.response, error: error))
                        }
                    }
            }
        }
    }

    private func transportPostAction(url: String, body: [String: Any]?, headers: HTTPHeaders) async throws {
        if useAze {
            let bodyData = try body.map { try JSONSerialization.data(withJSONObject: $0) }
            _ = try await azeTransport.send(GraphRequest(method: .post, url: url, body: bodyData))
            return
        }
        try await GraphThrottle.withRetry("POST \(url)") {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let request: DataRequest
                if let body = body {
                    request = session.request(url, method: .post, parameters: body, encoding: JSONEncoding.default, headers: headers)
                } else {
                    request = session.request(url, method: .post, headers: headers)
                }
                request.validate().response { response in
                    switch response.result {
                    case .success:
                        continuation.resume()
                    case .failure(let error):
                        continuation.resume(throwing: GraphThrottle.classify(response.response, error: error))
                    }
                }
            }
        }
    }

    private func transportPatchAction(url: String, body: [String: Any], headers: HTTPHeaders) async throws {
        if useAze {
            let bodyData = try JSONSerialization.data(withJSONObject: body)
            _ = try await azeTransport.send(GraphRequest(method: .patch, url: url, body: bodyData))
            return
        }
        try await GraphThrottle.withRetry("PATCH \(url)") {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                session.request(url, method: .patch, parameters: body, encoding: JSONEncoding.default, headers: headers)
                    .validate()
                    .response { response in
                        switch response.result {
                        case .success:
                            continuation.resume()
                        case .failure(let error):
                            continuation.resume(throwing: GraphThrottle.classify(response.response, error: error))
                        }
                    }
            }
        }
    }

    private func transportDeleteAction(url: String, headers: HTTPHeaders) async throws {
        if useAze {
            _ = try await azeTransport.send(GraphRequest(method: .delete, url: url))
            return
        }
        try await GraphThrottle.withRetry("DELETE \(url)") {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                session.request(url, method: .delete, headers: headers)
                    .validate()
                    .response { response in
                        switch response.result {
                        case .success:
                            continuation.resume()
                        case .failure(let error):
                            continuation.resume(throwing: GraphThrottle.classify(response.response, error: error))
                        }
                    }
            }
        }
    }

    private func transportPost<T: Decodable>(url: String, body: [String: Any], headers: HTTPHeaders) async throws -> T {
        if useAze {
            let bodyData = try JSONSerialization.data(withJSONObject: body)
            let data = try await azeTransport.send(GraphRequest(method: .post, url: url, body: bodyData))
            return try GraphService.graphDecoder.decode(T.self, from: data)
        }
        return try await GraphThrottle.withRetry("POST \(url)") {
            try await withCheckedThrowingContinuation { continuation in
                session.request(url, method: .post, parameters: body, encoding: JSONEncoding.default, headers: headers)
                    .validate()
                    .responseDecodable(of: T.self) { response in
                        switch response.result {
                        case .success(let value):
                            continuation.resume(returning: value)
                        case .failure(let error):
                            continuation.resume(throwing: GraphThrottle.classify(response.response, error: error))
                        }
                    }
            }
        }
    }
}
