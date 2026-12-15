import Foundation

/// Where a model sits on the speed/accuracy frontier.
public enum FrontierRole: String, Sendable, Equatable {
    case fewestErrors
    case fastest
    /// The only model left: both the fastest and the most accurate.
    case fewestErrorsAndFastest
    /// On the frontier between the two ends.
    case between
}

/// Why a model can't be recommended for this job, language, or device at all.
public enum ModelIneligibility: Equatable, Sendable {
    /// The model doesn't transcribe the chosen language (language display name).
    case unsupportedLanguage(String)
    /// Fine-tuned for English; not recommended for another language (language display name).
    case tunedForEnglish(String)
    /// The keyboard can't hold it on this iPhone (Cohere Nano needs 8 GB).
    case needsMoreMemory
    /// This job doesn't offer it (Whisper is too slow for push-to-talk).
    case notOffered
}

/// How another model beats this one.
public enum BeatenReason: Equatable, Sendable {
    case fasterAndFewerErrors
    /// Fewer errors; both are equally fast (or both under the instant threshold).
    case fewerErrorsAsFast
    /// Faster; both make about as many errors.
    case fasterAsAccurate
    /// The same speed and errors, in a smaller download or footprint.
    case smallerSameResults
}

public enum ModelVerdict: Equatable, Sendable {
    case frontier(FrontierRole)
    case beaten(by: ASRModelRef, reason: BeatenReason)
    case notMeasured
    case ineligible(ModelIneligibility)

    public var isFrontier: Bool {
        if case .frontier = self { return true }
        return false
    }
}

/// One measured model for one job on one device.
public struct FrontierPoint: Equatable, Sendable {
    public let ref: ASRModelRef
    /// Errors per 100 words.
    public let wer: Double
    /// Lower is faster (ms, or seconds per hour of audio).
    public let speed: Double
    /// Breaks exact ties: download size or memory footprint in MB.
    public let tieBreakMB: Double

    public init(ref: ASRModelRef, wer: Double, speed: Double, tieBreakMB: Double) {
        self.ref = ref
        self.wer = wer
        self.speed = speed
        self.tieBreakMB = tieBreakMB
    }
}

/// Pure Pareto evaluation of speed vs errors, with tolerances so measurement noise and
/// differences nobody can feel don't decide what Afterword recommends.
public enum ParetoEvaluator {
    public struct Policy: Equatable, Sendable {
        /// Speeds at or under this count as equal ("instant").
        public var instantThreshold: Double
        /// Relative speed difference treated as noise.
        public var speedTolerance: Double
        /// Errors per 100 words treated as noise.
        public var werTolerance: Double

        public init(instantThreshold: Double, speedTolerance: Double = 0.05, werTolerance: Double = 0.1) {
            self.instantThreshold = instantThreshold
            self.speedTolerance = speedTolerance
            self.werTolerance = werTolerance
        }

        public init(job: ASRJob) {
            self.init(instantThreshold: job.instantThreshold)
        }

        /// No tolerances at all: the textbook frontier (used to report what the tolerant rule changed).
        public static let strict = Policy(instantThreshold: 0, speedTolerance: 0, werTolerance: 0)
    }

    private enum Order { case better, same, worse }

    private static func compareSpeed(_ a: Double, _ b: Double, _ policy: Policy) -> Order {
        let x = max(a, policy.instantThreshold), y = max(b, policy.instantThreshold)
        if x <= y * (1 + policy.speedTolerance) && y <= x * (1 + policy.speedTolerance) { return .same }
        return x < y ? .better : .worse
    }

    private static func compareWER(_ a: Double, _ b: Double, _ policy: Policy) -> Order {
        if abs(a - b) <= policy.werTolerance { return .same }
        return a < b ? .better : .worse
    }

    /// How `b` beats `a`, or nil when it doesn't.
    static func beats(_ b: FrontierPoint, _ a: FrontierPoint, policy: Policy) -> BeatenReason? {
        let speed = compareSpeed(b.speed, a.speed, policy)
        let wer = compareWER(b.wer, a.wer, policy)
        switch (speed, wer) {
        case (.better, .better): return .fasterAndFewerErrors
        case (.same, .better): return .fewerErrorsAsFast
        case (.better, .same): return .fasterAsAccurate
        // A tie on both axes goes to a clearly smaller model (more than 10% smaller); otherwise both stay.
        case (.same, .same): return b.tieBreakMB < a.tieBreakMB * 0.9 ? .smallerSameResults : nil
        default: return nil
        }
    }

    /// The frontier verdict for every point. Each beaten model names the frontier model that beats it
    /// (the most accurate one), falling back to any model that beats it.
    public static func evaluate(_ points: [FrontierPoint], policy: Policy) -> [ASRModelRef: ModelVerdict] {
        let beatenBy: [ASRModelRef: [(FrontierPoint, BeatenReason)]] = Dictionary(uniqueKeysWithValues: points.map { a in
            (a.ref, points.compactMap { b in b.ref == a.ref ? nil : beats(b, a, policy: policy).map { (b, $0) } })
        })
        let frontier = points.filter { beatenBy[$0.ref]?.isEmpty ?? true }
        let minWER = frontier.map(\.wer).min() ?? 0
        let minSpeed = frontier.map(\.speed).min() ?? 0
        var verdicts: [ASRModelRef: ModelVerdict] = [:]
        for point in points {
            if let beaters = beatenBy[point.ref], !beaters.isEmpty {
                let frontierBeaters = beaters.filter { pair in frontier.contains { $0.ref == pair.0.ref } }
                let pick = (frontierBeaters.isEmpty ? beaters : frontierBeaters).min { $0.0.wer < $1.0.wer }!
                verdicts[point.ref] = .beaten(by: pick.0.ref, reason: pick.1)
                continue
            }
            let role: FrontierRole
            if frontier.count == 1 {
                role = .fewestErrorsAndFastest
            } else if point.wer == minWER {
                role = .fewestErrors
            } else if point.speed == minSpeed {
                role = .fastest
            } else {
                role = .between
            }
            verdicts[point.ref] = .frontier(role)
        }
        return verdicts
    }
}

/// One row of a model list: the verdict plus the numbers behind it.
public struct ModelChoice: Equatable, Sendable, Identifiable {
    public let ref: ASRModelRef
    public let verdict: ModelVerdict
    public let wer: Double?
    public let speed: Double?
    /// Extra measured detail, e.g. the 30 s p95.
    public let detail: String?
    /// Shown without "Show all": recommended, built in, or something the user has, uses or picked.
    public let isVisibleByDefault: Bool

    public var id: String { ref.key }
}

/// A model list for one surface: what to show, what "Show all" adds, and the chart's provenance.
public struct ModelChoiceList: Equatable, Sendable {
    public let job: ASRJob
    public let device: ModelBenchmarks.Device?
    /// Visible rows in display order (all rows when "Show all" is on).
    public let visible: [ModelChoice]
    /// Every row, visible ones first.
    public let all: [ModelChoice]
    /// Accuracy was measured on English; the chosen language isn't English.
    public let accuracyIsEnglishOnly: Bool
    /// Models in `all` with no measurement for this job on `device`.
    public var notMeasured: [ModelChoice] { all.filter { $0.verdict == .notMeasured } }
    public var hiddenCount: Int { all.count - all.filter(\.isVisibleByDefault).count }
    public var recommended: [ModelChoice] { all.filter { $0.verdict.isFrontier } }
}

public enum ModelChoiceBuilder {
    /// Builds the list for `models` on a surface.
    /// - Parameters:
    ///   - pinned: models that always stay visible: the selected or in-use model, installed and
    ///     downloading models, anything the library's transcripts came from, and capability picks
    ///     such as the Parakeet model the vocabulary booster needs. Apple Speech is always pinned.
    ///   - ineligible: device or job rules (memory, not offered). Language is checked here from `locale`.
    ///   - locale: the chosen language (`nil` = automatic).
    public static func build(
        job: ASRJob,
        models: [ASRModelRef],
        benchmarks: ModelBenchmarks = .bundled,
        device: ModelBenchmarks.Device?,
        locale: Locale?,
        pinned: Set<ASRModelRef>,
        showAll: Bool,
        ineligible: (ASRModelRef) -> ModelIneligibility? = { _ in nil }
    ) -> ModelChoiceList {
        let measurement = device?.job(job)
        let languageCode = locale?.language.languageCode?.identifier.lowercased()
        let isEnglish = languageCode == nil || languageCode == "en"
        let languageName = locale.flatMap { Locale.current.localizedString(forLanguageCode: $0.language.languageCode?.identifier ?? "") }
            ?? languageCode ?? ""

        func reasonIneligible(_ ref: ASRModelRef) -> ModelIneligibility? {
            if let reason = ineligible(ref) { return reason }
            if !ref.supportsLocale(locale) { return .unsupportedLanguage(languageName) }
            if !isEnglish, ref == .whisper(WhisperModelCatalog.theWhisperTurboID) { return .tunedForEnglish(languageName) }
            return nil
        }

        var verdicts: [ASRModelRef: ModelVerdict] = [:]
        var points: [FrontierPoint] = []
        for ref in models {
            if let reason = reasonIneligible(ref) {
                verdicts[ref] = .ineligible(reason)
                continue
            }
            guard let device, let speed = measurement?.speed[ref.key],
                  let wer = benchmarks.wer(for: ref, job: job, on: device) else {
                verdicts[ref] = .notMeasured
                continue
            }
            points.append(FrontierPoint(ref: ref, wer: wer, speed: speed, tieBreakMB: measurement?.footprintMB?[ref.key] ?? ref.downloadMB))
        }
        verdicts.merge(ParetoEvaluator.evaluate(points, policy: .init(job: job))) { $1 }

        let pinnedAll = pinned.union([.appleSpeech])
        let choices = models.map { ref -> ModelChoice in
            let verdict = verdicts[ref] ?? .notMeasured
            let wer = device.flatMap { benchmarks.wer(for: ref, job: job, on: $0) }
            return ModelChoice(
                ref: ref,
                verdict: verdict,
                wer: wer,
                speed: measurement?.speed[ref.key],
                detail: measurement?.detail?[ref.key],
                isVisibleByDefault: verdict.isFrontier || pinnedAll.contains(ref)
            )
        }
        let ordered = choices.sorted { lhs, rhs in
            func rank(_ c: ModelChoice) -> Int {
                if c.verdict.isFrontier { return 0 }
                if c.ref == .appleSpeech { return 1 }
                if c.isVisibleByDefault { return 2 }
                return 3
            }
            let (l, r) = (rank(lhs), rank(rhs))
            if l != r { return l < r }
            switch (lhs.wer, rhs.wer) {
            case let (a?, b?) where a != b: return a < b
            case (.some, nil): return true
            case (nil, .some): return false
            default: return (models.firstIndex(of: lhs.ref) ?? 0) < (models.firstIndex(of: rhs.ref) ?? 0)
            }
        }
        return ModelChoiceList(
            job: job,
            device: device,
            visible: showAll ? ordered : ordered.filter(\.isVisibleByDefault),
            all: ordered,
            accuracyIsEnglishOnly: !isEnglish
        )
    }
}
