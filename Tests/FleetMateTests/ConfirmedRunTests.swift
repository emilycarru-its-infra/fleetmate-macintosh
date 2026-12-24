import Foundation
import XCTest
@testable import FleetMateCore

/// What was confirmed is what runs: the text, the label, the trust level and the machines
/// with their addresses are saved once, shown from the saved value, and checked again at the
/// last moment against the same saved list.
final class ConfirmedRunTests: XCTestCase {

    private func target(_ serial: String, name: String? = nil, address: String, user: String = "admin", port: Int = 22) -> ConfirmedTarget {
        ConfirmedTarget(computer: RosterComputer(serial: serial, hostname: name ?? "host-\(serial)"), address: address, user: user, port: port)
    }

    private func typed(_ text: String = "hostname", trust: CommandTrustLevel = .caution, label: String = "x", targets: [ConfirmedTarget]) -> ConfirmedRun {
        ConfirmedRun(typed: text, label: label, trust: trust, recordHistory: true, targets: targets)
    }

    private var one: ConfirmedTarget { target("S1", address: "10.0.0.1") }
    private var two: ConfirmedTarget { target("S2", address: "10.0.0.2") }

    // MARK: - Deciding

    func testRunDecisionForEveryTrustLevel() {
        let a = TargetSnapshot(targets: [one, two], unresolved: [])
        let b = TargetSnapshot(targets: [one], unresolved: [])
        for trust in [CommandTrustLevel.safe, .caution, .destructive] {
            XCTAssertEqual(RunDecision.decide(trust: trust, filled: true, seen: a, current: a), .confirm, "a filled template always asks (\(trust))")
            XCTAssertEqual(RunDecision.decide(trust: trust, filled: true, seen: nil, current: a), .confirm)
            XCTAssertEqual(RunDecision.decide(trust: trust, filled: true, seen: a, current: b), .reconfirm)
            XCTAssertEqual(RunDecision.decide(trust: trust, filled: false, alwaysConfirm: true, seen: nil, current: a), .confirm, "a history rerun always asks")
            XCTAssertEqual(RunDecision.decide(trust: trust, filled: false, seen: a, current: b), .reconfirm)
        }
        XCTAssertEqual(RunDecision.decide(trust: .safe, filled: false, seen: nil, current: a), .runNow)
        XCTAssertEqual(RunDecision.decide(trust: .caution, filled: false, seen: a, current: a), .confirm)
        XCTAssertEqual(RunDecision.decide(trust: .destructive, filled: false, seen: nil, current: b), .confirm)
    }

    // MARK: - Attempts

    func testRunAttemptsAreSeparateAndTheMessagesMatch() {
        let now = TargetSnapshot(targets: [one, two], unresolved: [])
        XCTAssertEqual(typed(targets: [one, two]).attempt(isRunning: false, current: now), .ready)
        XCTAssertEqual(typed(targets: [one, two]).attempt(isRunning: true, current: now), .alreadyRunning)
        XCTAssertEqual(typed(targets: [one]).attempt(isRunning: false, current: now), .machinesChanged)
        XCTAssertEqual(typed(targets: [one]).attempt(isRunning: true, current: now), .alreadyRunning)
        for text in ["echo <PASSWORD>", "tool --user <USERNAME>", "echo \(PlaceholderCommand.hiddenMark)"] {
            let attempt = typed(text, targets: [one, two]).attempt(isRunning: false, current: now)
            guard case .refused(let reason) = attempt else { return XCTFail("\(text) was not refused") }
            XCTAssertEqual(attempt.message, reason)
            XCTAssertEqual(typed(text, targets: [one, two]).attempt(isRunning: true, current: now), attempt, "a refusal is reported first")
        }
        XCTAssertNil(RunAttempt.ready.message)
        XCTAssertNotEqual(RunAttempt.alreadyRunning.message, RunAttempt.machinesChanged.message)
    }

    func testSavedHistoryEntriesAreCheckedBeforeTheyCanRerun() {
        let entries = ["echo <PASSWORD>", "sudo thing --pass <SECRET_THING>", "echo \(PlaceholderCommand.hiddenMark)", "/usr/bin/true '\(PlaceholderCommand.hiddenMark)'"]
        for command in entries { XCTAssertNotNil(RunText.refusal(for: command), command) }
        for command in ["hostname", "defaults read com.apple.dock", "cat <in.txt >out.txt", "echo <lower> text", "", "   ", "\u{0}weird\u{1F600}"] {
            XCTAssertNil(RunText.refusal(for: command), command)
        }
    }

    // MARK: - Machines and addresses

    func testAnAddressChangeForTheSameIdMeansAskAgain() {
        let confirmed = typed(targets: [one, two])
        let moved = target("S2", address: "10.0.0.99")
        XCTAssertEqual(confirmed.attempt(isRunning: false, current: TargetSnapshot(targets: [one, moved], unresolved: [])), .machinesChanged)
        let swapped = [target("S1", address: "10.0.0.2"), target("S2", address: "10.0.0.1")]
        XCTAssertEqual(confirmed.attempt(isRunning: false, current: TargetSnapshot(targets: swapped, unresolved: [])), .machinesChanged)
        XCTAssertEqual(confirmed.attempt(isRunning: false, current: TargetSnapshot(targets: [one], unresolved: [])), .machinesChanged, "a removed machine")
        let added = target("S3", address: "10.0.0.3")
        XCTAssertEqual(confirmed.attempt(isRunning: false, current: TargetSnapshot(targets: [one, two, added], unresolved: [])), .machinesChanged, "an added machine")
        XCTAssertEqual(confirmed.attempt(isRunning: false, current: TargetSnapshot(targets: [target("S1", address: "10.0.0.1", user: "other"), two], unresolved: [])), .machinesChanged, "a changed user")
        XCTAssertEqual(confirmed.attempt(isRunning: false, current: TargetSnapshot(targets: [target("S1", address: "10.0.0.1", port: 2222), two], unresolved: [])), .machinesChanged, "a changed port")
        XCTAssertEqual(confirmed.attempt(isRunning: false, current: TargetSnapshot(targets: [target("S1", name: "renamed", address: "10.0.0.1"), two], unresolved: [])), .machinesChanged, "a changed name")
        XCTAssertEqual(confirmed.attempt(isRunning: false, current: TargetSnapshot(targets: [two, one], unresolved: [])), .ready, "order does not matter")
    }

    func testUnknownOrDuplicatedAddressesRefuseTheWholeRun() {
        let confirmed = typed(targets: [one, two])
        let unknown = TargetSnapshot(targets: [one], unresolved: ["host-S2"])
        guard case .refused(let reason) = confirmed.attempt(isRunning: false, current: unknown) else { return XCTFail("not refused") }
        XCTAssertTrue(reason.contains("host-S2"))
        let sameAddress = TargetSnapshot(targets: [one, target("S2", address: "10.0.0.1")], unresolved: [])
        XCTAssertNotNil(sameAddress.problem)
        XCTAssertEqual(typed(targets: sameAddress.targets).attempt(isRunning: false, current: sameAddress), .refused(sameAddress.problem ?? ""))
        let sameId = TargetSnapshot(targets: [one, target("S1", name: "other", address: "10.0.0.5")], unresolved: [])
        XCTAssertNotNil(sameId.problem)
        XCTAssertNotNil(TargetSnapshot(targets: [], unresolved: []).problem)
        XCTAssertNil(TargetSnapshot(targets: [one, two], unresolved: []).problem)
    }

    func testTheSavedListIsWhatTheRunnerIsGiven() async {
        // A stand-in executor records what FleetMate's runner passes down. This shows the saved list
        // is used as saved; it says nothing about where ssh then connects.
        let executor = FakeExecutor(replies: ["10.0.0.1": FakeExecutor.ok("a"), "10.0.0.2": FakeExecutor.ok("b"), "10.0.0.99": FakeExecutor.ok("c")])
        let confirmed = typed(targets: [one, two])
        let runner = CommandRunner(executor: executor, concurrency: 2, username: "admin", timeout: 5)
        let log = EventLog()
        await runner.run(script: confirmed.script, on: confirmed.targets.map(\.runnerTarget)) { log.append($0) }
        XCTAssertEqual(Set(executor.addresses), ["10.0.0.1", "10.0.0.2"])
        XCTAssertEqual(executor.addresses.count, 2)
        XCTAssertEqual(executor.users.compactMap { $0 }, ["admin", "admin"])
        XCTAssertFalse(executor.addresses.contains("10.0.0.99"), "an address that was not saved is never passed")
    }

    func testThePackageCopyAndInstallUseTheSavedList() async throws {
        let executor = FakeExecutor(replies: ["10.0.0.1": FakeExecutor.ok("ok"), "10.0.0.2": FakeExecutor.ok("ok")])
        let confirmed = ConfirmedRun(package: "/tmp/example.pkg", name: "example.pkg", label: "Install example.pkg", trust: .destructive, targets: [one, two])
        let runner = CommandRunner(executor: executor, concurrency: 1, username: "admin", timeout: 5)
        guard case .package(let path, _) = confirmed.payload else { return XCTFail("not a package") }
        let log = EventLog()
        await runner.installPackage(localPath: path, on: confirmed.targets.map(\.runnerTarget)) { log.append($0) }
        XCTAssertEqual(Set(executor.copies.map(\.0)), ["10.0.0.1", "10.0.0.2"], "the copy goes to the saved addresses")
        XCTAssertEqual(Set(executor.addresses), ["10.0.0.1", "10.0.0.2"], "so does the install")
    }

    func testSshArgumentsUseTheSavedAddressUserAndPort() {
        let service = SecureShellService(config: SecureShellConfig(port: 2222), reportMate: nil)
        let args = service.streamingArguments(address: "10.0.0.1", username: "admin")
        XCTAssertEqual(args.last, "admin@10.0.0.1")
        let portIndex = args.firstIndex(of: "-p")
        XCTAssertEqual(portIndex.map { args[$0 + 1] }, "2222")
        XCTAssertFalse(args.contains("10.0.0.99"))
    }

    func testNothingQueuesOrRetries() {
        // A second run is refused while one is running; there is no queue and no retry that could
        // read the machines again.
        let now = TargetSnapshot(targets: [one, two], unresolved: [])
        XCTAssertEqual(typed(targets: [one, two]).attempt(isRunning: true, current: now), .alreadyRunning)
        XCTAssertEqual(typed(targets: [one, two]).attempt(isRunning: true, current: TargetSnapshot(targets: [one], unresolved: [])), .alreadyRunning)
    }

    // MARK: - What the confirmation shows

    func testTheConfirmationShowsTheScriptEscapedAndTheLabelAsSecondary() {
        let script = "line one\n\tindented \u{202E}evil\n\u{200B}hidden \\ back \"q\"\n\n"
        let confirmed = typed(script, label: "Harmless\nWarning: nothing runs \u{202E}", targets: [one])
        let lines = confirmed.scriptDisplayLines
        XCTAssertEqual(lines.count, 5, "every line break stays visible as a separate line")
        XCTAssertEqual(lines[0], "line one")
        XCTAssertTrue(lines[1].contains("\\u{9}") && lines[1].contains("\\u{202E}"))
        XCTAssertTrue(lines[2].contains("\\u{200B}") && lines[2].contains("\\\\ back") && lines[2].contains("\\\"q\\\""))
        XCTAssertEqual(lines[3], "")
        for line in lines { XCTAssertTrue(line.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }, line) }
        XCTAssertFalse(confirmed.labelDisplay.contains("\n"))
        XCTAssertTrue(confirmed.labelDisplay.contains("\\u{A}") && confirmed.labelDisplay.contains("\\u{202E}"))
        XCTAssertEqual(confirmed.script, script, "what is shown and what runs are the same saved text")
        let long = (1...2000).map { "echo \($0)" }.joined(separator: "\n")
        XCTAssertEqual(typed(long, targets: [one]).scriptDisplayLines.count, 2000, "a long script is not cut short")
    }

    func testTheSavedValueDoesNotChangeAfterTheConfirmationIsBuilt() {
        var text = "hostname"
        var machines = [one, two]
        let confirmed = typed(text, trust: .caution, label: "Hostname", targets: machines)
        text = "sudo rm -rf /Library/Caches/example"
        machines = [one]
        XCTAssertEqual(confirmed.script, "hostname")
        XCTAssertEqual(confirmed.label, "Hostname")
        XCTAssertEqual(confirmed.trust, .caution)
        XCTAssertEqual(confirmed.targets.count, 2)
        XCTAssertEqual(confirmed.retargeted(to: TargetSnapshot(targets: [one], unresolved: [])).script, "hostname")
        XCTAssertEqual(confirmed.retargeted(to: TargetSnapshot(targets: [one], unresolved: [])).targets, [one])
        let package = ConfirmedRun(package: "/tmp/example.pkg", name: "example.pkg", label: "Install example.pkg", trust: .destructive, targets: [one])
        XCTAssertEqual(package.script, "installer -pkg example.pkg -target /")
        XCTAssertTrue(package.scriptDisplayLines.joined().contains("installer -pkg"), "the sheet shows the real steps, not the history line")
    }

    // MARK: - Trust

    func testTheStricterOfTheStatedAndTheInferredLevelDecides() {
        let levels: [CommandTrustLevel] = [.safe, .caution, .destructive]
        let texts: [(String, CommandTrustLevel)] = [("hostname", .safe), ("sudo launchctl kickstart gui/501/example", .caution), ("sudo rm -rf /Library/Caches/example", .destructive)]
        for stated in levels {
            for (text, inferred) in texts {
                let command = ManageCommand(label: "x", command: text, trustLevel: stated)
                XCTAssertEqual(command.inferredTrust, inferred, text)
                let expected = stated.rank >= inferred.rank ? stated : inferred
                XCTAssertEqual(command.effectiveTrust, expected, "stated \(stated) inferred \(inferred)")
                XCTAssertEqual(command.trustLevel, stated, "the stated level is kept as it was")
                XCTAssertEqual(CommandSelection.commandToRun(custom: "", selected: command)?.trust, expected)
                XCTAssertEqual(command.trustIsUnderstated, stated.rank < inferred.rank, "audit still sees the original")
            }
        }
        XCTAssertEqual(CommandTrustLevel.stricter(.safe, .destructive), .destructive)
        XCTAssertEqual(CommandTrustLevel.stricter(.caution, .caution), .caution)
        XCTAssertLessThan(CommandTrustLevel.safe.rank, CommandTrustLevel.caution.rank)
        XCTAssertLessThan(CommandTrustLevel.caution.rank, CommandTrustLevel.destructive.rank)
    }

    func testAMissingOrUnrecognisedLevelAlwaysAsksAndAuditStillReportsTheOriginal() throws {
        let yaml = """
        categories:
          - name: Imported
            commands:
              - label: No level
                command: hostname
              - label: Odd level
                command: hostname
                trust: totally-safe
              - label: Understated
                command: sudo rm -rf /Library/Caches/example
                trust: safe
              - label: Fine
                command: hostname
                trust: safe
        """
        let categories = try CommandLibrary.parse(yaml)
        let commands = Dictionary(uniqueKeysWithValues: categories[0].commands.map { ($0.label, $0) })
        XCTAssertFalse(try XCTUnwrap(commands["No level"]).trustWasStated)
        XCTAssertEqual(commands["No level"]?.effectiveTrust, .caution, "a missing level asks, even for a harmless text")
        XCTAssertEqual(commands["Odd level"]?.effectiveTrust, .caution, "an unrecognised level asks too")
        XCTAssertEqual(commands["Understated"]?.effectiveTrust, .destructive)
        XCTAssertEqual(commands["Understated"]?.trustLevel, .safe)
        XCTAssertEqual(commands["Fine"]?.effectiveTrust, .safe)
        let issues = CommandLibrary.audit(categories).map(\.message)
        XCTAssertTrue(issues.contains { $0.contains("stated as safe but the command reads as destructive") })
        XCTAssertTrue(issues.contains { $0.contains("trust level not stated") })
        XCTAssertEqual(CommandLibrary.loadBundled().flatMap(\.commands).filter { $0.effectiveTrust != $0.trustLevel }.map(\.label), [],
                       "no built-in command needs a stricter confirmation than it states")
        let typedText = CommandSelection.commandToRun(custom: "sudo rm -rf /Library/Caches/example", selected: commands["Fine"])
        XCTAssertEqual(typedText?.trust, .destructive, "a selected safe command cannot make a dangerous typed one look safe")
    }
}

extension ConfirmedRunTests {
    func testTheNoticeSaysOnlyWhatIsTrue() {
        let text = ConfirmedRun.connectionNotice
        XCTAssertTrue(text.contains("Addresses come from the last scan"))
        XCTAssertTrue(text.contains("ssh settings can change where FleetMate connects"))
        XCTAssertTrue(text.contains("does not check which Mac answers"))
        for forbidden in ["confirmed Mac", "verified", "only on this Mac"] { XCTAssertFalse(text.contains(forbidden), forbidden) }
        XCTAssertTrue((RunAttempt.machinesChanged.message ?? "").contains("last scan"))
        XCTAssertFalse(text.contains("saved"))
    }

    func testWhatIsShownAndWhatRunsComeFromTheSameSavedValue() {
        let run = ConfirmedRun(typed: "echo  one\ntwo ", label: "L", trust: .caution, recordHistory: true, targets: [])
        XCTAssertEqual(run.scriptDisplayLines, ConfirmationDisplay.lines(run.script), "the lines on screen are computed from the script that runs")
        let moved = run.retargeted(to: TargetSnapshot(targets: [], unresolved: []))
        XCTAssertEqual(moved.script, run.script)
        XCTAssertEqual(moved.scriptDisplayLines, run.scriptDisplayLines)
        XCTAssertEqual(moved.trust, run.trust)
        let other = ConfirmedRun(typed: "echo other", label: "L", trust: .caution, recordHistory: true, targets: [])
        XCTAssertNotEqual(other.script, run.script, "a second confirmation is a separate value; it cannot change the first")
        XCTAssertEqual(run.script, "echo  one\ntwo ", "the first still holds its own text")
    }
}
