import AfterwordCore
import Combine
import Foundation

/// Why a Dictate tap can't dictate where you are: one line in the strip, with an action button
/// (Open Afterword / Warm Session) and ✕.
public enum KeyboardDictationBlock: Equatable, Sendable {
    /// Less memory left than a dictation needs (`KeyboardMemoryGuard`).
    case memory
    /// Apple Speech's on-device model for the language has to be downloaded by Afterword first.
    case speechModel
    /// In-keyboard capture failed; the warm session can take it.
    case captureUnavailable(String)

    public var line: String {
        switch self {
        case .memory: KeyboardMemoryGuard.insufficientMessage
        case .speechModel: "Open Afterword to download the speech model"
        case .captureUnavailable(let reason): reason
        }
    }

    public var buttonTitle: String {
        switch self {
        case .memory: "Warm Session"
        case .speechModel, .captureUnavailable: "Open Afterword"
        }
    }
}

/// A dictation another engine took: "Dictated with Apple Speech" over why.
public struct KeyboardFallbackNotice: Equatable, Sendable {
    public let title: String
    public let detail: String

    public init(title: String, detail: String) {
        self.title = title
        self.detail = detail
    }
}

/// Dictation state the full keyboard shows (Dictate key, recording strip, notices) and the
/// callbacks it fires. The host (the keyboard extension's controller, or the app's Keyboard
/// Sandbox) owns one, drives its published state, and handles the callbacks.
@MainActor
public final class KeyboardDictationModel: ObservableObject {
    public enum StagePhase: Equatable, Sendable {
        case idle
        case starting
        case recording
        case transcribing
        case failed
    }

    @Published public var hasFullAccess = true
    @Published public var needsGlobeKey = true
    @Published public var stagePhase: StagePhase = .idle
    /// True when capture is already committed/recording while still waiting for the first nonzero microphone sample
    /// (for example a hardware-muted mic), so Done can still stop the recording without waiting for the duration limit.
    @Published public var canStopWhileStarting = false
    @Published public var style: DictationStyle = .clean
    /// A warm session in Afterword is live: the Dictate key shows its teal core.
    @Published public var isWarmAvailable = false
    /// In-keyboard dictation can take a tap now (iOS 26+).
    @Published public var canDictateInKeyboard = false
    /// A hold on 中 started the dictation under way (or about to start): its text goes in as
    /// Mandarin, so the host keeps it out of anything that learns from dictations.
    public internal(set) var translatesNextDictation = false
    /// A short failure shown in the strip's status slot.
    @Published public var failureMessage: String?
    @Published public var dictationBlock: KeyboardDictationBlock?
    /// A finished dictation that didn't go in by itself, offered as Paste in the strip (with ✕)
    /// until it's pasted or dismissed.
    @Published public var offeredDictation: String?
    /// A recording the keyboard couldn't transcribe yet, kept to try again: the strip offers
    /// Retry (and ✕) until it's transcribed or dismissed.
    @Published public var savedRecording: KeyboardSavedRecording?
    /// The last dictation was transcribed by another engine than the one chosen ("Dictated with
    /// Apple Speech" over why): shown in the strip, with ✕, so a fallback is never silent.
    @Published public var fallbackNotice: KeyboardFallbackNotice?
    /// Input loudness in dBFS while recording (about -62 silent).
    public var liveLoudnessDB: Float = -62
    /// The words said so far, while a live preview runs (`KeyboardLivePreview`); nil shows the
    /// waveform alone. Only the recording panel redraws for it.
    public var livePreviewText: String? {
        didSet { if livePreviewText != oldValue { onLivePreviewChange?() } }
    }
    /// The recording panel's redraw for `livePreviewText`.
    var onLivePreviewChange: (() -> Void)?

    /// The finger landed on the Dictate key (wall clock), before it is a tap, hold, or slide:
    /// in-keyboard capture arms here so the first words aren't lost.
    public var onDictateKeyPress: ((TimeInterval) -> Void)?
    /// That press became a slide (the style menu) or was cancelled.
    public var onDictateKeyAbandon: (() -> Void)?
    /// A tap (or hold): the host dictates along `KeyboardDictationRoute`.
    public var onDictateTap: (() -> Void)?
    /// The Dictate key itself crossed its hold threshold (not a tap or bar hold).
    public var onDictateHoldStart: (() -> Void)?
    /// The finger lifted off the Dictate key after a hold (not Done or bar release).
    public var onDictateHoldRelease: (() -> Void)?
    /// A Dictate-key hold's touch was cancelled by the system after firing (stays draft-only).
    public var onDictateHoldInterrupted: (() -> Void)?
    public var onStopTap: (() -> Void)?
    public var onCancelTap: (() -> Void)?
    public var onStyleSelected: ((DictationStyle) -> Void)?
    public var onOpenURL: ((URL) -> Void)?
    public var onPasteDictation: (() -> Void)?
    /// The offered dictation's ✕: it's dropped.
    public var onDismissOfferedDictation: (() -> Void)?
    /// The saved recording's Retry.
    public var onRetrySavedRecording: (() -> Void)?
    /// The saved recording's ✕: it's deleted unheard.
    public var onDismissSavedRecording: (() -> Void)?
    /// The strip's dictation-block button (Open Afterword / Warm Session).
    public var onDictationBlockAction: ((KeyboardDictationBlock) -> Void)?

    public init() {}

    /// Where a Dictate tap goes, memory aside (the host checks that as it taps).
    public var route: KeyboardDictationRoute {
        .resolve(
            hasFullAccess: hasFullAccess, supportsInKeyboardCapture: canDictateInKeyboard, inKeyboardUnavailable: false,
            isWarmSessionAvailable: isWarmAvailable, memory: .allowed
        )
    }

    /// The Dictate key wears the warm core while the warm session takes taps.
    var dictatesThroughApp: Bool { route == .warmSession }

    /// A tap opens Afterword to record there.
    var dictationTapOpensApp: Bool { route == .openAppForWarmSession }

    var recordingPhase: RecordingPhase {
        switch stagePhase {
        case .idle: .idle
        case .starting: .starting
        case .recording: .recording
        case .transcribing: .processing
        case .failed: .failed
        }
    }

    public func dismissDictationBlock() {
        dictationBlock = nil
    }

    func performDictationBlockAction() {
        guard let block = dictationBlock else { return }
        dictationBlock = nil
        onDictationBlockAction?(block)
    }
}
