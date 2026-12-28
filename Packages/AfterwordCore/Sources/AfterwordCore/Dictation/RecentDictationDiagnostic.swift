#if !AFTERWORD_DISTRIBUTION
import Foundation

/// Pipeline measurements only. The keyboard's host app name is unavailable on iOS.
public struct RecentDictationDiagnostic: Codable, Equatable, Identifiable, Sendable {
    public enum Winner: String, Codable, Sendable {
        case hubStream = "hub-2b-stream"
        case hub = "hub-2b"
        case nano = "local-nano"
        case cohere2B = "local-2b"
        case parakeet = "local-parakeet"
        case apple

        public init?(engine: String, model: String? = nil, streamed: Bool = false) {
            switch engine {
            case HubTranscriptionClient.hubCohere2BEngineID: self = streamed ? .hubStream : .hub
            case CohereModelCatalog.engineID: self = model == CohereModelCatalog.cohereNanoID ? .nano : .cohere2B
            case "cohere-nano", WarmSessionEngine.cohereNano.rawValue: self = .nano
            case ParakeetModelCatalog.engineID: self = .parakeet
            case "apple-speech", WarmSessionEngine.appleSpeech.rawValue: self = .apple
            default:
                guard ParakeetModelCatalog.presets.contains(where: { $0.id == engine }) else { return nil }
                self = .parakeet
            }
        }
    }

    public struct Cleanup: Codable, Equatable, Sendable {
        public enum Status: String, Codable, Sendable {
            case applied
            case guardRejected = "guard_rejected"
            case shortClean = "short_clean"
            case billing = "http_402"
            case localFallback = "local_fallback"
            case skipped, failed, timedOut, unavailable

            init(outcome: DictationCleanupOutcome?, reason: String?, httpStatus: Int?, localFallback: Bool) {
                if localFallback { self = .localFallback; return }
                if outcome == .applied { self = .applied; return }
                if httpStatus == 402 || reason == "http_402" { self = .billing; return }
                switch reason {
                case "short_clean":
                    self = .shortClean
                case "rejected", "preamble_or_refusal", "empty_tokens", "expanded", "profanity_masked",
                     "profanity_softened", "profanity_dropped", "not_said", "clause_dropped", "negation_dropped",
                     "negation_added", "number_dropped", "flag_dropped", "flag_added", "path_changed", "url_changed",
                     "over_trimmed", "spelling_changed", "name_dropped", "wording_softened", "prompt_leak", "refusal",
                     "instruction_echo", "code_span_changed", "number_changed":
                    self = .guardRejected
                default:
                    self = Status(rawValue: outcome?.rawValue ?? "") ?? .skipped
                }
            }
        }

        public var provider: String?
        public var model: String?
        public var status: Status
        public var milliseconds: Int
        /// Why no cloud model cleaned it up, when one was asked for.
        public var cloudFailure: CloudFailure?

        public init(
            provider: String? = nil, model: String? = nil, outcome: DictationCleanupOutcome? = nil,
            reason: String? = nil, httpStatus: Int? = nil, milliseconds: Int = 0, localFallback: Bool = false,
            cloudFailure: CloudFailure? = nil
        ) {
            self.provider = provider
            self.model = model
            self.status = Status(outcome: outcome, reason: reason, httpStatus: httpStatus, localFallback: localFallback)
            self.milliseconds = milliseconds
            self.cloudFailure = cloudFailure
        }
    }

    public struct Context: Codable, Equatable, Sendable {
        public var surrounding: Bool
        public var recent: Bool
        public var symbols: Bool
        public var hubT3: Bool

        public init(surrounding: Bool = false, recent: Bool = false, symbols: Bool = false, hubT3: Bool = false) {
            self.surrounding = surrounding
            self.recent = recent
            self.symbols = symbols
            self.hubT3 = hubT3
        }

        public init(_ request: DictationCleanupRequest, includesSurroundingContext: Bool) {
            self.init(
                surrounding: includesSurroundingContext && [request.textBefore, request.textAfter].contains {
                    $0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                },
                recent: !request.recentDictations.isEmpty,
                symbols: !request.projectSymbols.isEmpty,
                hubT3: request.activeWorkContext?.isEmpty == false
            )
        }
    }

    public var id = UUID()
    public var timestamp: Date
    public var appName: String?
    public var winner: Winner
    public var audioSeconds: Double
    public var stopTailBytes: Int?
    public var asrMs: Int
    public var cleanup: Cleanup
    public var stopToInsertMs: Int?
    public var context: Context

    public init(
        timestamp: Date = Date(), appName: String? = nil, winner: Winner, audioSeconds: Double,
        stopTailBytes: Int? = nil, asrMs: Int, cleanup: Cleanup = Cleanup(),
        stopToInsertMs: Int? = nil, context: Context = Context()
    ) {
        self.timestamp = timestamp
        self.appName = appName
        self.winner = winner
        self.audioSeconds = audioSeconds
        self.stopTailBytes = stopTailBytes
        self.asrMs = asrMs
        self.cleanup = cleanup
        self.stopToInsertMs = stopToInsertMs
        self.context = context
    }

    /// The warm-session Stop timestamp and insertion happen in different processes.
    public mutating func didInsert(at now: Date = Date()) {
        stopToInsertMs = max(0, Int((now.timeIntervalSince(timestamp) * 1_000).rounded()))
    }
}

/// The Mac app and the iOS keyboard each own writes on their device. iPhone Settings reads the
/// keyboard's App Group defaults. Keeping the list bounded makes the whole update a single write.
@MainActor
public enum RecentDictationDiagnostics {
    private static let key = "dictation.recentPipelineDiagnosticsV1"
    public static let capacity = 15

    public static func entries(in defaults: UserDefaults?) -> [RecentDictationDiagnostic] {
        guard let data = defaults?.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([RecentDictationDiagnostic].self, from: data)) ?? []
    }

    public static func record(_ entry: RecentDictationDiagnostic, in defaults: UserDefaults?) {
        let newest = [entry] + Array(entries(in: defaults).prefix(capacity - 1))
        if let data = try? JSONEncoder().encode(newest) {
            defaults?.set(data, forKey: key)
        }
    }
}
#endif
