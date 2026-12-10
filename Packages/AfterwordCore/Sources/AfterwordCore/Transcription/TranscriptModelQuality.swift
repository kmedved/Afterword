import Foundation

/// Relative quality of transcription models within one engine family, used to keep a higher-quality
/// transcript (e.g. the Mac's Whisper Large v3 Turbo) from being replaced by a lower-quality one (e.g. an
/// iPhone's Compact model) and to let a hub Mac upgrade lower-quality transcripts.
public enum TranscriptModelQuality {
    /// Higher is better; nil when the engine or model is unknown (callers then fall back to recency).
    public static func rank(engine: String, model: String?) -> Int? {
        guard let model, !model.isEmpty else { return nil }
        switch engine.lowercased() {
        case WhisperModelCatalog.engineID:
            switch model {
            case "large-v3-v20240930_turbo", WhisperModelCatalog.theWhisperTurboID: return 4
            case "large-v3-v20240930_turbo_632MB": return 3
            case "small": return 2
            case "base.en": return 1
            case "tiny.en": return 0
            default: return nil
            }
        case ParakeetModelCatalog.engineID:
            switch model {
            case "fluid-speech-pro": return 4
            case "parakeet-ultra": return 3
            case "parakeet-tdt-v3", "parakeet-tdt-v2": return 2
            case "parakeet-redux": return 1
            default: return nil
            }
        case CohereModelCatalog.engineID:
            switch model {
            case CohereModelCatalog.cohere2BID: return 2
            case CohereModelCatalog.cohereNanoID: return 1
            default: return nil
            }
        default:
            return nil
        }
    }

    /// Whether a local transcript should win over a remote one of the same engine: the higher-ranked model first,
    /// then the newer `completedAt` (re-transcriptions and speaker renames bump it).
    public static func prefersLocal(
        localModel: String?, localCompletedAt: Date,
        remoteModel: String?, remoteCompletedAt: Date,
        engine: String
    ) -> Bool {
        if let local = rank(engine: engine, model: localModel),
           let remote = rank(engine: engine, model: remoteModel),
           local != remote {
            return local > remote
        }
        return localCompletedAt > remoteCompletedAt
    }

    /// True only when both models are ranked and `model` ranks strictly below `other`.
    public static func isLower(_ model: String?, than other: String?, engine: String) -> Bool {
        guard let lhs = rank(engine: engine, model: model),
              let rhs = rank(engine: engine, model: other) else { return false }
        return lhs < rhs
    }
}
