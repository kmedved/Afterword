#if os(macOS)
import AfterwordCore
import AppKit
import SwiftUI

/// The title or the body of a page: plain Markdown, with circles over its `- [ ]` markers and links that open.
///
/// Push-to-talk types into this view and into nothing else of Afterword's (`focused`, `insertDictation`).
final class MacNoteTextView: NSTextView, MarkdownTextView {
    /// The page being typed in now, in the window in front.
    static var focused: MacNoteTextView? {
        guard NSApp.isActive, let view = NSApp.keyWindow?.firstResponder as? MacNoteTextView, view.isEditable else { return nil }
        return view
    }

    /// The page of the Private section with the caret, also behind the menu bar's panel, which starts dictations too.
    static var focusedPrivate: MacNoteTextView? {
        guard NSApp.isActive else { return nil }
        return [NSApp.keyWindow, NSApp.mainWindow].lazy.compactMap { $0?.firstResponder as? MacNoteTextView }.first(where: \.isPrivate)
    }

    let isTitle: Bool
    /// On a page of the Private section: what is dictated here stays on this Mac.
    let isPrivate: Bool
    var onOpenLink: (String) -> Void = { _ in }
    var onFormat: (NoteEditing.Format) -> Void = { _ in }
    /// Files or a picture dropped or pasted.
    var onAttach: ([NoteAttachmentSource]) -> Void = { _ in }
    var paperStyle = NotesSettings.PaperStyle.plain
    /// The typeface the text was last styled in.
    var noteFont = NotesSettings.NoteFont.system

    /// TextKit 1, which knows where a character is drawn. The view doesn't keep its storage alive itself.
    private let storage = NSTextStorage()

    init(isTitle: Bool, isPrivate: Bool) {
        (self.isTitle, self.isPrivate) = (isTitle, isPrivate)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        super.init(frame: .zero, textContainer: container)
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        drawsBackground = false
        isVerticallyResizable = false
        isHorizontallyResizable = false
        // Markdown is typed as it is: straight quotes in code, two dashes for a rule.
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isContinuousSpellCheckingEnabled = true
        textContainerInset = isTitle ? .zero : NSSize(width: 0, height: 10)
        setAccessibilityIdentifier(isTitle ? "page-title-field" : "note-body-editor")
        setAccessibilityLabel(isTitle ? "Page Title" : "Note")
        restyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @available(*, unavailable)
    override init(frame: NSRect, textContainer: NSTextContainer?) { fatalError("init(frame:textContainer:) is not supported") }

    // MARK: MarkdownTextView

    var markdown: String { string }
    var hasCaret: Bool { window?.firstResponder === self }

    var selection: NSRange {
        get { selectedRange() }
        set {
            setSelectedRange(newValue)
            if hasCaret { scrollRangeToVisible(newValue) }
        }
    }

    func focus() { window?.makeFirstResponder(self) }
    func endComposition() { if hasMarkedText() { unmarkText() } }

    /// Changes only what differs, as an edit, so what was typed before can still be undone.
    func show(_ markdown: String) {
        guard !(string as NSString).isEqual(to: markdown) else { return }
        guard let change = TextChange(from: string, to: markdown) else {
            string = markdown
            // Undoing across this would look for text that isn't there.
            undoManager?.removeAllActions()
            return restyle()
        }
        replace(change.range, with: change.replacement)
    }

    func replace(_ range: NSRange, with text: String) {
        guard shouldChangeText(in: range, replacementString: text) else { return }
        storage.replaceCharacters(in: range, with: text)
        setSelectedRange(NSRange(location: range.location + (text as NSString).length, length: 0))
        didChangeText()
    }

    private var fixedLineHeight: CGFloat? { isTitle || paperStyle == .plain ? nil : MarkdownHighlighter.ruledLineHeight }

    func restyle() {
        invalidateIntrinsicContentSize()
        needsDisplay = true
        guard !hasMarkedText() else { return }
        if isTitle {
            let attributes: [NSAttributedString.Key: Any] = [.font: MarkdownHighlighter.titleCanvasFont, .foregroundColor: NSColor.labelColor]
            storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
            typingAttributes = attributes
        } else {
            MarkdownHighlighter.style(storage, fixedLineHeight: fixedLineHeight)
            typingAttributes = MarkdownHighlighter.typingAttributes(at: selection.location, in: storage, fixedLineHeight: fixedLineHeight)
        }
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        guard let layoutManager, let textContainer else { return 0 }
        textContainer.size.width = max(1, width - 2 * textContainerInset.width)
        layoutManager.ensureLayout(for: textContainer)
        let line = isTitle ? MarkdownHighlighter.lineHeight(of: MarkdownHighlighter.titleCanvasFont) : 0
        return ceil(max(layoutManager.usedRect(for: textContainer).height, line)) + 2 * textContainerInset.height
    }

    // MARK: Dictation

    /// Puts a dictation at the caret, exactly as it is: over the selection, or after it. One edit to undo.
    func insertDictation(_ text: String, replacingSelection: Bool = true) {
        endComposition()
        breakUndoCoalescing()
        let range = replacingSelection ? selectedRange() : NSRange(location: NSMaxRange(selectedRange()), length: 0)
        replace(range, with: isTitle ? text.split(whereSeparator: \.isNewline).joined(separator: " ") : text)
        breakUndoCoalescing()
        scrollRangeToVisible(selectedRange())
    }

    var selectedText: String { (string as NSString).substring(with: selectedRange()) }

    /// A copy from the Private section is no later dictation's background, and clipboard managers leave it alone.
    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        let wrote = super.writeSelection(to: pboard, types: types)
        if wrote, isPrivate {
            pboard.addTypes([PasteboardMarker.concealed], owner: nil)
            pboard.setData(Data(), forType: PasteboardMarker.concealed)
        }
        return wrote
    }

    // MARK: Checkboxes and links

    private func rect(of range: NSRange) -> NSRect {
        guard let layoutManager, let textContainer else { return .zero }
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        return layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer).offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if isTitle {
            guard string.isEmpty else { return }
            ("Page Title" as NSString).draw(at: .zero, withAttributes: [
                .font: MarkdownHighlighter.titleCanvasFont, .foregroundColor: NSColor.placeholderTextColor,
            ])
            return
        }
        let size = MarkdownHighlighter.bodyFont.pointSize * 1.15
        for marker in MarkdownHighlighter.checkboxMarkers(in: string) {
            let line = rect(of: marker.range)
            guard line.intersects(dirtyRect) else { continue }
            let color = marker.checked ? NSColor.controlAccentColor : .secondaryLabelColor
            let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .regular).applying(.init(paletteColors: [color]))
            NSImage(systemSymbolName: marker.checked ? "checkmark.circle" : "circle", accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration)?
                .draw(in: NSRect(x: line.minX, y: line.midY - size / 2, width: size, height: size))
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard !isTitle, paperStyle != .plain else { return }
        let step = MarkdownHighlighter.ruledLineHeight
        BinderPalette.paperLineColor.setFill()
        var y = textContainerOrigin.y + step
        while y < bounds.height {
            NSRect(x: 0, y: y, width: bounds.width, height: 0.5).fill()
            y += step
        }
        var x: CGFloat = 0
        while paperStyle == .grid, x < bounds.width {
            NSRect(x: x, y: 0, width: 0.5, height: bounds.height).fill()
            x += step
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !isTitle, event.clickCount == 1, event.modifierFlags.isDisjoint(with: [.shift, .command, .option, .control]) else {
            return super.mouseDown(with: event)
        }
        let point = convert(event.locationInWindow, from: nil)
        if let marker = MarkdownHighlighter.checkboxMarkers(in: string).first(where: { rect(of: $0.range).contains(point) }) {
            let caret = selectedRange()
            replace(NSRange(location: NSMaxRange(marker.range) - 2, length: 1), with: marker.checked ? " " : "x")
            setSelectedRange(caret)
        } else if let link = MarkdownHighlighter.links(in: string).first(where: { rect(of: $0.range).contains(point) }) {
            onOpenLink(link.title)
        } else {
            super.mouseDown(with: event)
        }
    }

    // MARK: Keys, pasting and dropping

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if hasCaret, !isTitle, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers {
            case "b":
                onFormat(.bold)
                return true
            case "i":
                onFormat(.italic)
                return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { super.acceptableDragTypes + [.fileURL] }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let files = Self.files(on: sender.draggingPasteboard)
        guard !files.isEmpty else { return super.performDragOperation(sender) }
        onAttach(files.map { .file($0) })
        return true
    }

    override func paste(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        let files = Self.files(on: pasteboard)
        if !files.isEmpty {
            onAttach(files.map { .file($0) })
        } else if pasteboard.string(forType: .string) == nil, let picture = pasteboard.data(forType: .png) {
            onAttach([.data(picture, type: .png)])
        } else if pasteboard.string(forType: .string) == nil, let picture = pasteboard.data(forType: .tiff) {
            onAttach([.data(picture, type: .tiff)])
        } else {
            pasteAsPlainText(sender)
        }
    }

    private static func files(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
}

/// The page being typed in at some moment, and what was selected on it.
@MainActor
struct MacNoteSelection {
    private(set) weak var view: MacNoteTextView?
    private let range: NSRange
    private let text: String

    static var focused: MacNoteSelection? {
        MacNoteTextView.focused.map { MacNoteSelection(view: $0, range: $0.selection, text: $0.selectedText) }
    }

    var isUnchanged: Bool {
        guard let view, view === MacNoteTextView.focused else { return false }
        return view.selection == range && view.selectedText == text
    }

    /// The end of the text before the selection and the start of what follows it: enough to space and capitalize a
    /// dictation put there.
    var neighbors: (before: String, after: String)? {
        guard let string = view?.string as NSString?, NSMaxRange(range) <= string.length else { return nil }
        return (String(string.substring(to: range.location).suffix(80)), String(string.substring(from: NSMaxRange(range)).prefix(80)))
    }
}

private struct MacNoteText: NSViewRepresentable {
    let editing: NoteEditing
    let isTitle: Bool
    /// What is on the page now, so a change made elsewhere shows here.
    let text: String
    let noteFont: NotesSettings.NoteFont
    let paperStyle: NotesSettings.PaperStyle
    var minHeight: CGFloat = 0
    let startsFocused: Bool

    func makeCoordinator() -> Coordinator { Coordinator(editing: editing, isTitle: isTitle) }

    func makeNSView(context: Context) -> MacNoteTextView {
        let view = MacNoteTextView(isTitle: isTitle, isPrivate: editing.page.model.isPrivate)
        view.onOpenLink = { [editing] in editing.page.openLink($0) }
        view.onFormat = { [editing] in editing.format($0) }
        view.onAttach = { [page = editing.page] files in Task { await page.model.addAttachments(files, to: page.noteID) } }
        (view.noteFont, view.paperStyle) = (noteFont, paperStyle)
        if isTitle { view.show(text) } else { editing.attach(view) }
        view.delegate = context.coordinator
        if startsFocused {
            DispatchQueue.main.async {
                view.focus()
                view.selection = NSRange(location: (view.markdown as NSString).length, length: 0)
            }
        }
        return view
    }

    func updateNSView(_ view: MacNoteTextView, context: Context) {
        if view.noteFont != noteFont || view.paperStyle != paperStyle {
            (view.noteFont, view.paperStyle) = (noteFont, paperStyle)
            view.restyle()
        }
        if isTitle {
            if view.markdown != text, !view.hasMarkedText() { view.show(text) }
        } else {
            editing.sync()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MacNoteTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        return CGSize(width: width, height: max(minHeight, nsView.height(forWidth: width)))
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        private let editing: NoteEditing
        private let isTitle: Bool
        /// The window's own would mix this page's edits with another's.
        private let undoManager = UndoManager()

        init(editing: NoteEditing, isTitle: Bool) {
            self.editing = editing
            self.isTitle = isTitle
        }

        func undoManager(for view: NSTextView) -> UndoManager? { undoManager }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? MacNoteTextView else { return }
            guard isTitle else { return editing.textChanged() }
            view.restyle()
            let (title, rest) = NoteText.split(view.string)
            guard view.string != title else { return editing.page.setTitle(title) }
            // Several lines pasted into the title: the rest belongs in the body.
            let end = (title as NSString).length
            view.replace(NSRange(location: end, length: (view.string as NSString).length - end), with: "")
            editing.page.breakTitle(title, rest: rest)
            editing.focus(caret: (rest as NSString).length)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            if !isTitle { editing.updateSuggestions() }
        }

        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)) where isTitle:
                // What is after the caret goes to the body.
                guard let view = view as? MacNoteTextView else { return false }
                let string = view.string as NSString
                let (caret, end) = (view.selection.location, NSMaxRange(view.selection))
                let rest = string.substring(from: end)
                view.replace(NSRange(location: caret, length: string.length - caret), with: "")
                editing.page.breakTitle(string.substring(to: caret), rest: rest)
                editing.focus(caret: 0)
                return true
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.moveDown(_:)):
                if isTitle {
                    editing.focus(caret: 0)
                    return true
                }
                guard selector == #selector(NSResponder.insertTab(_:)) else { return false }
                if let first = editing.suggestions.first {
                    editing.choose(first)
                    return true
                }
                return editing.insertTab(isBackward: false)
            case #selector(NSResponder.insertBacktab(_:)): return !isTitle && editing.insertTab(isBackward: true)
            case #selector(NSResponder.insertNewline(_:)): return editing.insertNewline()
            default: return false
            }
        }
    }
}

/// One page: its title, when it was made and what it is in, the text, and what follows it.
struct MacNotePage: View {
    let store: AfterwordStore
    let openTopic: (UUID) -> Void
    let onDeleted: () -> Void

    @State private var editing: NoteEditing
    @State private var isDropTarget = false

    /// Give it the note's `id`: another note is another page.
    init(store: AfterwordStore, noteID: UUID, openTopic: @escaping (UUID) -> Void, onDeleted: @escaping () -> Void) {
        self.store = store
        self.openTopic = openTopic
        self.onDeleted = onDeleted
        _editing = State(initialValue: NoteEditing(page: NotePage(model: store.notes, noteID: noteID)))
    }

    var body: some View {
        let page = editing.page
        let settings = page.model.settings
        if let note = page.note {
            VStack(spacing: 0) {
                GeometryReader { geometry in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            MacNoteText(
                                editing: editing, isTitle: true, text: page.title, noteFont: settings.noteFont, paperStyle: .plain,
                                startsFocused: note.text.isEmpty
                            )
                            .padding(.horizontal, 20)
                            .padding(.top, 20)
                            .padding(.bottom, 8)
                            Rectangle().fill(BinderPalette.pageRule).frame(height: 0.5).padding(.leading, 20)
                            NotePageHeader(page: page, note: note)
                            MacNoteText(
                                editing: editing, isTitle: false, text: page.body, noteFont: settings.noteFont, paperStyle: settings.paperStyle,
                                minHeight: max(160, geometry.size.height - 220), startsFocused: false
                            )
                            .padding(.horizontal, 20)
                            NotePageFooter(page: page, note: note)
                        }
                        .frame(maxWidth: 760)
                        .frame(maxWidth: .infinity)
                    }
                }
                Divider()
                EditorBar(editing: editing)
            }
            .overlay { if isDropTarget { Rectangle().strokeBorder(Color.accentColor, lineWidth: 2) } }
            .dropDestination(for: URL.self) { urls, _ in
                let files = urls.filter(\.isFileURL)
                Task { await page.model.addAttachments(files.map { .file($0) }, to: page.noteID) }
                return !files.isEmpty
            } isTargeted: { isDropTarget = $0 }
            .navigationTitle(note.title.isEmpty ? "New Note" : note.title)
            .navigationSubtitle("Edited \(note.modifiedAt.formatted(date: .abbreviated, time: .shortened))")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu("Note Options", systemImage: "ellipsis.circle") { NotePageMenu(page: page, note: note) }
                }
            }
            .notePageSheets(page, store: store, onDeleted: onDeleted)
            .onAppear {
                page.openNote = { store.notes.noteToShow = $0 }
                page.openTopic = openTopic
                page.openRecording = { store.showRecording($0) }
            }
            .onDisappear { page.model.finishEditing(page.noteID) }
        }
    }
}
#endif
