#if os(iOS)
import AfterwordCore
import SwiftUI
import UIKit

/// The body of a page: plain Markdown, with circles to tap over its `- [ ]` markers and `[[Note]]` links that open.
/// Any keyboard works in it, Afterword's included.
final class NoteTextView: UITextView, MarkdownTextView {
    var onToggleCheckbox: () -> Void = {}
    /// Called with the title inside a tapped `[[link]]`.
    var onOpenLink: (String) -> Void = { _ in }
    /// Called when the text gets taller or shorter, to move what is under it.
    var onContentSizeChange: () -> Void = {}
    /// The height of a line on ruled and grid paper.
    var fixedLineHeight: CGFloat?
    /// The typeface the text was last styled in.
    var noteFont = NotesSettings.NoteFont.system

    override var contentSize: CGSize {
        didSet { if contentSize != oldValue { onContentSizeChange() } }
    }
    override var textContainerInset: UIEdgeInsets {
        didSet { if textContainerInset != oldValue { redrawCheckboxes() } }
    }

    private var checkboxes: [UIImageView] = []
    private var needsCheckboxLayout = true
    private var lastWidth: CGFloat = 0
    private let markTapDelegate = MarkTapDelegate()

    init() {
        super.init(frame: .zero, textContainer: nil)
        keepPlainText()
        isFindInteractionEnabled = true
        keyboardDismissMode = .interactive
        alwaysBounceVertical = true
        font = MarkdownHighlighter.bodyFont
        accessibilityIdentifier = "note-body-editor"
        markTapDelegate.textView = self
        let tap = UITapGestureRecognizer(target: self, action: #selector(markTapped))
        tap.delegate = markTapDelegate
        addGestureRecognizer(tap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func copy(_ sender: Any?) { copyPlainText() }
    override func cut(_ sender: Any?) { cutPlainText() }

    // MARK: MarkdownTextView

    var markdown: String { text }
    var hasCaret: Bool { isFirstResponder }

    var selection: NSRange {
        get { selectedRange }
        set { selectedRange = newValue }
    }

    func focus() { becomeFirstResponder() }
    func endComposition() { if markedTextRange != nil { unmarkText() } }

    func show(_ markdown: String) {
        text = markdown
        restyle()
    }

    func replace(_ range: NSRange, with text: String) {
        if let range = textRange(range) { replace(range, withText: text) }
    }

    func restyle() {
        // Styling while a character is being composed (Japanese, Chinese) ends the composition.
        guard markedTextRange == nil else { return }
        let selection = selectedRange
        MarkdownHighlighter.style(textStorage, fixedLineHeight: fixedLineHeight)
        if selectedRange != selection { selectedRange = selection }
        typingAttributes = MarkdownHighlighter.typingAttributes(at: selection.location, in: textStorage, fixedLineHeight: fixedLineHeight)
        redrawCheckboxes()
    }

    // MARK: Checkboxes and links

    private enum Mark {
        case checkbox(NSRange)
        case link(String)
    }

    private func redrawCheckboxes() {
        needsCheckboxLayout = true
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard needsCheckboxLayout || bounds.width != lastWidth else { return }
        needsCheckboxLayout = false
        lastWidth = bounds.width
        let markers = MarkdownHighlighter.checkboxMarkers(in: text)
        while checkboxes.count < markers.count {
            let view = UIImageView()
            view.contentMode = .center
            addSubview(view)
            checkboxes.append(view)
        }
        let font = MarkdownHighlighter.bodyFont
        let configuration = UIImage.SymbolConfiguration(pointSize: font.pointSize * 1.05)
        for (index, view) in checkboxes.enumerated() {
            let rect = index < markers.count ? textRange(markers[index].range).map(firstRect) ?? .null : .null
            view.isHidden = rect.isNull || rect.isInfinite || rect.isEmpty
            guard !view.isHidden else { continue }
            let isChecked = markers[index].checked
            view.image = UIImage(systemName: isChecked ? "checkmark.circle.fill" : "circle", withConfiguration: configuration)
            view.tintColor = isChecked ? .tintColor : .secondaryLabel
            let size = min(rect.height, font.lineHeight) + 4
            view.frame = CGRect(x: rect.minX - 1, y: rect.midY - size / 2, width: size, height: size)
        }
    }

    private func textRange(_ range: NSRange) -> UITextRange? {
        guard let start = position(from: beginningOfDocument, offset: range.location),
              let end = position(from: start, offset: range.length) else { return nil }
        return textRange(from: start, to: end)
    }

    private func mark(at point: CGPoint) -> Mark? {
        for (view, marker) in zip(checkboxes, MarkdownHighlighter.checkboxMarkers(in: text))
        where !view.isHidden && view.frame.insetBy(dx: -8, dy: -4).contains(point) {
            return .checkbox(marker.range)
        }
        for link in MarkdownHighlighter.links(in: text) {
            guard let range = textRange(link.range) else { continue }
            if selectionRects(for: range).contains(where: { $0.rect.insetBy(dx: -2, dy: -4).contains(point) }) { return .link(link.title) }
        }
        return nil
    }

    fileprivate func hasMark(at point: CGPoint) -> Bool { mark(at: point) != nil }

    @objc private func markTapped(_ recognizer: UITapGestureRecognizer) {
        switch mark(at: recognizer.location(in: self)) {
        case .checkbox(let marker)?:
            let box = NSRange(location: NSMaxRange(marker) - 2, length: 1)
            replace(box, with: (text as NSString).substring(with: box) == " " ? "x" : " ")
            Haptics.tap()
            onToggleCheckbox()
        case .link(let title)?:
            Haptics.selection()
            onOpenLink(title)
        case nil: break
        }
    }

    /// Lands VoiceOver's and automated taps on the text, not on what scrolls above or below it.
    override var accessibilityActivationPoint: CGPoint {
        get {
            guard contentInset.top > 0 else { return super.accessibilityActivationPoint }
            let y = min(bounds.maxY - 16, max(bounds.minY + 22, textContainerInset.top + 12))
            return UIAccessibility.convertToScreenCoordinates(CGRect(x: bounds.midX, y: y, width: 1, height: 1), in: self).origin
        }
        set { super.accessibilityActivationPoint = newValue }
    }
}

private extension UITextView {
    /// The note is plain Markdown: nothing may come back with styling that would be lost.
    func keepPlainText() {
        allowedWritingToolsResultOptions = .plainText
        dataDetectorTypes = []
        allowsEditingTextAttributes = false
        backgroundColor = .clear
    }

    /// Checklist markers are drawn invisible, and copied styling would keep them so.
    func copyPlainText() {
        guard let range = selectedTextRange, let selected = text(in: range), !selected.isEmpty else { return }
        UIPasteboard.general.string = selected
    }

    func cutPlainText() {
        copyPlainText()
        if isEditable, let range = selectedTextRange, !range.isEmpty { replace(range, withText: "") }
    }
}

/// Takes only the touches that land on a checkbox or a link. An object of its own, because the text view is already the
/// delegate of its own recognizers.
@MainActor
private final class MarkTapDelegate: NSObject, UIGestureRecognizerDelegate {
    weak var textView: NoteTextView?

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        textView.map { $0.hasMark(at: touch.location(in: $0)) } ?? false
    }

    /// The text view's own taps wait, so ticking a checkbox doesn't also move the caret or bring up the keyboard.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        other is UITapGestureRecognizer || other is UILongPressGestureRecognizer
    }
}

// MARK: - Title

/// The title of a page: several lines when it is long, never a line break.
private final class NoteTitleTextView: UITextView {
    private let placeholder = UILabel()

    override var text: String! {
        didSet { placeholder.isHidden = !text.isEmpty }
    }
    override var font: UIFont? {
        didSet { placeholder.font = font }
    }

    init() {
        super.init(frame: .zero, textContainer: nil)
        keepPlainText()
        isScrollEnabled = false
        textColor = .label
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        returnKeyType = .next
        accessibilityIdentifier = "page-title-field"
        placeholder.text = "Page Title"
        placeholder.textColor = .placeholderText
        placeholder.isAccessibilityElement = false
        addSubview(placeholder)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeholder.isHidden = !text.isEmpty
        placeholder.frame = CGRect(x: 0, y: 0, width: bounds.width, height: ceil(font?.lineHeight ?? 34))
    }

    override func copy(_ sender: Any?) { copyPlainText() }
    override func cut(_ sender: Any?) { cutPlainText() }
}

private struct NoteTitleField: UIViewRepresentable {
    let title: String
    let font: UIFont
    let startsFocused: Bool
    let onEdit: (String) -> Void
    /// Return, or several lines pasted: the title, and what goes to the body.
    let onBreak: (_ title: String, _ rest: String, _ caret: Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> NoteTitleTextView {
        let view = NoteTitleTextView()
        view.delegate = context.coordinator
        if startsFocused { DispatchQueue.main.async { view.becomeFirstResponder() } }
        return view
    }

    func updateUIView(_ view: NoteTitleTextView, context: Context) {
        context.coordinator.field = self
        if view.font != font { view.font = font }
        if view.text != title, view.markedTextRange == nil { view.text = title }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: NoteTitleTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        let height = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CGSize(width: width, height: max(ceil(height), ceil(font.lineHeight)))
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var field: NoteTitleField?

        func textViewDidChange(_ textView: UITextView) {
            textView.setNeedsLayout()
            textView.invalidateIntrinsicContentSize()
            field?.onEdit(textView.text)
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText replacement: String) -> Bool {
            guard replacement.contains("\n"), textView.markedTextRange == nil else { return true }
            let whole = (textView.text as NSString).replacingCharacters(in: range, with: replacement)
            let (title, rest) = NoteText.split(whole)
            textView.text = title
            textView.invalidateIntrinsicContentSize()
            // Return moves the caret to the start of what it pushed down, a paste to the end of what came along.
            field?.onBreak(title, rest, replacement == "\n" ? 0 : (rest as NSString).length)
            return false
        }
    }
}

// MARK: - Paper

/// The lines of ruled and grid paper, behind the text and scrolling with it.
private final class PaperView: UIView {
    struct Ruling: Equatable {
        var style = NotesSettings.PaperStyle.plain
        /// Where the first line of text starts, and the left edge of its letters.
        var origin = CGPoint.zero
        /// Between what is above the text and what is below it.
        var top: CGFloat = 0
        var bottom: CGFloat = 0
    }

    var ruling = Ruling() {
        didSet { if ruling != oldValue, ruling.style != .plain || oldValue.style != .plain { setNeedsDisplay() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = false
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ rect: CGRect) {
        guard ruling.style != .plain, ruling.bottom > ruling.top, let context = UIGraphicsGetCurrentContext() else { return }
        let step = MarkdownHighlighter.ruledLineHeight
        let scale = max(traitCollection.displayScale, 1), pixel = 1 / scale
        func onPixel(_ value: CGFloat) -> CGFloat { floor(value * scale) / scale + pixel / 2 }
        context.setStrokeColor(BinderPalette.paperLineColor.cgColor)
        context.setLineWidth(pixel)
        var y = ruling.origin.y + step
        if y < ruling.top { y += ceil((ruling.top - y) / step) * step }
        while y < ruling.bottom {
            context.move(to: CGPoint(x: 0, y: onPixel(y)))
            context.addLine(to: CGPoint(x: bounds.width, y: onPixel(y)))
            y += step
        }
        if ruling.style == .grid {
            var x = ruling.origin.x.truncatingRemainder(dividingBy: step)
            while x < bounds.width {
                context.move(to: CGPoint(x: onPixel(x), y: ruling.top))
                context.addLine(to: CGPoint(x: onPixel(x), y: ruling.bottom))
                x += step
            }
        }
        context.strokePath()
    }
}

// MARK: - Page

/// The text with a header over it and a footer under it. Both are the text view's siblings, moved as it scrolls, and its
/// pan recognizer is on this view, so a drag anywhere scrolls the page.
final class NotePageView: UIView {
    /// On a wider screen the rest is margin.
    private static let maxWidth: CGFloat = 700

    let textView = NoteTextView()
    private let paper = PaperView()
    private var header: UIHostingController<AnyView>?
    private var footer: UIHostingController<AnyView>?
    private var headerHeight: CGFloat = 0 {
        didSet { if headerHeight != oldValue { moveHeader() } }
    }
    private var footerHeight: CGFloat = 0 {
        didSet { if footerHeight != oldValue { layoutPage() } }
    }
    private var hasShownHeader = false

    var paperStyle = NotesSettings.PaperStyle.plain {
        didSet {
            guard paperStyle != oldValue else { return }
            textView.fixedLineHeight = paperStyle == .plain ? nil : MarkdownHighlighter.ruledLineHeight
            textView.restyle()
            layoutPage()
        }
    }

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        backgroundColor = BinderPalette.pageCanvasColor
        addSubview(paper)
        addSubview(textView)
        addGestureRecognizer(textView.panGestureRecognizer)
        textView.onContentSizeChange = { [weak self] in self?.layoutPage() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setHeader(_ content: some View) {
        header = host(content, in: header) { [weak self] in self?.headerHeight = $0 }
    }

    func setFooter(_ content: some View) {
        footer = host(content, in: footer) { [weak self] in self?.footerHeight = $0 }
    }

    private func host(
        _ content: some View, in host: UIHostingController<AnyView>?, onHeight: @escaping (CGFloat) -> Void
    ) -> UIHostingController<AnyView> {
        let root = AnyView(
            content
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .tint(BinderPalette.tint)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight(ceil($0)) }
        )
        if let host {
            host.rootView = root
            return host
        }
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
        addSubview(host.view)
        return host
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        paper.frame = bounds
        if textView.frame != bounds { textView.frame = bounds }
        let margin = self.margin
        let insets = UIEdgeInsets(top: 10, left: 15 + margin, bottom: 24, right: 15 + margin)
        if textView.textContainerInset != insets { textView.textContainerInset = insets }
        layoutPage()
    }

    private var margin: CGFloat { max(0, floor((bounds.width - Self.maxWidth) / 2)) }

    /// Makes room for a header that got taller or shorter, and keeps a page that shows its top at its top.
    private func moveHeader() {
        let wasAtTop = !hasShownHeader || textView.contentOffset.y <= -textView.adjustedContentInset.top + 4
        textView.contentInset.top = headerHeight
        if wasAtTop { textView.contentOffset.y = -textView.adjustedContentInset.top }
        hasShownHeader = true
        layoutPage()
    }

    /// Puts the header, the footer and the paper where the text is scrolled to.
    func layoutPage() {
        if textView.contentInset.bottom != footerHeight { textView.contentInset.bottom = footerHeight }
        let top = -textView.contentOffset.y, bottom = top + textView.contentSize.height
        let margin = self.margin
        func place(_ view: UIView?, y: CGFloat, height: CGFloat) {
            let frame = CGRect(x: margin, y: y, width: bounds.width - 2 * margin, height: max(height, 1))
            if let view, view.frame != frame { view.frame = frame }
        }
        place(header?.view, y: top - headerHeight, height: headerHeight)
        place(footer?.view, y: bottom, height: footerHeight)
        paper.ruling = PaperView.Ruling(
            style: paperStyle,
            origin: CGPoint(x: textView.textContainerInset.left + textView.textContainer.lineFragmentPadding, y: top + textView.textContainerInset.top),
            top: max(0, top), bottom: footerHeight > 0 ? min(bounds.height, bottom) : bounds.height
        )
    }
}

/// One page: its title, what is under it, the text, and what follows it.
struct NoteEditor: UIViewRepresentable {
    let page: NotePage
    let note: StoredNote
    let editing: NoteEditing
    let settings: NotesSettings
    /// Where a page just made starts.
    let startsIn: Start?

    enum Start { case title, body }

    func makeCoordinator() -> Coordinator { Coordinator(editing: editing) }

    func makeUIView(context: Context) -> NotePageView {
        let view = NotePageView()
        context.coordinator.attach(to: view)
        update(view)
        if startsIn == .body {
            DispatchQueue.main.async {
                view.textView.focus()
                view.textView.selection = NSRange(location: (view.textView.markdown as NSString).length, length: 0)
            }
        }
        return view
    }

    func updateUIView(_ view: NotePageView, context: Context) {
        editing.sync()
        update(view)
    }

    private func update(_ view: NotePageView) {
        let font = MarkdownHighlighter.titleCanvasFont
        if view.textView.noteFont != settings.noteFont {
            view.textView.noteFont = settings.noteFont
            view.textView.restyle()
        }
        view.paperStyle = settings.paperStyle
        view.setHeader(VStack(alignment: .leading, spacing: 0) {
            NoteTitleField(title: page.title, font: font, startsFocused: startsIn == .title) {
                page.setTitle($0)
            } onBreak: { title, rest, caret in
                page.breakTitle(title, rest: rest)
                editing.focus(caret: caret)
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 8)
            Rectangle().fill(BinderPalette.pageRule).frame(height: 0.5).padding(.leading, 20)
            NotePageHeader(page: page, note: note)
        })
        view.setFooter(NotePageFooter(page: page, note: note))
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        private let editing: NoteEditing
        private weak var page: NotePageView?
        private var bar: UIHostingController<EditorBar>?

        init(editing: NoteEditing) { self.editing = editing }

        func attach(to page: NotePageView) {
            self.page = page
            let textView = page.textView
            let bar = UIHostingController(rootView: EditorBar(editing: editing) { [weak textView] in textView?.resignFirstResponder() })
            bar.safeAreaRegions = []
            bar.view.backgroundColor = .clear
            bar.view.frame = CGRect(x: 0, y: 0, width: 320, height: EditorBar.height)
            bar.view.autoresizingMask = .flexibleWidth
            self.bar = bar
            textView.inputAccessoryView = bar.view
            textView.onToggleCheckbox = { [editing] in editing.textChanged() }
            textView.onOpenLink = { [editing] in editing.page.openLink($0) }
            editing.attach(textView)
            textView.delegate = self
        }

        func textViewDidChange(_ textView: UITextView) { editing.textChanged() }
        func textViewDidChangeSelection(_ textView: UITextView) { editing.updateSuggestions() }
        func scrollViewDidScroll(_ scrollView: UIScrollView) { page?.layoutPage() }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard text == "\n", range.length == 0, textView.markedTextRange == nil else { return true }
            return !editing.insertNewline()
        }
    }
}
#endif
