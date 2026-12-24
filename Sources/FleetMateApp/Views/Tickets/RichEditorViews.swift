import AppKit
import FleetMateCore
import SwiftUI

// MARK: - Shared pieces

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

/// One undo stack for an editor across its two modes. Each text view puts its
/// edits here; switching modes removes the outgoing view's steps (they can
/// only act on its own text) and adds one step that switches back with the
/// content as it was.
@MainActor
final class EditorUndoHub: ObservableObject {
    let manager = UndoManager()
    var apply: ((TdxRichBody.EditMode, TdxRichBody) -> Void)?

    init() { manager.groupsByEvent = true }

    func registerSwitch(undoTo old: (TdxRichBody.EditMode, TdxRichBody), redoTo new: (TdxRichBody.EditMode, TdxRichBody)) {
        manager.registerUndo(withTarget: self) { hub in
            hub.apply?(old.0, old.1)
            hub.registerSwitch(undoTo: new, redoTo: old)
        }
        manager.setActionName("Switch Editor Mode")
    }
}

/// What the two text views need from their host.
struct EditorHooks {
    var onAttach: (([PendingCommentAttachment]) -> Void)?
    var onDropTargeted: ((Bool) -> Void)?
    var focusRequested: Binding<Bool>?
    var autoFocus = true
    var undo: UndoManager?
    var accessibilityLabel: String
}

struct RichFormatBar: View {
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

/// Moves the cursor into an editor once, when the host asks, and resets the
/// request so clicking elsewhere afterwards is not overridden.
@MainActor
private func focus(_ textView: NSTextView, request: Binding<Bool>?) {
    guard let request, request.wrappedValue else { return }
    DispatchQueue.main.async {
        if let window = textView.window, window.firstResponder !== textView {
            window.makeFirstResponder(textView)
        }
        request.wrappedValue = false
    }
}

/// Whether `string` holds anything but whitespace, without copying it. Cheap
/// enough to run on every keystroke.
func hasVisibleText(_ string: NSString) -> Bool {
    string.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted).location != NSNotFound
}

// MARK: - Rich text editor

struct RichTextEditor: NSViewRepresentable {
    let initial: NSAttributedString
    let generation: Int
    let baseSize: CGFloat
    let handle: RichEditorHandle
    let hooks: EditorHooks
    /// When set, a keystroke hands over a way to read the body instead of the
    /// body itself, so the host decides when the conversion is worth doing.
    /// The flag says whether the text holds anything but whitespace.
    var onDeferredChange: ((_ body: @escaping () -> TdxRichBody, _ hasVisibleText: Bool) -> Void)? = nil
    let onChange: (TdxRichBody) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// TextKit 1, not 2. TextKit 2 adds a subview for each line it lays out,
    /// on every keystroke, and inside SwiftUI each added subview makes the
    /// hosting view update its whole graph: with a long ticket open that cost
    /// more than everything else a keystroke does. TextKit 1 draws the text
    /// in the text view itself.
    static func makeTextView() -> TdxRichTextView {
        let textView = TdxRichTextView(usingTextLayoutManager: false)
        textView.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        return textView
    }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = Self.makeTextView()
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 6, height: 6)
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
        textView.setAccessibilityLabel(hooks.accessibilityLabel)
        context.coordinator.textView = textView
        context.coordinator.parent = self
        handle.textView = textView

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = textView
        configure(textView)
        load(into: textView, coordinator: context.coordinator)
        if hooks.autoFocus {
            DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? TdxRichTextView else { return }
        handle.textView = textView
        configure(textView)
        textView.isEditable = context.environment.isEnabled
        if context.coordinator.generation != generation { load(into: textView, coordinator: context.coordinator) }
        focus(textView, request: hooks.focusRequested)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        guard let textView = scroll.documentView as? TdxRichTextView else { return }
        coordinator.parent?.hooks.undo?.removeAllActions(withTarget: textView)
        textView.undoManager?.removeAllActions(withTarget: textView)
    }

    private func configure(_ textView: TdxRichTextView) {
        textView.onAttach = hooks.onAttach
        textView.onDropTargeted = hooks.onDropTargeted
        textView.baseSize = baseSize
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
        hooks.undo?.removeAllActions(withTarget: textView)
        textView.undoManager?.removeAllActions(withTarget: textView)
        coordinator.loading = false
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: RichTextEditor?
        weak var textView: TdxRichTextView?
        var generation = -1
        var loading = false

        func undoManager(for view: NSTextView) -> UndoManager? { parent?.hooks.undo }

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
            if let deferred = parent.onDeferredChange {
                deferred({ TdxAttributedCodec.body(from: storage) }, hasVisibleText(storage.string as NSString))
            } else {
                parent.onChange(TdxAttributedCodec.body(from: storage))
            }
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

struct MarkdownEditor: NSViewRepresentable {
    let text: String
    let generation: Int
    let baseSize: CGFloat
    let hooks: EditorHooks
    /// As `RichTextEditor.onDeferredChange`: the text is read when the host asks.
    var onDeferredChange: ((_ text: @escaping () -> String, _ hasVisibleText: Bool) -> Void)? = nil
    let onChange: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// TextKit 1, for the reason given at `RichTextEditor.makeTextView()`.
    static func makeTextView() -> AttachingTextView {
        let textView = AttachingTextView(usingTextLayoutManager: false)
        textView.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        return textView
    }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = Self.makeTextView()
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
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
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.drawsBackground = false
        textView.font = NSFont.monospacedSystemFont(ofSize: max(baseSize - 1, 10), weight: .regular)
        textView.textColor = .labelColor
        textView.delegate = context.coordinator
        textView.setAccessibilityLabel(hooks.accessibilityLabel)
        textView.registerForDraggedTypes([.fileURL, .png, .tiff, .string])
        context.coordinator.parent = self
        context.coordinator.textView = textView

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = textView
        configure(textView)
        load(into: textView, coordinator: context.coordinator)
        if hooks.autoFocus {
            DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? AttachingTextView else { return }
        configure(textView)
        textView.isEditable = context.environment.isEnabled
        if context.coordinator.generation != generation { load(into: textView, coordinator: context.coordinator) }
        focus(textView, request: hooks.focusRequested)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        guard let textView = scroll.documentView as? AttachingTextView else { return }
        coordinator.parent?.hooks.undo?.removeAllActions(withTarget: textView)
        textView.undoManager?.removeAllActions(withTarget: textView)
    }

    private func configure(_ textView: AttachingTextView) {
        textView.onAttach = hooks.onAttach
        textView.onDropTargeted = hooks.onDropTargeted
    }

    private func load(into textView: AttachingTextView, coordinator: Coordinator) {
        coordinator.generation = generation
        coordinator.loading = true
        textView.string = text
        hooks.undo?.removeAllActions(withTarget: textView)
        textView.undoManager?.removeAllActions(withTarget: textView)
        coordinator.loading = false
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownEditor?
        weak var textView: AttachingTextView?
        var generation = -1
        var loading = false

        func undoManager(for view: NSTextView) -> UndoManager? { parent?.hooks.undo }

        func textDidChange(_ notification: Notification) {
            guard !loading, let textView = notification.object as? NSTextView else { return }
            if let deferred = parent?.onDeferredChange {
                deferred({ textView.string }, hasVisibleText(textView.string as NSString))
            } else {
                parent?.onChange(textView.string)
            }
        }
    }
}
