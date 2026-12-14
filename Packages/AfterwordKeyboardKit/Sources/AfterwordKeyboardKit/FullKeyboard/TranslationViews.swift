import AfterwordCore
import UIKit

/// The 中 key at the strip's end away from the Dictate key (Settings › Keyboard › Translation).
/// A tap translates what you typed; a still hold dictates English until you lift, and that goes
/// in as Mandarin. Nothing stays on: every translation is one tap or one hold.
@MainActor
final class TranslateKeyControl: UIControl {
    var palette = FullKeyboardPalette(isDark: false) { didSet { if palette != oldValue { setNeedsDisplay() } } }
    /// Where the strip's words centre, in this view (`KeyboardMetrics.stripTextCenter`).
    var markCenterY: CGFloat? { didSet { if markCenterY != oldValue { setNeedsDisplay() } } }
    /// A translation is on its way: a spinner in place of 中, and taps wait.
    var isBusy = false {
        didSet {
            guard isBusy != oldValue else { return }
            if isBusy { spinner.startAnimating() } else { spinner.stopAnimating() }
            accessibilityValue = isBusy ? String(localized: "Translating") : nil
            setNeedsDisplay()
        }
    }

    var onTap: (() -> Void)?
    var onHold: (() -> Void)?
    var onHoldRelease: (() -> Void)?
    /// Yields a touch in the strip's bottom rim to row 1 while typing (as the Dictate key does).
    var yieldsTouch: ((CGPoint) -> Bool)?

    /// A still finger this long is a hold (the Dictate key's and the bar's long press).
    static let holdDuration: TimeInterval = 0.35
    /// A finger that slides this far before the hold is neither a tap nor a hold.
    static let slop: CGFloat = 24

    private(set) var isHolding = false
    private var holdWork: DispatchWorkItem?
    private var downPoint: CGPoint?
    private let spinner = UIActivityIndicatorView(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = String(localized: "Translate to Chinese")
        accessibilityHint = String(localized: "Tap to translate your message, hold to speak English")
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: String(localized: "Speak English to translate")) { [weak self] _ in
                self?.onHold?()
                return true
            },
        ]
        spinner.hidesWhenStopped = true
        spinner.isUserInteractionEnabled = false
        addSubview(spinner)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func accessibilityActivate() -> Bool {
        onTap?()
        return true
    }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { setNeedsDisplay() } }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard super.point(inside: point, with: event) else { return false }
        if !isTracking, yieldsTouch?(point) == true { return false }
        return true
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        spinner.center = CGPoint(x: bounds.midX, y: markCenterY ?? bounds.midY)
        spinner.color = palette.textMuted
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        downPoint = touch.location(in: self)
        isHolding = false
        isHighlighted = true
        holdWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isTracking, self.downPoint != nil else { return }
            self.isHolding = true
            self.onHold?()
        }
        holdWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdDuration, execute: work)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard !isHolding, let downPoint else { return true }
        let point = touch.location(in: self)
        if hypot(point.x - downPoint.x, point.y - downPoint.y) > Self.slop {
            // A slide before the hold: neither a tap nor a hold.
            holdWork?.cancel()
            self.downPoint = nil
            isHighlighted = false
        }
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        holdWork?.cancel()
        holdWork = nil
        isHighlighted = false
        defer { downPoint = nil; isHolding = false }
        if isHolding {
            onHoldRelease?()
        } else if downPoint != nil {
            onTap?()
        }
    }

    override func cancelTracking(with event: UIEvent?) {
        holdWork?.cancel()
        holdWork = nil
        isHighlighted = false
        // As the Dictate key's: a hold that already started keeps dictating (Done finishes it).
        downPoint = nil
        isHolding = false
    }

    override func draw(_ rect: CGRect) {
        let midY = markCenterY ?? bounds.midY
        let room = 2 * min(midY, bounds.height - midY)
        if isHighlighted {
            palette.stripHexPressedFill.setFill()
            let chip = CGRect(x: 2, y: midY - room / 2, width: bounds.width - 4, height: room)
            UIBezierPath(roundedRect: chip, cornerRadius: room / 2).fill()
        }
        guard !isBusy else { return }
        let font = UIFont.systemFont(ofSize: min(21, room * 0.62), weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: palette.textBase]
        let glyph = "中" as NSString
        let size = glyph.size(withAttributes: attributes)
        glyph.draw(at: CGPoint(x: bounds.midX - size.width / 2, y: midY - size.height / 2), withAttributes: attributes)
    }
}

/// What the strip shows after a translation went in: Undo, "On-device" when Apple Foundation
/// Models translated, and one muted line (the Pinyin, the English read-back, or the one-time tip).
struct KeyboardStripTranslation: Equatable {
    var onDevice: Bool
    var detail: String?
}

/// The strip's translation bar (`KeyboardStripTranslation`).
@MainActor
final class TranslationResultBar: UIView {
    var palette = FullKeyboardPalette(isDark: false) { didSet { applyPalette() } }
    var chipHeight: CGFloat = 30 { didSet { setNeedsLayout() } }
    /// Where the bar's middle is in this view (the keyboard's middle).
    var midX: CGFloat? { didSet { setNeedsLayout() } }
    var onUndo: (() -> Void)?

    private let undoButton = UIButton(type: .custom)
    private let badge = UILabel()
    private let detailLabel = UILabel()
    private(set) var state = KeyboardStripTranslation(onDevice: false, detail: nil)

    override init(frame: CGRect) {
        super.init(frame: frame)
        var chip = UIButton.Configuration.plain()
        chip.image = UIImage(systemName: "arrow.uturn.backward", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12.5, weight: .medium))
        chip.imagePadding = 6
        chip.title = String(localized: "Undo")
        chip.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 13, bottom: 0, trailing: 13)
        chip.background.cornerRadius = 15
        undoButton.configuration = chip
        undoButton.accessibilityLabel = String(localized: "Undo translation")
        undoButton.accessibilityHint = String(localized: "Puts your English back")
        undoButton.addTarget(self, action: #selector(handleUndo), for: .touchUpInside)
        addSubview(undoButton)
        badge.text = String(localized: "On-device")
        badge.font = .systemFont(ofSize: 11, weight: .semibold)
        badge.textAlignment = .center
        badge.layer.cornerCurve = .continuous
        badge.layer.masksToBounds = true
        badge.accessibilityLabel = String(localized: "Translated on this iPhone")
        addSubview(badge)
        detailLabel.font = .systemFont(ofSize: 13)
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.adjustsFontSizeToFitWidth = true
        detailLabel.minimumScaleFactor = 0.8
        addSubview(detailLabel)
        applyPalette()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ state: KeyboardStripTranslation) {
        self.state = state
        badge.isHidden = !state.onDevice
        detailLabel.text = state.detail
        detailLabel.isHidden = (state.detail ?? "").isEmpty
        setNeedsLayout()
    }

    @objc private func handleUndo() {
        onUndo?()
    }

    private func applyPalette() {
        var chip = undoButton.configuration
        chip?.baseForegroundColor = palette.textMuted
        chip?.background.backgroundColor = palette.chipFill
        undoButton.configuration = chip
        badge.textColor = palette.textMuted
        badge.backgroundColor = palette.chipFill
        detailLabel.textColor = palette.textMuted
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let chipSize = undoButton.sizeThatFits(CGSize(width: bounds.width, height: chipHeight))
        let badgeSize = badge.isHidden ? .zero : CGSize(width: ceil(badge.intrinsicContentSize.width) + 12, height: 18)
        let gap: CGFloat = 8
        let y = (bounds.height - chipHeight) / 2
        if detailLabel.isHidden {
            // Undo (and the badge) on the keyboard's middle, as Undo dictation.
            let total = chipSize.width + (badge.isHidden ? 0 : gap + badgeSize.width)
            let mid = midX ?? bounds.midX
            let x = max(0, min(bounds.width - total, mid - total / 2))
            undoButton.frame = CGRect(x: x, y: y, width: chipSize.width, height: chipHeight)
            badge.frame = CGRect(x: undoButton.frame.maxX + gap, y: (bounds.height - badgeSize.height) / 2, width: badgeSize.width, height: badgeSize.height)
            detailLabel.frame = .zero
        } else {
            undoButton.frame = CGRect(x: 8, y: y, width: chipSize.width, height: chipHeight)
            var x = undoButton.frame.maxX + gap
            if !badge.isHidden {
                badge.frame = CGRect(x: x, y: (bounds.height - badgeSize.height) / 2, width: badgeSize.width, height: badgeSize.height)
                x = badge.frame.maxX + gap
            }
            detailLabel.frame = CGRect(x: x, y: 0, width: max(0, bounds.width - x - 8), height: bounds.height)
        }
        badge.layer.cornerRadius = badgeSize.height / 2
    }
}

/// The compose bar (the tap's fallback, and 中 in an empty field): its field in the strip's band
/// takes the keys' typing (`EmojiRoutedTarget.compose`), and a row above it shows why it opened,
/// then the Mandarin with Insert.
@MainActor
final class TranslationComposeBar: UIView {
    var palette = FullKeyboardPalette(isDark: false) { didSet { refresh() } }
    var text = "" { didSet { if text != oldValue { refresh() } } }
    var isBusy = false { didSet { if isBusy != oldValue { refresh() } } }
    var onClose: (() -> Void)?
    var onTranslate: (() -> Void)?

    private let well = UIView()
    private let closeButton = UIButton(type: .custom)
    private let label = UILabel()
    private let caret = UIView()
    private let translateButton = UIButton(type: .custom)
    private let spinner = UIActivityIndicatorView(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        well.layer.cornerCurve = .continuous
        addSubview(well)
        closeButton.setImage(UIImage(systemName: "xmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17)), for: .normal)
        closeButton.accessibilityLabel = String(localized: "Close translation")
        closeButton.addTarget(self, action: #selector(close), for: .touchUpInside)
        addSubview(closeButton)
        label.font = .systemFont(ofSize: 16)
        label.lineBreakMode = .byTruncatingHead
        label.accessibilityTraits = .staticText
        addSubview(label)
        addSubview(caret)
        var config = UIButton.Configuration.plain()
        config.title = String(localized: "中 Translate")
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10)
        config.background.cornerRadius = 14
        translateButton.configuration = config
        translateButton.addTarget(self, action: #selector(translate), for: .touchUpInside)
        addSubview(translateButton)
        spinner.hidesWhenStopped = true
        addSubview(spinner)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func close() { onClose?() }
    @objc private func translate() { onTranslate?() }

    private func refresh() {
        well.backgroundColor = palette.chipFill
        closeButton.tintColor = palette.textMuted
        caret.backgroundColor = palette.actionFill
        label.text = text.isEmpty ? String(localized: "Type English to translate") : text
        label.textColor = text.isEmpty ? palette.textMuted : palette.textBase
        label.accessibilityLabel = String(localized: "English to translate")
        label.accessibilityValue = text
        var config = translateButton.configuration
        config?.baseForegroundColor = palette.textBase
        config?.background.backgroundColor = palette.stripPillFill
        translateButton.configuration = config
        let canTranslate = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isBusy
        translateButton.isEnabled = canTranslate
        translateButton.alpha = canTranslate ? 1 : 0.45
        translateButton.isHidden = isBusy
        if isBusy { spinner.startAnimating() } else { spinner.stopAnimating() }
        spinner.color = palette.textMuted
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let height = min(36, bounds.height - 8)
        let frame = CGRect(x: 6, y: (bounds.height - height) / 2, width: bounds.width - 12, height: height)
        well.frame = frame
        well.layer.cornerRadius = height / 2
        closeButton.frame = CGRect(x: frame.minX, y: frame.minY, width: 36, height: height)
        let buttonSize = translateButton.sizeThatFits(CGSize(width: frame.width, height: height - 6))
        translateButton.frame = CGRect(x: frame.maxX - buttonSize.width - 4, y: frame.minY + 3, width: buttonSize.width, height: height - 6)
        spinner.center = CGPoint(x: translateButton.frame.midX, y: translateButton.frame.midY)
        let textX = closeButton.frame.maxX
        let textWidth = max(0, translateButton.frame.minX - 6 - textX)
        let measured = min(textWidth, ceil(label.sizeThatFits(CGSize(width: .greatestFiniteMagnitude, height: height)).width))
        label.frame = CGRect(x: textX, y: frame.minY, width: textWidth, height: height)
        let caretX = text.isEmpty ? textX : textX + measured + 1
        caret.frame = CGRect(x: min(caretX, textX + textWidth), y: frame.midY - 10, width: 2, height: 20)
    }
}

/// The row above the compose bar: why it opened, "Translating…", then the Mandarin with Insert.
@MainActor
final class TranslationPreviewRow: UIView {
    var palette = FullKeyboardPalette(isDark: false) { didSet { refresh() } }
    var message = "" { didSet { if message != oldValue { refresh() } } }
    /// The translation ready to go in (Insert shows), with "On-device" when that engine made it.
    var translation: String? { didSet { if translation != oldValue { refresh() } } }
    var onDevice = false { didSet { if onDevice != oldValue { refresh() } } }
    /// Why Insert can't go yet ("Tap in your message where it goes, then Insert"): shown in place
    /// of the translation, which waits beside Insert until it's cleared.
    var notice: String? { didSet { if notice != oldValue { refresh() } } }
    var onInsert: (() -> Void)?

    private let label = UILabel()
    private let insertButton = UIButton(type: .custom)

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.numberOfLines = 2
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.75
        addSubview(label)
        var config = UIButton.Configuration.plain()
        config.title = String(localized: "Insert")
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)
        config.background.cornerRadius = 15
        insertButton.configuration = config
        insertButton.addTarget(self, action: #selector(insert), for: .touchUpInside)
        addSubview(insertButton)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func insert() { onInsert?() }

    private func refresh() {
        if let notice, translation != nil {
            label.text = notice
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.textColor = palette.textBase
        } else if let translation {
            label.text = onDevice ? translation + "  · " + String(localized: "On-device") : translation
            label.font = .systemFont(ofSize: 17)
            label.textColor = palette.textBase
        } else {
            label.text = message
            label.font = .systemFont(ofSize: 13)
            label.textColor = palette.textMuted
        }
        insertButton.isHidden = translation == nil
        var config = insertButton.configuration
        config?.baseForegroundColor = palette.textBase
        config?.background.backgroundColor = palette.chipFill
        insertButton.configuration = config
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let buttonSize = insertButton.isHidden ? .zero : insertButton.sizeThatFits(CGSize(width: bounds.width, height: 30))
        insertButton.frame = CGRect(x: bounds.width - buttonSize.width - 10, y: (bounds.height - 30) / 2, width: buttonSize.width, height: 30)
        let right = insertButton.isHidden ? bounds.width - 12 : insertButton.frame.minX - 8
        label.frame = CGRect(x: 12, y: 0, width: max(0, right - 12), height: bounds.height)
    }
}
