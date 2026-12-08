import Foundation

// CONTRACT (v2.1 Mac push-to-talk). Owner: Core agent. Public API is frozen; bodies are stubs to implement.

/// Stage timestamps for one dictation, in seconds on one monotonic clock
/// (`ProcessInfo.systemUptime`). Unset stages are nil.
public struct DictationStageTimings: Codable, Equatable, Sendable {
    public var keyDown: TimeInterval?
    /// Hotkey release (or the toggle's stopping press): the start of the latency budget.
    public var keyUp: TimeInterval?
    /// Tail padding done, microphone stopped.
    public var captureEnd: TimeInterval?
    public var asrStart: TimeInterval?
    public var asrEnd: TimeInterval?
    public var formatEnd: TimeInterval?
    public var cleanupEnd: TimeInterval?
    public var insertEnd: TimeInterval?

    public init(
        keyDown: TimeInterval? = nil,
        keyUp: TimeInterval? = nil,
        captureEnd: TimeInterval? = nil,
        asrStart: TimeInterval? = nil,
        asrEnd: TimeInterval? = nil,
        formatEnd: TimeInterval? = nil,
        cleanupEnd: TimeInterval? = nil,
        insertEnd: TimeInterval? = nil
    ) {
        self.keyDown = keyDown
        self.keyUp = keyUp
        self.captureEnd = captureEnd
        self.asrStart = asrStart
        self.asrEnd = asrEnd
        self.formatEnd = formatEnd
        self.cleanupEnd = cleanupEnd
        self.insertEnd = insertEnd
    }

    /// keyUp → insertEnd in ms (the proof-gate number), nil if either is missing.
    public var releaseToInsertMs: Int? {
        Self.milliseconds(from: keyUp, to: insertEnd)
    }

    /// asrStart → asrEnd in ms.
    public var asrMs: Int? {
        Self.milliseconds(from: asrStart, to: asrEnd)
    }

    /// keyDown → keyUp in ms (how long the user spoke, including mutes).
    public var heldMs: Int? {
        Self.milliseconds(from: keyDown, to: keyUp)
    }

    /// keyUp → captureEnd in ms (the tail recorded after release).
    public var tailMs: Int? {
        Self.milliseconds(from: keyUp, to: captureEnd)
    }

    /// asrEnd → formatEnd in ms.
    public var formatMs: Int? {
        Self.milliseconds(from: asrEnd, to: formatEnd)
    }

    /// formatEnd → cleanupEnd in ms, nil without a cleanup stage.
    public var cleanupMs: Int? {
        Self.milliseconds(from: formatEnd, to: cleanupEnd)
    }

    /// (cleanupEnd, else formatEnd) → insertEnd in ms.
    public var insertMs: Int? {
        Self.milliseconds(from: cleanupEnd ?? formatEnd, to: insertEnd)
    }

    /// One-line breakdown for logs: "release→insert 182 ms (tail 200, asr 121, format 2, insert 18)".
    /// Unknown parts are left out ("release→insert ? ms" when the total is unknown); `cleanup`
    /// appears only when a cleanup stage ran.
    public var summary: String {
        let parts: [(String, Int?)] = [
            ("tail", tailMs),
            ("asr", asrMs),
            ("format", formatMs),
            ("cleanup", cleanupMs),
            ("insert", insertMs),
        ]
        let known = parts.compactMap { name, ms in ms.map { "\(name) \($0)" } }
        let total = releaseToInsertMs.map(String.init) ?? "?"
        let head = "release→insert \(total) ms"
        return known.isEmpty ? head : "\(head) (\(known.joined(separator: ", ")))"
    }

    /// `start` → `end` in whole ms (rounded), nil if either is missing, non-finite, or negative.
    private static func milliseconds(from start: TimeInterval?, to end: TimeInterval?) -> Int? {
        guard let start, let end else { return nil }
        let ms = ((end - start) * 1_000).rounded()
        guard ms.isFinite, ms >= 0, ms < Double(Int.max) else { return nil }
        return Int(ms)
    }
}

/// One finished dictation's latency, for the rolling proof-gate stats.
public struct DictationLatencySample: Codable, Equatable, Sendable {
    public var date: Date
    public var releaseToInsertMs: Int
    public var asrMs: Int
    public var audioDurationMs: Int
    public var engineID: String

    public init(date: Date, releaseToInsertMs: Int, asrMs: Int, audioDurationMs: Int, engineID: String) {
        self.date = date
        self.releaseToInsertMs = releaseToInsertMs
        self.asrMs = asrMs
        self.audioDurationMs = audioDurationMs
        self.engineID = engineID
    }
}

/// Rolling release-to-insert stats over the last `window` dictations (proof gate: p95 < 300 ms for
/// utterances up to 30 s).
public struct DictationLatencyStats: Codable, Equatable, Sendable {
    public static let window = 200
    public static let gateMs = 300
    public static let gateMaxUtteranceMs = 30_000
    /// Samples needed before `meetsProofGate` gives an answer.
    public static let minimumGateSamples = 20

    public private(set) var samples: [DictationLatencySample] = []

    public init(samples: [DictationLatencySample] = []) {
        self.samples = Array(samples.suffix(Self.window))
    }

    /// Appends, keeping only the newest `window`.
    public mutating func record(_ sample: DictationLatencySample) {
        samples.append(sample)
        if samples.count > Self.window {
            samples.removeFirst(samples.count - Self.window)
        }
    }

    /// Samples the proof gate counts: audio up to `gateMaxUtteranceMs`.
    public var gateEligibleCount: Int {
        samples.reduce(0) { $0 + ($1.audioDurationMs <= Self.gateMaxUtteranceMs ? 1 : 0) }
    }

    public var count: Int { samples.count }

    /// Nearest-rank percentile (0...100) of `releaseToInsertMs` over gate-eligible samples
    /// (audio ≤ `gateMaxUtteranceMs`), nil when there are none.
    public func percentile(_ p: Double) -> Int? {
        guard !p.isNaN else { return nil }
        let values = samples
            .filter { $0.audioDurationMs <= Self.gateMaxUtteranceMs }
            .map(\.releaseToInsertMs)
            .sorted()
        guard !values.isEmpty else { return nil }
        let fraction = min(max(p, 0), 100) / 100
        let rank = max(1, Int((fraction * Double(values.count)).rounded(.up)))
        return values[min(rank, values.count) - 1]
    }

    public var p50: Int? { percentile(50) }
    public var p95: Int? { percentile(95) }

    /// nil until `minimumGateSamples` eligible samples, then whether p95 < `gateMs`.
    public var meetsProofGate: Bool? {
        guard gateEligibleCount >= Self.minimumGateSamples, let p95 else { return nil }
        return p95 < Self.gateMs
    }
}
