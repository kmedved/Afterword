import AfterwordCore
import Combine
import Foundation

/// Per-device preferences persisted in `UserDefaults`.
@MainActor
final class AfterwordSettings: ObservableObject {
    private enum Keys {
        static let autoTranscribeOnThisMac = "afterword.mac.autoTranscribeOnThisMac"
        static let defaultEngineID = "afterword.defaultEngineID"
        static let whisperModelVariant = "afterword.whisperModelVariant"
        static let parakeetModelVariant = "afterword.parakeetModelVariant"
        static let defaultLocaleIdentifier = "afterword.defaultLocaleIdentifier"
        static let iPhoneAudioCacheLimitMB = "afterword.iphone.audioCacheLimitMB"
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

    /// Optional preferred locale override (empty = use recording locale / system locale / auto-detect).
    @Published var defaultLocaleIdentifier: String {
        didSet { defaults.set(defaultLocaleIdentifier, forKey: Keys.defaultLocaleIdentifier) }
    }

    /// Local LRU audio cache cap on iPhone in megabytes (only evicts CloudKit-confirmed audio).
    @Published var iPhoneAudioCacheLimitMB: Int {
        didSet { defaults.set(iPhoneAudioCacheLimitMB, forKey: Keys.iPhoneAudioCacheLimitMB) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Default OFF on fresh Macs so the user explicitly designates one always-on hub (docs/DECISIONS.md).
        if defaults.object(forKey: Keys.autoTranscribeOnThisMac) == nil {
            self.autoTranscribeOnThisMac = false
        } else {
            self.autoTranscribeOnThisMac = defaults.bool(forKey: Keys.autoTranscribeOnThisMac)
        }
        let fallbackEngineID: String
        if #available(macOS 26.0, iOS 26.0, *) {
            fallbackEngineID = AfterwordFormatters.appleSpeechEngineID
        } else {
            fallbackEngineID = WhisperModelCatalog.engineID
        }
        self.defaultEngineID = defaults.string(forKey: Keys.defaultEngineID) ?? fallbackEngineID
        #if os(iOS)
        let defaultWhisperVariant = WhisperModelCatalog.recommendedCompactDefault
        let defaultParakeetVariant = ParakeetModelCatalog.recommendedCompactDefault
        #else
        let defaultWhisperVariant = WhisperModelCatalog.recommendedMacDefault
        let defaultParakeetVariant = ParakeetModelCatalog.recommendedMacDefault
        #endif
        self.whisperModelVariant = defaults.string(forKey: Keys.whisperModelVariant) ?? defaultWhisperVariant
        self.parakeetModelVariant = defaults.string(forKey: Keys.parakeetModelVariant) ?? defaultParakeetVariant
        self.defaultLocaleIdentifier = defaults.string(forKey: Keys.defaultLocaleIdentifier) ?? ""
        let savedCacheMB = defaults.integer(forKey: Keys.iPhoneAudioCacheLimitMB)
        self.iPhoneAudioCacheLimitMB = savedCacheMB > 0 ? savedCacheMB : 500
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

    var effectiveLocale: Locale? {
        let trimmed = defaultLocaleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : Locale(identifier: trimmed)
    }

    var iPhoneAudioCacheLimitBytes: Int64 {
        Int64(max(50, iPhoneAudioCacheLimitMB)) * 1024 * 1024
    }
}
