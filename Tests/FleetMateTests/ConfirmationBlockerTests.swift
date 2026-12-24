import Foundation
import XCTest
@testable import FleetMateCore

/// The four problems the review found in the confirmation work, each with a test that fails when its fix is
/// taken out, plus the checks on what is confirmed and what is shown.
final class ConfirmationBlockerTests: XCTestCase {

    private func target(_ serial: String, address: String, user: String = "admin", port: Int = 22) -> ConfirmedTarget {
        ConfirmedTarget(computer: RosterComputer(serial: serial, hostname: "host-\(serial)"), address: address, user: user, port: port)
    }
    private var one: ConfirmedTarget { target("S1", address: "10.0.0.1") }
    private var two: ConfirmedTarget { target("S2", address: "10.0.0.2") }

    // MARK: - Saving ratings

    func testAnUnratedCommandStaysUnratedThroughSaveAndLoad() throws {
        let unrated = ManageCommand(label: "Looks safe", command: "hostname")
        let stated = ManageCommand(label: "Chosen safe", command: "hostname", trustLevel: .safe)
        let chosenDestructive = ManageCommand(label: "Chosen destructive", command: "echo harmless", trustLevel: .destructive)
        let yaml = try CommandLibrary.serialize([CommandCategory(name: "c", commands: [unrated, stated, chosenDestructive])])
        XCTAssertEqual(yaml.components(separatedBy: "trust:").count - 1, 2, "only the two ratings someone set are written")
        let loaded = try CommandLibrary.parse(yaml)[0].commands
        XCTAssertFalse(loaded[0].trustWasStated, "still unrated after a save and a load")
        XCTAssertEqual(loaded[0].effectiveTrust, .caution, "an unrated command whose text looks safe still needs the confirmation")
        XCTAssertTrue(loaded[1].trustWasStated)
        XCTAssertEqual(loaded[1].effectiveTrust, .safe, "a rating someone set stays as set")
        XCTAssertEqual(loaded[2].effectiveTrust, .destructive)
        // A second round, as an edit and save would do, changes nothing.
        let again = try CommandLibrary.parse(try CommandLibrary.serialize([CommandCategory(name: "c", commands: loaded)]))[0].commands
        XCTAssertEqual(again.map(\.trustWasStated), [false, true, true])
        XCTAssertEqual(again.map(\.effectiveTrust), [.caution, .safe, .destructive])
    }

    func testSavingToAFileKeepsAnUnratedCommandUnrated() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("library-" + UUID().uuidString + ".yaml").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        try CommandLibrary.save([CommandCategory(name: "c", commands: [ManageCommand(label: "x", command: "uptime")])], to: path)
        let text = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertFalse(text.contains("trust"))
        let loaded = try CommandLibrary.parse(text)[0].commands[0]
        XCTAssertEqual(loaded.effectiveTrust, .caution)
    }

    // MARK: - The rating saved from the editor is never less strict than the one shown

    private func store(_ current: ManageCommand?, picked: CommandTrustLevel, touched: Bool, text: String) -> CommandTrustLevel? {
        ManageCommand.levelToStore(current: current, picked: picked, touched: touched, text: text)
    }

    /// What the next run uses after the editor saves: stored level, reloaded from a file, then the stricter of it and the text.
    private func effectiveAfterSave(_ stored: CommandTrustLevel?, text: String) throws -> CommandTrustLevel {
        let saved = ManageCommand(label: "x", command: text, trustLevel: stored)
        let yaml = try CommandLibrary.serialize([CommandCategory(name: "c", commands: [saved])])
        return try CommandLibrary.parse(yaml)[0].commands[0].effectiveTrust
    }

    func testTheReviewersCaseRmRfChangedToRmFrKeepsWhatWasShown() throws {
        let unrated = ManageCommand(label: "x", command: "rm -rf /tmp/x")
        XCTAssertEqual(unrated.trustLevel, .destructive, "the sheet shows Destructive")
        XCTAssertEqual(CommandTrustLevel.inferred(from: "rm -fr /tmp/x"), .safe, "the word list guesses the new text is safe")
        let stored = store(unrated, picked: unrated.trustLevel, touched: false, text: "rm -fr /tmp/x")
        XCTAssertEqual(stored, .destructive, "the level on screen is kept as the entry's level")
        XCTAssertEqual(try effectiveAfterSave(stored, text: "rm -fr /tmp/x"), .destructive, "after save and reload it still needs the destructive confirmation")
        let run = ConfirmedRun(typed: "rm -fr /tmp/x", label: "x", trust: .destructive, recordHistory: true, targets: [one], basis: .libraryAndText)
        XCTAssertNotEqual(RunDecision.decide(trust: run.trust, filled: false, seen: nil, current: TargetSnapshot(targets: [one], unresolved: [])), .runNow)
        XCTAssertEqual(HistoryRerun.trust(for: "rm -fr /tmp/x", library: [CommandCategory(name: "c", commands: [ManageCommand(label: "x", command: "rm -fr /tmp/x", trustLevel: stored)])]), .destructive, "and so does a history rerun")
        XCTAssertFalse(run.title.contains("marked safe"))
    }

    func testNoOrderOfEditsLowersWhatThePersonSaw() throws {
        let texts = ["hostname", "sudo launchctl kickstart system/x", "rm -rf /tmp/x", "rm -fr /tmp/x", "reboot", "sudo  shutdown now", "echo hi", ""]
        let levels = CommandTrustLevel.allCases
        for from in texts {
            let unrated = ManageCommand(label: "x", command: from)
            for to in texts {
                for touched in [false, true] {
                    for picked in levels {
                        // The picker can only show the level the entry had, unless the person used it.
                        if !touched && picked != unrated.trustLevel { continue }
                        let stored = store(unrated, picked: picked, touched: touched, text: to)
                        let effective = try effectiveAfterSave(stored, text: to)
                        XCTAssertGreaterThanOrEqual(effective.rank, picked.rank, "from \(from) to \(to), picker \(picked), touched \(touched)")
                        XCTAssertGreaterThanOrEqual(effective.rank, CommandTrustLevel.inferred(from: to).rank)
                        if !touched && picked == .safe { XCTAssertNil(stored, "a guessed safe is never turned into a rating someone set") }
                        if touched { XCTAssertNotNil(stored, "a level the person chose is saved") }
                    }
                }
            }
        }
    }

    func testEditingOnlyTheNameOrChangingTextAndBackLeavesAnUnratedCommandUnrated() {
        for text in ["hostname", "rm -rf /tmp/x", "sudo launchctl kickstart system/x"] {
            let unrated = ManageCommand(label: "x", command: text)
            XCTAssertNil(store(unrated, picked: unrated.trustLevel, touched: false, text: text), "name only: \(text)")
        }
        let unrated = ManageCommand(label: "x", command: "hostname")
        XCTAssertNil(store(unrated, picked: .safe, touched: false, text: "hostname"), "text changed and changed back")
        XCTAssertNil(store(unrated, picked: .safe, touched: false, text: "uptime"), "a safe guess stays a guess when the text stays safe")
        XCTAssertNil(store(unrated, picked: .safe, touched: false, text: "sudo reboot"), "a safe guess whose text became riskier stays unrated and is confirmed as the text reads")
    }

    func testAPersonWhoChoosesTheSameLevelAgainHasChosenIt() {
        let unrated = ManageCommand(label: "x", command: "hostname")
        XCTAssertEqual(store(unrated, picked: .safe, touched: true, text: "hostname"), .safe, "chosen, so saved as set")
        XCTAssertEqual(store(unrated, picked: .destructive, touched: true, text: "hostname"), .destructive)
        XCTAssertEqual(store(unrated, picked: .caution, touched: true, text: "hostname"), .caution, "changed and changed back through the picker still counts as choosing")
        XCTAssertEqual(store(unrated, picked: .safe, touched: true, text: "sudo reboot"), .destructive, "never below what the text reads")
        XCTAssertEqual(store(nil, picked: .safe, touched: true, text: "hostname"), .safe, "a new command whose picker was used is rated by it")
        XCTAssertNil(store(nil, picked: .safe, touched: false, text: "hostname"), "a new command whose picker was left alone is not rated")
        XCTAssertEqual(store(nil, picked: .safe, touched: true, text: "sudo rm -rf /tmp/x"), .destructive)
    }

    func testAddingACommandNeverSavesALevelNobodyChose() throws {
        let texts = [("safe", "hostname"), ("caution", "sudo launchctl kickstart system/x"), ("dangerous", "rm -rf /tmp/x")]
        for (kind, text) in texts {
            let text = text
            // Picker untouched: it showed Safe, the default. Nothing was chosen, so nothing is saved as chosen.
            let untouched = ManageCommand.added(label: kind, command: text, picked: .safe, touched: false)
            XCTAssertFalse(untouched.trustWasStated, "\(kind): untouched picker saves no level")
            let reloaded = try CommandLibrary.parse(CommandLibrary.serialize([CommandCategory(name: "c", commands: [untouched])]))[0].commands[0]
            XCTAssertFalse(reloaded.trustWasStated, "\(kind): still unrated after save and reload")
            XCTAssertGreaterThanOrEqual(reloaded.effectiveTrust.rank, max(CommandTrustLevel.caution.rank, CommandTrustLevel.inferred(from: text).rank), "\(kind): runs as at least caution")
            XCTAssertNotEqual(reloaded.effectiveTrust, .safe)
            // Picker used: the person's choice, never below the text.
            let chosen = ManageCommand.added(label: kind, command: text, picked: .safe, touched: true)
            XCTAssertTrue(chosen.trustWasStated)
            XCTAssertEqual(chosen.trustLevel, CommandTrustLevel.stricter(.safe, CommandTrustLevel.inferred(from: text)))
            let reloadedChosen = try CommandLibrary.parse(CommandLibrary.serialize([CommandCategory(name: "c", commands: [chosen])]))[0].commands[0]
            XCTAssertEqual(reloadedChosen.effectiveTrust, chosen.effectiveTrust)
        }
        // Safe is saved only when someone chose it.
        XCTAssertEqual(ManageCommand.added(label: "x", command: "hostname", picked: .safe, touched: true).trustLevel, .safe)
        XCTAssertFalse(ManageCommand.added(label: "x", command: "hostname", picked: .safe, touched: false).trustWasStated)
        // An untouched picker that showed a stricter level than the text reads as keeps it.
        let stricter = ManageCommand.added(label: "x", command: "hostname", picked: .destructive, touched: false)
        XCTAssertEqual(stricter.trustLevel, .destructive)
        XCTAssertEqual(stricter.effectiveTrust, .destructive)
        XCTAssertNil(ManageCommand.levelToStore(current: nil, picked: .caution, touched: false, text: "rm -rf /tmp/x"), "text stricter than the untouched picker: nothing saved, and it runs as the text reads")
    }

    func testTheAppsAddAndEditPathsPassTheRealTouchedValueToTheLibrary() throws {
        // These are app files that no test here can run, so this reads their source: the add and edit paths
        // call the library functions with the editor's own touched value, never a constant.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let state = try String(contentsOf: root.appendingPathComponent("Sources/FleetMateApp/ManageState+Runner.swift"), encoding: .utf8)
        let editor = try String(contentsOf: root.appendingPathComponent("Sources/FleetMateApp/Views/Manage/CommandRunnerView.swift"), encoding: .utf8)
        XCTAssertTrue(state.contains("ManageCommand.added(label: label, command: command, picked: picked, touched: touched)"))
        XCTAssertTrue(state.contains(".edited(label: label, command: command, picked: picked, touched: touched)"))
        XCTAssertTrue(editor.contains("command: trimmedCommand, picked: trustLevel, touched: trustTouched)"), "add and edit both pass the editor's touched value")
        XCTAssertEqual(editor.components(separatedBy: "touched: trustTouched)").count - 1, 2)
        XCTAssertTrue(editor.contains("set: { trustLevel = $0; trustTouched = true }"), "only the picker sets it")
        XCTAssertFalse(editor.contains("trustTouched = true }\n") && editor.components(separatedBy: "trustTouched = true").count - 1 > 1, "nothing else sets it")
    }

    func testAnEntryThatGainedARatingWhileTheEditorWasOpenKeepsTheStricterOne() {
        let nowStated = ManageCommand(label: "x", command: "hostname", trustLevel: .destructive)
        XCTAssertEqual(store(nowStated, picked: .safe, touched: false, text: "hostname"), .destructive, "the picker still showed the old guess; the stricter stated level wins")
        let statedSafe = ManageCommand(label: "x", command: "hostname", trustLevel: .safe)
        XCTAssertEqual(store(statedSafe, picked: .safe, touched: false, text: "hostname"), .safe, "a stated level stays stated")
        XCTAssertEqual(store(statedSafe, picked: .safe, touched: false, text: "sudo reboot"), .destructive)
    }

    func testCopyingAndImportingKeepWhetherARatingWasSet() throws {
        let unrated = ManageCommand(label: "Unrated", command: "uptime")
        let stated = ManageCommand(label: "Stated", command: "uptime", trustLevel: .safe)
        var mine = [CommandCategory(name: "Mine", commands: [stated])]
        let theirs = [CommandCategory(name: "Mine", commands: [unrated]), CommandCategory(name: "Other", commands: [unrated])]
        XCTAssertTrue(CommandLibrary.mergeMissing(into: &mine, bundled: theirs))
        let yaml = try CommandLibrary.serialize(mine)
        let loaded = try CommandLibrary.parse(yaml).flatMap(\.commands)
        XCTAssertEqual(loaded.map(\.trustWasStated).sorted(by: { !$0 && $1 }), [false, false, true])
        let copy = ManageCommand(label: "Copy", command: unrated.command)
        XCTAssertFalse(copy.trustWasStated, "a copy made from the text alone has no rating")
        XCTAssertEqual(unrated.effectiveTrust, .caution)
    }

    func testNoSavedEntryIsLessStrictThanMainWouldHaveTreatedIt() {
        // Main used the stated level, or the guess when none was stated; a library run asked unless that was safe.
        let texts = ["hostname", "rm -rf /tmp/x", "sudo launchctl kickstart system/x", "echo hi && reboot"]
        for text in texts {
            for stated in [nil] + CommandTrustLevel.allCases.map { Optional($0) } {
                let entry = ManageCommand(label: "x", command: text, trustLevel: stated)
                let mainsTrust = entry.trustLevel
                XCTAssertGreaterThanOrEqual(entry.effectiveTrust.rank, mainsTrust.rank, "\(text) \(String(describing: stated))")
                if mainsTrust != .safe { XCTAssertNotEqual(entry.effectiveTrust, .safe) }
            }
        }
    }

    func testMainsOwnFilesAreReadAsTheyAreNotGuessedAt() throws {
        let fromMain = "categories:\n- name: c\n  commands:\n  - label: a\n    command: hostname\n    trust: safe\n"
        let command = try CommandLibrary.parse(fromMain)[0].commands[0]
        XCTAssertTrue(command.trustWasStated, "a guessed level that an earlier version wrote out cannot be told from a chosen one")
        XCTAssertEqual(command.effectiveTrust, .safe, "so it needs no more confirmation than it did before this change")
    }

    // MARK: - Titles never call a guess safe

    func testNothingIsCalledMarkedSafeUnlessAFileOrPersonSaidSo() {
        let bases: [ConfirmedRun.RatingBasis] = [.text, .history, .libraryAndText, .fixed]
        for basis in bases {
            let run = ConfirmedRun(typed: "hostname", label: "x", trust: .safe, recordHistory: true, targets: [one], basis: basis)
            let words = (run.title + " " + run.explanation + " " + run.ratingBasis.note).lowercased()
            if basis == .libraryAndText {
                XCTAssertTrue(run.explanation.contains("marked safe"))
            } else {
                XCTAssertFalse(words.contains("marked safe"), "\(basis)")
                XCTAssertTrue(run.title.contains("reads as") || basis == .fixed, "\(basis)")
            }
        }
        let guess = ConfirmedRun(typed: "hostname", label: "x", trust: .safe, recordHistory: true, targets: [one], basis: .text)
        XCTAssertEqual(guess.title, "Run command that reads as safe?")
        XCTAssertTrue(guess.explanation.contains("not a promise"))
        XCTAssertTrue(guess.ratingBasis.note.contains("guessed"))
        let guessedDestructive = ConfirmedRun(typed: "reboot", label: "x", trust: .destructive, recordHistory: true, targets: [one], basis: .text)
        XCTAssertEqual(guessedDestructive.title, "Run command that reads as destructive?")
        XCTAssertEqual(ConfirmedRun(typed: "reboot", label: "x", trust: .destructive, recordHistory: true, targets: [one], basis: .libraryAndText).title, CommandTrustLevel.destructive.warningTitle)
        XCTAssertFalse(CommandTrustLevel.safe.warningMessage.contains("marked"))
    }

    // MARK: - History reruns

    private func library(_ commands: [ManageCommand]) -> [CommandCategory] { [CommandCategory(name: "c", commands: commands)] }

    func testAHistoryRerunIsNeverLessStrictThanWhatItCameFrom() {
        let chosenDestructive = ManageCommand(label: "Looks harmless", command: "echo harmless", trustLevel: .destructive)
        let lib = library([chosenDestructive, ManageCommand(label: "Plain", command: "hostname", trustLevel: .safe)])
        XCTAssertEqual(HistoryRerun.trust(for: "echo harmless", library: lib), .destructive, "an explicitly destructive command with harmless text")
        XCTAssertEqual(HistoryRerun.trust(for: "hostname", library: lib), .caution, "a library entry marked safe is still at least caution from the history")
        XCTAssertEqual(HistoryRerun.trust(for: "old text with no entry", library: []), .caution, "an old entry with no rating")
        XCTAssertEqual(HistoryRerun.trust(for: "sudo reboot", library: []), .destructive, "never less than the text")
        let changed = library([ManageCommand(label: "x", command: "echo harmless", trustLevel: .safe), ManageCommand(label: "y", command: "echo harmless", trustLevel: .destructive)])
        XCTAssertEqual(HistoryRerun.trust(for: "echo harmless", library: changed), .destructive, "the strictest of several entries with the same text")
        XCTAssertEqual(HistoryRerun.trust(for: "echo harmless && hostname", library: lib), .caution, "an edited rerun is at least caution")
    }

    func testNoHistoryRerunCanSkipTheSheetOrBeSafe() {
        let a = TargetSnapshot(targets: [one], unresolved: [])
        for text in ["hostname", "echo harmless", "reboot", ""] {
            let trust = HistoryRerun.trust(for: text, library: [])
            XCTAssertNotEqual(trust, .safe)
            XCTAssertNotEqual(RunDecision.decide(trust: trust, filled: false, alwaysConfirm: true, seen: nil, current: a), .runNow)
            let run = ConfirmedRun(typed: text, label: "x", trust: trust, recordHistory: true, targets: [one], basis: .history)
            XCTAssertFalse(run.title.contains("safe"))
        }
    }

    // MARK: - The values that were confirmed are the values that run

    func testTheRunUsesTheConfirmedUserAndPortAndRefusesWhenTheyChange() {
        let run = ConfirmedRun(typed: "hostname", label: "x", trust: .caution, recordHistory: true, targets: [one, two])
        XCTAssertEqual(run.connection?.user, "admin")
        XCTAssertEqual(run.connection?.port, 22)
        let userChanged = TargetSnapshot(targets: [target("S1", address: "10.0.0.1", user: "other"), target("S2", address: "10.0.0.2", user: "other")], unresolved: [])
        XCTAssertEqual(run.attempt(isRunning: false, current: userChanged), .machinesChanged, "a changed user is not the confirmed target")
        let portChanged = TargetSnapshot(targets: [target("S1", address: "10.0.0.1", port: 2222), target("S2", address: "10.0.0.2", port: 2222)], unresolved: [])
        XCTAssertEqual(run.attempt(isRunning: false, current: portChanged), .machinesChanged)
        XCTAssertEqual(run.attempt(isRunning: false, current: TargetSnapshot(targets: [one, two], unresolved: [])), .ready)
        let mixed = ConfirmedRun(typed: "hostname", label: "x", trust: .caution, recordHistory: true, targets: [one, target("S2", address: "10.0.0.2", user: "other")])
        XCTAssertNil(mixed.connection)
        XCTAssertEqual(mixed.attempt(isRunning: false, current: TargetSnapshot(targets: mixed.targets, unresolved: [])), .refused("The machines were not confirmed with one user and port. Nothing was started."))
    }

    func testAMachineThatGainsAnAddressOrComesOnlineAfterConfirmationIsNeverAdded() {
        let run = ConfirmedRun(typed: "hostname", label: "x", trust: .caution, recordHistory: true, targets: [one])
            .listing(unresolved: [], offline: ["host-S2"])
        XCTAssertEqual(run.attempt(isRunning: false, current: TargetSnapshot(targets: [one, two], unresolved: [], offline: [])), .machinesChanged, "a machine that came online is not added; the person confirms again")
        XCTAssertEqual(run.targets, [one], "the confirmed list itself does not change")
        XCTAssertEqual(run.attempt(isRunning: false, current: TargetSnapshot(targets: [one], unresolved: [], offline: ["host-S2"])), .ready, "a machine left out for being offline does not stop the run")
    }

    func testAMachineWithNoAddressIsListedBeforeConfirmationAndStopsTheRun() {
        let snapshot = TargetSnapshot(targets: [one], unresolved: ["host-S3"], offline: ["host-S4"])
        let run = ConfirmedRun(typed: "hostname", label: "x", trust: .caution, recordHistory: true, targets: snapshot.targets).machines(from: snapshot)
        XCTAssertEqual(run.unresolved, ["host-S3"], "the sheet lists it")
        XCTAssertEqual(run.offline, ["host-S4"])
        if case .refused(let reason) = run.attempt(isRunning: false, current: TargetSnapshot(targets: [one], unresolved: [])) {
            XCTAssertTrue(reason.contains("host-S3"), "even if the address appears later, this confirmation does not run")
        } else { XCTFail("must refuse") }
        let moved = run.retargeted(to: TargetSnapshot(targets: [one, two], unresolved: [], offline: []))
        XCTAssertEqual(moved.unresolved, [])
        XCTAssertEqual(moved.targets.count, 2)
    }

    // MARK: - Secrets

    func testAFilledRunNeverShowsAValueThatIsHidden() throws {
        let hidden = PlaceholderValueRule.plainText()
        let policy = PlaceholderPolicy(rules: [PlaceholderCommandRule(command: "/bin/echo", shapes: [[.value(hidden)]])])
        let template = try XCTUnwrap(PlaceholderTemplate.detect(label: "t", command: "/bin/echo <SOMETHING>"))
        let command = try template.resolve(["<SOMETHING>": "pebble-wren-4"], policy: policy)
        let run = ConfirmedRun(filled: command, label: "t", trust: .caution, recordHistory: false, targets: [one])
        let shown = (run.scriptDisplayLines + [run.scriptHeading, run.labelDisplay, run.title, run.explanation]).joined(separator: "\n")
        XCTAssertFalse(shown.contains("pebble-wren-4"), "nothing a person or a screen reader is given holds the value")
        XCTAssertTrue(shown.contains(PlaceholderCommand.hiddenMark))
        XCTAssertTrue(run.script.contains("pebble-wren-4"), "only the runner's text has it")
        var dumped = ""
        dump(run, to: &dumped)
        dump(command, to: &dumped)
        let everywhere = [String(describing: run), "\(run)", String(reflecting: run), dumped, String(describing: command), String(reflecting: command), String(describing: run.payload),
                          "\(Mirror(reflecting: run).children.map { "\($0.value)" })"].joined(separator: "\n")
        XCTAssertFalse(everywhere.contains("pebble-wren-4"), "descriptions, debug text, dump and reflection never hold the value")
        XCTAssertTrue(command.carriesHiddenValue)
    }

    func testACommandThatCarriesAHiddenValueCannotBeSentEvenIfItIsApproved() throws {
        XCTAssertFalse(ConfirmedRun.hiddenValuesMayBeSent)
        let hidden = PlaceholderValueRule.plainText()
        let policy = PlaceholderPolicy(rules: [PlaceholderCommandRule(command: "/bin/echo", shapes: [[.value(hidden)]])])
        let template = try XCTUnwrap(PlaceholderTemplate.detect(label: "t", command: "/bin/echo <SOMETHING>"))
        let run = ConfirmedRun(filled: try template.resolve(["<SOMETHING>": "pebble-wren-4"], policy: policy), label: "t", trust: .caution, recordHistory: false, targets: [one])
        let attempt = run.attempt(isRunning: false, current: TargetSnapshot(targets: [one], unresolved: []))
        XCTAssertNotEqual(attempt, .ready)
        if case .refused(let reason) = attempt { XCTAssertFalse(reason.contains("pebble")) } else { XCTFail("must be refused") }
        let publicValue = PlaceholderValueRule.plainText(isPublic: true)
        let publicPolicy = PlaceholderPolicy(rules: [PlaceholderCommandRule(command: "/bin/echo", shapes: [[.value(publicValue)]])])
        let open = ConfirmedRun(filled: try template.resolve(["<SOMETHING>": "visible-text"], policy: publicPolicy), label: "t", trust: .caution, recordHistory: false, targets: [one])
        XCTAssertEqual(open.attempt(isRunning: false, current: TargetSnapshot(targets: [one], unresolved: [])), .ready, "only a command with a hidden value is held back")
    }

    // MARK: - Text that looks like a placeholder

    func testARefusedPlaceholderLookingTextSaysNothingRanAndWhy() {
        let message = PlaceholderTemplate.unfilledMessage(for: "echo '<A>'")
        XCTAssertNotNil(message)
        XCTAssertTrue(message?.hasPrefix("Nothing ran.") == true)
        XCTAssertTrue(message?.contains("cannot tell a placeholder from literal text") == true)
        XCTAssertFalse(message?.contains("Run it from") == true, "no way around the safeguard is suggested")
        XCTAssertEqual(RunText.refusal(for: "echo '<A>'"), message)
    }
}
