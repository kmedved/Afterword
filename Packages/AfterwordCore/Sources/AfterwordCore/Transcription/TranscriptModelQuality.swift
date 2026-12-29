import Foundation

/// Relative quality of transcription models within one engine family, used to keep a higher-quality
/// transcript (e.g. the Mac's Whisper Large v3 Turbo) from being replaced by a lower-quality one (e.g. an
/// iPhone's Compact model) and to let a hub Mac upgrade lower-quality transcripts.
///
/// A call transcribed channel by channel is better than one transcribed mixed, whatever the models: only it tells who
/// spoke. A live preview is worse than any transcript of the whole recording, whatever the models. `grade` carries both
/// along with the model, so every comparison here and in sync sees them.
public enum TranscriptModelQuality {
    private static let perChannelMark = "+channels"
    private static let livePreviewMark = "+preview"

    /// What a transcript is compared by: its model, marked for a live preview, or when each channel of a call was
    /// transcribed on its own. For any other recording it is the model, as older builds compare it.
    public static func grade(model: String?, audioLayout: RecordingAudioLayout?, isLivePreview: Bool? = nil) -> String? {
        if isLivePreview == true { return (model ?? "") + livePreviewMark }
        return audioLayout == nil ? model : (model ?? "") + perChannelMark
    }

    private static func isPerChannel(_ grade: String?) -> Bool { grade?.hasSuffix(perChannelMark) == true }
    private static func isLivePreview(_ grade: String?) -> Bool { grade?.hasSuffix(livePreviewMark) == true }

    /// Higher is better, and negative for a live preview; nil when the engine or model is unknown (callers then fall
    /// back to recency).
    public static func rank(engine: String, model grade: String?) -> Int? {
        guard let grade else { return nil }
        if isLivePreview(grade) {
            return rank(engine: engine, model: String(grade.dropLast(livePreviewMark.count))).map { $0 - 100 }
        }
        let model = isPerChannel(grade) ? String(grade.dropLast(perChannelMark.count)) : grade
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

    /// Whether a local transcript should win over a remote one of the same engine: the higher grade first, then the
    /// newer `completedAt` (re-transcriptions and speaker renames bump it).
    public static func prefersLocal(
        localModel: String?, localCompletedAt: Date,
        remoteModel: String?, remoteCompletedAt: Date,
        engine: String
    ) -> Bool {
        if isLower(localModel, than: remoteModel, engine: engine) { return false }
        if isLower(remoteModel, than: localModel, engine: engine) { return true }
        return localCompletedAt > remoteCompletedAt
    }

    /// True when only `model` is a live preview, or only `other` was made channel by channel; else only when both models
    /// are ranked and `model` ranks strictly below `other`.
    public static func isLower(_ model: String?, than other: String?, engine: String) -> Bool {
        if isLivePreview(model) != isLivePreview(other) { return isLivePreview(model) }
        if isPerChannel(model) != isPerChannel(other) { return isPerChannel(other) }
        guard let lhs = rank(engine: engine, model: model),
              let rhs = rank(engine: engine, model: other) else { return false }
        return lhs < rhs
    }
}

extension Transcript {
    /// What this transcript is compared with others from the same engine by (`TranscriptModelQuality`).
    public var grade: String? {
        TranscriptModelQuality.grade(model: model, audioLayout: audioLayout, isLivePreview: isLivePreview)
    }
}
