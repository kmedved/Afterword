import Foundation

/// Curated Cohere Transcribe 2 / 2.0 Nano model preset (`Apache License 2.0`).
public struct CohereModelPreset: Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String
    public let shortName: String
    public let approximateSize: String
    /// Cohere's own Hugging Face repository, converted on this Mac after the download.
    public let repoID: String
    public let folderName: String
    public let isNano: Bool
    public let summary: String
}

/// Built-in Cohere Transcribe 2 & 2.0 Nano model catalog and language checks.
public enum CohereModelCatalog {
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

    public static let presets: [CohereModelPreset] = [
        CohereModelPreset(
            id: cohere2BID,
            displayName: "Cohere Transcribe 2 (2B · GPU)",
            shortName: "Transcribe 2 (2B)",
            approximateSize: "~2.1 GB",
            repoID: "CohereLabs/cohere-transcribe-2.0",
            folderName: "cohere-2.0",
            isNano: false,
            summary: "Highest accuracy across 14 languages with 10 ms word alignment (native INT8/INT4 Metal 4 GPU with zero Neural Engine contention)."
        ),
        CohereModelPreset(
            id: cohereNanoID,
            displayName: "Cohere Transcribe 2.0 Nano",
            shortName: "Transcribe 2.0 Nano",
            approximateSize: "~460 MB",
            repoID: "CohereLabs/cohere-transcribe-2.0-nano",
            folderName: "cohere-2.0-nano",
            isNano: true,
            summary: "Fast 450M model across 14 languages with 10 ms word alignment on the Metal 4 GPU."
        )
    ]

    public static func preset(for variant: String) -> CohereModelPreset? {
        presets.first { $0.id == variant }
    }

    public static func displayName(for variant: String) -> String {
        preset(for: variant)?.displayName ?? variant
    }

    public static func shortName(for variant: String) -> String {
        preset(for: variant)?.shortName ?? variant
    }

    /// Validates an optional explicit locale against Cohere's 14 supported languages (`nil` = automatic).
    public static func supportsLocale(_ locale: Locale?) -> Bool {
        guard let code = locale?.language.languageCode?.identifier.lowercased(), !code.isEmpty else {
            return true
        }
        return supportedLanguageCodes.contains(code)
    }

    /// Maps an optional locale to the model's language key (`"auto"` when `nil`).
    public static func languageKey(for locale: Locale?) -> String {
        guard let code = locale?.language.languageCode?.identifier.lowercased(), !code.isEmpty else {
            return "auto"
        }
        return supportedLanguageCodes.contains(code) ? code : "auto"
    }
}
