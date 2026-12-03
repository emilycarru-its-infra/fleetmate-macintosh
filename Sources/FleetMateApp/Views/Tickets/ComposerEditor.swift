import AppKit
import FleetMateCore
import SwiftUI

/// The editor for a comment, reply or description being written: the same
/// `Rich Text | Markdown` editor as editing a body, holding its draft as the
/// string `TdxComposerBody` defines.
///
/// `draft` is the string that is saved, restored and sent from (`""` when
/// there is nothing to say), so the host keeps working with a `String`. When
/// the host changes it, by clearing it after a post, quoting an entry or
/// switching ticket, the editor reloads from it. Files and images that are
/// pasted or dropped go to `onAttach`, as they did before.
struct ComposerEditor: View {
    @Binding var draft: String
    @Binding var focusRequested: Bool
    var fontStyle: AppTextStyle = .body
    let accessibilityLabel: String
    var height: CGFloat = 80
    var isDropTargeted = false
    var onAttach: (([PendingCommentAttachment]) -> Void)?
    var onDropTargeted: ((Bool) -> Void)?

    @AppStorage(TicketBodyEditor.modeKey) private var storedMode = TdxRichBody.EditMode.richText.rawValue
    @Environment(\.appFontScale) private var fontScale

    @State private var working = TdxRichBody(blocks: [])
    @State private var mode: TdxRichBody.EditMode?
    @State private var markdownText = ""
    @State private var richInitial = NSAttributedString()
    @State private var generation = 0
    @State private var notice: String?
    @State private var lastPublished: String?
    @StateObject private var handle = RichEditorHandle()
    @StateObject private var undoHub = EditorUndoHub()

    private var baseSize: CGFloat {
        (fontStyle.basePointSize * CGFloat(AppFontScale.clamp(fontScale))).rounded()
    }

    private var hooks: EditorHooks {
        EditorHooks(onAttach: onAttach, onDropTargeted: onDropTargeted, focusRequested: $focusRequested,
                    autoFocus: false, undo: undoHub.manager, accessibilityLabel: accessibilityLabel)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let mode {
                EditorModeHeader(mode: mode, handle: handle, compact: true, switchTo: { switchMode(to: $0) })
                if let notice { EditorNotice(text: notice) }
                editor(for: mode)
                    .frame(height: height)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(isDropTargeted ? Color.accentColor : Color.gray.opacity(0.3),
                                    lineWidth: isDropTargeted ? 2 : 1)
                    )
            } else if let notice {
                Label(notice, systemImage: "info.circle")
                    .appFont(.callout)
                    .foregroundStyle(.primary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .onAppear {
            undoHub.apply = { mode, body in apply(mode, body) }
            load(from: draft)
        }
        .onChange(of: draft) { _, new in
            if new != lastPublished { load(from: new) }
        }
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

    private func load(from draft: String) {
        lastPublished = draft
        working = TdxComposerBody.body(fromDraft: draft)
        let preferred = TdxRichBody.EditMode(rawValue: storedMode) ?? .richText
        let other: TdxRichBody.EditMode = preferred == .richText ? .markdown : .richText
        if working.editingBlockers(for: preferred).isEmpty {
            prepare(preferred)
            notice = nil
        } else if working.editingBlockers(for: other).isEmpty {
            prepare(other)
            notice = "\(preferred.title) isn’t available for this text: \(working.editingBlockers(for: preferred).joined(separator: ", "))."
        } else {
            mode = nil
            let reasons = (working.editingBlockers(for: .richText) + working.editingBlockers(for: .markdown))
            notice = TicketBodyEditor.notice(for: Array(Set(reasons)).sorted())
        }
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
            notice = "\(new.title) isn’t available for this text: \(reasons.joined(separator: ", "))."
            return
        }
        notice = nil
        storedMode = new.rawValue
        let before = (current, working)
        prepare(new)
        undoHub.registerSwitch(undoTo: before, redoTo: (new, working))
    }

    private func apply(_ target: TdxRichBody.EditMode, _ body: TdxRichBody) {
        working = body
        notice = nil
        storedMode = target.rawValue
        prepare(target)
        publish()
    }

    private func publish() {
        let next = TdxComposerBody.draft(from: working)
        lastPublished = next
        if draft != next { draft = next }
    }
}
