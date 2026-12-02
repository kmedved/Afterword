import QuartzCore
import UIKit

/// What the recording strip's waveform shows.
enum RecordingPhase: Equatable, Sendable {
    case hidden
    case idle
    case starting
    case recording
    case processing
    case failed
}

/// The recording strip's level meter: a row of rounded bars drawn with Core Graphics, fed by a
/// loudness provider (dBFS) at display rate while recording. It replaces the upstream Metal dot scope to
/// keep the keyboard extension's memory footprint small (no Metal device, pipeline, or drawables).
@MainActor
final class RecordingWaveformView: UIView {
    /// Recording state: crimson; waiting or transcribing: muted pulse.
    var phase: RecordingPhase = .hidden { didSet { if phase != oldValue { phaseChanged() } } }
    var isDark = false { didSet { if isDark != oldValue { setNeedsDisplay() } } }
    /// Current input loudness in dBFS (about -62 silent, 0 full scale).
    var loudnessProvider: () -> Float = { -62 }

    private var levels: [CGFloat] = []
    private var displayLink: CADisplayLink?
    private var lastSample: CFTimeInterval = 0
    private var pulse: CGFloat = 0
    private static let barWidth: CGFloat = 3
    private static let barGap: CGFloat = 2.5
    private static let sampleInterval: CFTimeInterval = 1.0 / 24

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func tearDown() {
        displayLink?.invalidate()
        displayLink = nil
        levels.removeAll()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { tearDown() } else { phaseChanged() }
    }

    private func phaseChanged() {
        let animates = phase == .recording || phase == .starting || phase == .processing
        if animates, displayLink == nil, window != nil {
            let link = CADisplayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else if !animates {
            displayLink?.invalidate()
            displayLink = nil
        }
        if phase == .hidden || phase == .idle { levels.removeAll() }
        setNeedsDisplay()
    }

    fileprivate func tick(_ link: CADisplayLink) {
        pulse = CGFloat((sin(link.timestamp * 4) + 1) / 2)
        if phase == .recording, link.timestamp - lastSample >= Self.sampleInterval {
            lastSample = link.timestamp
            levels.append(Self.normalized(loudnessProvider()))
            let capacity = max(1, Int(bounds.width / (Self.barWidth + Self.barGap)))
            if levels.count > capacity { levels.removeFirst(levels.count - capacity) }
        }
        setNeedsDisplay()
    }

    /// dBFS to 0…1, with a floor so silence still shows a dot.
    static func normalized(_ db: Float) -> CGFloat {
        let clamped = min(0, max(-60, db))
        return CGFloat((clamped + 60) / 60)
    }

    override func draw(_ rect: CGRect) {
        guard phase != .hidden else { return }
        let step = Self.barWidth + Self.barGap
        let capacity = max(1, Int(bounds.width / step))
        let midY = bounds.midY
        let maxHeight = bounds.height * 0.72
        let recording = phase == .recording
        let base = recording ? KeyboardKitPalette.recording : (isDark ? UIColor(white: 1, alpha: 0.45) : UIColor(white: 0, alpha: 0.35))
        let color = recording ? base : base.withAlphaComponent(0.25 + 0.35 * pulse)
        color.setFill()
        // Newest on the trailing edge; older bars scroll toward leading.
        let padded = Array(repeating: CGFloat(0), count: max(0, capacity - levels.count)) + levels.suffix(capacity)
        for (index, level) in padded.enumerated() {
            let height = max(Self.barWidth, maxHeight * (recording ? level : 0.15))
            let x = CGFloat(index) * step + (bounds.width - CGFloat(capacity) * step + Self.barGap) / 2
            let bar = CGRect(x: x, y: midY - height / 2, width: Self.barWidth, height: height)
            UIBezierPath(roundedRect: bar, cornerRadius: Self.barWidth / 2).fill()
        }
    }
}

/// Breaks the display link's strong reference to its target.
@MainActor
private final class DisplayLinkProxy: NSObject {
    weak var view: RecordingWaveformView?

    init(_ view: RecordingWaveformView) {
        self.view = view
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let view else {
            link.invalidate()
            return
        }
        view.tick(link)
    }
}
