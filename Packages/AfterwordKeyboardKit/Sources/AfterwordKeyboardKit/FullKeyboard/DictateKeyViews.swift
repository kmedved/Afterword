import UIKit
import AfterwordCore

/// The Dictate key, at the strip's trailing end. Warm session: a teal core, and a hold records here.
/// Otherwise the plain mark: the keyboard dictates itself, says why it can't with Open
/// Afterword, or (before iOS 26) opens Afterword's warm session to record.
/// A tap dictates, a hold dictates until released (push to talk), and sliding opens the
/// style menu (`DictateKeyGesture`).
@MainActor
final class DictateKeyControl: UIControl {
    var palette = FullKeyboardPalette(isDark: false) { didSet { if palette != oldValue { setNeedsDisplay() } } }
    var isWarm = false { didSet { if isWarm != oldValue { setNeedsDisplay(); updateAccessibility() } } }
    /// A tap opens Afterword to record there (before iOS 26, where the keyboard can't dictate itself).
    var opensAppToDictate = false { didSet { if opensAppToDictate != oldValue { updateAccessibility() } } }
    /// The drawn keycap inside the control's (larger) touch target.
    var keycapFrame: CGRect = .zero { didSet { if keycapFrame != oldValue { setNeedsDisplay() } } }
    /// The suggestions' line in this view's coordinates (`KeyboardMetrics.stripTextCenter`): the
    /// mark centres on it, beside the words.
    var markCenterY: CGFloat? { didSet { if markCenterY != oldValue { setNeedsDisplay() } } }

    /// The finger landed on the key, with when (wall clock, from the touch's own timestamp).
    var onPress: ((TimeInterval) -> Void)?
    /// The press became a slide (the menu) or was cancelled before it was a tap or a hold.
    var onPressAbandoned: (() -> Void)?
    /// A quick tap (or accessibility activate): toggle-style dictate, never release-to-send.
    var onTap: (() -> Void)?
    /// A still hold crossed `DictateKeyGesture.holdDuration`: push to talk start.
    var onHold: (() -> Void)?
    /// The finger lifted after a still hold: push to talk's finish.
    var onHoldRelease: (() -> Void)?
    /// The touch was cancelled by iOS after a hold already fired (user will finish via Done instead).
    var onHoldCancel: (() -> Void)?
    /// Points are in this control's coordinates.
    var onMenuOpen: ((CGPoint) -> Void)?
    var onMenuDrag: ((CGPoint) -> Void)?
    var onMenuRelease: ((CGPoint) -> Void)?
    /// Yields a new touch in the strip's bottom rim to row 1 while actively typing.
    var yieldsTouch: ((CGPoint) -> Bool)?

    private var gesture = DictateKeyGesture()
    private var holdWork: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .button
        updateAccessibility()
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Dictation styles") { [weak self] _ in
                guard let self else { return false }
                self.onMenuOpen?(CGPoint(x: self.bounds.midX, y: self.bounds.midY))
                return true
            },
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { setNeedsDisplay() } }
    }

    private func updateAccessibility() {
        accessibilityLabel = opensAppToDictate ? "Open Afterword to dictate" : "Dictate"
        accessibilityHint = "Tap to dictate, hold to talk, slide for styles"
    }

    override func accessibilityActivate() -> Bool {
        (onTap ?? onHold)?()
        return true
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard super.point(inside: point, with: event) else { return false }
        if !isTracking, yieldsTouch?(point) == true { return false }
        return true
    }

    /// Drawn mark size: 30 pt in Apple's 34 pt strip capsule.
    nonisolated static func markSize(room: CGFloat) -> CGFloat {
        min(30, min(room, max(room * 0.85, room - 4)))
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        gesture.touchDown(at: touch.location(in: self))
        isHighlighted = true
        holdWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.holdElapsed() }
        holdWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + DictateKeyGesture.holdDuration, execute: work)
        onPress?(Date().timeIntervalSince1970 - max(0, ProcessInfo.processInfo.systemUptime - touch.timestamp))
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        let point = touch.location(in: self)
        switch gesture.touchMoved(to: point) {
        case .openMenu:
            stopTimer()
            isHighlighted = false
            onPressAbandoned?()
            onMenuOpen?(point)
        case .dragMenu:
            onMenuDrag?(point)
        default:
            break
        }
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        stopTimer()
        isHighlighted = false
        switch gesture.touchUp() {
        case .releaseMenu:
            if let touch { onMenuRelease?(touch.location(in: self)) }
        case .tap:
            (onTap ?? onHold)?()
        case .release:
            onHoldRelease?()
        default:
            break
        }
    }

    override func cancelTracking(with event: UIEvent?) {
        stopTimer()
        isHighlighted = false
        let wasFired = gesture.state == .fired
        if gesture.cancel() == .abandon {
            onPressAbandoned?()
        } else if wasFired {
            onHoldCancel?()
        }
    }

    private func holdElapsed() {
        holdWork = nil
        guard gesture.holdElapsed() == .hold else { return }
        isHighlighted = false
        onHold?()
    }

    private func stopTimer() {
        holdWork?.cancel()
        holdWork = nil
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let cap = keycapFrame == .zero ? bounds : keycapFrame
        // The mark sits on the suggestions' line, as tall as fits evenly around it there (27 pt,
        // the height of iOS's globe and dictation glyphs below the keyboard, or less where the
        // line leaves less room), and so does its pressed chip.
        let markMidY = markCenterY ?? cap.midY
        let room = 2 * min(markMidY - cap.minY, cap.maxY - markMidY)
        if isHighlighted {
            // The mark floats on iOS's glass at rest; draw its capsule only while pressed.
            let fill = isWarm ? palette.stripHexWarmPressedFill : palette.stripHexPressedFill
            fill.setFill()
            let chip = CGRect(x: cap.minX, y: markMidY - room / 2, width: cap.width, height: room)
            UIBezierPath(roundedRect: chip, cornerRadius: room / 2).fill()
        }
        let markSize = Self.markSize(room: room)
        let markRect = CGRect(x: cap.midX - markSize / 2, y: markMidY - markSize / 2, width: markSize, height: markSize)
        // A tap dictates inside the keyboard now, so no ↗ "opens Afterword" badge.
        DictateMarkPath.draw(in: context, rect: markRect, color: palette.textBase, coreColor: isWarm ? palette.warmCore : nil)
    }
}

/// The recording strip's one spring family (Kit's motion tokens, no bounce): the bar, its
/// dots, ✕ and ✓, and the spinner all move on these, so nothing in the strip runs on its own clock.
enum StripMotion {
    /// Things arriving: ✕ and ✓, the Dictate key coming back, the spinner, the dots cooling.
    static let settle: TimeInterval = 0.3
    /// Things leaving, a fifth quicker.
    static let settleExit: TimeInterval = 0.24
    /// The soft edge the dots come out of the Dictate key behind, across the bar, and home again.
    static let grow: TimeInterval = 0.4
    static let shrink: TimeInterval = 0.32
    /// ✓'s mark handing its spot to the spinner.
    static let markExit: TimeInterval = 0.15
    /// Reduce Motion: a fade and nothing else.
    static let reducedFade: TimeInterval = 0.18
    /// ✕, ✓ and the Dictate key start this much smaller and grow into place as they fade in.
    static let controlScale: CGFloat = 0.86

    @MainActor static var reduced: Bool { UIAccessibility.isReduceMotionEnabled }

    /// A no-bounce spring. `fresh`: the values were only just set (nothing on screen yet), so the
    /// spring starts from them, not from what the layer last showed.
    @MainActor static func animate(
        _ duration: TimeInterval,
        delay: TimeInterval = 0,
        fresh: Bool = false,
        _ changes: @escaping @MainActor @Sendable () -> Void,
        completion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        UIView.animate(
            springDuration: duration, bounce: 0, initialSpringVelocity: 0, delay: delay,
            options: fresh ? [.allowUserInteraction] : [.beginFromCurrentState, .allowUserInteraction],
            animations: changes, completion: completion
        )
    }
}

/// While recording, this replaces the suggestion strip only, so the keys stay put: a
/// waveform well that takes the rest of the strip, then ✕ and Done, ✓ where the Dictate key was.
@MainActor
final class DictateRecordingPanel: UIView {
    var palette = FullKeyboardPalette(isDark: false) { didSet { if palette != oldValue { applyPalette() } } }
    var onDone: (() -> Void)?
    var onCancel: (() -> Void)?

    let scope = RecordingWaveformView()
    /// A live preview's words (`KeyboardLivePreview`), over a dimmed waveform; hidden without them.
    let previewLabel = UILabel()
    private let well = UIView()
    #if !AFTERWORD_DISTRIBUTION
    /// Personal builds' Training Capture: a tray while this dictation will be kept; tapping it
    /// keeps this one out (`KeyboardTrainingHooks.skipsCurrentDictation`).
    private let keepButton = UIButton(type: .custom)
    #endif
    private let cancelButton = PanelKeyButton()
    private let doneButton = PanelKeyButton()
    private let doneSpinner = UIActivityIndicatorView(style: .medium)
    private var currentPhase: RecordingPhase?
    private var showsSpinner = false
    var horizontalInset: CGFloat = 0 { didSet { setNeedsLayout() } }
    var metrics = KeyboardMetrics.portrait { didSet { setNeedsLayout() } }
    /// The x's a live dictation keeps to on the split keyboard (`KeyboardLayout.liveColumn`):
    /// the well, ✕ and ✓ stay between them. nil: the keys' own edges.
    var column: ClosedRange<CGFloat>? { didSet { if column != oldValue { setNeedsLayout() } } }

    init(loudness: @escaping () -> Float) {
        super.init(frame: .zero)
        scope.loudnessProvider = loudness

        well.layer.cornerRadius = 20
        well.layer.cornerCurve = .continuous
        well.clipsToBounds = true
        well.addSubview(scope)
        previewLabel.font = .systemFont(ofSize: 15, weight: .regular)
        previewLabel.lineBreakMode = .byTruncatingHead
        previewLabel.numberOfLines = 1
        previewLabel.isHidden = true
        previewLabel.isUserInteractionEnabled = false
        previewLabel.accessibilityLabel = String(localized: "Live preview")
        well.addSubview(previewLabel)
        #if !AFTERWORD_DISTRIBUTION
        keepButton.isHidden = true
        keepButton.addTarget(self, action: #selector(toggleKeep), for: .touchUpInside)
        well.addSubview(keepButton)
        #endif

        cancelButton.symbol = "xmark"
        cancelButton.accessibilityLabel = "Cancel dictation"
        cancelButton.addTarget(self, action: #selector(cancel), for: .touchUpInside)
        doneButton.symbol = "checkmark"
        doneButton.isPrimary = true
        doneButton.accessibilityLabel = "Done"
        doneButton.addTarget(self, action: #selector(done), for: .touchUpInside)

        doneSpinner.hidesWhenStopped = true
        doneSpinner.color = palette.keyText
        doneSpinner.isUserInteractionEnabled = false
        for view in [well, cancelButton, doneButton, doneSpinner] {
            addSubview(view)
        }
        applyPalette()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func tearDown() {
        scope.phase = .hidden
        scope.tearDown()
    }

    func update(phase: RecordingPhase, canStopWhileStarting: Bool = false) {
        let wasShowingSpinner = showsSpinner
        let firstUpdate = currentPhase == nil
        currentPhase = phase
        // While waiting for the first nonzero microphone sample, keep the waveform in `.starting` (muted pulse)
        // while allowing Done to appear and stop a committed recording if silence persists (e.g. muted mic).
        showsSpinner = phase == .processing || (phase == .starting && !canStopWhileStarting)
        scope.phase = phase
        doneButton.isEnabled = !showsSpinner
        doneButton.accessibilityLabel = switch phase {
        case .starting: canStopWhileStarting ? String(localized: "Done") : String(localized: "Starting microphone")
        case .processing: String(localized: "Transcribing")
        default: String(localized: "Done")
        }
        if !firstUpdate, showsSpinner != wasShowingSpinner {
            swapDone(toSpinner: showsSpinner)
        } else {
            doneButton.symbol = showsSpinner ? nil : "checkmark"
        }
        if firstUpdate {
            doneSpinner.alpha = showsSpinner ? 1 : 0
            doneSpinner.transform = .identity
            if showsSpinner { doneSpinner.startAnimating() } else { doneSpinner.stopAnimating() }
        }
        #if !AFTERWORD_DISTRIBUTION
        syncKeepButton()
        #endif
        setNeedsLayout()
    }

    #if !AFTERWORD_DISTRIBUTION
    private func syncKeepButton() {
        let on = KeyboardTrainingHooks.isDictationCaptureOn()
        keepButton.isHidden = !on
        guard on else { return }
        let keeps = !KeyboardTrainingHooks.skipsCurrentDictation
        let config = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        keepButton.setImage(
            UIImage(systemName: keeps ? "tray.and.arrow.down.fill" : "tray", withConfiguration: config)?
                .withTintColor(keeps ? palette.textBase : palette.textMuted.withAlphaComponent(0.5), renderingMode: .alwaysOriginal),
            for: .normal
        )
        keepButton.accessibilityLabel = keeps
            ? String(localized: "Keeping this dictation for training")
            : String(localized: "Not keeping this dictation")
        keepButton.accessibilityHint = keeps
            ? String(localized: "Keeps this one out of training")
            : String(localized: "Keeps this one for training")
    }

    @objc private func toggleKeep() {
        KeyboardTrainingHooks.skipsCurrentDictation.toggle()
        syncKeepButton()
    }
    #endif

    /// Shows a live preview's words over the waveform (dimmed), or the waveform alone for nil.
    func setPreview(_ text: String?) {
        let shown = !(text ?? "").isEmpty
        if previewLabel.text != text { previewLabel.text = text }
        previewLabel.accessibilityValue = text
        guard previewLabel.isHidden == shown else { return }
        previewLabel.isHidden = !shown
        scope.alpha = shown ? 0.25 : 1
    }

    /// ✕ and ✓ at rest (shown), or gone: ✓ a little smaller in the Dictate key's spot, and ✕ tucked
    /// under it, so ✕ slides out from ✓ as it comes. With Reduce Motion they only fade.
    func setControls(shown: Bool) {
        let moves = !StripMotion.reduced
        let s = StripMotion.controlScale
        let small = CGAffineTransform(scaleX: s, y: s)
        doneButton.alpha = shown ? 1 : 0
        cancelButton.alpha = shown ? 1 : 0
        doneButton.transform = shown || !moves ? .identity : small
        let tuck = doneButton.center.x - cancelButton.center.x
        cancelButton.transform = shown || !moves ? .identity : CGAffineTransform(translationX: tuck, y: 0).scaledBy(x: s, y: s)
        // The spinner in ✓'s spot leaves with it, into the Dictate key's spot.
        doneSpinner.alpha = shown && showsSpinner ? 1 : 0
        doneSpinner.transform = shown || !moves ? .identity : small
    }

    /// The well's frame in the panel: where the dots are.
    var wellFrame: CGRect { well.frame }

    /// The dots' side of the soft edge they come out of the Dictate key behind.
    var dotsMask: StripRevealMask? {
        get { well.mask as? StripRevealMask }
        set { well.mask = newValue }
    }

    /// ✓ hands its spot to the spinner (and back) on the scope's own spring: the mark fades
    /// and shrinks a little as the spinner grows in, so the button never stands empty.
    private func swapDone(toSpinner: Bool) {
        let animated = window != nil
        let moves = animated && !StripMotion.reduced
        let small = CGAffineTransform(scaleX: 0.6, y: 0.6)
        if toSpinner {
            doneSpinner.alpha = 0
            doneSpinner.transform = moves ? small : .identity
            doneSpinner.startAnimating()
        }
        let changes = {
            self.doneSpinner.alpha = toSpinner ? 1 : 0
            self.doneSpinner.transform = toSpinner || !moves ? .identity : small
        }
        guard animated else {
            doneButton.symbol = toSpinner ? nil : "checkmark"
            changes()
            if !toSpinner { doneSpinner.stopAnimating() }
            return
        }
        UIView.transition(
            with: doneButton,
            duration: toSpinner ? StripMotion.markExit : StripMotion.settle,
            options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState]
        ) {
            self.doneButton.symbol = toSpinner ? nil : "checkmark"
        }
        UIView.animate(
            springDuration: StripMotion.settle, bounce: 0, initialSpringVelocity: 0,
            delay: toSpinner ? 0.06 : 0,
            options: [.beginFromCurrentState, .allowUserInteraction], animations: changes
        ) { _ in
            if !toSpinner, !self.showsSpinner { self.doneSpinner.stopAnimating() }
        }
    }

    private func applyPalette() {
        previewLabel.textColor = palette.textBase
        scope.isDark = palette.isDark
        cancelButton.palette = palette
        doneButton.palette = palette
        // On the Done key, in a key's label colour.
        doneSpinner.color = palette.keyText
        #if !AFTERWORD_DISTRIBUTION
        syncKeepButton()
        #endif
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let innerLeft = column?.lowerBound ?? horizontalInset + metrics.side
        let innerRight = column?.upperBound ?? bounds.width - horizontalInset - metrics.side
        // The strip's pill height, as far below its top as its pills are (on the words' line).
        let rowH = metrics.stripPillHeight
        let rowY = metrics.stripInset

        doneButton.cornerRadius = rowH / 2
        cancelButton.cornerRadius = rowH / 2
        // Bounds and centre, not frames: ✕ and ✓ may be mid-scale as they come and go.
        let doneRect = CGRect(x: innerRight - rowH, y: rowY, width: rowH, height: rowH)
        let cancelRect = CGRect(x: doneRect.minX - 6 - rowH, y: rowY, width: rowH, height: rowH)
        for (button, rect) in [(doneButton, doneRect), (cancelButton, cancelRect)] {
            button.bounds = CGRect(origin: .zero, size: rect.size)
            button.center = CGPoint(x: rect.midX, y: rect.midY)
        }
        doneSpinner.center = CGPoint(x: doneRect.midX, y: doneRect.midY)

        well.frame = CGRect(x: innerLeft, y: rowY, width: max(24, cancelRect.minX - 6 - innerLeft), height: rowH)
        scope.frame = well.bounds
        previewLabel.frame = well.bounds.insetBy(dx: 12, dy: 0)
        #if !AFTERWORD_DISTRIBUTION
        keepButton.frame = CGRect(x: 2, y: 0, width: rowH, height: rowH)
        if !keepButton.isHidden {
            previewLabel.frame = CGRect(x: rowH, y: 0, width: max(0, well.bounds.width - rowH - 12), height: well.bounds.height)
        }
        #endif
    }

    @objc private func done() { onDone?() }
    @objc private func cancel() { onCancel?() }
}

/// A keycap-styled button for the recording panel.
@MainActor
final class PanelKeyButton: UIControl {
    var palette = FullKeyboardPalette(isDark: false) { didSet { setNeedsDisplay() } }
    var title: String? { didSet { setNeedsDisplay() } }
    var symbol: String? { didSet { setNeedsDisplay() } }
    var isPrimary = false { didSet { setNeedsDisplay() } }
    var cornerRadius: CGFloat = FullKeyboardPalette.cornerRadius { didSet { setNeedsDisplay() } }
    /// Draws its title and symbol as the letter keys' 123 and delete do (the emoji panel's
    /// ABC and delete), not the recording panel's bolder ones.
    var drawsLikeKeys = false { didSet { setNeedsDisplay() } }
    /// Only the title or symbol, with a keycap only while pressed (the emoji panel's ABC and
    /// delete, which the system emoji keyboard draws without keys).
    var isPlain = false { didSet { setNeedsDisplay() } }
    /// How far past its edges a touch still counts as on the key (the emoji panel's bar).
    var hitOutsets: UIEdgeInsets = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .button
        addTarget(self, action: #selector(redraw), for: [.touchDown, .touchDragEnter, .touchDragExit, .touchCancel, .touchUpInside, .touchUpOutside])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isEnabled: Bool { didSet { setNeedsDisplay() } }
    @objc private func redraw() { setNeedsDisplay() }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.inset(by: UIEdgeInsets(top: -hitOutsets.top, left: -hitOutsets.left, bottom: -hitOutsets.bottom, right: -hitOutsets.right)).contains(point)
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        if isHighlighted {
            context.fillKeycap(bounds, fill: palette.keyPressedFill, radius: cornerRadius)
        } else if !isPlain {
            context.fillKeycap(bounds, fill: isPrimary ? palette.keyFill : palette.functionFill, radius: cornerRadius)
        }
        let ink = isEnabled ? palette.textBase : palette.textMuted
        if let symbol {
            let config = drawsLikeKeys
                ? UIImage.SymbolConfiguration(pointSize: bounds.height < 34 ? 16 : 18, weight: .regular)
                : UIImage.SymbolConfiguration(pointSize: 16.5, weight: .medium)
            if let image = UIImage(systemName: symbol, withConfiguration: config)?
                .withTintColor(ink, renderingMode: .alwaysOriginal) {
                image.draw(at: CGPoint(x: bounds.midX - image.size.width / 2, y: bounds.midY - image.size.height / 2))
            }
        } else if let title {
            let font: UIFont = drawsLikeKeys
                ? .systemFont(ofSize: bounds.height < 34 ? 14.5 : 15.5)
                : .systemFont(ofSize: 16.5, weight: .semibold)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: ink,
            ]
            let size = (title as NSString).size(withAttributes: attributes)
            (title as NSString).draw(
                at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2),
                withAttributes: attributes
            )
        }
    }
}

/// Holding the Dictate key: dictation styles, and last Open Afterword,
/// which opens the app at Home.
@MainActor
final class DictationStyleMenuView: UIView {
    var palette = FullKeyboardPalette(isDark: false) { didSet { rebuild() } }
    var style: DictationStyle = .clean { didSet { rebuild() } }
    var onStyle: ((DictationStyle) -> Void)?
    /// The last row, Open Afterword: shown while set.
    var onOpenApp: (() -> Void)? { didSet { if (onOpenApp == nil) != (oldValue == nil) { rebuild() } } }
    var onDismiss: (() -> Void)?
    var onHoverChanged: (() -> Void)?
    /// The Dictate key's keycap, in this view's coordinates; the panel opens below it.
    var anchor: CGRect = .zero { didSet { setNeedsLayout() } }

    private let panel = UIView()
    private var rows: [MenuRow] = []
    private var hoveredIndex: Int?
    private static let rowHeight: CGFloat = 36

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        panel.layer.cornerRadius = 13
        panel.layer.cornerCurve = .continuous
        panel.layer.borderWidth = 1 / 3.0
        panel.layer.shadowOffset = CGSize(width: 0, height: 4)
        panel.layer.shadowRadius = 12
        panel.layer.shadowOpacity = 1
        addSubview(panel)
        accessibilityViewIsModal = true
        rebuild()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Updates row highlight while the user holds the Dictate key and slides into the menu.
    func updateDrag(at point: CGPoint) {
        let nextIndex = rows.firstIndex { $0.bounds.contains(convert(point, to: $0)) }
        guard nextIndex != hoveredIndex else { return }
        hoveredIndex = nextIndex
        for (idx, row) in rows.enumerated() {
            row.isSlideHovered = (idx == nextIndex)
        }
        if nextIndex != nil {
            onHoverChanged?()
        }
    }

    /// Commits a hovered row if the hold-and-slide ended inside the panel; otherwise leaves the menu open for a tap.
    func finishDrag(at point: CGPoint) {
        if let idx = rows.firstIndex(where: { $0.bounds.contains(convert(point, to: $0)) }) {
            hoveredIndex = nil
            rows[idx].trigger()
        } else {
            hoveredIndex = nil
            rows.forEach { $0.isSlideHovered = false }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        // A tap outside the panel closes the menu.
        if let touch = touches.first, !panel.frame.contains(touch.location(in: self)) {
            onDismiss?()
        }
    }

    private func rebuild() {
        panel.backgroundColor = palette.popupFill
        panel.layer.borderColor = palette.popupBorder.cgColor
        panel.layer.borderWidth = 1 / max(1, traitCollection.displayScale)
        panel.layer.shadowColor = palette.popupShadow.cgColor
        rows.forEach { $0.removeFromSuperview() }
        rows = []
        for option in DictationStyle.allCases {
            rows.append(MenuRow(palette: palette, title: option.displayName, selected: option == style) { [weak self] in
                self?.onStyle?(option)
            })
        }
        if onOpenApp != nil {
            rows.append(MenuRow(palette: palette, title: "Open Afterword", showsTopDivider: true) { [weak self] in
                self?.onOpenApp?()
            })
        }
        rows.forEach(panel.addSubview)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width: CGFloat = 224
        let padding: CGFloat = 5
        // Down from the strip, and leftward from the Dictate key's right edge.
        let available = max(80, bounds.height - anchor.maxY - 6 - 4)
        let rowH = min(Self.rowHeight, (available - 2 * padding) / CGFloat(max(1, rows.count)))
        let height = CGFloat(rows.count) * rowH + 2 * padding
        let x = min(bounds.width - 6 - width, max(6, anchor.maxX - width))
        let y = anchor.maxY + 6
        panel.frame = CGRect(x: x, y: y, width: width, height: height)
        for (i, row) in rows.enumerated() {
            row.frame = CGRect(x: padding, y: padding + CGFloat(i) * rowH, width: width - 2 * padding, height: rowH)
        }
    }

    private final class MenuRow: UIControl {
        private let palette: FullKeyboardPalette
        private let title: String
        private let isChosen: Bool
        private let showsTopDivider: Bool
        private let onTrigger: () -> Void
        var isSlideHovered = false { didSet { if isSlideHovered != oldValue { setNeedsDisplay() } } }

        init(
            palette: FullKeyboardPalette,
            title: String,
            selected: Bool = false,
            showsTopDivider: Bool = false,
            onTrigger: @escaping () -> Void
        ) {
            self.palette = palette
            self.title = title
            self.isChosen = selected
            self.showsTopDivider = showsTopDivider
            self.onTrigger = onTrigger
            super.init(frame: .zero)
            isOpaque = false
            backgroundColor = .clear
            contentMode = .redraw
            isAccessibilityElement = true
            accessibilityLabel = title
            accessibilityTraits = isChosen ? [.button, .selected] : .button
            addAction(UIAction { [weak self] _ in self?.onTrigger() }, for: .touchUpInside)
            addTarget(self, action: #selector(redraw), for: [.touchDown, .touchDragEnter, .touchDragExit, .touchCancel, .touchUpInside, .touchUpOutside])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func trigger() { onTrigger() }

        @objc private func redraw() { setNeedsDisplay() }

        override var isHighlighted: Bool {
            didSet { if isHighlighted != oldValue { setNeedsDisplay() } }
        }

        override func draw(_ rect: CGRect) {
            if showsTopDivider {
                let hairline = 1 / max(1, traitCollection.displayScale)
                palette.separator.setFill()
                UIRectFill(CGRect(x: 10, y: 0, width: bounds.width - 20, height: hairline))
            }
            let activeHover = isHighlighted || isSlideHovered
            let lit = isChosen || activeHover
            if lit {
                let fill = activeHover ? palette.keyPressedFill : palette.selectFill
                fill.setFill()
                UIBezierPath(roundedRect: bounds, cornerRadius: 8.5).fill()
            }
            let ink = isChosen ? palette.selectText : palette.textBase
            let font = UIFont.systemFont(ofSize: 15.5, weight: isChosen ? .medium : .regular)
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
            let size = (title as NSString).size(withAttributes: attributes)
            (title as NSString).draw(at: CGPoint(x: 12, y: bounds.midY - size.height / 2), withAttributes: attributes)

            guard isChosen, let check = UIImage(
                systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            )?.withTintColor(ink, renderingMode: .alwaysOriginal) else { return }
            check.draw(at: CGPoint(x: bounds.maxX - 12 - check.size.width, y: bounds.midY - check.size.height / 2))
        }
    }
}

/// A mask with one soft vertical edge: clear on one side, opaque on the other, and a
/// `feather`-wide ramp between, so whatever it uncovers comes in behind a soft edge, never a
/// hard crop. Move the edge with `place(bandStart:)` inside an animation.
final class StripRevealMask: UIView {
    static let feather: CGFloat = 44
    /// How far the mask reaches either side of its edge, past anything it covers.
    static let reach: CGFloat = 2000
    let opaqueAfter: Bool

    override class var layerClass: AnyClass { CAGradientLayer.self }

    init(opaqueAfter: Bool) {
        self.opaqueAfter = opaqueAfter
        super.init(frame: CGRect(x: 0, y: -200, width: Self.reach * 2 + Self.feather, height: 600))
        let gradient = layer as! CAGradientLayer
        let clear = UIColor.clear.cgColor
        let solid = UIColor.black.cgColor
        gradient.colors = opaqueAfter ? [clear, clear, solid, solid] : [solid, solid, clear, clear]
        let w = bounds.width
        gradient.locations = [0, NSNumber(value: Double(Self.reach / w)), NSNumber(value: Double((Self.reach + Self.feather) / w)), 1]
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Puts the ramp's start at `x` in the masked view's coordinates.
    func place(bandStart x: CGFloat) {
        center = CGPoint(x: x - Self.reach + bounds.width / 2, y: center.y)
    }
}
