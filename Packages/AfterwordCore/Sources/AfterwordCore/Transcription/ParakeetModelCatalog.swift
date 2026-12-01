import Foundation

/// Curated NVIDIA Parakeet TDT CoreML model preset run directly in-process via FluidAudio
/// on the Apple Neural Engine (zero external app or cloud API required).
public struct ParakeetModelPreset: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let displayName: String
    public let approximateSize: String
    public let isMultilingual: Bool
    public let summary: String

    public init(
        id: String,
        displayName: String,
        approximateSize: String,
        isMultilingual: Bool,
        summary: String
    ) {
        self.id = id
        self.displayName = displayName
        self.approximateSize = approximateSize
        self.isMultilingual = isMultilingual
        self.summary = summary
    }
}

/// Built-in Parakeet TDT CoreML model catalog and display helpers.
public enum ParakeetModelCatalog {
    public static let engineID = "parakeet"
    public static let recommendedMacDefault = "parakeet-tdt-v3"
    public static let recommendedCompactDefault = "parakeet-redux"

    public static let presets: [ParakeetModelPreset] = [
        ParakeetModelPreset(
            id: "parakeet-tdt-v3",
            displayName: "Parakeet TDT v3 (Multilingual)",
            approximateSize: "~650 MB",
            isMultilingual: true,
            summary: "Recommended on Mac — blazing Apple Neural Engine speed across 25 European languages."
        ),
        ParakeetModelPreset(
            id: "parakeet-ultra",
            displayName: "Parakeet Ultra (Multilingual)",
            approximateSize: "~650 MB",
            isMultilingual: true,
            summary: "Post-trained v3 variant with higher accuracy at the same Neural Engine speed."
        ),
        ParakeetModelPreset(
            id: "parakeet-redux",
            displayName: "Parakeet Redux (Compact)",
            approximateSize: "~220 MB",
            isMultilingual: true,
            summary: "Recommended on iPhone — 2-bit compressed v3 encoder in a small download."
        ),
        ParakeetModelPreset(
            id: "parakeet-tdt-v2",
            displayName: "Parakeet TDT v2 (English)",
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
}
