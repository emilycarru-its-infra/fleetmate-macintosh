import FleetMateCore
import SwiftUI

/// One reply being written under a feed entry, observed only by its composer.
@MainActor
final class ReplyDraftModel: ObservableObject {
    @Published var draft = FeedReplyDraft() {
        didSet {
            guard draft != oldValue else { return }
            changed?(draft.text != oldValue.text)
        }
    }
    fileprivate var changed: ((_ textChanged: Bool) -> Void)?
    /// Publishes what the reply's editor holds but has not yet put in `draft`.
    let editor = ComposerCommit()

    /// A change the person made by typing or attaching.
    func type(_ new: FeedReplyDraft, store: ReplyDraftStore) {
        if new.text != draft.text { store.noteTyped() }
        draft = new
    }
}

/// Every reply being written on the open ticket.
///
/// The drafts used to be a `[Int: FeedReplyDraft]` in `@State` on the ticket
/// screen, so each keystroke in a reply rebuilt the whole screen and rewrote
/// every unsent draft. The store is a reference the screen does not observe;
/// each composer observes only its own model, and saving waits for a pause in
/// typing. It reads and writes like the dictionary it replaces: an empty draft
/// reads as absent.
@MainActor
final class ReplyDraftStore {
    private var models: [Int: ReplyDraftModel] = [:]
    private var saveTask: Task<Void, Never>?
    private var unsaved = false
    private(set) var lastTyped = Date.distantPast
    private(set) var changeCount = 0

    /// The entries of the open ticket, so saved replies for others are dropped.
    var entryIds: () -> Set<Int> = { [] }
    var save: (_ texts: [Int: String], _ entryIds: Set<Int>) -> Void = {
        UnsentDraftStore.setReplies($0, entryIds: $1)
    }
    var saveDelay: Duration = .milliseconds(500)

    subscript(entryId: Int) -> FeedReplyDraft? {
        get {
            models[entryId]?.editor.flush()
            guard let draft = models[entryId]?.draft, !draft.isEmpty else { return nil }
            return draft
        }
        set {
            if let newValue {
                model(for: entryId).draft = newValue
            } else {
                models[entryId]?.draft = FeedReplyDraft()
            }
        }
    }

    /// The model a composer observes; made on first use and kept while the
    /// ticket is open, so closing and reopening the composer keeps the text.
    func model(for entryId: Int) -> ReplyDraftModel {
        if let model = models[entryId] { return model }
        let model = ReplyDraftModel()
        model.changed = { [weak self] _ in self?.draftChanged() }
        model.editor.typed = { [weak self] in self?.noteTyped() }
        models[entryId] = model
        return model
    }

    func noteTyped() { lastTyped = Date() }

    func isTyping(now: Date = Date(), window: TimeInterval = 3) -> Bool {
        now.timeIntervalSince(lastTyped) < window
    }

    /// Write any change not yet saved.
    func flush() {
        for model in models.values { model.editor.flush() }
        saveTask?.cancel()
        saveTask = nil
        guard unsaved else { return }
        unsaved = false
        var texts: [Int: String] = [:]
        for (id, model) in models where !model.draft.isEmpty { texts[id] = model.draft.text }
        save(texts, entryIds())
    }

    private func draftChanged() {
        changeCount += 1
        unsaved = true
        saveTask?.cancel()
        let delay = saveDelay
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.flush()
        }
    }
}

/// Shows a reply composer bound to one draft model, so only the composer
/// follows what is typed.
struct ObservedReplyDraft<Content: View>: View {
    @ObservedObject var model: ReplyDraftModel
    let store: ReplyDraftStore
    let content: (Binding<FeedReplyDraft>) -> Content

    var body: some View {
        content(Binding(get: { model.draft }, set: { model.type($0, store: store) }))
    }
}
