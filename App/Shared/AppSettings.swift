import AfterwordCore
import Combine
import Foundation

/// Per-device preferences persisted in `UserDefaults`.
@MainActor
final class AfterwordSettings: ObservableObject {
    /// Sentinel `defaultEngineID` value that deterministically picks the best locally installed engine
    /// on this device (Mac: Cohere -> Parakeet -> Whisper -> Apple Speech; iPhone: Parakeet -> Whisper -> Apple Speech).
    static let automaticEngineID = "auto"

    private enum Keys {
        static let autoTranscribeOnThisMac = "afterword.mac.autoTranscribeOnThisMac"
        static let defaultEngineID = "afterword.defaultEngineID"
        static let whisperModelVariant = "afterword.whisperModelVariant"
        static let parakeetModelVariant = "afterword.parakeetModelVariant"
        static let cohereModelVariant = "afterword.cohereModelVariant"
        static let defaultLocaleIdentifier = "afterword.defaultLocaleIdentifier"
        static let iPhoneAudioCacheLimitMB = "afterword.iphone.audioCacheLimitMB"
        static let denoiseBeforeTranscription = "afterword.denoiseBeforeTranscription"
        static let denoiseQuality = "afterword.denoiseQuality"
        static let diarizeDuringTranscription = "afterword.diarizeDuringTranscription"
        static let liveTranscriptionWhileRecording = "afterword.mac.liveTranscriptionWhileRecording"
        static let showAllModels = "afterword.models.showAll"
        static let compactParakeetDefaultChecked = "afterword.iphone.compactParakeetDefaultChecked"
        static let importBackfillEnabled = "afterword.mac.importBackfillEnabled"
        static let importBackfillPaused = "afterword.mac.importBackfillPaused"
        static let highQualityBluetoothRecording = "afterword.iphone.highQualityBluetoothRecording"
    }

    private let defaults: UserDefaults

    /// Per-Mac toggle: ON on an always-on transcription hub (e.g., Mac Studio), OFF on laptops.
    @Published var autoTranscribeOnThisMac: Bool {
        didSet { defaults.set(autoTranscribeOnThisMac, forKey: Keys.autoTranscribeOnThisMac) }
    }

    /// Default transcription engine ID (`apple-speech`, `parakeet`, or `whisperkit`).
    @Published var defaultEngineID: String {
        didSet { defaults.set(defaultEngineID, forKey: Keys.defaultEngineID) }
    }

    /// Selected built-in WhisperKit CoreML model variant.
    @Published var whisperModelVariant: String {
        didSet { defaults.set(whisperModelVariant, forKey: Keys.whisperModelVariant) }
    }

    /// Selected built-in Parakeet TDT CoreML model variant.
    @Published var parakeetModelVariant: String {
        didSet { defaults.set(parakeetModelVariant, forKey: Keys.parakeetModelVariant) }
    }

    /// Selected built-in Cohere Transcribe 2 / 2.0 Nano 8-bit Core ML model variant (Mac).
    @Published var cohereModelVariant: String {
        didSet { defaults.set(cohereModelVariant, forKey: Keys.cohereModelVariant) }
    }

    /// Optional preferred locale override (empty = use recording locale / system locale / auto-detect).
    @Published var defaultLocaleIdentifier: String {
        didSet { defaults.set(defaultLocaleIdentifier, forKey: Keys.defaultLocaleIdentifier) }
    }

    /// Local LRU audio cache cap on iPhone in megabytes (only evicts CloudKit-confirmed audio).
    @Published var iPhoneAudioCacheLimitMB: Int {
        didSet { defaults.set(iPhoneAudioCacheLimitMB, forKey: Keys.iPhoneAudioCacheLimitMB) }
    }

    /// Run the built-in background noise cleaner on a temporary copy before transcription (archive untouched).
    @Published var denoiseBeforeTranscription: Bool {
        didSet { defaults.set(denoiseBeforeTranscription, forKey: Keys.denoiseBeforeTranscription) }
    }

    /// Noise cleaner model raw value (`"v1.3"` best quality, `"v1.2"` fast & light).
    @Published var denoiseQuality: String {
        didSet { defaults.set(denoiseQuality, forKey: Keys.denoiseQuality) }
    }

    /// Identify speakers (on-device diarization) after each transcription.
    @Published var diarizeDuringTranscription: Bool {
        didSet { defaults.set(diarizeDuringTranscription, forKey: Keys.diarizeDuringTranscription) }
    }

    /// Opt-in live transcription while recording on Mac (parallel 16 kHz tap; `.aac` archive untouched).
    @Published var liveTranscriptionWhileRecording: Bool {
        didSet { defaults.set(liveTranscriptionWhileRecording, forKey: Keys.liveTranscriptionWhileRecording) }
    }

    /// "Show all N models" in model lists. Local to this device and never synced; on iPhone it lives in
    /// the App Group so the app and the keyboard share it.
    @Published var showAllModels: Bool {
        didSet { Self.modelListDefaults(fallback: defaults).set(showAllModels, forKey: Keys.showAllModels) }
    }

    private static func modelListDefaults(fallback: UserDefaults) -> UserDefaults {
        #if os(iOS)
        if fallback === UserDefaults.standard,
           let group = KeyboardBridge.appGroupIdentifier(),
           let shared = UserDefaults(suiteName: group) {
            return shared
        }
        #endif
        return fallback
    }

    /// An iPhone that never chose a recordings Parakeet model but already downloaded the old default
    /// (Redux) keeps it; new installs get Ultra (`ParakeetModelCatalog.recommendedCompactDefault`).
    /// Runs once: a fresh install that later downloads Redux (e.g. for the keyboard) keeps Ultra.
    func pinCompactParakeetDefaultIfNeeded(installedVariants: Set<String>) {
        #if os(iOS)
        guard !defaults.bool(forKey: Keys.compactParakeetDefaultChecked) else { return }
        defaults.set(true, forKey: Keys.compactParakeetDefaultChecked)
        if let pinned = ParakeetModelCatalog.compactVariantToPin(
            persisted: defaults.string(forKey: Keys.parakeetModelVariant),
            installed: installedVariants
        ) {
            parakeetModelVariant = pinned
        }
        #endif
    }

    /// Hub only: transcribe bulk-imported history (newest first) when no new recording is waiting. Off by default;
    /// imports never enter the automatic queue otherwise (docs/IMPORT.md).
    @Published var importBackfillEnabled: Bool {
        didSet { defaults.set(importBackfillEnabled, forKey: Keys.importBackfillEnabled) }
    }

    /// Temporarily stops the import backfill (e.g. during benchmark speed runs) without forgetting the choice.
    @Published var importBackfillPaused: Bool {
        didSet { defaults.set(importBackfillPaused, forKey: Keys.importBackfillPaused) }
    }

    /// Opt-in iOS 26+ native recorder toggle: enables `.bluetoothHighQualityRecording` with
    /// `.allowBluetoothHFP` fallback and suppresses system alert interruptions while recording.
    /// Strictly OFF by default.
    @Published var highQualityBluetoothRecording: Bool {
        didSet { defaults.set(highQualityBluetoothRecording, forKey: Keys.highQualityBluetoothRecording) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.showAllModels = Self.modelListDefaults(fallback: defaults).bool(forKey: Keys.showAllModels)
        self.importBackfillEnabled = defaults.bool(forKey: Keys.importBackfillEnabled)
        self.importBackfillPaused = defaults.bool(forKey: Keys.importBackfillPaused)
        self.highQualityBluetoothRecording = defaults.bool(forKey: Keys.highQualityBluetoothRecording)
        // Default OFF on fresh Macs so the user explicitly designates one always-on hub (docs/DECISIONS.md).
        if defaults.object(forKey: Keys.autoTranscribeOnThisMac) == nil {
            self.autoTranscribeOnThisMac = false
        } else {
            self.autoTranscribeOnThisMac = defaults.bool(forKey: Keys.autoTranscribeOnThisMac)
        }
        self.defaultEngineID = defaults.string(forKey: Keys.defaultEngineID) ?? Self.automaticEngineID
        #if os(iOS)
        let defaultWhisperVariant = WhisperModelCatalog.recommendedCompactDefault
        let defaultParakeetVariant = ParakeetModelCatalog.recommendedCompactDefault
        #else
        let defaultWhisperVariant = WhisperModelCatalog.recommendedMacDefault
        let defaultParakeetVariant = ParakeetModelCatalog.recommendedMacDefault
        #endif
        self.whisperModelVariant = defaults.string(forKey: Keys.whisperModelVariant) ?? defaultWhisperVariant
        self.parakeetModelVariant = defaults.string(forKey: Keys.parakeetModelVariant) ?? defaultParakeetVariant
        self.cohereModelVariant = defaults.string(forKey: Keys.cohereModelVariant) ?? CohereModelCatalog.recommendedMacDefault
        self.defaultLocaleIdentifier = defaults.string(forKey: Keys.defaultLocaleIdentifier) ?? ""
        let savedCacheMB = defaults.integer(forKey: Keys.iPhoneAudioCacheLimitMB)
        self.iPhoneAudioCacheLimitMB = savedCacheMB > 0 ? savedCacheMB : 500
        if defaults.object(forKey: Keys.denoiseBeforeTranscription) == nil {
            self.denoiseBeforeTranscription = false
        } else {
            self.denoiseBeforeTranscription = defaults.bool(forKey: Keys.denoiseBeforeTranscription)
        }
        #if os(iOS)
        let defaultDenoiseQuality = "v1.2"
        #else
        let defaultDenoiseQuality = "v1.3"
        #endif
        let savedDenoiseQuality = defaults.string(forKey: Keys.denoiseQuality)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.denoiseQuality = (savedDenoiseQuality?.isEmpty == false) ? savedDenoiseQuality! : defaultDenoiseQuality
        self.diarizeDuringTranscription = defaults.bool(forKey: Keys.diarizeDuringTranscription)
        self.liveTranscriptionWhileRecording = defaults.bool(forKey: Keys.liveTranscriptionWhileRecording)
    }

    var effectiveWhisperModelVariant: String {
        let trimmed = whisperModelVariant.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        #if os(iOS)
        return WhisperModelCatalog.recommendedCompactDefault
        #else
        return WhisperModelCatalog.recommendedMacDefault
        #endif
    }

    var effectiveParakeetModelVariant: String {
        let trimmed = parakeetModelVariant.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        #if os(iOS)
        return ParakeetModelCatalog.recommendedCompactDefault
        #else
        return ParakeetModelCatalog.recommendedMacDefault
        #endif
    }

    var effectiveCohereModelVariant: String {
        let trimmed = cohereModelVariant.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? CohereModelCatalog.recommendedMacDefault : trimmed
    }

    var effectiveLocale: Locale? {
        let trimmed = defaultLocaleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : Locale(identifier: trimmed)
    }

    #if !os(watchOS)
    var effectiveDenoiseQuality: DenoiseQuality {
        DenoiseQuality.resolve(denoiseQuality)
    }
    #endif

    var iPhoneAudioCacheLimitBytes: Int64 {
        Int64(max(50, iPhoneAudioCacheLimitMB)) * 1024 * 1024
    }
}
