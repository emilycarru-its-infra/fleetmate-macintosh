import Foundation

/// How a comment, reply or description being written is held as a string,
/// kept, restored and sent.
///
/// A draft written in the rich editor is its HTML behind a marker comment, so
/// it can be saved and restored as the plain string drafts always were. A
/// draft saved before the editor existed has no marker and is plain text;
/// it is read as paragraphs, one per line. What is sent to the API is always
/// the HTML the model writes, or nothing when the draft is blank.
public enum TdxComposerBody {

    public static let marker = "<!--tdx-rich-->"

    /// The body a draft holds.
    public static func body(fromDraft draft: String) -> TdxRichBody {
        if draft.hasPrefix(marker) {
            let html = String(draft.dropFirst(marker.count))
            if let parsed = TdxRichBody.parse(html, webRoot: nil) { return parsed }
            return plain(TdxRichBody.fallbackPlainText(html))
        }
        return plain(draft)
    }

    /// Plain text as paragraphs: a line each, a blank line as a blank paragraph.
    static func plain(_ text: String) -> TdxRichBody {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return TdxRichBody(blocks: []) }
        let blocks = normalized.components(separatedBy: "\n").map { line -> TdxRichBody.Block in
            .paragraph(TdxRichBody.finalizeRuns(line.isEmpty ? [] : [TdxRichBody.Run(line)]))
        }
        return TdxRichBody(blocks: blocks)
    }

    /// A body as a draft string; an empty string when there is nothing to say.
    public static func draft(from body: TdxRichBody) -> String {
        isBlank(body) ? "" : marker + body.html
    }

    /// Nothing but empty paragraphs: no words, no list, no quote, no table.
    public static func isBlank(_ body: TdxRichBody) -> Bool {
        body.blocks.allSatisfy {
            if case .paragraph(let runs) = $0 { return runs.allSatisfy { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } }
            return false
        }
    }

    public static func isBlank(draft: String) -> Bool {
        draft.isEmpty || isBlank(body(fromDraft: draft))
    }

    /// The HTML to send for a draft: empty when the draft is blank, so a
    /// whitespace-only body is refused where it always was.
    public static func html(fromDraft draft: String) -> String {
        let body = body(fromDraft: draft)
        return isBlank(body) ? "" : body.html
    }

    /// `draft` with `entryHTML` quoted ahead of it, as a block quote that
    /// opens with who wrote it, then an empty paragraph to type in.
    public static func draft(quoting entryHTML: String, author: String, onto draft: String) -> String {
        let quoted = TdxRichBody.parse(TdxRichBody.html(forDescription: entryHTML), webRoot: nil)?.flattenedForRichText()
            ?? TdxRichBody(blocks: [])
        let intro = TdxRichBody.Block.paragraph(TdxRichBody.finalizeRuns([TdxRichBody.Run("\(author) wrote:")]))
        var blocks: [TdxRichBody.Block] = [.quote([intro] + quoted.blocks), .paragraph([])]
        blocks += body(fromDraft: draft).blocks
        return Self.draft(from: TdxRichBody(blocks: blocks))
    }
}
