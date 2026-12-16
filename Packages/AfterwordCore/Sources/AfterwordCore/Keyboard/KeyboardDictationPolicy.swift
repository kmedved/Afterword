import Foundation

/// Memory headroom rules for dictating inside the keyboard extension, whose process iOS kills
/// (jetsam) somewhere around 60–90 MB. Thresholds follow upstream measurements (anomalyco/hex): the capture web
/// view, its page, and WebKit's first use cost 7–11 MB; Apple Speech's analyzer runs in Apple's
/// speech service but still needs a few MB of buffers in-process.
public enum KeyboardMemoryGuard {
    public enum Phase: Sendable {
        /// First capture in this keyboard process (web view not yet created).
        case coldCapture
        /// Capture with the web view already loaded.
        case warmCapture
        /// Launching `SpeechAnalyzer` on the finished recording.
        case transcription
    }

    public static let megabyte: UInt64 = 1_048_576

    public static func requiredHeadroom(for phase: Phase) -> UInt64 {
        switch phase {
        case .coldCapture: 32 * megabyte
        case .warmCapture: 24 * megabyte
        case .transcription: 22 * megabyte
        }
    }

    public enum Decision: Equatable, Sendable {
        case allowed
        case insufficient(available: UInt64, required: UInt64)

        public var isAllowed: Bool { self == .allowed }
    }

    /// `available` is `os_proc_available_memory()`. On a device, zero means the extension is
    /// at (or past) its jetsam limit, so it is insufficient. Only the Simulator, which runs
    /// extensions without a limit and reports zero, passes `allowZeroAsUnlimited: true`.
    public static func evaluate(available: UInt64, phase: Phase, allowZeroAsUnlimited: Bool = false) -> Decision {
        let required = requiredHeadroom(for: phase)
        if available == 0, allowZeroAsUnlimited { return .allowed }
        guard available < required else { return .allowed }
        return .insufficient(available: available, required: required)
    }

    public static let insufficientMessage = "Not enough memory to dictate here"
}

/// Which path a tap on the keyboard's Dictate key takes.
public enum KeyboardDictationRoute: Equatable, Sendable {
    /// Full Access is off: show the banner with Open Setup.
    case needsFullAccess
    /// Record and transcribe inside the keyboard (iOS 26+).
    case inKeyboard
    /// The containing app's warm session is live: send it a command.
    case warmSession
    /// No warm session: open Afterword to start one (and record this job).
    case openAppForWarmSession
    /// Not enough memory to capture here; offer Open Afterword / Warm Session.
    case insufficientMemory

    /// The single precedence table for a Dictate tap.
    ///
    /// - Parameters:
    ///   - supportsInKeyboardCapture: iOS 26+ (WKWebView capture + `SpeechAnalyzer`).
    ///   - inKeyboardUnavailable: in-keyboard capture failed earlier, or speech assets need the
    ///     containing app to download them.
    ///   - memory: the memory guard's decision for starting a capture now.
    ///   - whisperMode: when `true`, always routes through the host Warm Session so `AVAudioSession`
    ///     can enable iOS 26+ `.bluetoothHighQualityRecording` (never WebKit in-keyboard capture).
    public static func resolve(
        hasFullAccess: Bool,
        captureMode: KeyboardCaptureMode,
        supportsInKeyboardCapture: Bool,
        inKeyboardUnavailable: Bool,
        isWarmSessionAvailable: Bool,
        memory: KeyboardMemoryGuard.Decision,
        whisperMode: Bool = false
    ) -> KeyboardDictationRoute {
        guard hasFullAccess else { return .needsFullAccess }
        if isWarmSessionAvailable { return .warmSession }
        let canDictateInKeyboard = captureMode == .automatic && !whisperMode && supportsInKeyboardCapture && !inKeyboardUnavailable
        guard canDictateInKeyboard else { return .openAppForWarmSession }
        return memory.isAllowed ? .inKeyboard : .insufficientMemory
    }
}

/// Pure engine-fallback policy for in-keyboard recognition when a local model (`Cohere Nano` or
/// `Parakeet`) is selected and unavailable or still loading.
public enum KeyboardWhisperFallbackPolicy {
    /// Whether in-keyboard recognition should wait up to `loadPatience` for `stillLoading` instead
    /// of immediately falling back to Apple Speech.
    ///
    /// - When `whisperMode == false`: waits only when Apple Speech is NOT installed (existing behavior).
    /// - When `whisperMode == true`: always waits up to `loadPatience` when Cohere Nano or Parakeet
    ///   is selected, so an installed local model never silently falls back to Apple Speech.
    public static func shouldWaitForModelLoad(
        selectedEngine: WarmSessionEngine,
        appleSpeechInstalled: Bool,
        whisperMode: Bool
    ) -> Bool {
        guard selectedEngine == .cohereNano || selectedEngine == .parakeet else { return false }
        if whisperMode { return true }
        return !appleSpeechInstalled
    }

    /// Whether falling back to Apple Speech is allowed after the chosen local model (`Cohere Nano`
    /// or `Parakeet`) returned unavailable.
    ///
    /// - When `whisperMode == false`: allowed (existing behavior).
    /// - When `whisperMode == true`: prohibited whenever the chosen local model is installed
    ///   (prevents silent Apple Speech fallback on whispered speech).
    public static func allowsAppleSpeechFallback(
        selectedEngine: WarmSessionEngine,
        chosenModelInstalled: Bool,
        whisperMode: Bool
    ) -> Bool {
        guard whisperMode, selectedEngine == .cohereNano || selectedEngine == .parakeet else {
            return true
        }
        return !chosenModelInstalled
    }
}
