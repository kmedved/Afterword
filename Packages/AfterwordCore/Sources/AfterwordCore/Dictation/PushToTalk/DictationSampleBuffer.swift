import Foundation

// CONTRACT (v2.1 Mac push-to-talk). Owner: Core agent. Public API is frozen; bodies are stubs to implement.

/// In-memory 16 kHz mono Float32 accumulator for one dictation. Dictation audio is never written
/// to disk. Not thread-safe: callers guard it with their own lock.
public struct DictationSampleBuffer: Sendable {
    public static let sampleRate: Double = 16_000

    public let maxSamples: Int
    public private(set) var samples: [Float] = []
    /// Set once `maxSamples` is reached; later appends are dropped.
    public private(set) var didHitLimit = false

    public init(maxDuration: TimeInterval = MacDictationPreferences.maxUtteranceSeconds) {
        let requested = maxDuration * Self.sampleRate
        self.maxSamples = requested.isFinite ? max(0, Int(min(requested, Double(Int32.max)))) : 0
        samples.reserveCapacity(min(maxSamples, Int(Self.initialCapacitySeconds * Self.sampleRate)))
    }

    /// Capacity reserved up front; longer dictations grow the array.
    static let initialCapacitySeconds: Double = 30

    public var durationMs: Int {
        Int((Double(samples.count) / Self.sampleRate * 1_000).rounded())
    }

    /// Appends up to the limit.
    public mutating func append(_ chunk: UnsafeBufferPointer<Float>) {
        let room = maxSamples - samples.count
        let taken = min(room, chunk.count)
        if taken > 0 {
            samples.append(contentsOf: UnsafeBufferPointer(rebasing: chunk[0..<taken]))
        }
        if samples.count >= maxSamples {
            didHitLimit = true
        }
    }

    public mutating func append(contentsOf chunk: [Float]) {
        chunk.withUnsafeBufferPointer { append($0) }
    }

    public mutating func reset() {
        samples.removeAll(keepingCapacity: true)
        didHitLimit = false
    }

    /// `samples` with trailing silence added up to `minimumDuration` (speech models reject or
    /// mis-decode very short input).
    public func padded(toMinimumDuration minimumDuration: TimeInterval) -> [Float] {
        let required = minimumDuration * Self.sampleRate
        guard required.isFinite, required > Double(samples.count) else { return samples }
        let target = Int(min(required.rounded(.up), Double(Int32.max)))
        return samples + [Float](repeating: 0, count: target - samples.count)
    }

    /// Perceptual 0...1 level of a chunk: RMS in dBFS mapped linearly from -60 dB (0) to 0 dB (1).
    public static func level(of chunk: UnsafeBufferPointer<Float>) -> Float {
        guard !chunk.isEmpty else { return 0 }
        var sumOfSquares: Double = 0
        for sample in chunk {
            sumOfSquares += Double(sample) * Double(sample)
        }
        let rms = (sumOfSquares / Double(chunk.count)).squareRoot()
        guard rms.isFinite, rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        let level = (decibels + 60) / 60
        return Float(min(max(level, 0), 1))
    }
}
