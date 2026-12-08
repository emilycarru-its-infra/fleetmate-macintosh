import Foundation

/// What an operator confirmed, and where it will run. A run uses this value and nothing
/// read later: the command, its label, its trust level and the machines are fixed together.
public struct ConfirmedRun: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// Text typed by a person, taken from the library or a history entry, or a filled-in
    /// template. Filled-in text only ever travels as a `PlaceholderCommand`, which only a
    /// successful fill creates.
    public enum Payload: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        case typed(String)
        case filled(PlaceholderCommand)
        /// A package copied to each machine and installed; the path is the local file.
        case package(path: String, name: String)

        /// Never the text itself: a filled-in command shows its hidden display, and typed text and
        /// packages show only what kind they are.
        public var description: String {
            switch self {
            case .typed(let text): "typed(\(text.unicodeScalars.count) characters)"
            case .filled(let command): "filled(\(command.description))"
            case .package(_, let name): "package(\(PlaceholderCommand.escaped(name)))"
            }
        }
        public var debugDescription: String { description }
        public var customMirror: Mirror { Mirror(self, children: ["payload": description], displayStyle: .enum) }
    }

    /// Whether a command that carries a hidden value may be sent at all. It is false until the plain text
    /// held in `script` and `PlaceholderCommand.commandLine` is replaced by a type that cannot be
    /// printed (approval requirement 8 in `PlaceholderPolicy.approved`). While it is false, `attempt`
    /// refuses such a run, so adding a secret-carrying command to the approved list does not make it run.
    public static let hiddenValuesMayBeSent = false

    public var description: String { "ConfirmedRun(\(payload.description), label: \(labelDisplay), \(targets.count) machines)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["payload": payload.description, "label": labelDisplay, "trust": trust, "targets": targets.map(\.name)], displayStyle: .struct)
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

    /// Selected machines that are online but have no address from the last scan, and selected
    /// machines that are not online. Both are shown before anything is confirmed. A machine with
    /// no address stops the whole run; one that is not online is left out of it.
    public private(set) var unresolved: [String] = []
    public private(set) var offline: [String] = []

    public enum RatingBasis: Sendable {
        /// Guessed from the command's text only (typed text).
        case text
        /// From a history entry, which keeps no rating of its own: at least caution, and no less
        /// than the library entry with the same text or the text itself.
        case history
        /// The stricter of a library entry's level and the text's. An entry with no level counts as
        /// at least caution; a level someone set is kept.
        case libraryAndText
        /// Fixed by the app.
        case fixed

        public var note: String {
            switch self {
            case .text: "FleetMate guessed this rating from the command's text. Nobody marked it."
            case .history: "This came from the history, which keeps no rating. It is treated as at least caution."
            case .libraryAndText: "Rated as the stricter of the library's level and the text's."
            case .fixed: "Rated by the app."
            }
        }

    }

    /// The heading. It never says a command is safe unless a person marked it so.
    public var title: String {
        if ratingBasis == .libraryAndText || ratingBasis == .fixed { return trust.warningTitle }
        switch trust {
        case .safe: return "Run command that reads as safe?"
        case .caution: return "Run command that reads as caution?"
        case .destructive: return "Run command that reads as destructive?"
        }
    }

    /// The sentence under the heading, in the same terms as `title`.
    public var explanation: String {
        guard trust == .safe else { return trust.warningMessage }
        return ratingBasis == .libraryAndText
            ? "This library entry is marked safe."
            : "FleetMate guessed this from the text. That is not a promise that the command is safe."
    }

    /// The user and port every machine here was confirmed with, or nil if they are not all the same.
    /// The run connects with these, not with settings read again.
    public var connection: (user: String, port: Int)? {
        guard let first = targets.first else { return nil }
        guard targets.allSatisfy({ $0.user == first.user && $0.port == first.port }) else { return nil }
        return (first.user, first.port)
    }

    /// The same value with the machines from a snapshot: those that will run, and the ones left out.
    public func machines(from snapshot: TargetSnapshot) -> ConfirmedRun {
        retargeted(to: snapshot)
    }

    /// The same value with the machines that were skipped, for the confirmation to list.
    public func listing(unresolved: [String], offline: [String]) -> ConfirmedRun {
        var copy = self
        copy.unresolved = unresolved
        copy.offline = offline
        return copy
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
    ///
    /// For a filled-in command this holds every value, secrets included. It is for the runner
    /// only: never show it, log it or put it in an error. Everything shown comes from
    /// `scriptDisplayLines`, `scriptHeading` and `displayWords`, which hide masked values.
    /// An approval requirement in `PlaceholderPolicy.approved` says to replace this with a type
    /// that cannot be printed before any command is approved.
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
        case .typed(let text):
            return ConfirmationDisplay.lines(text)
        case .filled(let command):
            // Never the real command line: a filled-in value may be a secret.
            return command.displayWords
        }
    }

    /// The heading for the text above.
    public var scriptHeading: String {
        switch payload {
        case .package: return "What will happen, step by step"
        case .typed(let text):
            let count = ConfirmationDisplay.lines(text).count
            return "The script: \(count) line\(count == 1 ? "" : "s"), \(text.unicodeScalars.count) characters, shown with escapes"
        case .filled(let command):
            return "The program and each argument, one per line; hidden values are marked (\(command.displayWords.count) words)"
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
    public func retargeted(to snapshot: TargetSnapshot) -> ConfirmedRun {
        ConfirmedRun(payload: payload, label: label, trust: trust, recordHistory: recordHistory, targets: snapshot.targets, basis: ratingBasis)
            .listing(unresolved: snapshot.unresolved, offline: snapshot.offline)
    }

    /// Whether this can start now, checked immediately before it runs. The list that passes
    /// this check is the list `targets` holds, and that is the list the run uses.
    public func attempt(isRunning: Bool, current: TargetSnapshot) -> RunAttempt {
        if case .typed(let text) = payload, let reason = RunText.refusal(for: text) { return .refused(reason) }
        if case .filled(let command) = payload, command.carriesHiddenValue, !Self.hiddenValuesMayBeSent {
            return .refused("This command has a hidden value, and a command with a hidden value cannot be sent yet. Nothing was started.")
        }
        if let problem = current.problem { return .refused(problem) }
        if !unresolved.isEmpty { return .refused("No address from the last scan for \(unresolved.joined(separator: ", ")). Nothing was started.") }
        if connection == nil { return .refused("The machines were not confirmed with one user and port. Nothing was started.") }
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
