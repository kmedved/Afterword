import AfterwordCore
import Foundation

/// Settings › Keyboard › Live preview while dictating: on by default on 8 GB+ iPhones (where
/// `KeyboardLivePreviewPolicy` still gates on Apple Speech being installed and >= 96 MB free
/// headroom), off on 6 GB iPhones. Stored in the App Group, where the keyboard reads it as each
/// dictation starts.
@MainActor
public enum KeyboardLivePreviewSetting {
    public static let key = "dictation.livePreview"

    public static func defaultValue(
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Bool {
        CohereNanoKeyboardPolicy.isEligible(physicalMemory: physicalMemory)
    }

    public static var isEnabled: Bool {
        get {
            guard let defaults = KeyboardKitStorage.defaults,
                  defaults.object(forKey: key) != nil else {
                return defaultValue()
            }
            return defaults.bool(forKey: key)
        }
        set { KeyboardKitStorage.defaults?.set(newValue, forKey: key) }
    }
}

/// When the recording panel may show the words as they're said. Only Apple Speech's model, and
/// only when it's already installed for the keyboard: the preview never downloads, reserves, or
/// loads a model the keyboard doesn't already have, and never Parakeet or Cohere Nano, which stay
/// the dictation's own engine and transcribe the whole recording on Done. It needs generous
/// memory headroom to start and stops (back to the waveform) the moment headroom runs low.
public enum KeyboardLivePreviewPolicy {
    public static let megabyte: UInt64 = 1_048_576
    /// Headroom a preview needs to start.
    public static let startHeadroom: UInt64 = 96 * megabyte
    /// Below this the preview stops, so the dictation keeps its room.
    public static let keepHeadroom: UInt64 = 64 * megabyte

    public enum Decision: Equatable, Sendable {
        case preview
        case waveformOnly(reason: String)
    }

    /// `available` is `os_proc_available_memory()`; zero is the Simulator's "no limit" only with
    /// `allowZeroAsUnlimited`.
    public static func decide(
        enabled: Bool,
        appleSpeechInstalled: Bool,
        available: UInt64,
        allowZeroAsUnlimited: Bool = false
    ) -> Decision {
        guard enabled else { return .waveformOnly(reason: "off") }
        guard appleSpeechInstalled else { return .waveformOnly(reason: "apple speech not installed") }
        guard hasRoom(available, needs: startHeadroom, allowZeroAsUnlimited: allowZeroAsUnlimited) else {
            return .waveformOnly(reason: "short of memory")
        }
        return .preview
    }

    /// Whether a preview under way may go on.
    public static func keepsRunning(available: UInt64, allowZeroAsUnlimited: Bool = false) -> Bool {
        hasRoom(available, needs: keepHeadroom, allowZeroAsUnlimited: allowZeroAsUnlimited)
    }

    private static func hasRoom(_ available: UInt64, needs: UInt64, allowZeroAsUnlimited: Bool) -> Bool {
        if available == 0 { return allowZeroAsUnlimited }
        return available >= needs
    }
}

/// The live preview's state for one dictation: what the recording panel shows beside (or instead
/// of) the waveform. Done freezes it at once (it never waits for the preview), and anything
/// that goes wrong falls back to the waveform alone. The text is only shown, never logged or kept.
public struct KeyboardLivePreview: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// No dictation.
        case idle
        /// Deciding whether to preview (Apple Speech's model and memory).
        case checking
        /// The waveform alone (preview off, not ready, or stopped), and why.
        case waveformOnly(reason: String)
        /// Previewing; no words yet.
        case listening
        /// Previewing, with words.
        case showing
        /// Done was tapped: the words stay as they were while the dictation's engine transcribes.
        case frozen
    }

    /// The most the panel shows: the newest words.
    public static let maxDisplayCharacters = 120

    public private(set) var phase: Phase = .idle
    private var finalized = ""
    private var volatile = ""

    public init() {}

    /// A dictation started (committed): the check begins.
    public mutating func begin() {
        self = KeyboardLivePreview()
        phase = .checking
    }

    /// The check's answer. Ignored unless still checking (a Done or Cancel came first).
    public mutating func decided(_ decision: KeyboardLivePreviewPolicy.Decision) {
        guard phase == .checking else { return }
        switch decision {
        case .preview: phase = .listening
        case .waveformOnly(let reason): phase = .waveformOnly(reason: reason)
        }
    }

    /// Whether audio goes to the preview now.
    public var acceptsAudio: Bool { phase == .listening || phase == .showing }

    /// A result from the preview's recognizer: a final one is kept, a volatile one replaces the
    /// last volatile one. Ignored once frozen or fallen back.
    public mutating func receive(_ text: String, isFinal: Bool) {
        guard acceptsAudio else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isFinal {
            if !trimmed.isEmpty { finalized = finalized.isEmpty ? trimmed : finalized + " " + trimmed }
            volatile = ""
        } else {
            volatile = trimmed
        }
        phase = displayText == nil ? .listening : .showing
    }

    /// Done: freezes what's shown. Never waits for the preview.
    public mutating func stop() {
        switch phase {
        case .listening, .showing: phase = .frozen
        case .checking: phase = .waveformOnly(reason: "stopped")
        case .idle, .waveformOnly, .frozen: break
        }
    }

    /// The preview failed or ran short of memory: the waveform alone from here.
    public mutating func fail(_ reason: String) {
        guard phase != .idle, phase != .frozen else { return }
        finalized = ""
        volatile = ""
        phase = .waveformOnly(reason: reason)
    }

    /// The dictation ended (text in, cancelled, or failed).
    public mutating func reset() {
        self = KeyboardLivePreview()
    }

    /// The words the panel shows: the newest `maxDisplayCharacters`, starting at a word.
    public var displayText: String? {
        switch phase {
        case .listening, .showing, .frozen: break
        case .idle, .checking, .waveformOnly: return nil
        }
        let joined = [finalized, volatile].filter { !$0.isEmpty }.joined(separator: " ")
        guard !joined.isEmpty else { return nil }
        guard joined.count > Self.maxDisplayCharacters else { return joined }
        let tail = joined.suffix(Self.maxDisplayCharacters)
        if let space = tail.firstIndex(of: " ") {
            return "…" + tail[tail.index(after: space)...]
        }
        return "…" + tail
    }
}

/// A speech model in the keyboard (Parakeet or Cohere Nano) as a dictation sees it. `queued`: the
/// keyboard will load it once the typing model's load is done (two Core ML loads never run at
/// once): a dictation then waits for it like one still loading, rather than fall over to Apple
/// Speech (or be kept for a retry when Apple Speech's model isn't installed).
public enum KeyboardSpeechModelLoad: Equatable, Sendable {
    case notLoaded
    case queued
    case loading
    case loaded
    case unavailable(String)

    public static let stillLoading = "still loading"

    /// Why a dictation can't use it now (nil when loaded).
    public var unavailableReason: String? {
        switch self {
        case .loaded: nil
        case .loading, .queued: Self.stillLoading
        case .notLoaded: "not loaded"
        case .unavailable(let reason): reason
        }
    }

    /// Loading, or about to: a dictation may wait for it.
    public var isPending: Bool { self == .loading || self == .queued }
}

/// Whether a Dictate tap waits for Apple Speech's model check as the keyboard appears.
public enum KeyboardDictationReadiness {
    /// Parakeet or Cohere Nano in the keyboard can take the dictation: ready at once, and Apple
    /// Speech's check (which can take 12 s when its model isn't installed) runs in the background.
    public static func isReadyBeforeAppleSpeechCheck(localEngineCanTake: Bool) -> Bool {
        localEngineCanTake
    }

    /// After the check: ready when either Apple Speech's model is installed or a local engine can
    /// take dictations; otherwise dictations go to Afterword.
    public static func isReady(appleSpeechInstalled: Bool, localEngineCanTake: Bool) -> Bool {
        appleSpeechInstalled || localEngineCanTake
    }
}
