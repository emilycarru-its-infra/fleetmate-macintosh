import FleetMateCore
import Foundation

/// FleetMate's pipeline refresh, kept as it was before DevMate: discovery
/// (every repository or project with recent runs) every fifteen minutes, and
/// between discoveries each refresh reads two of those sources in turn plus
/// up to two of the runs still going, wherever they are. DevMate's policy
/// sets the cadence (15 s while Pipelines shows active runs, else 60 s); the
/// first registry repository it asks about in a refresh does the reading
/// for every source, and the rest return nothing, which DevMate's merge
/// takes as "no change".
final class FleetRunRotation: @unchecked Sendable {
    private let lock = NSLock()
    private var sources: [String] = []
    private var sourceCursor = 0
    private var active: [String: PipelineRun] = [:]
    private var activeCursor = 0
    private var lastTick: Date?

    /// Refreshes closer together than this are the same refresh.
    static let tickSpacing: TimeInterval = 5
    static let perTick = 2

    /// True for the one call in a refresh that should do the reading.
    func claimTick(now: Date = Date()) -> Bool {
        lock.withLock {
            if let lastTick, now.timeIntervalSince(lastTick) < Self.tickSpacing { return false }
            lastTick = now
            return true
        }
    }

    /// After a rerun or cancel, the next refresh reads at once.
    func expedite() { lock.withLock { lastTick = nil } }

    func discovered(sources found: [String], runs: [PipelineRun]) {
        lock.withLock {
            sources = found
            sourceCursor = 0
            active = Dictionary(runs.filter(\.status.isActive).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        // Discovery counts as this refresh.
        _ = claimTick()
    }

    func note(_ runs: [PipelineRun]) {
        lock.withLock {
            for run in runs {
                if run.status.isActive { active[run.id] = run } else { active[run.id] = nil }
            }
        }
    }

    /// The next sources to read, in turn.
    func nextSources() -> [String] {
        lock.withLock { Self.rotate(sources, cursor: &sourceCursor) }
    }

    /// The next active runs to read again, in turn.
    func nextActive() -> [PipelineRun] {
        lock.withLock { Self.rotate(active.values.sorted { $0.id < $1.id }, cursor: &activeCursor) }
    }

    /// Active runs grouped by project, the next two projects in turn.
    func nextActiveByProject() -> [(project: String, ids: [Int])] {
        lock.withLock {
            let groups = Dictionary(grouping: active.values, by: \.container)
            return Self.rotate(groups.keys.sorted(), cursor: &activeCursor).map { ($0, groups[$0, default: []].map(\.runId)) }
        }
    }

    private static func rotate<T>(_ items: [T], cursor: inout Int) -> [T] {
        guard !items.isEmpty else { return [] }
        let count = min(perTick, items.count)
        let start = cursor % items.count
        cursor = (start + count) % items.count
        return (0..<count).map { items[(start + $0) % items.count] }
    }
}
