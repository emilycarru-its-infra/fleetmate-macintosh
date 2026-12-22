import AppKit
import Combine
import CoreGraphics
@testable import FleetMateCore
import SwiftUI
import XCTest
@testable import FleetMateApp

/// What one keystroke in a comment or reply costs.
///
/// Typing in Add Comment fell behind the keyboard on a ticket with a long
/// activity feed. Measured in the real ticket screen with 150 feed entries, a
/// keystroke cost about 32 ms of main-thread time in a debug build, and about
/// 40 ms with a long comment, from two causes that each scaled with the feed:
///
/// - every keystroke converted the text to the draft and published it, a
///   SwiftUI change inside the scrolling activity, so the feed was laid out
///   again;
/// - the text views used TextKit 2, which adds a subview per laid-out line on
///   every keystroke, and each added subview made the hosting view update its
///   whole graph.
///
/// With both fixed a keystroke costs about 1 ms however long the feed. These
/// tests fail when either comes back: the counts directly, and the time per
/// keystroke against a budget well under one frame.
@MainActor
final class ComposerTypingCostTests: XCTestCase {

    // MARK: Without a window

    func testEditorsUseTextKitOne() {
        XCTAssertNil(RichTextEditor.makeTextView().textLayoutManager)
        XCTAssertNotNil(RichTextEditor.makeTextView().layoutManager)
        XCTAssertNil(MarkdownEditor.makeTextView().textLayoutManager)
        XCTAssertNotNil(MarkdownEditor.makeTextView().layoutManager)
    }

    /// A keystroke hands the host a way to read the body; nothing is converted
    /// until the host asks.
    func testRichKeystrokesConvertNothingUntilAsked() {
        var reads = 0
        var deferred: [(() -> TdxRichBody, Bool)] = []
        var eager = 0
        let editor = RichTextEditor(
            initial: NSAttributedString(), generation: 0, baseSize: 13, handle: RichEditorHandle(),
            hooks: EditorHooks(accessibilityLabel: "Comment"),
            onDeferredChange: { read, visible in deferred.append(({ reads += 1; return read() }, visible)) }
        ) { _ in eager += 1 }
        let textView = RichTextEditor.makeTextView()
        let coordinator = editor.makeCoordinator()
        coordinator.parent = editor
        coordinator.textView = textView
        textView.delegate = coordinator
        textView.isEditable = true

        for character in " typing fast" {
            textView.insertText(String(character), replacementRange: textView.selectedRange())
        }

        XCTAssertEqual(eager, 0)
        XCTAssertEqual(deferred.count, 12)
        XCTAssertEqual(reads, 0)
        XCTAssertFalse(deferred[0].1, "a lone space is not text")
        XCTAssertTrue(deferred[1].1)
        XCTAssertTrue(deferred.last!.0().plainText.hasSuffix("typing fast"))
        XCTAssertEqual(reads, 1)
    }

    // MARK: In a window

    private func requireWindowServer() throws {
        guard CGSessionCopyCurrentDictionary() != nil else {
            throw XCTSkip("Needs a login session with a window server")
        }
    }

    private func spin(_ seconds: TimeInterval = 0) {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(seconds))
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView, where match: (T) -> Bool) -> T? {
        if let found = view as? T, match(found) { return found }
        for sub in view.subviews { if let found = find(type, in: sub, where: match) { return found } }
        return nil
    }

    private func window(showing view: some View, size: NSSize) -> (NSWindow, NSHostingView<AnyView>) {
        let host = NSHostingView(rootView: AnyView(view.frame(width: size.width, height: size.height)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        return (window, host)
    }

    /// Type `count` keys into the editor labelled `label`, and return each
    /// keystroke's main-thread time in milliseconds: the key event, the run
    /// loop pass that follows it, layout and display.
    private func type(_ count: Int, into label: String, window: NSWindow, host: NSView,
                      start: Int = 0) throws -> [Double] {
        let textView = try XCTUnwrap(find(NSTextView.self, in: host) { $0.accessibilityLabel() == label })
        window.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        spin()
        var costs: [Double] = []
        for index in 0..<count {
            let key = String(UnicodeScalar(UInt8(97 + (start + index) % 26)))
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0))
            let started = CACurrentMediaTime()
            window.sendEvent(event)
            spin()
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            costs.append((CACurrentMediaTime() - started) * 1000)
        }
        return costs
    }

    private func median(_ values: [Double]) -> Double {
        let sorted = values.dropFirst(5).sorted()
        return sorted[sorted.count / 2]
    }

    private func draft(paragraphs: Int) -> String {
        let blocks = (0..<paragraphs).map { index in
            TdxRichBody.Block.paragraph(TdxRichBody.finalizeRuns([TdxRichBody.Run(
                "Paragraph \(index): the queue stops after each job and needs a restart before the next one runs.")]))
        }
        return TdxComposerBody.draft(from: TdxRichBody(blocks: blocks))
    }

    private func withEditorMode(_ mode: TdxRichBody.EditMode, _ body: () throws -> Void) rethrows {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: TicketBodyEditor.modeKey)
        defaults.set(mode.rawValue, forKey: TicketBodyEditor.modeKey)
        defer { defaults.set(saved, forKey: TicketBodyEditor.modeKey) }
        try body()
    }

    /// Forty keystrokes into a written comment publish nothing until typing
    /// pauses; then the draft is published once, whole.
    func testTypingPublishesOncePerPauseNotPerKeystroke() throws {
        try requireWindowServer()
        for mode in TdxRichBody.EditMode.allCases {
            try withEditorMode(mode) {
                let model = CommentDraftModel()
                model.saveDelay = .seconds(60)
                model.save = { _, _ in }
                model.text = draft(paragraphs: 3)
                let changesBefore = model.changeCount
                var willChange = 0
                let watch = model.objectWillChange.sink { willChange += 1 }
                defer { watch.cancel() }
                let (window, host) = window(showing: CommentComposerEditor(model: model, focusRequested: .constant(false)),
                                            size: NSSize(width: 700, height: 200))
                defer { window.close() }
                for _ in 0..<10 { spin(0.01) }

                _ = try type(40, into: "Comment", window: window, host: host)

                XCTAssertEqual(model.changeCount, changesBefore, "\(mode): a keystroke published the draft")
                XCTAssertEqual(willChange, 0, "\(mode): a keystroke changed what SwiftUI observes")
                XCTAssertTrue(model.isTyping(), "\(mode): typing should hold automatic refreshes")

                // Posting reads the draft through `currentText`, which brings it up to date.
                let posted = model.currentText
                XCTAssertEqual(model.changeCount, changesBefore + 1)
                XCTAssertTrue(TdxComposerBody.body(fromDraft: posted).plainText.hasSuffix("abcdefghijklmnopqrstuvwxyzabcdefghijklmn"),
                              "\(mode): \(TdxComposerBody.body(fromDraft: posted).plainText)")
            }
        }
    }

    /// The Post button follows the draft becoming written at once, not after
    /// a pause; and a pause publishes what was typed since.
    func testFirstKeystrokeEnablesPostingAndAPausePublishes() throws {
        try requireWindowServer()
        ComposerLiveState.pauseDelay = 0.05
        defer { ComposerLiveState.pauseDelay = 0.3 }
        let model = CommentDraftModel()
        model.saveDelay = .seconds(60)
        model.save = { _, _ in }
        var hasTextChanges: [Bool] = []
        model.onHasTextChange = { hasTextChanges.append($0) }
        let (window, host) = window(showing: CommentComposerEditor(model: model, focusRequested: .constant(false)),
                                    size: NSSize(width: 700, height: 200))
        defer { window.close() }
        for _ in 0..<10 { spin(0.01) }

        _ = try type(1, into: "Comment", window: window, host: host)
        XCTAssertEqual(hasTextChanges, [true])
        XCTAssertTrue(model.hasText)
        _ = try type(9, into: "Comment", window: window, host: host, start: 1)
        XCTAssertEqual(model.changeCount, 1)

        for _ in 0..<20 { spin(0.01) }
        XCTAssertEqual(model.changeCount, 2)
        XCTAssertEqual(TdxComposerBody.body(fromDraft: model.text).plainText, "abcdefghij")
    }

    /// Text loaded from outside, as when another ticket is opened, replaces
    /// typing still waiting for a pause; the pause must not write it back.
    func testLoadingANewDraftDropsPendingTyping() throws {
        try requireWindowServer()
        ComposerLiveState.pauseDelay = 0.05
        defer { ComposerLiveState.pauseDelay = 0.3 }
        let model = CommentDraftModel()
        model.saveDelay = .seconds(60)
        model.save = { _, _ in }
        model.text = draft(paragraphs: 1)
        let (window, host) = window(showing: CommentComposerEditor(model: model, focusRequested: .constant(false)),
                                    size: NSSize(width: 700, height: 200))
        defer { window.close() }
        for _ in 0..<10 { spin(0.01) }

        _ = try type(5, into: "Comment", window: window, host: host)
        model.text = "Another ticket's draft"
        for _ in 0..<20 { spin(0.01) }

        XCTAssertEqual(model.text, "Another ticket's draft")
    }

    /// A reply works the same way: nothing per keystroke, and reading the
    /// draft to post it brings it up to date.
    func testReplyTypingPublishesWhenRead() throws {
        try requireWindowServer()
        let store = ReplyDraftStore()
        store.saveDelay = .seconds(60)
        store.save = { _, _ in }
        store[7] = FeedReplyDraft(text: "Thanks")
        let model = store.model(for: 7)
        var willChange = 0
        let watch = model.objectWillChange.sink { willChange += 1 }
        defer { watch.cancel() }
        let composer = ObservedReplyDraft(model: model, store: store) { draft in
            FeedReplyComposer(parentAuthor: "Someone", parentIsPrivate: false, draft: draft, commit: model.editor,
                              focusRequested: .constant(false), isPosting: false, uploadProgress: nil,
                              onPost: {}, onCancel: {})
        }
        let (window, host) = window(showing: composer, size: NSSize(width: 700, height: 300))
        defer { window.close() }
        for _ in 0..<10 { spin(0.01) }

        _ = try type(20, into: "Reply to Someone", window: window, host: host)
        XCTAssertEqual(willChange, 0)
        XCTAssertTrue(store.isTyping())

        let posted = try XCTUnwrap(store[7])
        XCTAssertEqual(TdxComposerBody.body(fromDraft: posted.text).plainText, "Thanksabcdefghijklmnopqrst")
    }

    // MARK: In the ticket screen

    private static let ticketId = 4242

    private func json(_ object: Any) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func ticket(_ id: Int) -> [String: Any] {
        ["ID": id, "Title": "Queue stops after each job", "Description": "<p>The queue stops after each job.</p>",
         "StatusID": 1, "StatusName": "Open", "PriorityID": 1, "PriorityName": "Medium",
         "CreatedDate": "2026-12-01T10:00:00Z", "ModifiedDate": "2026-12-02T10:00:00Z",
         "RequestorName": "Requestor", "ResponsibleFullName": "Technician", "ResponsibleGroupName": "Group"]
    }

    private func feed(_ count: Int) -> [[String: Any]] {
        (0..<count).map { index in
            let replies: [[String: Any]] = (0..<2).map { reply in
                ["ID": 100_000 + index * 10 + reply, "Body": "<p>Reply \(reply) to update \(index).</p>",
                 "IsPrivate": false, "CreatedDate": "2026-12-01T10:00:00Z", "CreatedFullName": "Person \(reply)",
                 "ItemType": 9, "ItemID": Self.ticketId, "RepliesCount": 0]
            }
            return ["ID": 1_000 + index,
                    "Body": "<p>Update \(index): cleared <b>three</b> stuck jobs.</p><ul><li>Restarted the service</li><li>Updated the driver</li></ul><p>Will check again tomorrow.</p>",
                    "IsPrivate": index % 3 == 0, "CreatedDate": "2026-12-01T10:00:00Z",
                    "CreatedFullName": "Person \(index % 5)", "ItemType": 9, "ItemID": Self.ticketId,
                    "Replies": replies, "RepliesCount": replies.count]
        }
    }

    /// Milliseconds a keystroke may take. A development Mac measures about 1;
    /// hosted CI runners have measured 5 to 12 for the same code, so they get
    /// more room, still under the 32 to 43 a Mac took before typing was split
    /// from the feed.
    private static let keystrokeBudget: Double =
        ProcessInfo.processInfo.environment["CI"] == nil ? 8 : 24

    /// The whole ticket screen, with a long feed and a long comment: a
    /// keystroke stays well under one frame, and the draft still reaches disk.
    func testATicketScreenKeystrokeStaysUnderBudget() throws {
        try requireWindowServer()
        for mode in TdxRichBody.EditMode.allCases {
            try withEditorMode(mode) {
                let list = [ticket(Self.ticketId)] + (1..<40).map { ticket(5_000 + $0) }
                TicketScreenStubProtocol.routes = [
                    ("/auth/loginadmin", "\"stub-token\""),
                    ("/tickets/\(Self.ticketId)/feed", json(feed(150))),
                    ("/tickets/search", json(list)),
                    ("/tickets/\(Self.ticketId)", json(ticket(Self.ticketId))),
                ]
                UnsentDraftStore.setComment(draft(paragraphs: 40), ticketId: Self.ticketId)
                defer { UnsentDraftStore.setComment("", ticketId: Self.ticketId) }

                var config = FleetMateConfig()
                config.tdxBaseUrl = "https://tdx.example.edu/TDWebApi"
                config.tdxTicketingAppId = 115
                config.tdxAppId = 115
                config.tdxAuthMethod = .serviceAccount
                config.tdxBeid = "test-beid"
                config.tdxWebServicesKey = "test-key"
                let session = URLSessionConfiguration.ephemeral
                session.protocolClasses = [TicketScreenStubProtocol.self]
                let appState = AppState()
                appState.config = config
                appState.tdxService = TdxService(config: config, sessionConfiguration: session)
                appState.cachedTickets = try JSONDecoder().decode([TdxTicket].self, from: Data(json(list).utf8))
                appState.navigateToTicketId = Self.ticketId

                let (window, host) = window(showing: TicketsView().environmentObject(appState),
                                            size: NSSize(width: 1600, height: 1200))
                defer { window.close() }
                let deadline = Date().addingTimeInterval(60)
                var feedShown = false
                while Date() < deadline, !feedShown {
                    spin(0.05)
                    host.layoutSubtreeIfNeeded()
                    feedShown = find(NSTextView.self, in: host) { $0.accessibilityLabel() == "Comment" } != nil
                        && TicketScreenStubProtocol.served.contains { $0.hasSuffix("/feed") }
                }
                XCTAssertTrue(feedShown, "\(mode): the ticket and its activity never loaded")
                // Let the feed render before measuring.
                for _ in 0..<50 { spin(0.02); host.layoutSubtreeIfNeeded() }

                let costs = try type(40, into: "Comment", window: window, host: host)
                let typical = median(costs)
                print(String(format: "MEASURE ticket screen %@ keystroke median=%.2fms max=%.2fms (was ~32-43ms)",
                             mode.rawValue, typical, costs.max() ?? 0))
                XCTAssertLessThan(typical, Self.keystrokeBudget, "\(mode): a keystroke in the ticket screen costs \(typical) ms")

                // The pause publishes and the draft model saves it under this ticket.
                let saved = Date().addingTimeInterval(5)
                while Date() < saved,
                      !(UnsentDraftStore.comment(ticketId: Self.ticketId).map {
                          TdxComposerBody.body(fromDraft: $0).plainText.hasSuffix("abcdefghijklmn") } ?? false) {
                    spin(0.05)
                }
                let stored = UnsentDraftStore.comment(ticketId: Self.ticketId).map { TdxComposerBody.body(fromDraft: $0).plainText }
                XCTAssertTrue(stored?.hasSuffix("abcdefghijklmnopqrstuvwxyzabcdefghijklmn") == true, "\(mode): \(stored ?? "nothing saved")")
            }
        }
    }
}

/// Answers the ticket screen's requests from a fixed table, so it runs its
/// real loading code without a network.
final class TicketScreenStubProtocol: URLProtocol {
    nonisolated(unsafe) static var routes: [(String, String)] = [] {
        didSet { served = [] }
    }
    /// Paths answered so far.
    nonisolated(unsafe) static var served: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let body = Self.routes.first { path.contains($0.0) }?.1 ?? "[]"
        DispatchQueue.main.async { Self.served.append(path) }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
