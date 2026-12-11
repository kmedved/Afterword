import Foundation

/// Curated NVIDIA Parakeet TDT CoreML model preset run directly in-process via FluidAudio
/// on the Apple Neural Engine (zero external app or cloud API required).
public struct ParakeetModelPreset: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let displayName: String
    public let shortName: String
    public let approximateSize: String
    public let isMultilingual: Bool
    public let summary: String

    public init(
        id: String,
        displayName: String,
        shortName: String,
        approximateSize: String,
        isMultilingual: Bool,
        summary: String
    ) {
        self.id = id
        self.displayName = displayName
        self.shortName = shortName
        self.approximateSize = approximateSize
        self.isMultilingual = isMultilingual
        self.summary = summary
    }
}

/// Built-in Parakeet TDT CoreML model catalog and display helpers.
public enum ParakeetModelCatalog {
    public static let engineID = "parakeet"
    public static let fluidSpeechProID = "fluid-speech-pro"
    public static let recommendedMacDefault = fluidSpeechProID
    public static let recommendedCompactDefault = "parakeet-redux"
    /// The iPhone keyboard's model: English-only V2, which upstream measured inside a keyboard
    /// extension on a physical iPhone 17 Pro (anomalyco/hex).
    public static let keyboardDefault = "parakeet-tdt-v2"

    /// ISO 639-1 language codes supported by Parakeet TDT v3 (25 European languages).
    public static let v3SupportedLanguageCodes: Set<String> = [
        "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it",
        "lv", "lt", "mt", "pl", "pt", "ro", "ru", "sk", "sl", "es", "sv", "uk"
    ]

    public static let presets: [ParakeetModelPreset] = [
        ParakeetModelPreset(
            id: "fluid-speech-pro",
            displayName: "Fluid Speech Pro (Multilingual)",
            shortName: "Fluid Pro",
            approximateSize: "~650 MB",
            isMultilingual: true,
            summary: "Recommended on Mac — highest-accuracy open model under 1B (CC BY 4.0) across 25 European languages on the Neural Engine."
        ),
        ParakeetModelPreset(
            id: "parakeet-tdt-v3",
            displayName: "Parakeet TDT v3 (Multilingual)",
            shortName: "TDT v3",
            approximateSize: "~650 MB",
            isMultilingual: true,
            summary: "Blazing Apple Neural Engine speed across 25 European languages."
        ),
        ParakeetModelPreset(
            id: "parakeet-ultra",
            displayName: "Parakeet Ultra (Multilingual)",
            shortName: "Ultra",
            approximateSize: "~650 MB",
            isMultilingual: true,
            summary: "Post-trained v3 variant with higher accuracy at the same Neural Engine speed."
        ),
        ParakeetModelPreset(
            id: "parakeet-redux",
            displayName: "Parakeet Redux (Compact)",
            shortName: "Redux",
            approximateSize: "~220 MB",
            isMultilingual: true,
            summary: "Recommended on iPhone — 2-bit compressed v3 encoder in a small download."
        ),
        ParakeetModelPreset(
            id: "parakeet-tdt-v2",
            displayName: "Parakeet TDT v2 (English)",
            shortName: "TDT v2 (EN)",
            approximateSize: "~650 MB",
            isMultilingual: false,
            summary: "English-only vocabulary tuned for maximum English dictation precision."
        )
    ]

    public static func preset(for variant: String) -> ParakeetModelPreset? {
        presets.first { $0.id == variant }
    }

    public static func displayName(for variant: String) -> String {
        preset(for: variant)?.displayName ?? variant
    }

    public static func shortName(for variant: String) -> String {
        preset(for: variant)?.shortName ?? variant
    }

    public static func supportedLanguageCodes(for variant: String) -> Set<String> {
        if preset(for: variant)?.isMultilingual == false || variant == "parakeet-tdt-v2" {
            return ["en"]
        }
        return v3SupportedLanguageCodes
    }

    /// Validates an optional explicit locale against the Parakeet variant's supported languages (`nil` = automatic).
    public static func supportsLocale(_ locale: Locale?, for variant: String) -> Bool {
        guard let code = locale?.language.languageCode?.identifier.lowercased(), !code.isEmpty else {
            return true
        }
        return supportedLanguageCodes(for: variant).contains(code)
    }
}
