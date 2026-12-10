import DevMateCore
import DevMateUI
import FleetMateCore
import Foundation

extension Notification.Name {
    /// FleetMate's repository registry changed: Settings, onboarding, Repos.
    static let repoRegistryChanged = Notification.Name("repoRegistryChanged")
}

/// FleetMate's repository registry as DevMate's Repos reads it. FleetMate
/// keeps its own registry (`repos.json`, shared with the CLI); this renders
/// the tracked checkouts into the registry file DevMate reads, writes DevMate's
/// changes back through `RepoManager`, and keeps the two apps' hidden rows
/// and code folders the same.
@MainActor
final class FleetRepoRegistry {
    let source: RegistryRepoSource
    private let manager = RepoManager()
    private let directory: URL
    private let bundleID: String
    private let defaults: UserDefaults
    private var observer: NSObjectProtocol?
    private var registryObserver: NSObjectProtocol?
    private var lastHidden: Set<String> = []
    private var lastFolders: [String] = []
    /// Called after the list changes, so the Development model reads it again.
    var onChange: (() -> Void)?

    static let hiddenKey = "devmate.repos.hidden"
    static let codeFoldersKey = "devmate.repos.codeFolders"

    init(bundleID: String = Bundle.main.bundleIdentifier ?? "fleetmate", defaults: UserDefaults = .standard) {
        self.bundleID = bundleID
        self.defaults = defaults
        directory = URL(fileURLWithPath: AppEdition.current.supportPath("devmate-registry"), isDirectory: true)
        source = RegistryRepoSource(bundleID: bundleID, fallback: DMRepoCatalog(sections: []),
                                    directory: directory, usesDefaultLastGoodFile: false)
        render()
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults,
                                                          queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.defaultsChanged() }
        }
        // Settings, onboarding and the CLI change the registry too.
        registryObserver = NotificationCenter.default.addObserver(forName: .repoRegistryChanged, object: nil,
                                                                  queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, note.object as AnyObject? !== self else { return }
                self.render()
                self.onChange?()
            }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let registryObserver { NotificationCenter.default.removeObserver(registryObserver) }
    }

    /// The tracked checkouts, in the sidebar's groups.
    var records: [RepoRecord] { ((try? manager.records()) ?? []).filter { $0.isTracked && $0.isLocal } }

    static func devRepo(_ record: RepoRecord) -> DevRepo? {
        guard let local = record.local else { return nil }
        let provider: RepoProviderKind
        let remote: String?
        switch record.key.provider {
        case .gitHub:
            provider = .github
            remote = "\(record.key.owner)/\(record.key.name)"
        case .azureDevOps:
            provider = .azureDevOps
            remote = "\(record.key.project ?? record.key.owner)/\(record.key.name)"
        case .other:
            provider = .local
            remote = nil
        }
        return DevRepo(id: record.id, name: record.key.name, path: local.path, remote: remote, provider: provider)
    }

    /// Writes the registry file from FleetMate's registry and reads it back.
    func render() {
        let records = records
        let groups = RepoRecordGroup.groups(records)
        let sections = groups.map { group in
            DevMateCore.RepoSection(name: group.title, repos: group.records.compactMap(Self.devRepo))
        }.filter { !$0.repos.isEmpty }
        let settings = (try? manager.settings()) ?? FleetMateCore.RepoSettings.default
        let file = RenderedFile(app: .init(id: bundleID),
                                settings: DMRepoSettings(scanRoots: settings.scanRoots, protectedBranches: settings.protectedBranches),
                                sections: sections)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        if let data = try? JSONEncoder().encode(file) {
            try? data.write(to: source.registryFile, options: .atomic)
        }
        _ = source.reload()

        // FleetMate's hidden rows and code folders, in DevMate's settings.
        lastHidden = Set(records.filter(\.isHidden).map(\.id))
        defaults.set(lastHidden.sorted(), forKey: Self.hiddenKey)
        if settings.rootsChosen {
            lastFolders = settings.scanRoots.map(RepoSettings.expand)
            defaults.set(lastFolders, forKey: Self.codeFoldersKey)
        } else {
            lastFolders = defaults.stringArray(forKey: Self.codeFoldersKey) ?? []
        }
    }

    /// DevMate hid or showed a row, or chose code folders: write it to
    /// FleetMate's registry so the CLI and Settings agree.
    private func defaultsChanged() {
        let hidden = Set(defaults.stringArray(forKey: Self.hiddenKey) ?? [])
        if hidden != lastHidden {
            for id in hidden.symmetricDifference(lastHidden) {
                _ = try? manager.setHidden(id, hidden.contains(id))
            }
            lastHidden = hidden
            NotificationCenter.default.post(name: .repoRegistryChanged, object: self)
        }
        let folders = defaults.stringArray(forKey: Self.codeFoldersKey) ?? []
        if folders != lastFolders {
            let added = folders.filter { !lastFolders.contains($0) }
            lastFolders = folders
            if !added.isEmpty { try? manager.addScanRoots(added) }
        }
    }

    /// Stop Tracking, Delete Local Clone and adding found clones, written to
    /// FleetMate's registry.
    var writer: RepoRegistryWriter {
        RepoRegistryWriter(
            stopTracking: { [weak self] repo in
                guard let self else { return }
                _ = try self.manager.setTracked(repo.id, false)
                self.changed()
            },
            track: { [weak self] repos in
                guard let self else { return }
                for repo in repos {
                    _ = try await self.manager.link(path: RepoSettings.expand(repo.path), tracked: true)
                }
                self.changed()
            })
    }

    private func changed() {
        render()
        NotificationCenter.default.post(name: .repoRegistryChanged, object: self)
        onChange?()
    }

    private struct RenderedFile: Encodable {
        struct App: Encodable { var id: String }
        var schema_version = DevMate.registrySchemaVersion
        var app: App
        var settings: DMRepoSettings
        var sections: [DevMateCore.RepoSection]
    }
}

/// A checkout's path with the home folder as `~`.
func repoAbbreviatedPath(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
}
