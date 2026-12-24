import Accelerate
import Foundation

/// Cuts a recording of any length into the windows of at most 35 s Cohere transcribes, at pauses where it finds
/// them, and joins the words of every window.
public enum CohereChunker {
    static let sampleRate = CohereLoopGuard.sampleRate
    /// The Metal engine's longest window, and Cohere's own chunk length. Every window edge costs a few words, so
    /// 20 s windows dropped about 0.8 points more of AMI's long meetings than 35 s ones (CBT-112).
    static let maxWindow = 35 * sampleRate
    /// In speech without a pause, words ending in the window's last 2 s are decoded again in the next window.
    static let holdback = 2 * sampleRate
    /// A cut leaves at least this much for the next window.
    static let minRest = 4 * sampleRate

    /// `decode` gets one window and where it starts, and returns its words in recording time. Runs on the caller's
    /// actor and yields it between windows, so a store stays responsive during a long recording.
    public static func transcribe(
        _ samples: [Float],
        isolation: isolated (any Actor)? = #isolation,
        decode: (_ window: ArraySlice<Float>, _ offsetMs: Int) throws -> [TimedTextPiece]
    ) async throws -> [TimedTextPiece] {
        var words: [TimedTextPiece] = []
        var cursor = 0
        while cursor < samples.count {
            await Task.yield()
            try Task.checkCancellation()
            let offsetMs = cursor * 1_000 / sampleRate
            let end = min(samples.count, cursor + maxWindow)
            let cut = end == samples.count
                ? end
                : pause(in: samples, from: cursor + maxWindow / 2, to: end).flatMap { samples.count - $0 >= minRest ? $0 : nil }
            if let cut {
                words += try decode(samples[cursor..<cut], offsetMs)
                cursor = cut
                continue
            }

            // Continuous speech: cut the audio exactly where the last kept word ends, never inside a word.
            let decoded = try decode(samples[cursor..<end], offsetMs)
            let cutoffMs = offsetMs + (maxWindow - holdback) * 1_000 / sampleRate
            let kept = decoded.filter { $0.endMs <= cutoffMs }
            if let lastKept = kept.last {
                words += kept
                cursor = min(samples.count, max(cursor + sampleRate, lastKept.endMs * sampleRate / 1_000))
            } else if !decoded.isEmpty {
                // Every piece runs past the cutoff (one unaligned span, say): keep the text rather than drop the window.
                words += decoded
                cursor = end
            } else {
                cursor = end - holdback
            }
        }
        return words
    }

    /// The quietest point of the last pause (360 ms or longer) between two samples, or nil in continuous speech.
    static func pause(in samples: [Float], from start: Int, to end: Int) -> Int? {
        let frame = 480 // 30 ms
        let levels = samples.withUnsafeBufferPointer { buffer in
            stride(from: start, through: end - frame, by: frame).map { position -> Float in
                var rms: Float = 0
                vDSP_rmsqv(buffer.baseAddress! + position, 1, &rms, vDSP_Length(frame))
                return rms
            }
        }
        // Quiet is relative to this stretch: near its noise floor and well below its speech. A fixed level would
        // take all of a quiet recording for one long pause and cut it mid-word.
        let sorted = levels.sorted()
        let noiseFloor = sorted[sorted.count / 10]
        let speech = sorted[sorted.count * 9 / 10]
        let quiet = max(noiseFloor * 1.2, min(max(0.008, noiseFloor * 2.5), speech * 0.2))

        let runs = levels.indices.split { levels[$0] > quiet }
        guard let run = runs.last(where: { $0.count >= 12 }) else { return nil }
        // The quietest frame, and in digital silence the middle one.
        let middle = run.startIndex + run.count / 2
        let quietest = run.min { (levels[$0], abs($0 - middle)) < (levels[$1], abs($1 - middle)) }!
        return start + quietest * frame + frame / 2
    }
}
