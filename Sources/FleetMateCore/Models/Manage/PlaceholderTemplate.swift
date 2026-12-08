import Foundation

/// A command with `<PLACEHOLDER>` tokens that must be filled in before it
/// runs. Placeholders are upper-case words in angle brackets, for example
/// `<USERNAME>` or `<PACKAGE_IDENTIFIER>`. Any placeholder whose name contains
/// PASSWORD, SECRET or TOKEN is sensitive: it is entered masked and redacted
/// in previews.
public struct PlaceholderTemplate: Identifiable, Hashable, Sendable {
    public let label: String
    public let command: String
    public let placeholders: [String]

    public var id: String { command }

    private static let tokenPattern = try! NSRegularExpression(pattern: "<([A-Z][A-Z0-9_]*)>")

    private init(label: String, command: String, placeholders: [String]) {
        self.label = label
        self.command = command
        self.placeholders = placeholders
    }

    /// Nil when the command has no placeholders.
    public static func detect(label: String, command: String) -> PlaceholderTemplate? {
        var found: [String] = []
        let range = NSRange(command.startIndex..., in: command)
        for match in tokenPattern.matches(in: command, range: range) {
            guard let tokenRange = Range(match.range, in: command) else {
                return PlaceholderTemplate(label: label, command: command, placeholders: ["<?>"])
            }
            let token = String(command[tokenRange])
            if !found.contains(token) { found.append(token) }
        }
        return found.isEmpty ? nil : PlaceholderTemplate(label: label, command: command, placeholders: found)
    }

    /// A message when `command` has placeholders that nothing on the command line fills in,
    /// so it is not sent as written.
    public static func unfilledMessage(for command: String) -> String? {
        guard let template = detect(label: "", command: command) else { return nil }
        return "Nothing ran. This text contains \(template.placeholders.joined(separator: ", ")), which FleetMate reads as a placeholder for a value. Text with a placeholder in it cannot run as written, and FleetMate cannot tell a placeholder from literal text that looks like one."
    }

    /// A guess from the name alone. It is never the only protection: a value is masked
    /// unless the rule for its place says it is public (see `isMasked`).
    public static func isSensitive(_ placeholder: String) -> Bool {
        let upper = placeholder.uppercased()
        if upper.contains("PASSWORD") || upper.contains("PASSWD") || upper.contains("SECRET") || upper.contains("TOKEN") { return true }
        let words = upper.trimmingCharacters(in: CharacterSet(charactersIn: "<>")).split(whereSeparator: { $0 == "_" || $0 == "-" }).map(String.init)
        let exact: Set<String> = ["PASS", "PASSCODE", "PASSPHRASE", "PWD", "PSK", "OTP", "PIN", "KEY", "CRED", "CREDENTIAL", "CREDENTIALS", "AUTH", "PRIVATE"]
        return words.contains { exact.contains($0) || $0.hasSuffix("KEY") || $0.hasSuffix("PASS") || $0.hasSuffix("PWD") }
    }

    /// Whether the value for `placeholder` is hidden on screen, in the preview and in the
    /// history. A value is shown only when the rule for its place marks it public and the
    /// name does not look like a secret; a refused template masks everything.
    public func isMasked(_ placeholder: String) -> Bool { isMasked(placeholder, policy: .approved) }

    func isMasked(_ placeholder: String, policy: PlaceholderPolicy) -> Bool {
        if Self.isSensitive(placeholder) { return true }
        guard case .success(let plan) = PlaceholderPlan.parse(command, policy: policy) else { return true }
        return plan.occurrences.contains { $0.token == placeholder && !$0.rule.isPublic }
    }

    public var hasMasked: Bool { placeholders.contains { isMasked($0) } }

    public var hasSensitive: Bool { placeholders.contains(where: Self.isSensitive) }

    /// Human label for a prompt field: USERNAME becomes "Username", PACKAGE_IDENTIFIER "Package identifier".
    public static func fieldLabel(_ placeholder: String) -> String {
        let name = placeholder
            .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            .replacingOccurrences(of: "_", with: " ")
            .lowercased()
        guard let first = name.first else { return placeholder }
        return first.uppercased() + name.dropFirst()
    }

    public func isComplete(_ values: [String: String]) -> Bool {
        placeholders.allSatisfy { !(values[$0] ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// Why this command can't take values, or nil. `audit`, the preview and `resolve`
    /// all read the template the same way.
    public var refusal: PlaceholderRefusal? { refusal(policy: .approved) }

    func refusal(policy: PlaceholderPolicy) -> PlaceholderRefusal? {
        if case .failure(let reason) = PlaceholderPlan.parse(command, policy: policy) { return reason }
        return nil
    }

    /// The command with each placeholder replaced by its value, or the reason it
    /// was refused. Nothing is returned for a refused template.
    public func resolve(_ values: [String: String]) throws -> PlaceholderCommand {
        try resolve(values, policy: .approved)
    }

    func resolve(_ values: [String: String], policy: PlaceholderPolicy) throws -> PlaceholderCommand {
        let plan: PlaceholderPlan
        switch PlaceholderPlan.parse(command, policy: policy) {
        case .failure(let reason): throw reason
        case .success(let parsed): plan = parsed
        }
        var checked: [String] = []
        for occurrence in plan.occurrences {
            guard let value = values[occurrence.token] else { throw PlaceholderRefusal.missingValue(occurrence.token) }
            if let reason = Self.check(value, for: occurrence) { throw reason }
            checked.append(value)
        }
        let rendered = plan.render { index, _ in checked[index] }
        guard let read = PlaceholderReadBack.words(rendered.line),
              read.map({ Array($0.unicodeScalars) }) == rendered.words.map({ Array($0.unicodeScalars) }) else {
            throw PlaceholderRefusal.readBackMismatch
        }
        // A value that is not secret but would be hidden for sharing text with a hidden one cannot be
        // confirmed by eye. Refuse the run rather than let part of the command go unseen.
        let decide = displayValue(plan: plan, values: values, policy: policy, checked: checked)
        let masked = Set(placeholders.filter { isMasked($0, policy: policy) })
        for (index, occurrence) in plan.occurrences.enumerated() where !masked.contains(occurrence.token) {
            if case .hidden = decide(index, occurrence.token) { throw PlaceholderRefusal.valueOverlapsHidden(occurrence.token) }
        }
        let display = plan.displayWords(decide)
        return PlaceholderCommand(commandLine: rendered.line, words: rendered.words, displayWords: display, carriesHiddenValue: !masked.isEmpty)
    }

    /// The command for display, with sensitive values hidden everywhere they appear.
    /// It is never run. Placeholders without an acceptable value stay as written.
    public func preview(_ values: [String: String]) -> Result<PlaceholderPreview, PlaceholderRefusal> {
        preview(values, policy: .approved)
    }

    func preview(_ values: [String: String], policy: PlaceholderPolicy) -> Result<PlaceholderPreview, PlaceholderRefusal> {
        let plan: PlaceholderPlan
        switch PlaceholderPlan.parse(command, policy: policy) {
        case .failure(let reason): return .failure(reason)
        case .success(let parsed): plan = parsed
        }
        let words = plan.displayWords(displayValue(plan: plan, values: values, policy: policy, checked: nil))
        return .success(PlaceholderPreview(text: words.joined(separator: " ")))
    }

    /// Decides, for every placeholder, what a display may show: the escaped value, the token
    /// while no acceptable value is typed, or the hidden mark.
    ///
    /// The rule. A masked value is always hidden. A shown value is hidden when it overlaps a
    /// masked one: after folding case, accents and width, it shares a run of three characters
    /// with the secret, or all of it (when it is shorter than three) appears in the secret, or
    /// all of the secret (when that is shorter than three) appears in it. It is also hidden
    /// when a run of three characters of the secret crosses the join between it and the shown
    /// value next to it, so a secret split over neighbouring words is caught. Three is the
    /// shortest run that hides anything: shorter runs would hide almost every value, longer
    /// ones would let two-character pieces of a secret through. A common word that shares three
    /// characters with a secret is hidden too; the mark tells the operator that something is
    /// hidden, and a command that cannot be checked safely does not run.
    private func displayValue(plan: PlaceholderPlan, values: [String: String], policy: PlaceholderPolicy,
                              checked: [String]?) -> (Int, String) -> PlaceholderPlan.Shown {
        let masked = Set(placeholders.filter { isMasked($0, policy: policy) })
        let secrets = masked.compactMap { values[$0] }.filter { !$0.isEmpty }
        let texts: [String?] = plan.occurrences.enumerated().map { index, occurrence in
            if masked.contains(occurrence.token) { return nil }
            if let checked { return checked[index] }
            guard let typed = values[occurrence.token], !typed.isEmpty, Self.check(typed, for: occurrence) == nil else { return nil }
            return typed
        }
        return { index, token in
            if masked.contains(token) { return .hidden }
            guard let value = texts[index] else { return .unfilled(token) }
            for secret in secrets {
                if Self.overlaps(secret, value) { return .hidden }
                if index > 0, let before = texts[index - 1], Self.crosses(secret, before, value) { return .hidden }
                if index + 1 < texts.count, let after = texts[index + 1], Self.crosses(secret, value, after) { return .hidden }
            }
            return .text(value)
        }
    }

    private static func folded(_ text: String) -> [Unicode.Scalar] {
        Array(text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).unicodeScalars)
    }

    static func overlaps(_ a: String, _ b: String) -> Bool {
        let x = folded(a), y = folded(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        let (short, long) = x.count <= y.count ? (x, y) : (y, x)
        let length = min(3, short.count)
        var windows = Set<String>()
        for start in 0...(short.count - length) { windows.insert(String(String.UnicodeScalarView(short[start..<(start + length)]))) }
        guard long.count >= length else { return false }
        for start in 0...(long.count - length) where windows.contains(String(String.UnicodeScalarView(long[start..<(start + length)]))) {
            return true
        }
        return false
    }

    /// Whether a run of the secret (three characters, or all of a shorter secret) crosses the
    /// join between `first` and `second` when they are written one after the other.
    static func crosses(_ secret: String, _ first: String, _ second: String) -> Bool {
        let s = folded(secret), a = folded(first), b = folded(second)
        guard !s.isEmpty, !a.isEmpty, !b.isEmpty else { return false }
        let length = min(3, s.count)
        guard length >= 2 else { return false }
        var windows = Set<String>()
        for start in 0...(s.count - length) { windows.insert(String(String.UnicodeScalarView(s[start..<(start + length)]))) }
        let joined = a + b
        guard joined.count >= length else { return false }
        let lowest = max(0, a.count - (length - 1))
        let highest = min(a.count - 1, joined.count - length)
        guard lowest <= highest else { return false }
        for start in lowest...highest where windows.contains(String(String.UnicodeScalarView(joined[start..<(start + length)]))) {
            return true
        }
        return false
    }

    private static func check(_ value: String, for occurrence: PlaceholderPlan.Occurrence) -> PlaceholderRefusal? {
        let token = occurrence.token
        let rule = occurrence.rule
        if value.isEmpty { return .emptyValue(token) }
        let scalars = Array(value.unicodeScalars)
        if scalars.count > rule.maxLength { return .valueNotAllowed(token) }
        for scalar in scalars {
            let lineBreak = scalar == "\n" || scalar == "\r" || scalar == "\u{2028}" || scalar == "\u{2029}" || scalar == "\u{85}"
            if scalar.value == 0 || lineBreak || scalar.properties.generalCategory == .control { return .valueNotAllowed(token) }
        }
        if value.trimmingCharacters(in: .whitespaces).isEmpty { return .emptyValue(token) }
        if !rule.allowsEdgeSpaces, scalars.first == " " || scalars.last == " " { return .valueNotAllowed(token) }
        if occurrence.atWordStart, !rule.allowsLeadingHyphen {
            let forms = [value, value.decomposedStringWithCanonicalMapping, value.precomposedStringWithCanonicalMapping,
                         String(cString: NSString(string: value).fileSystemRepresentation)]
            if forms.contains(where: { $0.unicodeScalars.first == "-" }) { return .valueLooksLikeOption(token) }
        }
        for scalar in scalars where !rule.allows(scalar) { return .valueNotAllowed(token) }
        return nil
    }
}
