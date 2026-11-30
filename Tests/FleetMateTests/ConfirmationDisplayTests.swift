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

    func testReturnNeverRunsAnythingAndTheSheetSourceHasNoRunShortcut() throws {
        XCTAssertFalse(ConfirmationDisplay.returnRunsAnything)
        XCTAssertGreaterThan(ConfirmationDisplay.armDelay, 0.3)
        // The key handling is SwiftUI and cannot run here, so this reads the view's source: Cancel holds the
        // default action, and the Run button has no keyboard shortcut of any kind.
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FleetMateApp/Views/Manage/ConfirmationSheetContent.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let code = source.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        XCTAssertEqual(code.components(separatedBy: "keyboardShortcut").count - 1, 1, "exactly one keyboard shortcut in the sheet")
        XCTAssertTrue(code.contains("Button(\"Cancel\") { onCancel() }.keyboardShortcut(.defaultAction)"), "Cancel is the default button")
        XCTAssertFalse(code.contains("keyboardShortcut(.return"), "no Return shortcut")
        let runButton = try XCTUnwrap(code.range(of: "Button(\"Run on"))
        let afterRun = String(code[runButton.lowerBound...].prefix(500))
        XCTAssertFalse(afterRun.contains("keyboardShortcut"), "Run has no shortcut")
        XCTAssertTrue(code.contains("cancelFocused = true"), "focus starts on Cancel")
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

    /// A private pty standing in for the person's terminal, with the real prompt code on a background
    /// thread and a stand-in runner that counts how many times it was reached.
    private final class Session {
        let master: Int32
        let slave: Int32
        var events: [String] = []
        let lock = NSLock()
        var outcome: CliConfirmation.Outcome?
        var thread: Thread?
        let finished = DispatchSemaphore(value: 0)
        var runs = 0
        var threadID: pthread_t?

        init?() {
            var m: Int32 = 0, s: Int32 = 0
            guard openpty(&m, &s, nil, nil, nil) == 0 else { return nil }
            master = m; slave = s
        }

        func note(_ e: String) { lock.lock(); events.append(e); lock.unlock() }

        var clearCalls = 0

        /// A terminal built from the real calls, with each step recorded and, where a test asks, made to fail
        /// or to have text arrive while it runs.
        func terminal(failWrite: Bool = false, failClear: Bool = false, failDrain: Bool = false, failSecondClear: Bool = false,
                      typeDuringWrite: String? = nil, typeDuringDrain: String? = nil) -> CliConfirmation.Terminal {
            CliConfirmation.Terminal(
                isTerminal: { isatty($0) == 1 },
                clearWaitingInput: { fd in
                    self.note("clear"); self.clearCalls += 1
                    if self.clearCalls == 1 && failClear { return false }
                    if self.clearCalls == 2 && failSecondClear { return false }
                    return tcflush(fd, TCIFLUSH) == 0
                },
                write: { fd, bytes in
                    self.note("write")
                    if failWrite { return false }
                    let ok = CliConfirmation.writeAll(fd, bytes)
                    if let text = typeDuringWrite { self.put(text) }
                    return ok
                },
                drainOutput: { fd in
                    self.note("drain")
                    if let text = typeDuringDrain { self.put(text) }
                    return failDrain ? false : CliConfirmation.drain(fd)
                },
                readLine: { fd in self.note("read"); return CliConfirmation.readLine(from: fd) }
            )
        }

        func start(needsQuestion: Bool = true, yes: Bool = false, failWrite: Bool = false, failClear: Bool = false, failDrain: Bool = false,
                   failSecondClear: Bool = false, typeDuringWrite: String? = nil, typeDuringDrain: String? = nil) {
            let terminal = terminal(failWrite: failWrite, failClear: failClear, failDrain: failDrain, failSecondClear: failSecondClear,
                                    typeDuringWrite: typeDuringWrite, typeDuringDrain: typeDuringDrain)
            let t = Thread {
                self.lock.lock(); self.threadID = pthread_self(); self.lock.unlock()
                defer { self.deciderExited.signal() }
                let result = CliConfirmation.decide(needsQuestion: needsQuestion, yes: yes, inputFD: self.slave, outputFD: self.slave, terminal: terminal)
                if result == .proceed { self.runs += 1 }
                self.lock.lock(); self.outcome = result; self.lock.unlock()
                self.finished.signal()
            }
            thread = t
            lock.lock(); deciderStarted = true; lock.unlock()
            t.start()
        }

        /// Reads and discards what the program writes, so a real output wait can finish in a test that does not
        /// otherwise read the terminal. The reader owns its own copy of the descriptor, so a descriptor number that
        /// is reused later can never confuse it, and it always stops and closes that copy before the pty is closed.
        func readMasterInBackground() {
            let own = dup(master)
            guard own >= 0 else { return }
            let done = DispatchSemaphore(value: 0)
            lock.lock(); readerDone.append(done); lock.unlock()
            Session.readerStarted()
            Thread {
                var buffer = [UInt8](repeating: 0, count: 512)
                var pollFD = pollfd(fd: own, events: Int16(POLLIN | POLLHUP), revents: 0)
                while !self.readerShouldStop() {
                    if poll(&pollFD, 1, 50) > 0, pollFD.revents & Int16(POLLIN) != 0 {
                        if read(own, &buffer, buffer.count) <= 0 { break }
                    } else if pollFD.revents & Int16(POLLHUP) != 0 { break }
                }
                close(own)
                Session.readerStopped()
                done.signal()
            }.start()
        }

        private var stopFlag = false
        private func readerShouldStop() -> Bool { lock.lock(); defer { lock.unlock() }; return stopFlag }
        var readerDone: [DispatchSemaphore] = []
        var deciderExited = DispatchSemaphore(value: 0)
        var deciderStarted = false
        private var masterClosed = false
        private var slaveClosed = false

        nonisolated(unsafe) static var liveReaders = 0
        static let counter = NSLock()
        static func readerStarted() { counter.lock(); liveReaders += 1; counter.unlock() }
        static func readerStopped() { counter.lock(); liveReaders -= 1; counter.unlock() }

        /// Stops every reader and waits for it, then closes the master. Safe to call twice.
        func closeMaster() {
            lock.lock(); stopFlag = true; let readers = readerDone; lock.unlock()
            for done in readers { _ = done.wait(timeout: .now() + 3) }
            lock.lock(); let already = masterClosed; masterClosed = true; lock.unlock()
            if !already { close(master) }
        }

        func put(_ text: String) { _ = text.withCString { write(master, $0, strlen($0)) } }

        /// Reads what the program wrote to the terminal until the question is there; false on timeout.
        func waitForQuestion() -> Bool {
            var collected = Data()
            var buffer = [UInt8](repeating: 0, count: 512)
            let deadline = Date().addingTimeInterval(5)
            var pollFD = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            while Date() < deadline {
                if poll(&pollFD, 1, 100) > 0 {
                    let n = read(master, &buffer, buffer.count)
                    if n > 0 { collected.append(contentsOf: buffer[0..<n]) }
                    if String(decoding: collected, as: UTF8.self).contains(CliConfirmation.question) { return awaitRead() }
                    if n <= 0 { return false }
                }
            }
            return false
        }

        /// The question is on screen; now wait until the code has cleared input a second time and is reading, so an
        /// answer typed next is a real one and not one the second clear is meant to discard.
        func awaitRead() -> Bool {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                lock.lock(); let last = events.last; lock.unlock()
                if last == "read" { return true }
                usleep(10_000)
            }
            return false
        }

        func result(timeout: TimeInterval = 5) -> CliConfirmation.Outcome? {
            guard finished.wait(timeout: .now() + timeout) == .success else { return nil }
            lock.lock(); defer { lock.unlock() }
            return outcome
        }

        /// Always finishes: readers stop first, then the master closes (which ends any read still waiting on the
        /// terminal), then the code that was running is given time to return, then the slave closes. Safe to call twice.
        func finish() {
            closeMaster()
            lock.lock(); let started = deciderStarted; lock.unlock()
            if started { _ = deciderExited.wait(timeout: .now() + 3) }
            lock.lock(); let already = slaveClosed; slaveClosed = true; lock.unlock()
            if !already { close(slave) }
        }
    }

    func testTheQuestionIsOnScreenBeforeTheAnswerIsReadAndAnAnswerAfterItIsAccepted() throws {
        let session = try XCTUnwrap(Session())
        defer { session.finish() }
        session.start()
        XCTAssertTrue(session.waitForQuestion(), "the question reached the terminal")
        XCTAssertNil(session.outcome, "nothing was decided before an answer")
        session.put("yes\n")
        XCTAssertEqual(session.result(), .proceed)
        XCTAssertEqual(session.events, ["clear", "write", "drain", "clear", "read"], "clear, write, wait for the output, clear again, then read")
        XCTAssertEqual(session.runs, 1)
    }

    func testAnAnswerTypedBeforeTheQuestionNeverConfirmsIt() throws {
        let session = try XCTUnwrap(Session())
        defer { session.finish() }
        session.put("yes\n")
        session.start()
        XCTAssertTrue(session.waitForQuestion())
        XCTAssertNil(session.outcome, "the early yes was thrown away, so nothing was decided yet")
        session.put("no\n")
        XCTAssertEqual(session.result(), .refused("Cancelled."))
        XCTAssertEqual(session.runs, 0)
    }

    func testAPastedSecondLineCannotAnswerAQuestionThePersonCouldNotSee() throws {
        let session = try XCTUnwrap(Session())
        defer { session.finish() }
        session.put("yes\nyes\nyes\n")
        session.start()
        XCTAssertTrue(session.waitForQuestion())
        XCTAssertNil(session.outcome)
        session.put("\n")
        XCTAssertEqual(session.result(), .refused("Cancelled."))
        XCTAssertEqual(session.runs, 0)
    }

    func testPartialInputWithNoNewlineAndEndOfInputNeverConfirm() throws {
        let partial = try XCTUnwrap(Session())
        defer { partial.finish() }
        partial.start()
        XCTAssertTrue(partial.waitForQuestion())
        partial.put("yes")
        partial.closeMaster()
        XCTAssertEqual(partial.result(), .refused("No answer was given. Cancelled."), "yes with no line feed is not an answer")
        XCTAssertEqual(partial.runs, 0)

        let eof = try XCTUnwrap(Session())
        defer { eof.finish() }
        eof.start()
        XCTAssertTrue(eof.waitForQuestion())
        eof.closeMaster()
        XCTAssertEqual(eof.result(), .refused("No answer was given. Cancelled."))
        XCTAssertEqual(eof.runs, 0)
    }

    func testReadLineNeedsACompleteLineAndKeepsWhatFollows() {
        func line(_ text: String, closeAfter: Bool = true) -> String? {
            var fds: [Int32] = [0, 0]
            XCTAssertEqual(pipe(&fds), 0)
            _ = text.withCString { write(fds[1], $0, strlen($0)) }
            if closeAfter { close(fds[1]) }
            defer { close(fds[0]); if !closeAfter { close(fds[1]) } }
            return CliConfirmation.readLine(from: fds[0])
        }
        XCTAssertEqual(line("yes\n"), "yes")
        XCTAssertEqual(line("yes\r\n"), "yes")
        XCTAssertNil(line("yes"), "end of input before a line feed is not an answer")
        XCTAssertNil(line(""))
        XCTAssertNil(line(String(repeating: "y", count: 5000) + "\n"), "an absurdly long line is not an answer")
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        _ = "yes\nsecond\n".withCString { write(fds[1], $0, strlen($0)) }
        XCTAssertEqual(CliConfirmation.readLine(from: fds[0]), "yes")
        XCTAssertEqual(CliConfirmation.readLine(from: fds[0]), "second", "the first read takes only its own line")
        close(fds[0]); close(fds[1])
    }

    func testTheDetailsAndTheQuestionAreOneWriteBeforeAnyRead() throws {
        let session = try XCTUnwrap(Session())
        defer { session.finish() }
        var writes: [[UInt8]] = []
        let base = session.terminal()
        var terminal = base
        terminal.write = { fd, bytes in writes.append(bytes); return base.write(fd, bytes) }
        let t = Thread {
            defer { session.deciderExited.signal() }
            _ = CliConfirmation.decide(needsQuestion: true, yes: false, inputFD: session.slave, outputFD: session.slave, preface: "script: echo ok\nmachine: lab-01 10.0.0.1\n", terminal: terminal)
            session.finished.signal()
        }
        session.lock.lock(); session.deciderStarted = true; session.lock.unlock()
        t.start()
        XCTAssertTrue(session.waitForQuestion())
        XCTAssertEqual(writes.count, 1, "one write for the details and the question")
        XCTAssertEqual(String(decoding: writes[0], as: UTF8.self), "script: echo ok\nmachine: lab-01 10.0.0.1\n" + CliConfirmation.question)
        XCTAssertEqual(session.events, ["clear", "write", "drain", "clear", "read"])
        session.put("no\n")
        XCTAssertEqual(session.finished.wait(timeout: .now() + 5), .success, "the code returned after the answer")
    }

    private struct StopTheTest: Error {}

    func testOpeningAndClosingManySessionsLeavesNoReadersAndNoDescriptorsOpen() throws {
        func openDescriptors() throws -> Int { try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count }
        let before = try openDescriptors()
        let readersBefore = Session.liveReaders
        for round in 0..<60 {
            let session = try XCTUnwrap(Session())
            session.readMasterInBackground()
            session.readMasterInBackground()
            session.put("yes\n")
            session.start(failWrite: round % 3 == 0, failDrain: round % 3 == 1)
            _ = session.result()
            session.finish()
            session.finish()
        }
        // The same again where the test throws part way: the cleanup still runs and still finishes.
        func throwing() throws {
            let session = try XCTUnwrap(Session())
            defer { session.finish() }
            session.readMasterInBackground()
            session.start()
            XCTAssertTrue(session.waitForQuestion())
            throw StopTheTest()
        }
        for _ in 0..<20 { XCTAssertThrowsError(try throwing()) }
        XCTAssertEqual(Session.liveReaders, readersBefore, "no reader thread is left running")
        XCTAssertEqual(try openDescriptors(), before, "no descriptor is left open")
    }

    func testNothingIsClearedOrWrittenWhenNoQuestionIsNeeded() throws {
        let session = try XCTUnwrap(Session())
        defer { session.finish() }
        session.put("keep this for another program\n")
        let terminal = session.terminal()
        XCTAssertEqual(CliConfirmation.decide(needsQuestion: false, yes: false, inputFD: session.slave, outputFD: session.slave, terminal: terminal), .proceed)
        XCTAssertEqual(CliConfirmation.decide(needsQuestion: true, yes: true, inputFD: session.slave, outputFD: session.slave, terminal: terminal), .proceed)
        XCTAssertEqual(session.events, [], "waiting input is only cleared once a question is certain")
    }

    func testAnInterruptedReadNeverConfirms() throws {
        var action = sigaction()
        action.sa_flags = 0
        action.__sigaction_u.__sa_handler = { _ in }
        sigemptyset(&action.sa_mask)
        var previous = sigaction()
        XCTAssertEqual(sigaction(SIGUSR1, &action, &previous), 0)
        defer { sigaction(SIGUSR1, &previous, nil) }
        let session = try XCTUnwrap(Session())
        defer { session.finish() }
        session.start()
        XCTAssertTrue(session.waitForQuestion())
        session.lock.lock(); let id = session.threadID; session.lock.unlock()
        XCTAssertEqual(pthread_kill(try XCTUnwrap(id), SIGUSR1), 0)
        XCTAssertEqual(session.result(), .refused("No answer was given. Cancelled."))
        XCTAssertEqual(session.runs, 0)
    }

    func testAFailedWriteOrFailedClearStopsBeforeAnyAnswerIsRead() throws {
        let writeFails = try XCTUnwrap(Session())
        defer { writeFails.finish() }
        writeFails.put("yes\n")
        writeFails.start(failWrite: true)
        XCTAssertEqual(writeFails.result(), .refused(CliConfirmation.questionNotVisible))
        XCTAssertEqual(writeFails.events, ["clear", "write"], "no read after the question could not be written")
        XCTAssertEqual(writeFails.runs, 0)

        let clearFails = try XCTUnwrap(Session())
        defer { clearFails.finish() }
        clearFails.put("yes\n")
        clearFails.start(failClear: true)
        XCTAssertEqual(clearFails.result(), .refused(CliConfirmation.cannotClearInput))
        XCTAssertEqual(clearFails.events, ["clear"], "nothing is written or read after a failed clear")
        XCTAssertEqual(clearFails.runs, 0)
    }

    func testAnAnswerTypedWhileTheQuestionIsBeingWrittenOrDrainedNeverConfirmsIt() throws {
        for (label, duringWrite, duringDrain) in [("write", "yes\n", nil as String?), ("drain", nil as String?, "yes\n")] {
            let session = try XCTUnwrap(Session())
            defer { session.finish() }
            session.start(typeDuringWrite: duringWrite, typeDuringDrain: duringDrain)
            XCTAssertTrue(session.waitForQuestion(), label)
            XCTAssertNil(session.outcome, "the yes that arrived during the \(label) was thrown away, so nothing was decided yet")
            session.put("no\n")
            XCTAssertEqual(session.result(), .refused("Cancelled."), label)
            XCTAssertEqual(session.runs, 0, label)
            XCTAssertEqual(session.events, ["clear", "write", "drain", "clear", "read"], label)
        }
        let after = try XCTUnwrap(Session())
        defer { after.finish() }
        after.start(typeDuringWrite: "yes\n")
        XCTAssertTrue(after.waitForQuestion())
        after.put("yes\n")
        XCTAssertEqual(after.result(), .proceed, "an answer typed after the question is on screen still works")
        XCTAssertEqual(after.runs, 1)
    }

    func testEachStepFailingRefusesBeforeAnyAnswerIsRead() throws {
        let cases: [(String, (Session) -> Void, [String], CliConfirmation.Outcome)] = [
            ("first clear", { $0.start(failClear: true) }, ["clear"], .refused(CliConfirmation.cannotClearInput)),
            ("write", { $0.start(failWrite: true) }, ["clear", "write"], .refused(CliConfirmation.questionNotVisible)),
            ("drain", { $0.start(failDrain: true) }, ["clear", "write", "drain"], .refused(CliConfirmation.questionNotVisible)),
            ("second clear", { $0.start(failSecondClear: true) }, ["clear", "write", "drain", "clear"], .refused(CliConfirmation.cannotClearInput)),
        ]
        for (label, begin, events, expected) in cases {
            let session = try XCTUnwrap(Session())
            defer { session.finish() }
            session.put("yes\n")
            session.readMasterInBackground()
            begin(session)
            XCTAssertEqual(session.result(), expected, label)
            XCTAssertEqual(session.events, events, "\(label): nothing after the failed step, and no read")
            XCTAssertEqual(session.runs, 0, label)
        }
    }

    func testAPipeARedirectedInputOrAnOutputThatIsNotATerminalNeverConfirm() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        _ = "yes\nyes\n".withCString { write(fds[1], $0, 8) }
        XCTAssertEqual(CliConfirmation.decide(needsQuestion: true, yes: false, inputFD: fds[0]), .refused(CliConfirmation.needsTerminal), "a pipe")
        close(fds[0]); close(fds[1])
        XCTAssertEqual(CliConfirmation.decide(needsQuestion: true, yes: false, inputFD: fds[0]), .refused(CliConfirmation.needsTerminal), "a closed input")
        XCTAssertEqual(CliConfirmation.decide(needsQuestion: true, yes: false, inputFD: -1), .refused(CliConfirmation.needsTerminal))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("answer-" + UUID().uuidString)
        try "yes\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let fd = open(file.path, O_RDONLY)
        defer { close(fd) }
        XCTAssertEqual(CliConfirmation.decide(needsQuestion: true, yes: false, inputFD: fd), .refused(CliConfirmation.needsTerminal), "a file")

        let session = try XCTUnwrap(Session())
        defer { session.finish() }
        var out: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&out), 0)
        defer { close(out[0]); close(out[1]) }
        // A stand-in reader that fails the test, so a missing guard fails here instead of waiting on a terminal.
        var wasRead = false
        var stand = CliConfirmation.Terminal.system
        stand.readLine = { _ in wasRead = true; return nil }
        stand.drainOutput = { _ in true }
        XCTAssertEqual(CliConfirmation.decide(needsQuestion: true, yes: false, inputFD: session.slave, outputFD: out[1], terminal: stand), .refused(CliConfirmation.questionNotVisible), "a terminal in with output redirected away")
        XCTAssertFalse(wasRead, "nothing was read")
    }

    func testYesSkipsOnlyTheQuestionAndASafeCommandAsksNothing() throws {
        let session = try XCTUnwrap(Session())
        defer { session.finish() }
        session.start(needsQuestion: true, yes: true)
        XCTAssertEqual(session.result(), .proceed)
        XCTAssertEqual(session.events, [], "nothing is cleared, written or read")
        XCTAssertEqual(CliConfirmation.decide(needsQuestion: false, yes: false, inputFD: -1), .proceed)
        XCTAssertNotNil(RunText.refusal(for: "echo <PASSWORD>"), "a refusal does not depend on the question")
    }
}
