import Combine
import XCTest
@testable import FleetMateApp

/// Typing a comment costs the editor and nothing else: the ticket screen hears
/// about the draft once when it becomes written, and the disk is written once
/// after a pause. Before the draft model, every keystroke was a change to
/// `@State` on the ticket screen, so N keystrokes meant N rebuilds of the
/// screen and N rewrites of every unsent draft.
@MainActor
final class CommentDraftModelTests: XCTestCase {
    private func typeText(_ model: CommentDraftModel, keystrokes: Int) {
        var text = ""
        for index in 0..<keystrokes {
            text += String(UnicodeScalar(UInt8(97 + index % 26)))
            model.type(text)
        }
    }

    func testFortyKeystrokesTellTheScreenOnceAndSaveOnce() async throws {
        let model = CommentDraftModel()
        model.saveDelay = .milliseconds(30)
        model.ticketId = 7
        var screenUpdates = 0
        var saves: [(String, Int)] = []
        model.onHasTextChange = { _ in screenUpdates += 1 }
        model.save = { saves.append(($0, $1)) }
        var editorUpdates = 0
        let cancel = model.objectWillChange.sink { editorUpdates += 1 }

        typeText(model, keystrokes: 40)
        try await Task.sleep(for: .milliseconds(200))

        print("MEASURE keystrokes=40 screenRebuilds=\(screenUpdates) (was 40) diskWrites=\(saves.count) (was 40) editorUpdates=\(editorUpdates)")
        XCTAssertEqual(screenUpdates, 1)
        XCTAssertEqual(saves.count, 1)
        XCTAssertEqual(saves.first?.1, 7)
        XCTAssertEqual(saves.first?.0.count, 40)
        XCTAssertEqual(editorUpdates, 40)
        cancel.cancel()
    }

    func testFlushSavesUnderTheTicketTheDraftWasWrittenOn() {
        let model = CommentDraftModel()
        model.saveDelay = .seconds(60)
        model.ticketId = 1
        var saves: [(String, Int)] = []
        model.save = { saves.append(($0, $1)) }
        model.type("first ticket")
        model.flush()
        model.ticketId = 2
        model.text = ""
        model.flush()
        XCTAssertEqual(saves.count, 2)
        XCTAssertEqual(saves[0].0, "first ticket")
        XCTAssertEqual(saves[0].1, 1)
        XCTAssertEqual(saves[1].1, 2)
    }

    func testTypingIsRecentOnlyForTypedChanges() {
        let model = CommentDraftModel()
        model.saveDelay = .seconds(60)
        model.text = "set by code"
        XCTAssertFalse(model.isTyping())
        model.type("set by code!")
        XCTAssertTrue(model.isTyping())
        XCTAssertFalse(model.isTyping(now: Date().addingTimeInterval(10)))
    }

    func testBlankTextIsNotADraft() {
        let model = CommentDraftModel()
        model.saveDelay = .seconds(60)
        model.type("   ")
        XCTAssertFalse(model.hasText)
        model.type("hello")
        XCTAssertTrue(model.hasText)
        model.type("")
        XCTAssertFalse(model.hasText)
    }

    func testFortyKeystrokesInAReplySaveOnceAndDoNotTouchTheScreen() async throws {
        let store = ReplyDraftStore()
        store.saveDelay = .milliseconds(30)
        store.entryIds = { [11, 12] }
        var saves: [([Int: String], Set<Int>)] = []
        store.save = { saves.append(($0, $1)) }
        let model = store.model(for: 11)
        var editorUpdates = 0
        let cancel = model.objectWillChange.sink { editorUpdates += 1 }

        var text = ""
        for index in 0..<40 {
            text += String(UnicodeScalar(UInt8(97 + index % 26)))
            model.type(FeedReplyDraft(text: text), store: store)
        }
        XCTAssertTrue(store.isTyping())
        try await Task.sleep(for: .milliseconds(200))

        print("MEASURE reply keystrokes=40 diskWrites=\(saves.count) (was 40) editorUpdates=\(editorUpdates)")
        XCTAssertEqual(saves.count, 1)
        XCTAssertEqual(saves.first?.0[11]?.count, 40)
        XCTAssertEqual(saves.first?.1, [11, 12])
        XCTAssertEqual(editorUpdates, 40)
        cancel.cancel()
    }

    func testAnEmptyReplyDraftReadsAsAbsent() {
        let store = ReplyDraftStore()
        store.saveDelay = .seconds(60)
        XCTAssertNil(store[5])
        store[5] = FeedReplyDraft(text: "hello")
        XCTAssertEqual(store[5]?.text, "hello")
        store[5]?.text = ""
        XCTAssertNil(store[5])
        store[5] = FeedReplyDraft(text: "again")
        store[5] = nil
        XCTAssertNil(store[5])
    }
}
