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

    /// Return never runs anything in the confirmation sheet. Cancel is the default button for every
    /// command, whatever its rating, and Run has to be clicked or reached and pressed on purpose.
    /// A key held down or repeating when the sheet opens therefore cancels and cannot run.
    public static let returnRunsAnything = false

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

/// Asking a person in the terminal. A pipe, a closed input or a file is never an answer, and
/// neither is anything typed or pasted before the question was on screen.
public enum CliConfirmation {
    public enum Outcome: Equatable {
        case proceed
        case refused(String)
    }

    public static let needsTerminal = "A confirmation is needed but the input is not a terminal. Run it in a terminal, or pass --yes to skip the prompt on purpose."
    public static let questionNotVisible = "A confirmation is needed but the question cannot be shown on a terminal. Nothing was run."
    public static let cannotClearInput = "Input that was waiting could not be cleared, so the answer cannot be trusted. Nothing was run."
    public static let question = "Type yes to continue: "

    /// Everything the prompt touches, so a test can stand in for the terminal calls and record their order.
    public struct Terminal {
        public var isTerminal: (Int32) -> Bool
        public var clearWaitingInput: (Int32) -> Bool
        public var write: (Int32, [UInt8]) -> Bool
        /// Waits until everything written has gone out to the terminal.
        public var drainOutput: (Int32) -> Bool
        public var readLine: (Int32) -> String?

        public static let system = Terminal(
            isTerminal: { isatty($0) == 1 },
            clearWaitingInput: { tcflush($0, TCIFLUSH) == 0 },
            write: { CliConfirmation.writeAll($0, $1) },
            drainOutput: { CliConfirmation.drain($0) },
            readLine: { CliConfirmation.readLine(from: $0) }
        )
    }

    /// Whether to run. A command that needs no question, or `yes`, does not ask, and nothing is cleared
    /// or written then. Otherwise both ends must be terminals; input that was waiting on this terminal
    /// is thrown away (a shared terminal's queued keystrokes go with it), `preface` and the question are
    /// written in full in one write, the output is drained, input is cleared a second time, and only then
    /// is one complete line read. A failure at any step refuses. Text pasted after the second clear can
    /// still be taken as the answer, and a write that succeeds does not show that anyone read it.
    public static func decide(needsQuestion: Bool, yes: Bool, inputFD: Int32 = STDIN_FILENO, outputFD: Int32 = STDERR_FILENO,
                              preface: String = "", terminal: Terminal = .system) -> Outcome {
        if !needsQuestion || yes { return .proceed }
        guard terminal.isTerminal(inputFD) else { return .refused(needsTerminal) }
        guard terminal.isTerminal(outputFD) else { return .refused(questionNotVisible) }
        guard terminal.clearWaitingInput(inputFD) else { return .refused(cannotClearInput) }
        // The text the person has to read and the question go out in one write, so nothing else can
        // land between them, and if it cannot be written in full nothing is read or run.
        guard terminal.write(outputFD, Array((preface + question).utf8)) else { return .refused(questionNotVisible) }
        // Wait until it has gone out, then throw away whatever arrived while it was being written, so
        // an answer typed or pasted before the question was fully on screen cannot answer it.
        guard terminal.drainOutput(outputFD) else { return .refused(questionNotVisible) }
        guard terminal.clearWaitingInput(inputFD) else { return .refused(cannotClearInput) }
        guard let answer = terminal.readLine(inputFD) else { return .refused("No answer was given. Cancelled.") }
        return answer.trimmingCharacters(in: .whitespaces).lowercased() == "yes" ? .proceed : .refused("Cancelled.")
    }

    /// Wait for the terminal to take everything written to it. Only an interruption is retried. This
    /// has no time limit: while the terminal's output is paused (Ctrl-S) it waits until the person
    /// resumes it (Ctrl-Q), and nothing has run in the meantime. Ctrl-C still cancels, because nothing
    /// here catches or ignores that signal.
    public static func drain(_ fd: Int32) -> Bool {
        while tcdrain(fd) != 0 {
            if errno != EINTR { return false }
        }
        return true
    }

    /// Write all of `bytes` straight to the descriptor, with no buffering; false if any part fails.
    public static func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if written < 0 {
                if errno == EINTR { continue }
                return false
            }
            if written == 0 { return false }
            offset += written
        }
        return true
    }

    /// One line from a descriptor: bytes up to a line feed. Nil at end of input before a line feed
    /// (a partial line is not an answer), on an interrupted or failed read, or on a line too long to be one.
    public static func readLine(from fd: Int32) -> String? {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while bytes.count < 4096 {
            let count = read(fd, &byte, 1)
            if count <= 0 { return nil }
            if byte == 10 { return String(decoding: bytes, as: UTF8.self) }
            if byte != 13 { bytes.append(byte) }
        }
        return nil
    }
}
