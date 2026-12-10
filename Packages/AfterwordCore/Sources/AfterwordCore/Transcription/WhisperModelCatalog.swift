import Foundation

/// Curated CoreML Whisper model preset run directly in-process via WhisperKit (no external app required).
public struct WhisperModelPreset: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let displayName: String
    public let shortName: String
    public let approximateSize: String
    public let isMultilingual: Bool
    public let summary: String
    /// Hugging Face model repository hosting the Core ML artifacts.
    public let repository: String
    /// Optional pinned Git commit SHA in `repository` (nil uses the repository's default branch).
    public let revision: String?
    /// True when the Core ML `.mlmodelc` folders and `tokenizer.json` live at the repository root
    /// instead of under an `openai_whisper-<variant>` subfolder.
    public let isRootLayout: Bool

    public init(
        id: String,
        displayName: String,
        shortName: String,
        approximateSize: String,
        isMultilingual: Bool,
        summary: String,
        repository: String = WhisperModelCatalog.modelRepository,
        revision: String? = nil,
        isRootLayout: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.shortName = shortName
        self.approximateSize = approximateSize
        self.isMultilingual = isMultilingual
        self.summary = summary
        self.repository = repository
        self.revision = revision
        self.isRootLayout = isRootLayout
    }
}

/// Built-in WhisperKit model catalog and text normalization helpers.
public enum WhisperModelCatalog {
    public static let engineID = "whisperkit"
    public static let modelRepository = "argmaxinc/whisperkit-coreml"
    public static let recommendedMacDefault = "large-v3-v20240930_turbo"
    public static let recommendedCompactDefault = "large-v3-v20240930_turbo_632MB"
    public static let theWhisperTurboID = "thewhisper-large-v3-turbo"
    public static let theWhisperTurboRepository = "enconvo/thewhisper-large-v3-turbo-coreml"
    public static let theWhisperTurboRevision = "5823379d8e53f2f33dfb9bf60fa4dc958ec132ae"

    public static let presets: [WhisperModelPreset] = [
        WhisperModelPreset(
            id: "large-v3-v20240930_turbo",
            displayName: "Large v3 Turbo",
            shortName: "Large v3 Turbo",
            approximateSize: "~1.6 GB",
            isMultilingual: true,
            summary: "Recommended on Mac — highest speed and accuracy across languages."
        ),
        WhisperModelPreset(
            id: theWhisperTurboID,
            displayName: "TheWhisper Large v3 Turbo",
            shortName: "TheWhisper Turbo",
            approximateSize: "~665 MB",
            isMultilingual: true,
            summary: "Recommended for English Whisper — fine-tuned Large v3 Turbo (CC BY 4.0) with stronger long-audio accuracy in a compact 665 MB download.",
            repository: theWhisperTurboRepository,
            revision: theWhisperTurboRevision,
            isRootLayout: true
        ),
        WhisperModelPreset(
            id: "large-v3-v20240930_turbo_632MB",
            displayName: "Large v3 Turbo (Compact)",
            shortName: "Turbo Compact",
            approximateSize: "~632 MB",
            isMultilingual: true,
            summary: "Quantized Large v3 Turbo — fast near-flagship accuracy in a compact download."
        ),
        WhisperModelPreset(
            id: "small",
            displayName: "Small (Multilingual)",
            shortName: "Small",
            approximateSize: "~480 MB",
            isMultilingual: true,
            summary: "Balanced accuracy and fast startup."
        ),
        WhisperModelPreset(
            id: "base.en",
            displayName: "Base (English)",
            shortName: "Base (EN)",
            approximateSize: "~145 MB",
            isMultilingual: false,
            summary: "Lightweight English model for fast local runs."
        ),
        WhisperModelPreset(
            id: "tiny.en",
            displayName: "Tiny (English)",
            shortName: "Tiny (EN)",
            approximateSize: "~75 MB",
            isMultilingual: false,
            summary: "Smallest model for quick tests."
        )
    ]

    public static func preset(for variant: String) -> WhisperModelPreset? {
        presets.first { $0.id == variant }
    }

    public static func displayName(for variant: String) -> String {
        preset(for: variant)?.displayName ?? variant
    }

    public static func shortName(for variant: String) -> String {
        preset(for: variant)?.shortName ?? variant
    }

    /// Validates an optional explicit locale against English-only vs multilingual Whisper presets.
    public static func supportsLocale(_ locale: Locale?, for variant: String) -> Bool {
        guard let code = whisperLanguageCode(for: locale) else { return true }
        if preset(for: variant)?.isMultilingual == false || variant.hasSuffix(".en") {
            return code == "en"
        }
        return true
    }

    /// Strips any residual Whisper control tokens (e.g. `<|startoftranscript|>`, `<|en|>`, `<|0.00|>`)
    /// and collapses extraneous whitespace into clean readable text.
    public static func cleanSegmentText(_ raw: String) -> String {
        let withoutTokens = raw.replacingOccurrences(
            of: #"<\|[^|>]+\|>"#,
            with: "",
            options: .regularExpression
        )
        return withoutTokens
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Maps an optional Apple `Locale` to the ISO 639-1 language code Whisper expects (nil = auto-detect).
    public static func whisperLanguageCode(for locale: Locale?) -> String? {
        guard let code = locale?.language.languageCode?.identifier.lowercased(), !code.isEmpty else {
            return nil
        }
        return code
    }
}
