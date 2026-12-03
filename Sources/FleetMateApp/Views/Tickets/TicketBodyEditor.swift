import AppKit
import FleetMateCore
import SwiftUI

// MARK: - Editor

/// One editor for any ticket body that someone writes or edits, with a
/// `Rich Text | Markdown` toggle. HTML from the API becomes a `TdxRichBody`;
/// the active mode edits that body as formatted text or as Markdown; and
/// `editedHTML` is the body as plain, escaped HTML, or nil while nothing has
/// been changed, so an unedited body is never saved again.
///
/// A mode that cannot hold the body without losing something is unavailable,
/// with the reason shown; a body that neither mode can hold is not editable
/// here (`unavailableReasons`).
struct TicketBodyEditor: View {
    let originalHTML: String
    @Binding var editedHTML: String?
    var minHeight: CGFloat = 160
    var maxHeight: CGFloat = 360

    static let modeKey = "tickets.editor.mode"

    @AppStorage(TicketBodyEditor.modeKey) private var storedMode = TdxRichBody.EditMode.richText.rawValue
    @Environment(\.appFontScale) private var fontScale

    @State private var original: TdxRichBody?
    @State private var working = TdxRichBody(blocks: [])
    @State private var mode: TdxRichBody.EditMode?
    @State private var markdownText = ""
    @State private var richInitial = NSAttributedString()
    @State private var generation = 0
    @State private var notice: String?
    @State private var loadedFor: String?
    @StateObject private var handle = RichEditorHandle()

    /// Why `html` cannot be edited in either mode, or nil when it can be
    /// edited in at least one.
    static func unavailableReasons(for html: String) -> [String]? {
        guard let body = TdxRichBody.parse(TdxRichBody.html(forDescription: html), webRoot: nil) else {
            return ["the body is too large"]
        }
        let rich = body.editingBlockers(for: .richText)
        let markdown = body.editingBlockers(for: .markdown)
        if rich.isEmpty || markdown.isEmpty { return nil }
        var reasons: [String] = []
        for reason in rich + markdown where !reasons.contains(reason) { reasons.append(reason) }
        return reasons
    }

    static func notice(for reasons: [String]) -> String {
        "This body has formatting that can’t be edited here without losing it: \(reasons.joined(separator: ", ")). It is kept as it is."
    }

    private var baseSize: CGFloat {
        (AppTextStyle.body.basePointSize * CGFloat(AppFontScale.clamp(fontScale))).rounded()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let mode {
                HStack(spacing: 10) {
                    Picker("Editor", selection: Binding(get: { mode }, set: { switchMode(to: $0) })) {
                        ForEach(TdxRichBody.EditMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Editor mode")
                    .help("Edit as formatted text or as Markdown. Your choice is remembered.")
                    if mode == .richText {
                        RichFormatBar(handle: handle)
                    }
                    Spacer(minLength: 0)
                }
                if let notice {
                    Label(notice, systemImage: "info.circle")
                        .appFont(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(notice)
                }
                editor(for: mode)
                    .frame(minHeight: minHeight, maxHeight: maxHeight)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor), lineWidth: 1))
            } else if let notice {
                Label(notice, systemImage: "info.circle")
                    .appFont(.callout)
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .onAppear { load() }
        .onChange(of: originalHTML) { load() }
    }

    @ViewBuilder
    private func editor(for mode: TdxRichBody.EditMode) -> some View {
        switch mode {
        case .markdown:
            MarkdownEditor(text: markdownText, generation: generation, baseSize: baseSize) { text in
                markdownText = text
                if let parsed = TdxRichBody.parse(markdown: text) { working = parsed }
                publish()
            }
        case .richText:
            RichTextEditor(initial: richInitial, generation: generation, baseSize: baseSize, handle: handle) { body in
                working = body
                publish()
            }
        }
    }

    // MARK: State

    private func load() {
        guard loadedFor != originalHTML else { return }
        loadedFor = originalHTML
        guard let parsed = TdxRichBody.parse(TdxRichBody.html(forDescription: originalHTML), webRoot: nil) else {
            original = nil
            mode = nil
            notice = Self.notice(for: ["the body is too large"])
            return
        }
        original = parsed
        working = parsed
        let preferred = TdxRichBody.EditMode(rawValue: storedMode) ?? .richText
        let other: TdxRichBody.EditMode = preferred == .richText ? .markdown : .richText
        if parsed.editingBlockers(for: preferred).isEmpty {
            prepare(preferred)
            notice = nil
        } else if parsed.editingBlockers(for: other).isEmpty {
            prepare(other)
            notice = "\(preferred.title) isn’t available for this body: \(parsed.editingBlockers(for: preferred).joined(separator: ", "))."
        } else {
            mode = nil
            notice = Self.notice(for: Self.unavailableReasons(for: originalHTML) ?? [])
        }
        publish()
    }

    private func prepare(_ new: TdxRichBody.EditMode) {
        switch new {
        case .markdown:
            markdownText = working.markdown
        case .richText:
            richInitial = TdxAttributedCodec.attributedString(for: working, baseSize: baseSize) ?? NSAttributedString()
        }
        generation += 1
        mode = new
    }

    private func switchMode(to new: TdxRichBody.EditMode) {
        guard new != mode else { return }
        let reasons = working.editingBlockers(for: new)
        guard reasons.isEmpty else {
            notice = "\(new.title) isn’t available for this body: \(reasons.joined(separator: ", "))."
            return
        }
        notice = nil
        storedMode = new.rawValue
        prepare(new)
    }

    private func publish() {
        editedHTML = working == original ? nil : working.html
    }
}

// MARK: - Format bar

/// Gives the format bar and the menus a way to reach the text view.
@MainActor
final class RichEditorHandle: ObservableObject {
    weak var textView: TdxRichTextView?

    func send(_ selector: Selector) {
        guard let textView else { return }
        textView.window?.makeFirstResponder(textView)
        textView.perform(selector, with: nil)
    }
}

private struct RichFormatBar: View {
    @ObservedObject var handle: RichEditorHandle

    var body: some View {
        HStack(spacing: 2) {
            button("bold", "Bold", "⌘B", #selector(TdxRichTextView.tdxBold(_:)))
            button("italic", "Italic", "⌘I", #selector(TdxRichTextView.tdxItalic(_:)))
            button("underline", "Underline", "⌘U", #selector(TdxRichTextView.tdxUnderline(_:)))
            button("strikethrough", "Strikethrough", "⇧⌘X", #selector(TdxRichTextView.tdxStrikethrough(_:)))
            button("chevron.left.forwardslash.chevron.right", "Inline Code", "⌥⌘K", #selector(TdxRichTextView.tdxInlineCode(_:)))
            button("link", "Link", "⌘K", #selector(TdxRichTextView.tdxLink(_:)))
            Divider().frame(height: 14).padding(.horizontal, 3)
            Menu {
                Button("Paragraph") { handle.send(#selector(TdxRichTextView.tdxParagraph(_:))) }
                Button("Heading 1") { handle.send(#selector(TdxRichTextView.tdxHeading1(_:))) }
                Button("Heading 2") { handle.send(#selector(TdxRichTextView.tdxHeading2(_:))) }
                Button("Heading 3") { handle.send(#selector(TdxRichTextView.tdxHeading3(_:))) }
                Button("Heading 4") { handle.send(#selector(TdxRichTextView.tdxHeading4(_:))) }
            } label: {
                Image(systemName: "textformat.size")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Paragraph or heading level")
            .accessibilityLabel("Paragraph style")
            button("list.bullet", "Bulleted List", "⇧⌘8", #selector(TdxRichTextView.tdxBulletList(_:)))
            button("list.number", "Numbered List", "⇧⌘7", #selector(TdxRichTextView.tdxNumberedList(_:)))
            button("text.quote", "Quote", "⌘'", #selector(TdxRichTextView.tdxQuote(_:)))
            button("curlybraces", "Code Block", "⌥⌘B", #selector(TdxRichTextView.tdxCodeBlock(_:)))
            button("increase.indent", "Indent List Item", "Tab", #selector(TdxRichTextView.tdxIndent(_:)))
            button("decrease.indent", "Outdent List Item", "⇧Tab", #selector(TdxRichTextView.tdxOutdent(_:)))
        }
    }

    private func button(_ symbol: String, _ title: String, _ shortcut: String, _ selector: Selector) -> some View {
        Button { handle.send(selector) } label: {
            Image(systemName: symbol).frame(width: 18, height: 18)
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .help("\(title) (\(shortcut))")
        .accessibilityLabel(title)
    }
}

// MARK: - Rich text editor

private struct RichTextEditor: NSViewRepresentable {
    let initial: NSAttributedString
    let generation: Int
    let baseSize: CGFloat
    let handle: RichEditorHandle
    let onChange: (TdxRichBody) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = TdxRichTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsImageEditing = false
        textView.allowsUndo = true
        textView.usesFontPanel = false
        textView.usesRuler = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isContinuousSpellCheckingEnabled = true
        textView.isAutomaticLinkDetectionEnabled = true
        textView.drawsBackground = false
        textView.delegate = context.coordinator
        textView.setAccessibilityLabel("Formatted text editor")
        context.coordinator.textView = textView
        context.coordinator.parent = self
        handle.textView = textView

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = textView
        load(into: textView, coordinator: context.coordinator)
        DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? TdxRichTextView else { return }
        handle.textView = textView
        if context.coordinator.generation != generation { load(into: textView, coordinator: context.coordinator) }
    }

    private func load(into textView: TdxRichTextView, coordinator: Coordinator) {
        coordinator.generation = generation
        coordinator.loading = true
        textView.baseSize = baseSize
        textView.textStorage?.setAttributedString(initial)
        textView.typingAttributes = [
            .font: NSFont.systemFont(ofSize: baseSize),
            .foregroundColor: NSColor.labelColor,
            NSAttributedString.Key("tdx.block"): "p",
        ]
        textView.undoManager?.removeAllActions()
        coordinator.loading = false
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: RichTextEditor?
        weak var textView: TdxRichTextView?
        var generation = -1
        var loading = false

        func textDidChange(_ notification: Notification) {
            guard !loading, let textView, let storage = textView.textStorage, let parent else { return }
            let selection = textView.selectedRange()
            let position = paragraphPosition(in: storage.string as NSString, at: selection.location)
            textView.undoManager?.disableUndoRegistration()
            let changed = TdxAttributedCodec.refreshMarkers(in: storage, baseSize: parent.baseSize)
            textView.undoManager?.enableUndoRegistration()
            if changed, selection.length == 0 {
                textView.setSelectedRange(NSRange(location: location(for: position, in: storage.string as NSString), length: 0))
            }
            parent.onChange(TdxAttributedCodec.body(from: storage))
        }

        /// A caret kept by its paragraph and its distance from the paragraph's end,
        /// so renumbering a marker ahead of it does not move it.
        private func paragraphPosition(in string: NSString, at location: Int) -> (index: Int, fromEnd: Int) {
            var index = 0
            var start = 0
            var cursor = 0
            while cursor < min(location, string.length) {
                if string.character(at: cursor) == 0x0A { index += 1; start = cursor + 1 }
                cursor += 1
            }
            var end = start
            while end < string.length, string.character(at: end) != 0x0A { end += 1 }
            return (index, end - location)
        }

        private func location(for position: (index: Int, fromEnd: Int), in string: NSString) -> Int {
            var start = 0
            var index = 0
            while index < position.index, start < string.length {
                if string.character(at: start) == 0x0A { index += 1 }
                start += 1
            }
            var end = start
            while end < string.length, string.character(at: end) != 0x0A { end += 1 }
            return max(start, end - position.fromEnd)
        }

        /// The caret may not sit inside a list marker.
        func textView(_ textView: NSTextView, willChangeSelectionFromCharacterRange old: NSRange,
                      toCharacterRange new: NSRange) -> NSRange {
            guard new.length == 0, let storage = textView.textStorage, storage.length > 0 else { return new }
            let info = TdxAttributedCodec.paragraph(in: storage, at: new.location)
            guard !info.list.isEmpty, new.location < info.textStart else { return new }
            if old.length == 0, old.location == info.textStart, new.location < old.location, info.range.location > 0 {
                return NSRange(location: info.range.location - 1, length: 0)
            }
            return NSRange(location: info.textStart, length: 0)
        }
    }
}

// MARK: - Markdown editor

private struct MarkdownEditor: NSViewRepresentable {
    let text: String
    let generation: Int
    let baseSize: CGFloat
    let onChange: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isContinuousSpellCheckingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.drawsBackground = false
        textView.font = NSFont.monospacedSystemFont(ofSize: max(baseSize - 1, 10), weight: .regular)
        textView.textColor = .labelColor
        textView.delegate = context.coordinator
        textView.setAccessibilityLabel("Markdown editor")
        scroll.drawsBackground = false
        context.coordinator.parent = self
        load(into: textView, coordinator: context.coordinator)
        DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? NSTextView else { return }
        if context.coordinator.generation != generation { load(into: textView, coordinator: context.coordinator) }
    }

    private func load(into textView: NSTextView, coordinator: Coordinator) {
        coordinator.generation = generation
        coordinator.loading = true
        textView.string = text
        textView.undoManager?.removeAllActions()
        coordinator.loading = false
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownEditor?
        var generation = -1
        var loading = false

        func textDidChange(_ notification: Notification) {
            guard !loading, let textView = notification.object as? NSTextView else { return }
            parent?.onChange(textView.string)
        }
    }
}

// MARK: - Menu

/// Format menu: every command the formatting bar has, reachable from the
/// menu bar, and live only while a rich text editor has the keyboard.
struct TicketFormatCommands: Commands {
    @ObservedObject private var focus = TicketEditorFocus.shared

    private func send(_ selector: Selector) {
        NSApp.sendAction(selector, to: nil, from: nil)
    }

    var body: some Commands {
        CommandMenu("Format") {
            Group {
                Button("Bold") { send(#selector(TdxRichTextView.tdxBold(_:))) }
                    .keyboardShortcut("b", modifiers: .command)
                Button("Italic") { send(#selector(TdxRichTextView.tdxItalic(_:))) }
                    .keyboardShortcut("i", modifiers: .command)
                Button("Underline") { send(#selector(TdxRichTextView.tdxUnderline(_:))) }
                    .keyboardShortcut("u", modifiers: .command)
                Button("Strikethrough") { send(#selector(TdxRichTextView.tdxStrikethrough(_:))) }
                    .keyboardShortcut("x", modifiers: [.command, .shift])
                Button("Inline Code") { send(#selector(TdxRichTextView.tdxInlineCode(_:))) }
                    .keyboardShortcut("k", modifiers: [.command, .option])
                Button("Link…") { send(#selector(TdxRichTextView.tdxLink(_:))) }
                    .keyboardShortcut("k", modifiers: .command)
                Divider()
                Button("Paragraph") { send(#selector(TdxRichTextView.tdxParagraph(_:))) }
                    .keyboardShortcut("0", modifiers: [.command, .control])
                Button("Heading 1") { send(#selector(TdxRichTextView.tdxHeading1(_:))) }
                    .keyboardShortcut("1", modifiers: [.command, .control])
                Button("Heading 2") { send(#selector(TdxRichTextView.tdxHeading2(_:))) }
                    .keyboardShortcut("2", modifiers: [.command, .control])
                Button("Heading 3") { send(#selector(TdxRichTextView.tdxHeading3(_:))) }
                    .keyboardShortcut("3", modifiers: [.command, .control])
                Button("Heading 4") { send(#selector(TdxRichTextView.tdxHeading4(_:))) }
                    .keyboardShortcut("4", modifiers: [.command, .control])
                Divider()
                Button("Bulleted List") { send(#selector(TdxRichTextView.tdxBulletList(_:))) }
                    .keyboardShortcut("8", modifiers: [.command, .shift])
                Button("Numbered List") { send(#selector(TdxRichTextView.tdxNumberedList(_:))) }
                    .keyboardShortcut("7", modifiers: [.command, .shift])
                Button("Quote") { send(#selector(TdxRichTextView.tdxQuote(_:))) }
                    .keyboardShortcut("'", modifiers: .command)
                Button("Code Block") { send(#selector(TdxRichTextView.tdxCodeBlock(_:))) }
                    .keyboardShortcut("b", modifiers: [.command, .option])
                Button("Horizontal Rule") { send(#selector(TdxRichTextView.tdxRule(_:))) }
                Divider()
                Button("Indent List Item") { send(#selector(TdxRichTextView.tdxIndent(_:))) }
                Button("Outdent List Item") { send(#selector(TdxRichTextView.tdxOutdent(_:))) }
            }
            .disabled(!focus.richActive)
        }
    }
}
