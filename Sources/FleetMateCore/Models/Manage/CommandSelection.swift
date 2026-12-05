import Foundation

/// The command a run will use, with its label and trust level taken from the same
/// text: a typed command is never labelled or rated as the library command that
/// happens to be selected.
public struct CommandToRun: Sendable, Equatable {
    public let script: String
    public let label: String
    public let trust: CommandTrustLevel
    public let basis: ConfirmedRun.RatingBasis
}

public enum CommandSelection {
    public static func commandToRun(custom: String, selected: ManageCommand?) -> CommandToRun? {
        let typed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty {
            return CommandToRun(script: typed, label: typed, trust: CommandTrustLevel.inferred(from: typed), basis: .text)
        }
        guard let selected, !selected.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return CommandToRun(script: selected.command, label: selected.label, trust: selected.effectiveTrust, basis: .libraryAndText)
    }
}
