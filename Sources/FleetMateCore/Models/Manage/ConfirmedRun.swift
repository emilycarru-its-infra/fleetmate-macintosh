import Foundation

/// What an operator confirmed, and where it will run. A run uses this value and nothing
/// read later: the command, its label, its trust level and the machines are fixed together.
public struct ConfirmedRun: Sendable {
    /// Text typed by a person, taken from the library or a history entry, or a filled-in
    /// template. Filled-in text only ever travels as a `PlaceholderCommand`, which only a
    /// successful fill creates.
    public enum Payload: Sendable {
        case typed(String)
        case filled(PlaceholderCommand)
        /// A package copied to each machine and installed; the path is the local file.
        case package(path: String, name: String)
    }

    public let payload: Payload
    public let label: String
    public let trust: CommandTrustLevel
    public let recordHistory: Bool
    /// The machines as confirmed: id, name, saved address, user and port, saved once. This
    /// list is what FleetMate's `ssh` and `scp` calls are given; no later inventory or address
    /// lookup replaces it. It does not prove where ssh connects or which Mac answers.
    public let targets: [ConfirmedTarget]

    public init(typed script: String, label: String, trust: CommandTrustLevel, recordHistory: Bool, targets: [ConfirmedTarget]) {
        self.init(payload: .typed(script), label: label, trust: trust, recordHistory: recordHistory, targets: targets)
    }

    public init(filled command: PlaceholderCommand, label: String, trust: CommandTrustLevel, recordHistory: Bool, targets: [ConfirmedTarget]) {
        self.init(payload: .filled(command), label: label, trust: trust, recordHistory: recordHistory, targets: targets)
    }

    public init(package path: String, name: String, label: String, trust: CommandTrustLevel, targets: [ConfirmedTarget]) {
        self.init(payload: .package(path: path, name: name), label: label, trust: trust, recordHistory: true, targets: targets)
    }

    private init(payload: Payload, label: String, trust: CommandTrustLevel, recordHistory: Bool, targets: [ConfirmedTarget]) {
        self.payload = payload
        self.label = label
        self.trust = trust
        self.recordHistory = recordHistory
        self.targets = targets
    }

    public var isFilled: Bool {
        if case .filled = payload { return true }
        return false
    }

    /// The text sent to the machines. For a package, the line recorded in the history.
    public var script: String {
        switch payload {
        case .typed(let text): text
        case .filled(let command): command.commandLine
        case .package(_, let name): "installer -pkg \(name) -target /"
        }
    }

    /// What the confirmation shows of the script: every line, escaped by the one display
    /// function, so control, bidi and invisible characters cannot hide or reshape it.
    public var scriptDisplayLines: [String] {
        script.split(separator: "\n", omittingEmptySubsequences: false).map { PlaceholderCommand.escaped(String($0)) }
    }

    /// The label as shown. It is a name, never a description of what runs.
    public var labelDisplay: String { PlaceholderCommand.escaped(label) }

    public var targetNames: [String] { targets.map(\.name) }

    /// Shown with every confirmation that connects over ssh. The address is FleetMate's saved
    /// address; it is not proof of which Mac answers.
    public static let connectionNotice = "Addresses shown are FleetMate's saved addresses. This Mac's ssh settings can change where it connects, and FleetMate does not check which Mac answers."

    /// The program and each argument on its own, with values that are not public hidden,
    /// for filled-in templates; nil for typed commands.
    public var displayWords: [String]? {
        if case .filled(let command) = payload { return command.displayWords }
        return nil
    }

    /// The same confirmed command for a different set of machines.
    public func retargeted(to targets: [ConfirmedTarget]) -> ConfirmedRun {
        ConfirmedRun(payload: payload, label: label, trust: trust, recordHistory: recordHistory, targets: targets)
    }

    /// Whether this can start now, checked immediately before it runs. The list that passes
    /// this check is the list `targets` holds, and that is the list the run uses.
    public func attempt(isRunning: Bool, current: TargetSnapshot) -> RunAttempt {
        if case .typed(let text) = payload, let reason = RunText.refusal(for: text) { return .refused(reason) }
        if let problem = current.problem { return .refused(problem) }
        if isRunning { return .alreadyRunning }
        if !current.matches(targets) { return .machinesChanged }
        return .ready
    }
}

/// The result of asking to run something that was confirmed.
public enum RunAttempt: Equatable, Sendable {
    case ready
    case alreadyRunning
    case machinesChanged
    /// The text is not something that may run as written. The reason holds no value.
    case refused(String)

    public var message: String? {
        switch self {
        case .ready: nil
        case .alreadyRunning: "A command is already running. Nothing was started."
        case .machinesChanged: "The selected machines or their saved addresses changed. Check them, then run again."
        case .refused(let reason): reason
        }
    }
}

/// Text that may not run as written, wherever it comes from: typed, saved or imported.
public enum RunText {
    /// Why `command` may not run as written, or nil. A placeholder that nothing filled in,
    /// or the marks that stand for a hidden value, must never run as if they were values.
    public static func refusal(for command: String) -> String? {
        if let message = PlaceholderTemplate.unfilledMessage(for: command) { return message }
        if command.contains(PlaceholderCommand.hiddenMark) {
            return "This command has hidden values in it and cannot run as written."
        }
        return nil
    }
}

/// What to do with a command that is ready to run.
public enum RunDecision: Equatable, Sendable {
    case runNow
    case confirm
    /// The machines are not the ones the operator saw: ask again.
    case reconfirm

    /// A filled-in template and a history rerun always ask. Other commands ask unless they
    /// are rated safe. Changed machines always ask again.
    public static func decide(trust: CommandTrustLevel, filled: Bool, alwaysConfirm: Bool = false, seen: TargetSnapshot?, current: TargetSnapshot) -> RunDecision {
        if let seen, seen != current { return .reconfirm }
        if filled || alwaysConfirm { return .confirm }
        return trust == .safe ? .runNow : .confirm
    }
}
