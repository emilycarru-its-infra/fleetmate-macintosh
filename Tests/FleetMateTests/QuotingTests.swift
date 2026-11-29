import Foundation
import XCTest
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif
@testable import FleetMateCore

/// Escaping and guards work on unicode scalars, so every quote and separator
/// is handled the same with or without a combining mark after it.
final class QuotingTests: XCTestCase {

    private static let marks: [(String, String)] = [
        ("acute", "\u{301}"), ("variation selector", "\u{FE0F}"), ("long solidus overlay", "\u{338}"),
        ("zero width joiner", "\u{200D}"), ("enclosing keycap", "\u{20E3}"), ("skin tone", "\u{1F3FD}"),
    ]

    /// Texts that must reach the shell as exactly the same bytes.
    private static var shellInputs: [String] {
        var inputs = [
            "", "plain", "it's", "'", "''", "'a'", "O'Brien \u{E9}", "e\u{301} no quote",
            "$(true)", "`true`", "a\\b", "\\'", "line one\nline two", "tab\tseparated",
            "x'; true; echo '", "a\"b", "$HOME ${HOME}",
        ]
        for (_, mark) in marks {
            inputs.append("a'" + mark + "b")
            inputs.append("'" + mark)
            inputs.append("x'" + mark + "; true; '" + mark + "y")
            inputs.append("\"" + mark + "$(true)")
            inputs.append("`" + mark + "true`")
            inputs.append("\\" + mark + "'")
        }
        return inputs
    }

    /// Runs `command` in /bin/sh and returns each NUL-terminated argument that
    /// `/usr/bin/printf '%s\0' ...` printed, as raw bytes.
    private func shellArguments(_ command: String) throws -> [[UInt8]] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // The script goes in on stdin so the bytes reach the shell as written.
        process.arguments = ["-s"]
        let input = Pipe()
        let out = Pipe()
        process.standardInput = input
        process.standardOutput = out
        process.standardError = Pipe()
        try process.run()
        input.fileHandleForWriting.write(Data(command.utf8))
        try input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        var arguments: [[UInt8]] = []
        var current: [UInt8] = []
        for byte in data {
            if byte == 0 { arguments.append(current); current = [] } else { current.append(byte) }
        }
        XCTAssertTrue(current.isEmpty, "output must end with a NUL")
        return arguments
    }

    private func assertRoundTrips(_ quote: (String) -> String, file: StaticString = #filePath, line: UInt = #line) throws {
        for input in Self.shellInputs {
            let got = try shellArguments("/usr/bin/printf '%s\\0' " + quote(input))
            XCTAssertEqual(got, [Array(input.utf8)], "bytes differ for \(input.unicodeScalars.map { String($0.value, radix: 16) })",
                           file: file, line: line)
        }
    }

    // MARK: - Shell, single quotes

    func testSharedShellQuoteReachesTheShellUnchanged() throws {
        try assertRoundTrips(Quoting.shellSingleQuoted)
    }

    func testEveryShellQuotingSiteReachesTheShellUnchanged() throws {
        try assertRoundTrips(AgentBrief.shellQuote)
        try assertRoundTrips(FleetMateCommandLine.quote)
        try assertRoundTrips(CommandRunner.shellSingleQuoted)
        try assertRoundTrips(RemoteSessionLauncher.shellSingleQuoted)
        try assertRoundTrips(AzeGraphTransport.shellSingleQuote)
    }

    func testSshCommandLineQuotesUserAndKey() throws {
        for (_, mark) in Self.marks {
            let launcher = RemoteSessionLauncher(sshKeyPath: "/keys/it's" + mark + "/id", sshUser: "o'" + mark + "u")
            let line = launcher.sshCommandLine(address: "host")
            let words = try shellArguments("for w in " + line.replacingOccurrences(of: "ssh ", with: "", options: .anchored)
                                           + "; do /usr/bin/printf '%s\\0' \"$w\"; done")
            XCTAssertTrue(words.contains(Array(("o'" + mark + "u@host").utf8)))
            XCTAssertTrue(words.contains(Array(("/keys/it's" + mark + "/id").utf8)))
        }
    }

    func testPlainTextComesOutAsBefore() {
        XCTAssertEqual(Quoting.shellSingleQuoted("it's"), #"'it'\''s'"#)
        XCTAssertEqual(Quoting.shellSingleQuoted("plain"), "'plain'")
        XCTAssertEqual(Quoting.shellSingleQuoted(""), "''")
        XCTAssertEqual(Quoting.shellSingleQuoted("O'Brien \u{E9}"), #"'O'\''Brien é'"#)
    }

    // MARK: - Queries

    private func apostropheCount(_ text: String) -> Int { text.unicodeScalars.filter { $0 == "'" }.count }

    func testQueryEscapingDoublesEveryApostrophe() {
        for (name, mark) in Self.marks {
            let input = "a'" + mark + "b' or '" + mark + "x"
            let expected = "a''" + mark + "b'' or ''" + mark + "x"
            XCTAssertEqual(Array(Quoting.doublingApostrophes(input).unicodeScalars), Array(expected.unicodeScalars), name)
            XCTAssertEqual(Array(ODataFilter.literal(input).unicodeScalars), Array(("'" + expected + "'").unicodeScalars), name)
            let equals = ODataFilter.equals("serialNumber", input)
            XCTAssertEqual(apostropheCount(equals), apostropheCount("serialNumber eq '" + expected + "'"), name)
            let audit = DirectoryAuditQuery.filter(target: nil, activity: input, days: 0)
            XCTAssertEqual(audit.map { Array($0.unicodeScalars) }, Array(("activityDisplayName eq '" + expected + "'").unicodeScalars), name)
        }
        XCTAssertEqual(Quoting.doublingApostrophes("O'Brien"), "O''Brien")
        XCTAssertEqual(Quoting.doublingApostrophes("no quote \u{E9}\u{301}"), "no quote \u{E9}\u{301}")
        XCTAssertEqual(Quoting.doublingApostrophes(""), "")
    }

    func testWiqlEscapingDoublesEveryApostrophe() throws {
        let config = FleetMateConfig()
        let service = AzureDevOpsService(config: config, sessionConfiguration: StubURLProtocol.sessionConfiguration())
        for (name, mark) in Self.marks {
            let input = "a'" + mark + "b"
            XCTAssertEqual(Array(service.escapeWiql(input).unicodeScalars), Array(("a''" + mark + "b").unicodeScalars), name)
        }
    }

    // MARK: - JavaScript

    func testJavaScriptStringKeepsApostrophesInside() {
        for (name, mark) in Self.marks {
            let literal = Quoting.javaScriptString("a'" + mark + "+alert(1)+'" + mark)
            let body = Array(literal.unicodeScalars.dropFirst().dropLast())
            var previous: Unicode.Scalar?
            for scalar in body {
                if scalar == "'" || scalar == "\"" { XCTAssertEqual(previous, "\\", "\(name): unescaped quote") }
                previous = (previous == "\\" && scalar == "\\") ? nil : scalar
            }
        }
        XCTAssertEqual(Quoting.javaScriptString("plain@example.test"), "\"plain@example.test\"")
    }

    #if canImport(JavaScriptCore)
    func testJavaScriptStringEvaluatesToTheOriginalText() throws {
        let context = try XCTUnwrap(JSContext())
        let inputs = Self.shellInputs + ["a\u{2028}b\u{2029}c", "</script>", "\u{0}x", "o'neil@example.test"]
        for input in inputs {
            let value = try XCTUnwrap(context.evaluateScript(Quoting.javaScriptString(input)))
            XCTAssertNil(context.exception)
            let result = try XCTUnwrap(value.toString())
            XCTAssertEqual(Array(result.unicodeScalars), Array(input.unicodeScalars))
        }
    }
    #endif

    // MARK: - AppleScript, HTML, multipart, paths

    func testAppleScriptContentsEscapesEveryQuoteAndBackslash() {
        for (name, mark) in Self.marks {
            let input = "a\"" + mark + "b\\" + mark + "c"
            let expected = "a\\\"" + mark + "b\\\\" + mark + "c"
            XCTAssertEqual(Array(RemoteSessionLauncher.appleScriptEscaped(input).unicodeScalars), Array(expected.unicodeScalars), name)
        }
        XCTAssertEqual(RemoteSessionLauncher.appleScriptEscaped("ssh 'x' \"y\""), "ssh 'x' \\\"y\\\"")
    }

    func testHtmlEscaping() {
        for (name, mark) in Self.marks {
            let escaped = Quoting.htmlEscaped("<" + mark + "\"" + mark + "'" + mark + "&" + mark)
            XCTAssertEqual(Array(escaped.unicodeScalars), Array(("&lt;" + mark + "&quot;" + mark + "&#39;" + mark + "&amp;" + mark).unicodeScalars), name)
            XCTAssertEqual(Array(TdxFeedReplyRequest(text: "\"" + mark).body.unicodeScalars), Array(("&quot;" + mark).unicodeScalars), name)
        }
        XCTAssertEqual(Quoting.htmlEscaped("a < b && \"c\""), "a &lt; b &amp;&amp; &quot;c&quot;")
    }

    func testTitleLinkCopyEscapesAttributeAndText() throws {
        let value = try XCTUnwrap(TitleLinkCopy(title: "It's \"quoted\"\u{301}", link: "https://example.invalid/a"))
        XCTAssertEqual(value.html, "<a href=\"https://example.invalid/a\">It&#39;s &quot;quoted&quot;\u{301}</a>")
    }

    func testBackslashingAndRemoval() {
        for (name, mark) in Self.marks {
            XCTAssertEqual(Array(Quoting.backslashing(["\\", "\""], in: "a\"" + mark + "\\" + mark).unicodeScalars),
                           Array(("a\\\"" + mark + "\\\\" + mark).unicodeScalars), name)
            XCTAssertEqual(Array(Quoting.removing(["\""], from: "a\"" + mark + "b").unicodeScalars), Array(("a" + mark + "b").unicodeScalars), name)
        }
    }

    func testSegmentsSplitByScalar() {
        XCTAssertEqual(Quoting.segments("a/b/c", separatedBy: "/"), ["a", "b", "c"])
        XCTAssertEqual(Quoting.segments("../\u{301}x", separatedBy: "/"), ["..", "\u{301}x"])
    }

    func testPlainLocalPathGuards() {
        for (name, mark) in Self.marks {
            XCTAssertFalse(RepoDiscovery.isPlainLocalPath("a\\" + mark + "b"), name)
            XCTAssertFalse(RepoDiscovery.isPlainLocalPath("~" + mark + "/x"), name)
            XCTAssertFalse(RepoDiscovery.isPlainLocalPath("a$" + mark + "(b)"), name)
            XCTAssertFalse(RepoDiscovery.isPlainLocalPath("a%" + mark + "b"), name)
            XCTAssertFalse(RepoDiscovery.isPlainLocalPath("file:" + mark + "/x"), name)
        }
        XCTAssertTrue(RepoDiscovery.isPlainLocalPath("projects/caf\u{E9}/app"))
    }

    func testInboxScopeRefusesPathSeparators() {
        for (name, mark) in Self.marks {
            XCTAssertNil(TicketInboxScope(ticketEndpoint: "https://tickets.example.invalid/api", personUid: "../" + mark + "x"), name)
            XCTAssertNil(TicketInboxScope(ticketEndpoint: "https://tickets.example.invalid/api", personUid: "a\\" + mark + "x"), name)
        }
        XCTAssertNotNil(TicketInboxScope(ticketEndpoint: "https://tickets.example.invalid/api", personUid: "abc-123"))
    }

    // MARK: - Guards

    private static let guardMarks = ["", "\u{301}", "\u{338}", "\u{FE0F}"]

    func testRelativeApiPathGuard() {
        for mark in Self.guardMarks {
            for bad in ["/x", "/" + mark + "x", "https:" + mark + "//host/x", "a:" + mark + "//b", "a/../b", "a/.." + mark + "/b",
                        "../" + mark + "x", "a/./b", "a/." + mark + "/b", ".." + mark] {
                XCTAssertFalse(InventoryApi.isRelativeApiPath(bad), bad)
            }
        }
        for good in ["hardware/12", "hardware?search=caf\u{E9}", "users/cafe\u{301}/files", "a.b/c..d"] {
            XCTAssertTrue(InventoryApi.isRelativeApiPath(good), good)
        }
    }

    func testRootedRequestPathGuard() {
        let leading = ["\u{301}", "\u{338}", "\u{FE0F}", "\u{200D}", "\u{AD}"]
        for mark in Self.guardMarks {
            XCTAssertTrue(AzureDevOpsService.isRootedRequestPath("/" + mark + "_apis/x"))
            XCTAssertFalse(AzureDevOpsService.isRootedRequestPath("//" + mark + "host/x"))
            XCTAssertFalse(AzureDevOpsService.isRootedRequestPath("/" + mark + "/" + mark + "host"))
            XCTAssertFalse(AzureDevOpsService.isRootedRequestPath("x" + mark))
        }
        for mark in leading {
            XCTAssertFalse(AzureDevOpsService.isRootedRequestPath(mark + "/_apis/x"), "leading mark before a slash")
            XCTAssertFalse(AzureDevOpsService.isRootedRequestPath(mark + "//host/x"), "leading mark before two slashes")
            XCTAssertFalse(AzureDevOpsService.isRootedRequestPath(mark + "x"))
            XCTAssertFalse(AzureDevOpsService.isRootedRequestPath("/" + mark + "/host"), "mark between slashes")
            XCTAssertFalse(AzureDevOpsService.isRootedRequestPath("/" + mark + "/" + mark))
        }
        XCTAssertFalse(AzureDevOpsService.isRootedRequestPath(""))
        XCTAssertTrue(AzureDevOpsService.isRootedRequestPath("/_apis/caf\u{E9}"))
        XCTAssertTrue(AzureDevOpsService.isRootedRequestPath("/org/_apis/wit/wiql?api-version=7.0"))
    }

    func testAdminAccountCommandsRefuseAnEmptyAccount() {
        XCTAssertNil(LocalAdminCommand.find(account: ""))
        XCTAssertNil(LocalAdminCommand.sshdConfig(account: ""))
        XCTAssertEqual(LocalAdminCommand.sshdConfig(account: "admin"), "cat /etc/ssh/sshd_config | grep 'admin'")
    }

    func testPlainLocalPathGuardPlainAndWithMarks() {
        for mark in Self.guardMarks {
            for bad in ["a\\b", "~/x", "~" + mark + "/x", "a$b", "a$" + mark + "b", "a%b", "a%" + mark + "b", "//host/x",
                        "/" + mark + "/host/x", "//" + mark + "host", "file:/x", "file:" + mark + "/x", "vscode-remote:" + mark + "x",
                        "a\u{0}" + mark] {
                XCTAssertFalse(RepoDiscovery.isPlainLocalPath(bad), bad)
            }
        }
        for good in ["/Users/me/caf\u{E9}", "projects/cafe\u{301}/app", "a/b:c", "/Users/me/app"] {
            XCTAssertTrue(RepoDiscovery.isPlainLocalPath(good), good)
        }
    }

    func testStrippingMarksKeepsLetters() {
        XCTAssertEqual(Quoting.strippingMarks("caf\u{E9}/x:"), "caf\u{E9}/x:")
        XCTAssertEqual(Quoting.strippingMarks("a\u{301}/\u{338}:\u{FE0F}"), "a/:")
        XCTAssertTrue(Quoting.hasPrefix("/\u{301}x", "/"))
        XCTAssertTrue(Quoting.contains("a:\u{301}//", "//"))
        XCTAssertFalse(Quoting.contains("a:\u{301}//", "://"))
    }

    // MARK: - Remote command

    /// Run the command with a stub `defaults` first on the PATH and read back its arguments.
    func testClientIdentifierReachesTheShellUnchanged() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("stub-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stub = directory.appendingPathComponent("defaults")
        try "#!/bin/sh\nshift 2\n/usr/bin/printf '%s\\0' \"$@\"\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        for input in Self.shellInputs where !input.isEmpty {
            let command = "PATH=" + Quoting.shellSingleQuoted(directory.path) + ":$PATH; " + ManagedInstallsCommand.setClientIdentifier(input)
            XCTAssertEqual(try shellArguments(command), [Array("ClientIdentifier".utf8), Array(input.utf8)], input)
        }
        XCTAssertEqual(ManagedInstallsCommand.setClientIdentifier("site/Lab"),
                       "defaults write /Library/Preferences/ManagedInstalls ClientIdentifier 'site/Lab'")
    }

    // MARK: - Channels

    /// Further values, run on every channel.
    private static let channelValues: [String] = [
        "\u{1FEF}", "\u{37E}", "\u{226E}", "\u{2260}", "\u{226F}",
        "a\u{1FEF}marker\u{1FEF}b", "a\u{37E}marker\u{37E}b", "a\u{37E} marker #", "\u{1FEF}marker\u{1FEF}",
        "x\u{1FEF}$(marker)", "p'\u{1FEF}marker\u{37E}'q", "\"\u{1FEF}marker\u{1FEF}\"", "plain", "O'Brien",
    ]

    /// The text as a process receives it when it is passed as an argument.
    private static func afterArgumentConversion(_ text: String) -> String {
        Quoting.replacing("\u{37E}", in: Quoting.replacing("\u{1FEF}", in: text, with: "`"), with: ";")
    }

    private struct Sandbox {
        let directory: URL
        var marker: URL { directory.appendingPathComponent("marker.ran") }
    }

    private func makeSandbox() throws -> Sandbox {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("chan-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stub = directory.appendingPathComponent("marker")
        try "#!/bin/sh\n/usr/bin/touch \"$(dirname \"$0\")/marker.ran\"\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        return Sandbox(directory: directory)
    }

    private enum Channel { case stdin, argument, twoShellsStdin }

    private func run(_ command: String, via channel: Channel, in sandbox: Sandbox) throws -> [[UInt8]] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.environment = ["PATH": sandbox.directory.path + ":/usr/bin:/bin"]
        let input = Pipe()
        let out = Pipe()
        switch channel {
        case .stdin: process.arguments = ["-s"]
        case .twoShellsStdin: process.arguments = ["-c", "/bin/sh -s"]
        case .argument: process.arguments = ["-c", command]
        }
        process.standardInput = input
        process.standardOutput = out
        process.standardError = Pipe()
        try process.run()
        if channel != .argument { input.fileHandleForWriting.write(Data(command.utf8)) }
        try input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        var arguments: [[UInt8]] = []
        var current: [UInt8] = []
        for byte in data {
            if byte == 0 { arguments.append(current); current = [] } else { current.append(byte) }
        }
        return arguments
    }

    /// `quotedWords` build the shell text; each returns the words that must
    /// arrive as arguments, in order, for the given value.
    private func assertChannels(_ build: (String) -> String, expectedWords: (String) -> [String],
                                file: StaticString = #filePath, line: UInt = #line) throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.directory) }
        for value in Self.channelValues {
            let command = "/usr/bin/printf '%s\\0' " + build(value)
            for channel in [Channel.stdin, .twoShellsStdin, .argument] {
                try? FileManager.default.removeItem(at: sandbox.marker)
                let got = try run(command, via: channel, in: sandbox)
                let words = expectedWords(value)
                let expected = channel == .argument ? words.map { Self.afterArgumentConversion($0) } : words
                XCTAssertEqual(got, expected.map { Array($0.utf8) }, "\(channel) \(value.unicodeScalars.map { String($0.value, radix: 16) })",
                               file: file, line: line)
                XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.marker.path), "extra command ran: \(channel) \(value)",
                               file: file, line: line)
            }
        }
    }

    func testSingleQuotedWordsStayOneArgumentOnEveryChannel() throws {
        try assertChannels({ Quoting.shellSingleQuoted($0) }, expectedWords: { [$0] })
    }

    func testClientIdentifierStaysOneArgumentOnEveryChannel() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.directory) }
        let stub = sandbox.directory.appendingPathComponent("defaults")
        try "#!/bin/sh\nshift 2\n/usr/bin/printf '%s\\0' \"$@\"\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        for value in Self.channelValues {
            let command = ManagedInstallsCommand.setClientIdentifier(value)
            for channel in [Channel.stdin, .twoShellsStdin, .argument] {
                try? FileManager.default.removeItem(at: sandbox.marker)
                let got = try run(command, via: channel, in: sandbox)
                let expected = channel == .argument ? Self.afterArgumentConversion(value) : value
                XCTAssertEqual(got, [Array("ClientIdentifier".utf8), Array(expected.utf8)], "\(channel) \(value.unicodeScalars.map { String($0.value, radix: 16) })")
                XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.marker.path), "extra command ran: \(channel)")
            }
        }
    }

    func testFindAdminAccountStaysOneArgumentOnEveryChannel() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.directory) }
        for name in ["grep"] {
            let stub = sandbox.directory.appendingPathComponent(name)
            try "#!/bin/sh\n/usr/bin/printf '%s\\0' \"$@\"\n".write(to: stub, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        }
        for name in ["ls", "dscl", "cat"] {
            let stub = sandbox.directory.appendingPathComponent(name)
            try "#!/bin/sh\nexit 0\n".write(to: stub, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        }
        for value in Self.channelValues {
            for channel in [Channel.stdin, .argument] {
                try? FileManager.default.removeItem(at: sandbox.marker)
                let expected = channel == .argument ? Self.afterArgumentConversion(value) : value
                let find = try run(try XCTUnwrap(LocalAdminCommand.find(account: value)), via: channel, in: sandbox)
                XCTAssertEqual(find, [Array(expected.utf8), Array(expected.utf8)], "\(channel)")
                let config = try run(try XCTUnwrap(LocalAdminCommand.sshdConfig(account: value)), via: channel, in: sandbox)
                XCTAssertEqual(config, [Array(expected.utf8)], "\(channel)")
                XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.marker.path), "extra command ran: \(channel)")
            }
        }
    }
}
