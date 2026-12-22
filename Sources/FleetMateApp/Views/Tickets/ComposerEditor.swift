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
///
/// With a `commit`, typing does not touch `draft` on every keystroke. The
/// editor sits inside the ticket's scrolling activity, and any change SwiftUI
/// sees there lays out the whole feed again, so a keystroke cost as much as
/// the feed was long. Instead the text stays in the text view and is turned
/// into the draft after a pause in typing, at once when the draft goes from
/// blank to written or back, and whenever the host calls `commit.flush()`
/// before it reads the draft to post, save or move to another ticket.
struct ComposerEditor: View {
    @Binding var draft: String
    @Binding var focusRequested: Bool
    var fontStyle: AppTextStyle = .body
    let accessibilityLabel: String
    var height: CGFloat = 80
    var isDropTargeted = false
    var onAttach: (([PendingCommentAttachment]) -> Void)?
    var onDropTargeted: ((Bool) -> Void)?
    /// Hands the host a way to publish typing that is still pending. Without
    /// one, every keystroke is published as it happens.
    var commit: ComposerCommit?

    @AppStorage(TicketBodyEditor.modeKey) private var storedMode = TdxRichBody.EditMode.richText.rawValue
    @Environment(\.appFontScale) private var fontScale

    @State private var mode: TdxRichBody.EditMode?
    @State private var markdownText = ""
    @State private var richInitial = NSAttributedString()
    @State private var generation = 0
    @State private var notice: String?
    /// What typing changes. A plain reference, not observed, so a keystroke
    /// is not a SwiftUI update.
    @State private var live = ComposerLiveState()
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
            commit?.pending = { flushPending() }
            load(from: draft)
        }
        .onDisappear { flushPending() }
        .onChange(of: draft) { _, new in
            if new != live.lastPublished { load(from: new) }
        }
    }

    @ViewBuilder
    private func editor(for mode: TdxRichBody.EditMode) -> some View {
        switch mode {
        case .markdown:
            MarkdownEditor(text: markdownText, generation: generation, baseSize: baseSize, hooks: hooks,
                           onDeferredChange: commit == nil ? nil : { read, visible in
                               holdForPause(visible) { if let parsed = TdxRichBody.parse(markdown: read()) { live.working = parsed } }
                           }) { text in
                if let parsed = TdxRichBody.parse(markdown: text) { live.working = parsed }
                publish()
            }
        case .richText:
            RichTextEditor(initial: richInitial, generation: generation, baseSize: baseSize, handle: handle, hooks: hooks,
                           onDeferredChange: commit == nil ? nil : { read, visible in
                               holdForPause(visible) { live.working = read() }
                           }) { body in
                live.working = body
                publish()
            }
        }
    }

    // MARK: State

    private func load(from draft: String) {
        // Text loaded from the host replaces anything still pending, so a
        // pause timer can never write the old text over the new.
        live.cancelPending()
        live.lastPublished = draft
        live.working = TdxComposerBody.body(fromDraft: draft)
        live.publishedHasText = !TdxComposerBody.isBlank(live.working)
        let working = live.working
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
        let working = live.working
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
        flushPending()
        let working = live.working
        let reasons = working.editingBlockers(for: new)
        guard reasons.isEmpty else {
            notice = "\(new.title) isn’t available for this text: \(reasons.joined(separator: ", "))."
            return
        }
        notice = nil
        storedMode = new.rawValue
        let before = (current, working)
        prepare(new)
        undoHub.registerSwitch(undoTo: before, redoTo: (new, live.working))
    }

    private func apply(_ target: TdxRichBody.EditMode, _ body: TdxRichBody) {
        live.cancelPending()
        live.working = body
        notice = nil
        storedMode = target.rawValue
        prepare(target)
        publish()
    }

    private func publish() {
        let next = TdxComposerBody.draft(from: live.working)
        live.lastPublished = next
        live.publishedHasText = !next.isEmpty
        if draft != next { draft = next }
    }

    /// A keystroke with a host that commits: remember how to read the text,
    /// and publish now only when the draft becomes written or blank, which
    /// the host's Post button follows. Otherwise wait for a pause.
    private func holdForPause(_ hasVisibleText: Bool, _ read: @escaping () -> Void) {
        live.pending = read
        live.pendingCount += 1
        commit?.typed?()
        if hasVisibleText != live.publishedHasText {
            flushPending()
            return
        }
        live.pause?.cancel()
        let pause = DispatchWorkItem { flushPending() }
        live.pause = pause
        DispatchQueue.main.asyncAfter(deadline: .now() + ComposerLiveState.pauseDelay, execute: pause)
    }

    /// Convert and publish what was typed since the last publish, if anything.
    private func flushPending() {
        guard let read = live.pending else { return }
        live.cancelPending()
        read()
        live.flushCount += 1
        publish()
    }
}

/// Lets a host publish an editor's pending typing before it reads the draft.
@MainActor
final class ComposerCommit {
    fileprivate(set) var pending: (() -> Void)?
    /// Called on every keystroke, before anything is published, so the host
    /// can tell someone is typing. Must stay cheap.
    var typed: (() -> Void)?

    /// Bring the bound draft up to date with the editor. Cheap when nothing
    /// is pending.
    func flush() { pending?() }
}

/// The parts of a composer that typing changes, held outside SwiftUI.
@MainActor
final class ComposerLiveState {
    /// How long typing must pause before the draft is brought up to date.
    static var pauseDelay: TimeInterval = 0.3

    var working = TdxRichBody(blocks: [])
    var lastPublished: String?
    var publishedHasText = false
    var pending: (() -> Void)?
    var pause: DispatchWorkItem?
    /// Keystrokes and conversions, for the tests' measurement.
    var pendingCount = 0
    var flushCount = 0

    func cancelPending() {
        pending = nil
        pause?.cancel()
        pause = nil
    }
}
