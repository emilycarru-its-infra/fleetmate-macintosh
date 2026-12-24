import AppKit
import FleetMateCore
import SwiftUI

// MARK: - Rich body

/// A comment's formatted blocks: headings, paragraphs, lists, quotes, code
/// blocks, tables and images. Everything is drawn natively, text is
/// selectable across blocks, and links open through the environment's
/// `openURL`, the way the plain rendering's links do.
struct RichFeedBodyView: View {
    let blocks: [TdxRichBody.Block]
    let isReply: Bool
    let tdxBase: URL?
    let allowExternal: Bool
    let service: TdxService

    var body: some View {
        RichBlocksView(blocks: blocks, style: RichStyle(isReply: isReply),
                       tdxBase: tdxBase, allowExternal: allowExternal, service: service)
            .textSelection(.enabled)
    }
}

/// How blocks are set: the body font and the scale it is drawn at.
struct RichStyle {
    let isReply: Bool

    var base: AppTextStyle { isReply ? .callout : .body }
}

private struct RichBlocksView: View {
    let blocks: [TdxRichBody.Block]
    let style: RichStyle
    let tdxBase: URL?
    let allowExternal: Bool
    let service: TdxService

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                RichBlockView(block: block, style: style, tdxBase: tdxBase,
                              allowExternal: allowExternal, service: service)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct RichBlockView: View {
    @Environment(\.appFontScale) private var scale

    let block: TdxRichBody.Block
    let style: RichStyle
    let tdxBase: URL?
    let allowExternal: Bool
    let service: TdxService

    var body: some View {
        switch block {
        case .paragraph(let runs) where runs.isEmpty:
            Color.clear.frame(height: 6).accessibilityHidden(true)
        case .paragraph(let runs):
            Text(RichText.attributed(runs, base: style.base, scale: scale))
                .foregroundColor(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .heading(let level, let runs):
            Text(RichText.attributed(runs, base: style.base, scale: scale,
                                     weight: .semibold, sizeFactor: RichText.headingFactor(level)))
                .foregroundColor(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, level <= 3 ? 4 : 0)
                .accessibilityAddTraits(.isHeader)
                .accessibilityHeading(RichText.headingLevel(level))
        case .codeBlock(let code):
            RichCodeBlock(code: code, style: style)
        case .list(let list):
            RichListView(list: list, style: style, tdxBase: tdxBase, allowExternal: allowExternal, service: service)
        case .quote(let inner):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.secondary.opacity(0.55))
                    .frame(width: 3)
                RichBlocksView(blocks: inner, style: style, tdxBase: tdxBase,
                               allowExternal: allowExternal, service: service)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Quote")
        case .table(let table):
            RichTableView(table: table, style: style)
        case .rule:
            Divider().padding(.vertical, 4)
        case .image(let image):
            let sources = image.loadableSources(tdxBase: tdxBase, allowExternal: allowExternal)
            if !sources.isEmpty {
                FeedBodyImageView(image: image, sources: sources, service: service)
            }
        }
    }
}

// MARK: - Text

enum RichText {

    static func headingFactor(_ level: Int) -> CGFloat {
        switch level {
        case 1: return 1.45
        case 2: return 1.28
        case 3: return 1.12
        default: return 1.0
        }
    }

    static func headingLevel(_ level: Int) -> AccessibilityHeadingLevel {
        switch level {
        case 1: return .h1
        case 2: return .h2
        case 3: return .h3
        case 4: return .h4
        case 5: return .h5
        default: return .h6
        }
    }

    /// The font a run is set in. Code is monospaced and a touch smaller so it
    /// sits level with the text around it.
    static func font(for style: TdxRichBody.Style, base: AppTextStyle, scale: Double,
                     weight: Font.Weight?, sizeFactor: CGFloat) -> Font {
        let isCode = style.contains(.code)
        let size = (base.basePointSize * CGFloat(AppFontScale.clamp(scale)) * sizeFactor * (isCode ? 0.92 : 1)).rounded()
        let resolvedWeight: Font.Weight = style.contains(.bold) ? (weight == .semibold ? .heavy : .bold) : (weight ?? base.baseWeight ?? .regular)
        var font = Font.system(size: size, weight: resolvedWeight, design: isCode ? .monospaced : .default)
        if style.contains(.italic) { font = font.italic() }
        return font
    }

    static func attributed(_ runs: [TdxRichBody.Run], base: AppTextStyle, scale: Double,
                           weight: Font.Weight? = nil, sizeFactor: CGFloat = 1) -> AttributedString {
        var result = AttributedString()
        for run in runs {
            var piece = AttributedString(run.text)
            piece.font = font(for: run.style, base: base, scale: scale, weight: weight, sizeFactor: sizeFactor)
            if run.style.contains(.code) {
                piece.backgroundColor = Color.primary.opacity(0.13)
            }
            if run.style.contains(.strikethrough) { piece.strikethroughStyle = .single }
            if run.style.contains(.underline) { piece.underlineStyle = .single }
            if let link = run.link {
                piece.link = link
                piece.underlineStyle = .single
            }
            result += piece
        }
        return result
    }
}

// MARK: - Lists

private struct RichListView: View {
    @Environment(\.appFontScale) private var scale

    let list: TdxRichBody.List
    let style: RichStyle
    let tdxBase: URL?
    let allowExternal: Bool
    let service: TdxService

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(list.items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(list.ordered ? "\(list.start + index)." : "•")
                        .font(RichText.font(for: [], base: style.base, scale: scale, weight: nil, sizeFactor: 1)
                            .monospacedDigit())
                        .foregroundColor(.secondary)
                        .frame(minWidth: list.ordered ? 22 : 12, alignment: .trailing)
                        .accessibilityHidden(true)
                    RichBlocksView(blocks: item, style: style, tdxBase: tdxBase,
                                   allowExternal: allowExternal, service: service)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.leading, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(list.ordered ? "Numbered list, \(list.items.count) items" : "List, \(list.items.count) items")
    }
}

// MARK: - Code block

private struct RichCodeBlock: View {
    @Environment(\.appFontScale) private var scale

    let code: String
    let style: RichStyle

    var body: some View {
        ScrollView(.horizontal) {
            Text(code)
                .font(RichText.font(for: .code, base: style.base, scale: scale, weight: nil, sizeFactor: 1))
                .foregroundColor(.primary)
                .fixedSize(horizontal: true, vertical: true)
                .padding(10)
        }
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor), lineWidth: 1))
        .accessibilityLabel("Code block")
        .accessibilityValue(code)
    }
}

// MARK: - Table

/// A real table: a header row, columns that keep their alignment, cells that
/// wrap inside their column, and a horizontal scroll bar only when the
/// columns cannot be narrowed enough to fit.
private struct RichTableView: View {
    @Environment(\.appFontScale) private var scale
    @State private var available: CGFloat = 0

    let table: TdxRichBody.Table
    let style: RichStyle

    private static let cellPaddingH: CGFloat = 10
    private static let cellPaddingV: CGFloat = 6

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !table.caption.isEmpty {
                Text(RichText.attributed(table.caption, base: .subheadline, scale: scale))
                    .foregroundColor(.secondary)
            }
            let widths = columnWidths()
            ScrollView(.horizontal) {
                grid(widths)
                    .fixedSize(horizontal: false, vertical: true)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .padding(1)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
            .contextMenu {
                Button("Copy Table") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(table.tabSeparated, forType: .string)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Table, \(table.rows.count) rows, \(table.columnCount) columns")
    }

    private func grid(_ widths: [CGFloat]) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIndex, row in
                GridRow {
                    ForEach(Array(row.cells.enumerated()), id: \.offset) { cellIndex, cell in
                        cellView(cell, row: row, rowIndex: rowIndex,
                                 width: width(of: cell, at: cellIndex, in: row, widths: widths))
                            .gridCellColumns(max(cell.columnSpan, 1))
                    }
                    let used = row.cells.reduce(0) { $0 + max($1.columnSpan, 1) }
                    if used < table.columnCount {
                        ForEach(used..<table.columnCount, id: \.self) { column in
                            cellFiller(row: row, rowIndex: rowIndex, width: widths[column])
                        }
                    }
                }
            }
        }
    }

    private func width(of cell: TdxRichBody.Cell, at index: Int, in row: TdxRichBody.Row, widths: [CGFloat]) -> CGFloat {
        let start = row.cells.prefix(index).reduce(0) { $0 + max($1.columnSpan, 1) }
        let end = min(start + max(cell.columnSpan, 1), widths.count)
        guard start < end else { return 0 }
        return widths[start..<end].reduce(0, +) + Self.cellPaddingH * 2 * CGFloat(end - start - 1)
    }

    private func background(row: TdxRichBody.Row, rowIndex: Int) -> Color {
        if row.isHeader { return Color.primary.opacity(0.09) }
        let bodyIndex = rowIndex - table.headerRowCount
        return bodyIndex.isMultiple(of: 2) ? .clear : Color.primary.opacity(0.035)
    }

    private func cellView(_ cell: TdxRichBody.Cell, row: TdxRichBody.Row, rowIndex: Int, width: CGFloat) -> some View {
        let isLast = rowIndex == table.rows.count - 1
        return Text(RichText.attributed(cell.runs, base: style.base, scale: scale,
                                        weight: cell.isHeader ? .semibold : nil))
            .foregroundColor(.primary)
            .multilineTextAlignment(Self.textAlignment(cell.alignment))
            .frame(width: width, alignment: Self.frameAlignment(cell.alignment))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Self.cellPaddingH)
            .padding(.vertical, Self.cellPaddingV)
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .background(background(row: row, rowIndex: rowIndex))
            .overlay(alignment: .bottom) {
                if !isLast {
                    Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
                }
            }
            .accessibilityAddTraits(cell.isHeader ? .isHeader : [])
    }

    private func cellFiller(row: TdxRichBody.Row, rowIndex: Int, width: CGFloat) -> some View {
        Color.clear
            .frame(width: width + Self.cellPaddingH * 2)
            .frame(maxHeight: .infinity)
            .background(background(row: row, rowIndex: rowIndex))
            .accessibilityHidden(true)
    }

    private static func textAlignment(_ alignment: TdxRichBody.Alignment) -> TextAlignment {
        switch alignment {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    private static func frameAlignment(_ alignment: TdxRichBody.Alignment) -> Alignment {
        switch alignment {
        case .leading: return .topLeading
        case .center: return .top
        case .trailing: return .topTrailing
        }
    }

    // MARK: Measuring

    /// Column content widths: measure what each column needs, then let
    /// `TdxTableColumnSizer` fit them to the room there is.
    private func columnWidths() -> [CGFloat] {
        let count = table.columnCount
        var minimums = [Double](repeating: 0, count: count)
        var ideals = [Double](repeating: 0, count: count)
        for row in table.rows {
            var column = 0
            for cell in row.cells {
                if cell.columnSpan == 1, column < count {
                    let measured = Self.measure(cell, base: style.base, scale: scale)
                    minimums[column] = max(minimums[column], measured.narrowest)
                    ideals[column] = max(ideals[column], measured.widest)
                }
                column += max(cell.columnSpan, 1)
            }
        }
        let chrome = Double(Self.cellPaddingH * 2) * Double(count) + 2
        let room = available > 0 ? Double(available) - chrome : 0
        return TdxTableColumnSizer.widths(minimums: minimums, ideals: ideals, available: room).map { CGFloat($0) }
    }

    /// The width of a cell's longest line and of its longest word, in the
    /// fonts it is drawn in, with a little slack so a measurement a hair
    /// short never wraps the last word or splits one.
    private static func measure(_ cell: TdxRichBody.Cell, base: AppTextStyle, scale: Double) -> (narrowest: Double, widest: Double) {
        let attributed = NSMutableAttributedString()
        for run in cell.runs {
            attributed.append(NSAttributedString(string: run.text, attributes: [.font: nsFont(for: run.style, cell: cell, base: base, scale: scale)]))
        }
        let string = attributed.string as NSString
        var widest = 0.0
        var narrowest = 0.0
        var lineStart = 0
        var wordStart: Int?
        func close(word end: Int) {
            if let start = wordStart {
                narrowest = max(narrowest, width(attributed, NSRange(location: start, length: end - start)))
                wordStart = nil
            }
        }
        func close(line end: Int) {
            widest = max(widest, width(attributed, NSRange(location: lineStart, length: end - lineStart)))
        }
        for index in 0..<string.length {
            let c = string.character(at: index)
            if c == 0x20 || c == 0x0A {
                close(word: index)
                if c == 0x0A {
                    close(line: index)
                    lineStart = index + 1
                }
            } else if wordStart == nil {
                wordStart = index
            }
        }
        close(word: string.length)
        close(line: string.length)
        return (ceil(narrowest) + 2, ceil(widest) + 2)
    }

    private static func width(_ text: NSAttributedString, _ range: NSRange) -> Double {
        guard range.length > 0 else { return 0 }
        return Double(text.attributedSubstring(from: range).size().width)
    }

    private static func nsFont(for style: TdxRichBody.Style, cell: TdxRichBody.Cell, base: AppTextStyle, scale: Double) -> NSFont {
        let size = (base.basePointSize * CGFloat(AppFontScale.clamp(scale)) * (style.contains(.code) ? 0.92 : 1)).rounded()
        let bold = style.contains(.bold)
        let weight: NSFont.Weight = bold ? .bold : (cell.isHeader ? .semibold : .regular)
        var font = style.contains(.code)
            ? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        if style.contains(.italic) {
            font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }
        return font
    }
}
