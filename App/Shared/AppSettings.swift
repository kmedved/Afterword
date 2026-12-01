import AfterwordCore
import Combine
import Foundation

/// Per-device preferences persisted in `UserDefaults`.
@MainActor
final class AfterwordSettings: ObservableObject {
    private enum Keys {
        static let autoTranscribeOnThisMac = "afterword.mac.autoTranscribeOnThisMac"
        static let defaultEngineID = "afterword.mac.defaultEngineID"
        static let macWhisperModelID = "afterword.mac.macWhisperModelID"
        static let defaultLocaleIdentifier = "afterword.defaultLocaleIdentifier"
        static let iPhoneAudioCacheLimitMB = "afterword.iphone.audioCacheLimitMB"
    }

    private let defaults: UserDefaults

    /// Per-Mac toggle: ON on an always-on transcription hub (e.g., Mac Studio), OFF on laptops.
    @Published var autoTranscribeOnThisMac: Bool {
        didSet { defaults.set(autoTranscribeOnThisMac, forKey: Keys.autoTranscribeOnThisMac) }
    }

    /// Default transcription engine ID (`apple-speech` or `macwhisper-cli`).
    @Published var defaultEngineID: String {
        didSet { defaults.set(defaultEngineID, forKey: Keys.defaultEngineID) }
    }

    /// Selected MacWhisper model ID (nil/empty = MacWhisper default model).
    @Published var macWhisperModelID: String {
        didSet { defaults.set(macWhisperModelID, forKey: Keys.macWhisperModelID) }
    }

    /// Optional preferred locale override (empty = use recording locale / system locale).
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
        self.defaultEngineID = defaults.string(forKey: Keys.defaultEngineID) ?? "apple-speech"
        self.macWhisperModelID = defaults.string(forKey: Keys.macWhisperModelID) ?? ""
        self.defaultLocaleIdentifier = defaults.string(forKey: Keys.defaultLocaleIdentifier) ?? ""
        let savedCacheMB = defaults.integer(forKey: Keys.iPhoneAudioCacheLimitMB)
        self.iPhoneAudioCacheLimitMB = savedCacheMB > 0 ? savedCacheMB : 500
    }

    var effectiveMacWhisperModelID: String? {
        let trimmed = macWhisperModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var effectiveLocale: Locale? {
        let trimmed = defaultLocaleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : Locale(identifier: trimmed)
    }

    var iPhoneAudioCacheLimitBytes: Int64 {
        Int64(max(50, iPhoneAudioCacheLimitMB)) * 1024 * 1024
    }
}
