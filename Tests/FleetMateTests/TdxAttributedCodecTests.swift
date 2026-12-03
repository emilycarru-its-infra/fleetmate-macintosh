import AppKit
import XCTest
@testable import FleetMateCore

/// HTML to model to attributed text and back, and what editing the attributed
/// text does to its markers.
final class TdxAttributedCodecTests: XCTestCase {

    private func parse(_ html: String) -> TdxRichBody {
        try! XCTUnwrap(TdxRichBody.parse(html, webRoot: nil), html)
    }

    func testAttributedRoundTripIsStableForEveryConstructRichTextCanHold() {
        var checked = 0
        for (name, html) in TdxRichBodyRoundTripTests.corpus {
            let first = parse(html)
            guard first.editingBlockers(for: .richText).isEmpty else { continue }
            checked += 1
            let lines = try! XCTUnwrap(first.lines, name)
            XCTAssertEqual(TdxRichBody(lines: lines), first, "lines changed the model for \(name)")

            let text = try! XCTUnwrap(TdxAttributedCodec.attributedString(for: first, baseSize: 13), name)
            let back = TdxAttributedCodec.body(from: text)
            XCTAssertEqual(back, first, "attributed text changed the model for \(name):\n\(text.string)")
            XCTAssertEqual(back.html, first.html, "HTML changed through attributed text for \(name)")
        }
        XCTAssertGreaterThanOrEqual(checked, 20)
    }

    func testTheStatusCommentHoldsATableSoRichTextCannotEditIt() {
        let body = parse(TdxRichBodyRoundTripTests.statusComment)
        XCTAssertEqual(body.editingBlockers(for: .richText), ["a table"])
        XCTAssertNil(body.lines)
        XCTAssertNil(TdxAttributedCodec.attributedString(for: body, baseSize: 13))
    }

    func testDescriptionShapeRoundTripsThroughAttributedText() {
        let first = parse(TdxRichBodyRoundTripTests.descriptionSample)
        let text = TdxAttributedCodec.attributedString(for: first, baseSize: 13)!
        XCTAssertTrue(text.string.contains("1.\t"))
        XCTAssertTrue(text.string.contains("3.\t"))
        XCTAssertEqual(TdxAttributedCodec.body(from: text), first)
    }

    func testEmptyBodyAndBlankLines() {
        let empty = TdxRichBody(blocks: [])
        XCTAssertEqual(TdxAttributedCodec.body(from: TdxAttributedCodec.attributedString(for: empty, baseSize: 13)!), empty)
        let blank = parse("<p>a</p><p><br></p><p>b</p>")
        XCTAssertEqual(TdxAttributedCodec.body(from: TdxAttributedCodec.attributedString(for: blank, baseSize: 13)!), blank)
    }

    // MARK: Markers

    func testMarkersNumberEachListAndRestartAfterABreak() {
        typealias Level = TdxBodyLine.ListLevel
        let ordered = [Level(ordered: true)]
        let nested = [Level(ordered: true), Level(ordered: false)]
        let markers = TdxAttributedCodec.markers(for: [ordered, nested, nested, ordered, [], ordered, [Level(ordered: true, start: 5)]])
        XCTAssertEqual(markers, ["1.", "\u{25E6}", "\u{25E6}", "2.", nil, "1.", "5."])
    }

    func testRefreshingMarkersRestoresDeletedAndWrongOnes() {
        let body = parse("<ol><li>one</li><li>two</li><li>three</li></ol>")
        let text = NSMutableAttributedString(attributedString: TdxAttributedCodec.attributedString(for: body, baseSize: 13)!)
        // Remove the second marker and break the third.
        let second = (text.string as NSString).range(of: "2.\t")
        text.deleteCharacters(in: second)
        let third = (text.string as NSString).range(of: "3.\t")
        text.replaceCharacters(in: third, with: NSAttributedString(string: "9.\t", attributes: text.attributes(at: third.location, effectiveRange: nil)))
        XCTAssertTrue(TdxAttributedCodec.refreshMarkers(in: text, baseSize: 13))
        XCTAssertEqual(text.string, "1.\tone\n2.\ttwo\n3.\tthree")
        XCTAssertEqual(TdxAttributedCodec.body(from: text), body)
        XCTAssertFalse(TdxAttributedCodec.refreshMarkers(in: text, baseSize: 13))
    }

    // MARK: Text from other apps

    func testRichTextFromAnotherAppKeepsOnlyInlineFormattingAndSafeLinks() {
        let text = NSMutableAttributedString()
        let manager = NSFontManager.shared
        let base = NSFont.systemFont(ofSize: 20)
        text.append(NSAttributedString(string: "plain ", attributes: [.font: base, .foregroundColor: NSColor.red]))
        text.append(NSAttributedString(string: "bold", attributes: [.font: manager.convert(base, toHaveTrait: .boldFontMask)]))
        text.append(NSAttributedString(string: " ", attributes: [.font: base]))
        text.append(NSAttributedString(string: "good", attributes: [.link: URL(string: "https://example.org/x")!]))
        text.append(NSAttributedString(string: " ", attributes: [.font: base]))
        text.append(NSAttributedString(string: "bad", attributes: [.link: "javascript:alert(1)"]))
        text.append(NSAttributedString(string: "\n", attributes: [.font: base]))
        text.append(NSAttributedString(string: "second", attributes: [.underlineStyle: NSUnderlineStyle.single.rawValue]))
        let body = TdxAttributedCodec.body(from: text)
        XCTAssertEqual(body.blocks.count, 2)
        guard case .paragraph(let first) = body.blocks[0] else { return XCTFail("no paragraph") }
        XCTAssertEqual(first.first(where: { $0.style.contains(.bold) })?.text, "bold")
        XCTAssertEqual(first.compactMap(\.link), [URL(string: "https://example.org/x")!])
        XCTAssertFalse(body.html.contains("javascript"))
        XCTAssertEqual(body.blocks[1], .paragraph([TdxRichBody.Run("second", style: .underline)]))
    }

    func testTypedAddressesBecomeLinksWhenTheTextIsRead() {
        let text = NSAttributedString(string: "see https://example.org/page now")
        let body = TdxAttributedCodec.body(from: text)
        guard case .paragraph(let runs) = body.blocks[0] else { return XCTFail("no paragraph") }
        XCTAssertEqual(runs.compactMap(\.link), [URL(string: "https://example.org/page")!])
    }
}
