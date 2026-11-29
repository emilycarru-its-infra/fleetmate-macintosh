import Foundation

/// One machine as it was confirmed: where the command will go, saved once and used as saved.
public struct ConfirmedTarget: Sendable, Hashable {
    public let computer: RosterComputer
    public let address: String
    public let user: String
    public let port: Int

    public init(computer: RosterComputer, address: String, user: String, port: Int) {
        self.computer = computer
        self.address = address
        self.user = user
        self.port = port
    }

    public var id: String { "\(computer.id)" }
    public var name: String { computer.displayName }

    /// Every field that decides where the command goes.
    private var key: [String] { [id, name, address, user, String(port)] }

    public static func == (a: ConfirmedTarget, b: ConfirmedTarget) -> Bool { a.key == b.key }
    public func hash(into hasher: inout Hasher) { hasher.combine(key) }

    /// The target the runner connects to; its address is the saved one.
    public var runnerTarget: CommandRunner.Target { CommandRunner.Target(computer: computer, ip: address) }
}

/// The machines a run would use at one moment, and anything that stops it from running.
public struct TargetSnapshot: Sendable, Equatable {
    public let targets: [ConfirmedTarget]
    /// Selected online machines that have no address.
    public let unresolved: [String]

    public init(targets: [ConfirmedTarget], unresolved: [String]) {
        self.targets = targets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        self.unresolved = unresolved
    }

    /// Why this list cannot be run, or nil. An unknown address refuses the whole run, and so
    /// does a duplicated id or address.
    public var problem: String? {
        if !unresolved.isEmpty {
            return "No address is known for \(unresolved.joined(separator: ", ")). Nothing was started."
        }
        if targets.isEmpty { return "No machine is selected and online." }
        if Set(targets.map(\.id)).count != targets.count { return "Two selected machines share an id. Nothing was started." }
        if Set(targets.map(\.address)).count != targets.count { return "Two selected machines share an address. Nothing was started." }
        return nil
    }

    public func matches(_ confirmed: [ConfirmedTarget]) -> Bool { Set(targets) == Set(confirmed) && targets.count == confirmed.count }
}
