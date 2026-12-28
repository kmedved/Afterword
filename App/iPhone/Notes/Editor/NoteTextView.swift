// SPDX-License-Identifier: GPL-3.0-or-later
// From DARKO Notes (DEC-113).

import SwiftUI
import UIKit

/// The note editor's text view: plain Markdown with tappable checkboxes drawn over `- [ ]` markers and
/// `[[Note]]` links that open on tap. Any keyboard works in it, Afterword's included.
final class NoteTextView: UITextView {
    /// Called when a checkbox is toggled by tapping it.
    var onToggleCheckbox: (() -> Void)?
    /// Called with the title inside a tapped `[[link]]`.
    var onOpenLink: ((String) -> Void)?
    /// Called when the text's height changes (to move the footer under it).
    var onContentSizeChange: (() -> Void)?
    /// Whether line 1 is styled as a larger title (false when the page canvas has its own title field).
    var highlightFirstLineAsTitle = true
    /// Fixed line height when Ruled/Grid paper is active (nil for natural spacing on Plain).
    var fixedLineHeight: CGFloat?

    override var contentSize: CGSize {
        didSet { if contentSize != oldValue { onContentSizeChange?() } }
    }

    private var checkboxViews: [UIImageView] = []
    private var checkboxesDirty = true
    private var lastLayoutWidth: CGFloat = 0
    private let markTap = UITapGestureRecognizer()
    private let markTapDelegate = MarkTapDelegate()

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        // The text is plain Markdown: nothing may come back with attributes that would be lost.
        allowedWritingToolsResultOptions = .plainText
        dataDetectorTypes = []
        allowsEditingTextAttributes = false
        isFindInteractionEnabled = true
        keyboardDismissMode = .interactive
        alwaysBounceVertical = true
        adjustsFontForContentSizeCategory = true
        backgroundColor = .clear
        textContainerInset = UIEdgeInsets(top: 8, left: 11, bottom: 24, right: 11)
        font = MarkdownHighlighter.bodyFont
        accessibilityIdentifier = "note-body-editor"

        markTapDelegate.textView = self
        markTap.delegate = markTapDelegate
        markTap.addTarget(self, action: #selector(handleMarkTap(_:)))
        addGestureRecognizer(markTap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Copies plain text: on screen, checklist markers are drawn invisible, and copied styling would keep them so.
    override func copy(_ sender: Any?) {
        guard let range = selectedTextRange, let selected = text(in: range), !selected.isEmpty else { return }
        UIPasteboard.general.string = selected
    }

    override func cut(_ sender: Any?) {
        guard isEditable, let range = selectedTextRange, let selected = text(in: range), !selected.isEmpty else { return }
        UIPasteboard.general.string = selected
        replace(range, withText: "")
    }

    /// Restyles the Markdown and redraws checkboxes after the text changed.
    func restyle() {
        MarkdownHighlighter.apply(to: self, highlightFirstLineAsTitle: highlightFirstLineAsTitle, fixedLineHeight: fixedLineHeight)
        checkboxesDirty = true
        setNeedsLayout()
    }

    /// Keep VoiceOver and automated taps landing on the visible body canvas
    /// (line 1 below any scrolling header, strictly above any footer).
    override var accessibilityActivationPoint: CGPoint {
        get {
            guard contentInset.top > 0 else { return super.accessibilityActivationPoint }
            // In a UIScrollView, `bounds.origin` is `contentOffset`, so `y = 0`
            // is directly below the header and `y = contentSize.height` is the footer.
            let targetY = min(bounds.maxY - 16, max(bounds.minY + 22, textContainerInset.top + 12))
            return UIAccessibility.convertToScreenCoordinates(CGRect(x: bounds.midX, y: targetY, width: 1, height: 1), in: self).origin
        }
        set { super.accessibilityActivationPoint = newValue }
    }

    override var textContainerInset: UIEdgeInsets {
        didSet {
            guard textContainerInset != oldValue else { return }
            checkboxesDirty = true
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width != lastLayoutWidth {
            lastLayoutWidth = bounds.width
            checkboxesDirty = true
        }
        if checkboxesDirty {
            checkboxesDirty = false
            layoutCheckboxes()
        }
    }

    // MARK: Checkboxes and links

    private enum Mark {
        case checkbox(NSRange)
        case link(String)
    }

    private func layoutCheckboxes() {
        let markers = MarkdownHighlighter.checkboxMarkers(in: text)
        while checkboxViews.count < markers.count {
            let view = UIImageView()
            view.isUserInteractionEnabled = false
            view.contentMode = .center
            addSubview(view)
            checkboxViews.append(view)
        }
        let font = MarkdownHighlighter.bodyFont
        let configuration = UIImage.SymbolConfiguration(pointSize: font.pointSize * 1.05, weight: .regular)
        for (index, view) in checkboxViews.enumerated() {
            guard index < markers.count, let range = textRange(markers[index].range) else {
                view.isHidden = true
                continue
            }
            let rect = firstRect(for: range)
            guard !rect.isNull, !rect.isInfinite, rect.height > 0 else {
                view.isHidden = true
                continue
            }
            let size = min(rect.height, font.lineHeight) + 4
            view.isHidden = false
            view.image = UIImage(systemName: markers[index].checked ? "checkmark.circle.fill" : "circle", withConfiguration: configuration)
            view.tintColor = markers[index].checked ? .tintColor : .tertiaryLabel
            view.frame = CGRect(x: rect.minX - 1, y: rect.midY - size / 2, width: size, height: size)
        }
    }

    private func textRange(_ range: NSRange) -> UITextRange? {
        guard let start = position(from: beginningOfDocument, offset: range.location),
              let end = position(from: start, offset: range.length) else { return nil }
        return textRange(from: start, to: end)
    }

    /// What a tap at `point` would hit: a checkbox or a link, if anything.
    private func mark(at point: CGPoint) -> Mark? {
        let markers = MarkdownHighlighter.checkboxMarkers(in: text)
        for (index, view) in checkboxViews.enumerated() where index < markers.count && !view.isHidden {
            if view.frame.insetBy(dx: -8, dy: -4).contains(point) { return .checkbox(markers[index].range) }
        }
        for link in MarkdownHighlighter.links(in: text) {
            guard let range = textRange(link.range) else { continue }
            if selectionRects(for: range).contains(where: { $0.rect.insetBy(dx: -2, dy: -4).contains(point) }) {
                return .link(link.title)
            }
        }
        return nil
    }

    fileprivate func hasMark(at point: CGPoint) -> Bool {
        mark(at: point) != nil
    }

    @objc private func handleMarkTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        switch mark(at: recognizer.location(in: self)) {
        case .checkbox(let marker)?:
            // The character between the brackets: "- [ ]" → index 3 from the end.
            let box = NSRange(location: marker.location + marker.length - 2, length: 1)
            let current = (text as NSString).substring(with: box)
            guard let range = textRange(box) else { return }
            replace(range, withText: current == " " ? "x" : " ")
            Haptics.tap()
            onToggleCheckbox?()
        case .link(let title)?:
            Haptics.selection()
            onOpenLink?(title)
        case nil:
            break
        }
    }

    // MARK: Editing lines

    /// Replaces `range` with `replacement` as one undoable edit and reports it.
    func replaceText(_ range: NSRange, with replacement: String, caret: Int? = nil) {
        guard let textRange = textRange(range) else { return }
        replace(textRange, withText: replacement)
        if let caret { selectedRange = NSRange(location: min(caret, (text as NSString).length), length: 0) }
    }

    /// Applies `transform` to each line the selection touches, as one edit.
    func transformLines(_ transform: (String) -> String) {
        transformLinesIndexed { _, line in transform(line) }
    }

    /// Applies an indexed `transform` to each line the selection touches, as one edit.
    func transformLinesIndexed(_ transform: (Int, String) -> String) {
        let string = text as NSString
        var block = string.lineRange(for: selectedRange)
        // Leave the final newline alone.
        if block.length > 0, string.character(at: block.location + block.length - 1) == 0x0A { block.length -= 1 }
        let lines = string.substring(with: block).components(separatedBy: "\n")
        let newBlock = lines.enumerated().map { transform($0.offset, $0.element) }.joined(separator: "\n")
        let wasCaret = selectedRange.length == 0
        let caretOffsetFromEnd = block.location + block.length - selectedRange.location
        replaceText(block, with: newBlock)
        if wasCaret && lines.count == 1 {
            selectedRange = NSRange(location: max(block.location, block.location + (newBlock as NSString).length - caretOffsetFromEnd), length: 0)
        }
    }

    /// Wraps or unwraps the current selection with an inline Markdown marker (`**`, `*`).
    func toggleInlineWrap(_ marker: String) {
        let ns = text as NSString
        let sel = selectedRange
        let markerLen = (marker as NSString).length
        if sel.length == 0 {
            replaceText(sel, with: marker + marker, caret: sel.location + markerLen)
            return
        }
        let selected = ns.substring(with: sel)
        if selected.hasPrefix(marker), selected.hasSuffix(marker), sel.length >= markerLen * 2 {
            let inner = (selected as NSString).substring(with: NSRange(location: markerLen, length: sel.length - markerLen * 2))
            replaceText(sel, with: inner)
            selectedRange = NSRange(location: sel.location, length: (inner as NSString).length)
            return
        }
        if sel.location >= markerLen, sel.location + sel.length + markerLen <= ns.length {
            let before = ns.substring(with: NSRange(location: sel.location - markerLen, length: markerLen))
            let after = ns.substring(with: NSRange(location: sel.location + sel.length, length: markerLen))
            if before == marker && after == marker {
                let expanded = NSRange(location: sel.location - markerLen, length: sel.length + markerLen * 2)
                replaceText(expanded, with: selected)
                selectedRange = NSRange(location: expanded.location, length: sel.length)
                return
            }
        }
        replaceText(sel, with: marker + selected + marker)
        selectedRange = NSRange(location: sel.location + markerLen, length: sel.length)
    }
}

/// The page title: several lines when it is long, never a line break.
final class NoteTitleTextView: UITextView {
    private let placeholderLabel = UILabel()

    var placeholder: String = "Page Title" {
        didSet { placeholderLabel.text = placeholder }
    }

    override var text: String! {
        didSet { updatePlaceholderVisibility() }
    }

    override var font: UIFont? {
        didSet { placeholderLabel.font = font }
    }

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        // The text is plain Markdown: nothing may come back with attributes that would be lost.
        allowedWritingToolsResultOptions = .plainText
        dataDetectorTypes = []
        allowsEditingTextAttributes = false
        isScrollEnabled = false
        backgroundColor = .clear
        textColor = .label
        font = MarkdownHighlighter.titleCanvasFont
        textContainerInset = .zero
        self.textContainer.lineFragmentPadding = 0
        autocapitalizationType = .sentences
        returnKeyType = .next
        accessibilityIdentifier = "page-title-field"

        placeholderLabel.text = placeholder
        placeholderLabel.font = font
        placeholderLabel.textColor = .placeholderText
        placeholderLabel.numberOfLines = 1
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.isAccessibilityElement = false
        addSubview(placeholderLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func updatePlaceholderVisibility() {
        placeholderLabel.isHidden = !(text ?? "").isEmpty
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let lineHeight = ceil(font?.lineHeight ?? 34)
        placeholderLabel.frame = CGRect(x: 0, y: 0, width: bounds.width, height: lineHeight)
    }

    override func copy(_ sender: Any?) {
        guard let range = selectedTextRange, let selected = text(in: range), !selected.isEmpty else { return }
        UIPasteboard.general.string = selected
    }

    override func cut(_ sender: Any?) {
        guard isEditable, let range = selectedTextRange, let selected = text(in: range), !selected.isEmpty else { return }
        UIPasteboard.general.string = selected
        replace(range, withText: "")
    }
}

/// SwiftUI wrapper around `NoteTitleTextView`. Calls `onUserEdit` only on
/// real user edits (never on programmatic sync/load), and splits Return /
/// multi-line pastes cleanly into the body editor via `onReturn`.
struct NoteTitleField: UIViewRepresentable {
    let text: String
    var placeholder = "Page Title"
    var noteFont: NotesSettings.NoteFont = .system
    /// Bumped when the parent replaces `text` from outside (load, tab switch, Version History).
    var syncToken: Int = 0
    /// Bumped when the parent wants to focus the title field (brand-new empty note).
    var focusTrigger: Int = 0
    let onUserEdit: (String) -> Void
    /// Called on Return or multi-line paste: `(newTitle, overflowForBody, bodyCaretOffset)`.
    let onReturn: (String, String, Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onUserEdit: onUserEdit, onReturn: onReturn)
    }

    func makeUIView(context: Context) -> NoteTitleTextView {
        let view = NoteTitleTextView(frame: .zero, textContainer: nil)
        view.placeholder = placeholder
        view.font = MarkdownHighlighter.titleCanvasFont
        view.text = text
        view.delegate = context.coordinator
        context.coordinator.lastText = text
        context.coordinator.lastSyncToken = syncToken
        context.coordinator.lastFocusTrigger = focusTrigger
        if focusTrigger > 0 {
            DispatchQueue.main.async { view.becomeFirstResponder() }
        }
        return view
    }

    func updateUIView(_ uiView: NoteTitleTextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onUserEdit = onUserEdit
        coordinator.onReturn = onReturn
        uiView.placeholder = placeholder
        let desiredFont = MarkdownHighlighter.titleCanvasFont
        if uiView.font != desiredFont { uiView.font = desiredFont }

        if coordinator.lastSyncToken != syncToken {
            coordinator.lastSyncToken = syncToken
            if uiView.text != text {
                uiView.text = text
                coordinator.lastText = text
                uiView.invalidateIntrinsicContentSize()
            }
        }
        if coordinator.lastFocusTrigger != focusTrigger {
            coordinator.lastFocusTrigger = focusTrigger
            if uiView.window != nil {
                uiView.becomeFirstResponder()
            } else {
                DispatchQueue.main.async { uiView.becomeFirstResponder() }
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: NoteTitleTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? uiView.bounds.width
        guard width > 0 else { return nil }
        let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let minHeight = ceil(uiView.font?.lineHeight ?? 34)
        return CGSize(width: width, height: max(ceil(fitting.height), minHeight))
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var onUserEdit: (String) -> Void
        var onReturn: (String, String, Int) -> Void
        var lastText = ""
        var lastSyncToken = 0
        var lastFocusTrigger = 0

        init(onUserEdit: @escaping (String) -> Void, onReturn: @escaping (String, String, Int) -> Void) {
            self.onUserEdit = onUserEdit
            self.onReturn = onReturn
        }

        func textViewDidChange(_ textView: UITextView) {
            (textView as? NoteTitleTextView)?.updatePlaceholderVisibility()
            let current = textView.text ?? ""
            guard current != lastText else { return }
            lastText = current
            textView.invalidateIntrinsicContentSize()
            onUserEdit(current)
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText replacement: String) -> Bool {
            guard replacement.contains("\n"), textView.markedTextRange == nil else { return true }
            let current = (textView.text ?? "") as NSString
            let combined = current.replacingCharacters(in: range, with: replacement)
            guard let newline = combined.firstIndex(of: "\n") else { return true }
            let cleanTitle = String(combined[..<newline])
            let overflow = String(combined[combined.index(after: newline)...])
            textView.text = cleanTitle
            (textView as? NoteTitleTextView)?.updatePlaceholderVisibility()
            lastText = cleanTitle
            textView.invalidateIntrinsicContentSize()
            // Return mid-title puts the cursor at the start of the moved text (0);
            // pasting multi-line text puts the cursor at the end of what moved down.
            let caretOffset = replacement == "\n" ? 0 : (overflow as NSString).length
            onReturn(cleanTitle, overflow, caretOffset)
            return false
        }
    }
}

/// Draws subtle scrolling ruled or grid stationery lines behind the text view.
private final class PaperBackgroundView: UIView {
    var paperStyle: NotesSettings.PaperStyle = .plain {
        didSet { if paperStyle != oldValue { setNeedsDisplay() } }
    }
    var contentOffset: CGPoint = .zero {
        didSet { if contentOffset != oldValue && paperStyle != .plain { setNeedsDisplay() } }
    }
    var topInset: CGFloat = 8 {
        didSet { if topInset != oldValue && paperStyle != .plain { setNeedsDisplay() } }
    }
    var gridOriginX: CGFloat = 20 {
        didSet { if gridOriginX != oldValue && paperStyle == .grid { setNeedsDisplay() } }
    }
    /// Minimum Y in view coordinates (starts paper ruling cleanly below a scrolling header).
    var minDrawY: CGFloat = 0 {
        didSet { if minDrawY != oldValue && paperStyle != .plain { setNeedsDisplay() } }
    }
    /// Optional Y limit in view coordinates (stops paper ruling cleanly above a footer).
    var maxDrawY: CGFloat? {
        didSet { if maxDrawY != oldValue && paperStyle != .plain { setNeedsDisplay() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func draw(_ rect: CGRect) {
        guard paperStyle != .plain, let ctx = UIGraphicsGetCurrentContext() else { return }
        let startY = max(0, minDrawY)
        let limitY = min(bounds.height, maxDrawY ?? bounds.height)
        guard limitY > startY else { return }
        let step = MarkdownHighlighter.ruledLineHeight
        let scale = max(traitCollection.displayScale, 1)
        let pixel = 1 / scale

        ctx.setStrokeColor(BinderPalette.paperLineUIColor.cgColor)
        ctx.setLineWidth(pixel)

        // Horizontal ruled lines aligned pixel-for-pixel to the fixed body line height.
        let firstLineContentY = topInset + step
        var y = firstLineContentY - contentOffset.y
        if y < startY {
            let skips = ceil((startY - y) / step)
            y += skips * step
        }
        while y < limitY {
            let aligned = floor(y * scale) / scale + pixel * 0.5
            ctx.move(to: CGPoint(x: 0, y: aligned))
            ctx.addLine(to: CGPoint(x: bounds.width, y: aligned))
            y += step
        }

        // Vertical grid lines at the same rhythm as horizontal lines.
        if paperStyle == .grid {
            var x = gridOriginX.truncatingRemainder(dividingBy: step)
            if x < 0 { x += step }
            while x < bounds.width {
                let aligned = floor(x * scale) / scale + pixel * 0.5
                ctx.move(to: CGPoint(x: aligned, y: startY))
                ctx.addLine(to: CGPoint(x: aligned, y: limitY))
                x += step
            }
        }
        ctx.strokePath()
    }
}

/// The text view plus optional SwiftUI scrolling header (page title, rule, date,
/// section/field chips) and footer (attachments, sub-notes, backlinks). Both are
/// siblings of the text view, moved in lockstep with `contentOffset`, while the
/// text view's pan recognizer lives on this container so dragging anywhere scrolls.
final class EditorContainerView: UIView {
    /// Text, header and footer never run wider than this; on wider screens
    /// (iPhone Duo open, sidebar hidden) the extra becomes equal side margins.
    static let maxPageWidth: CGFloat = 700

    /// The editor's own insets; the side margin is added on top.
    var baseTextInsets: UIEdgeInsets = .zero {
        didSet { if baseTextInsets != oldValue { applyTextInsets() } }
    }

    private var sideMargin: CGFloat {
        max(0, floor((bounds.width - Self.maxPageWidth) / 2))
    }

    private let paperView = PaperBackgroundView(frame: .zero)
    let textView = NoteTextView(frame: .zero, textContainer: nil)
    private var headerHost: UIHostingController<AnyView>?
    private var footerHost: UIHostingController<AnyView>?
    private var didAttachPanRecognizer = false
    private var didApplyInitialHeaderOffset = false
    private var headerHeight: CGFloat = 0 {
        didSet {
            guard headerHeight != oldValue else { return }
            applyHeaderInset(previousHeight: oldValue)
        }
    }
    private var footerHeight: CGFloat = 0 {
        didSet { if footerHeight != oldValue { positionFooter() } }
    }

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        backgroundColor = .systemBackground
        addSubview(paperView)
        addSubview(textView)
        textView.onContentSizeChange = { [weak self] in self?.positionFooter() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setPaperStyle(_ style: NotesSettings.PaperStyle) {
        let desiredLineHeight: CGFloat? = style == .plain ? nil : MarkdownHighlighter.ruledLineHeight
        if textView.fixedLineHeight != desiredLineHeight {
            textView.fixedLineHeight = desiredLineHeight
            textView.restyle()
        }
        paperView.paperStyle = style
        syncPaperMetrics()
    }

    func syncPaperMetrics() {
        paperView.topInset = textView.textContainerInset.top
        paperView.gridOriginX = textView.textContainerInset.left + textView.textContainer.lineFragmentPadding
        paperView.minDrawY = headerHeight > 0 ? max(0, -textView.contentOffset.y) : 0
        paperView.contentOffset = textView.contentOffset
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if paperView.frame != bounds { paperView.frame = bounds }
        if textView.frame != bounds { textView.frame = bounds }
        applyTextInsets()
        positionHeader()
        positionFooter()
    }

    /// Base insets plus the centering margin, then the paper lines follow.
    private func applyTextInsets() {
        let margin = sideMargin
        var insets = baseTextInsets
        insets.left += margin
        insets.right += margin
        if textView.textContainerInset != insets {
            textView.textContainerInset = insets
        }
        syncPaperMetrics()
    }

    private func ensurePanRecognizer() {
        guard !didAttachPanRecognizer else { return }
        didAttachPanRecognizer = true
        addGestureRecognizer(textView.panGestureRecognizer)
    }

    /// Shows `content` above the first line of text, scrolling away with the page.
    func setHeader(_ content: AnyView?) {
        guard let content else {
            headerHost?.view.removeFromSuperview()
            headerHost = nil
            headerHeight = 0
            didApplyInitialHeaderOffset = false
            textView.contentInset.top = 0
            syncPaperMetrics()
            return
        }
        let root = AnyView(
            content
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak self] height in
                    self?.headerHeight = ceil(height)
                }
        )
        if let headerHost {
            headerHost.rootView = root
        } else {
            let host = UIHostingController(rootView: root)
            host.view.backgroundColor = .clear
            host.safeAreaRegions = []
            addSubview(host.view)
            headerHost = host
            ensurePanRecognizer()
            positionHeader()
        }
    }

    private func applyHeaderInset(previousHeight: CGFloat) {
        let oldTopOffset = -(textView.adjustedContentInset.top)
        let wasNearTop = !didApplyInitialHeaderOffset || textView.contentOffset.y <= oldTopOffset + 4
        if textView.contentInset.top != headerHeight {
            textView.contentInset.top = headerHeight
        }
        if wasNearTop && headerHeight > 0 {
            let newTopOffset = -(textView.adjustedContentInset.top)
            if abs(textView.contentOffset.y - newTopOffset) > 0.5 {
                textView.contentOffset.y = newTopOffset
            }
            didApplyInitialHeaderOffset = true
        }
        positionHeader()
        syncPaperMetrics()
        positionFooter()
    }

    func positionHeader() {
        guard let view = headerHost?.view else { return }
        let top = -headerHeight - textView.contentOffset.y
        let margin = sideMargin
        let frame = CGRect(x: margin, y: top, width: bounds.width - 2 * margin, height: max(headerHeight, 1))
        if view.frame != frame { view.frame = frame }
    }

    /// Shows `content` under the text, or removes the footer when nil.
    func setFooter(_ content: AnyView?) {
        guard let content else {
            footerHost?.view.removeFromSuperview()
            footerHost = nil
            footerHeight = 0
            textView.contentInset.bottom = 0
            paperView.maxDrawY = nil
            return
        }
        let root = AnyView(
            content
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .top)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak self] height in
                    self?.footerHeight = ceil(height)
                }
        )
        if let footerHost {
            footerHost.rootView = root
        } else {
            let host = UIHostingController(rootView: root)
            host.view.backgroundColor = .clear
            host.safeAreaRegions = []
            addSubview(host.view)
            footerHost = host
            ensurePanRecognizer()
            positionFooter()
        }
    }

    /// Keeps the footer just under the last line, wherever the text is scrolled.
    func positionFooter() {
        guard let view = footerHost?.view else {
            paperView.maxDrawY = nil
            return
        }
        if textView.contentInset.bottom != footerHeight { textView.contentInset.bottom = footerHeight }
        view.isHidden = footerHeight <= 0
        guard footerHeight > 0 else {
            paperView.maxDrawY = nil
            return
        }
        let top = textView.contentSize.height - textView.contentOffset.y
        paperView.maxDrawY = top
        let margin = sideMargin
        let frame = CGRect(x: margin, y: top, width: bounds.width - 2 * margin, height: max(footerHeight, 1))
        if view.frame != frame { view.frame = frame }
    }
}

/// Decides whether the checkbox/link tap recognizer takes a touch. A
/// separate object, because the text view is already the delegate of its own
/// scrolling recognizers.
@MainActor
private final class MarkTapDelegate: NSObject, UIGestureRecognizerDelegate {
    weak var textView: NoteTextView?

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let textView else { return false }
        return textView.hasMark(at: touch.location(in: textView))
    }

    /// The text view's own taps wait, so tapping a checkbox doesn't also move
    /// the caret or raise the keyboard.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        other is UITapGestureRecognizer || other is UILongPressGestureRecognizer
    }
}

// MARK: - Suggestions

/// Something the keyboard bar offers while typing `#`, `[[` or `/`.
struct EditorSuggestion: Identifiable, Equatable {
    enum Action: Equatable {
        case topic(UUID)
        case newTopic(String)
        case link(String)
        case field(UUID)
        case newField
        case subNote
        case checklist
        case heading
        case today
        case linkNote
        case attachPhoto
        case attachFile
    }

    let id: String
    let title: String
    let systemImage: String
    var color: String?
    let action: Action
}

/// What the editor can look up and do beyond plain typing.
struct EditorContext {
    /// False for sub-notes, which take their parent's topics.
    var allowsTopics = true
    var topics: (String) -> [EditorSuggestion] = { _ in [] }
    var links: (String) -> [EditorSuggestion] = { _ in [] }
    var commands: (String) -> [EditorSuggestion] = { _ in [] }
    /// Side effects of a chosen suggestion after its token is removed
    /// (filing under a topic, opening a field editor…).
    var perform: (EditorSuggestion.Action) -> Void = { _ in }
    var openLink: (String) -> Void = { _ in }
    /// Tapping the Attach button on the keyboard formatting ribbon.
    var onAttach: (() -> Void)?
}

@MainActor @Observable
final class EditorBarState {
    enum Token: Equatable { case topic, link, command }

    var token: Token?
    var suggestions: [EditorSuggestion] = []
    var allowsTopics = false
    var hasContext = false
    var allowsAttach = false
}

/// The OneNote-style formatting ribbon above the keyboard: scrollable text, list,
/// indent, attach and insert controls on the left with Hide Keyboard pinned right,
/// swapping to live suggestions while a `#topic`, `[[link` or `/command` is typed.
struct EditorBar: View {
    let state: EditorBarState
    let onFormat: (Format) -> Void
    let onChoose: (EditorSuggestion) -> Void

    enum Format {
        case bold, italic, heading, checklist, bullet, numbered, indent, outdent
        case attach, link, topic, command, dismiss
    }

    var body: some View {
        HStack(spacing: 0) {
            if state.token != nil && !state.suggestions.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(state.suggestions) { suggestion in
                            Button { onChoose(suggestion) } label: {
                                Label {
                                    Text(suggestion.title).lineLimit(1)
                                } icon: {
                                    Image(systemName: suggestion.systemImage)
                                        .foregroundStyle(suggestion.color.map { TopicStyle.color($0) } ?? libraryTint)
                                }
                                .font(.subheadline.weight(.medium))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("suggestion-\(suggestion.title)")
                        }
                    }
                    .padding(.horizontal, 8)
                }
                .scrollIndicators(.hidden)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 2) {
                        button("bold", "Bold", .bold)
                        button("italic", "Italic", .italic)
                        button("textformat.size", "Heading", .heading)
                        ribbonDivider
                        button("checklist", "Checklist", .checklist)
                        button("list.bullet", "Bulleted List", .bullet)
                        button("list.number", "Numbered List", .numbered)
                        button("increase.indent", "Indent", .indent)
                        button("decrease.indent", "Outdent", .outdent)
                        if state.hasContext {
                            ribbonDivider
                            if state.allowsAttach { button("paperclip", "Attach", .attach) }
                            button("link", "Link to Note", .link)
                            if state.allowsTopics { button("number", "Add Topic", .topic) }
                            button("slash.circle", "Commands", .command)
                        }
                    }
                    .padding(.horizontal, 6)
                }
                .scrollIndicators(.hidden)

                ribbonDivider
                button("keyboard.chevron.compact.down", "Hide Keyboard", .dismiss)
                    .padding(.trailing, 4)
            }
        }
        .frame(height: 44)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private var ribbonDivider: some View {
        Rectangle()
            .fill(Color(uiColor: .separator))
            .frame(width: 0.5, height: 20)
            .padding(.horizontal, 4)
    }

    private func button(_ systemImage: String, _ label: String, _ format: Format) -> some View {
        Button { onFormat(format) } label: {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .regular))
                .frame(width: 38, height: 38)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .accessibilityLabel(label)
    }
}

// MARK: - SwiftUI wrapper

/// Lets the page title hand the cursor to the body immediately on Return,
/// inside the same key press, so fast typing after Return lands in the body
/// instead of racing SwiftUI's next update.
@MainActor
final class EditorFocusRelay {
    fileprivate weak var textView: UITextView?

    /// Puts the cursor at `caret` in the body and focuses it. False if the
    /// body isn't on screen yet (the caller then falls back to `focusTrigger`).
    func focusBody(caret: Int) -> Bool {
        guard let textView, textView.window != nil else { return false }
        guard textView.becomeFirstResponder() else { return false }
        // After gaining focus, so a focus change can't reset the selection.
        let length = (textView.text as NSString).length
        textView.selectedRange = NSRange(location: min(max(caret, 0), length), length: 0)
        return true
    }
}

/// SwiftUI wrapper. The text view owns the text while editing; every change
/// is reported through `onChange`, which the model debounces into encrypted drafts.
struct NoteEditor: UIViewRepresentable {
    let initialText: String
    var focusOnAppear: Bool
    var context: EditorContext?
    /// Shown above the first line of text, scrolling away with the page.
    var header: AnyView?
    /// Shown under the last line of text, scrolling with it.
    var footer: AnyView?
    /// Whether the first line is styled as a title (false on the OneNote page canvas).
    var highlightFirstLineAsTitle = true
    /// Optional stationery ruling drawn behind the text.
    var paperStyle: NotesSettings.PaperStyle = .plain
    /// Canvas background color behind the text and paper ruling.
    var pageBackgroundColor: UIColor = .systemBackground
    /// Text container insets (tuned so the OneNote canvas aligns cleanly with its title).
    var textInsets = UIEdgeInsets(top: 8, left: 11, bottom: 24, right: 11)
    /// Bumped whenever the parent replaces `initialText` programmatically (e.g. Title Return split).
    var bodySyncToken: Int = 0
    /// Caret offset to restore when `bodySyncToken` bumps (nil keeps end of text).
    var syncCaretOffset: Int?
    /// Bumped when the parent wants to move focus into the body editor (e.g. Title Return).
    var focusTrigger: Int = 0
    /// Registered with the body text view for synchronous focus hand-off.
    var focusRelay: EditorFocusRelay?
    let onChange: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onChange: onChange)
    }

    func makeUIView(context: Context) -> EditorContainerView {
        let container = EditorContainerView()
        container.backgroundColor = pageBackgroundColor
        let textView = container.textView
        let coordinator = context.coordinator
        coordinator.container = container
        coordinator.context = self.context
        coordinator.lastSyncToken = bodySyncToken
        coordinator.lastFocusTrigger = focusTrigger
        textView.delegate = coordinator
        textView.highlightFirstLineAsTitle = highlightFirstLineAsTitle
        container.baseTextInsets = textInsets
        focusRelay?.textView = textView
        textView.text = initialText
        coordinator.lastText = initialText
        coordinator.attach(to: textView)
        textView.restyle()
        container.setPaperStyle(paperStyle)
        container.setHeader(header)
        container.setFooter(footer)
        if focusOnAppear {
            DispatchQueue.main.async {
                textView.becomeFirstResponder()
                if !initialText.isEmpty {
                    let end = (textView.text as NSString).length
                    textView.selectedRange = NSRange(location: end, length: 0)
                }
            }
        }
        return container
    }

    func updateUIView(_ uiView: EditorContainerView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onChange = onChange
        coordinator.context = self.context
        uiView.backgroundColor = pageBackgroundColor
        if uiView.textView.highlightFirstLineAsTitle != highlightFirstLineAsTitle {
            uiView.textView.highlightFirstLineAsTitle = highlightFirstLineAsTitle
            uiView.textView.restyle()
        }
        if uiView.baseTextInsets != textInsets {
            uiView.baseTextInsets = textInsets
        }
        uiView.setPaperStyle(paperStyle)
        uiView.setHeader(header)
        uiView.setFooter(footer)

        if coordinator.lastSyncToken != bodySyncToken {
            coordinator.lastSyncToken = bodySyncToken
            if uiView.textView.text != initialText {
                uiView.textView.text = initialText
                coordinator.lastText = initialText
                uiView.textView.restyle()
            }
            let maxOffset = (uiView.textView.text as NSString).length
            let caret = min(syncCaretOffset ?? maxOffset, maxOffset)
            uiView.textView.selectedRange = NSRange(location: caret, length: 0)
        }
        if coordinator.lastFocusTrigger != focusTrigger {
            coordinator.lastFocusTrigger = focusTrigger
            if uiView.window != nil {
                uiView.textView.becomeFirstResponder()
            } else {
                DispatchQueue.main.async {
                    uiView.textView.becomeFirstResponder()
                }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var onChange: (String) -> Void
        var context: EditorContext? {
            didSet {
                bar.hasContext = context != nil
                bar.allowsTopics = context?.allowsTopics ?? false
                bar.allowsAttach = context?.onAttach != nil
            }
        }
        var lastText = ""
        var lastSyncToken = 0
        var lastFocusTrigger = 0
        let bar = EditorBarState()
        weak var container: EditorContainerView?
        private weak var textView: NoteTextView?
        private var barHost: UIHostingController<EditorBar>?
        /// The token being completed and where it is.
        private var tokenRange: NSRange?

        init(onChange: @escaping (String) -> Void) {
            self.onChange = onChange
        }

        func attach(to textView: NoteTextView) {
            self.textView = textView
            let host = UIHostingController(rootView: EditorBar(state: bar, onFormat: { [weak self] in self?.format($0) },
                                                               onChoose: { [weak self] in self?.choose($0) }))
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
            host.view.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
            host.view.autoresizingMask = [.flexibleWidth]
            barHost = host
            textView.inputAccessoryView = host.view
            textView.onToggleCheckbox = { [weak self, weak textView] in
                guard let textView else { return }
                self?.textChanged(textView)
            }
            textView.onOpenLink = { [weak self] title in self?.context?.openLink(title) }
        }

        func textViewDidChange(_ textView: UITextView) {
            textChanged(textView)
        }

        private func textChanged(_ textView: UITextView) {
            (textView as? NoteTextView)?.restyle()
            if textView.text != lastText {
                lastText = textView.text
                onChange(textView.text)
            }
            updateToken(textView)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            updateToken(textView)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            container?.positionHeader()
            container?.syncPaperMetrics()
            container?.positionFooter()
        }

        /// Return continues a list (or ends it on an empty item).
        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard text == "\n", range.length == 0, let textView = textView as? NoteTextView,
                  textView.markedTextRange == nil else { return true }
            let string = textView.text as NSString
            let line = string.lineRange(for: NSRange(location: range.location, length: 0))
            let beforeCaret = string.substring(with: NSRange(location: line.location, length: range.location - line.location))
            guard let list = ListMarker(line: beforeCaret) else { return true }
            if list.isEmptyItem {
                // An empty item ends the list: remove its marker instead of continuing.
                textView.replaceText(NSRange(location: line.location, length: range.location - line.location), with: list.indent)
                textChanged(textView)
                return false
            }
            textView.replaceText(range, with: "\n" + list.indent + list.next)
            textChanged(textView)
            return false
        }

        // MARK: Formatting

        func format(_ format: EditorBar.Format) {
            guard let textView else { return }
            switch format {
            case .bold:
                textView.toggleInlineWrap("**")
            case .italic:
                textView.toggleInlineWrap("*")
            case .checklist:
                textView.transformLines { ListMarker.toggleChecklist($0) }
            case .bullet:
                textView.transformLines { ListMarker.toggleBullet($0) }
            case .numbered:
                textView.transformLinesIndexed { index, line in ListMarker.toggleNumbered(line, number: index + 1) }
            case .indent:
                textView.transformLines { ListMarker.indent($0) }
            case .outdent:
                textView.transformLines { ListMarker.outdent($0) }
            case .heading:
                textView.transformLines { ListMarker.cycleHeading($0) }
            case .attach:
                Haptics.selection()
                context?.onAttach?()
                return
            case .link:
                insertToken("[[", in: textView)
            case .topic:
                insertToken("#", in: textView)
            case .command:
                insertToken("/", atLineStart: true, in: textView)
            case .dismiss:
                textView.resignFirstResponder()
                return
            }
            Haptics.selection()
            textChanged(textView)
        }

        /// Inserts a token trigger, with a space or new line before it when needed.
        private func insertToken(_ trigger: String, atLineStart: Bool = false, in textView: NoteTextView) {
            let string = textView.text as NSString
            let caret = textView.selectedRange.location
            var prefix = ""
            if caret > 0 {
                let previous = string.character(at: caret - 1)
                if atLineStart, previous != 0x0A { prefix = "\n" } else if !atLineStart, previous != 0x0A, previous != 0x20 { prefix = " " }
            }
            textView.replaceText(textView.selectedRange, with: prefix + trigger)
        }

        // MARK: Tokens

        private func updateToken(_ textView: UITextView) {
            guard let context, textView.isFirstResponder else { return clearToken() }
            let selection = textView.selectedRange
            guard selection.length == 0 else { return clearToken() }
            let string = textView.text as NSString
            let line = string.lineRange(for: NSRange(location: selection.location, length: 0))
            let prefix = string.substring(with: NSRange(location: line.location, length: selection.location - line.location))

            if let found = EditorToken.find(in: prefix, allowsTopics: context.allowsTopics) {
                tokenRange = NSRange(location: line.location + found.offset, length: selection.location - line.location - found.offset)
                bar.token = found.kind
                switch found.kind {
                case .topic:
                    var suggestions = context.topics(found.query)
                    let trimmed = found.query.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty, !suggestions.contains(where: { $0.title.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                        suggestions.append(EditorSuggestion(id: "new-topic", title: "New Topic “\(trimmed)”", systemImage: "plus",
                                                            action: .newTopic(trimmed)))
                    }
                    bar.suggestions = suggestions
                case .link:
                    var suggestions = context.links(found.query)
                    let trimmed = found.query.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty, !suggestions.contains(where: { $0.title.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                        suggestions.append(EditorSuggestion(id: "new-link", title: "New Note “\(trimmed)”", systemImage: "plus",
                                                            action: .link(trimmed)))
                    }
                    bar.suggestions = suggestions
                case .command:
                    bar.suggestions = context.commands(found.query)
                }
            } else {
                clearToken()
            }
        }

        private func clearToken() {
            tokenRange = nil
            if bar.token != nil { bar.token = nil }
            if !bar.suggestions.isEmpty { bar.suggestions = [] }
        }

        func choose(_ suggestion: EditorSuggestion) {
            guard let textView, let range = tokenRange else { return }
            Haptics.selection()
            switch suggestion.action {
            case .link(let title):
                textView.replaceText(range, with: "[[\(title)]]")
            case .checklist:
                textView.replaceText(range, with: "")
                textView.transformLines { ListMarker.toggleChecklist($0) }
            case .heading:
                textView.replaceText(range, with: "")
                textView.transformLines { ListMarker.cycleHeading($0) }
            case .today:
                textView.replaceText(range, with: Date.now.formatted(date: .abbreviated, time: .omitted))
            case .linkNote:
                textView.replaceText(range, with: "[[")
            default:
                // Remove the token, and a space left behind it.
                var removal = range
                let string = textView.text as NSString
                if removal.location > 0, removal.location + removal.length == string.length || string.character(at: removal.location + removal.length) == 0x0A,
                   string.character(at: removal.location - 1) == 0x20 {
                    removal = NSRange(location: removal.location - 1, length: removal.length + 1)
                }
                textView.replaceText(removal, with: "")
            }
            textChanged(textView)
            context?.perform(suggestion.action)
        }
    }
}

/// Finding the `#topic`, `[[link` or `/command` being typed before the caret.
enum EditorToken {
    /// - Parameter prefix: the current line up to the caret.
    static func find(in prefix: String, allowsTopics: Bool) -> (kind: EditorBarState.Token, query: String, offset: Int)? {
        let ns = prefix as NSString
        // [[link: an unclosed "[[" on this line, not too long ago.
        let open = ns.range(of: "[[", options: .backwards)
        if open.location != NSNotFound {
            let query = ns.substring(from: open.location + 2)
            if !query.contains("]"), !query.contains("["), query.count <= 60 {
                return (.link, query, open.location)
            }
        }
        // /command at the start of a line.
        if let match = command.firstMatch(in: prefix, range: NSRange(location: 0, length: ns.length)) {
            return (.command, ns.substring(with: match.range(at: 2)), match.range(at: 1).location)
        }
        // #topic after a space or at the start of a line ("# " is a heading).
        if allowsTopics, let match = topic.firstMatch(in: prefix, range: NSRange(location: 0, length: ns.length)) {
            return (.topic, ns.substring(with: match.range(at: 2)), match.range(at: 1).location)
        }
        return nil
    }

    private static let command = try! NSRegularExpression(pattern: "^[ \\t]*(/([\\p{L}\\p{N}]*))$")
    private static let topic = try! NSRegularExpression(pattern: "(?:^|[ \\t])(#([\\p{L}\\p{N}_\\-]*))$")
}

/// List markers at the start of a line: "- ", "- [ ] ", "1. ".
struct ListMarker {
    let indent: String
    /// The marker to start the next line with.
    let next: String
    let isEmptyItem: Bool

    private static let pattern = try! NSRegularExpression(pattern: "^([ \\t]*)([-*+] \\[[ xX]\\] |[-*+] |(\\d{1,9})([.)]) )(.*)$")

    init?(line: String) {
        let ns = line as NSString
        guard let match = Self.pattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        indent = ns.substring(with: match.range(at: 1))
        let marker = ns.substring(with: match.range(at: 2))
        if match.range(at: 3).location != NSNotFound, let number = Int(ns.substring(with: match.range(at: 3))) {
            next = "\(number + 1)\(ns.substring(with: match.range(at: 4))) "
        } else if marker.contains("[") {
            next = String(marker.prefix(1)) + " [ ] "
        } else {
            next = marker
        }
        isEmptyItem = ns.substring(with: match.range(at: 5)).trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static let checklist = try! NSRegularExpression(pattern: "^([ \\t]*)[-*+] \\[[ xX]\\] ")
    private static let bullet = try! NSRegularExpression(pattern: "^([ \\t]*)([-*+]|\\d{1,9}[.)]) ")
    private static let numbered = try! NSRegularExpression(pattern: "^([ \\t]*)\\d{1,9}[.)] ")
    private static let heading = try! NSRegularExpression(pattern: "^(#{1,6}) ")

    private static func strip(_ regex: NSRegularExpression, _ line: String) -> (indent: String, rest: String)? {
        let ns = line as NSString
        guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (ns.substring(with: match.range(at: 1)), ns.substring(from: match.range.location + match.range.length))
    }

    private static func indentAndRest(_ line: String) -> (String, String) {
        let indent = String(line.prefix { $0 == " " || $0 == "\t" })
        return (indent, String(line.dropFirst(indent.count)))
    }

    static func toggleChecklist(_ line: String) -> String {
        if let stripped = strip(checklist, line) { return stripped.indent + stripped.rest }
        if let stripped = strip(bullet, line) { return stripped.indent + "- [ ] " + stripped.rest }
        let (indent, rest) = indentAndRest(line)
        return indent + "- [ ] " + rest
    }

    static func toggleBullet(_ line: String) -> String {
        if let stripped = strip(checklist, line) { return stripped.indent + "- " + stripped.rest }
        if let stripped = strip(bullet, line) { return stripped.indent + stripped.rest }
        let (indent, rest) = indentAndRest(line)
        return indent + "- " + rest
    }

    static func toggleNumbered(_ line: String, number: Int) -> String {
        if let stripped = strip(numbered, line) { return stripped.indent + stripped.rest }
        if let stripped = strip(checklist, line) { return stripped.indent + "\(number). " + stripped.rest }
        if let stripped = strip(bullet, line) { return stripped.indent + "\(number). " + stripped.rest }
        let (indent, rest) = indentAndRest(line)
        return indent + "\(number). " + rest
    }

    static func indent(_ line: String) -> String {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return line }
        return "  " + line
    }

    static func outdent(_ line: String) -> String {
        if line.hasPrefix("\t") { return String(line.dropFirst()) }
        if line.hasPrefix("  ") { return String(line.dropFirst(2)) }
        if line.hasPrefix(" ") { return String(line.dropFirst()) }
        return line
    }

    /// None → "# " → "## " → "### " → none.
    static func cycleHeading(_ line: String) -> String {
        let ns = line as NSString
        if let match = heading.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
            let level = match.range(at: 1).length
            let rest = ns.substring(from: match.range.length)
            return level >= 3 ? rest : String(repeating: "#", count: level + 1) + " " + rest
        }
        return "# " + line
    }
}
