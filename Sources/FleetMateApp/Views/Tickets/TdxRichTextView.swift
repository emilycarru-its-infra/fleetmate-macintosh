import AppKit
import FleetMateCore
import SwiftUI

/// Whether a rich text editor has the keyboard, so the Format menu and the
/// link shortcut know whether to act.
@MainActor
final class TicketEditorFocus: ObservableObject {
    static let shared = TicketEditorFocus()
    @Published var richActive = false
}

/// The rich text editor's text view: formatted text kept in the shape the
/// body model reads back, with Format commands, list and quote key handling,
/// and paste and drop that go through the model rather than taking raw rich
/// text or HTML.
final class TdxRichTextView: NSTextView {

    var baseSize: CGFloat = 13
    var onUserChange: (() -> Void)?
    /// Files and images pasted or dropped become attachments of the comment
    /// being written, as they do in a plain comment box.
    var onAttach: (([PendingCommentAttachment]) -> Void)?
    var onDropTargeted: ((Bool) -> Void)?

    // MARK: Focus

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { Task { @MainActor in TicketEditorFocus.shared.richActive = true } }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { Task { @MainActor in TicketEditorFocus.shared.richActive = false } }
        return resigned
    }

    // MARK: Editing through the codec

    /// Apply `change` to a copy of the text and put the result back as one
    /// undoable edit named `name`.
    private func edit(_ name: String, selection: NSRange? = nil,
                      _ change: (NSMutableAttributedString, NSRange) -> NSRange?) {
        guard let storage = textStorage else { return }
        let work = NSMutableAttributedString(attributedString: storage)
        let current = selection ?? selectedRange()
        guard let newSelection = change(work, current) else { return }
        let full = NSRange(location: 0, length: storage.length)
        guard shouldChangeText(in: full, replacementString: work.string) else { return }
        storage.setAttributedString(work)
        setSelectedRange(NSRange(location: min(newSelection.location, storage.length),
                                 length: min(newSelection.length, max(storage.length - newSelection.location, 0))))
        didChangeText()
        undoManager?.setActionName(name)
    }

    private func toggleInline(_ style: TdxRichBody.Style, name: String) {
        let range = selectedRange()
        if range.length == 0 {
            typingAttributes = TdxAttributedCodec.togglingTypingAttributes(typingAttributes, style: style, baseSize: baseSize)
            return
        }
        edit(name) { work, selection in
            TdxAttributedCodec.toggleInline(style, in: work, range: selection, baseSize: self.baseSize)
            return selection
        }
    }

    @objc func tdxBold(_ sender: Any?) { toggleInline(.bold, name: "Bold") }
    @objc func tdxItalic(_ sender: Any?) { toggleInline(.italic, name: "Italic") }
    @objc func tdxUnderline(_ sender: Any?) { toggleInline(.underline, name: "Underline") }
    @objc func tdxStrikethrough(_ sender: Any?) { toggleInline(.strikethrough, name: "Strikethrough") }
    @objc func tdxInlineCode(_ sender: Any?) { toggleInline(.code, name: "Code") }

    private func setBlock(heading: Int?, code: Bool = false, name: String) {
        edit(name) { work, selection in
            TdxAttributedCodec.setBlock(heading: heading, code: code, in: work, selection: selection, baseSize: self.baseSize)
        }
    }

    @objc func tdxParagraph(_ sender: Any?) { setBlock(heading: nil, name: "Paragraph") }
    @objc func tdxHeading1(_ sender: Any?) { setBlock(heading: 1, name: "Heading 1") }
    @objc func tdxHeading2(_ sender: Any?) { setBlock(heading: 2, name: "Heading 2") }
    @objc func tdxHeading3(_ sender: Any?) { setBlock(heading: 3, name: "Heading 3") }
    @objc func tdxHeading4(_ sender: Any?) { setBlock(heading: 4, name: "Heading 4") }
    @objc func tdxHeading5(_ sender: Any?) { setBlock(heading: 5, name: "Heading 5") }
    @objc func tdxHeading6(_ sender: Any?) { setBlock(heading: 6, name: "Heading 6") }
    @objc func tdxCodeBlock(_ sender: Any?) { setBlock(heading: nil, code: true, name: "Code Block") }

    @objc func tdxBulletList(_ sender: Any?) {
        edit("Bulleted List") { work, selection in
            TdxAttributedCodec.toggleList(ordered: false, in: work, selection: selection, baseSize: self.baseSize)
        }
    }

    @objc func tdxNumberedList(_ sender: Any?) {
        edit("Numbered List") { work, selection in
            TdxAttributedCodec.toggleList(ordered: true, in: work, selection: selection, baseSize: self.baseSize)
        }
    }

    @objc func tdxQuote(_ sender: Any?) {
        edit("Quote") { work, selection in
            TdxAttributedCodec.toggleQuote(in: work, selection: selection, baseSize: self.baseSize)
        }
    }

    @objc func tdxIndent(_ sender: Any?) {
        edit("Indent") { work, selection in
            TdxAttributedCodec.changeListLevel(by: 1, in: work, selection: selection, baseSize: self.baseSize)
        }
    }

    @objc func tdxOutdent(_ sender: Any?) {
        edit("Outdent") { work, selection in
            TdxAttributedCodec.changeListLevel(by: -1, in: work, selection: selection, baseSize: self.baseSize)
        }
    }

    @objc func tdxRule(_ sender: Any?) {
        edit("Horizontal Rule") { work, selection in
            TdxAttributedCodec.insertRule(in: work, selection: selection, baseSize: self.baseSize)
        }
    }

    // MARK: Links

    @objc func tdxLink(_ sender: Any?) {
        guard let storage = textStorage else { return }
        var range = selectedRange()
        if range.length == 0, range.location < storage.length || range.location > 0 {
            var effective = NSRange(location: 0, length: 0)
            let index = min(range.location, max(storage.length - 1, 0))
            if storage.length > 0, storage.attribute(.link, at: index, effectiveRange: &effective) != nil {
                range = effective
                setSelectedRange(range)
            }
        }
        guard range.length > 0, let window else {
            NSSound.beep()
            return
        }
        let alert = NSAlert()
        alert.messageText = "Link"
        alert.informativeText = "Enter a web or email address. Leave it empty to remove the link."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "https://example.org"
        field.stringValue = TdxAttributedCodec.link(in: storage, at: range.location)?.absoluteString ?? ""
        field.setAccessibilityLabel("Link address")
        alert.accessoryView = field
        alert.addButton(withTitle: "Set Link")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            self.applyLink(field.stringValue, to: range)
        }
    }

    private func applyLink(_ text: String, to range: NSRange) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var target: URL?
        if !trimmed.isEmpty {
            var candidate = trimmed
            if !candidate.contains(":") {
                candidate = candidate.contains("@") && !candidate.contains("/") ? "mailto:\(candidate)" : "https://\(candidate)"
            }
            target = URL(string: candidate)
            if target == nil || !["http", "https", "mailto"].contains(target?.scheme?.lowercased() ?? "") {
                NSSound.beep()
                return
            }
        }
        edit(target == nil ? "Remove Link" : "Link", selection: range) { work, selection in
            TdxAttributedCodec.setLink(target, in: work, range: selection) ? selection : nil
        }
    }

    // MARK: Blocks that cannot be edited

    /// The text of a block that is kept untouched (a table) may not be typed
    /// into or partly deleted; selecting the whole block and deleting it is
    /// the one way to remove it.
    override func shouldChangeText(in range: NSRange, replacementString: String?) -> Bool {
        if conflictsWithKeptBlock(range) {
            NSSound.beep()
            return false
        }
        return super.shouldChangeText(in: range, replacementString: replacementString)
    }

    private func conflictsWithKeptBlock(_ range: NSRange) -> Bool {
        guard let storage = textStorage, storage.length > 0 else { return false }
        let string = storage.string as NSString
        let clamped = NSIntersectionRange(range, NSRange(location: 0, length: string.length))
        let touched = string.paragraphRange(for: NSRange(location: min(range.location, string.length), length: clamped.length))
        var conflict = false
        storage.enumerateAttribute(NSAttributedString.Key("tdx.opaque"), in: touched, options: []) { value, run, stop in
            guard value != nil else { return }
            let paragraph = string.paragraphRange(for: NSRange(location: run.location, length: 0))
            let content = NSRange(location: paragraph.location,
                                  length: paragraph.length - (paragraph.length > 0 && string.character(at: NSMaxRange(paragraph) - 1) == 0x0A ? 1 : 0))
            let covers = range.location <= paragraph.location && NSMaxRange(range) >= NSMaxRange(paragraph)
            let inserts = range.length == 0 && range.location >= content.location && range.location <= NSMaxRange(content)
            let overlaps = NSIntersectionRange(range, paragraph).length > 0
            if !covers && (inserts || overlaps) {
                conflict = true
                stop.pointee = true
            }
        }
        return conflict
    }

    // MARK: Keys

    private var paragraphInfo: TdxAttributedCodec.ParagraphInfo? {
        guard let storage = textStorage else { return nil }
        return TdxAttributedCodec.paragraph(in: storage, at: selectedRange().location)
    }

    override func insertNewline(_ sender: Any?) {
        guard selectedRange().length == 0, let info = paragraphInfo, let storage = textStorage else {
            super.insertNewline(sender)
            return
        }
        if info.kind == .opaque {
            // Next to a block that cannot be typed into, Return opens an empty
            // line above it (at its start) or below it.
            let above = selectedRange().location <= info.range.location
            edit(above ? "New Line Above" : "New Line Below") { work, _ in
                let range = TdxAttributedCodec.insertParagraph(nextToBlockAt: info.range.location, above: above,
                                                               in: work, baseSize: self.baseSize)
                let blank = above ? range.location : max(NSMaxRange(range) - 0, 0)
                return NSRange(location: min(blank, work.length), length: 0)
            }
            return
        }
        if !info.list.isEmpty {
            if info.textIsEmpty {
                tdxOutdent(nil)
            } else {
                let attributes = TdxAttributedCodec.typingAttributes(continuing: info, baseSize: baseSize)
                let text = NSMutableAttributedString(string: "\n", attributes: attributes)
                var marker = attributes
                marker[NSAttributedString.Key("tdx.marker")] = true
                text.append(NSAttributedString(string: "\t", attributes: marker))
                insertText(text, replacementRange: selectedRange())
            }
            return
        }
        if info.textIsEmpty, info.kind == .code {
            tdxParagraph(nil)
            return
        }
        if info.textIsEmpty, info.quoteDepth > 0 {
            tdxQuote(nil)
            return
        }
        super.insertNewline(sender)
        if case .heading = info.kind, selectedRange().location >= storage.length {
            typingAttributes = TdxAttributedCodec.typingAttributes(continuing: info, baseSize: baseSize)
        } else if info.kind == .code || info.quoteDepth > 0 {
            typingAttributes = TdxAttributedCodec.typingAttributes(continuing: info, baseSize: baseSize)
        }
    }

    override func insertTab(_ sender: Any?) {
        if let info = paragraphInfo, !info.list.isEmpty {
            tdxIndent(nil)
        } else {
            window?.selectNextKeyView(sender)
        }
    }

    override func insertBacktab(_ sender: Any?) {
        if let info = paragraphInfo, !info.list.isEmpty {
            tdxOutdent(nil)
        } else {
            window?.selectPreviousKeyView(sender)
        }
    }

    override func deleteBackward(_ sender: Any?) {
        let selection = selectedRange()
        if selection.length == 0, let info = paragraphInfo {
            if !info.list.isEmpty, selection.location == info.textStart {
                tdxOutdent(nil)
                return
            }
            if selection.location == info.range.location, info.list.isEmpty {
                if info.kind == .code || { if case .heading = info.kind { return true } else { return false } }() {
                    tdxParagraph(nil)
                    return
                }
                if info.quoteDepth > 0 {
                    tdxQuote(nil)
                    return
                }
            }
        }
        super.deleteBackward(sender)
    }

    // MARK: Files and images

    override func paste(_ sender: Any?) {
        let found = CommentPasteboard.attachments(from: .general)
        if !found.isEmpty, let onAttach {
            onAttach(found)
        } else {
            super.paste(sender)
        }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)), onAttach != nil,
           !CommentPasteboard.fileURLs(from: .general).isEmpty || CommentPasteboard.hasImage(.general) {
            return true
        }
        return super.validateUserInterfaceItem(item)
    }

    private func carriesAttachments(_ info: NSDraggingInfo) -> Bool {
        guard onAttach != nil else { return false }
        let pasteboard = info.draggingPasteboard
        return !CommentPasteboard.fileURLs(from: pasteboard).isEmpty
            || (pasteboard.string(forType: .string) == nil && CommentPasteboard.hasImage(pasteboard))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard carriesAttachments(sender) else { return super.draggingEntered(sender) }
        onDropTargeted?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        carriesAttachments(sender) ? .copy : super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDropTargeted?(false)
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        carriesAttachments(sender) ? true : super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard carriesAttachments(sender) else { return super.performDragOperation(sender) }
        onDropTargeted?(false)
        let found = CommentPasteboard.attachments(from: sender.draggingPasteboard)
        guard !found.isEmpty else { return false }
        onAttach?(found)
        return true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        onDropTargeted?(false)
        super.concludeDragOperation(sender)
    }

    // MARK: Paste and drop

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.html, .rtf, .string] }
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        onAttach == nil ? [.html, .rtf, .string] : [.fileURL, .png, .tiff, .html, .rtf, .string]
    }

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        switch type {
        case .html:
            guard let data = pboard.data(forType: .html), data.count <= TdxRichBody.maxInputLength,
                  let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16),
                  let body = TdxRichBody.parse(html, webRoot: nil) else { return false }
            insertSanitized(body)
            return true
        case .rtf:
            guard let data = pboard.data(forType: .rtf), data.count <= 2_000_000,
                  let text = NSAttributedString(rtf: data, documentAttributes: nil) else { return false }
            insertSanitized(TdxAttributedCodec.body(from: text))
            return true
        case .string:
            guard let string = pboard.string(forType: .string) else { return false }
            insertPlain(string)
            return true
        default:
            return false
        }
    }

    private func insertPlain(_ text: String) {
        // Plain text keeps its line breaks and takes the current formatting.
        let clipped = String(text.prefix(TdxRichBody.maxInputLength))
        let lines = clipped.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        insertLines(lines.map { TdxBodyLine(runs: $0.isEmpty ? [] : [TdxRichBody.Run($0)]) })
    }

    /// Put `body` at the selection: a phrase joins the line being typed in,
    /// several lines become lines of their own. Anything rich text cannot
    /// hold arrives as plain text.
    private func insertSanitized(_ body: TdxRichBody) {
        let flat = body.flattenedForRichText()
        if let lines = flat.lines {
            insertLines(lines)
        } else {
            insertPlain(flat.plainText)
        }
    }

    private func insertLines(_ lines: [TdxBodyLine]) {
        guard !lines.isEmpty, let storage = textStorage else { return }
        let selection = selectedRange()
        if lines.count == 1, lines[0].kind == .paragraph, lines[0].list.isEmpty, lines[0].quoteDepth == 0 {
            let inline = TdxAttributedCodec.inlineString(for: lines[0].runs, continuing: typingAttributes, baseSize: baseSize)
            insertText(inline, replacementRange: selection)
            return
        }
        let info = TdxAttributedCodec.paragraph(in: storage, at: selection.location)
        let text = NSMutableAttributedString()
        if selection.location > info.textStart || (info.list.isEmpty && selection.location > info.range.location) {
            text.append(NSAttributedString(string: "\n", attributes: TdxAttributedCodec.typingAttributes(continuing: info, baseSize: baseSize)))
        }
        text.append(TdxAttributedCodec.attributedString(for: lines, baseSize: baseSize))
        if NSMaxRange(selection) < NSMaxRange(info.range) {
            text.append(NSAttributedString(string: "\n", attributes: TdxAttributedCodec.typingAttributes(continuing: info, baseSize: baseSize)))
        }
        insertText(text, replacementRange: selection)
    }
}
