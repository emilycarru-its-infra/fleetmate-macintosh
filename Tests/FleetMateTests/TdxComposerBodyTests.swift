import XCTest
@testable import FleetMateCore

/// Drafts held as strings, what is sent, and quoting.
final class TdxComposerBodyTests: XCTestCase {

    func testBlankDraftsAreBlankWhateverTheyHold() {
        XCTAssertTrue(TdxComposerBody.isBlank(draft: ""))
        XCTAssertTrue(TdxComposerBody.isBlank(draft: "   \n\t \n"))
        XCTAssertTrue(TdxComposerBody.isBlank(draft: TdxComposerBody.marker + "<p><br></p><p>&nbsp;</p>"))
        XCTAssertTrue(TdxComposerBody.isBlank(draft: TdxComposerBody.marker))
        XCTAssertFalse(TdxComposerBody.isBlank(draft: "hello"))
        XCTAssertFalse(TdxComposerBody.isBlank(draft: TdxComposerBody.marker + "<ul><li>a</li></ul>"))
        XCTAssertFalse(TdxComposerBody.isBlank(draft: TdxComposerBody.marker + "<hr>"))
        XCTAssertEqual(TdxComposerBody.html(fromDraft: "  \n "), "")
        XCTAssertEqual(TdxComposerBody.html(fromDraft: TdxComposerBody.marker + "<p><br></p>"), "")
    }

    func testAnEmptyBodyIsAnEmptyDraft() {
        XCTAssertEqual(TdxComposerBody.draft(from: TdxRichBody(blocks: [])), "")
        XCTAssertEqual(TdxComposerBody.draft(from: TdxRichBody(blocks: [.paragraph([])])), "")
    }

    func testDraftsRoundTripAndTheSentHTMLIsTheSerialisedBody() {
        let body = TdxRichBody.parse("<p><strong>Hi</strong> there</p><ol><li>one</li><li>two</li></ol>", webRoot: nil)!
        let draft = TdxComposerBody.draft(from: body)
        XCTAssertTrue(draft.hasPrefix(TdxComposerBody.marker))
        XCTAssertEqual(TdxComposerBody.body(fromDraft: draft), body)
        XCTAssertEqual(TdxComposerBody.html(fromDraft: draft), body.html)
        XCTAssertEqual(TdxComposerBody.html(fromDraft: draft), "<p><strong>Hi</strong> there</p><ol><li>one</li><li>two</li></ol>")
    }

    func testADraftSavedBeforeTheEditorIsReadAsPlainTextAndNeverAsMarkup() {
        let legacy = "First line\n\nSecond <b>line</b> & more"
        let body = TdxComposerBody.body(fromDraft: legacy)
        XCTAssertEqual(body.blocks.count, 3)
        XCTAssertEqual(body.plainText, "First line\n\nSecond <b>line</b> & more")
        XCTAssertEqual(TdxComposerBody.html(fromDraft: legacy), "<p>First line</p><p><br></p><p>Second &lt;b&gt;line&lt;/b&gt; &amp; more</p>")
    }

    func testAMalformedOrOversizedMarkedDraftStillSendsSafeText() {
        let hostile = TdxComposerBody.marker + "<p>ok</p><script>alert(1)</script><img src=x onerror=y>"
        XCTAssertEqual(TdxComposerBody.html(fromDraft: hostile), "<p>ok</p>")
        let huge = TdxComposerBody.marker + String(repeating: "<p>x</p>", count: 40_000)
        let sent = TdxComposerBody.html(fromDraft: huge)
        XCTAssertFalse(sent.contains("<script"))
        XCTAssertFalse(sent.isEmpty)
    }

    func testQuotingPutsTheEntryInABlockQuoteAheadOfWhatWasTyped() {
        let entry = "<p>Please check <strong>the printer</strong>.</p><ul><li>tray 1</li></ul>"
        let typed = TdxComposerBody.draft(from: TdxRichBody.parse("<p>Already typing</p>", webRoot: nil)!)
        let quoted = TdxComposerBody.draft(quoting: entry, author: "Sample Person", onto: typed)
        let body = TdxComposerBody.body(fromDraft: quoted)
        guard case .quote(let inner) = body.blocks[0] else { return XCTFail("the entry is not quoted") }
        XCTAssertEqual(inner[0], .paragraph([TdxRichBody.Run("Sample Person wrote:")]))
        XCTAssertEqual(inner.count, 3)
        XCTAssertEqual(body.blocks[1], .paragraph([]))
        XCTAssertEqual(body.blocks[2], .paragraph([TdxRichBody.Run("Already typing")]))
        XCTAssertEqual(TdxComposerBody.html(fromDraft: quoted),
                       "<blockquote><p>Sample Person wrote:</p><p>Please check <strong>the printer</strong>.</p><ul><li>tray 1</li></ul></blockquote><p><br></p><p>Already typing</p>")
    }

    func testQuotingFlattensWhatTheQuoteCannotHold() {
        let entry = #"<p>See below</p><table><tr><th>a</th><th>b</th></tr><tr><td>1</td><td>2</td></tr></table><p><img src="https://tdx.example.edu/x.png"></p>"#
        let quoted = TdxComposerBody.draft(quoting: entry, author: "Sample Person", onto: "")
        let body = TdxComposerBody.body(fromDraft: quoted)
        XCTAssertEqual(body.editingBlockers(for: .richText), [])
        XCTAssertFalse(body.html.contains("<table"))
        XCTAssertFalse(body.html.contains("<img"))
        XCTAssertTrue(body.plainText.contains("a b"))
    }

    func testQuotingAnEmptyOrUnparseableEntryStillQuotesTheAuthor() {
        let quoted = TdxComposerBody.draft(quoting: "", author: "Sample Person", onto: "")
        XCTAssertTrue(TdxComposerBody.body(fromDraft: quoted).plainText.contains("Sample Person wrote:"))
    }
}
