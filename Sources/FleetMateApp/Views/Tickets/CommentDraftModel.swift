import FleetMateCore
import SwiftUI

/// The comment being written on the open ticket, held apart from the ticket
/// screen.
///
/// The text used to be `@State` on the whole ticket screen, so every keystroke
/// rebuilt the list, the widgets and the detail, parsed the draft several times
/// and rewrote every unsent draft to disk. Here the text is observed only by the
/// editor that shows it. The screen reads `hasText`, which changes when the draft
/// goes from empty to written and back, so it is told once rather than per
/// keystroke. Saving to disk waits for a pause in typing.
@MainActor
final class CommentDraftModel: ObservableObject {
    @Published var text = "" {
        didSet {
            guard text != oldValue else { return }
            textDidChange()
        }
    }

    /// Whether the draft holds anything beyond whitespace.
    private(set) var hasText = false
    /// When the person last typed, as opposed to the text being set by code.
    private(set) var lastTyped = Date.distantPast
    /// The ticket the draft belongs to; its text is saved under this id.
    var ticketId: Int?
    /// Called when `hasText` changes.
    var onHasTextChange: ((Bool) -> Void)?
    /// Writes the draft to disk.
    var save: (_ text: String, _ ticketId: Int) -> Void = { UnsentDraftStore.setComment($0, ticketId: $1) }
    var saveDelay: Duration = .milliseconds(500)

    /// Publishes what the editor holds but has not yet put in `text`.
    let editor = ComposerCommit()

    /// The draft including any typing the editor has not published yet. Read
    /// this, not `text`, before posting, saving or moving to another ticket.
    var currentText: String {
        editor.flush()
        return text
    }

    init() {
        editor.typed = { [weak self] in self?.lastTyped = Date() }
    }

    private var saveTask: Task<Void, Never>?
    private var unsaved = false
    /// Counts how often the draft changed, for the measurement in the tests.
    private(set) var changeCount = 0

    /// A change the person made by typing.
    func type(_ new: String) {
        lastTyped = Date()
        text = new
    }

    /// True while the person is typing, so a refresh can wait for a pause.
    func isTyping(now: Date = Date(), window: TimeInterval = 3) -> Bool {
        now.timeIntervalSince(lastTyped) < window
    }

    /// Write any draft not yet saved.
    func flush() {
        editor.flush()
        saveTask?.cancel()
        saveTask = nil
        guard unsaved, let ticketId else { return }
        unsaved = false
        save(text, ticketId)
    }

    private func textDidChange() {
        changeCount += 1
        let now = !TdxComposerBody.isBlank(draft: text)
        if now != hasText {
            hasText = now
            onHasTextChange?(now)
        }
        unsaved = true
        saveTask?.cancel()
        let delay = saveDelay
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.flush()
        }
    }
}

/// The comment editor, the one view that follows the draft as it is typed.
struct CommentComposerEditor: View {
    @ObservedObject var model: CommentDraftModel
    @Binding var focusRequested: Bool
    var isDropTargeted = false
    var onAttach: (([PendingCommentAttachment]) -> Void)?
    var onDropTargeted: ((Bool) -> Void)?

    var body: some View {
        ComposerEditor(
            draft: Binding(get: { model.text }, set: { model.type($0) }),
            focusRequested: $focusRequested,
            fontStyle: .body,
            accessibilityLabel: "Comment",
            height: 90,
            isDropTargeted: isDropTargeted,
            onAttach: onAttach,
            onDropTargeted: onDropTargeted,
            commit: model.editor
        )
    }
}
