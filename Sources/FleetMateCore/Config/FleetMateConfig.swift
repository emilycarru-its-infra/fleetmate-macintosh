import Foundation
import Yams

/// Configuration for FleetMate
///
/// Credentials are loaded in order of precedence:
/// 1. Environment variables (highest priority, for CI/CD)
/// 2. macOS Keychain (for developer workstations)
/// 3. .env files (legacy fallback)
/// 4. Config YAML files (default values)
///
/// Required Environment Variables:
/// - REPORTMATE_URL: ReportMate API base URL
/// - REPORTMATE_PASSPHRASE: ReportMate API passphrase
/// - SNIPE_URL: Snipe-IT instance URL
/// - SNIPE_API_KEY: Snipe-IT API key
/// - GRAPH_TENANT_ID: Azure AD tenant ID for Microsoft Graph
/// - GRAPH_CLIENT_ID: Azure AD application client ID
/// - GRAPH_CLIENT_SECRET: Azure AD application client secret (optional)
/// - DEVOPS_ORGANIZATION: Azure DevOps organization name
/// - DEVOPS_PROJECT: Azure DevOps project name
/// - DEVOPS_CLIENT_ID: Azure AD app client ID for OAuth2 SSO (optional)
/// - DEVOPS_TENANT_ID: Azure AD tenant ID for OAuth2 SSO (optional)
/// NOTE: NO PAT (Personal Access Token) — Azure DevOps uses SSO only.
/// - TDX_BASE_URL: TeamDynamix Web API base URL
/// - TDX_APP_ID: TeamDynamix application ID
/// - TDX_USERNAME: TeamDynamix username (for regular auth)
/// - TDX_PASSWORD: TeamDynamix password (for regular auth)
/// - TDX_BEID: TeamDynamix BEID (for admin auth)
/// - TDX_WEB_SERVICES_KEY: TeamDynamix web services key (for admin auth)
public struct FleetMateConfig: Codable {
    // ReportMate API settings
    public var reportMateUrl: String?
    public var reportMatePassphrase: String?
    /// When set, FleetMate authenticates to the ReportMate API with a short-lived
    /// Entra bearer token minted for this audience (app/client id or api:// URI)
    /// off the operator's `fleetmate login` session, instead of the passphrase.
    /// Unset → legacy passphrase. Deployments set it in config.yaml or the
    /// configuration profile (reportMateOidcAudience).
    public var reportMateOidcAudience: String?

    /// Base URL of the Teams channel-message search API (`fleetmate teams`).
    /// Unset → Teams search is off. config.yaml `teams_api_url`, profile
    /// `teamsApiUrl`, or FLEETMATE_TEAMS_API_URL.
    public var teamsApiUrl: String?
    /// Scope the operator's `az` token is minted for when calling that API,
    /// such as `<application id URI>/.default`. config.yaml `teams_api_scope`,
    /// profile `teamsApiScope`, or FLEETMATE_TEAMS_API_SCOPE.
    public var teamsApiScope: String?
    /// Declared purpose sent with every Teams search request as
    /// `X-Vantage-Purpose`. config.yaml `teams_api_purpose`, profile
    /// `teamsApiPurpose`, or FLEETMATE_TEAMS_API_PURPOSE; unset → the
    /// service's default.
    public var teamsApiPurpose: String?
    /// Extra hosts whose links in Teams search results may be opened, beside
    /// the Microsoft Teams and SharePoint hosts allowed by default; comma
    /// separated, a leading `*.` or bare domain also allows its subdomains.
    /// config.yaml `teams_link_hosts`, profile `teamsLinkHosts`, or
    /// FLEETMATE_TEAMS_LINK_HOSTS.
    public var teamsLinkHosts: String?
    /// Team ID selected on first opening Teams, supplied by YAML or managed preferences.
    public var teamsDefaultTeam: String?
    /// Channel IDs to preload in the sidebar, separated by commas or newlines.
    public var teamsDefaultChannels: String?

    public var preloadedTeamsChannelIDs: [String] {
        (teamsDefaultChannels ?? "").split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Key Vault holding the Apple School / Business Manager API credentials,
    /// read with the operator's `az` sign-in. Unset → no Apple organization.
    public var appleOrgKeyVault: String?
    /// One secret prefix per organization (`<prefix>ClientId`, `<prefix>KeyId`,
    /// `<prefix>PrivateKeyPem`). Unset → the single default prefix.
    public var appleOrgSecretPrefixes: [String]?

    /// The Apple organizations to read, one per prefix in the configured vault.
    public var appleOrgSources: [AppleOrgSource] {
        guard let vault = appleOrgKeyVault?.trimmingCharacters(in: .whitespaces), !vault.isEmpty else { return [] }
        let prefixes = (appleOrgSecretPrefixes ?? []).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return (prefixes.isEmpty ? [AppleOrgSource.defaultPrefix] : prefixes).map { AppleOrgSource(vault: vault, prefix: $0) }
    }
    

    // Snipe-IT settings
    public var snipeUrl: String?
    public var snipeApiKey: String?
    /// When set, FleetMate authenticates to the Snipe-IT API with an Entra bearer
    /// token minted for this audience off the operator's `fleetmate login` session
    /// instead of the shared API key. Unset → legacy API key (dormant). Lights up
    /// once Snipe-IT's OIDC guard ships and a Snipe API app registration exists.
    public var snipeOidcAudience: String?
    public var snipeAuthMethod: SnipeAuthMethod = .auto

    /// Which inventory system `fleetmate inventory` talks to: `snipe` (default)
    /// or `cellarum`. One switch moves every inventory operation across; the
    /// operation names stay the same. YAML `inventory_backend`, profile
    /// `inventoryBackend`, or FLEETMATE_INVENTORY_BACKEND.
    public var inventoryBackend: String?
    /// Ledgine deployment root (with or without `/api/v1`), from `ledgine_url` or its
    /// earlier name `cellarum_url`; the audience below is named the same way.
    public var cellarumUrl: String?
    /// Where Ledgine's web app is served, for "Open in Ledgine" links.
    public var ledgineWebUrl: String?
    /// Entra audience for a Cellarum bearer token minted off the operator's sign-in.
    public var cellarumOidcAudience: String?
    /// Scoped Cellarum API key, sent as X-API-Key when no audience is set.
    public var cellarumApiKey: String?
    public var snipeSsoEnabled: Bool = true

    // Microsoft Graph settings - shared tenant
    public var graphTenantId: String?
    // Graph caps $top at 1000 for managedDevices; a large page means the fleet
    // comes back in one round trip instead of many, which matters most over the
    // elevation transport (each page is a separate exec).
    public var graphPageSize: Int = 1000

    // Azure sign-in (used by `fleetmate login`). These are public directory
    // GUIDs, not secrets, so they live in config.yaml (overridable), never
    // secrets.yaml or the configuration profile. Nothing org-specific is built in.
    public var azureTenantId: String?
    public var azureSubscriptionId: String?
    /// Microsoft's multi-tenant authority, used until a tenant is configured.
    public static let defaultAzureTenantId = "organizations"
    /// Tenant used for `az login`: explicit azure config, else the shared Graph
    /// tenant, else the multi-tenant authority.
    public var effectiveAzureTenantId: String {
        [azureTenantId, graphTenantId].compactMap { $0 }.first { !$0.isEmpty } ?? FleetMateConfig.defaultAzureTenantId
    }
    /// Subscription selected after login, when one is configured.
    public var effectiveAzureSubscriptionId: String? {
        guard let id = azureSubscriptionId, !id.isEmpty else { return nil }
        return id
    }

    // OIDC bearer audiences for ReportMate + Snipe-IT (reportMateOidcAudience,
    // snipeOidcAudience). Both APIs verify an Entra token minted from the
    // operator's own SSO session (az account get-access-token --resource
    // <audience>), replacing the shared ReportMate passphrase and Snipe
    // super-key. They are app-registration client IDs, not secrets, and come
    // from config.yaml or the configuration profile; unset falls back to the
    // legacy passphrase/API-key path.

    // Microsoft Graph - Devices (Intune) Service Principal
    // Used for: /deviceManagement/managedDevices
    public var devicesGraphId: String?
    public var devicesGraphSecret: String?
    
    // Microsoft Graph - Systems (Entra) Service Principal
    // Used for: /users, /groups
    public var systemsGraphId: String?
    public var systemsGraphSecret: String?
    
    // Legacy single-credential properties (for backward compatibility)
    public var graphClientId: String?
    public var graphClientSecret: String?

    // Azure DevOps settings
    // NO PAT — Azure DevOps uses SSO only (browser OAuth2 or Azure CLI with Platform SSO).
    public var devopsOrganization: String?
    /// Azure DevOps host. The public build ships a neutral placeholder; the real
    /// host lives in config.yaml (devops_base_url), a configuration profile
    /// (devopsBaseUrl) or AZDEVOPS_URL, never in code.
    public var devopsBaseUrl: String?
    public static let defaultDevopsBaseUrl = "https://azure-devops.example.com"
    /// Configured host without a trailing slash, else the placeholder default.
    public var effectiveDevopsBaseUrl: String {
        let raw = (devopsBaseUrl ?? FleetMateConfig.defaultDevopsBaseUrl)
        return raw.hasSuffix("/") ? String(raw.dropLast()) : raw
    }
    public var devopsProject: String?
    public var devopsClientId: String?
    public var devopsTenantId: String?
    public var devopsDefaultWorkItemType: String = "Bug"

    // TeamDynamix (TDX) settings
    public var tdxBaseUrl: String?
    public var tdxAppId: Int?  // Legacy fallback
    public var tdxTicketingAppId: Int?
    public var tdxAssetsAppId: Int?
    public var tdxUsername: String?
    public var tdxPassword: String?
    public var tdxBeid: String?
    public var tdxWebServicesKey: String?
    public var tdxDefaultTypeId: Int?
    public var tdxDefaultStatusId: Int?
    public var tdxDefaultPriorityId: Int?
    public var tdxDefaultSourceId: Int?
    public var tdxDefaultAccountId: Int?
    public var tdxResponsibleGroupId: Int?  // Group ID for filtering tickets
    
    // TDX SSO Authentication (user-context auth via Entra ID/Shibboleth)
    public var tdxAuthMethod: TdxAuthMethod = .auto
    public var tdxSsoEnabled: Bool = true  // Prefer SSO when available
    public var tdxSsoCallbackPort: Int = 8457  // Localhost callback port
    /// Hosts the single sign-on chain may post a SAML assertion to, beyond
    /// the TDX host itself (a separate Shibboleth service provider).
    public var tdxSsoServiceProviderHosts: [String]?
    /// Identity provider hosts whose pages may hand over a SAML assertion,
    /// beyond Microsoft Entra ID's sign-in hosts.
    public var tdxSsoIdentityProviderHosts: [String]?
    
    // SecureShell settings
    public var secureShell: SecureShellConfig?

    // Manage tab (lab operations over SSH and Screen Sharing)
    public var manage: ManageConfig?
    
    // Tasks settings (multi-provider task management)
    public var tasks: TasksConfig?

    // Deployment repo paths
    public var deploymentPath: String = "deployment"
    public var pkgsinfoPath: String = "deployment/pkgsinfo"
    public var pkgsPath: String = "deployment/pkgs"
    public var manifestsPath: String = "deployment/manifests"
    public var catalogsPath: String = "deployment/catalogs"

    // Local paths
    public var packagesPath: String = "packages"
    public var logPath: String = "~/Library/Logs/FleetMate"
    public var logLevel: String = "info"
    public var cacheMinutes: Int = 5

    // Repo root (detected at runtime)
    public var repoRoot: String?

    // Agent terminal
    /// What a new terminal session runs: empty for a login shell, else a
    /// command line such as `claude` or `codex`. The person's own choice in
    /// Settings wins; this is the managed default.
    public var agentCommand: String?
    /// Open a session when the app starts. Nil means the app's default (on).
    public var agentAutoStart: Bool?
    /// Repositories offered for new sessions until a person edits their own
    /// list: local paths or clone URLs. Managed, so a team shares one set.
    public var repoDefaults: [String] = []
    // Knowledge sources FleetMate keeps its own up-to-date copy of.
    /// Clone URL of the Handbook repository (a Hugo site).
    public var handbookRepoUrl: String?
    /// Where staff read the published Handbook, for "Open on site".
    public var handbookSiteUrl: String?
    /// Clone URL of the repository holding the shared agent skills and hooks.
    public var agentsHubRepoUrl: String?
    /// The subnets fleet addresses are chosen from (see `FleetSubnets`).
    public var fleetSubnets = FleetSubnets()

    // Elevation sessions (see ElevationSettings). Deployment-specific, so they
    // come from config.yaml (elevation_image, elevation_resource_group,
    // elevation_identity_resource_group, elevation_transcript_account), the
    // configuration profile (camelCase) or FLEETMATE_ELEVATION_* variables.
    public var elevationImage: String?
    public var elevationResourceGroup: String?
    public var elevationIdentityResourceGroup: String?
    public var elevationTranscriptAccount: String?
    
    /// Default initializer
    public init() {}

    enum CodingKeys: String, CodingKey {
        case reportMateUrl = "reportmate_url"
        case reportMatePassphrase = "reportmate_passphrase"
        case reportMateOidcAudience = "reportmate_oidc_audience"
        case teamsApiUrl = "teams_api_url"
        case teamsApiScope = "teams_api_scope"
        case teamsApiPurpose = "teams_api_purpose"
        case teamsLinkHosts = "teams_link_hosts"
        case teamsDefaultTeam = "teams_default_team"
        case teamsDefaultChannels = "teams_default_channels"
        case appleOrgKeyVault = "apple_org_key_vault"
        case appleOrgSecretPrefixes = "apple_org_secret_prefixes"
        case snipeUrl = "snipe_url"
        case snipeApiKey = "snipe_api_key"
        case snipeOidcAudience = "snipe_oidc_audience"
        case inventoryBackend = "inventory_backend"
        case cellarumUrl = "cellarum_url"
        case ledgineWebUrl = "ledgine_web_url"
        case cellarumOidcAudience = "cellarum_oidc_audience"
        case cellarumApiKey = "cellarum_api_key"
        case graphTenantId = "graph_tenant_id"
        case azureTenantId = "azure_tenant_id"
        case azureSubscriptionId = "azure_subscription_id"
        case graphClientId = "graph_client_id"
        case graphClientSecret = "graph_client_secret"
        case graphPageSize = "graph_page_size"
        case devicesGraphId = "devices_graph_id"
        case devicesGraphSecret = "devices_graph_secret"
        case systemsGraphId = "systems_graph_id"
        case systemsGraphSecret = "systems_graph_secret"
        case devopsOrganization = "devops_organization"
        case devopsBaseUrl = "devops_base_url"
        case devopsProject = "devops_project"
        // NO PAT — Azure DevOps uses SSO only
        case devopsClientId = "devops_client_id"
        case devopsTenantId = "devops_tenant_id"
        case devopsDefaultWorkItemType = "devops_default_work_item_type"
        case tdxBaseUrl = "tdx_base_url"
        case tdxAppId = "tdx_app_id"
        case tdxTicketingAppId = "tdx_ticketing_app_id"
        case tdxAssetsAppId = "tdx_assets_app_id"
        case tdxUsername = "tdx_username"
        case tdxAuthMethod = "tdx_auth_method"
        case tdxSsoEnabled = "tdx_sso_enabled"
        case tdxSsoCallbackPort = "tdx_sso_callback_port"
        case tdxSsoServiceProviderHosts = "tdx_sso_service_provider_hosts"
        case tdxSsoIdentityProviderHosts = "tdx_sso_identity_provider_hosts"
        case tdxPassword = "tdx_password"
        case tdxBeid = "tdx_beid"
        case tdxWebServicesKey = "tdx_web_services_key"
        case tdxDefaultTypeId = "tdx_default_type_id"
        case tdxDefaultStatusId = "tdx_default_status_id"
        case tdxDefaultPriorityId = "tdx_default_priority_id"
        case tdxDefaultSourceId = "tdx_default_source_id"
        case tdxDefaultAccountId = "tdx_default_account_id"
        case tdxResponsibleGroupId = "tdx_responsible_group_id"
        case secureShell = "secure_shell"
        case manage
        case tasks = "tasks"
        case deploymentPath = "deployment_path"
        case pkgsinfoPath = "pkgsinfo_path"
        case pkgsPath = "pkgs_path"
        case manifestsPath = "manifests_path"
        case catalogsPath = "catalogs_path"
        case packagesPath = "packages_path"
        case logPath = "log_path"
        case logLevel = "log_level"
        case cacheMinutes = "cache_minutes"
        case repoRoot = "repo_root"
        case elevationImage = "elevation_image"
        case elevationResourceGroup = "elevation_resource_group"
        case elevationIdentityResourceGroup = "elevation_identity_resource_group"
        case elevationTranscriptAccount = "elevation_transcript_account"
    }

    static var configPath: String { "\(AppEdition.current.supportDirectory)/config.yaml" }

    /// Load configuration.
    ///
    /// Priority (lowest → highest):
    /// 1. `~/.fleetmate/config.yaml`         — structural/non-credential settings (tasks, paths, etc.)
    /// 2. `~/.config/fleetmate/secrets.yaml` — credentials written by `scripts/setup-secrets.sh`
    /// 3. Keychain                           — credential values written by the Settings UI
    /// 4. Environment variables              — CI/CD override
    public static func load() throws -> FleetMateConfig {
        var config = FleetMateConfig()

        // 1. Structural config from file (tasks, secureShell, paths, log level, etc.)
        let expandedPath = NSString(string: configPath).expandingTildeInPath
        if FileManager.default.fileExists(atPath: expandedPath) {
            if let loaded = loadFromFile(path: expandedPath) {
                config = loaded
            } else {
                // Codable decode failed — fall back to dictionary loader for nested sections
                loadConfigDictionary(path: expandedPath, into: &config)
            }
        }

        // 2. Credentials from ~/.fleetmate/secrets.yaml (written by
        // scripts/setup-secrets.sh), alongside config.yaml. Keychain still
        // overrides below where present.
        loadFromSecretsFile(at: "\(AppEdition.current.supportDirectory)/secrets.yaml", into: &config)

        // 3. Credentials from Keychain (overrides any credentials that happened to be in the file)
        loadFromKeychain(into: &config)

        // 4. Configuration-profile settings override the user's own.
        loadManagedPreferences(into: &config)

        // 5. Environment variables override everything (CI/CD)
        loadEnvironmentVariables(into: &config)

        // 6. TicketsMate runs Tickets alone, whatever the files, profile or
        // environment configure for the other modules.
        if AppEdition.current.isTicketsOnly { config.limitToTickets() }

        config.repoRoot = findRepoRoot()
        return config
    }

    /// Clears every module but Tickets, so nothing else is loaded, signed in
    /// to or listed.
    mutating func limitToTickets() {
        graphTenantId = nil
        graphClientId = nil
        graphClientSecret = nil
        devicesGraphId = nil
        devicesGraphSecret = nil
        systemsGraphId = nil
        systemsGraphSecret = nil
        snipeUrl = nil
        snipeApiKey = nil
        snipeSsoEnabled = false
        snipeOidcAudience = nil
        inventoryBackend = nil
        cellarumUrl = nil
        ledgineWebUrl = nil
        cellarumOidcAudience = nil
        cellarumApiKey = nil
        teamsApiUrl = nil
        teamsApiScope = nil
        teamsApiPurpose = nil
        teamsLinkHosts = nil
        teamsDefaultTeam = nil
        teamsDefaultChannels = nil
        devopsOrganization = nil
        tasks = nil
        manage = nil
    }
    
    /// Load secrets from a `secrets.yaml` (created by scripts/setup-secrets.sh).
    /// Returns true if the file was found and loaded. Called once per candidate
    /// path in ascending priority, so a later call's values override earlier
    /// ones. Absent files are silently skipped; diagnostics go to stderr so they
    /// never corrupt a command's stdout (e.g. `login --json`).
    @discardableResult
    private static func loadFromSecretsFile(at path: String, into config: inout FleetMateConfig) -> Bool {
        let secretsPath = NSString(string: path).expandingTildeInPath

        guard FileManager.default.fileExists(atPath: secretsPath) else {
            return false
        }

        guard let contents = try? String(contentsOfFile: secretsPath, encoding: .utf8) else {
            FileHandle.standardError.write(Data("[FleetMate] Could not read \(secretsPath)\n".utf8))
            return false
        }

        // Parse as dictionary to allow missing keys (FleetMateConfig decode requires all keys)
        guard let yaml = try? Yams.load(yaml: contents) as? [String: Any] else {
            FileHandle.standardError.write(Data("[FleetMate] Failed to parse \(secretsPath)\n".utf8))
            return false
        }

        // Helper to get string value
        func str(_ key: String) -> String? {
            yaml[key] as? String
        }
        
        // Helper to get int value
        func int(_ key: String) -> Int? {
            yaml[key] as? Int
        }
        
        // Snipe-IT
        if let v = str("snipe_url"), !v.isEmpty { config.snipeUrl = v }
        if let v = str("snipe_api_key"), !v.isEmpty { config.snipeApiKey = v }
        if let v = str("snipe_oidc_audience"), !v.isEmpty { config.snipeOidcAudience = v }
        if let v = str("inventory_backend"), !v.isEmpty { config.inventoryBackend = v }
        applyLedgineNames(yaml, into: &config)
        
        // Microsoft Graph - shared tenant
        if let v = str("graph_tenant_id"), !v.isEmpty { config.graphTenantId = v }

        // Azure sign-in (fleetmate login) — public GUIDs, config-overridable.
        if let v = str("azure_tenant_id"), !v.isEmpty { config.azureTenantId = v }
        if let v = str("azure_subscription_id"), !v.isEmpty { config.azureSubscriptionId = v }

        // Microsoft Graph - Devices (Intune) Service Principal
        if let v = str("devices_graph_id"), !v.isEmpty { config.devicesGraphId = v }
        if let v = str("devices_graph_secret"), !v.isEmpty { config.devicesGraphSecret = v }
        
        // Microsoft Graph - Systems (Entra) Service Principal
        if let v = str("systems_graph_id"), !v.isEmpty { config.systemsGraphId = v }
        if let v = str("systems_graph_secret"), !v.isEmpty { config.systemsGraphSecret = v }
        
        // Legacy single-credential (backward compatibility)
        if let v = str("graph_client_id"), !v.isEmpty { config.graphClientId = v }
        if let v = str("graph_client_secret"), !v.isEmpty { config.graphClientSecret = v }
        
        // Azure DevOps
        if let v = str("devops_organization"), !v.isEmpty { config.devopsOrganization = v }
        if let v = str("devops_base_url"), !v.isEmpty { config.devopsBaseUrl = v }
        if let v = str("devops_project"), !v.isEmpty { config.devopsProject = v }
        if let v = str("devops_client_id"), !v.isEmpty { config.devopsClientId = v }
        if let v = str("devops_tenant_id"), !v.isEmpty { config.devopsTenantId = v }
        
        // TeamDynamix
        if let v = str("tdx_base_url"), !v.isEmpty { config.tdxBaseUrl = v }
        if let appId = int("tdx_app_id") { config.tdxAppId = appId }
        if let appId = int("tdx_ticketing_app_id") { config.tdxTicketingAppId = appId }
        if let appId = int("tdx_assets_app_id") { config.tdxAssetsAppId = appId }
        if let v = str("tdx_username"), !v.isEmpty { config.tdxUsername = v }
        if let v = str("tdx_password"), !v.isEmpty { config.tdxPassword = v }
        if let v = str("tdx_beid"), !v.isEmpty { config.tdxBeid = v }
        if let v = str("tdx_web_services_key"), !v.isEmpty { config.tdxWebServicesKey = v }
        if let groupId = int("tdx_responsible_group_id") { config.tdxResponsibleGroupId = groupId }
        
        // ReportMate
        if let v = str("reportmate_url"), !v.isEmpty { config.reportMateUrl = v }
        if let v = str("reportmate_passphrase"), !v.isEmpty { config.reportMatePassphrase = v }
        if let v = str("reportmate_oidc_audience"), !v.isEmpty { config.reportMateOidcAudience = v }

        // Teams channel-message search
        if let v = str("teams_api_url"), !v.isEmpty { config.teamsApiUrl = v }
        if let v = str("teams_api_scope"), !v.isEmpty { config.teamsApiScope = v }
        if let v = str("teams_api_purpose"), !v.isEmpty { config.teamsApiPurpose = v }
        if let v = str("teams_link_hosts"), !v.isEmpty { config.teamsLinkHosts = v }
        if let v = str("teams_default_team") { config.teamsDefaultTeam = v }
        if let v = str("teams_default_channels") { config.teamsDefaultChannels = v }
        
        return true
    }

    static func loadFromFile(path: String) -> FleetMateConfig? {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8),
              var config = try? YAMLDecoder().decode(FleetMateConfig.self, from: contents) else {
            return nil
        }
        if let yaml = try? Yams.load(yaml: contents) as? [String: Any] { applyLedgineNames(yaml, into: &config) }
        return config
    }

    /// Ledgine's settings under their own names, or the earlier `cellarum_` ones.
    private static func applyLedgineNames(_ yaml: [String: Any], into config: inout FleetMateConfig) {
        func text(_ keys: String...) -> String? {
            keys.lazy.compactMap { yaml[$0] as? String }.first { !$0.isEmpty }
        }
        if let v = text("ledgine_url", "ledgineUrl", "cellarum_url", "cellarumUrl") { config.cellarumUrl = v }
        if let v = text("ledgine_web_url", "ledgineWebUrl") { config.ledgineWebUrl = v }
        if let v = text("ledgine_oidc_audience", "ledgineOidcAudience", "cellarum_oidc_audience", "cellarumOidcAudience") {
            config.cellarumOidcAudience = v
        }
        if let v = text("ledgine_api_key", "cellarum_api_key") { config.cellarumApiKey = v }
    }

    /// Fallback dictionary-based config loader for nested sections (tasks, secureShell, etc.)
    /// Handles both camelCase YAML keys and the proper Codable snake_case keys.
    static func loadConfigDictionary(path: String, into config: inout FleetMateConfig) {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8),
              let yaml = try? Yams.load(yaml: contents) as? [String: Any] else { return }

        // Apple School / Business Manager credentials in Key Vault
        if let v = (yaml["apple_org_key_vault"] ?? yaml["appleOrgKeyVault"]) as? String { config.appleOrgKeyVault = v }
        if let v = (yaml["apple_org_secret_prefixes"] ?? yaml["appleOrgSecretPrefixes"]) as? [String] { config.appleOrgSecretPrefixes = v }

        // Inventory backend
        if let v = (yaml["inventory_backend"] ?? yaml["inventoryBackend"]) as? String, !v.isEmpty { config.inventoryBackend = v }
        applyLedgineNames(yaml, into: &config)

        // Teams channel-message search
        if let v = (yaml["teams_api_url"] ?? yaml["teamsApiUrl"]) as? String, !v.isEmpty { config.teamsApiUrl = v }
        if let v = (yaml["teams_api_scope"] ?? yaml["teamsApiScope"]) as? String, !v.isEmpty { config.teamsApiScope = v }
        if let v = (yaml["teams_api_purpose"] ?? yaml["teamsApiPurpose"]) as? String, !v.isEmpty { config.teamsApiPurpose = v }
        if let v = (yaml["teams_link_hosts"] ?? yaml["teamsLinkHosts"]) as? String, !v.isEmpty { config.teamsLinkHosts = v }
        if let v = (yaml["teams_default_team"] ?? yaml["teamsDefaultTeam"]) as? String { config.teamsDefaultTeam = v }
        if let v = (yaml["teams_default_channels"] ?? yaml["teamsDefaultChannels"]) as? String { config.teamsDefaultChannels = v }
        if let v = (yaml["teams_default_channels"] ?? yaml["teamsDefaultChannels"]) as? [String] { config.teamsDefaultChannels = v.joined(separator: "\n") }

        // SecureShell (camelCase in existing YAML)
        if let ssh = (yaml["secureShell"] ?? yaml["secure_shell"]) as? [String: Any] {
            var s = config.secureShell ?? SecureShellConfig()
            if let v = ssh["privateKeyPath"] as? String { s.privateKeyPath = v }
            if let v = ssh["privateKeyEnvVar"] as? String { s.privateKeyEnvVar = v }
            if let v = ssh["keyVaultName"] as? String { s.keyVaultName = v }
            if let v = ssh["defaultUsername"] as? String { s.defaultUsername = v }
            if let v = ssh["connectionTimeoutSeconds"] as? Int { s.connectionTimeoutSeconds = v }
            if let v = ssh["commandTimeoutSeconds"] as? Int { s.commandTimeoutSeconds = v }
            if let v = ssh["maxConcurrentConnections"] as? Int { s.maxConcurrentConnections = v }
            if let v = ssh["port"] as? Int { s.port = v }
            config.secureShell = s
        }

        // Graph
        if let manage = yaml["manage"] as? [String: Any] {
            config.manage = ManageConfig.from(yaml: manage)
        }

        if let graph = yaml["graph"] as? [String: Any] {
            if let v = graph["useAzureCliAuth"] as? Bool, v { /* stored elsewhere */ }
        }

        // TDX (camelCase in existing YAML)
        if let tdx = yaml["tdx"] as? [String: Any] {
            if let v = tdx["baseUrl"] as? String { config.tdxBaseUrl = v }
            if let v = tdx["appId"] as? Int { config.tdxAppId = v }
            if let v = tdx["ssoServiceProviderHosts"] as? [String] { config.tdxSsoServiceProviderHosts = v }
            if let v = tdx["ssoIdentityProviderHosts"] as? [String] { config.tdxSsoIdentityProviderHosts = v }
        }

        // Log level
        // Azure DevOps, as flat top-level keys. This loader runs whenever the
        // Codable decode of config.yaml fails, which is the normal case — the
        // file's nested sections are camelCase and the Codable shape is not —
        // so anything only the decoder knew about was silently lost. Without
        // these, `devops_base_url` never reached the config and every Azure
        // DevOps call went to the public build's placeholder host, failing DNS
        // resolution and reading as an outage rather than as unread config.
        if let v = (yaml["devops_base_url"] ?? yaml["devopsBaseUrl"]) as? String, !v.isEmpty {
            config.devopsBaseUrl = v
        }
        if let v = (yaml["devops_organization"] ?? yaml["devopsOrganization"]) as? String, !v.isEmpty {
            config.devopsOrganization = v
        }
        if let v = (yaml["devops_project"] ?? yaml["devopsProject"]) as? String, !v.isEmpty {
            config.devopsProject = v
        }
        if let v = (yaml["devops_client_id"] ?? yaml["devopsClientId"]) as? String, !v.isEmpty {
            config.devopsClientId = v
        }
        if let v = (yaml["devops_tenant_id"] ?? yaml["devopsTenantId"]) as? String, !v.isEmpty {
            config.devopsTenantId = v
        }

        if let ll = (yaml["logLevel"] ?? yaml["log_level"]) as? String {
            config.logLevel = ll
        }

        // Elevation sessions, flat top-level keys in either spelling.
        if let v = (yaml["elevation_image"] ?? yaml["elevationImage"]) as? String, !v.isEmpty {
            config.elevationImage = v
        }
        if let v = (yaml["elevation_resource_group"] ?? yaml["elevationResourceGroup"]) as? String, !v.isEmpty {
            config.elevationResourceGroup = v
        }
        if let v = (yaml["elevation_identity_resource_group"] ?? yaml["elevationIdentityResourceGroup"]) as? String, !v.isEmpty {
            config.elevationIdentityResourceGroup = v
        }
        if let v = (yaml["elevation_transcript_account"] ?? yaml["elevationTranscriptAccount"]) as? String, !v.isEmpty {
            config.elevationTranscriptAccount = v
        }

        // Tasks — nested section (snake_case keys matching CodingKeys)
        if let tasks = yaml["tasks"] as? [String: Any],
           let providers = tasks["providers"] as? [String: Any] {
            var tasksConfig = config.tasks ?? TasksConfig()
            var providersConfig = tasksConfig.providers

            // Azure DevOps provider
            if let ado = providers["azdevops"] as? [String: Any] {
                var adoConfig = providersConfig.azdevops ?? AzureDevOpsProviderConfig()
                if let v = ado["enabled"] as? Bool { adoConfig.enabled = v }
                if let v = ado["organization"] as? String { adoConfig.organization = v }
                if let v = ado["project"] as? String { adoConfig.project = v }
                if let v = ado["default_work_item_type"] as? String { adoConfig.defaultWorkItemType = v }
                if let v = ado["area_path"] as? String { adoConfig.areaPath = v }
                if let v = ado["iteration_path"] as? String { adoConfig.iterationPath = v }
                providersConfig.azdevops = adoConfig
            }

            // GitHub provider
            if let gh = providers["github"] as? [String: Any] {
                var ghConfig = providersConfig.github ?? GitHubProviderConfig()
                if let v = gh["enabled"] as? Bool { ghConfig.enabled = v }
                if let v = gh["owner"] as? String { ghConfig.owner = v }
                if let v = gh["repo"] as? String { ghConfig.repo = v }
                if let v = gh["token"] as? String { ghConfig.token = v }
                if let v = gh["organization"] as? String { ghConfig.organization = v }
                if let v = gh["project_number"] as? Int { ghConfig.projectNumber = v }
                if let v = gh["project_scope"] as? String { ghConfig.projectScope = v }
                if let v = gh["use_gh_cli"] as? Bool { ghConfig.useGhCli = v }
                if let v = gh["oauth_client_id"] as? String { ghConfig.oauthClientId = v }
                if let v = gh["default_labels"] as? [String] { ghConfig.defaultLabels = v }
                providersConfig.github = ghConfig
            }

            // Gitea provider
            if let gt = providers["gitea"] as? [String: Any] {
                var gtConfig = providersConfig.gitea ?? GiteaProviderConfig()
                if let v = gt["enabled"] as? Bool { gtConfig.enabled = v }
                if let v = gt["url"] as? String { gtConfig.url = v }
                if let v = gt["owner"] as? String { gtConfig.owner = v }
                if let v = gt["repo"] as? String { gtConfig.repo = v }
                if let v = gt["token"] as? String { gtConfig.token = v }
                if let v = gt["default_labels"] as? [String] { gtConfig.defaultLabels = v }
                providersConfig.gitea = gtConfig
            }

            tasksConfig.providers = providersConfig
            if let dp = tasks["default_provider"] as? String { tasksConfig.defaultProvider = dp }
            config.tasks = tasksConfig
        }
    }
    
    /// Load credentials from JSON file (previously Keychain).
    private static func loadFromKeychain(into config: inout FleetMateConfig) {
        let path = NSString(string: credentialsPath).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let creds = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            // No Keychain fallback: reading items another tool wrote makes
            // macOS ask for the login Keychain password.
            return
        }
        apply(credentials: creds, into: &config)
    }

    /// Preference domain a configuration profile sets FleetMate up through.
    public static var managedPreferencesDomain: String { AppEdition.current.preferencesDomain }

    /// Settings pushed by a configuration profile, keyed exactly like
    /// credentials.json (`devopsBaseUrl`, `tdxBaseUrl`, `manageEnabled`, …).
    /// The device-wide payload applies first, then a per-user payload. Managed
    /// values win over the user's own file so every admin runs the same setup;
    /// environment variables still override for CI.
    static func loadManagedPreferences(into config: inout FleetMateConfig) {
        let base = "/Library/Managed Preferences"
        let paths = [
            "\(base)/\(managedPreferencesDomain).plist",
            "\(base)/\(NSUserName())/\(managedPreferencesDomain).plist",
        ]
        var managed: [String: String] = [:]
        for path in paths {
            guard let dict = NSDictionary(contentsOfFile: path) as? [String: Any] else { continue }
            for (key, value) in dict {
                switch value {
                case let v as String: managed[key] = v
                case let v as NSNumber:
                    // Booleans arrive as NSNumber; keep them as the words the
                    // credentials file uses.
                    managed[key] = CFGetTypeID(v) == CFBooleanGetTypeID() ? (v.boolValue ? "true" : "false") : v.stringValue
                case let v as [Any]:
                    // Lists (repoDefaults) travel as one value per line.
                    managed[key] = v.compactMap { $0 as? String }.joined(separator: "\n")
                default: continue
                }
            }
        }
        guard !managed.isEmpty else { return }
        apply(credentials: managed, into: &config)
    }

    static func apply(credentials creds: [String: String], into config: inout FleetMateConfig) {
        func get(_ key: String) -> String? { creds[key] }
        func getInt(_ key: String) -> Int? { creds[key].flatMap(Int.init) }

        if let v = get("reportMateUrl")      { config.reportMateUrl = v }
        if let v = get("reportMatePassphrase") { config.reportMatePassphrase = v }
        if let v = get("snipeUrl")           { config.snipeUrl = v }
        if let v = get("snipeApiKey")        { config.snipeApiKey = v }
        if let v = get("graphTenantId")      { config.graphTenantId = v }
        if let v = get("azureTenantId")      { config.azureTenantId = v }
        if let v = get("azureSubscriptionId") { config.azureSubscriptionId = v }
        if let v = get("reportMateOidcAudience") { config.reportMateOidcAudience = v }
        if let v = get("teamsApiUrl"), !v.isEmpty { config.teamsApiUrl = v }
        if let v = get("teamsApiScope"), !v.isEmpty { config.teamsApiScope = v }
        if let v = get("teamsApiPurpose"), !v.isEmpty { config.teamsApiPurpose = v }
        if let v = get("teamsLinkHosts"), !v.isEmpty { config.teamsLinkHosts = v }
        if let v = get("teamsDefaultTeam") { config.teamsDefaultTeam = v }
        if let v = get("teamsDefaultChannels") { config.teamsDefaultChannels = v }
        if let v = get("appleOrgKeyVault")   { config.appleOrgKeyVault = v }
        if let v = get("appleOrgSecretPrefixes") {
            config.appleOrgSecretPrefixes = v.split(whereSeparator: { $0 == "\n" || $0 == "," }).map(String.init)
        }
        if let v = get("snipeOidcAudience")  { config.snipeOidcAudience = v }
        if let v = get("inventoryBackend"), !v.isEmpty { config.inventoryBackend = v }
        if let v = get("ledgineUrl") ?? get("cellarumUrl"), !v.isEmpty { config.cellarumUrl = v }
        if let v = get("ledgineWebUrl"), !v.isEmpty { config.ledgineWebUrl = v }
        if let v = get("ledgineOidcAudience") ?? get("cellarumOidcAudience"), !v.isEmpty { config.cellarumOidcAudience = v }
        if let v = get("ledgineApiKey") ?? get("cellarumApiKey"), !v.isEmpty { config.cellarumApiKey = v }
        if let v = get("graphClientId")      { config.graphClientId = v }
        if let v = get("graphClientSecret")  { config.graphClientSecret = v }
        if let v = get("devicesGraphId")     { config.devicesGraphId = v }
        if let v = get("devicesGraphSecret") { config.devicesGraphSecret = v }
        if let v = get("systemsGraphId")     { config.systemsGraphId = v }
        if let v = get("systemsGraphSecret") { config.systemsGraphSecret = v }
        if let v = get("devopsOrganization") { config.devopsOrganization = v }
        if let v = get("devopsBaseUrl") { config.devopsBaseUrl = v }
        if let v = get("devopsProject")      { config.devopsProject = v }
        if let v = get("devopsClientId")     { config.devopsClientId = v }
        if let v = get("devopsTenantId")     { config.devopsTenantId = v }
        if let v = get("tdxBaseUrl")         { config.tdxBaseUrl = v }
        if let id = getInt("tdxAppId")       { config.tdxAppId = id }
        if let id = getInt("tdxTicketingAppId") { config.tdxTicketingAppId = id }
        if let id = getInt("tdxAssetsAppId") { config.tdxAssetsAppId = id }
        if let v = get("tdxUsername")        { config.tdxUsername = v }
        if let v = get("tdxPassword")        { config.tdxPassword = v }
        if let v = get("tdxBeid")            { config.tdxBeid = v }
        if let v = get("tdxSsoServiceProviderHosts") {
            config.tdxSsoServiceProviderHosts = v.split(whereSeparator: { $0 == "\n" || $0 == "," }).map(String.init)
        }
        if let v = get("tdxSsoIdentityProviderHosts") {
            config.tdxSsoIdentityProviderHosts = v.split(whereSeparator: { $0 == "\n" || $0 == "," }).map(String.init)
        }
        if let v = get("tdxWebServicesKey")  { config.tdxWebServicesKey = v }
        if let id = getInt("tdxResponsibleGroupId") { config.tdxResponsibleGroupId = id }
        if let v = get("sshKeyPath") {
            if config.secureShell == nil { config.secureShell = SecureShellConfig() }
            config.secureShell?.privateKeyPath = v
        }
        if let v = get("sshDefaultUsername") {
            if config.secureShell == nil { config.secureShell = SecureShellConfig() }
            config.secureShell?.defaultUsername = v
        }
        if let v = get("sshKeyVaultName") {
            if config.secureShell == nil { config.secureShell = SecureShellConfig() }
            config.secureShell?.keyVaultName = v
        }
        config.manage = ManageConfig.applying(credentials: creds, to: config.manage)
        if let v = get("agentCommand") { config.agentCommand = v }
        if let v = get("agentAutoStart") { config.agentAutoStart = (v as NSString).boolValue }
        if let v = get("repoDefaults") {
            config.repoDefaults = v.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }
        if let v = get("handbookRepoUrl") { config.handbookRepoUrl = v }
        if let v = get("handbookSiteUrl") { config.handbookSiteUrl = v }
        if let v = get("agentsHubRepoUrl") { config.agentsHubRepoUrl = v }
        if let v = get("elevationImage"), !v.isEmpty { config.elevationImage = v }
        if let v = get("elevationResourceGroup"), !v.isEmpty { config.elevationResourceGroup = v }
        if let v = get("elevationIdentityResourceGroup"), !v.isEmpty { config.elevationIdentityResourceGroup = v }
        if let v = get("elevationTranscriptAccount"), !v.isEmpty { config.elevationTranscriptAccount = v }
        if get("fleetWiredSubnets") != nil || get("fleetWirelessSubnets") != nil || get("fleetSubnets") != nil {
            config.fleetSubnets = FleetSubnets(
                wired: FleetSubnets.parse(get("fleetWiredSubnets")),
                wireless: FleetSubnets.parse(get("fleetWirelessSubnets")),
                fleet: FleetSubnets.parse(get("fleetSubnets")))
        }
    }

    private static func loadEnvironmentVariables(into config: inout FleetMateConfig) {
        let env = ProcessInfo.processInfo.environment

        // ReportMate
        if let v = env["REPORTMATE_URL"] { config.reportMateUrl = v }
        if let v = env["FLEETMATE_APPLE_ORG_KEY_VAULT"], !v.isEmpty { config.appleOrgKeyVault = v }
        if let v = env["REPORTMATE_PASSPHRASE"] { config.reportMatePassphrase = v }

        // Teams channel-message search
        if let v = env["FLEETMATE_TEAMS_API_URL"], !v.isEmpty { config.teamsApiUrl = v }
        if let v = env["FLEETMATE_TEAMS_API_SCOPE"], !v.isEmpty { config.teamsApiScope = v }
        if let v = env["FLEETMATE_TEAMS_API_PURPOSE"], !v.isEmpty { config.teamsApiPurpose = v }
        if let v = env["FLEETMATE_TEAMS_LINK_HOSTS"], !v.isEmpty { config.teamsLinkHosts = v }
        if let v = env["FLEETMATE_TEAMS_DEFAULT_TEAM"] { config.teamsDefaultTeam = v }
        if let v = env["FLEETMATE_TEAMS_DEFAULT_CHANNELS"] { config.teamsDefaultChannels = v }


        // Snipe-IT
        if let v = env["SNIPE_URL"] { config.snipeUrl = v }
        if let v = env["SNIPE_API_KEY"] { config.snipeApiKey = v }
        if let v = env["FLEETMATE_INVENTORY_BACKEND"], !v.isEmpty { config.inventoryBackend = v }
        if let v = env["LEDGINE_API_URL"] ?? env["CELLARUM_API_URL"], !v.isEmpty { config.cellarumUrl = v }
        if let v = env["LEDGINE_WEB_URL"], !v.isEmpty { config.ledgineWebUrl = v }
        if let v = env["LEDGINE_API_KEY"] ?? env["CELLARUM_API_KEY"], !v.isEmpty { config.cellarumApiKey = v }

        // Microsoft Graph
        if let v = env["GRAPH_TENANT_ID"] { config.graphTenantId = v }
        if let v = env["GRAPH_CLIENT_ID"] { config.graphClientId = v }
        if let v = env["GRAPH_CLIENT_SECRET"] { config.graphClientSecret = v }

        // Azure DevOps
        if let v = env["DEVOPS_ORGANIZATION"] { config.devopsOrganization = v }

        // Elevation sessions
        if let v = env["FLEETMATE_ELEVATION_IMAGE"], !v.isEmpty { config.elevationImage = v }
        if let v = env["FLEETMATE_ELEVATION_RESOURCE_GROUP"], !v.isEmpty { config.elevationResourceGroup = v }
        if let v = env["FLEETMATE_ELEVATION_IDENTITY_RESOURCE_GROUP"], !v.isEmpty { config.elevationIdentityResourceGroup = v }
        if let v = env["FLEETMATE_ELEVATION_TRANSCRIPT_ACCOUNT"], !v.isEmpty { config.elevationTranscriptAccount = v }
        if let v = env["AZDEVOPS_URL"] { config.devopsBaseUrl = v }
        if let v = env["DEVOPS_PROJECT"] { config.devopsProject = v }
        // NO PAT — Azure DevOps uses SSO only
        if let v = env["DEVOPS_CLIENT_ID"] { config.devopsClientId = v }
        if let v = env["DEVOPS_TENANT_ID"] { config.devopsTenantId = v }

        // TDX
        if let v = env["TDX_BASE_URL"] { config.tdxBaseUrl = v }
        if let v = env["TDX_APP_ID"], let id = Int(v) { config.tdxAppId = id }
        if let v = env["TDX_TICKETING_APP_ID"], let id = Int(v) { config.tdxTicketingAppId = id }
        if let v = env["TDX_ASSETS_APP_ID"], let id = Int(v) { config.tdxAssetsAppId = id }
        if let v = env["TDX_USERNAME"] { config.tdxUsername = v }
        if let v = env["TDX_PASSWORD"] { config.tdxPassword = v }
        if let v = env["TDX_BEID"] { config.tdxBeid = v }
        if let v = env["TDX_WEB_SERVICES_KEY"] { config.tdxWebServicesKey = v }
        if let v = env["TDX_RESPONSIBLE_GROUP_ID"], let id = Int(v) { config.tdxResponsibleGroupId = id }
        
        // SecureShell
        if let v = env["SSH_KEY_PATH"] {
            if config.secureShell == nil { config.secureShell = SecureShellConfig() }
            config.secureShell?.privateKeyPath = v
        }
        if let v = env["SSH_USER"] {
            if config.secureShell == nil { config.secureShell = SecureShellConfig() }
            config.secureShell?.defaultUsername = v
        }
    }

    private static func findRepoRoot() -> String? {
        var current = FileManager.default.currentDirectoryPath
        while !current.isEmpty && current != "/" {
            let gitPath = (current as NSString).appendingPathComponent(".git")
            if FileManager.default.fileExists(atPath: gitPath) {
                return current
            }
            current = (current as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// Resolve a relative path to absolute using repo root
    public func resolvePath(_ relativePath: String) -> String {
        if relativePath.hasPrefix("/") {
            return relativePath
        }
        if relativePath.hasPrefix("~") {
            return NSString(string: relativePath).expandingTildeInPath
        }
        if let root = repoRoot {
            return (root as NSString).appendingPathComponent(relativePath)
        }
        return (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(relativePath)
    }

    // MARK: - Helpers

    /// Check if ReportMate is configured
    public var isReportMateConfigured: Bool {
        return reportMateUrl != nil && !reportMateUrl!.isEmpty
    }

    /// The Manage tab shows when the module is switched on and its roster exists.
    public var isManageConfigured: Bool {
        guard let manage, manage.enabled else { return false }
        return manage.hasRoster(repoRoot: repoRoot)
    }



    /// The inventory system the app, the CLI and agents use. Snipe-IT when
    /// `inventory_backend` is unset; an unreadable value also keeps Snipe-IT,
    /// as before the setting existed (`fleetmate inventory` reports it).
    public var selectedInventoryBackend: InventoryBackend {
        InventoryBackend.parse(inventoryBackend) ?? .snipe
    }

    /// True while Snipe-IT is the selected inventory backend.
    public var usesSnipeInventory: Bool { selectedInventoryBackend == .snipe }

    /// Ledgine is reachable: a URL and the operator's Entra audience (or a
    /// scoped key). The audience reuses the operator's own sign-in.
    public var isLedgineConfigured: Bool {
        guard (cellarumUrl ?? "").trimmingCharacters(in: .whitespaces).isEmpty == false else { return false }
        return (cellarumOidcAudience ?? "").isEmpty == false || (cellarumApiKey ?? "").isEmpty == false
    }

    /// The selected inventory backend is configured.
    public var isInventoryConfigured: Bool {
        usesSnipeInventory ? isSnipeConfigured : isLedgineConfigured
    }

    /// Check if Snipe-IT is configured (OIDC bearer, API key, or SSO mode).
    /// False whenever another inventory backend is selected, so nothing that
    /// checks it reaches Snipe-IT or asks for its key.
    public var isSnipeConfigured: Bool {
        guard usesSnipeInventory else { return false }
        guard snipeUrl != nil else { return false }
        if snipeAuthMethod == .browserSSO || snipeSsoEnabled { return true }
        if (snipeOidcAudience ?? "").isEmpty == false { return true }
        return snipeApiKey != nil
    }

    /// Check if Graph is configured (either devices or systems service principal)
    /// Whether Graph calls route through an `aze` elevation session (default)
    /// rather than a locally-minted token. Set FLEETMATE_GRAPH_TRANSPORT=direct
    /// to opt out. In aze mode no local Graph credentials are required — the
    /// domain identity authenticates inside the session.
    public var graphUsesAze: Bool {
        // TicketsMate has no Graph module to route.
        if AppEdition.current.isTicketsOnly { return false }
        return (ProcessInfo.processInfo.environment["FLEETMATE_GRAPH_TRANSPORT"]?.lowercased() ?? "aze") != "direct"
    }

    public var isGraphConfigured: Bool {
        if graphUsesAze { return true }
        return graphTenantId != nil && (isDevicesGraphConfigured || isSystemsGraphConfigured || graphClientId != nil)
    }
    
    /// Check if Devices Graph (Intune) is configured. In aze mode the DevOps-Devices
    /// managed identity authenticates inside the session — no local creds needed.
    public var isDevicesGraphConfigured: Bool {
        if graphUsesAze { return true }
        return graphTenantId != nil && devicesGraphId != nil && devicesGraphSecret != nil
    }

    /// Check if Systems Graph (Entra users/groups) is configured. In aze mode the
    /// DevOps-Identity managed identity authenticates inside the session.
    public var isSystemsGraphConfigured: Bool {
        if graphUsesAze { return true }
        return graphTenantId != nil && systemsGraphId != nil && systemsGraphSecret != nil
    }

    /// Check if DevOps is configured (org is enough — project can be auto-discovered)
    public var isDevOpsConfigured: Bool {
        return devopsOrganization != nil || tasks?.providers.azdevops?.organization != nil
    }

    /// Check if TDX is configured (credentials or SSO mode)
    /// Teams channel search needs its API URL and token scope.
    public var isTeamsSearchConfigured: Bool {
        !(teamsApiUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !(teamsApiScope ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var isTdxConfigured: Bool {
        guard tdxBaseUrl != nil, (tdxAppId != nil || tdxTicketingAppId != nil) else { return false }
        if tdxAuthMethod == .browserSSO || tdxSsoEnabled { return true }
        return (tdxUsername != nil && tdxPassword != nil) || (tdxBeid != nil && tdxWebServicesKey != nil)
    }
    
    /// Check if SecureShell is configured
    public var isSecureShellConfigured: Bool {
        if let ssh = secureShell {
            // Check if we have a key path that exists or env var set
            let keyPath = ssh.resolvedKeyPath
            if FileManager.default.fileExists(atPath: keyPath) { return true }
            if ssh.getPrivateKeyFromEnv() != nil { return true }
            // NOTE: Removed Keychain check to avoid password prompts
        }
        // Check default SSH key locations
        let defaultPaths = [
            "\(FileManager.default.homeDirectoryForCurrentUser.path)/.ssh/id_ed25519",
            "\(FileManager.default.homeDirectoryForCurrentUser.path)/.ssh/id_rsa"
        ]
        return defaultPaths.contains { FileManager.default.fileExists(atPath: $0) }
    }
    
    /// Check if any tasks provider is configured
    public var isTasksConfigured: Bool {
        guard let tasks = tasks else { return false }
        return tasks.providers.azdevops?.enabled == true ||
               tasks.providers.github?.enabled == true ||
               tasks.providers.gitea?.enabled == true
    }
    
    /// Get list of enabled task providers
    public var enabledTaskProviders: [String] {
        guard let tasks = tasks else { return [] }
        var providers: [String] = []
        if tasks.providers.azdevops?.enabled == true { providers.append("azdevops") }
        if tasks.providers.github?.enabled == true { providers.append("github") }
        if tasks.providers.gitea?.enabled == true { providers.append("gitea") }
        return providers
    }

    /// Get TDX tickets URL
    /// TDX API base — auto-appends /TDWebApi if the URL is just the hostname
    private var tdxApiBase: String {
        let raw = (tdxBaseUrl ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !raw.isEmpty && !raw.contains("/TDWebApi") && !raw.hasSuffix("/api") {
            return "\(raw)/TDWebApi"
        }
        return raw
    }

    /// The ticket's page in the TDX web client. The web client lives on the
    /// same host as the API, so it is the configured base with any API
    /// suffix removed — never a separately hardcoded host.
    public func tdxTicketWebUrl(_ ticketId: Int) -> String {
        var web = (tdxBaseUrl ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        for suffix in ["/api", "/TDWebApi"] where web.lowercased().hasSuffix(suffix.lowercased()) {
            web = String(web.dropLast(suffix.count))
        }
        let appId = tdxTicketingAppId ?? tdxAppId ?? 0
        return "\(web)/TDNext/Apps/\(appId)/Tickets/TicketDet?TicketID=\(ticketId)"
    }

    /// Explicit web navigation bypasses the managed ticket-link handoff.
    /// Keep copied and shared ticket URLs unmarked so they still open the app.
    public func tdxTicketBrowserUrl(_ ticketId: Int) -> String {
        "\(tdxTicketWebUrl(ticketId))&ticketsmate=browser"
    }

    public func tdxTicketsUrl(_ suffix: String = "") -> String {
        let appId = tdxTicketingAppId ?? tdxAppId ?? 0
        if suffix.isEmpty {
            return "\(tdxApiBase)/api/\(appId)/tickets"
        }
        return "\(tdxApiBase)/api/\(appId)/tickets/\(suffix)"
    }

    /// Get TDX assets URL
    public func tdxAssetsUrl(_ suffix: String = "") -> String {
        let appId = tdxAssetsAppId ?? tdxAppId ?? 0
        if suffix.isEmpty {
            return "\(tdxApiBase)/api/\(appId)/assets"
        }
        return "\(tdxApiBase)/api/\(appId)/assets/\(suffix)"
    }

    /// Get TDX people URL (not app-scoped)
    public func tdxPeopleUrl(_ suffix: String = "") -> String {
        let base = tdxApiBase
        if suffix.isEmpty {
            return "\(base)/api/people"
        }
        return "\(base)/api/people/\(suffix)"
    }

    /// A TDX API URL that is not scoped to a ticketing app — feed, accounts,
    /// groups, and services all live at the tenant root rather than under
    /// `/api/{appId}/`.
    public func tdxGlobalUrl(_ suffix: String) -> String {
        "\(tdxApiBase)/api/\(suffix)"
    }

    // MARK: - Persist

    /// Write all credential fields to the macOS Keychain.
    /// Called directly by the Settings UI — no files involved.
    /// Path for the credentials JSON file (alongside config.yaml)
    private static var credentialsPath: String { "\(AppEdition.current.supportDirectory)/credentials.json" }

    public static func saveToKeychain(_ config: FleetMateConfig) throws {
        // Save credentials as a JSON file — more reliable than per-key Keychain entries
        let path = NSString(string: credentialsPath).expandingTildeInPath
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        var creds: [String: String] = [:]

        func set(_ key: String, _ value: String?) {
            if let v = value, !v.isEmpty { creds[key] = v }
        }
        func setInt(_ key: String, _ value: Int?) {
            if let v = value { creds[key] = String(v) }
        }

        set("reportMateUrl", config.reportMateUrl)
        set("reportMatePassphrase", config.reportMatePassphrase)
        set("teamsApiUrl", config.teamsApiUrl)
        set("teamsApiScope", config.teamsApiScope)
        set("teamsApiPurpose", config.teamsApiPurpose)
        set("teamsLinkHosts", config.teamsLinkHosts)
        set("teamsDefaultTeam", config.teamsDefaultTeam)
        set("teamsDefaultChannels", config.teamsDefaultChannels)
        set("snipeUrl", config.snipeUrl)
        set("snipeApiKey", config.snipeApiKey)
        set("cellarumApiKey", config.cellarumApiKey)
        set("graphTenantId", config.graphTenantId)
        set("graphClientId", config.graphClientId)
        set("graphClientSecret", config.graphClientSecret)
        set("devicesGraphId", config.devicesGraphId)
        set("devicesGraphSecret", config.devicesGraphSecret)
        set("systemsGraphId", config.systemsGraphId)
        set("systemsGraphSecret", config.systemsGraphSecret)
        set("devopsOrganization", config.devopsOrganization)
        set("devopsBaseUrl", config.devopsBaseUrl)
        set("devopsProject", config.devopsProject)
        set("devopsClientId", config.devopsClientId)
        set("devopsTenantId", config.devopsTenantId)
        set("tdxBaseUrl", config.tdxBaseUrl)
        setInt("tdxAppId", config.tdxAppId)
        setInt("tdxTicketingAppId", config.tdxTicketingAppId)
        setInt("tdxAssetsAppId", config.tdxAssetsAppId)
        set("tdxUsername", config.tdxUsername)
        set("tdxPassword", config.tdxPassword)
        set("tdxBeid", config.tdxBeid)
        set("tdxWebServicesKey", config.tdxWebServicesKey)
        setInt("tdxResponsibleGroupId", config.tdxResponsibleGroupId)
        set("sshKeyPath", config.secureShell?.privateKeyPath)
        set("sshDefaultUsername", config.secureShell?.defaultUsername)
        set("sshKeyVaultName", config.secureShell?.keyVaultName)
        set("appleOrgKeyVault", config.appleOrgKeyVault)
        set("appleOrgSecretPrefixes", config.appleOrgSecretPrefixes?.joined(separator: ","))
        set("handbookRepoUrl", config.handbookRepoUrl)
        set("handbookSiteUrl", config.handbookSiteUrl)
        set("agentsHubRepoUrl", config.agentsHubRepoUrl)
        if let manage = config.manage {
            for (key, value) in manage.credentialValues() { creds[key] = value }
        }

        let data = try JSONSerialization.data(withJSONObject: creds, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)

        dbg.info("[SaveCreds] Wrote \(creds.count) keys to \(path)", category: "config")
    }
}

// MARK: - Tasks Configuration

/// Configuration for multi-provider task management
public struct TasksConfig: Codable {
    /// Task provider configurations
    public var providers: TaskProvidersConfig
    
    /// Microsoft Planner sync configuration (one-way push)
    public var planner: PlannerSyncConfig?
    
    /// Markdown file sync configuration
    public var markdown: MarkdownSyncConfig?
    
    /// Default provider for task creation when not specified
    public var defaultProvider: String
    
    public init(
        providers: TaskProvidersConfig = TaskProvidersConfig(),
        planner: PlannerSyncConfig? = nil,
        markdown: MarkdownSyncConfig? = nil,
        defaultProvider: String = "azdevops"
    ) {
        self.providers = providers
        self.planner = planner
        self.markdown = markdown
        self.defaultProvider = defaultProvider
    }
    
    enum CodingKeys: String, CodingKey {
        case providers
        case planner
        case markdown
        case defaultProvider = "default_provider"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        providers = try container.decodeIfPresent(TaskProvidersConfig.self, forKey: .providers) ?? TaskProvidersConfig()
        planner = try container.decodeIfPresent(PlannerSyncConfig.self, forKey: .planner)
        markdown = try container.decodeIfPresent(MarkdownSyncConfig.self, forKey: .markdown)
        defaultProvider = try container.decodeIfPresent(String.self, forKey: .defaultProvider) ?? "azdevops"
    }
}

/// Configuration for individual task providers
public struct TaskProvidersConfig: Codable {
    /// Azure DevOps task provider configuration
    public var azdevops: AzureDevOpsProviderConfig?
    
    /// GitHub task provider configuration
    public var github: GitHubProviderConfig?
    
    /// Gitea task provider configuration
    public var gitea: GiteaProviderConfig?
    
    public init(
        azdevops: AzureDevOpsProviderConfig? = nil,
        github: GitHubProviderConfig? = nil,
        gitea: GiteaProviderConfig? = nil
    ) {
        self.azdevops = azdevops
        self.github = github
        self.gitea = gitea
    }
}

/// Azure DevOps provider configuration for tasks
public struct AzureDevOpsProviderConfig: Codable {
    /// Whether this provider is enabled
    public var enabled: Bool
    
    /// Override organization (uses devopsOrganization if not set)
    public var organization: String?
    
    /// Override project (uses devopsProject if not set)
    public var project: String?
    
    /// Default work item type for created tasks
    public var defaultWorkItemType: String
    
    /// Area path for created tasks
    public var areaPath: String?
    
    /// Iteration path for created tasks (empty = current sprint)
    public var iterationPath: String?
    
    public init(
        enabled: Bool = true,
        organization: String? = nil,
        project: String? = nil,
        defaultWorkItemType: String = "Bug",
        areaPath: String? = nil,
        iterationPath: String? = nil
    ) {
        self.enabled = enabled
        self.organization = organization
        self.project = project
        self.defaultWorkItemType = defaultWorkItemType
        self.areaPath = areaPath
        self.iterationPath = iterationPath
    }
    
    enum CodingKeys: String, CodingKey {
        case enabled
        case organization
        case project
        case defaultWorkItemType = "default_work_item_type"
        case areaPath = "area_path"
        case iterationPath = "iteration_path"
    }
}

/// GitHub provider configuration for tasks
public struct GitHubProviderConfig: Codable {
    /// Whether this provider is enabled
    public var enabled: Bool
    
    /// Repository owner (user or organization)
    public var owner: String?
    
    /// Repository name
    public var repo: String?
    
    /// Personal access token (or use 'gh auth token')
    public var token: String?
    
    /// Default labels to apply to created issues
    public var defaultLabels: [String]
    
    /// Use GitHub CLI for authentication if token not provided
    public var useGhCli: Bool
    
    /// GitHub OAuth App client ID for Device Flow authentication.
    /// Register at github.com/settings/applications/new with "Device" grant type enabled.
    /// Enables invisible token acquisition with no config required for the end user.
    public var oauthClientId: String?
    
    /// Organization name for org-level Projects v2 queries
    public var organization: String?
    
    /// Default project number to use
    public var projectNumber: Int?
    
    /// Default scope for project queries (organization, user, repository)
    public var projectScope: String
    
    public init(
        enabled: Bool = false,
        owner: String? = nil,
        repo: String? = nil,
        token: String? = nil,
        defaultLabels: [String] = [],
        useGhCli: Bool = true,
        oauthClientId: String? = nil,
        organization: String? = nil,
        projectNumber: Int? = nil,
        projectScope: String = "organization"
    ) {
        self.enabled = enabled
        self.owner = owner
        self.repo = repo
        self.token = token
        self.defaultLabels = defaultLabels
        self.useGhCli = useGhCli
        self.oauthClientId = oauthClientId
        self.organization = organization
        self.projectNumber = projectNumber
        self.projectScope = projectScope
    }
    
    enum CodingKeys: String, CodingKey {
        case enabled
        case owner
        case repo
        case token
        case defaultLabels = "default_labels"
        case useGhCli = "use_gh_cli"
        case oauthClientId = "oauth_client_id"
        case organization
        case projectNumber = "project_number"
        case projectScope = "project_scope"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        owner = try container.decodeIfPresent(String.self, forKey: .owner)
        repo = try container.decodeIfPresent(String.self, forKey: .repo)
        token = try container.decodeIfPresent(String.self, forKey: .token)
        defaultLabels = try container.decodeIfPresent([String].self, forKey: .defaultLabels) ?? []
        useGhCli = try container.decodeIfPresent(Bool.self, forKey: .useGhCli) ?? true
        oauthClientId = try container.decodeIfPresent(String.self, forKey: .oauthClientId)
        organization = try container.decodeIfPresent(String.self, forKey: .organization)
        projectNumber = try container.decodeIfPresent(Int.self, forKey: .projectNumber)
        projectScope = try container.decodeIfPresent(String.self, forKey: .projectScope) ?? "organization"
    }
}

/// Gitea provider configuration for tasks
public struct GiteaProviderConfig: Codable {
    /// Whether this provider is enabled
    public var enabled: Bool
    
    /// Gitea server URL (e.g., "https://git.example.com")
    public var url: String?
    
    /// Repository owner
    public var owner: String?
    
    /// Repository name
    public var repo: String?
    
    /// API token
    public var token: String?
    
    /// Default labels to apply to created issues
    public var defaultLabels: [String]
    
    public init(
        enabled: Bool = false,
        url: String? = nil,
        owner: String? = nil,
        repo: String? = nil,
        token: String? = nil,
        defaultLabels: [String] = []
    ) {
        self.enabled = enabled
        self.url = url
        self.owner = owner
        self.repo = repo
        self.token = token
        self.defaultLabels = defaultLabels
    }
    
    enum CodingKeys: String, CodingKey {
        case enabled
        case url
        case owner
        case repo
        case token
        case defaultLabels = "default_labels"
    }
}

/// Microsoft Planner sync configuration (one-way push)
/// - Note: Planner sync is deprecated. Use GitHub Projects v2 via the 'projects' command.
public struct PlannerSyncConfig: Codable {
    /// Whether Planner sync is enabled (deprecated — use GitHub Projects v2 instead)
    public var enabled: Bool
    
    /// Planner plan ID to sync tasks to
    public var planId: String?
    
    /// Default bucket ID for new tasks (nil = first available)
    public var defaultBucketId: String?
    
    /// Path to store sync state mapping file
    public var statePath: String
    
    public init(
        enabled: Bool = false,
        planId: String? = nil,
        defaultBucketId: String? = nil,
        statePath: String = "~/.fleetmate/planner-sync-state.json"
    ) {
        self.enabled = enabled
        self.planId = planId
        self.defaultBucketId = defaultBucketId
        self.statePath = statePath
    }
    
    enum CodingKeys: String, CodingKey {
        case enabled
        case planId = "plan_id"
        case defaultBucketId = "default_bucket_id"
        case statePath = "state_path"
    }
}

/// Markdown file sync configuration
public struct MarkdownSyncConfig: Codable {
    /// Whether markdown sync is enabled
    public var enabled: Bool
    
    /// Path to the planning repo/directory
    public var repoPath: String?
    
    /// Subdirectory for board markdown files
    public var boardsPath: String
    
    /// Subdirectory for individual task markdown files
    public var tasksPath: String
    
    /// Watch for file changes and auto-sync
    public var watchForChanges: Bool
    
    public init(
        enabled: Bool = false,
        repoPath: String? = nil,
        boardsPath: String = "boards",
        tasksPath: String = "tasks",
        watchForChanges: Bool = true
    ) {
        self.enabled = enabled
        self.repoPath = repoPath
        self.boardsPath = boardsPath
        self.tasksPath = tasksPath
        self.watchForChanges = watchForChanges
    }
    
    enum CodingKeys: String, CodingKey {
        case enabled
        case repoPath = "repo_path"
        case boardsPath = "boards_path"
        case tasksPath = "tasks_path"
        case watchForChanges = "watch_for_changes"
    }
}

// MARK: - TDX Authentication Method

/// Authentication method for TeamDynamix API
public enum TdxAuthMethod: String, Codable, CaseIterable, Sendable {
    /// Automatically choose best method: SSO if available, then service account, then user/password
    case auto = "auto"
    
    /// Browser-based SSO via Entra ID / Shibboleth (user context)
    /// All actions appear as the logged-in user
    case browserSSO = "browser_sso"
    
    /// Service account using BEID + WebServicesKey (admin context)
    /// Actions appear as the API service account
    case serviceAccount = "service_account"
    
    /// Traditional username/password authentication
    case userPassword = "user_password"
    
    public var displayName: String {
        switch self {
        case .auto: return "Automatic"
        case .browserSSO: return "Single Sign-On (SSO)"
        case .serviceAccount: return "Service Account"
        case .userPassword: return "Username/Password"
        }
    }
    
    public var description: String {
        switch self {
        case .auto: return "Automatically selects the best available method"
        case .browserSSO: return "Authenticate via your organization's identity provider"
        case .serviceAccount: return "Uses BEID and WebServicesKey for API access"
        case .userPassword: return "Traditional TDX username and password"
        }
    }
}

// MARK: - Snipe-IT Authentication Method

public enum SnipeAuthMethod: String, Codable, CaseIterable, Sendable {
    case auto = "auto"
    case browserSSO = "browser_sso"
    case apiKey = "api_key"
}
