import Foundation

/// Plain-language "when to use what" copy for every speech model and helper model, plus the
/// sentences that explain a frontier verdict. One job, one trade, one number; no superlatives
/// that the measurements don't back (docs/DECISIONS.md §20).
public enum ModelGuide {
    /// One line: when to pick this model.
    public static func useWhen(_ ref: ASRModelRef) -> String {
        switch ref {
        case .cohere(CohereModelCatalog.cohere2BID):
            return "Fewest errors, especially in noise and on names and code terms. Best for recordings; on Macs with a smaller GPU it's slow for long push-to-talk dictations."
        case .cohere(CohereModelCatalog.cohereNanoID):
            return "About one more error per 150 words than Cohere 2B, at a quarter of the size and several times the speed. Best for push-to-talk, and in the iPhone keyboard on 8 GB iPhones."
        case .parakeet(ParakeetModelCatalog.fluidSpeechProID):
            return "For Swedish, Russian, Ukrainian and 13 other European languages Cohere doesn't cover. Like every Parakeet model, it works with the push-to-talk vocabulary booster."
        case .parakeet("parakeet-tdt-v3"):
            return "Kept for older setups and transcripts. Parakeet Ultra is the same model retrained, with fewer errors."
        case .parakeet("parakeet-ultra"):
            return "Multilingual Parakeet with a small memory footprint: the pick for European languages in the keyboard on 6 GB iPhones, and for iPhone recordings."
        case .parakeet("parakeet-redux"):
            return "The smallest Parakeet download (220 MB), for an iPhone short on storage. Slower and less accurate than Ultra."
        case .parakeet("parakeet-tdt-v2"):
            return "English only. The fastest model in the iPhone keyboard; the pick on 6 GB iPhones."
        case .whisper("large-v3-v20240930_turbo"):
            return "For languages neither Cohere nor Parakeet covers, like Hindi, Turkish or Hebrew. Too slow for push-to-talk, and can type \u{201C}Thank you.\u{201D} over silence."
        case .whisper(WhisperModelCatalog.theWhisperTurboID):
            return "Whisper retrained for long English recordings. Useful as a second opinion in Compare; Cohere 2B makes fewer errors and is faster."
        case .whisper("large-v3-v20240930_turbo_632MB"):
            return "Whisper's 99 languages in a 632 MB download, with the same accuracy as the full Turbo."
        case .whisper("small"):
            return "Older, smaller Whisper with about twice Cohere Nano's errors, and it types text over silence. Kept for compatibility."
        case .whisper("base.en"):
            return "Tiny English model for quick tests; about three times Cohere Nano's errors."
        case .whisper("tiny.en"):
            return "For testing only: the most errors of any model here."
        case .appleSpeech:
            return "No download. Afterword uses it while a model downloads and for long keyboard dictations. Fine for long, clean speech; about three times the errors of Cohere Nano in caf\u{E9} noise."
        default:
            return ""
        }
    }

    /// Helper models: not alternatives to each other, so they stay off the chart.
    public enum Helper: String, CaseIterable, Sendable {
        case noiseCleaner
        case speakerIdentification
        case vocabularyBooster
        case fastLocalCleanup
        case smartAutocorrect

        public var useWhen: String {
            switch self {
            case .noiseCleaner:
                return "Try it on noisy recordings with Parakeet, where it cuts errors. Leave it off with Cohere: 2B doesn't need it, and it makes Nano and Whisper slightly worse."
            case .speakerIdentification:
                return "Turn on for meetings, calls and interviews with two or more voices. Skip it for voice notes; it adds time."
            case .vocabularyBooster:
                return "Push-to-talk with Parakeet only: helps it hear the names in your dictionary. Cohere doesn't use it."
            case .fastLocalCleanup:
                return "Removes ums and self-corrections in a few milliseconds. Runs in chat, mail and notes; never in code editors, terminals or login fields."
            case .smartAutocorrect:
                return "Fixes typing mistakes using the words around them, on this iPhone. Never runs in password or login fields."
            }
        }
    }

    /// Short badge for a recommended model, e.g. "Recommended · fewest errors".
    public static func badge(for role: FrontierRole) -> String {
        switch role {
        case .fewestErrors: return "Recommended \u{B7} fewest errors"
        case .fastest: return "Recommended \u{B7} fastest"
        case .fewestErrorsAndFastest, .between: return "Recommended"
        }
    }

    /// One sentence explaining a verdict, for tooltips and row captions.
    public static func explanation(
        for verdict: ModelVerdict,
        job: ASRJob,
        deviceLabel: String?
    ) -> String {
        let instant = job.speedUnit.format(job.instantThreshold, long: true)
        switch verdict {
        case .frontier(.fewestErrors):
            return "Recommended: fewest errors. Nothing here is both faster and as accurate."
        case .frontier(.fastest):
            return "Recommended: fastest. Nothing here is both as fast and more accurate."
        case .frontier(.fewestErrorsAndFastest):
            return "Recommended: nothing here is faster or more accurate."
        case .frontier(.between):
            return "Recommended: nothing here is both faster and more accurate."
        case .beaten(let other, .fasterAndFewerErrors):
            return "\(other.shortName) is both faster and more accurate."
        case .beaten(let other, .fewerErrorsAsFast):
            return "\(other.shortName) makes fewer errors and is just as fast (speeds under \(instant) count as instant)."
        case .beaten(let other, .fasterAsAccurate):
            return "\(other.shortName) is faster with about the same errors."
        case .beaten(let other, .smallerSameResults):
            return "\(other.shortName) does as well with a smaller footprint."
        case .notMeasured:
            return deviceLabel.map { "Not measured on \($0) yet." } ?? "Not measured yet."
        case .ineligible(.unsupportedLanguage(let language)):
            return "Doesn't support \(language)."
        case .ineligible(.tunedForEnglish(let language)):
            return "Tuned for English; not recommended for \(language)."
        case .ineligible(.needsMoreMemory):
            return "Needs an iPhone with 8 GB of memory to run in the keyboard."
        case .ineligible(.notOffered):
            return job == .pushToTalk ? "Not offered for push-to-talk: too slow." : "Not offered here."
        }
    }

    /// Chart caption: what was measured, where, and how.
    public static func provenance(device: ModelBenchmarks.Device, job: ASRJob, benchmarks: ModelBenchmarks = .bundled) -> String {
        let method = device.job(job)?.method ?? ""
        return "Measured on \(device.label), \(device.os), \(device.date). Accuracy: \(benchmarks.accuracy.corpus). \(method)"
    }
}
