import Foundation

/// The containing app's warm dictation session rules, kept free of audio and UI code so they are
/// unit-tested. `PhoneDictationSessionService` applies them.
public enum WarmDictationPolicy {
    /// A warm dictation stops by itself after this long (the keyboard's own cap too), so a
    /// forgotten one never records until the battery dies.
    public static let maxRecordingDuration: TimeInterval = 600
    /// Shorter than this is "No speech heard".
    public static let minimumDuration: TimeInterval = 0.3
    /// A recording whose loudest sample stays under this is silence in normal mode (-40 dBFS).
    public static let silencePeak: Float = 0.01
    /// Digital-silence floor in Whisper Mode (-60 dBFS), matching `CohereLoopGuard.silencePeakThreshold`
    /// so quiet whispered speech between -60 dBFS and -40 dBFS is never discarded as silence.
    public static let whisperSilencePeak: Float = CohereLoopGuard.silencePeakThreshold

    /// Effective peak silence threshold for normal vs Whisper Mode.
    public static func silencePeakThreshold(whisperMode: Bool) -> Float {
        whisperMode ? whisperSilencePeak : silencePeak
    }

    /// True when `loudestPeak` is below the active silence threshold.
    public static func isSilent(loudestPeak: Float, whisperMode: Bool) -> Bool {
        loudestPeak < silencePeakThreshold(whisperMode: whisperMode)
    }

    public static let appleSpeechNeedsIOS26Message = "Apple Speech dictation needs iOS 26; choose Parakeet in Keyboard Settings"
    public static let parakeetMissingMessage = "Download a Parakeet model in Settings first"
    public static let cohereNanoMissingMessage = "Download Cohere Nano in Keyboard Settings first"
    public static let microphoneDeniedMessage = "Turn on Microphone for Afterword in Settings"

    /// Why the chosen engine can't transcribe a dictation now, checked before the microphone opens.
    /// Never substitutes another engine.
    public static func engineProblem(
        _ engine: WarmSessionEngine,
        supportsAppleSpeech: Bool,
        parakeetVariant: String,
        installedParakeetVariants: Set<String>,
        cohereNanoInstalled: Bool = false
    ) -> String? {
        switch engine {
        case .appleSpeech:
            supportsAppleSpeech ? nil : appleSpeechNeedsIOS26Message
        case .parakeet:
            installedParakeetVariants.contains(parakeetVariant) ? nil : parakeetMissingMessage
        case .cohereNano:
            cohereNanoInstalled ? nil : cohereNanoMissingMessage
        }
    }

    public enum CapAction: Equatable, Sendable {
        case keepRecording
        /// Stop and transcribe what was said.
        case finish
        /// Stop and discard: nothing was said in the whole recording.
        case cancelSilent
    }

    /// What a recording `elapsed` long does about the cap.
    public static func capAction(elapsed: TimeInterval, loudestPeak: Float, whisperMode: Bool = false) -> CapAction {
        guard elapsed >= maxRecordingDuration else { return .keepRecording }
        return loudestPeak >= silencePeakThreshold(whisperMode: whisperMode) ? .finish : .cancelSilent
    }

    public enum StartDecision: Equatable, Sendable {
        case begin
        /// The same job asked again (a repeated command or link): nothing to do.
        case alreadyRunning
        /// Another job is recording or transcribing: refuse the new one without touching it.
        case busy
    }

    public static func startDecision(activeJobID: String?, requestedJobID: String, isTranscribing: Bool) -> StartDecision {
        if activeJobID == requestedJobID { return .alreadyRunning }
        if activeJobID != nil || isTranscribing { return .busy }
        return .begin
    }

    public enum InterruptionAction: Equatable, Sendable {
        /// Nothing under way: close the session.
        case stopSession
        /// Stop recording and transcribe what was captured, then close the session.
        case finishAndTranscribe
        /// Close the microphone but let the transcription under way finish and deliver.
        case releaseMicrophone
    }

    /// What an audio interruption (a call, Siri, another app's recording) does to the session.
    public static func interruptionAction(for state: KeyboardDictationState) -> InterruptionAction {
        switch state {
        case .recording: .finishAndTranscribe
        case .transcribing: .releaseMicrophone
        case .offline, .ready, .starting, .failed: .stopSession
        }
    }

    public enum ConfigurationChangeAction: Equatable, Sendable {
        /// Re-install the tap in the new input format and restart the engine.
        case reinstallTap
        /// Transcribe what was recorded in the old format, then re-install the tap.
        case finishThenReinstall
        /// No input any more: close the session.
        case stopSession
        /// No input any more: transcribe what was recorded, then close the session.
        case finishThenStop
        /// No input any more while a dictation transcribes: close the microphone, but let the
        /// transcription of the audio already captured finish and deliver.
        case releaseMicrophone
    }

    /// What an `AVAudioEngineConfigurationChange` (a route change: headphones, Bluetooth) does.
    public static func configurationChangeAction(state: KeyboardDictationState, hasInput: Bool) -> ConfigurationChangeAction {
        switch (hasInput, state) {
        case (true, .recording): return .finishThenReinstall
        case (true, _): return .reinstallTap
        case (false, .recording): return .finishThenStop
        case (false, .transcribing): return .releaseMicrophone
        case (false, _): return .stopSession
        }
    }

    /// Whether a second dictation's problem may show as the session's failure: never while
    /// another dictation is under way, which stays healthy and stoppable.
    public static func mayReportFailure(forJob jobID: String?, activeJobID: String?) -> Bool {
        guard let activeJobID else { return true }
        return jobID == activeJobID
    }


    /// Whether closing the warm session may deactivate the shared audio session: never under an
    /// Afterword recording (or one starting or stopping) or playback.
    public static func mayDeactivateAudioSession(isRecordingLibraryAudio: Bool, isPlayingLibraryAudio: Bool) -> Bool {
        !isRecordingLibraryAudio && !isPlayingLibraryAudio
    }
}

/// Follows one job through the warm session's states (the app's Keyboard Sandbox): `.ready` or
/// `.offline` means it finished only after the job was seen starting, recording, or transcribing,
/// so the session's idle state before the job begins is never taken for its end.
public struct WarmJobProgress: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case finished
        case failed
    }

    public private(set) var sawActive = false

    public init() {}

    public mutating func observe(_ state: KeyboardDictationState) -> Outcome? {
        switch state {
        case .starting, .recording, .transcribing:
            sawActive = true
            return nil
        case .ready, .offline:
            return sawActive ? .finished : nil
        case .failed:
            return .failed
        }
    }
}


/// Which microphone requests the keyboard's hidden capture page may get.
public enum KeyboardCapturePagePolicy {
    public static let host = "keyboard.afterword.local"

    /// Only the page's own main frame, at exactly `https://keyboard.afterword.local` (default
    /// port), asking for the microphone.
    public static func grantsMicrophone(scheme: String, host: String, port: Int, isMainFrame: Bool, isMicrophone: Bool) -> Bool {
        isMicrophone && isMainFrame && scheme == "https" && host == Self.host && port == 0
    }
}
