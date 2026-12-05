import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// How the confirmation shows text and which button Return presses. Everything here is pure,
/// so it is tested without any window.
public enum ConfirmationDisplay {
    /// What stands for a space that could hide text. A typed space is never this scalar once
    /// escaped, so a mark can only come from here.
    public static let spaceMark = "\u{2423}"

    /// One line as shown: every backslash, quote and non-ASCII scalar is written as an escape,
    /// and a space at the start or end of the line, or in a run of two or more, is written as
    /// the space mark. Tabs are escapes already.
    public static func line(_ text: String) -> String {
        let escaped = Array(PlaceholderCommand.escaped(text))
        var marked = escaped
        var index = 0
        while index < escaped.count {
            guard escaped[index] == " " else { index += 1; continue }
            var end = index
            while end < escaped.count, escaped[end] == " " { end += 1 }
            let edge = index == 0 || end == escaped.count
            if edge || end - index >= 2 {
                for position in index..<end { marked[position] = Character(spaceMark) }
            }
            index = end
        }
        return String(marked)
    }

    /// Every line of a script, split on line feeds by scalar, so a carriage return stays visible
    /// as an escape at the end of its line.
    public static func lines(_ script: String) -> [String] {
        var out: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in script.unicodeScalars {
            if scalar == "\n" { out.append(line(String(current))); current = String.UnicodeScalarView() } else { current.append(scalar) }
        }
        out.append(line(String(current)))
        return out
    }

    /// The same text for VoiceOver: the marks are spoken as words.
    public static func spoken(_ text: String) -> String {
        text.replacingOccurrences(of: PlaceholderCommand.hiddenMark, with: " hidden value ")
            .replacingOccurrences(of: spaceMark, with: " space ")
            .replacingOccurrences(of: "\u{27E8}", with: " unfilled ")
            .replacingOccurrences(of: "\u{27E9}", with: " ")
    }

    /// Whether Return runs the command. Only a command rated safe runs on Return; anything
    /// else, including an unrecognised rating (which counts as caution), makes Cancel the
    /// default and the person must choose Run.
    public static func returnRuns(trust: CommandTrustLevel) -> Bool { trust == .safe }

    /// How long a sheet ignores Run after it appears, so a key already held down cannot run anything.
    public static let armDelay: TimeInterval = 0.6

    // MARK: - Colours

    /// Text colours for warnings and failures, as hex, with the backgrounds they are checked against.
    public struct Palette {
        public let lightText: String
        public let darkText: String
        public let lightIncreasedText: String
        public let darkIncreasedText: String
    }

    public static let warning = Palette(lightText: "8A4B00", darkText: "FFB74D", lightIncreasedText: "5C3100", darkIncreasedText: "FFD08A")
    public static let failure = Palette(lightText: "B00020", darkText: "FF8A80", lightIncreasedText: "7A0016", darkIncreasedText: "FFB4AB")
    /// The backgrounds a sheet can have, light and dark, and the lightest and darkest of each.
    public static let lightBackgrounds = ["FFFFFF", "ECECEC"]
    public static let darkBackgrounds = ["1E1E1E", "323232"]

    /// WCAG contrast ratio of two colours given as six hex digits.
    public static func contrast(_ a: String, _ b: String) -> Double {
        func luminance(_ hex: String) -> Double {
            let value = UInt32(hex, radix: 16) ?? 0
            func channel(_ shift: UInt32) -> Double {
                let c = Double((value >> shift) & 0xFF) / 255
                return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
}

/// Asking a person in the terminal. A pipe, a closed input or a file is never an answer.
public enum CliConfirmation {
    public enum Outcome: Equatable {
        case proceed
        case refused(String)
    }

    public static let needsTerminal = "A confirmation is needed but the input is not a terminal. Run it in a terminal, or pass --yes to skip the prompt on purpose."

    /// Whether to run. A command rated safe, or `yes`, does not ask. Anything else asks on
    /// `inputFD`, which must be a terminal; the answer must be the word yes.
    public static func decide(trust: CommandTrustLevel, yes: Bool, inputFD: Int32 = STDIN_FILENO, prompt: () -> Void) -> Outcome {
        if trust == .safe || yes { return .proceed }
        guard isatty(inputFD) == 1 else { return .refused(needsTerminal) }
        prompt()
        guard let answer = readLine(from: inputFD) else { return .refused("No answer was given. Cancelled.") }
        return answer.trimmingCharacters(in: .whitespaces).lowercased() == "yes" ? .proceed : .refused("Cancelled.")
    }

    /// One line from a descriptor, up to a line feed; nil at end of input or on an error.
    static func readLine(from fd: Int32) -> String? {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while true {
            let count = read(fd, &byte, 1)
            if count < 0 { return nil }
            if count == 0 { return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self) }
            if byte == 10 { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(byte)
        }
    }
}
