import DevMateCore
import FleetMateCore
import Foundation

/// FleetMate's own services as DevMate's providers reach them. AppState
/// replaces its Azure DevOps service when settings change, so providers ask
/// this box for the current one on every call instead of keeping their own.
/// Provider calls run off the main thread; the box is read under a lock.
final class FleetDevServices: @unchecked Sendable {
    private let lock = NSLock()
    private var devOpsService: AzureDevOpsService
    private var fleetConfig: FleetMateConfig
    /// Registry ids by host and remote, so rows FleetMate reads org-wide land
    /// on the repository the registry lists.
    private var registryIDs: [String: String] = [:]
    private var gitHubTokens: GitHubTokenSource

    init(devOps: AzureDevOpsService, config: FleetMateConfig) {
        self.devOpsService = devOps
        self.fleetConfig = config
        gitHubTokens = GitHubTokenSource(config: config.tasks?.providers.github ?? GitHubProviderConfig())
    }

    var devOps: AzureDevOpsService { lock.withLock { devOpsService } }
    var config: FleetMateConfig { lock.withLock { fleetConfig } }

    func update(devOps: AzureDevOpsService, config: FleetMateConfig) {
        lock.withLock {
            devOpsService = devOps
            fleetConfig = config
            gitHubTokens = GitHubTokenSource(config: config.tasks?.providers.github ?? GitHubProviderConfig())
        }
    }

    /// FleetMate's GitHub token, from config, `gh`, the environment or the
    /// keychain, for DevMate's `gh` calls. Called off the main thread.
    func gitHubToken() -> String? {
        let source = lock.withLock { gitHubTokens }
        return try? FleetBlocking.run(timeout: 20) { await source.token() } ?? nil
    }

    var gitHubConfig: GitHubProviderConfig { config.tasks?.providers.github ?? GitHubProviderConfig() }
    var isDevOpsConfigured: Bool { config.isDevOpsConfigured }

    /// The organisation's address, as DevMate's Azure provider takes it.
    var devOpsOrganizationURL: String { devOps.baseUrl }

    // MARK: Registry ids

    static func key(_ host: RepoProviderKind, _ remote: String) -> String { "\(host.rawValue):\(remote.lowercased())" }

    func setRegistry(_ repos: [DevRepo]) {
        var ids: [String: String] = [:]
        for repo in repos {
            guard let remote = repo.remote else { continue }
            ids[Self.key(repo.provider, remote)] = repo.id
        }
        lock.withLock { registryIDs = ids }
    }

    /// The registry's id for `remote`, or DevMate's stand-in id for a
    /// repository the registry does not list.
    func repoID(_ host: RepoProviderKind, remote: String) -> String {
        lock.withLock { registryIDs[Self.key(host, remote)] } ?? DevelopmentModelStandIn.prefix + remote
    }

    // MARK: Tokens

    /// The Azure DevOps sign-in token, for DevMate's REST calls. Blocks, so
    /// only provider calls, which never run on the main thread, use it.
    func azureToken() throws -> String {
        let service = devOps
        let box = TokenBox()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            box.value = await service.currentToken()
            done.signal()
        }
        guard done.wait(timeout: .now() + 30) == .success else {
            throw FleetDevError("Azure DevOps did not hand back a sign-in token in time.")
        }
        guard let token = box.value, !token.isEmpty else {
            throw FleetDevError("Sign in to Azure DevOps to read this.")
        }
        return token
    }

    /// The same token, for async callers.
    func azureTokenAsync() async throws -> String {
        guard let token = await devOps.currentToken(), !token.isEmpty else {
            throw FleetDevError("Sign in to Azure DevOps to read this.")
        }
        return token
    }

    private final class TokenBox: @unchecked Sendable { var value: String? }
}

/// What DevMate names a repository the registry does not list.
enum DevelopmentModelStandIn {
    static let prefix = "link:"
}

struct FleetDevError: LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Runs async FleetMate service calls from DevMate's blocking provider
/// calls, which always arrive on a thread of their own.
enum FleetBlocking {
    static func run<T>(timeout: TimeInterval = 90, _ work: @escaping @Sendable () async throws -> T) throws -> T {
        let box = ResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.result = .success(try await work()) } catch { box.result = .failure(error) }
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else {
            throw FleetDevError("The host did not answer within \(Int(timeout)) seconds.")
        }
        guard let result = box.result else { throw FleetDevError("The request ended without an answer.") }
        return try result.get()
    }

    private final class ResultBox<T>: @unchecked Sendable { var result: Result<T, Error>? }
}
