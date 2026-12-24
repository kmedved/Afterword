import Foundation

/// A downloadable speech model in one of the catalogs.
public struct SpeechModelPreset: Sendable, Equatable, Identifiable {
    /// The variant name settings, transcripts and model folders use.
    public let id: String
    public let displayName: String
    public let shortName: String
    public let approximateSize: String
    public var isMultilingual = true
    public let summary: String
    /// Hugging Face repository, for the engines that download one themselves (Cohere, Whisper).
    public var repository = ""
    /// Pinned Git commit in `repository` (nil: its default branch).
    public var revision: String?
    /// Whisper: the Core ML folders and `tokenizer.json` are at the repository's root instead of in an
    /// `openai_whisper-<variant>` folder.
    public var isRootLayout = false
}

public typealias CohereModelPreset = SpeechModelPreset
public typealias ParakeetModelPreset = SpeechModelPreset
public typealias WhisperModelPreset = SpeechModelPreset

/// The models of one downloadable engine.
public protocol SpeechModelCatalog {
    static var engineID: String { get }
    static var presets: [SpeechModelPreset] { get }
    /// Whether `variant` transcribes the language (`nil` = automatic, always true).
    static func supportsLocale(_ locale: Locale?, for variant: String) -> Bool
}

extension SpeechModelCatalog {
    public static func preset(for variant: String) -> SpeechModelPreset? {
        presets.first { $0.id == variant }
    }

    public static func displayName(for variant: String) -> String {
        preset(for: variant)?.displayName ?? variant
    }

    public static func shortName(for variant: String) -> String {
        preset(for: variant)?.shortName ?? variant
    }
}

extension Locale {
    /// Two-letter language code, or nil without a language.
    var speechLanguageCode: String? {
        language.languageCode.map { $0.identifier.lowercased() }.flatMap { $0.isEmpty ? nil : $0 }
    }
}
