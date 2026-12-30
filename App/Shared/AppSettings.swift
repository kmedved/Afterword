import AfterwordCore
#if os(iOS)
import AfterwordKeyboardKit
#endif
import Foundation
import Observation

/// Per-device preferences persisted in `UserDefaults`.
@MainActor
@Observable
final class AfterwordSettings {
    /// Sentinel `defaultEngineID` value that deterministically picks the best locally installed engine
    /// on this device (Mac: Cohere -> Parakeet -> Whisper -> Apple Speech; iPhone: Parakeet -> Whisper -> Apple Speech).
    static let automaticEngineID = "auto"

    #if os(iOS)
    private static let recommendedWhisperVariant = WhisperModelCatalog.recommendedCompactDefault
    private static let recommendedParakeetVariant = ParakeetModelCatalog.recommendedCompactDefault
    private static let recommendedDenoiseQuality = "v1.2"
    #else
    private static let recommendedWhisperVariant = WhisperModelCatalog.recommendedMacDefault
    private static let recommendedParakeetVariant = ParakeetModelCatalog.recommendedMacDefault
    private static let recommendedDenoiseQuality = "v1.3"
    #endif

    private let defaults: UserDefaults
    /// "Show all N models" is local to this device and never synced; on iPhone it lives in the App Group so the app
    /// and the keyboard share it.
    private let modelListDefaults: UserDefaults
    /// Changes with every setting, so a view that shows any of them is updated.
    fileprivate var revision = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        #if os(iOS)
        modelListDefaults = defaults === UserDefaults.standard ? KeyboardKitStorage.defaults ?? defaults : defaults
        #else
        modelListDefaults = defaults
        #endif
        // Stamp the auto-title cutoff on first run so existing historical recordings are never bulk-titled.
        if defaults.object(forKey: Self.autoTitleEnabledSinceKey) == nil {
            defaults.set(Date(), forKey: Self.autoTitleEnabledSinceKey)
        }
    }

    /// Per-Mac toggle: ON on an always-on transcription hub (e.g., Mac Studio), OFF on laptops. Off on a fresh Mac, so
    /// the user explicitly designates one hub (docs/DECISIONS.md).
    @ObservationIgnored @StoredSetting("mac.autoTranscribeOnThisMac") var autoTranscribeOnThisMac = false
    /// Default transcription engine ID (`apple-speech`, `parakeet`, or `whisperkit`).
    @ObservationIgnored @StoredSetting("defaultEngineID") var defaultEngineID = automaticEngineID
    /// Selected built-in WhisperKit CoreML model variant.
    @ObservationIgnored @StoredSetting("whisperModelVariant") var whisperModelVariant = recommendedWhisperVariant
    /// Selected built-in Parakeet TDT CoreML model variant.
    @ObservationIgnored @StoredSetting("parakeetModelVariant") var parakeetModelVariant = recommendedParakeetVariant
    /// Selected built-in Cohere Transcribe 2 / 2.0 Nano model (Mac).
    @ObservationIgnored @StoredSetting("cohereModelVariant") var cohereModelVariant = CohereModelCatalog.recommendedMacDefault
    /// Optional preferred locale override (empty = use recording locale / system locale / auto-detect).
    @ObservationIgnored @StoredSetting("defaultLocaleIdentifier") var defaultLocaleIdentifier = ""
    /// Local LRU audio cache cap on iPhone in megabytes (only evicts CloudKit-confirmed audio).
    @ObservationIgnored @StoredSetting("iphone.audioCacheLimitMB") var iPhoneAudioCacheLimitMB = 500
    /// Noise cleaner model raw value (`"v1.3"` best quality, `"v1.2"` fast & light).
    @ObservationIgnored @StoredSetting("denoiseQuality") var denoiseQuality = recommendedDenoiseQuality
    /// Identify speakers (on-device diarization) after each transcription.
    @ObservationIgnored @StoredSetting("diarizeDuringTranscription") var diarizeDuringTranscription = false
    /// Opt-in: call the owner's voice Me among a recording's speakers (`OwnerVoice`).
    @ObservationIgnored @StoredSetting("tagMyVoiceAsMe") var tagMyVoiceAsMe = false
    /// Opt-in live transcription while recording on Mac (parallel 16 kHz tap; `.aac` archive untouched).
    @ObservationIgnored @StoredSetting("mac.liveTranscriptionWhileRecording") var liveTranscriptionWhileRecording = false
    /// What to do when a call starts on this Mac, per `CallApp`: a `CallRecordingMode`, Ask for one not in here.
    @ObservationIgnored @StoredSetting("mac.callRecordingModes") var callRecordingModes: [String: String] = [:]
    /// "Show all N models" in model lists (`modelListDefaults`).
    @ObservationIgnored @StoredSetting(showAllModelsKey) var showAllModels = false
    /// Hub only: transcribe bulk-imported history (newest first) when no new recording is waiting. Off by default;
    /// imports never enter the automatic queue otherwise (docs/IMPORT.md).
    @ObservationIgnored @StoredSetting("mac.importBackfillEnabled") var importBackfillEnabled = false
    /// Temporarily stops the import backfill (e.g. during benchmark speed runs) without forgetting the choice.
    @ObservationIgnored @StoredSetting("mac.importBackfillPaused") var importBackfillPaused = false
    /// Opt-in iOS 26+ native recorder toggle: enables `.bluetoothHighQualityRecording` with
    /// `.allowBluetoothHFP` fallback and suppresses system alert interruptions while recording.
    /// Strictly OFF by default.
    @ObservationIgnored @StoredSetting("iphone.highQualityBluetoothRecording") var highQualityBluetoothRecording = false

    /// What writes recording summaries on this device (`SummaryProvider.id`). On-device Apple Intelligence until the
    /// user picks a cloud model (their own key) or, on a Mac, the local LLM server.
    @ObservationIgnored @StoredSetting("summaries.provider") var summaryProviderID = SummaryProvider.appleIntelligence.id

    /// Automatically generate a short topic title for newly finished recordings once transcribed.
    /// Never bulk-titles historical or imported recordings on launch.
    @ObservationIgnored @StoredSetting("recordings.autoTitleNewRecordings") var autoTitleNewRecordings = true

    private static let autoTitleEnabledSinceKey = "afterword.recordings.autoTitleEnabledSince"

    /// Recordings created before this timestamp are historical and are never auto-titled.
    var autoTitleEnabledSince: Date {
        if let stored = defaults.object(forKey: Self.autoTitleEnabledSinceKey) as? Date {
            return stored
        }
        let now = Date()
        defaults.set(now, forKey: Self.autoTitleEnabledSinceKey)
        return now
    }

    func setAutoTitleNewRecordings(_ enabled: Bool) {
        let wasEnabled = autoTitleNewRecordings
        autoTitleNewRecordings = enabled
        if enabled && !wasEnabled {
            defaults.set(Date(), forKey: Self.autoTitleEnabledSinceKey)
        }
    }

    var summaryProvider: SummaryProvider {
        get {
            guard let provider = SummaryProvider(id: summaryProviderID) else { return .appleIntelligence }
            #if !os(macOS)
            if provider == .localLLM { return .appleIntelligence }
            #endif
            return provider
        }
        set { summaryProviderID = newValue.id }
    }

    private static let showAllModelsKey = "models.showAll"

    fileprivate func store(for key: String) -> UserDefaults {
        key == Self.showAllModelsKey ? modelListDefaults : defaults
    }

    /// An iPhone that never chose a recordings Parakeet model but already downloaded the old default
    /// (Redux) keeps it; new installs get Ultra (`ParakeetModelCatalog.recommendedCompactDefault`).
    /// Runs once: a fresh install that later downloads Redux (e.g. for the keyboard) keeps Ultra.
    func pinCompactParakeetDefaultIfNeeded(installedVariants: Set<String>) {
        #if os(iOS)
        let checkedKey = "afterword.iphone.compactParakeetDefaultChecked"
        guard !defaults.bool(forKey: checkedKey) else { return }
        defaults.set(true, forKey: checkedKey)
        if let pinned = ParakeetModelCatalog.compactVariantToPin(
            persisted: defaults.string(forKey: "afterword.parakeetModelVariant"),
            installed: installedVariants
        ) {
            parakeetModelVariant = pinned
        }
        #endif
    }

    var effectiveWhisperModelVariant: String { Self.trimmed(whisperModelVariant) ?? Self.recommendedWhisperVariant }
    var effectiveParakeetModelVariant: String { Self.trimmed(parakeetModelVariant) ?? Self.recommendedParakeetVariant }
    var effectiveCohereModelVariant: String { Self.trimmed(cohereModelVariant) ?? CohereModelCatalog.recommendedMacDefault }
    var effectiveLocale: Locale? { Self.trimmed(defaultLocaleIdentifier).map(Locale.init(identifier:)) }

    #if !os(watchOS)
    var effectiveDenoiseQuality: DenoiseQuality {
        DenoiseQuality.resolve(Self.trimmed(denoiseQuality) ?? Self.recommendedDenoiseQuality)
    }
    #endif

    var iPhoneAudioCacheLimitBytes: Int64 {
        Int64(max(50, iPhoneAudioCacheLimitMB)) * 1024 * 1024
    }

    /// Nil when nothing but white space is left.
    private static func trimmed(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// A property of `AfterwordSettings` kept in `UserDefaults` under `afterword.<key>`; its initial value applies until
/// the user sets one.
@MainActor
@propertyWrapper
struct StoredSetting<Value> {
    private let key: String
    private let fallback: Value

    init(wrappedValue: Value, _ key: String) {
        self.key = key
        self.fallback = wrappedValue
    }

    @available(*, unavailable, message: "Only for properties of AfterwordSettings")
    var wrappedValue: Value {
        get { fatalError() }
        set { fatalError() }
    }

    static subscript(
        _enclosingInstance settings: AfterwordSettings,
        wrapped _: ReferenceWritableKeyPath<AfterwordSettings, Value>,
        storage storage: ReferenceWritableKeyPath<AfterwordSettings, Self>
    ) -> Value {
        get {
            let setting = settings[keyPath: storage]
            _ = settings.revision
            return settings.store(for: setting.key).object(forKey: "afterword." + setting.key) as? Value ?? setting.fallback
        }
        set {
            let key = settings[keyPath: storage].key
            settings.store(for: key).set(newValue, forKey: "afterword." + key)
            settings.revision += 1
        }
    }
}
