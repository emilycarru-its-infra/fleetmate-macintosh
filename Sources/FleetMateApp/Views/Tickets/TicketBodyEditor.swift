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
    @StateObject private var undoHub = EditorUndoHub()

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

    private var hooks: EditorHooks {
        EditorHooks(autoFocus: true, undo: undoHub.manager, accessibilityLabel: mode == .markdown ? "Markdown editor" : "Formatted text editor")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let mode {
                EditorModeHeader(mode: mode, handle: handle, switchTo: { switchMode(to: $0) })
                if let notice { EditorNotice(text: notice) }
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
        .onAppear {
            undoHub.apply = { mode, body in apply(mode, body) }
            load()
        }
        .onChange(of: originalHTML) { load() }
    }

    @ViewBuilder
    private func editor(for mode: TdxRichBody.EditMode) -> some View {
        switch mode {
        case .markdown:
            MarkdownEditor(text: markdownText, generation: generation, baseSize: baseSize, hooks: hooks) { text in
                markdownText = text
                if let parsed = TdxRichBody.parse(markdown: text) { working = parsed }
                publish()
            }
        case .richText:
            RichTextEditor(initial: richInitial, generation: generation, baseSize: baseSize, handle: handle, hooks: hooks) { body in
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
        guard let current = mode, new != current else { return }
        let reasons = working.editingBlockers(for: new)
        guard reasons.isEmpty else {
            notice = "\(new.title) isn’t available for this body: \(reasons.joined(separator: ", "))."
            return
        }
        notice = nil
        storedMode = new.rawValue
        let before = (current, working)
        prepare(new)
        undoHub.registerSwitch(undoTo: before, redoTo: (new, working))
    }

    /// Restore a mode and content, for undoing or redoing a switch.
    private func apply(_ target: TdxRichBody.EditMode, _ body: TdxRichBody) {
        working = body
        notice = nil
        storedMode = target.rawValue
        prepare(target)
        publish()
    }

    private func publish() {
        editedHTML = working == original ? nil : working.html
    }
}

// MARK: - Shared header

/// The `Rich Text | Markdown` toggle, with the formatting bar beside it in
/// Rich Text mode.
struct EditorModeHeader: View {
    let mode: TdxRichBody.EditMode
    @ObservedObject var handle: RichEditorHandle
    var compact = false
    let switchTo: (TdxRichBody.EditMode) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Picker("Editor", selection: Binding(get: { mode }, set: { switchTo($0) })) {
                ForEach(TdxRichBody.EditMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(compact ? .small : .regular)
            .fixedSize()
            .accessibilityLabel("Editor mode")
            .help("Edit as formatted text or as Markdown. Your choice is remembered.")
            if mode == .richText {
                ScrollView(.horizontal, showsIndicators: false) {
                    RichFormatBar(handle: handle)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

struct EditorNotice: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "info.circle")
            .appFont(.caption)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(text)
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
