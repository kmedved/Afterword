import Accelerate
import Foundation

/// Repetition-loop recovery and silence gating for Cohere Transcribe windows, adapted from
/// BradleyFarquharson/cohere-metal (MIT, commit 6cd458c by Lachy Groom).
///
/// An autoregressive decoder can lock onto a phrase and repeat it until the token cap. When a window
/// hits the cap or its text repeats like that, the window is split at its quietest point near the
/// middle and each half is transcribed again, at most `maxRecoveryDepth` times and never into halves
/// shorter than `minRecoverySplitSamples`. Windows whose peak is below -60 dBFS skip the model.
public enum CohereLoopGuard {
    public static let sampleRate = 16_000
    /// -60 dBFS.
    public static let silencePeakThreshold: Float = 1e-3
    public static let minRecoverySplitSamples = 4 * 16_000
    public static let maxRecoveryDepth = 2

    public static func peakAmplitude(_ samples: ArraySlice<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var peak: Float = 0
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_maxmgv(base, 1, &peak, vDSP_Length(buffer.count))
        }
        return peak
    }

    public static func isSilent(_ samples: ArraySlice<Float>) -> Bool {
        peakAmplitude(samples) < silencePeakThreshold
    }

    /// True when the text repeats a 1–4 word phrase at least 5 times in a row, or when one 2–8 word
    /// n-gram occurs at least 4 times and covers at least half of the words.
    public static func hasLoop(_ text: String) -> Bool {
        let words = text.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
            .map(String.init)
        guard words.count >= 10 else { return false }
        for span in 1...4 where words.count >= span * 5 {
            var run = 1
            var i = span
            while i + span <= words.count {
                if words[i..<(i + span)] == words[(i - span)..<i] {
                    run += 1
                    if run >= 5 { return true }
                    i += span
                } else {
                    run = 1
                    i += 1
                }
            }
        }
        for span in 2...min(8, words.count / 3) {
            var counts: [String: Int] = [:]
            var maxCount = 0
            for i in 0...(words.count - span) {
                let key = words[i..<(i + span)].joined(separator: " ")
                let count = (counts[key] ?? 0) + 1
                counts[key] = count
                maxCount = max(maxCount, count)
            }
            if maxCount >= 4 && maxCount * span * 2 >= words.count { return true }
        }
        return false
    }

    /// Whether a decoded window should be split and transcribed again as two halves.
    public static func shouldSplit(text: String, capped: Bool, sampleCount: Int, depth: Int) -> Bool {
        guard depth < maxRecoveryDepth, sampleCount >= 2 * minRecoverySplitSamples else { return false }
        if capped { return true }
        return !text.isEmpty && hasLoop(text)
    }

    /// The absolute index (into `samples`' indices) of the lowest-energy `window` within the middle
    /// half of `samples`, searching at most 2 s either side of the midpoint.
    public static func quietSplitIndex(_ samples: ArraySlice<Float>, window: Int = 1_600) -> Int {
        let base = samples.startIndex
        let count = samples.count
        let mid = base + count / 2
        let halfSearch = min(count / 4, 2 * sampleRate)
        let start = max(base + count / 4, mid - halfSearch)
        let end = min(base + count - count / 4, mid + halfSearch)
        guard window > 0, end - start > window else { return mid }
        var best = Float.infinity
        var split = mid
        var i = start
        samples.withUnsafeBufferPointer { buffer in
            guard let pointer = buffer.baseAddress else { return }
            while i + window <= end {
                var energy: Float = 0
                vDSP_svesq(pointer.advanced(by: i - base), 1, &energy, vDSP_Length(window))
                if energy < best {
                    best = energy
                    split = i + window / 2
                }
                i += window
            }
        }
        return split
    }
}
