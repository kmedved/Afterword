import Foundation

/// Built-in Cohere Transcribe 2 & 2.0 Nano model catalog and language checks.
public enum CohereModelCatalog: SpeechModelCatalog {
    public static let engineID = "cohere"
    public static let cohere2BID = "cohere-2.0"
    public static let cohereNanoID = "cohere-2.0-nano"
    public static let recommendedMacDefault = cohere2BID
    /// What Cohere runs on, for status lines and bench rows.
    public static let backendName = "Metal 4 GPU"
    public static let attributionNotice = "Cohere Transcribe 2 (Apache 2.0); Metal 4 kernels adapted from cohere-metal (MIT)."

    /// 14 ISO 639-1 language codes supported by Cohere Transcribe 2 & 2.0 Nano.
    public static let supportedLanguageCodes: Set<String> = [
        "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"
    ]

    /// Cohere's own repositories, converted on this Mac after the download.
    public static let presets = [
        SpeechModelPreset(
            id: cohere2BID,
            displayName: "Cohere Transcribe 2 (2B · GPU)",
            shortName: "Transcribe 2 (2B)",
            approximateSize: "~2.1 GB",
            summary: "Highest accuracy across 14 languages with 10 ms word alignment (native INT8/INT4 Metal 4 GPU with zero Neural Engine contention).",
            repository: "CohereLabs/cohere-transcribe-2.0"
        ),
        SpeechModelPreset(
            id: cohereNanoID,
            displayName: "Cohere Transcribe 2.0 Nano",
            shortName: "Transcribe 2.0 Nano",
            approximateSize: "~460 MB",
            summary: "Fast 450M model across 14 languages with 10 ms word alignment on the Metal 4 GPU.",
            repository: "CohereLabs/cohere-transcribe-2.0-nano"
        )
    ]

    public static func supportsLocale(_ locale: Locale?, for variant: String = recommendedMacDefault) -> Bool {
        locale?.speechLanguageCode.map(supportedLanguageCodes.contains) ?? true
    }

    /// Maps an optional locale to the model's language key (`"auto"` when `nil`).
    public static func languageKey(for locale: Locale?) -> String {
        locale?.speechLanguageCode.flatMap { supportedLanguageCodes.contains($0) ? $0 : nil } ?? "auto"
    }
}
