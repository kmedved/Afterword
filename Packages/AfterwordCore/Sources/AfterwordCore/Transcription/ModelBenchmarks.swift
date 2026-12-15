import Foundation

/// One speech model a user can pick: an engine plus, for downloadable engines, a catalog variant
/// (`cohere/cohere-2.0`, `parakeet/fluid-speech-pro`, `whisperkit/small`, or `apple-speech`).
public struct ASRModelRef: Hashable, Codable, Sendable, CustomStringConvertible {
    public static let appleSpeechEngineID = "apple-speech"
    public static let appleSpeech = ASRModelRef(engine: appleSpeechEngineID, variant: nil)

    public let engine: String
    public let variant: String?

    public init(engine: String, variant: String?) {
        self.engine = engine
        self.variant = variant
    }

    public static func cohere(_ variant: String) -> ASRModelRef { ASRModelRef(engine: CohereModelCatalog.engineID, variant: variant) }
    public static func parakeet(_ variant: String) -> ASRModelRef { ASRModelRef(engine: ParakeetModelCatalog.engineID, variant: variant) }
    public static func whisper(_ variant: String) -> ASRModelRef { ASRModelRef(engine: WhisperModelCatalog.engineID, variant: variant) }

    /// Stable key used by the benchmark table: `engine/variant`, or the engine alone.
    public var key: String { variant.map { "\(engine)/\($0)" } ?? engine }
    public var description: String { key }

    public init?(key: String) {
        let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
        guard let engine = parts.first, !engine.isEmpty else { return nil }
        self.init(engine: engine, variant: parts.count > 1 ? parts[1] : nil)
    }

    /// Every model Afterword ships, in catalog order (Cohere, Parakeet, Whisper, then Apple Speech).
    public static var allShipped: [ASRModelRef] {
        CohereModelCatalog.presets.map { .cohere($0.id) }
            + ParakeetModelCatalog.presets.map { .parakeet($0.id) }
            + WhisperModelCatalog.presets.map { .whisper($0.id) }
            + [.appleSpeech]
    }

    public var displayName: String {
        guard let variant else { return engine == Self.appleSpeechEngineID ? "Apple Speech" : engine }
        switch engine {
        case CohereModelCatalog.engineID: return CohereModelCatalog.displayName(for: variant)
        case ParakeetModelCatalog.engineID: return ParakeetModelCatalog.displayName(for: variant)
        case WhisperModelCatalog.engineID: return WhisperModelCatalog.displayName(for: variant)
        default: return variant
        }
    }

    /// Short name for chart labels.
    public var shortName: String {
        guard let variant else { return displayName }
        switch engine {
        case CohereModelCatalog.engineID: return variant == CohereModelCatalog.cohere2BID ? "Cohere 2B" : "Cohere Nano"
        case ParakeetModelCatalog.engineID:
            return variant == ParakeetModelCatalog.fluidSpeechProID ? "Fluid Speech Pro" : "Parakeet \(ParakeetModelCatalog.shortName(for: variant))"
        case WhisperModelCatalog.engineID: return "Whisper \(WhisperModelCatalog.shortName(for: variant))"
        default: return variant
        }
    }

    /// Approximate download size in MB (0 for Apple Speech), parsed from the catalog's size label.
    public var downloadMB: Double {
        guard let variant else { return 0 }
        let label: String
        switch engine {
        case CohereModelCatalog.engineID: label = CohereModelCatalog.preset(for: variant)?.metalApproximateSize ?? ""
        case ParakeetModelCatalog.engineID: label = ParakeetModelCatalog.preset(for: variant)?.approximateSize ?? ""
        case WhisperModelCatalog.engineID: label = WhisperModelCatalog.preset(for: variant)?.approximateSize ?? ""
        default: label = ""
        }
        return Self.megabytes(fromSizeLabel: label) ?? 0
    }

    /// `"~2.1 GB"` → 2150, `"~460 MB"` → 460.
    static func megabytes(fromSizeLabel label: String) -> Double? {
        let cleaned = label.replacingOccurrences(of: "~", with: "").trimmingCharacters(in: .whitespaces)
        let parts = cleaned.split(separator: " ")
        guard parts.count == 2, let value = Double(parts[0]) else { return nil }
        switch parts[1].uppercased() {
        case "GB": return value * 1024
        case "MB": return value
        default: return nil
        }
    }

    /// Whether this model can transcribe `locale` (`nil` = automatic language, always true).
    public func supportsLocale(_ locale: Locale?) -> Bool {
        guard let variant else { return true }
        switch engine {
        case CohereModelCatalog.engineID: return CohereModelCatalog.supportsLocale(locale)
        case ParakeetModelCatalog.engineID: return ParakeetModelCatalog.supportsLocale(locale, for: variant)
        case WhisperModelCatalog.engineID: return WhisperModelCatalog.supportsLocale(locale, for: variant)
        default: return true
        }
    }
}

/// What a speed number measures: one job on one measured device.
public enum ASRJob: String, Codable, Sendable, CaseIterable {
    /// Mac recordings and imports: seconds of processing per hour of audio.
    case recordings
    /// Mac push-to-talk: key-up → paste in ms for an 8 s dictation.
    case pushToTalk
    /// iPhone keyboard: in-keyboard recognition time in ms.
    case keyboard

    /// Speeds at or under this are treated as equally instant when deciding the frontier:
    /// nobody notices 56 vs 71 ms after letting go of a key, or 12 vs 26 s per hour of audio.
    public var instantThreshold: Double {
        switch self {
        case .recordings: 60
        case .pushToTalk, .keyboard: 100
        }
    }

    public var speedUnit: ASRSpeedUnit {
        self == .recordings ? .secondsPerHour : .milliseconds
    }
}

public enum ASRSpeedUnit: String, Codable, Sendable {
    case milliseconds
    case secondsPerHour

    /// `"56 ms"`, `"1.2 s"`, `"12 s per hour"`, `"1.7 min per hour"`.
    public func format(_ value: Double, long: Bool = false) -> String {
        switch self {
        case .milliseconds:
            return value >= 1000 ? String(format: "%.1f s", value / 1000) : "\(Int(value.rounded())) ms"
        case .secondsPerHour:
            let suffix = long ? " per hour of audio" : " per hour"
            if value >= 60 { return String(format: "%.1f min", value / 60) + suffix }
            return "\(Int(value.rounded())) s" + suffix
        }
    }
}

/// Afterword's measured speech-model benchmarks: one accuracy table plus per-device speeds.
/// The data is generated from `scripts/asr-frontier/benchmarks.json` (see `ModelBenchmarks+Data.swift`);
/// nothing here is hand-tuned per model. A new run (another Mac, another corpus) updates that JSON
/// and regenerates the Swift file; the evaluator and the UI read only this type.
public struct ModelBenchmarks: Codable, Sendable, Equatable {
    public struct Accuracy: Codable, Sendable, Equatable {
        /// e.g. "545 English clips (66 min)".
        public let corpus: String
        public let measuredOn: String
        public let date: String
        public let commit: String
        /// Errors per 100 words over the whole corpus, keyed by `ASRModelRef.key`.
        public let wer: [String: Double]
        /// Silent clips (of `silenceClips`) where the model still produced text.
        public let textOnSilence: [String: Int]
        public let silenceClips: Int
    }

    public struct JobMeasurement: Codable, Sendable, Equatable {
        /// Axis text, e.g. "Time to text after an 8-second dictation".
        public let axisLabel: String
        /// How the numbers were taken (shown under the chart).
        public let method: String
        /// One number per measured model (lower is faster), keyed by `ASRModelRef.key`.
        public let speed: [String: Double]
        /// Optional slow-end detail, e.g. p95 for the longest clip, keyed like `speed`.
        public let detail: [String: String]?
        /// Accuracy measured on this device instead of the shared table (e.g. iPhone keyboard conversions).
        public let wer: [String: Double]?
        /// Memory or footprint in MB used to break exact ties (e.g. the keyboard's memory budget).
        public let footprintMB: [String: Double]?
        /// Models this job offers that are listed but not measured, with a reason.
        public let notes: [String: String]?
    }

    public struct Device: Codable, Sendable, Equatable {
        public let id: String
        /// Exactly the measured hardware, e.g. "MacBook Air (M4, 32 GB)".
        public let label: String
        /// `macOS` or `iOS`.
        public let platform: String
        public let os: String
        public let date: String
        public let commit: String
        public let conditions: String
        public let jobs: [String: JobMeasurement]

        public func job(_ job: ASRJob) -> JobMeasurement? { jobs[job.rawValue] }
    }

    public let schema: Int
    public let accuracy: Accuracy
    public let devices: [Device]

    public static let currentSchema = 1

    /// The bundled table (decoded once from the generated JSON).
    public static let bundled: ModelBenchmarks = {
        do {
            return try JSONDecoder().decode(ModelBenchmarks.self, from: Data(generatedJSON.utf8))
        } catch {
            preconditionFailure("ModelBenchmarks+Data.swift does not decode: \(error)")
        }
    }()

    /// The measured device whose numbers a surface on `platform` shows. There is one per platform
    /// today; the caption always names it, so a Mac other than the measured one never sees its own
    /// numbers implied.
    public func device(platform: String) -> Device? {
        devices.first { $0.platform == platform }
    }

    /// Errors per 100 words for `ref` in `job` on `device` (device-specific accuracy first).
    public func wer(for ref: ASRModelRef, job: ASRJob, on device: Device) -> Double? {
        device.job(job)?.wer?[ref.key] ?? accuracy.wer[ref.key]
    }
}
