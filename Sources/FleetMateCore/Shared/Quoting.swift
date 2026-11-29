import Foundation

/// Quoting and guard helpers for text placed into commands, queries, scripts and
/// markup. They work on unicode scalars, so every quote and separator counts.
public enum Quoting {
    /// `value` with each `target` scalar replaced by `replacement`.
    public static func replacing(_ target: Unicode.Scalar, in value: String, with replacement: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            if scalar == target {
                out.append(contentsOf: replacement.unicodeScalars)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// `value` with a backslash put before each scalar in `special`.
    public static func backslashing(_ special: Set<Unicode.Scalar>, in value: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            if special.contains(scalar) { out.append("\\") }
            out.append(scalar)
        }
        return String(out)
    }

    /// `value` without any scalar in `removed`.
    public static func removing(_ removed: Set<Unicode.Scalar>, from value: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in value.unicodeScalars where !removed.contains(scalar) { out.append(scalar) }
        return String(out)
    }

    /// The text that goes between single quotes in a shell command: each
    /// apostrophe closes the quote, adds an escaped one and reopens it.
    public static func shellSingleQuoteContents(_ value: String) -> String {
        replacing("'", in: value, with: "'\\''")
    }

    /// One shell word that expands to exactly `value`, quotes included.
    public static func shellSingleQuoted(_ value: String) -> String {
        "'" + shellSingleQuoteContents(value) + "'"
    }

    /// A single-quoted string literal in OData, WIQL or SQL: every apostrophe
    /// is doubled. Quotes are not added.
    public static func doublingApostrophes(_ value: String) -> String {
        replacing("'", in: value, with: "''")
    }

    /// The text that goes between double quotes in AppleScript.
    public static func appleScriptContents(_ value: String) -> String {
        backslashing(["\\", "\""], in: value)
    }

    /// A JavaScript string literal for `value`, double quotes included, safe to
    /// place anywhere an expression can go.
    public static func javaScriptString(_ value: String) -> String {
        var out = String.UnicodeScalarView()
        out.append("\"")
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"", "\\", "'":
                out.append("\\")
                out.append(scalar)
            case "\n": out.append(contentsOf: "\\n".unicodeScalars)
            case "\r": out.append(contentsOf: "\\r".unicodeScalars)
            case "\t": out.append(contentsOf: "\\t".unicodeScalars)
            case "<", ">", "&", "\u{2028}", "\u{2029}", "\u{0}"..."\u{1F}", "\u{7F}":
                out.append(contentsOf: String(format: "\\u%04X", scalar.value).unicodeScalars)
            default:
                out.append(scalar)
            }
        }
        out.append("\"")
        return String(out)
    }

    /// Text for HTML content or a quoted attribute value.
    public static func htmlEscaped(_ value: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            switch scalar {
            case "&": out.append(contentsOf: "&amp;".unicodeScalars)
            case "<": out.append(contentsOf: "&lt;".unicodeScalars)
            case ">": out.append(contentsOf: "&gt;".unicodeScalars)
            case "\"": out.append(contentsOf: "&quot;".unicodeScalars)
            case "'": out.append(contentsOf: "&#39;".unicodeScalars)
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    /// `value` without combining marks, enclosing marks and format scalars
    /// (variation selectors, joiners, soft hyphens). Use it only to reject text:
    /// a pattern that must not appear is searched for in this copy as well as the
    /// original. Anything the text must have is checked on the original.
    public static func strippingMarks(_ value: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .spacingMark, .enclosingMark, .format: continue
            default: out.append(scalar)
            }
        }
        return String(out)
    }

    /// Whether `value` starts with `prefix`, compared by scalar.
    public static func hasPrefix(_ value: String, _ prefix: String) -> Bool {
        value.unicodeScalars.starts(with: prefix.unicodeScalars)
    }

    /// Whether `value` contains `needle`, compared by scalar.
    public static func contains(_ value: String, _ needle: String) -> Bool {
        let haystack = Array(value.unicodeScalars)
        let wanted = Array(needle.unicodeScalars)
        if wanted.isEmpty { return true }
        guard haystack.count >= wanted.count else { return false }
        for start in 0...(haystack.count - wanted.count) where haystack[start..<(start + wanted.count)].elementsEqual(wanted) {
            return true
        }
        return false
    }

    /// Splits on `separator` by scalar, so a separator followed by a combining
    /// mark still separates.
    public static func segments(_ value: String, separatedBy separator: Unicode.Scalar) -> [String] {
        value.unicodeScalars.split(separator: separator, omittingEmptySubsequences: true).map { String(String.UnicodeScalarView($0)) }
    }
}
