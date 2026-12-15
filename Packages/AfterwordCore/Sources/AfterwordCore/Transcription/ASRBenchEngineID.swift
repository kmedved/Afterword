import Foundation

/// One built-in engine and model preset, named the way the ASR bench names it (`--bench-engine`,
/// `scripts/asr-bench`). Every Parakeet, Cohere, and WhisperKit preset in the catalogs is accepted by its
/// bare ID (`fluid-speech-pro`, `cohere-2.0`, `large-v3-v20240930_turbo`) or as `family:preset`
/// (`parakeet:parakeet-tdt-v3`); Apple Speech has no preset and is `apple-speech`. The bench's older
/// shorthands still work: `cohere-nano`, `cohere-2b`, and `parakeet` (the Mac's default Parakeet).
public struct ASRBenchEngineID: Sendable, Equatable, Hashable {
    public enum Family: String, Sendable, CaseIterable {
        case cohere
        case parakeet
        case whisperkit
        case appleSpeech = "apple-speech"
    }

    public let family: Family
    /// The catalog preset ID; nil for Apple Speech.
    public let variant: String?

    public init(family: Family, variant: String?) {
        self.family = family
        self.variant = variant
    }

    /// `family:preset`, or `apple-speech`. `resolve(canonical)` returns this value again.
    public var canonical: String {
        variant.map { "\(family.rawValue):\($0)" } ?? family.rawValue
    }

    /// The preset IDs each family's catalog offers.
    public static func presetIDs(for family: Family) -> [String] {
        switch family {
        case .cohere: CohereModelCatalog.presets.map(\.id)
        case .parakeet: ParakeetModelCatalog.presets.map(\.id)
        case .whisperkit: WhisperModelCatalog.presets.map(\.id)
        case .appleSpeech: []
        }
    }

    /// Every engine the bench can name, canonically spelled, in catalog order.
    public static var allCanonicalIDs: [String] {
        Family.allCases.flatMap { family -> [String] in
            family == .appleSpeech
                ? [family.rawValue]
                : presetIDs(for: family).map { ASRBenchEngineID(family: family, variant: $0).canonical }
        }
    }

    /// The engine `raw` names, or nil when it names none (an unknown preset, or a preset under the
    /// wrong family). Bare `whisperkit` is not a preset: the bench takes it with an explicit model folder.
    public static func resolve(_ raw: String) -> ASRBenchEngineID? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch name {
        case "apple-speech": return ASRBenchEngineID(family: .appleSpeech, variant: nil)
        case "cohere-nano": return ASRBenchEngineID(family: .cohere, variant: CohereModelCatalog.cohereNanoID)
        case "cohere-2b": return ASRBenchEngineID(family: .cohere, variant: CohereModelCatalog.cohere2BID)
        case "parakeet": return ASRBenchEngineID(family: .parakeet, variant: ParakeetModelCatalog.recommendedMacDefault)
        default: break
        }
        if let colon = name.firstIndex(of: ":") {
            guard let family = Family(rawValue: String(name[..<colon])), family != .appleSpeech else { return nil }
            let variant = String(name[name.index(after: colon)...])
            return presetIDs(for: family).contains(variant) ? ASRBenchEngineID(family: family, variant: variant) : nil
        }
        // Bare preset IDs: the catalogs' IDs don't collide (ASRBenchEngineIDTests checks), so one family matches.
        for family in Family.allCases where presetIDs(for: family).contains(name) {
            return ASRBenchEngineID(family: family, variant: name)
        }
        return nil
    }
}
