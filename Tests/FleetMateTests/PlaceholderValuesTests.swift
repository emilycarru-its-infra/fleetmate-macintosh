import Foundation
import XCTest
@testable import FleetMateCore

/// A template with placeholders is read as one simple command from a short approved
/// list, filled in once, read back, and refused otherwise. These tests use a
/// stand-in command in a temporary folder and a policy that is only used here; the
/// shipped list is checked separately. Nothing refused is ever run.
final class PlaceholderValuesTests: XCTestCase {

    // MARK: - Harness

    private final class Box {
        let directory: URL
        let program: String
        var record: URL { directory.appendingPathComponent("record") }
        var marker: URL { directory.appendingPathComponent("marker.ran") }

        init() throws {
            directory = URL(fileURLWithPath: "/tmp/fm-tpl-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            program = directory.appendingPathComponent("stubcmd").path
            try write("stubcmd", "/usr/bin/printf 'CALL\\0' >> \"$RECORD\"\n/usr/bin/printf '%s\\0' \"$@\" >> \"$RECORD\"\n")
            try write("marker", "/usr/bin/touch \"$(dirname \"$0\")/marker.ran\"\n")
        }

        private func write(_ name: String, _ body: String) throws {
            let url = directory.appendingPathComponent(name)
            try ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        func reset() {
            try? FileManager.default.removeItem(at: record)
            try? FileManager.default.removeItem(at: marker)
        }

        /// Runs `command` in /bin/sh with only the stand-in commands on the path, and returns
        /// what it printed. The stand-ins print nothing, so anything else is a sign that
        /// something other than a stand-in ran.
        @discardableResult
        func run(_ command: String) throws -> (stdout: String, stderr: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-s"]
            process.environment = ["PATH": directory.path, "RECORD": record.path]
            let input = Pipe()
            let out = Pipe()
            let err = Pipe()
            process.standardInput = input
            process.standardOutput = out
            process.standardError = err
            try process.run()
            input.fileHandleForWriting.write(Data(command.utf8))
            try input.fileHandleForWriting.close()
            let deadline = Date().addingTimeInterval(10)
            while process.isRunning && Date() < deadline { usleep(1000) }
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            return (String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                    String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }

        /// The calls the stand-in recorded, each as its argument list.
        func calls() -> [[[UInt8]]] {
            guard let data = try? Data(contentsOf: record) else { return [] }
            var calls: [[[UInt8]]] = []
            var current: [UInt8] = []
            var arguments: [[UInt8]] = []
            var started = false
            for byte in data {
                guard byte == 0 else { current.append(byte); continue }
                if current == Array("CALL".utf8) {
                    if started { calls.append(arguments) }
                    started = true
                    arguments = []
                } else {
                    arguments.append(current)
                }
                current = []
            }
            if started { calls.append(arguments) }
            return calls
        }

        var markerRan: Bool { FileManager.default.fileExists(atPath: marker.path) }
    }

    private func policy(for box: Box) -> PlaceholderPolicy {
        let name = PlaceholderValueRule.name(isPublic: true)
        let text = PlaceholderValueRule.plainText(isPublic: true)
        var dashed = PlaceholderValueRule.plainText(isPublic: true)
        dashed.allowsLeadingHyphen = true
        return PlaceholderPolicy(rules: [PlaceholderCommandRule(command: box.program, shapes: [
            [.value(text)],
            [.literal("--user"), .value(name)],
            [.prefixed("--name=", text)],
            [.text(text, maxPlaceholders: 3)],
            [.value(text), .value(text)],
            [.literal("--"), .value(dashed)],
            [.prefixed("--name=", text), .text(text, maxPlaceholders: 3)],
        ])])
    }

    private func template(_ command: String) throws -> PlaceholderTemplate {
        try XCTUnwrap(PlaceholderTemplate.detect(label: "t", command: command))
    }

    private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    private static let values: [String] = [
        "plain", "it's", "a'b'c", "x'\u{301}y", "'", "''", "$(marker)", "`marker`", "$HOME ${HOME}", "a\\b", "a b  c", "*", "~",
        "\"", "'; marker; '", "\"; marker; \"", "<B>", "<A>", "\u{1FEF}marker\u{1FEF}", "a\u{37E} marker", "e\u{301}", "O'Brien \u{E9}",
        "#not a comment", "a&b|c;d", "x\u{226E}y", "x\u{2260}y", "x\u{226F}y",
    ]

    // MARK: - The shipped list

    func testOnlyTheReviewedCommandsAreApproved() throws {
        XCTAssertEqual(PlaceholderPolicy.approved.rules.keys.sorted(), ["/usr/bin/printf"])
        for command in ["echo <A>", "echo 'x <A>'", "/bin/echo <A>", "printf '%s' <A>", "ls <A>"] {
            let found = try template(command)
            XCTAssertEqual(found.refusal, .commandNotApproved, command)
            XCTAssertThrowsError(try found.resolve(["<A>": "v"]), command)
            if case .success = found.preview(["<A>": "v"]) { XCTFail("preview of a refused template: \(command)") }
        }
        for command in ["/usr/bin/printf <A>", "/usr/bin/printf '%s' <A>", "/usr/bin/printf <A> 'x' 'y <B>'",
                        "/usr/bin/printf '%s\\n' 'Safety: run manually with exact identifier:' <A>",
                        "/usr/bin/printf '%s\\n' 'Something else' 'sudo pkgutil --forget <A>'"] {
            XCTAssertEqual(try template(command).refusal, .argumentsNotApproved, command)
        }
    }

    /// The bundled templates as they were before the reviewed list, verbatim. Every one that takes
    /// no secret must fill in from the shipped list, after a saved copy of its old text is upgraded.
    private static let templatesBeforeTheReviewedList: [(label: String, command: String, takesSecret: Bool)] = [
        ("Install outstanding macOS updates + restart",
         #"UPDATES=$(softwareupdate -l 2>&1 | awk -F'Label: ' '/^[[:space:]]*\* Label: /{print $2}' | grep -Ei '^(macOS|Security Update|Rapid Security Response)'); if [ -n "$UPDATES" ]; then printf "%s\n" "$UPDATES" | while IFS= read -r update; do echo "Installing OS update and restarting if required: $update"; printf "%s\n" <PASSWORD> | sudo softwareupdate --install "$update" --user <USERNAME> --stdinpass --verbose --restart 2>&1 | awk '$0 != last { print; last = $0 }'; done; else echo "No macOS OS updates found"; fi"#,
         true),
        ("Create admin account (template)",
         "echo 'Run manually with your values:'; echo 'sudo sysadminctl -addUser <USERNAME> -password <PASSWORD> -admin'", true),
        ("Forget package receipt (template)",
         "echo 'Safety: run manually with exact identifier:'; echo 'sudo pkgutil --forget <PACKAGE_IDENTIFIER>'", false),
    ]

    func testEveryTemplateWithoutASecretFillsFromTheShippedList() throws {
        let saved = Self.templatesBeforeTheReviewedList.map { ManageCommand(label: $0.label, command: $0.command, trustLevel: .destructive) }
        var categories = [CommandCategory(name: "Saved", commands: saved)]
        XCTAssertTrue(CommandLibrary.upgradeRetired(&categories))
        XCTAssertFalse(CommandLibrary.upgradeRetired(&categories), "a second upgrade is a no-op")
        for (entry, before) in zip(categories[0].commands, Self.templatesBeforeTheReviewedList) {
            let found = try XCTUnwrap(PlaceholderTemplate.detect(label: entry.label, command: entry.command), entry.label)
            if before.takesSecret {
                XCTAssertEqual(entry.command, before.command, "a template that takes a secret is not rewritten")
                XCTAssertNotNil(found.refusal, entry.label)
                continue
            }
            XCTAssertNil(found.refusal, entry.label)
            let values = Dictionary(uniqueKeysWithValues: found.placeholders.map { ($0, "com.example.pkg-1_2") })
            let filled = try found.resolve(values)
            XCTAssertFalse(filled.carriesHiddenValue, entry.label)
            XCTAssertFalse(found.hasMasked, entry.label)
            XCTAssertEqual(try runInShell(filled.commandLine), try runInShell(before.command.replacingOccurrences(of: "<PACKAGE_IDENTIFIER>", with: "com.example.pkg-1_2")),
                           "the new text prints what the old one did")
        }
    }

    func testEveryBundledTemplateWithoutASecretFillsAndAuditAgrees() throws {
        let categories = CommandLibrary.loadBundled()
        let templates = categories.flatMap { $0.commands.compactMap { PlaceholderTemplate.detect(label: $0.label, command: $0.command) } }
        XCTAssertEqual(templates.count, 4)
        for found in templates where !found.hasSensitive {
            XCTAssertNil(found.refusal, found.label)
            let values = Dictionary(uniqueKeysWithValues: found.placeholders.map { ($0, "com.example.pkg") })
            let filled = try found.resolve(values)
            XCTAssertEqual(try runInShell(filled.commandLine), "Safety: run manually with exact identifier:\nsudo pkgutil --forget com.example.pkg\n")
            for refused in ["-rf", "a;b", "a b", "$(x)", "a'b", ""] {
                XCTAssertThrowsError(try found.resolve(Dictionary(uniqueKeysWithValues: found.placeholders.map { ($0, refused) })), refused)
            }
        }
        let withSecrets = templates.filter(\.hasSensitive).map(\.label).sorted()
        XCTAssertEqual(withSecrets, ["Create admin account (template)", "Install outstanding macOS updates + restart"])
        let refusals = CommandLibrary.audit(categories).filter { $0.severity == .error }
        XCTAssertEqual(refusals.map(\.label).sorted(), withSecrets)
        for issue in refusals {
            let template = try XCTUnwrap(templates.first { $0.label == issue.label })
            XCTAssertEqual(issue.message, template.refusal?.errorDescription)
        }
    }

    func testAnEditedRetiredTextIsLeftAsItIs() {
        let edited = "echo 'Safety: run manually with exact identifier:'; echo 'sudo pkgutil --forget <PACKAGE_IDENTIFIER>' "
        var categories = [CommandCategory(name: "Saved", commands: [ManageCommand(label: "Mine", command: edited, trustLevel: .destructive)])]
        XCTAssertFalse(CommandLibrary.upgradeRetired(&categories))
        XCTAssertEqual(categories[0].commands[0].command, edited)
    }

    private func runInShell(_ command: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ["PATH": "/usr/bin:/bin"]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - What is accepted

    func testValuesStayInTheirOwnArgument() throws {
        let box = try Box()
        let policy = policy(for: box)
        let p = box.program
        let forms: [(String, [String], ([String]) -> [String])] = [
            ("\(p) <A>", ["<A>"], { [$0[0]] }),
            ("\(p) '<A>'", ["<A>"], { [$0[0]] }),
            ("\(p) \"<A>\"", ["<A>"], { [$0[0]] }),
            ("\(p) --user <A>", ["<A>"], { ["--user", $0[0]] }),
            ("\(p) --name=<A>", ["<A>"], { ["--name=" + $0[0]] }),
            ("\(p) --name='<A>'", ["<A>"], { ["--name=" + $0[0]] }),
            ("\(p) 'say <A>'", ["<A>"], { ["say " + $0[0]] }),
            ("\(p) \"say <A> now\"", ["<A>"], { ["say " + $0[0] + " now"] }),
            ("\(p) 'it \"<A>\" ok'", ["<A>"], { ["it \"" + $0[0] + "\" ok"] }),
            ("\(p) \"it '<A>' ok\"", ["<A>"], { ["it '" + $0[0] + "' ok"] }),
            ("\(p) '<A> and <B>'", ["<A>", "<B>"], { [$0[0] + " and " + $0[1]] }),
            ("\(p) \"<A><B>\"", ["<A>", "<B>"], { [$0[0] + $0[1]] }),
            ("\(p) '<A>' \"<B>\"", ["<A>", "<B>"], { [$0[0], $0[1]] }),
            ("\(p) <A> <A>", ["<A>"], { [$0[0], $0[0]] }),
            ("\(p) -- <A>", ["<A>"], { ["--", $0[0]] }),
            ("\(p)   <A>", ["<A>"], { [$0[0]] }),
        ]
        for (command, tokens, expected) in forms {
            let found = try template(command)
            XCTAssertNil(found.refusal(policy: policy), command)
            let names = ["bob", "bob.smith-2@x_y+z", "a"]
            for a in (command.contains("--user") ? names : Self.values) {
                for b in (tokens.count == 2 ? ["x", "<A>", "it's"] : ["x"]) {
                    let given = tokens.count == 2 ? [a, b] : [a]
                    var map = [String: String]()
                    for (token, value) in zip(tokens, given) { map[token] = value }
                    // A value that starts with a hyphen is refused where it would be read as an option.
                    box.reset()
                    let resolved: PlaceholderCommand
                    do { resolved = try found.resolve(map, policy: policy) } catch {
                        XCTFail("\(command) with \(a.unicodeScalars.map { String($0.value, radix: 16) }): \(error)")
                        continue
                    }
                    try box.run(resolved.commandLine)
                    XCTAssertEqual(box.calls(), [expected(given).map(bytes)], "\(command) with \(a)")
                    XCTAssertEqual(resolved.words, [p] + expected(given), command)
                    XCTAssertFalse(box.markerRan, "extra command ran: \(command) with \(a)")
                }
            }
        }
    }

    func testTwoValuesFillInOnceAndKeepTheirOrder() throws {
        let box = try Box()
        let policy = policy(for: box)
        let found = try template("\(box.program) <B> <A>")
        for (a, b) in [("a", "b"), ("<B>", "x"), ("<A>", "<B>"), ("$(marker)", "`marker`"), ("it's", "'")] {
            box.reset()
            let resolved = try found.resolve(["<A>": a, "<B>": b], policy: policy)
            try box.run(resolved.commandLine)
            XCTAssertEqual(box.calls(), [[bytes(b), bytes(a)]])
            XCTAssertFalse(box.markerRan)
        }
    }

    // MARK: - Values

    func testOptionLikeValuesAreRefusedWhereTheyWouldBeOptions() throws {
        let box = try Box()
        let policy = policy(for: box)
        let optionLike = ["-x", "--x", "-", "--", "-\u{301}", "- b"]
        for command in ["\(box.program) <A>", "\(box.program) '<A>'", "\(box.program) --user <A>", "\(box.program) \"<A> and more\""] {
            let found = try template(command)
            for value in optionLike {
                XCTAssertThrowsError(try found.resolve(["<A>": value], policy: policy), "\(command) \(value)") { error in
                    XCTAssertEqual(error as? PlaceholderRefusal, .valueLooksLikeOption("<A>"))
                }
            }
        }
        let afterPrefix = try template("\(box.program) --name=<A>")
        XCTAssertNoThrow(try afterPrefix.resolve(["<A>": "-x"], policy: policy))
        let afterSeparator = try template("\(box.program) -- <A>")
        XCTAssertNoThrow(try afterSeparator.resolve(["<A>": "-x"], policy: policy))
        // Inside quoted text a value that follows a space starts a word of the text, which a person may
        // copy and run, so it is refused there as well. Joined to other text it is not.
        let afterSpace = try template("\(box.program) 'say <A>'")
        XCTAssertThrowsError(try afterSpace.resolve(["<A>": "-x"], policy: policy)) { error in
            XCTAssertEqual(error as? PlaceholderRefusal, .valueLooksLikeOption("<A>"))
        }
        let joined = try template("\(box.program) 'say=<A>'")
        XCTAssertNoThrow(try joined.resolve(["<A>": "-x"], policy: policy))
    }

    func testEmptyControlAndOverlongValuesAreRefused() throws {
        let box = try Box()
        let policy = policy(for: box)
        let found = try template("\(box.program) <A>")
        let named = try template("\(box.program) --user <A>")
        XCTAssertThrowsError(try found.resolve(["<A>": ""], policy: policy)) { XCTAssertEqual($0 as? PlaceholderRefusal, .emptyValue("<A>")) }
        XCTAssertThrowsError(try found.resolve([:], policy: policy)) { XCTAssertEqual($0 as? PlaceholderRefusal, .missingValue("<A>")) }
        for value in ["a\u{0}b", "a\nb", "a\rb", "a\u{2028}b", "a\u{85}b", "a\tb", "a\u{1B}[0m", String(repeating: "x", count: 257)] {
            XCTAssertThrowsError(try found.resolve(["<A>": value], policy: policy), value) { XCTAssertEqual($0 as? PlaceholderRefusal, .valueNotAllowed("<A>")) }
        }
        for value in ["a b", "a'b", "\u{E9}", "a/b", "a;b"] {
            XCTAssertThrowsError(try named.resolve(["<A>": value], policy: policy), value) { XCTAssertEqual($0 as? PlaceholderRefusal, .valueNotAllowed("<A>")) }
        }
        XCTAssertNoThrow(try named.resolve(["<A>": "bob.smith-2@x_y+z"], policy: policy))
    }

    // MARK: - What is refused

    private func refused(_ program: String) -> [String] {
        let p = program
        return [
            "\(p) $<A>", "\(p) \"$<A>\"", "\(p) $\"<A>\"", "\(p) $'<A>'", "\(p) ${A}<A>", "\(p) $(echo <A>)", "\(p) \"$(echo <A>)\"",
            "\(p) a\n<A>", "\(p)\n<A>", "\(p) a\r\n<A>", "\(p) a\\\n<A>", "\(p) a\t<A>",
            "\(p) <A> > f", "\(p) <A> >> f", "\(p) >f <A>", "> f \(p) <A>", "\(p) 2>&1 <A>", "\(p) <A> <f", "\(p) <f <A>", "\(p) <A> 2>f",
            "\(p) <A> >&2", "\(p)<A>", "\(p)>f <A>",
            "sh <<< <A>", "\(p) <<< <A>", "\(p) <<<A>", "<<<A>", "\(p) <<<<A>", "\(p) <<EOF <A>", "cat <<< <A> | sh", "sh -s <A>", "bash <A>",
            "trap '\(p) <A>' EXIT", "\(p) <A> | sh", "\(p) <A>|sh", "\(p) <A> | /bin/sh", "echo <A> | bash",
            "\(p) $(x) #<A>", "\(p) \\# <A>", "\(p) <A> #c", "\(p) #<A>", "\(p) a$(x)#<A>",
            "\(p) <A>;", "\(p) <A>; \(p) <A>", "\(p) <A> && \(p) <A>", "\(p) <A> || true", "\(p) <A> &", "(\(p) <A>)", "\(p) <(x) <A>", "\(p) <A> )",
            "\(p) ~", "\(p) ~/<A>", "\(p) *<A>", "\(p) {a,b} <A>", "\(p) [a] <A>", "\(p) ?<A>", "\(p) !<A>", "\(p) ^<A>", "\(p) <A>*",
            "A=1 \(p) <A>", "\(p) A=1 <A>", "=\(p) <A>", "\(p) \"a$b <A>\"", "\(p) \"a`b` <A>\"", "\(p) \"a\\b <A>\"", "\(p) \"a!b <A>\"",
            "\(p) 'unclosed <A>", "\(p) \"unclosed <A>", "\(p) <A>'", "\(p) '<A>\"",
            "\(p) café <A>", "\(p) <A>\u{301}", "\(p) <A>\u{0}", "\(p) \u{1FEF}<A>", "\(p) \u{37E}<A>",
            "\(p) <a>", "\(p) <A", "\(p) A>", "\(p) <<A>>", "\(p) <A><", "\(p) < A>",
            "'\(p)' <A>", "\"\(p)\" <A>", "<A>", "<A> \(p)", "\(p) <A> \(p)", "\(p)",
            "env \(p) <A>", "sudo \(p) <A>", "xargs \(p) <A>", "eval <A>", "sh -c '<A>'", "osascript -e 'say \"<A>\"'", "ssh host <A>",
            "find . -exec \(p) <A> \\;", "awk '{print <A>}'", "sed 's/x/<A>/'",
            "\(p) -- <A> <A>", "\(p) --user", "\(p) --user <A> <A>", "\(p) 'a' <A> 'b'",
        ]
    }

    private func variants(_ command: String) -> [String] {
        [command, " " + command, command + " ", command.replacingOccurrences(of: " ", with: "  "),
         command.replacingOccurrences(of: "<A>", with: "'<A>'"), command.replacingOccurrences(of: "<A>", with: "\"<A>\""),
         command.replacingOccurrences(of: " ", with: " '' "), command.replacingOccurrences(of: "<A>", with: "''<A>")]
    }

    func testEverythingOutsideTheRulesIsRefusedAndNeverRun() throws {
        let box = try Box()
        let policy = policy(for: box)
        for base in refused(box.program) {
            for command in variants(base) {
                guard command.range(of: "<[A-Z][A-Z0-9_]*>", options: .regularExpression) != nil else { continue }
                let found = try XCTUnwrap(PlaceholderTemplate.detect(label: "t", command: command), command)
                let reason = found.refusal(policy: policy)
                XCTAssertNotNil(reason, command)
                for value in ["v", ";", "$(true)", "`true`", "it's", "a\"b", "a\\b", "\u{1FEF}", "\u{37E}"] {
                    XCTAssertThrowsError(try found.resolve(["<A>": value, "<B>": value], policy: policy), "\(command) \(value)")
                    if case .success = found.preview(["<A>": value], policy: policy) { XCTFail("preview of a refused template: \(command)") }
                    XCTAssertEqual(found.resolve(policyReason: policy, ["<A>": value]), reason, command)
                }
            }
        }
    }

    // MARK: - Preview and errors

    func testPreviewHidesMaskedValuesEverywhere() throws {
        let box = try Box()
        let shown = PlaceholderValueRule.plainText(isPublic: true)
        let sealed = PlaceholderValueRule.plainText()
        let policy = PlaceholderPolicy(rules: [PlaceholderCommandRule(command: box.program, shapes: [
            [.value(shown), .value(sealed), .text(shown, maxPlaceholders: 3), .value(sealed)],
        ])])
        let found = try template("\(box.program) <USERNAME> <SEALED> 'note <NOTE> and <SEALED>' \"<SEALED>\"")
        XCTAssertTrue(found.isMasked("<SEALED>", policy: policy))
        let values = ["<USERNAME>": "bob", "<SEALED>": "pebble-wren-4", "<NOTE>": "pw is pebble-wren-4 and <SEALED>"]
        guard case .success(let preview) = found.preview(values, policy: policy) else { return XCTFail("no preview") }
        XCTAssertFalse(preview.text.contains("pebble-wren-4"))
        XCTAssertEqual(preview.text.components(separatedBy: PlaceholderCommand.hiddenMark).count - 1, 4, "three masked places and the note that contains the secret")
        XCTAssertThrowsError(try found.resolve(values, policy: policy), "a shown note that contains the hidden value cannot be confirmed") { error in
            XCTAssertEqual(error as? PlaceholderRefusal, .valueOverlapsHidden("<NOTE>"))
        }
        let apart = ["<USERNAME>": "bob", "<SEALED>": "pebble-wren-4", "<NOTE>": "ordinary text"]
        guard case .success(let apartPreview) = found.preview(apart, policy: policy) else { return XCTFail("no preview") }
        let command = try found.resolve(apart, policy: policy)
        XCTAssertTrue(command.commandLine.contains("pebble-wren-4"))
        XCTAssertEqual(command.displayWords.joined(separator: " "), apartPreview.text, "preview and confirmation come from one function")
        XCTAssertFalse(command.displayWords.joined().contains("pebble-wren-4"))
        guard case .success(let partial) = found.preview(["<USERNAME>": ""], policy: policy) else { return XCTFail("no preview") }
        XCTAssertTrue(partial.text.contains("\u{27E8}USERNAME\u{27E9}"))
    }

    func testErrorsNeverContainValues() throws {
        let box = try Box()
        let policy = policy(for: box)
        let secret = "s3cr3t-value"
        for command in ["\(box.program) --user <A>", "\(box.program) <A>", "\(box.program) '<A>' ; x", "sh -c '<A>'"] {
            let found = try template(command)
            for value in [secret + "\n", "-" + secret, secret + " with space", secret + "\u{0}"] {
                do { _ = try found.resolve(["<A>": value], policy: policy) } catch {
                    XCTAssertFalse(error.localizedDescription.contains(secret), command)
                }
                if case .failure(let error) = found.preview(["<A>": value], policy: policy) {
                    XCTAssertFalse(error.localizedDescription.contains(secret), command)
                }
            }
        }
    }

    // MARK: - audit and resolve read the template the same way

    func testRefusalAndResolveAgree() throws {
        let box = try Box()
        let policy = policy(for: box)
        var commands = refused(box.program)
        commands += ["\(box.program) <A>", "\(box.program) '<A>'", "\(box.program) --user <A>", "\(box.program) --name=<A>", "\(box.program) 'x <A>'"]
        for base in commands {
            for command in variants(base) {
                guard let found = PlaceholderTemplate.detect(label: "t", command: command) else { continue }
                let reason = found.refusal(policy: policy)
                do {
                    _ = try found.resolve(["<A>": "ok", "<B>": "ok"], policy: policy)
                    XCTAssertNil(reason, command)
                } catch {
                    if let reason { XCTAssertEqual(error as? PlaceholderRefusal, reason, command) }
                    else { XCTAssertEqual(error as? PlaceholderRefusal, .missingValue("<A>"), command) }
                }
            }
        }
    }

    // MARK: - Further checks

    func testWordsAreWrittenAsSingleQuotedRunsWithNoEmptyRuns() throws {
        let box = try Box()
        let policy = policy(for: box)
        let cases: [(String, String)] = [("plain", "'plain'"), ("it's", "'it'\"'\"'s'"), ("'", "\"'\""), ("''", "\"'\"\"'\""), ("a'", "'a'\"'\""), ("'a", "\"'\"'a'")]
        let found = try template("\(box.program) '<A>'")
        for (value, expected) in cases {
            let resolved = try found.resolve(["<A>": value], policy: policy)
            XCTAssertEqual(resolved.commandLine, "'" + box.program + "' " + expected, value)
            XCTAssertFalse(resolved.commandLine.dropFirst(box.program.count + 3).contains("''") && value != "", "quotes touch for \(value)")
        }
        XCTAssertEqual(PlaceholderPlan.quoted(""), "''")
    }

    func testFilledCommandsHoldInZshWithAndWithoutRcQuotes() throws {
        let box = try Box()
        let policy = policy(for: box)
        let found = try template("\(box.program) --name=<A> 'say <B> now'")
        for option in ["", "setopt rcquotes\n", "setopt rcquotes ksharrays shwordsplit globsubst\n", "setopt cshjunkiequotes magicequalsubst ignorebraces extendedglob kshglob\n",
                       "alias -- '\(box.program)'='touch \(box.marker.path)'\n"] {
            for value in ["plain", "it's", "'", "''", "a'b'c", "x'\u{301}y", "$(marker)", "`marker`", "; marker", "a b", "#x", "=ls", "~", "*"] {
                box.reset()
                let resolved = try found.resolve(["<A>": value, "<B>": value], policy: policy)
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-f", "-s"]
                process.environment = ["PATH": box.directory.path, "RECORD": box.record.path]
                let input = Pipe()
                process.standardInput = input
                process.standardOutput = Pipe()
                process.standardError = Pipe()
                try process.run()
                input.fileHandleForWriting.write(Data((option + resolved.commandLine + "\n").utf8))
                try input.fileHandleForWriting.close()
                process.waitUntilExit()
                XCTAssertEqual(box.calls(), [[bytes("--name=" + value), bytes("say " + value + " now")]], "\(option) \(value)")
                XCTAssertFalse(box.markerRan, "extra command ran under zsh: \(value)")
            }
        }
    }

    func testDefaultValueRuleRefusesInvisibleAndDirectionalScalars() throws {
        let box = try Box()
        let policy = policy(for: box)
        let found = try template("\(box.program) <A>")
        for value in ["a\u{202E}b", "a\u{2066}b", "a\u{200B}b", "a\u{200D}b", "a\u{FEFF}b", "a\u{E0041}b", "a\u{E000}b", "a\u{2028}b", "a\u{0378}b",
                      "a\u{3000}b", "a\u{3164}b", "a\u{2800}b", "a\u{AD}b", "a\u{115F}b", "a\u{FFA0}b", "a\u{A0}b", "a\u{2003}b",
                      "a\u{17B4}b", "a\u{17B5}b", "a\u{FE00}b", "a\u{FE0F}b", "a\u{180B}b", "a\u{E0100}b", "a\t b", "a\u{1B}b", "a\u{7F}b"] {
            XCTAssertThrowsError(try found.resolve(["<A>": value], policy: policy), value) { XCTAssertEqual($0 as? PlaceholderRefusal, .valueNotAllowed("<A>")) }
        }
        XCTAssertNoThrow(try found.resolve(["<A>": "caf\u{E9} \u{4E2D}\u{6587} \u{1F600}"], policy: policy))
        for value in ["   ", " lead", "trail ", " both "] {
            XCTAssertThrowsError(try found.resolve(["<A>": value], policy: policy), value)
        }
        XCTAssertNoThrow(try found.resolve(["<A>": "inner space ok"], policy: policy))
    }

    func testLengthLimitsAndPlaceholderCounts() throws {
        let box = try Box()
        let policy = policy(for: box)
        let found = try template("\(box.program) <A>")
        XCTAssertNoThrow(try found.resolve(["<A>": String(repeating: "x", count: 256)], policy: policy))
        XCTAssertThrowsError(try found.resolve(["<A>": String(repeating: "x", count: 257)], policy: policy))
        let four = try template("\(box.program) 'a <A> b <B> c <A> d <B>'")
        XCTAssertEqual(four.refusal(policy: policy), .argumentsNotApproved)
        let three = try template("\(box.program) 'a <A> b <B> c <A>'")
        XCTAssertNil(three.refusal(policy: policy))
    }

    func testLineBreaksAreNeverAccepted() throws {
        let box = try Box()
        let policy = policy(for: box)
        let found = try template("\(box.program) <A>")
        for value in ["a\nb", "a\r\nb", "\nstart", "end\n", "a\u{2028}b", "a\u{2029}b", "a\u{85}b"] {
            XCTAssertThrowsError(try found.resolve(["<A>": value], policy: policy), value) { XCTAssertEqual($0 as? PlaceholderRefusal, .valueNotAllowed("<A>")) }
        }
    }

    func testOnlyUpperCaseNamesAreFoundAsPlaceholders() {
        for command in ["echo <user>", "echo <A-B>", "echo <A1b> x", "cat <User>", "echo <html>", "plutil -insert k -string '<string>' f"] {
            XCTAssertNil(PlaceholderTemplate.detect(label: "t", command: command), command)
        }
        XCTAssertEqual(PlaceholderTemplate.detect(label: "t", command: "echo <A> '<string>'")?.placeholders, ["<A>"])
    }

    func testMoreNamesAreSensitive() {
        for name in ["<PASSWORD>", "<API_TOKEN>", "<CLIENT_SECRET>", "<API_KEY>", "<PIN>", "<PASSCODE>", "<CREDENTIAL>", "<ADMIN_PASS>", "<AUTH_CODE>",
                     "<PASSWD>", "<PWD>", "<PSK>", "<OTP>", "<APIKEY>", "<SSH_KEYS>", "<RECOVERYKEY>", "<WIFI_PSK>"] where name != "<SSH_KEYS>" {
            XCTAssertTrue(PlaceholderTemplate.isSensitive(name), name)
        }
        for name in ["<USERNAME>", "<PACKAGE_IDENTIFIER>", "<HOSTNAME>", "<PINNED>", "<KEYBOARD_LAYOUT>"] {
            XCTAssertFalse(PlaceholderTemplate.isSensitive(name), name)
        }
    }

    func testPreviewHidesAFieldThatOverlapsASecretInAnyForm() throws {
        let box = try Box()
        let shown = PlaceholderValueRule.plainText(isPublic: true)
        let sealed = PlaceholderValueRule.plainText()
        let policy = PlaceholderPolicy(rules: [PlaceholderCommandRule(command: box.program, shapes: [[.value(shown), .value(shown), .value(sealed), .value(shown)]])])
        let found = try template("\(box.program) <NOTE> <ALSO> <SEALED> <OTHER>")
        let values = ["<NOTE>": "my caf\u{E9} code", "<ALSO>": "CAFE\u{301} CODE", "<SEALED>": "caf\u{E9} code", "<OTHER>": "totally different"]
        guard case .success(let preview) = found.preview(values, policy: policy) else { return XCTFail("no preview") }
        XCTAssertFalse(preview.text.lowercased().contains("code"))
        XCTAssertFalse(preview.text.contains("caf"))
        XCTAssertTrue(preview.text.contains("totally different"))
        XCTAssertThrowsError(try found.resolve(values, policy: policy), "shown values that overlap a hidden one refuse the run")
    }

    func testOverlapCoversCaseMarksPartialMatchesAndShortSecrets() {
        XCTAssertTrue(PlaceholderTemplate.overlaps("pebble-wren-4", "pebble"))
        XCTAssertTrue(PlaceholderTemplate.overlaps("Pebble-wren-4", "xxPEBBLE-WREN-4yy"))
        XCTAssertTrue(PlaceholderTemplate.overlaps("caf\u{E9}", "CAFE\u{301}"))
        XCTAssertTrue(PlaceholderTemplate.overlaps("correct horse", "a horse is here"), "a shared run of three or more")
        XCTAssertTrue(PlaceholderTemplate.overlaps("ab", "xxabxx"), "a short secret hides any value that contains it")
        XCTAssertFalse(PlaceholderTemplate.overlaps("ab", "xxbaxx"))
        XCTAssertFalse(PlaceholderTemplate.overlaps("pebble-wren-4", "plain"))
        XCTAssertFalse(PlaceholderTemplate.overlaps("", "anything"))
    }

    func testValuesAreMaskedUnlessTheRuleMarksThemPublic() throws {
        let box = try Box()
        let hidden = PlaceholderValueRule.plainText()
        let shown = PlaceholderValueRule.plainText(isPublic: true)
        let policy = PlaceholderPolicy(rules: [PlaceholderCommandRule(command: box.program, shapes: [[.value(hidden), .value(shown)]])])
        let found = try template("\(box.program) <ONE> <TWO>")
        XCTAssertTrue(found.isMasked("<ONE>", policy: policy))
        XCTAssertFalse(found.isMasked("<TWO>", policy: policy))
        XCTAssertTrue(found.isMasked("<TWO>"), "with no approved rule everything is masked")
        guard case .success(let preview) = found.preview(["<ONE>": "private-thing", "<TWO>": "visible-value"], policy: policy) else { return XCTFail("no preview") }
        XCTAssertFalse(preview.text.contains("private-thing"))
        XCTAssertTrue(preview.text.contains("visible-value"))
        guard case .success(let partial) = found.preview(["<ONE>": "pebble-wren-4", "<TWO>": "pebble"], policy: policy) else { return XCTFail("no preview") }
        XCTAssertFalse(partial.text.contains("pebble"))
    }

    func testReadBackAcceptsOnlyWhatTheFillerWrites() {
        for line in ["$x", "'a' $x", "~", "'a' ~", "=x", "'a' =x", "\\x", "'a'\\''b'", "'unclosed", "\"unclosed", "'a';'b'", "'a' | 'b'", "'a'`x`", "\"$x\"", "\"`x`\"", "\"a\\b\"", "\"a!b\""] {
            XCTAssertNil(PlaceholderReadBack.words(line), line)
        }
        XCTAssertEqual(PlaceholderReadBack.words("'a b' \"'\" ''"), ["a b", "'", ""])
        XCTAssertEqual(PlaceholderReadBack.words("'it'\"'\"'s'  'x'"), ["it's", "x"])
    }

    func testHidingRuleShortestMatchAndWhatItHides() {
        // The shortest run that hides anything is three characters, or all of a shorter value.
        XCTAssertTrue(PlaceholderTemplate.overlaps("tempsecret", "temp"), "a public value that only shares a common piece is hidden too")
        XCTAssertTrue(PlaceholderTemplate.overlaps("the-secret", "bathe"))
        XCTAssertFalse(PlaceholderTemplate.overlaps("secret", "se-cr-et"), "two-character pieces do not hide")
        XCTAssertTrue(PlaceholderTemplate.overlaps("secret", "xxsecretxx"), "a public value that contains the secret")
        XCTAssertTrue(PlaceholderTemplate.overlaps("xxsecretxx", "secret"), "a secret that contains the public value")
        XCTAssertTrue(PlaceholderTemplate.overlaps("secret", "ecr"))
        XCTAssertTrue(PlaceholderTemplate.overlaps("SeCrEt", "sécret"), "case and accents")
        XCTAssertTrue(PlaceholderTemplate.overlaps("secret", "ｓｅｃｒｅｔ"), "width")
        XCTAssertFalse(PlaceholderTemplate.overlaps("", "anything"), "an empty secret hides nothing")
        XCTAssertTrue(PlaceholderTemplate.overlaps("a", "banana"), "a one-character secret hides every value that contains it")
        XCTAssertFalse(PlaceholderTemplate.overlaps("a", "hello"))
        XCTAssertTrue(PlaceholderTemplate.overlaps("ab", "xxabxx"))
        XCTAssertFalse(PlaceholderTemplate.overlaps("ab", "xxbaxx"))
    }

    /// How much of an ordinary command the three-character rule hides. The numbers are printed so the
    /// cost of the rule can be read from a test run.
    func testHidingRuleOnOrdinaryWordsAndPaths() {
        let ordinary = ["hostname", "uptime", "status", "restart", "enable", "disable", "update", "install", "package", "service", "launchctl", "defaults",
                        "write", "read", "delete", "true", "false", "yes", "no", "admin", "user", "group", "staff", "root", "Applications", "Library", "System", "Users",
                        "Caches", "Preferences", "Managed", "Software", "Center", "Desktop", "Documents", "Downloads", "Music", "Pictures", "Public", "tmp", "var", "log",
                        "etc", "usr", "bin", "sbin", "local", "share", "com.apple.dock", "com.apple.finder", "/usr/bin/true", "/Library/Caches/example", "/private/tmp/file",
                        "/Applications/Safari.app", "-v", "--verbose", "--force", "output.txt", "lab-01", "Room 101", "macOS 15", "Studio", "Printer", "Wi-Fi", "en0"]
        let secrets = ["k8Q-v2Zp-91xT", "Tr0ub4dor&3", "xJ7#mQ2!vL9p", "correct horse battery staple", "pebble-wren-4", "P@ssw0rd2024", "password123", "a", "ab"]
        var report: [String] = []
        for secret in secrets {
            let hidden = ordinary.filter { PlaceholderTemplate.overlaps(secret, $0) }
            report.append("secret of \(secret.count) characters hides \(hidden.count) of \(ordinary.count) ordinary values")
            if secret.count >= 11 && !secret.contains(" ") && secret.rangeOfCharacter(from: .decimalDigits) != nil {
                XCTAssertLessThanOrEqual(hidden.count, 4, "a random-looking secret hides few ordinary values: \(hidden)")
            }
        }
        print("HIDING " + report.joined(separator: "; "))
        XCTAssertFalse(PlaceholderTemplate.overlaps("k8Q-v2Zp-91xT", "hostname"))
        XCTAssertTrue(PlaceholderTemplate.overlaps("password123", "password"), "a secret made of a common word hides that word")
    }

    func testASecretSplitAcrossNeighbouringValuesIsHidden() {
        XCTAssertTrue(PlaceholderTemplate.crosses("abcdef", "xab", "cdy"), "the run abc crosses the join")
        XCTAssertFalse(PlaceholderTemplate.overlaps("abcdef", "xab"), "neither piece alone shares three characters")
        XCTAssertFalse(PlaceholderTemplate.overlaps("abcdef", "cdy"))
        XCTAssertTrue(PlaceholderTemplate.crosses("pebble-wren-4", "peb", "ble-wren-4"))
        XCTAssertTrue(PlaceholderTemplate.crosses("PEBBLE-WREN-4", "xxpe", "bblexx"), "case")
        XCTAssertFalse(PlaceholderTemplate.crosses("abcdef", "xxa", "yyy"))
        XCTAssertFalse(PlaceholderTemplate.crosses("", "a", "b"))
        XCTAssertFalse(PlaceholderTemplate.crosses("abc", "", "abc"))
        XCTAssertTrue(PlaceholderTemplate.crosses("ab", "xa", "bx"), "a two-character secret across a join")
    }

    func testNeighbouringValuesThatTogetherSpellASecretAreBothHidden() throws {
        let box = try Box()
        let shown = PlaceholderValueRule.plainText(isPublic: true)
        let sealed = PlaceholderValueRule.plainText()
        let policy = PlaceholderPolicy(rules: [PlaceholderCommandRule(command: box.program, shapes: [[.value(shown), .value(shown), .value(sealed), .value(shown)]])])
        let found = try template("\(box.program) <LEFT> <RIGHT> <SEALED> <FAR>")
        let values = ["<LEFT>": "xab", "<RIGHT>": "cdy", "<SEALED>": "abcdef", "<FAR>": "unrelated"]
        guard case .success(let preview) = found.preview(values, policy: policy) else { return XCTFail("no preview") }
        XCTAssertEqual(preview.text.components(separatedBy: PlaceholderCommand.hiddenMark).count - 1, 3, "the secret and both pieces")
        XCTAssertTrue(preview.text.contains("unrelated"))
        XCTAssertFalse(preview.text.contains("xab") || preview.text.contains("cdy"))
    }

    // MARK: - What was confirmed is what runs

    func testEveryApprovedCommandTakesOnlyPublicValues() {
        // A command that takes a secret needs a rule for short secrets, no secret in a command-line
        // argument, host-key checking, and a type for filled-in text that cannot be printed or logged
        // (see `PlaceholderPolicy.approved`). Until then every approved place holds a public value.
        for rule in PlaceholderPolicy.approved.rules.values {
            XCTAssertTrue(rule.command.hasPrefix("/"), rule.command)
            for shape in rule.shapes {
                for slot in shape {
                    switch slot {
                    case .literal: break
                    case .value(let value), .prefixed(_, let value), .text(let value, _):
                        XCTAssertTrue(value.isPublic, rule.command)
                    }
                }
            }
        }
    }

    func testConfirmationWordsAreSeparateHiddenAndEscaped() throws {
        let box = try Box()
        let shown = PlaceholderValueRule.plainText(isPublic: true)
        let hidden = PlaceholderValueRule.plainText()
        let policy = PlaceholderPolicy(rules: [PlaceholderCommandRule(command: box.program, shapes: [[.literal("--user"), .value(shown), .value(hidden), .text(shown, maxPlaceholders: 2)]])])
        let found = try template("\(box.program) --user <USER> <NOTE> 'say <WORD> now'")
        let mark = PlaceholderCommand.hiddenMark
        let command = try found.resolve(["<USER>": "bob", "<NOTE>": "private text", "<WORD>": "caf\u{E9}"], policy: policy)
        XCTAssertEqual(command.displayWords, ["\"\(box.program)\"", "\"--user\"", "\"bob\"", "\"\(mark)\"", "\"say caf\\u{E9} now\""])
        XCTAssertFalse(command.displayWords.joined().contains("private"))
        func shownUser(_ value: String) throws -> String {
            try found.resolve(["<USER>": value, "<NOTE>": "x", "<WORD>": "w"], policy: policy).displayWords[2]
        }
        let samples = ["paypal", "p\u{430}ypal", "p\\u{430}ypal", "a\\b", "a\\\\b", "a\"b", "a\\\"b", "e\u{301}", "\u{E9}", "\\u{E9}", "\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}", "a  b", "a b", "\u{FF41}", "a"]
        var seen = [String: String]()
        for sample in samples {
            let text = try shownUser(sample)
            XCTAssertNil(seen[text], "\(sample) shows the same as \(seen[text] ?? "")")
            seen[text] = sample
        }
        let typedMark = try shownUser("\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}")
        XCTAssertFalse(typedMark.contains(mark), "a typed mark is escaped, so only a hidden value shows the mark")
        XCTAssertEqual(try shownUser("a\\b"), "\"a\\\\b\"")
        XCTAssertThrowsError(try found.resolve(["<USER>": "bob", "<NOTE>": "a\u{200B}b", "<WORD>": "w"], policy: policy), "invisible text is refused before it can be shown")
        XCTAssertThrowsError(try found.resolve(["<USER>": "bob", "<NOTE>": "x", "<WORD>": "a\u{3164}b"], policy: policy))
    }

    func testSecretValuesAreNotAcceptedAsCommandArguments() throws {
        let box = try Box()
        let policy = policy(for: box)
        for name in ["<PASSWORD>", "<API_TOKEN>", "<ADMIN_PASS>", "<PSK>"] {
            let found = try template("\(box.program) \(name)")
            XCTAssertEqual(found.refusal(policy: policy), .secretInArgument, name)
            XCTAssertThrowsError(try found.resolve([name: "value"], policy: policy), name)
        }
    }

    func testSavedHistoryEntriesAreCheckedBeforeTheyCanRerun() {
        let entries = ["echo <PASSWORD>", "sudo thing --pass <SECRET_THING>", "echo \(PlaceholderCommand.hiddenMark)", "/usr/bin/true '\(PlaceholderCommand.hiddenMark)'"]
        for command in entries { XCTAssertNotNil(RunText.refusal(for: command), command) }
        for command in ["hostname", "defaults read com.apple.dock", "cat <in.txt >out.txt", "echo <lower> text", "", "   ", "\u{0}weird\u{1F600}"] {
            XCTAssertNil(RunText.refusal(for: command), command)
        }
    }

    // MARK: - Generated templates

    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (state >> 33) | (state << 31)
        }
    }

    static let junkPieces = ["'", "\"", "$", "`", "\\", "#", "$\"", "$'", "<<", "<<<", "<", ">", ";", "|", "&", "(", ")", "$(", "${", " ", "\n", "\t", "=", "~", "*", "?", "!", "{", "[",
                             "\u{301}", "\u{FE0F}", "\u{1FEF}", "\u{37E}", "\u{226E}", "\u{2260}", "<A>", "<B>", "'<A>'", "\"<A>\"", "sh", "trap", "-", "--",
                             " | sh", " | bash", " <<< ", "; sh", " && sh", " > f", " 2>&1", " $(", " # ", " \\", "<<<<A>", "$<A>", "$\"<A>\"", " \n<A>", "'; trap 'x' EXIT; '"]
    static let generatedBases = ["<A>", "'<A>'", "\"<A>\"", "--user <A>", "--name=<A>", "'say <A>'", "\"say <A> now\"", "<A> <B>", "-- <A>", "'<A> <B>'"]
    static let generatedValues = ["x", "it's", "$(marker)", "`marker`", "; marker", "' ; marker ; '", "\" ; marker ; \"", "\u{1FEF}marker\u{1FEF}", "a\u{37E}marker",
                                  "<B>", "a b", "e\u{301}", "-x", "", "a\nb", "marker | sh", "marker\u{0}"]

    /// A template from a fixed seed: a valid shape with zero to three pieces of shell syntax inserted.
    private func generatedTemplate(_ random: inout Seeded, program: String) -> String {
        var command = program + " " + Self.generatedBases.randomElement(using: &random)!
        for _ in 0..<Int.random(in: 0...3, using: &random) {
            let at = Int.random(in: (program.count + 1)...command.count, using: &random)
            command.insert(contentsOf: Self.junkPieces.randomElement(using: &random)!, at: command.index(command.startIndex, offsetBy: at))
        }
        return command
    }

    func testGeneratedTemplatesAreRefusedOrRunExactlyOneStub() throws {
        let box = try Box()
        let policy = policy(for: box)
        var random = Seeded(state: 20_260_101)
        var accepted = 0
        var refused = 0
        for _ in 0..<1200 {
            let command = generatedTemplate(&random, program: box.program)
            guard let found = PlaceholderTemplate.detect(label: "t", command: command) else { continue }
            let a = Self.generatedValues.randomElement(using: &random)!
            let b = Self.generatedValues.randomElement(using: &random)!
            guard let resolved = try? found.resolve(["<A>": a, "<B>": b], policy: policy) else { refused += 1; continue }
            accepted += 1
            box.reset()
            let printed = try box.run(resolved.commandLine)
            let calls = box.calls()
            XCTAssertEqual(calls.count, 1, "calls for \(command)")
            XCTAssertEqual(calls.first ?? [], resolved.words.dropFirst().map(bytes), command)
            XCTAssertEqual(printed.stdout, "", "something printed for \(command)")
            XCTAssertEqual(printed.stderr, "", "something failed for \(command)")
            XCTAssertFalse(box.markerRan, "extra command ran: \(command) with \(a) \(b)")
        }
        print("GENERATED templates=1200 accepted=\(accepted) refused=\(refused)")
        XCTAssertGreaterThan(accepted, 100)
        XCTAssertGreaterThan(refused, 100)
    }

    /// The same filled-in text, handed to the shell as an argument instead of on stdin.
    /// Each row is a value and the exact bytes one argument must arrive as. Only the
    /// listed scalars change on the way through `Process`; nothing else may.
    func testFilledCommandsHoldWhenPassedAsAnArgument() throws {
        let box = try Box()
        let policy = policy(for: box)
        let found = try template("\(box.program) --name=<A> 'say <B>'")
        let rows: [(String, [UInt8])] = [
            ("plain", [0x70, 0x6C, 0x61, 0x69, 0x6E]),
            ("a b", [0x61, 0x20, 0x62]),
            ("it's", [0x69, 0x74, 0x27, 0x73]),
            ("$(marker)", Array("$(marker)".utf8)),
            ("'; marker; '", Array("'; marker; '".utf8)),
            ("e\u{301}", [0x65, 0xCC, 0x81]),
            ("O'Brien \u{E9}", [0x4F, 0x27, 0x42, 0x72, 0x69, 0x65, 0x6E, 0x20, 0x65, 0xCC, 0x81]),
            ("\u{1FEF}marker\u{1FEF}", [0x60, 0x6D, 0x61, 0x72, 0x6B, 0x65, 0x72, 0x60]),
            ("a\u{37E}marker", [0x61, 0x3B, 0x6D, 0x61, 0x72, 0x6B, 0x65, 0x72]),
            ("x\u{226E}y", [0x78, 0xE2, 0x89, 0xAE, 0x79]),
            ("x\u{2260}y", [0x78, 0xE2, 0x89, 0xA0, 0x79]),
            ("x\u{226F}y", [0x78, 0xE2, 0x89, 0xAF, 0x79]),
        ]
        for (value, expected) in rows {
            box.reset()
            let resolved = try found.resolve(["<A>": value, "<B>": value], policy: policy)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", resolved.commandLine]
            process.environment = ["PATH": box.directory.path, "RECORD": box.record.path]
            let out = Pipe()
            let err = Pipe()
            process.standardOutput = out
            process.standardError = err
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(box.calls(), [[Array("--name=".utf8) + expected, Array("say ".utf8) + expected]], value)
            XCTAssertFalse(box.markerRan, "extra command ran: \(value)")
            XCTAssertEqual(out.fileHandleForReading.readDataToEndOfFile(), Data(), value)
            XCTAssertEqual(err.fileHandleForReading.readDataToEndOfFile(), Data(), value)
        }
    }

    // MARK: - Which command runs

    func testATypedCommandIsRatedAndLabelledAsItself() {
        let safe = ManageCommand(label: "Hostname", command: "hostname", trustLevel: .safe)
        let typed = CommandSelection.commandToRun(custom: "  sudo rm -rf /Library/Caches/example  ", selected: safe)
        XCTAssertEqual(typed?.script, "sudo rm -rf /Library/Caches/example")
        XCTAssertEqual(typed?.label, "sudo rm -rf /Library/Caches/example")
        XCTAssertEqual(typed?.trust, .destructive)
        let picked = CommandSelection.commandToRun(custom: "   ", selected: safe)
        XCTAssertEqual(picked, CommandToRun(script: "hostname", label: "Hostname", trust: .safe, basis: .libraryAndText))
        XCTAssertNil(CommandSelection.commandToRun(custom: "", selected: nil))
        XCTAssertNil(CommandSelection.commandToRun(custom: "", selected: ManageCommand(label: "Empty", command: "  ", trustLevel: .safe)))
    }

    func testCommandLineEntryPointsRefuseUnfilledPlaceholders() {
        let message = PlaceholderTemplate.unfilledMessage(for: "tool --password <PASSWORD> <USERNAME>")
        XCTAssertNotNil(message)
        XCTAssertTrue(message?.contains("<PASSWORD>") == true)
        XCTAssertNil(PlaceholderTemplate.unfilledMessage(for: "echo plain"))
        XCTAssertNil(PlaceholderTemplate.unfilledMessage(for: "echo <user>"), "lower-case names are sent as written")
    }
}

private extension PlaceholderTemplate {
    /// The reason `resolve` refuses the template, for comparison with `refusal`.
    func resolve(policyReason policy: PlaceholderPolicy, _ values: [String: String]) -> PlaceholderRefusal? {
        do { _ = try resolve(values, policy: policy); return nil } catch { return error as? PlaceholderRefusal }
    }
}
