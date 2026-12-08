import Foundation

/// What a value may be where a placeholder sits.
struct PlaceholderValueRule: Sendable {
    var maxLength = 256
    /// By default: no control, format (joiners, bidi and tag characters), line or paragraph
    /// separator, private-use or unassigned scalar, and none of the blank-looking letters
    /// and symbols that can hide in text. A space is the only blank allowed.
    var allows: @Sendable (Unicode.Scalar) -> Bool = PlaceholderValueRule.visibleText
    var allowsLeadingHyphen = false
    var allowsEdgeSpaces = false
    /// True only for a value that is safe to show on screen, in a preview and in the history.
    /// Every other value is masked and kept out of the history.
    var isPublic = false

    static let visibleText: @Sendable (Unicode.Scalar) -> Bool = { scalar in
        if scalar.value == 0x20 { return true }
        let blankLooking: Set<UInt32> = [0x034F, 0x115F, 0x1160, 0x3164, 0xFFA0, 0x2800, 0x180E, 0x00AD, 0x061C]
        if blankLooking.contains(scalar.value) || scalar.properties.isDefaultIgnorableCodePoint { return false }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator, .privateUse, .unassigned, .surrogate: return false
        default: return true
        }
    }

    /// ASCII letters, digits and `. _ @ + -`, for names and identifiers.
    static func name(maxLength: Int = 64, isPublic: Bool = false) -> PlaceholderValueRule {
        PlaceholderValueRule(maxLength: maxLength, allows: { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39) || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A) || ".-_@+".unicodeScalars.contains(scalar)
        }, isPublic: isPublic)
    }

    /// Visible text on one line.
    static func plainText(maxLength: Int = 256, isPublic: Bool = false) -> PlaceholderValueRule {
        PlaceholderValueRule(maxLength: maxLength, isPublic: isPublic)
    }
}

/// One word after a command's name.
enum PlaceholderSlot: Sendable {
    /// Fixed text, quoted or not, with no placeholder.
    case literal(String)
    /// A whole word that is exactly one placeholder, bare or in quotes.
    case value(PlaceholderValueRule)
    /// Fixed unquoted text followed by one placeholder, such as `--name=<NAME>`.
    case prefixed(String, PlaceholderValueRule)
    /// One quoted word of fixed text with placeholders inside it.
    case text(PlaceholderValueRule, maxPlaceholders: Int)
}

/// A command whose arguments are treated as data, and the argument lists a
/// template may give it. The program is an absolute path, matched exactly as
/// written in the template, so no alias, function or search path can stand in for it.
struct PlaceholderCommandRule: Sendable {
    let command: String
    let shapes: [[PlaceholderSlot]]
}

/// The commands a template with placeholders may run. Anything not listed is refused.
struct PlaceholderPolicy: Sendable {
    let rules: [String: PlaceholderCommandRule]

    init(rules: [PlaceholderCommandRule]) {
        var table: [String: PlaceholderCommandRule] = [:]
        for rule in rules {
            precondition(rule.command.hasPrefix("/"), "approved commands are written as absolute paths")
            precondition(table[rule.command] == nil, "a command is approved once")
            table[rule.command] = rule
        }
        self.rules = table
    }

    /// The reviewed list: the commands the bundled templates use, and nothing else.
    ///
    /// `/usr/bin/printf` prints the receipt identifier for "Forget package receipt (template)"
    /// with a fixed `%s\n` format, so a value is only ever printed as text and never read as
    /// a format, an option or shell syntax. The identifier is public and limited to letters,
    /// digits and `. _ @ + -`.
    ///
    /// Every entry takes only public values. A command that would take a secret stays off the
    /// list until each of these is built, tested and reviewed:
    ///  1. a rule for short secrets. The three-character overlap rule hides ordinary values
    ///     that share three characters with a secret, so a one-character secret hides 30 of the
    ///     65 ordinary words in `testHidingRuleOnOrdinaryWordsAndPaths` and a two-character one
    ///     hides 3. Set a safe minimum secret length, or refuse only where a secret cannot be
    ///     protected, and do not weaken the hiding rule;
    ///  2. no secret in a command-line argument, decided by the slot's rule and not by the
    ///     placeholder's name;
    ///  3. host-key checking before anything sends a secret (host-key checking is off today);
    ///  4. `ConfirmedRun.script` holds every value of a filled-in command, secrets included, as a
    ///     plain string, and so does `PlaceholderCommand.commandLine`. Replace both with a type
    ///     that cannot be printed, logged or put in an error, and that only the runner can open.
    /// Before adding any other command, also check that the confirmation shows the program, each
    /// argument and the machines (`PlaceholderCommand.displayWords`, `ConfirmedRun.targetNames`),
    /// that the person can identify the program, the action and every target from what is shown,
    /// and that filled-in text runs only through `ConfirmedRun`'s checked payload. Today
    /// `ConfirmedRun(typed:)`, `CommandRunner.run`, `SecureShellService.execute` and
    /// `executeBatch` take any text, so only the layout of the code keeps filled-in text away
    /// from them. A test names every approved command, so adding one is a decision.
    static let approved = PlaceholderPolicy(rules: [
        PlaceholderCommandRule(command: "/usr/bin/printf", shapes: [[
            .literal("%s\\n"),
            .literal("Safety: run manually with exact identifier:"),
            .text(.name(maxLength: 255, isPublic: true), maxPlaceholders: 1),
        ]]),
    ])
}

/// Why a template or a value was refused. The messages are fixed text; they never
/// contain a value.
public enum PlaceholderRefusal: Error, LocalizedError, Equatable, Sendable {
    case notPlainAscii
    case shellSyntax
    case unclosedQuote
    case quotedContent
    case placeholderForm
    case placeholderMismatch
    case commandNotApproved
    case argumentsNotApproved
    case missingValue(String)
    case emptyValue(String)
    case valueNotAllowed(String)
    case valueLooksLikeOption(String)
    case readBackMismatch
    case secretInArgument
    case valueOverlapsHidden(String)

    public var errorDescription: String? {
        switch self {
        case .notPlainAscii: "This command can't take values: it has characters other than plain printable ASCII."
        case .shellSyntax: "This command can't take values: it uses shell syntax other than one simple command."
        case .unclosedQuote: "This command can't take values: a quote is not closed."
        case .quotedContent: "This command can't take values: it has an expansion or escape inside double quotes."
        case .placeholderForm: "This command can't take values: a placeholder is not written in full."
        case .placeholderMismatch: "This command can't take values: its placeholders could not be matched."
        case .commandNotApproved: "This command can't take values: its program is not on the approved list."
        case .argumentsNotApproved: "This command can't take values: its arguments are not on the approved list."
        case .missingValue(let name): "A value for \(name) is missing."
        case .emptyValue(let name): "The value for \(name) can't be empty."
        case .valueNotAllowed(let name): "The value for \(name) has characters or a length that this command does not accept."
        case .valueLooksLikeOption(let name): "The value for \(name) can't start with a hyphen."
        case .readBackMismatch: "The filled-in command did not read back as expected, so it was not used."
        case .valueOverlapsHidden(let name): "The value for \(name) shares text with a value that is hidden, so it cannot be shown to confirm. Change one of them."
        case .secretInArgument: "This command can't take values: a secret would be passed as a command-line argument, which other users on the machine can read."
        }
    }
}

/// A filled-in command. Only a template that passed every check produces one.
public struct PlaceholderCommand: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The shell text to run. It holds every value, secrets included: never show, log or print it.
    public let commandLine: String
    /// The program and its arguments, as the shell will pass them. Same warning.
    public let words: [String]
    /// The same words for display, from the one function that shows values anywhere.
    public let displayWords: [String]
    /// True when a value that is hidden on screen is part of the command line.
    public let carriesHiddenValue: Bool

    init(commandLine: String, words: [String], displayWords: [String], carriesHiddenValue: Bool) {
        self.commandLine = commandLine
        self.words = words
        self.displayWords = displayWords
        self.carriesHiddenValue = carriesHiddenValue
    }

    /// Printing, interpolating, debugging and reflecting (`dump`, a debugger, a crash report built from
    /// the value) all give the hidden display only.
    public var description: String { "PlaceholderCommand(" + displayWords.joined(separator: " ") + ")" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["displayWords": displayWords], displayStyle: .struct) }

    /// What stands for a hidden value. A value can never contain it as typed: display
    /// writes every character outside printable ASCII as an escape.
    public static let hiddenMark = "\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}"

    /// Text as shown inside a quoted word: a backslash, a double quote and every scalar
    /// outside printable ASCII are written as escapes, so two different texts never show the
    /// same way.
    public static func escaped(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x5C: out += "\\\\"
            case 0x22: out += "\\\""
            case 0x20...0x7E: out.unicodeScalars.append(scalar)
            default: out += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
            }
        }
        return out
    }
}

/// The same command with sensitive values hidden, for display only.
public struct PlaceholderPreview: Sendable {
    public let text: String
}
