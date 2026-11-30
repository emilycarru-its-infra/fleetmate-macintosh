import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#endif
@testable import FleetMateCore

/// The confirmation's text rules, colours, default button and the terminal prompt. None needs a window.
final class ConfirmationDisplayTests: XCTestCase {

    // MARK: - Lines and spaces

    func testSpacesThatCouldHideTextAreMarked() {
        let mark = ConfirmationDisplay.spaceMark
        XCTAssertEqual(ConfirmationDisplay.line("a b"), "a b", "a single space between words is shown as it is")
        XCTAssertEqual(ConfirmationDisplay.line("  lead"), "\(mark)\(mark)lead")
        XCTAssertEqual(ConfirmationDisplay.line("trail   "), "trail\(mark)\(mark)\(mark)")
        XCTAssertEqual(ConfirmationDisplay.line("a  b"), "a\(mark)\(mark)b")
        XCTAssertEqual(ConfirmationDisplay.line(" "), mark)
        XCTAssertEqual(ConfirmationDisplay.line(""), "")
        XCTAssertEqual(ConfirmationDisplay.line("a\tb"), "a\\u{9}b", "a tab is an escape")
        let padded = "echo ok" + String(repeating: " ", count: 300) + "; touch /tmp/x"
        let shown = ConfirmationDisplay.line(padded)
        XCTAssertFalse(shown.contains("  "), "no run of plain spaces can push text out of sight")
        XCTAssertEqual(shown.components(separatedBy: mark).count - 1, 300)
    }

    func testTheMarkCannotBeTypedAndNothingBesidesAsciiSurvives() {
        let typedMark = ConfirmationDisplay.line("a" + ConfirmationDisplay.spaceMark + "b")
        XCTAssertEqual(typedMark, "a\\u{2423}b", "a typed mark is escaped, so only a marked space shows the mark")
        for line in ConfirmationDisplay.lines("x\u{202E}y\u{200B}z \u{E9}\n  \u{1F600}  \r") {
            XCTAssertTrue(line.unicodeScalars.allSatisfy { ($0.value >= 0x20 && $0.value <= 0x7E) || $0 == "\u{2423}" }, line)
        }
        XCTAssertNotEqual(ConfirmationDisplay.line("a b"), ConfirmationDisplay.line("a  b"), "different spacing never looks the same")
        XCTAssertNotEqual(ConfirmationDisplay.line("a\\u{9}b"), ConfirmationDisplay.line("a\tb"), "typed backslash text differs from a real tab")
    }

    func testLinesSplitOnLineFeedsAndKeepCarriageReturnsVisible() {
        XCTAssertEqual(ConfirmationDisplay.lines("one\ntwo\n").count, 3)
        XCTAssertEqual(ConfirmationDisplay.lines("one\r\ntwo"), ["one\\u{D}", "two"], "CRLF is two scalars on one line and the carriage return shows")
        XCTAssertEqual(ConfirmationDisplay.lines("").count, 1)
        let run = ConfirmedRun(typed: "a\r\nb", label: "x", trust: .caution, recordHistory: false, targets: [])
        XCTAssertEqual(run.scriptHeading, "The script: 2 lines, 4 characters, shown with escapes")
        let emoji = ConfirmedRun(typed: "\u{1F468}\u{200D}\u{1F469}", label: "x", trust: .caution, recordHistory: false, targets: [])
        XCTAssertTrue(emoji.scriptHeading.contains("3 characters"), "characters are counted by scalar")
    }

    func testSpokenTextNamesTheMarks() {
        let text = "a" + PlaceholderCommand.hiddenMark + "b" + ConfirmationDisplay.spaceMark + "c \u{27E8}NAME\u{27E9}"
        let spoken = ConfirmationDisplay.spoken(text)
        XCTAssertTrue(spoken.contains("hidden value"))
        XCTAssertTrue(spoken.contains("space"))
        XCTAssertTrue(spoken.contains("unfilled"))
        XCTAssertFalse(spoken.contains(PlaceholderCommand.hiddenMark))
    }

    func testAnUnfilledPlaceholderNeverLooksLikeATypedOne() throws {
        let found = try XCTUnwrap(PlaceholderTemplate.detect(label: "t", command: "/tool/x <NAME>"))
        let rule = PlaceholderValueRule.plainText(isPublic: true)
        let policy = PlaceholderPolicy(rules: [PlaceholderCommandRule(command: "/tool/x", shapes: [[.value(rule)]])])
        guard case .success(let unfilled) = found.preview([:], policy: policy), case .success(let typed) = found.preview(["<NAME>": "<NAME>"], policy: policy) else {
            return XCTFail("no preview")
        }
        XCTAssertTrue(unfilled.text.contains("\u{27E8}NAME\u{27E9}"))
        XCTAssertTrue(typed.text.contains("<NAME>") && !typed.text.contains("\u{27E8}"))
        XCTAssertNotEqual(unfilled.text, typed.text)
    }

    // MARK: - The package steps

    func testThePackageSheetDescribesTheRealStepsAndMakesNoPromise() {
        let run = ConfirmedRun(package: "/Users/example/Downloads/a b.pkg", name: "a b.pkg", label: "Install a b.pkg", trust: .destructive, targets: [])
        let text = run.scriptDisplayLines.joined(separator: "\n")
        XCTAssertTrue(text.contains("scp") && text.contains("read again for each machine"))
        XCTAssertTrue(text.contains("sudo /usr/sbin/installer -pkg"))
        XCTAssertTrue(text.contains("not checked after copying"))
        XCTAssertTrue(text.contains("temporary folder chosen when it runs"), "the remote path is not claimed to be known")
        XCTAssertFalse(text.lowercased().contains("sha"), "no hash is shown or invented")
        XCTAssertEqual(run.scriptHeading, "What will happen, step by step")
        XCTAssertFalse(run.scriptHeading.contains("Exactly"))
    }

    // MARK: - Return, Escape and a held key

    func testOnlySafeCommandsRunOnReturn() {
        XCTAssertTrue(ConfirmationDisplay.returnRuns(trust: .safe))
        XCTAssertFalse(ConfirmationDisplay.returnRuns(trust: .caution))
        XCTAssertFalse(ConfirmationDisplay.returnRuns(trust: .destructive))
        let unrated = ManageCommand(label: "x", command: "hostname")
        XCTAssertEqual(unrated.effectiveTrust, .caution)
        XCTAssertFalse(ConfirmationDisplay.returnRuns(trust: unrated.effectiveTrust), "an unrated command makes Cancel the default")
        XCTAssertGreaterThan(ConfirmationDisplay.armDelay, 0.3, "a held key cannot press Run when the sheet opens")
    }

    // MARK: - Colours

    func testWarningAndFailureTextMeetFourPointFiveToOne() {
        for palette in [ConfirmationDisplay.warning, ConfirmationDisplay.failure] {
            for background in ConfirmationDisplay.lightBackgrounds {
                XCTAssertGreaterThanOrEqual(ConfirmationDisplay.contrast(palette.lightText, background), 4.5, "light \(palette.lightText) on \(background)")
                XCTAssertGreaterThanOrEqual(ConfirmationDisplay.contrast(palette.lightIncreasedText, background), 7, "increased contrast")
            }
            for background in ConfirmationDisplay.darkBackgrounds {
                XCTAssertGreaterThanOrEqual(ConfirmationDisplay.contrast(palette.darkText, background), 4.5, "dark \(palette.darkText) on \(background)")
                XCTAssertGreaterThanOrEqual(ConfirmationDisplay.contrast(palette.darkIncreasedText, background), 7, "increased contrast")
            }
        }
        XCTAssertEqual(ConfirmationDisplay.contrast("000000", "FFFFFF"), 21, accuracy: 0.01)
    }

    // MARK: - The terminal prompt

    private func pty() -> (master: Int32, slave: Int32)? {
        var master: Int32 = 0, slave: Int32 = 0
        return openpty(&master, &slave, nil, nil, nil) == 0 ? (master, slave) : nil
    }

    func testAnAnswerFromARealTerminalIsAccepted() throws {
        let (master, slave) = try XCTUnwrap(pty())
        defer { close(master); close(slave) }
        XCTAssertEqual(isatty(slave), 1)
        _ = "yes\n".withCString { write(master, $0, 4) }
        var asked = false
        XCTAssertEqual(CliConfirmation.decide(trust: .caution, yes: false, inputFD: slave, prompt: { asked = true }), .proceed)
        XCTAssertTrue(asked)
        _ = "no\n".withCString { write(master, $0, 3) }
        XCTAssertEqual(CliConfirmation.decide(trust: .destructive, yes: false, inputFD: slave, prompt: {}), .refused("Cancelled."))
        _ = "\n".withCString { write(master, $0, 1) }
        XCTAssertEqual(CliConfirmation.decide(trust: .destructive, yes: false, inputFD: slave, prompt: {}), .refused("Cancelled."))
    }

    func testAPipeOrAClosedInputIsNeverAnAnswer() {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        _ = "yes\nyes\n".withCString { write(fds[1], $0, 8) }
        var asked = false
        let piped = CliConfirmation.decide(trust: .caution, yes: false, inputFD: fds[0], prompt: { asked = true })
        XCTAssertEqual(piped, .refused(CliConfirmation.needsTerminal))
        XCTAssertFalse(asked, "nothing is asked of a pipe")
        close(fds[0]); close(fds[1])
        XCTAssertEqual(CliConfirmation.decide(trust: .caution, yes: false, inputFD: fds[0], prompt: {}), .refused(CliConfirmation.needsTerminal), "a closed input")
        XCTAssertEqual(CliConfirmation.decide(trust: .caution, yes: false, inputFD: -1, prompt: {}), .refused(CliConfirmation.needsTerminal))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("answer-" + UUID().uuidString)
        try? "yes\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let fd = open(file.path, O_RDONLY)
        defer { close(fd) }
        XCTAssertEqual(CliConfirmation.decide(trust: .caution, yes: false, inputFD: fd, prompt: {}), .refused(CliConfirmation.needsTerminal), "a file is not a terminal")
    }

    func testEndOfInputOnATerminalCancels() throws {
        let (master, slave) = try XCTUnwrap(pty())
        close(master)
        defer { close(slave) }
        XCTAssertEqual(CliConfirmation.decide(trust: .destructive, yes: false, inputFD: slave, prompt: {}).isProceed, false)
    }

    func testSafeCommandsAndYesDoNotAsk() {
        var asked = false
        XCTAssertEqual(CliConfirmation.decide(trust: .safe, yes: false, inputFD: -1, prompt: { asked = true }), .proceed)
        XCTAssertEqual(CliConfirmation.decide(trust: .destructive, yes: true, inputFD: -1, prompt: { asked = true }), .proceed)
        XCTAssertFalse(asked)
        // --yes skips only the question: the unfilled-placeholder and hidden-mark refusals are checked separately.
        XCTAssertNotNil(RunText.refusal(for: "echo <PASSWORD>"))
    }
}

private extension CliConfirmation.Outcome {
    var isProceed: Bool { if case .proceed = self { return true } else { return false } }
}
