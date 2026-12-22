#if os(iOS) || os(macOS)
import Accelerate
import AVFoundation
import Foundation

/// Cohere Nano's audio side (adapted from anomalyco/hex's `CohereNanoFrontend`, MIT): reads a
/// recording as 16 kHz mono, gates silence, splits long audio at quiet points into 35 s windows,
/// and computes the log-mel features `CohereAsrFeatureExtractor` does, with Accelerate. No network
/// code and no Core ML compilation, so the keyboard extension runs it too. A recording streams
/// from its file one window at a time (`AudioReader`, `forEachChunk`), never read whole. Compiled
/// on macOS too so `swift test` covers it; only iOS runs it.
enum CohereNanoFrontend {
    static let sampleRate: Double = 16_000
    static let nFFT = 512
    static let winLength = 400
    static let hopLength = 160
    static let nFreqs = 257
    static let nMels = 128
    static let maxMelFrames = 3504
    static let preEmphasis: Float = 0.97
    static let logGuard: Float = pow(2.0, -24.0)
    static let normEps: Float = 1e-5

    /// 35.0 s at 16 kHz (3,500 mel frames, inside the encoder's 3,504).
    static let maxChunkSamples = 560_000
    /// A recording longer than one window splits at its quietest 100 ms in [28 s, 34.5 s].
    static let splitSearchStart = 448_000
    static let splitSearchEnd = 552_000
    static let splitWindowSamples = 1_600
    static let splitStrideSamples = 400
    /// RMS below this (−80 dBFS) is silence.
    static let silenceRMSThreshold: Float = 1e-4

    private static let hannWindow: [Float] = {
        var win = [Float](repeating: 0, count: nFFT)
        let offset = (nFFT - winLength) / 2
        for i in 0..<winLength {
            win[offset + i] = 0.5 * (1.0 - cos(2.0 * Float.pi * Float(i) / Float(winLength - 1)))
        }
        return win
    }()

    /// Reads a recording `AVAudioFile` can open as 16 kHz mono `Float` samples, a block (at most
    /// about 16,000 samples at 16 kHz or above) at a time, so a long recording is never held whole.
    final class AudioReader {
        private static let inputChunkFrames: AVAudioFrameCount = 16_384

        private let file: AVAudioFile
        private let totalSourceFrames: AVAudioFramePosition
        private let inputBuffer: AVAudioPCMBuffer
        /// Nil when the file is already 16 kHz mono `Float32`: its blocks are read as they are.
        private let converter: AVAudioConverter?
        private let outputBuffer: AVAudioPCMBuffer?
        private var reachedEOF = false
        private var finished = false

        init(url: URL) throws {
            file = try AVAudioFile(forReading: url)
            totalSourceFrames = file.length
            let sourceFormat = file.processingFormat
            guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: Self.inputChunkFrames) else {
                throw CohereNanoRunnerError.invalidAudio
            }
            self.inputBuffer = inputBuffer
            if sourceFormat.sampleRate == sampleRate,
               sourceFormat.channelCount == 1,
               sourceFormat.commonFormat == .pcmFormatFloat32,
               !sourceFormat.isInterleaved {
                converter = nil
                outputBuffer = nil
            } else {
                let ratio = sampleRate / max(sourceFormat.sampleRate, 1)
                let outputChunkFrames = max(AVAudioFrameCount(4096), AVAudioFrameCount(ceil(Double(Self.inputChunkFrames) * ratio)) + 64)
                guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
                      let converter = AVAudioConverter(from: sourceFormat, to: targetFormat),
                      let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputChunkFrames) else {
                    throw CohereNanoRunnerError.invalidAudio
                }
                self.converter = converter
                self.outputBuffer = outputBuffer
            }
            finished = totalSourceFrames <= 0
        }

        /// Appends the next block of samples to `samples` and returns how many; 0 at the end.
        func readBlock(into samples: inout [Float]) throws -> Int {
            while !finished {
                let produced = try converter == nil ? readDirect(into: &samples) : readConverted(into: &samples)
                if produced > 0 { return produced }
            }
            return 0
        }

        private func readDirect(into samples: inout [Float]) throws -> Int {
            let remaining = totalSourceFrames - file.framePosition
            guard remaining > 0 else {
                finished = true
                return 0
            }
            inputBuffer.frameLength = 0
            try file.read(into: inputBuffer, frameCount: AVAudioFrameCount(min(Int64(Self.inputChunkFrames), remaining)))
            let count = Int(inputBuffer.frameLength)
            guard count > 0, let channel = inputBuffer.floatChannelData?[0] else {
                finished = true
                return 0
            }
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: count))
            return count
        }

        private func readConverted(into samples: inout [Float]) throws -> Int {
            guard let converter, let outputBuffer else {
                finished = true
                return 0
            }
            outputBuffer.frameLength = 0
            var readError: Error?
            var convertError: NSError?
            let status = converter.convert(to: outputBuffer, error: &convertError) { _, outStatus in
                if self.reachedEOF {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let remaining = self.totalSourceFrames - self.file.framePosition
                if remaining <= 0 {
                    self.reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    self.inputBuffer.frameLength = 0
                    try self.file.read(into: self.inputBuffer, frameCount: AVAudioFrameCount(min(Int64(Self.inputChunkFrames), remaining)))
                    if self.inputBuffer.frameLength == 0 {
                        self.reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return self.inputBuffer
                } catch {
                    readError = error
                    self.reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }
            if let readError { throw readError }
            if let convertError { throw convertError }
            if status == .error { throw CohereNanoRunnerError.invalidAudio }

            let produced = Int(outputBuffer.frameLength)
            if produced > 0, let channel = outputBuffer.floatChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: produced))
            }
            if status == .endOfStream || (status == .inputRanDry && reachedEOF) {
                finished = true
            }
            return produced
        }
    }

    static func isSilent(_ samples: ArraySlice<Float>, rmsThreshold: Float = silenceRMSThreshold) -> Bool {
        guard samples.count >= hopLength else { return true }
        var rms: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_rmsqv(base, 1, &rms, vDSP_Length(buf.count))
        }
        return !rms.isFinite || rms < rmsThreshold
    }

    /// Splits recordings longer than 35 s at the quietest 100 ms window inside [28 s, 34.5 s].
    static func splitChunks(
        _ samples: [Float],
        maxSamples: Int = maxChunkSamples,
        searchStart: Int = splitSearchStart,
        searchEnd: Int = splitSearchEnd,
        windowSamples: Int = splitWindowSamples,
        strideSamples: Int = splitStrideSamples
    ) -> [ArraySlice<Float>] {
        guard samples.count > maxSamples else { return [samples[...]] }
        var chunks: [ArraySlice<Float>] = []
        var start = 0
        samples.withUnsafeBufferPointer { buf in
            while buf.count - start > maxSamples {
                let end = start + splitPoint(
                    UnsafeBufferPointer(rebasing: buf[start...]), maxSamples: maxSamples, searchStart: searchStart,
                    searchEnd: searchEnd, windowSamples: windowSamples, strideSamples: strideSamples
                )
                chunks.append(samples[start..<end])
                start = end
            }
        }
        if start < samples.count {
            chunks.append(samples[start...])
        }
        return chunks
    }

    /// The chunks `splitChunks` cuts from a whole recording, in order, read through `read` (which
    /// appends the next block of samples and returns how many, 0 at the end) instead of from the
    /// whole recording: no more than one window plus a block is held (about 2.5 MB for 35 s),
    /// whatever the recording's length. An empty recording gives no chunk.
    static func forEachChunk(
        read: (inout [Float]) throws -> Int,
        maxSamples: Int = maxChunkSamples,
        searchStart: Int = splitSearchStart,
        searchEnd: Int = splitSearchEnd,
        windowSamples: Int = splitWindowSamples,
        strideSamples: Int = splitStrideSamples,
        body: (ArraySlice<Float>) throws -> Void
    ) throws {
        // Enough to place each split exactly where `splitChunks` would with the whole recording.
        let lookahead = max(maxSamples, searchEnd + windowSamples) + 1
        var window: [Float] = []
        window.reserveCapacity(lookahead + 65_536)
        var ended = false
        while true {
            while !ended, window.count < lookahead {
                if try read(&window) == 0 { ended = true }
            }
            guard window.count > maxSamples else {
                if !window.isEmpty { try body(window[...]) }
                return
            }
            let end = window.withUnsafeBufferPointer {
                splitPoint(
                    $0, maxSamples: maxSamples, searchStart: searchStart, searchEnd: searchEnd,
                    windowSamples: windowSamples, strideSamples: strideSamples
                )
            }
            try body(window[..<end])
            window.removeSubrange(..<end)
        }
    }

    /// Where the next chunk of `samples` (more than `maxSamples` of them) ends: the middle of the
    /// quietest `windowSamples` starting in [`searchStart`, `searchEnd`], else at `maxSamples`.
    private static func splitPoint(
        _ samples: UnsafeBufferPointer<Float>,
        maxSamples: Int,
        searchStart: Int,
        searchEnd: Int,
        windowSamples: Int,
        strideSamples: Int
    ) -> Int {
        let count = samples.count
        var bestSplit = maxSamples
        if let base = samples.baseAddress {
            let lo = min(searchStart, count - windowSamples)
            let hi = min(searchEnd, count - windowSamples)
            if lo <= hi, windowSamples > 0 {
                var bestEnergy = Float.infinity
                var pos = lo
                while pos <= hi {
                    var sumSq: Float = 0
                    vDSP_svesq(base + pos, 1, &sumSq, vDSP_Length(windowSamples))
                    if sumSq < bestEnergy {
                        bestEnergy = sumSq
                        bestSplit = pos + windowSamples / 2
                    }
                    pos += max(1, strideSamples)
                }
            }
        }
        if bestSplit <= 0 { bestSplit = min(maxSamples, count) }
        return bestSplit
    }

    /// Transposes the row-major (128, 257) mel filterbank into (257, 128) for `vDSP_mmul`.
    static func loadTransposedMelFilters(from url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        let expectedCount = nMels * nFreqs
        guard data.count == expectedCount * MemoryLayout<Float>.size else {
            throw CohereNanoRunnerError.invalidResourceSize(url.lastPathComponent)
        }
        var raw = [Float](repeating: 0, count: expectedCount)
        _ = raw.withUnsafeMutableBytes { data.copyBytes(to: $0, count: data.count) }
        var transposed = [Float](repeating: 0, count: expectedCount)
        vDSP_mtrans(raw, 1, &transposed, 1, vDSP_Length(nFreqs), vDSP_Length(nMels))
        return transposed
    }

    /// NeMo's Conv2D subsampling lengths across its three stride-2 layers.
    static func subsamplingStepLens(_ n: Int) -> (Int, Int, Int) {
        let l1 = (n + 2 - 3) / 2 + 1
        let l2 = (l1 + 2 - 3) / 2 + 1
        let l3 = (l2 + 2 - 3) / 2 + 1
        return (l1, l2, l3)
    }

    /// Log-mel features matching `CohereAsrFeatureExtractor` (`dither = 0`): row-major
    /// (validFrames, 128), normalized per mel bin.
    static func extractMel(samples: ArraySlice<Float>, melFiltersTransposed: [Float]) -> (mel: [Float], validFrames: Int) {
        let count = samples.count
        let validFrames = min(count / hopLength, maxMelFrames)
        guard validFrames > 0 else { return ([], 0) }

        let pad = nFFT / 2  // center=True, constant 0
        var padded = [Float](repeating: 0, count: count + 2 * pad)
        samples.withUnsafeBufferPointer { src in
            guard let sb = src.baseAddress, count > 0 else { return }
            padded[pad] = sb[0]
            for i in 1..<count {
                padded[pad + i] = sb[i] - preEmphasis * sb[i - 1]
            }
        }

        let log2n = vDSP_Length(9)  // 2⁹ = 512
        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return ([], 0)
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        var powerSpec = [Float](repeating: 0, count: validFrames * nFreqs)
        var frame = [Float](repeating: 0, count: nFFT)
        var realBuf = [Float](repeating: 0, count: nFFT / 2)
        var imagBuf = [Float](repeating: 0, count: nFFT / 2)
        let win = hannWindow

        padded.withUnsafeBufferPointer { pb in
            guard let pBase = pb.baseAddress else { return }
            for f in 0..<validFrames {
                vDSP_vmul(pBase + f * hopLength, 1, win, 1, &frame, 1, vDSP_Length(nFFT))
                realBuf.withUnsafeMutableBufferPointer { rb in
                    imagBuf.withUnsafeMutableBufferPointer { ib in
                        var split = DSPSplitComplex(realp: rb.baseAddress!, imagp: ib.baseAddress!)
                        frame.withUnsafeBufferPointer { fb in
                            fb.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: nFFT / 2) { cp in
                                vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(nFFT / 2))
                            }
                        }
                        vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                        // vDSP_fft_zrip scales by 2: halve real and imaginary parts before squaring.
                        let base = f * nFreqs
                        let dc = rb[0] * 0.5
                        let nyq = ib[0] * 0.5
                        powerSpec[base] = dc * dc
                        powerSpec[base + nFreqs - 1] = nyq * nyq
                        for k in 1..<(nFreqs - 1) {
                            let re = rb[k] * 0.5
                            let im = ib[k] * 0.5
                            powerSpec[base + k] = re * re + im * im
                        }
                    }
                }
            }
        }

        // (validFrames, 257) × (257, 128) → (validFrames, 128)
        let totalMel = validFrames * nMels
        var linearMel = [Float](repeating: 0, count: totalMel)
        vDSP_mmul(powerSpec, 1, melFiltersTransposed, 1, &linearMel, 1, vDSP_Length(validFrames), vDSP_Length(nMels), vDSP_Length(nFreqs))

        var guardedMel = [Float](repeating: 0, count: totalMel)
        var guardVal = logGuard
        vDSP_vsadd(linearMel, 1, &guardVal, &guardedMel, 1, vDSP_Length(totalMel))

        var mel = [Float](repeating: 0, count: totalMel)
        vForce.log(guardedMel, result: &mel)

        // Per-mel-bin normalization with Bessel's variance (validFrames − 1).
        if validFrames > 1 {
            let invN = 1.0 / Float(validFrames)
            let invNm1 = 1.0 / Float(validFrames - 1)
            for m in 0..<nMels {
                var sum: Float = 0
                for f in 0..<validFrames { sum += mel[f * nMels + m] }
                let mean = sum * invN
                var vsum: Float = 0
                for f in 0..<validFrames {
                    let d = mel[f * nMels + m] - mean
                    vsum += d * d
                }
                let invStd = 1.0 / (sqrt(vsum * invNm1) + normEps)
                for f in 0..<validFrames {
                    mel[f * nMels + m] = (mel[f * nMels + m] - mean) * invStd
                }
            }
        }
        return (mel, validFrames)
    }

    /// Joins the chunks' transcripts with single spaces (English).
    static func joinTranscripts(_ parts: [String]) -> String {
        parts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// Decoder for the release's HuggingFace SentencePiece-BPE `tokenizer.json`:
/// `Replace("▁" → " ") → ByteFallback (<0xXX>) → Fuse → Strip`, skipping special tokens.
struct CohereNanoTokenizer: Sendable {
    private let pieces: [String]
    private let byteFallback: [UInt8?]
    private let specialIDs: Set<Int>

    init(contentsOf url: URL, expectedVocabSize: Int = 16_384) throws {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocab = model["vocab"] as? [String: Int] else {
            throw CohereNanoRunnerError.invalidTokenizer
        }

        var maxID = expectedVocabSize - 1
        for id in vocab.values where id > maxID { maxID = id }
        let added = root["added_tokens"] as? [[String: Any]] ?? []
        for entry in added {
            if let id = entry["id"] as? Int, id > maxID { maxID = id }
        }

        let size = maxID + 1
        var pieces = [String](repeating: "", count: size)
        var byteFallback = [UInt8?](repeating: nil, count: size)
        var specialIDs = Set<Int>()

        for (token, id) in vocab where id >= 0 && id < size {
            if let byte = Self.parseByteToken(token) {
                byteFallback[id] = byte
            } else {
                pieces[id] = token.replacingOccurrences(of: "\u{2581}", with: " ")
            }
            if Self.isControlToken(token) {
                specialIDs.insert(id)
            }
        }

        for entry in added {
            guard let id = entry["id"] as? Int, id >= 0 && id < size else { continue }
            if let content = entry["content"] as? String {
                if let byte = Self.parseByteToken(content) {
                    byteFallback[id] = byte
                } else {
                    pieces[id] = content.replacingOccurrences(of: "\u{2581}", with: " ")
                }
                if (entry["special"] as? Bool) == true || Self.isControlToken(content) {
                    specialIDs.insert(id)
                }
            } else if (entry["special"] as? Bool) == true {
                specialIDs.insert(id)
            }
        }

        self.pieces = pieces
        self.byteFallback = byteFallback
        self.specialIDs = specialIDs
    }

    func decode(_ tokenIDs: [Int]) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(tokenIDs.count * 4)
        for id in tokenIDs {
            guard id >= 0 && id < pieces.count, !specialIDs.contains(id) else { continue }
            if let rawByte = byteFallback[id] {
                bytes.append(rawByte)
            } else {
                bytes.append(contentsOf: pieces[id].utf8)
            }
        }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isControlToken(_ token: String) -> Bool {
        token.hasPrefix("<|") && token.hasSuffix("|>")
    }

    private static func parseByteToken(_ token: String) -> UInt8? {
        guard token.count == 6, token.hasPrefix("<0x"), token.hasSuffix(">") else { return nil }
        let start = token.index(token.startIndex, offsetBy: 3)
        let end = token.index(start, offsetBy: 2)
        return UInt8(token[start..<end], radix: 16)
    }
}
#endif
