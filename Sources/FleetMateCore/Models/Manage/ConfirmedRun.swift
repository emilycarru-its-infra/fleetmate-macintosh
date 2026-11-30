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
    /// The machines as confirmed: id, name, address from the last scan, user and port, kept once. This
    /// list is what FleetMate's `ssh` and `scp` calls are given; no later inventory or address
    /// lookup replaces it. It does not prove where ssh connects or which Mac answers.
    public let targets: [ConfirmedTarget]
    /// Where the trust level comes from, shown with it.
    public let ratingBasis: RatingBasis

    public enum RatingBasis: Sendable {
        /// Rated from the command's text only (typed text and history entries).
        case text
        /// The stricter of the library's level and the text's.
        case libraryAndText
        /// Fixed by the app.
        case fixed

        public var note: String {
            switch self {
            case .text: "Rated from the command's text only; it has no stated rating."
            case .libraryAndText: "Rated as the stricter of the library's level and the text's."
            case .fixed: "Rated by the app."
            }
        }
    }

    public init(typed script: String, label: String, trust: CommandTrustLevel, recordHistory: Bool, targets: [ConfirmedTarget], basis: RatingBasis = .text) {
        self.init(payload: .typed(script), label: label, trust: trust, recordHistory: recordHistory, targets: targets, basis: basis)
    }

    public init(filled command: PlaceholderCommand, label: String, trust: CommandTrustLevel, recordHistory: Bool, targets: [ConfirmedTarget], basis: RatingBasis = .text) {
        self.init(payload: .filled(command), label: label, trust: trust, recordHistory: recordHistory, targets: targets, basis: basis)
    }

    public init(package path: String, name: String, label: String, trust: CommandTrustLevel, targets: [ConfirmedTarget]) {
        self.init(payload: .package(path: path, name: name), label: label, trust: trust, recordHistory: true, targets: targets, basis: .fixed)
    }

    private init(payload: Payload, label: String, trust: CommandTrustLevel, recordHistory: Bool, targets: [ConfirmedTarget], basis: RatingBasis) {
        self.payload = payload
        self.label = label
        self.trust = trust
        self.recordHistory = recordHistory
        self.targets = targets
        self.ratingBasis = basis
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

    /// What the confirmation shows. For typed and filled-in text: every line of the script, escaped by
    /// the one display function. For a package: the real steps, which are not the same as the history
    /// line.
    public var scriptDisplayLines: [String] {
        switch payload {
        case .package(let path, let name):
            return [
                "1  Copy the file \"" + PlaceholderCommand.escaped(path) + "\" to each machine with scp. The file is read again for each machine.",
                "2  On each machine, run sudo /usr/sbin/installer -pkg on the copy (named \"" + PlaceholderCommand.escaped(name)
                    + "\", in a temporary folder chosen when it runs) with -target /.",
                "The contents are not checked after copying, and nothing here shows a size or a checksum.",
            ]
        case .typed, .filled:
            return ConfirmationDisplay.lines(script)
        }
    }

    /// The heading for the text above.
    public var scriptHeading: String {
        switch payload {
        case .package: return "What will happen, step by step"
        case .typed, .filled:
            let count = ConfirmationDisplay.lines(script).count
            return "The script: \(count) line\(count == 1 ? "" : "s"), \(script.unicodeScalars.count) characters, shown with escapes"
        }
    }

    /// The label as shown. It is a name, never a description of what runs.
    public var labelDisplay: String { ConfirmationDisplay.line(label) }

    public var targetNames: [String] { targets.map(\.name) }

    /// Shown with every confirmation that connects over ssh. The address is FleetMate's saved
    /// address; it is not proof of which Mac answers.
    public static let connectionNotice = "Addresses come from the last scan. This Mac's ssh settings can change where FleetMate connects, and FleetMate does not check which Mac answers."

    /// The program and each argument on its own, with values that are not public hidden,
    /// for filled-in templates; nil for typed commands.
    public var displayWords: [String]? {
        if case .filled(let command) = payload { return command.displayWords }
        return nil
    }

    /// The same confirmed command for a different set of machines.
    public func retargeted(to targets: [ConfirmedTarget]) -> ConfirmedRun {
        ConfirmedRun(payload: payload, label: label, trust: trust, recordHistory: recordHistory, targets: targets, basis: ratingBasis)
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
        case .machinesChanged: "The selected machines or their addresses from the last scan changed. Check them, then run again."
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
