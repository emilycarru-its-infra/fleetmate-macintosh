import Foundation

/// A template read as one simple command: words made of plain text, quoted
/// sections and whole placeholders. Anything else is refused while reading.
struct PlaceholderPlan {
    enum Inner: Equatable {
        case text(String)
        case placeholder(String)
    }

    enum Part: Equatable {
        case literal(String)
        case placeholder(String)
        case single([Inner])
        case double([Inner])
    }

    struct Word {
        var parts: [Part] = []

        /// The fixed text of the word when it has no placeholder.
        var fixedText: String? {
            var out = ""
            for part in parts {
                switch part {
                case .literal(let text): out += text
                case .placeholder: return nil
                case .single(let inner), .double(let inner):
                    for piece in inner {
                        guard case .text(let text) = piece else { return nil }
                        out += text
                    }
                }
            }
            return out
        }

        var tokens: [String] {
            parts.flatMap { part -> [String] in
                switch part {
                case .literal: return []
                case .placeholder(let token): return [token]
                case .single(let inner), .double(let inner):
                    return inner.compactMap { if case .placeholder(let token) = $0 { return token } else { return nil } }
                }
            }
        }

        /// The token when the word is exactly one placeholder, bare or in quotes.
        var soleToken: String? {
            guard parts.count == 1 else { return nil }
            switch parts[0] {
            case .placeholder(let token): return token
            case .single(let inner), .double(let inner):
                if inner.count == 1, case .placeholder(let token) = inner[0] { return token }
                return nil
            case .literal: return nil
            }
        }
    }

    struct Occurrence {
        let token: String
        let rule: PlaceholderValueRule
        /// True when the value is the start of its word, so a leading hyphen would read as an option.
        let atWordStart: Bool
    }

    let words: [Word]
    /// One entry per placeholder in the template, in order, with the rule for its place.
    let occurrences: [Occurrence]

    // MARK: - Reading

    private static let unquotedSafe: Set<Unicode.Scalar> = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./:,@%+-=".unicodeScalars)
    private static let tokenPattern = try! NSRegularExpression(pattern: "<([A-Z][A-Z0-9_]*)>")

    /// The placeholder starting at `index`, as its token and length.
    private static func token(in s: [Unicode.Scalar], at index: Int) -> (String, Int)? {
        guard s[index] == "<", index + 2 < s.count, ("A"..."Z").contains(s[index + 1]) else { return nil }
        var j = index + 2
        while j < s.count, ("A"..."Z").contains(s[j]) || ("0"..."9").contains(s[j]) || s[j] == "_" { j += 1 }
        guard j < s.count, s[j] == ">" else { return nil }
        return (String(String.UnicodeScalarView(s[index...j])), j - index + 1)
    }

    private static func inner(_ content: ArraySlice<Unicode.Scalar>) -> [Inner]? {
        let s = Array(content)
        var out: [Inner] = []
        var text = String.UnicodeScalarView()
        var i = 0
        while i < s.count {
            if s[i] == "<", let (token, length) = token(in: s, at: i) {
                if !text.isEmpty { out.append(.text(String(text))); text = String.UnicodeScalarView() }
                out.append(.placeholder(token))
                i += length
            } else {
                text.append(s[i])
                i += 1
            }
        }
        if !text.isEmpty { out.append(.text(String(text))) }
        return out
    }

    static func parse(_ command: String, policy: PlaceholderPolicy) -> Result<PlaceholderPlan, PlaceholderRefusal> {
        let s = Array(command.unicodeScalars)
        guard s.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E }) else { return .failure(.notPlainAscii) }

        var words: [Word] = []
        var current = Word()
        var literal = String.UnicodeScalarView()
        func flushLiteral() {
            if !literal.isEmpty { current.parts.append(.literal(String(literal))); literal = String.UnicodeScalarView() }
        }
        func endWord() {
            flushLiteral()
            if !current.parts.isEmpty { words.append(current); current = Word() }
        }

        var i = 0
        while i < s.count {
            let c = s[i]
            if c == " " {
                endWord()
                i += 1
            } else if c == "'" || c == "\"" {
                flushLiteral()
                guard let close = s[(i + 1)...].firstIndex(of: c) else { return .failure(.unclosedQuote) }
                let content = s[(i + 1)..<close]
                if c == "\"", content.contains(where: { $0 == "$" || $0 == "`" || $0 == "\\" || $0 == "!" }) {
                    return .failure(.quotedContent)
                }
                guard let pieces = inner(content) else { return .failure(.shellSyntax) }
                current.parts.append(c == "'" ? .single(pieces) : .double(pieces))
                i = close + 1
            } else if c == "<" {
                guard let (token, length) = token(in: s, at: i) else { return .failure(.placeholderForm) }
                flushLiteral()
                current.parts.append(.placeholder(token))
                i += length
            } else if unquotedSafe.contains(c) {
                // An unquoted word that starts with `=` is expanded by zsh.
                if c == "=", literal.isEmpty, current.parts.isEmpty { return .failure(.shellSyntax) }
                literal.append(c)
                i += 1
            } else {
                return .failure(.shellSyntax)
            }
        }
        endWord()
        guard let first = words.first else { return .failure(.shellSyntax) }

        // The program: plain unquoted text, no placeholder, no assignment.
        guard first.parts.count == 1, case .literal(let name) = first.parts[0], !name.unicodeScalars.contains("=") else {
            return .failure(.commandNotApproved)
        }

        // Every placeholder the reader finds must be exactly one place in the plan, and the reverse.
        let range = NSRange(command.startIndex..., in: command)
        let found = tokenPattern.matches(in: command, range: range).compactMap { Range($0.range, in: command).map { String(command[$0]) } }
        let planned = words.flatMap(\.tokens)
        guard found == planned else { return .failure(.placeholderMismatch) }

        // No slot takes a command-line argument that is a secret: a program's arguments can be
        // read by other users on the machine. A route for secrets has to come first.
        if planned.contains(where: PlaceholderTemplate.isSensitive) { return .failure(.secretInArgument) }
        guard let rule = policy.rules[name] else { return .failure(.commandNotApproved) }
        let arguments = Array(words.dropFirst())
        for shape in rule.shapes where shape.count == arguments.count {
            if let occurrences = match(arguments, shape) {
                return .success(PlaceholderPlan(words: words, occurrences: occurrences))
            }
        }
        return .failure(.argumentsNotApproved)
    }

    private static func match(_ arguments: [Word], _ shape: [PlaceholderSlot]) -> [Occurrence]? {
        var occurrences: [Occurrence] = []
        for (word, slot) in zip(arguments, shape) {
            switch slot {
            case .literal(let expected):
                guard word.fixedText == expected else { return nil }
            case .value(let rule):
                guard let token = word.soleToken else { return nil }
                occurrences.append(Occurrence(token: token, rule: rule, atWordStart: true))
            case .prefixed(let prefix, let rule):
                guard word.parts.count == 2, case .literal(let text) = word.parts[0], text == prefix else { return nil }
                switch word.parts[1] {
                case .placeholder(let token): occurrences.append(Occurrence(token: token, rule: rule, atWordStart: false))
                case .single(let inner), .double(let inner):
                    guard inner.count == 1, case .placeholder(let token) = inner[0] else { return nil }
                    occurrences.append(Occurrence(token: token, rule: rule, atWordStart: false))
                case .literal: return nil
                }
            case .text(let rule, let maxPlaceholders):
                guard word.parts.count == 1 else { return nil }
                let inner: [Inner]
                switch word.parts[0] {
                case .single(let pieces), .double(let pieces): inner = pieces
                default: return nil
                }
                let tokens = inner.compactMap { piece -> String? in if case .placeholder(let token) = piece { return token } else { return nil } }
                guard !tokens.isEmpty, tokens.count <= maxPlaceholders else { return nil }
                if case .text(let first)? = inner.first, first.unicodeScalars.first == "-" { return nil }
                // A value that starts the text or follows a space starts a word of what the text says,
                // so a leading hyphen is refused there too.
                var startsWord = true
                for piece in inner {
                    switch piece {
                    case .placeholder(let token):
                        occurrences.append(Occurrence(token: token, rule: rule, atWordStart: startsWord))
                        startsWord = false
                    case .text(let text):
                        startsWord = text.unicodeScalars.last == " "
                    }
                }
            }
        }
        return occurrences
    }

    // MARK: - Filling in

    /// The shell text and the words it must read back as, with `value` supplying each
    /// placeholder. Every word, the program included, is written the same way from its
    /// final text: single-quoted runs, with an apostrophe written as a double-quoted
    /// apostrophe between them. No run is empty and no two quotes touch, so the text
    /// reads the same under every zsh quoting option.
    func render(_ value: (Int, String) -> String) -> (line: String, words: [String]) {
        var lines: [String] = []
        var expected: [String] = []
        var index = 0
        for (position, word) in words.enumerated() {
            var plain = ""
            for part in word.parts {
                switch part {
                case .literal(let text): plain += text
                case .placeholder(let token):
                    plain += value(index, token); index += 1
                case .single(let inner), .double(let inner):
                    for piece in inner {
                        switch piece {
                        case .text(let text): plain += text
                        case .placeholder(let token): plain += value(index, token); index += 1
                        }
                    }
                }
            }
            expected.append(plain)
            lines.append(Self.quoted(plain))
        }
        return (lines.joined(separator: " "), expected)
    }

    /// What a placeholder shows as in a display: its escaped text, or the mark for a hidden value.
    enum Shown {
        case text(String)
        case hidden
        /// A placeholder with no acceptable value yet. It shows in angle marks that no typed text can
        /// produce, so a typed `<NAME>` never looks like an unfilled one.
        case unfilled(String)
    }

    /// Every word as shown, one quoted string each. This is the one place values are turned
    /// into display text, for the preview and the confirmation alike.
    func displayWords(_ value: (Int, String) -> Shown) -> [String] {
        var index = 0
        func piece(_ token: String) -> String {
            defer { index += 1 }
            switch value(index, token) {
            case .text(let text): return PlaceholderCommand.escaped(text)
            case .hidden: return PlaceholderCommand.hiddenMark
            case .unfilled(let token): return "\u{27E8}" + token.dropFirst().dropLast() + "\u{27E9}"
            }
        }
        return words.map { word in
            var out = "\""
            for part in word.parts {
                switch part {
                case .literal(let text): out += PlaceholderCommand.escaped(text)
                case .placeholder(let token): out += piece(token)
                case .single(let inner), .double(let inner):
                    for item in inner {
                        switch item {
                        case .text(let text): out += PlaceholderCommand.escaped(text)
                        case .placeholder(let token): out += piece(token)
                        }
                    }
                }
            }
            return out + "\""
        }
    }

    /// `text` as one shell word made of single-quoted runs and double-quoted apostrophes.
    static func quoted(_ text: String) -> String {
        if text.isEmpty { return "''" }
        var out = ""
        var run = String.UnicodeScalarView()
        func flush() { if !run.isEmpty { out += "'" + String(run) + "'"; run = String.UnicodeScalarView() } }
        for scalar in text.unicodeScalars {
            if scalar == "'" { flush(); out += "\"'\"" } else { run.append(scalar) }
        }
        flush()
        return out
    }
}

/// Reads shell text back with only the quoting the filler writes, so the result
/// can be compared word for word with what was meant.
enum PlaceholderReadBack {

    static func words(_ line: String) -> [String]? {
        let s = Array(line.unicodeScalars)
        var words: [String] = []
        var word = String.UnicodeScalarView()
        var inWord = false
        var i = 0
        while i < s.count {
            let c = s[i]
            if c == " " {
                if inWord { words.append(String(word)); word = String.UnicodeScalarView(); inWord = false }
                i += 1
            } else if c == "'" || c == "\"" {
                guard let close = s[(i + 1)...].firstIndex(of: c) else { return nil }
                let content = s[(i + 1)..<close]
                if c == "\"", content.contains(where: { $0 == "$" || $0 == "`" || $0 == "\\" || $0 == "!" }) { return nil }
                word.append(contentsOf: content)
                inWord = true
                i = close + 1
            } else {
                return nil
            }
        }
        if inWord { words.append(String(word)) }
        return words
    }
}
