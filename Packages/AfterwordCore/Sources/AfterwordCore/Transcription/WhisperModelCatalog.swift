import Foundation

/// Built-in WhisperKit model catalog and text normalization helpers.
public enum WhisperModelCatalog: SpeechModelCatalog {
    public static let engineID = "whisperkit"
    public static let modelRepository = "argmaxinc/whisperkit-coreml"
    public static let recommendedMacDefault = "large-v3-v20240930_turbo"
    public static let recommendedCompactDefault = "large-v3-v20240930_turbo_632MB"
    public static let theWhisperTurboID = "thewhisper-large-v3-turbo"
    public static let theWhisperTurboRepository = "enconvo/thewhisper-large-v3-turbo-coreml"
    public static let theWhisperTurboRevision = "5823379d8e53f2f33dfb9bf60fa4dc958ec132ae"

    public static let presets = [
        SpeechModelPreset(
            id: "large-v3-v20240930_turbo",
            displayName: "Large v3 Turbo",
            shortName: "Large v3 Turbo",
            approximateSize: "~1.6 GB",
            summary: "Whisper's flagship: 99 languages, for languages Cohere and Parakeet don't cover.",
            repository: modelRepository
        ),
        SpeechModelPreset(
            id: theWhisperTurboID,
            displayName: "TheWhisper Large v3 Turbo",
            shortName: "TheWhisper Turbo",
            approximateSize: "~665 MB",
            summary: "Large v3 Turbo fine-tuned for English (CC BY 4.0), with stronger long-audio accuracy in a 665 MB download.",
            repository: theWhisperTurboRepository,
            revision: theWhisperTurboRevision,
            isRootLayout: true
        ),
        SpeechModelPreset(
            id: "large-v3-v20240930_turbo_632MB",
            displayName: "Large v3 Turbo (Compact)",
            shortName: "Turbo Compact",
            approximateSize: "~632 MB",
            summary: "Quantized Large v3 Turbo: the same accuracy in a smaller download.",
            repository: modelRepository
        ),
        SpeechModelPreset(
            id: "small",
            displayName: "Small (Multilingual)",
            shortName: "Small",
            approximateSize: "~480 MB",
            summary: "Older, smaller multilingual Whisper.",
            repository: modelRepository
        ),
        SpeechModelPreset(
            id: "base.en",
            displayName: "Base (English)",
            shortName: "Base (EN)",
            approximateSize: "~145 MB",
            isMultilingual: false,
            summary: "Lightweight English model for fast local runs.",
            repository: modelRepository
        ),
        SpeechModelPreset(
            id: "tiny.en",
            displayName: "Tiny (English)",
            shortName: "Tiny (EN)",
            approximateSize: "~75 MB",
            isMultilingual: false,
            summary: "Smallest model for quick tests.",
            repository: modelRepository
        )
    ]

    public static func supportsLocale(_ locale: Locale?, for variant: String) -> Bool {
        let isEnglishOnly = preset(for: variant)?.isMultilingual == false || variant.hasSuffix(".en")
        return !isEnglishOnly || [nil, "en"].contains(locale?.speechLanguageCode)
    }

    /// Strips any residual Whisper control tokens (e.g. `<|startoftranscript|>`, `<|en|>`, `<|0.00|>`)
    /// and collapses extraneous whitespace into clean readable text.
    public static func cleanSegmentText(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: #"<\|[^|>]+\|>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Maps an optional Apple `Locale` to the ISO 639-1 language code Whisper expects (nil = auto-detect).
    public static func whisperLanguageCode(for locale: Locale?) -> String? {
        locale?.speechLanguageCode
    }
}
