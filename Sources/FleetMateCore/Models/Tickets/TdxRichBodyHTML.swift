import Foundation

// MARK: - HTML out

extension TdxRichBody {

    /// The body as HTML for saving. Only plain, safe tags are written: `p`,
    /// `br`, `strong`, `em`, `s`, `u`, `code`, `pre`, `a` (http, https and
    /// mailto only), `ul`, `ol`, `li`, `blockquote`, `h1` to `h6`, `hr` and
    /// `table` with `caption`, `thead`, `tbody`, `tr`, `th` and `td`. Every
    /// piece of text and every attribute value is escaped, so nothing a
    /// writer typed or pasted can become markup.
    ///
    /// An image is not written. A body with an image reports it in
    /// `editingBlockers`, so nothing that edits a body can save one.
    public var html: String {
        TdxHTMLWriter.blocks(blocks)
    }

    /// Why this body cannot be edited in `mode` without losing something, or
    /// an empty list when it can. A mode that has blockers is unavailable for
    /// the body, with these as the stated reasons.
    public func editingBlockers(for mode: EditMode) -> [String] {
        var reasons: [String] = []
        func note(_ reason: String) { if !reasons.contains(reason) { reasons.append(reason) } }
        Self.audit(blocks, mode: mode, inQuote: false, inList: false, note: note)
        return reasons
    }

    public enum EditMode: String, CaseIterable, Sendable {
        case richText
        case markdown

        public var title: String { self == .richText ? "Rich Text" : "Markdown" }
    }

    private static func audit(_ blocks: [Block], mode: EditMode, inQuote: Bool, inList: Bool,
                              note: (String) -> Void) {
        var previous: Block?
        for block in blocks {
            defer { previous = block }
            switch block {
            case .paragraph(let runs):
                auditRuns(runs, mode: mode, note: note)
            case .heading(_, let runs):
                auditRuns(runs, mode: mode, note: note)
                if runs.contains(where: { $0.text.contains("\n") }) { note("a heading with a line break") }
                if mode == .richText {
                    if runs.contains(where: { $0.style.contains(.bold) }) { note("bold text inside a heading") }
                    if inList { note("a heading inside a list item") }
                }
            case .codeBlock:
                if mode == .richText {
                    if inList { note("a code block inside a list item") }
                    if inQuote { note("a code block inside a quote") }
                    if case .codeBlock? = previous { note("two code blocks in a row") }
                }
            case .list(let list):
                if let previous, case .list(let before) = previous, before.ordered == list.ordered {
                    note("two lists in a row")
                }
                for item in list.items {
                    if mode == .richText {
                        auditListItem(item, note: note)
                    }
                    audit(item, mode: mode, inQuote: inQuote, inList: true, note: note)
                }
            case .quote(let inner):
                if mode == .richText {
                    if inList { note("a quote inside a list item") }
                    if case .quote? = previous { note("two quotes in a row") }
                }
                audit(inner, mode: mode, inQuote: true, inList: inList, note: note)
            case .table(let table):
                if mode == .richText {
                    // A table is carried through untouched as one block.
                    if inList { note("a table inside a list item") }
                } else {
                    auditTable(table, note: note)
                }
            case .rule:
                break
            case .image:
                note("an image")
            }
        }
    }

    private static func auditRuns(_ runs: [Run], mode: EditMode, note: (String) -> Void) {
        if mode == .markdown, runs.contains(where: { $0.style.contains(.underline) }) {
            note("underlined text")
        }
    }

    /// A list item the attributed form can hold: one paragraph, then lists.
    private static func auditListItem(_ item: [Block], note: (String) -> Void) {
        guard let first = item.first, case .paragraph = first else {
            note("a list item that does not start with text")
            return
        }
        for block in item.dropFirst() {
            if case .list = block { continue }
            note("a list item with more than one paragraph")
            return
        }
    }

    private static func auditTable(_ table: Table, note: (String) -> Void) {
        if !table.caption.isEmpty { note("a table caption") }
        if table.headerRowCount != 1 { note("a table without exactly one header row") }
        for (index, row) in table.rows.enumerated() {
            for cell in row.cells {
                if cell.columnSpan > 1 { note("a table cell that spans columns") }
                if cell.isHeader != (index == 0) { note("a table row header cell") }
                if cell.text.contains("\n") { note("a table cell with a line break") }
                if cell.runs.contains(where: { $0.style.contains(.underline) }) { note("underlined text") }
            }
            if row.cells.reduce(0, { $0 + $1.columnSpan }) != table.columnCount { note("a table row with missing cells") }
        }
    }
}

// MARK: - Writer

enum TdxHTMLWriter {

    typealias Block = TdxRichBody.Block
    typealias Run = TdxRichBody.Run

    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for c in text {
            switch c {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            default: out.append(c)
            }
        }
        return out
    }

    static func blocks(_ blocks: [Block]) -> String {
        blocks.map(block).joined()
    }

    static func block(_ block: Block) -> String {
        switch block {
        case .paragraph(let runs):
            return runs.isEmpty ? "<p><br></p>" : "<p>\(inline(runs))</p>"
        case .heading(let level, let runs):
            let n = min(max(level, 1), 6)
            return "<h\(n)>\(inline(runs))</h\(n)>"
        case .codeBlock(let code):
            // A leading blank line is written twice because reading drops the first.
            let lead = code.hasPrefix("\n") ? "\n" : ""
            return "<pre><code>\(lead)\(escape(code))</code></pre>"
        case .list(let list):
            let tag = list.ordered ? "ol" : "ul"
            let start = list.ordered && list.start != 1 ? " start=\"\(list.start)\"" : ""
            return "<\(tag)\(start)>" + list.items.map(item).joined() + "</\(tag)>"
        case .quote(let inner):
            return "<blockquote>\(blocks(inner))</blockquote>"
        case .table(let table):
            return self.table(table)
        case .rule:
            return "<hr>"
        case .image:
            return ""
        }
    }

    /// A list item's first paragraph is written bare, so the item reads back
    /// as text followed by any nested list.
    private static func item(_ blocks: [Block]) -> String {
        if let first = blocks.first, case .paragraph(let runs) = first, !runs.isEmpty {
            return "<li>\(inline(runs))\(self.blocks(Array(blocks.dropFirst())))</li>"
        }
        return "<li>\(self.blocks(blocks))</li>"
    }

    private static func table(_ table: TdxRichBody.Table) -> String {
        var out = "<table>"
        if !table.caption.isEmpty { out += "<caption>\(inline(table.caption))</caption>" }
        let headerCount = table.headerRowCount
        if headerCount > 0 {
            out += "<thead>" + table.rows.prefix(headerCount).map { row($0, header: true) }.joined() + "</thead>"
        }
        let body = table.rows.dropFirst(headerCount)
        if !body.isEmpty {
            out += "<tbody>" + body.map { row($0, header: false) }.joined() + "</tbody>"
        }
        return out + "</table>"
    }

    private static func row(_ row: TdxRichBody.Row, header: Bool) -> String {
        "<tr>" + row.cells.map { cell($0, header: header) }.joined() + "</tr>"
    }

    private static func cell(_ cell: TdxRichBody.Cell, header: Bool) -> String {
        let tag = header || cell.isHeader ? "th" : "td"
        var attributes = ""
        switch cell.alignment {
        case .leading: break
        case .center: attributes += " align=\"center\""
        case .trailing: attributes += " align=\"right\""
        }
        if cell.columnSpan > 1 { attributes += " colspan=\"\(cell.columnSpan)\"" }
        return "<\(tag)\(attributes)>\(inline(cell.runs))</\(tag)>"
    }

    // MARK: Inline

    /// Runs as HTML. A line break is `<br>`, written outside any styling.
    static func inline(_ runs: [Run]) -> String {
        var out = ""
        for run in runs {
            let lines = run.text.components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                if index > 0 { out += "<br>" }
                if !line.isEmpty { out += styled(line, run) }
            }
        }
        return out
    }

    private static func styled(_ text: String, _ run: Run) -> String {
        var out = escape(text)
        if run.style.contains(.code) { out = "<code>\(out)</code>" }
        if run.style.contains(.strikethrough) { out = "<s>\(out)</s>" }
        if run.style.contains(.underline) { out = "<u>\(out)</u>" }
        if run.style.contains(.italic) { out = "<em>\(out)</em>" }
        if run.style.contains(.bold) { out = "<strong>\(out)</strong>" }
        if let link = run.link, let href = safeLink(link) {
            out = "<a href=\"\(escape(href))\">\(out)</a>"
        }
        return out
    }

    /// A link target that may be written: http, https or mailto.
    static func safeLink(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) else { return nil }
        return url.absoluteString
    }
}
