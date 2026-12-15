import Accelerate
import Foundation

/// Compact acoustic description of a recording, computed from 8 kHz mono samples:
/// - a 32-bit energy-band fingerprint every 50 ms (sign of the band-energy difference, differenced over time, as in
///   Haitsma–Kalker), robust to re-encoding, gain changes and bitrate changes;
/// - a loudness envelope every 50 ms (dBFS), used to find the alignment between two recordings and to detect
///   silence.
///
/// Features never contain audio or text, so they can be cached and kept in private plan files.
public struct AudioFeatures: Codable, Sendable, Equatable {
    public static let sampleRate: Double = 8_000
    public static let hopSamples = 400          // 50 ms
    public static let windowSamples = 1_024     // 128 ms
    public static let bandCount = 33            // 32 bits
    public static let silentFrameDB: Float = -55
    public static let hopSeconds = Double(hopSamples) / sampleRate

    /// UInt32 little-endian, one per hop.
    public let fingerprintData: Data
    /// Int16 little-endian dBFS × 100, one per hop.
    public let energyData: Data

    public init(fingerprints: [UInt32], energiesDB: [Float]) {
        var fp = Data(capacity: fingerprints.count * 4)
        for value in fingerprints { withUnsafeBytes(of: value.littleEndian) { fp.append(contentsOf: $0) } }
        var en = Data(capacity: energiesDB.count * 2)
        for value in energiesDB {
            let clamped = Int16(max(-32_000, min(32_000, (value * 100).rounded())))
            withUnsafeBytes(of: clamped.littleEndian) { en.append(contentsOf: $0) }
        }
        self.fingerprintData = fp
        self.energyData = en
    }

    public var frameCount: Int { min(fingerprintData.count / 4, energyData.count / 2) }

    public var fingerprints: [UInt32] {
        fingerprintData.withUnsafeBytes { raw in
            (0..<(raw.count / 4)).map { UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
        }
    }

    public var energiesDB: [Float] {
        energyData.withUnsafeBytes { raw in
            (0..<(raw.count / 2)).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 100 }
        }
    }

    public var durationSeconds: Double { Double(frameCount) * Self.hopSeconds }

    /// Fraction of 50 ms frames below -55 dBFS.
    public var silentFrameRatio: Double {
        let energies = energiesDB
        guard !energies.isEmpty else { return 1 }
        return Double(energies.filter { $0 < Self.silentFrameDB }.count) / Double(energies.count)
    }

    /// The recording's own activity floor: 6 dB above its 20th-percentile loudness (its noise floor), never below
    /// -75 dBFS. Relative, so quiet but real recordings (a far-away phone, low gain) still count as sound.
    public var activityFloorDB: Float {
        Self.activityFloor(energiesDB.sorted())
    }

    static func activityFloor(_ sorted: [Float]) -> Float {
        guard !sorted.isEmpty else { return 0 }
        return max(-75, sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.2))] + 6)
    }

    /// Silence or near-silence: fewer than 2 % of frames ever reach -60 dBFS (digital silence, an idle or muted
    /// microphone). Such recordings are never merged acoustically or by decoded payload, because two different silent
    /// captures can decode (and even encode) to identical data. Calibrated on the owner's archive: quiet far-mic
    /// meetings (median -67 dBFS, speech peaks above -60) and loud continuous ones (median -31 dBFS, 10 dB of
    /// dynamics) both count as sound.
    public var isNearSilent: Bool {
        let energies = energiesDB
        guard !energies.isEmpty else { return true }
        let audible = energies.filter { $0 > -60 }.count
        return Double(audible) / Double(energies.count) < 0.02
    }
}

/// Streams 8 kHz mono samples into `AudioFeatures`.
public final class AudioFeatureExtractor {
    private let window: [Float]
    private let bandEdges: [Int]
    private let fftSetup: FFTSetup
    private let log2n: vDSP_Length
    private var pending: [Float] = []
    private var previousBands: [Float]?
    private var fingerprints: [UInt32] = []
    private var energies: [Float] = []
    // Scratch buffers reused for every frame (hours of audio means millions of frames).
    private var frame = [Float](repeating: 0, count: AudioFeatures.windowSamples)
    private var real = [Float](repeating: 0, count: AudioFeatures.windowSamples / 2)
    private var imag = [Float](repeating: 0, count: AudioFeatures.windowSamples / 2)
    private var magnitudes = [Float](repeating: 0, count: AudioFeatures.windowSamples / 2)
    private var bands = [Float](repeating: 0, count: AudioFeatures.bandCount)

    public init() {
        let n = AudioFeatures.windowSamples
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: n, isHalfWindow: false)
        log2n = vDSP_Length(log2(Double(n)))
        fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        // 33 log-spaced band edges from 300 Hz to 3 kHz (speech band), as FFT bin indices.
        let binHz = AudioFeatures.sampleRate / Double(n)
        var edges: [Int] = []
        for k in 0...AudioFeatures.bandCount {
            let hz = 300 * pow(3_000.0 / 300.0, Double(k) / Double(AudioFeatures.bandCount))
            edges.append(Int((hz / binHz).rounded()))
        }
        for k in 1..<edges.count where edges[k] <= edges[k - 1] { edges[k] = edges[k - 1] + 1 }
        bandEdges = edges
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    public func append(_ samples: UnsafeBufferPointer<Float>) {
        pending.append(contentsOf: samples)
        let n = AudioFeatures.windowSamples
        let hop = AudioFeatures.hopSamples
        var start = 0
        while pending.count - start >= n {
            processFrame(pending, start: start)
            start += hop
        }
        if start > 0 { pending.removeFirst(start) }
    }

    public func append(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { append($0) }
    }

    public func finish() -> AudioFeatures {
        // Flush a final partial window (zero-padded) so short clips still produce frames.
        if !pending.isEmpty {
            let missing = AudioFeatures.windowSamples - pending.count
            if missing > 0 { pending.append(contentsOf: [Float](repeating: 0, count: missing)) }
            processFrame(pending, start: 0)
            pending.removeAll()
        }
        return AudioFeatures(fingerprints: fingerprints, energiesDB: energies)
    }

    private func processFrame(_ buffer: [Float], start: Int) {
        let n = AudioFeatures.windowSamples
        buffer.withUnsafeBufferPointer { src in
            frame.withUnsafeMutableBufferPointer { dst in
                vDSP_vmul(src.baseAddress! + start, 1, window, 1, dst.baseAddress!, 1, vDSP_Length(n))
            }
        }
        // Loudness of the hop (unwindowed RMS of the frame's leading hop).
        var meanSquare: Float = 0
        buffer.withUnsafeBufferPointer { src in
            vDSP_measqv(src.baseAddress! + start, 1, &meanSquare, vDSP_Length(AudioFeatures.hopSamples))
        }
        energies.append(10 * log10(max(meanSquare, 1e-12)))

        let setup = fftSetup, log2n = self.log2n
        real.withUnsafeMutableBufferPointer { realPtr in
            imag.withUnsafeMutableBufferPointer { imagPtr in
                magnitudes.withUnsafeMutableBufferPointer { magPtr in
                    var split = DSPSplitComplex(realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                    frame.withUnsafeBufferPointer { framePtr in
                        framePtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, magPtr.baseAddress!, 1, vDSP_Length(n / 2))
                }
            }
        }
        for b in 0..<AudioFeatures.bandCount {
            let lo = min(bandEdges[b], n / 2 - 1)
            let hi = min(max(bandEdges[b + 1], lo + 1), n / 2)
            var sum: Float = 0
            magnitudes.withUnsafeBufferPointer { vDSP_sve($0.baseAddress! + lo, 1, &sum, vDSP_Length(hi - lo)) }
            bands[b] = log10(sum + 1e-9)
        }
        var bits: UInt32 = 0
        if let previous = previousBands {
            for m in 0..<(AudioFeatures.bandCount - 1) {
                let current = bands[m] - bands[m + 1]
                let before = previous[m] - previous[m + 1]
                if current - before > 0 { bits |= (1 << UInt32(m)) }
            }
        }
        previousBands = bands
        fingerprints.append(bits)
    }
}

/// How two recordings line up acoustically at their best alignment.
public struct AcousticComparison: Codable, Sendable, Equatable {
    /// Offset of `b`'s first frame inside `a`, in seconds (negative when `b` starts first).
    public let offsetSeconds: Double
    /// 1 − bit error rate of the fingerprints over overlapping non-silent frames (≈0.5 for unrelated audio).
    public let similarity: Double
    /// Correlation of the loudness envelopes over the overlap (−1…1).
    public let envelopeCorrelation: Double
    public let overlapSeconds: Double
    /// Overlap as a fraction of each recording's duration.
    public let coverageA: Double
    public let coverageB: Double
    public let comparedFrames: Int

    /// Same audio (possibly re-encoded or re-wrapped).
    public var isSameAudio: Bool {
        similarity >= AcousticMatcher.sameAudioSimilarity
            && envelopeCorrelation >= AcousticMatcher.sameAudioEnvelope
            && comparedFrames >= AcousticMatcher.minimumComparedFrames
    }

    /// The same event heard by a different microphone (correlated loudness, weaker spectral agreement).
    public var isSameEvent: Bool {
        isSameEvent(clockAligned: false)
    }

    /// `clockAligned`: the match was searched only within ±2 min of where the two recordings' own clocks put it.
    /// There, spectral agreement alone is enough evidence (unrelated audio scores ≈0.50; on the owner's archive a
    /// Watch and a phone in the same meeting scored 0.61–0.65 exactly at the clock offset, even when the Watch's
    /// loudness envelope didn't correlate).
    public func isSameEvent(clockAligned: Bool) -> Bool {
        guard comparedFrames >= AcousticMatcher.minimumComparedFrames else { return false }
        if isSameAudio { return true }
        if envelopeCorrelation >= AcousticMatcher.sameEventEnvelope && similarity >= AcousticMatcher.sameEventSimilarity {
            return true
        }
        return clockAligned && similarity >= AcousticMatcher.clockAlignedEventSimilarity
    }
}

public enum AcousticMatcher {
    // Calibrated on synthetic fixtures (ImportFingerprintTests): re-encodes and trims score ≈0.80 / env ≈1.0, a
    // second microphone on the same scene ≈0.61 / env ≈0.8, unrelated audio ≈0.52 / env ≈0.
    public static let sameAudioSimilarity = 0.72
    public static let sameAudioEnvelope = 0.9
    public static let sameEventSimilarity = 0.55
    public static let sameEventEnvelope = 0.6
    public static let clockAlignedEventSimilarity = 0.58
    /// 15 s of non-silent overlap.
    public static let minimumComparedFrames = 300

    /// Finds the best alignment of `b` against `a`. `maxOffsetSeconds` bounds the search (nil = any overlap of at
    /// least `minimumOverlapSeconds`). Returns nil when either side is near-silent or the overlap is too short.
    /// `centerOffsetSeconds` is where `b` is expected to start inside `a` (e.g. from the two recordings' start
    /// times); with `maxOffsetSeconds` the search stays within that window around it.
    public static func compare(
        _ a: AudioFeatures,
        _ b: AudioFeatures,
        maxOffsetSeconds: Double? = nil,
        centerOffsetSeconds: Double = 0,
        minimumOverlapSeconds: Double = 20
    ) -> AcousticComparison? {
        guard !a.isNearSilent, !b.isNearSilent else { return nil }
        let ea = a.energiesDB, eb = b.energiesDB
        let fa = a.fingerprints, fb = b.fingerprints
        let na = min(ea.count, fa.count), nb = min(eb.count, fb.count)
        let minOverlap = max(1, Int(minimumOverlapSeconds / AudioFeatures.hopSeconds))
        guard na >= minOverlap, nb >= minOverlap else { return nil }

        // Coarse alignment on 200 ms loudness envelopes (4 hops), via FFT cross-correlation.
        let factor = 4
        let ca = coarse(ea, factor: factor), cb = coarse(eb, factor: factor)
        let coarseHop = AudioFeatures.hopSeconds * Double(factor)
        let candidates = bestLags(ca, cb, minOverlap: max(1, minOverlap / factor),
                                  maxLag: maxOffsetSeconds.map { Int($0 / coarseHop) + 1 },
                                  center: Int((centerOffsetSeconds / coarseHop).rounded()),
                                  top: 5)
        let floorA = AudioFeatures.activityFloor(ea.sorted()), floorB = AudioFeatures.activityFloor(eb.sorted())
        var best: AcousticComparison?
        for coarseLag in candidates {
            for fine in (coarseLag * factor - factor)...(coarseLag * factor + factor) {
                if let maxOffsetSeconds,
                   abs(Double(fine) * AudioFeatures.hopSeconds - centerOffsetSeconds) > maxOffsetSeconds + 1 { continue }
                guard let result = evaluate(fa: fa, fb: fb, ea: ea, eb: eb, floorA: floorA, floorB: floorB,
                                            lag: fine, minOverlap: minOverlap) else { continue }
                if best == nil || result.similarity > best!.similarity { best = result }
            }
        }
        return best
    }

    static func coarse(_ values: [Float], factor: Int) -> [Float] {
        stride(from: 0, to: values.count, by: factor).map { start in
            let slice = values[start..<min(values.count, start + factor)]
            return slice.reduce(0, +) / Float(slice.count)
        }
    }

    static func evaluate(
        fa: [UInt32], fb: [UInt32], ea: [Float], eb: [Float], floorA: Float, floorB: Float, lag: Int, minOverlap: Int
    ) -> AcousticComparison? {
        let na = min(fa.count, ea.count), nb = min(fb.count, eb.count)
        let start = max(0, lag), end = min(na, nb + lag)
        guard end - start >= minOverlap else { return nil }
        var errors = 0
        var compared = 0
        var xs: [Float] = []
        var ys: [Float] = []
        xs.reserveCapacity(end - start)
        ys.reserveCapacity(end - start)
        for i in start..<end {
            let j = i - lag
            xs.append(max(ea[i], -80))
            ys.append(max(eb[j], -80))
            guard ea[i] >= floorA, eb[j] >= floorB else { continue }
            errors += (fa[i] ^ fb[j]).nonzeroBitCount
            compared += 1
        }
        let similarity = compared == 0 ? 0 : 1 - Double(errors) / Double(compared * (AudioFeatures.bandCount - 1))
        let overlap = Double(end - start) * AudioFeatures.hopSeconds
        return AcousticComparison(
            offsetSeconds: Double(lag) * AudioFeatures.hopSeconds,
            similarity: similarity,
            envelopeCorrelation: pearson(xs, ys),
            overlapSeconds: overlap,
            coverageA: overlap / max(Double(na) * AudioFeatures.hopSeconds, 0.001),
            coverageB: overlap / max(Double(nb) * AudioFeatures.hopSeconds, 0.001),
            comparedFrames: compared
        )
    }

    static func pearson(_ x: [Float], _ y: [Float]) -> Double {
        guard x.count == y.count, x.count > 1 else { return 0 }
        let n = Float(x.count)
        let mx = vDSP.mean(x), my = vDSP.mean(y)
        let dx = vDSP.add(-mx, x), dy = vDSP.add(-my, y)
        let num = vDSP.dot(dx, dy)
        let den = (vDSP.sumOfSquares(dx) * vDSP.sumOfSquares(dy)).squareRoot()
        guard den > 0, n > 0 else { return 0 }
        return Double(num / den)
    }

    /// Lags (offset of `b` inside `a`, in frames) with the highest normalized envelope correlation.
    static func bestLags(_ a: [Float], _ b: [Float], minOverlap: Int, maxLag: Int?, center: Int = 0, top: Int) -> [Int] {
        let za = zNormalized(a), zb = zNormalized(b)
        let corr = crossCorrelate(za, zb)
        var scored: [(lag: Int, score: Float)] = []
        let minLag = -(zb.count - minOverlap), maxLagAllowed = za.count - minOverlap
        guard minLag <= maxLagAllowed else { return [] }
        for lag in minLag...maxLagAllowed {
            if let maxLag, abs(lag - center) > maxLag { continue }
            let overlap = min(za.count, zb.count + lag) - max(0, lag)
            guard overlap >= minOverlap else { continue }
            scored.append((lag, corr(lag) / Float(overlap)))
        }
        scored.sort { $0.score > $1.score }
        var chosen: [Int] = []
        for candidate in scored where chosen.count < top {
            if chosen.allSatisfy({ abs($0 - candidate.lag) > 2 }) { chosen.append(candidate.lag) }
        }
        return chosen
    }

    static func zNormalized(_ x: [Float]) -> [Float] {
        let clamped = x.map { max($0, -80) }
        let mean = vDSP.mean(clamped)
        let centered = vDSP.add(-mean, clamped)
        let sd = (vDSP.sumOfSquares(centered) / Float(max(1, centered.count))).squareRoot()
        return sd > 0 ? vDSP.divide(centered, sd) : centered
    }

    /// Returns r(lag) = Σ a[j + lag]·b[j] computed with one FFT pair.
    static func crossCorrelate(_ a: [Float], _ b: [Float]) -> (Int) -> Float {
        let total = a.count + b.count
        var log2n = 1
        while (1 << log2n) < total { log2n += 1 }
        let n = 1 << log2n
        guard let setup = vDSP_create_fftsetup(vDSP_Length(log2n), FFTRadix(kFFTRadix2)) else { return { _ in 0 } }
        defer { vDSP_destroy_fftsetup(setup) }

        var ar = [Float](repeating: 0, count: n), ai = [Float](repeating: 0, count: n)
        var br = [Float](repeating: 0, count: n), bi = [Float](repeating: 0, count: n)
        for (i, v) in a.enumerated() { ar[i] = v }
        for (i, v) in b.enumerated() { br[i] = v }
        var cr = [Float](repeating: 0, count: n), ci = [Float](repeating: 0, count: n)
        ar.withUnsafeMutableBufferPointer { arp in ai.withUnsafeMutableBufferPointer { aip in
        br.withUnsafeMutableBufferPointer { brp in bi.withUnsafeMutableBufferPointer { bip in
        cr.withUnsafeMutableBufferPointer { crp in ci.withUnsafeMutableBufferPointer { cip in
            var sa = DSPSplitComplex(realp: arp.baseAddress!, imagp: aip.baseAddress!)
            var sb = DSPSplitComplex(realp: brp.baseAddress!, imagp: bip.baseAddress!)
            var sc = DSPSplitComplex(realp: crp.baseAddress!, imagp: cip.baseAddress!)
            vDSP_fft_zip(setup, &sa, 1, vDSP_Length(log2n), FFTDirection(FFT_FORWARD))
            vDSP_fft_zip(setup, &sb, 1, vDSP_Length(log2n), FFTDirection(FFT_FORWARD))
            // C = A · conj(B)
            vDSP_zvmul(&sb, 1, &sa, 1, &sc, 1, vDSP_Length(n), -1)
            vDSP_fft_zip(setup, &sc, 1, vDSP_Length(log2n), FFTDirection(FFT_INVERSE))
        }}}}}}
        let scale = 1 / Float(n)
        let result = cr.map { $0 * scale }
        return { lag in
            let index = lag >= 0 ? lag : n + lag
            guard index >= 0, index < n else { return 0 }
            return result[index]
        }
    }
}
