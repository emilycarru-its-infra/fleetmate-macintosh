import AppKit
import XCTest
@testable import FleetMateCore

/// The Format commands acting on editor text.
final class TdxAttributedEditingTests: XCTestCase {

    private func storage(_ html: String) -> NSMutableAttributedString {
        let body = TdxRichBody.parse(html, webRoot: nil)!
        return NSMutableAttributedString(attributedString: TdxAttributedCodec.attributedString(for: body, baseSize: 13)!)
    }

    private func body(_ storage: NSAttributedString) -> TdxRichBody { TdxAttributedCodec.body(from: storage) }
    private func run(_ text: String, _ style: TdxRichBody.Style = [], link: URL? = nil) -> TdxRichBody.Run {
        TdxRichBody.Run(text, style: style, link: link)
    }

    func testBoldItalicCodeStrikeUnderlineToggleOnASelection() {
        let text = storage("<p>one two three</p>")
        let two = (text.string as NSString).range(of: "two")
        for (style, expected) in [(TdxRichBody.Style.bold, "bold"), (.italic, "italic"), (.code, "code"),
                                  (.strikethrough, "strike"), (.underline, "underline")] {
            XCTAssertTrue(TdxAttributedCodec.toggleInline(style, in: text, range: two, baseSize: 13), expected)
            guard case .paragraph(let runs) = body(text).blocks[0] else { return XCTFail("no paragraph") }
            XCTAssertTrue(runs.contains { $0.text == "two" && $0.style.contains(style) }, expected)
            XCTAssertFalse(TdxAttributedCodec.toggleInline(style, in: text, range: two, baseSize: 13), expected)
            XCTAssertEqual(body(text), TdxRichBody.parse("<p>one two three</p>", webRoot: nil), "\(expected) did not toggle off")
        }
    }

    func testStylesCombineAndSurviveTheRoundTrip() {
        let text = storage("<p>one two three</p>")
        let two = (text.string as NSString).range(of: "two")
        TdxAttributedCodec.toggleInline(.bold, in: text, range: two, baseSize: 13)
        TdxAttributedCodec.toggleInline(.italic, in: text, range: two, baseSize: 13)
        TdxAttributedCodec.toggleInline(.code, in: text, range: two, baseSize: 13)
        XCTAssertEqual(body(text).html, "<p>one <strong><em><code>two</code></em></strong> three</p>")
    }

    func testLinksAcceptOnlySafeTargets() {
        let text = storage("<p>go here now</p>")
        let here = (text.string as NSString).range(of: "here")
        XCTAssertFalse(TdxAttributedCodec.setLink(URL(string: "javascript:alert(1)"), in: text, range: here))
        XCTAssertTrue(TdxAttributedCodec.setLink(URL(string: "https://example.org/x"), in: text, range: here))
        XCTAssertEqual(body(text).html, "<p>go <a href=\"https://example.org/x\">here</a> now</p>")
        XCTAssertTrue(TdxAttributedCodec.setLink(nil, in: text, range: here))
        XCTAssertEqual(body(text).html, "<p>go here now</p>")
    }

    func testHeadingsAndCodeBlocksAndBackToParagraph() {
        let text = storage("<p>Title</p><p>body</p>")
        let first = NSRange(location: 0, length: 0)
        TdxAttributedCodec.setBlock(heading: 2, in: text, selection: first, baseSize: 13)
        XCTAssertEqual(body(text).html, "<h2>Title</h2><p>body</p>")
        TdxAttributedCodec.setBlock(heading: nil, in: text, selection: first, baseSize: 13)
        XCTAssertEqual(body(text).html, "<p>Title</p><p>body</p>")
        TdxAttributedCodec.setBlock(heading: nil, code: true, in: text, selection: NSRange(location: 0, length: text.length), baseSize: 13)
        XCTAssertEqual(body(text).html, "<pre><code>Title\nbody</code></pre>")
        TdxAttributedCodec.setBlock(heading: nil, in: text, selection: NSRange(location: 0, length: text.length), baseSize: 13)
        XCTAssertEqual(body(text).html, "<p>Title</p><p>body</p>")
    }

    func testListsToggleOnOffAndNumberAcrossTheDocument() {
        let text = storage("<p>intro</p><p>one</p><p>two</p><p>three</p>")
        let selection = NSRange(location: (text.string as NSString).range(of: "one").location,
                                length: (text.string as NSString).range(of: "three").upperBound - (text.string as NSString).range(of: "one").location)
        TdxAttributedCodec.toggleList(ordered: true, in: text, selection: selection, baseSize: 13)
        XCTAssertEqual(text.string, "intro\n1.\tone\n2.\ttwo\n3.\tthree")
        XCTAssertEqual(body(text).html, "<p>intro</p><ol><li>one</li><li>two</li><li>three</li></ol>")
        TdxAttributedCodec.toggleList(ordered: false, in: text, selection: NSRange(location: (text.string as NSString).range(of: "two").location, length: 0), baseSize: 13)
        XCTAssertEqual(body(text).html, "<p>intro</p><ol><li>one</li></ol><ul><li>two</li></ul><ol><li>three</li></ol>")
        TdxAttributedCodec.toggleList(ordered: true, in: text, selection: NSRange(location: 0, length: text.length), baseSize: 13)
        XCTAssertEqual(body(text).html, "<ol><li>intro</li><li>one</li><li>two</li><li>three</li></ol>")
        TdxAttributedCodec.toggleList(ordered: true, in: text, selection: NSRange(location: 0, length: text.length), baseSize: 13)
        XCTAssertEqual(text.string, "intro\none\ntwo\nthree")
    }

    func testIndentAndOutdentNestListItems() {
        let text = storage("<ul><li>a</li><li>b</li><li>c</li></ul>")
        let b = (text.string as NSString).range(of: "b")
        TdxAttributedCodec.changeListLevel(by: 1, in: text, selection: NSRange(location: b.location, length: 0), baseSize: 13)
        XCTAssertEqual(body(text).html, "<ul><li>a<ul><li>b</li></ul></li><li>c</li></ul>")
        TdxAttributedCodec.changeListLevel(by: -1, in: text, selection: NSRange(location: (text.string as NSString).range(of: "b").location, length: 0), baseSize: 13)
        XCTAssertEqual(body(text).html, "<ul><li>a</li><li>b</li><li>c</li></ul>")
        for _ in 0..<10 {
            TdxAttributedCodec.changeListLevel(by: 1, in: text, selection: NSRange(location: 0, length: text.length), baseSize: 13)
        }
        XCTAssertLessThanOrEqual(TdxAttributedCodec.lines(from: text).map(\.list.count).max() ?? 0, TdxAttributedCodec.maxListDepth)
    }

    func testQuoteToggles() {
        let text = storage("<p>a</p><p>b</p>")
        TdxAttributedCodec.toggleQuote(in: text, selection: NSRange(location: 0, length: text.length), baseSize: 13)
        XCTAssertEqual(body(text).html, "<blockquote><p>a</p><p>b</p></blockquote>")
        TdxAttributedCodec.toggleQuote(in: text, selection: NSRange(location: 0, length: text.length), baseSize: 13)
        XCTAssertEqual(body(text).html, "<p>a</p><p>b</p>")
    }

    func testParagraphFactsForKeyHandling() {
        let level = TdxBodyLine.ListLevel(ordered: true)
        let text = NSMutableAttributedString(attributedString: TdxAttributedCodec.attributedString(for: [
            TdxBodyLine(list: [level], runs: [TdxRichBody.Run("one")]), TdxBodyLine(list: [level]),
        ], baseSize: 13))
        let first = TdxAttributedCodec.paragraph(in: text, at: 2)
        XCTAssertEqual(first.list, [TdxBodyLine.ListLevel(ordered: true)])
        XCTAssertFalse(first.textIsEmpty)
        let second = TdxAttributedCodec.paragraph(in: text, at: text.length)
        XCTAssertTrue(second.textIsEmpty)
        XCTAssertEqual(second.list.count, 1)
    }

    func testHostileSelectionsNeverCrash() {
        let text = storage("<p>abc</p>")
        for selection in [NSRange(location: 0, length: 0), NSRange(location: 3, length: 0), NSRange(location: 99, length: 5), NSRange(location: 0, length: 99)] {
            let clamped = NSIntersectionRange(selection, NSRange(location: 0, length: text.length))
            _ = TdxAttributedCodec.toggleInline(.bold, in: text, range: clamped, baseSize: 13)
            _ = TdxAttributedCodec.setBlock(heading: 1, in: text, selection: clamped, baseSize: 13)
            _ = TdxAttributedCodec.toggleList(ordered: false, in: text, selection: clamped, baseSize: 13)
        }
        XCTAssertFalse(text.string.isEmpty)
    }
}
