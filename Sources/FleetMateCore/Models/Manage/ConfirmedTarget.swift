import Foundation

/// One machine as it was confirmed: where the command will go, saved once and used as saved.
public struct ConfirmedTarget: Sendable, Hashable {
    public let computer: RosterComputer
    public let address: String
    public let user: String
    public let port: Int
    /// Where the scan got the address. Shown with it; it does not decide where the command goes.
    public let source: AddressSource

    public init(computer: RosterComputer, address: String, user: String, port: Int, source: AddressSource = .none) {
        self.computer = computer
        self.address = address
        self.user = user
        self.port = port
        self.source = source
    }

    /// The source in words, or that it is not known.
    public var sourceLabel: String {
        switch source {
        case .reportMate: "inventory"
        case .mdns: "live lookup"
        case .stored: "stored value"
        case .none: "Source not known"
        }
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
    /// Selected machines that are not online; a run leaves them out, and the confirmation says so.
    public let offline: [String]

    public init(targets: [ConfirmedTarget], unresolved: [String], offline: [String] = []) {
        self.targets = targets.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        self.unresolved = unresolved
        self.offline = offline
    }

    /// Why this list cannot be run, or nil. An unknown address refuses the whole run, and so
    /// does a duplicated id or address.
    public var problem: String? {
        if !unresolved.isEmpty {
            return "No address from the last scan for \(unresolved.joined(separator: ", ")). Nothing was started."
        }
        if targets.isEmpty { return "No machine is selected and online." }
        if Set(targets.map(\.id)).count != targets.count { return "Two selected machines share an id. Nothing was started." }
        if Set(targets.map(\.address)).count != targets.count { return "Two selected machines share an address. Nothing was started." }
        return nil
    }

    public func matches(_ confirmed: [ConfirmedTarget]) -> Bool { Set(targets) == Set(confirmed) && targets.count == confirmed.count }
}
