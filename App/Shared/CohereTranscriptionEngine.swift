#if os(macOS)
import Accelerate
import AfterwordCore
import AVFoundation
import CoreML
import CryptoKit
import Darwin
import Foundation
import os

// MARK: - Cohere Core ML Config & Runner

private struct CohereWindowSpec: Decodable {
    let seconds: Double
    let mel_frames: Int
    let encoder_frames: Int
}

private struct CohereDecoderSpec: Decodable {
    let layers: Int
    let heads: Int
    let kv_heads: Int
    let head_dim: Int
    let cache_length: Int
    let vocab_size: Int
}

private struct CohereTimingSpec: Decodable {
    let blank: Int
    let ctc_classes: Int
    let boundary_window_frames: Int
    let boundary_min_duration_frames: Int
}

private struct CohereTokensSpec: Decodable {
    let eos: Int
    let pad: Int
    let bos: Int
    let languages: [String: Int]
    let transcript_modes: [String: Int]
}

private struct CohereV2Config: Decodable {
    let model_id: String
    let size: String
    let mel_frames: Int
    let encoder_frames: Int
    let windows: [CohereWindowSpec]
    let decoder: CohereDecoderSpec
    let tokens: CohereTokensSpec
    let timing: CohereTimingSpec
}

struct CohereWindowResult: Sendable {
    let text: String
    let words: [TimedTextPiece]
    let windowSeconds: Double
    let capped: Bool
}

protocol CohereWindowRunner: Sendable {
    var backend: CohereRuntimeBackend { get }
    func wakeGPUClocks()
    func transcribeWindow(
        audio: [Float],
        langKey: String,
        modeKey: String,
        offsetMs: Int,
        includeTiming: Bool
    ) throws -> CohereWindowResult
}

/// Shared CTC Viterbi + 10 ms word-boundary aligner used by both `CohereMetalRunner` and `CohereCoreMLRunner`.
enum CohereWordAligner {
    static func decodeWords(
        decoderText: String,
        ctcPieceToID: [String: Int],
        ctcLogits cPtr: UnsafePointer<Float>,
        ctcRowStride cS1: Int,
        ctcColStride cS2: Int,
        ctcClasses classes: Int,
        blankID blank: Int,
        boundaryLogits bPtr: UnsafePointer<Float>,
        boundaryRowStride bS1: Int,
        boundaryColStride bS2: Int,
        boundaryWindowFrames: Int,
        boundaryMinDurationFrames minDur: Int,
        validEnc: Int,
        validMel: Int,
        offsetMs: Int
    ) -> [TimedTextPiece] {
        let rawWords = decoderText.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !rawWords.isEmpty, validEnc > 0, validMel > 0 else { return [] }

        var allToks: [Int] = []
        var wordTokRanges: [(word: String, startIdx: Int, endIdx: Int)] = []
        for w in rawWords {
            let cleaned = w.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" }
            let startIdx = allToks.count
            if !cleaned.isEmpty {
                let target = "\u{2581}" + cleaned
                let chars = Array(target)
                var pos = 0
                while pos < chars.count {
                    var matched = false
                    let maxLen = min(20, chars.count - pos)
                    for len in stride(from: maxLen, through: 1, by: -1) {
                        let sub = String(chars[pos..<(pos + len)])
                        if let tid = ctcPieceToID[sub], tid != blank {
                            allToks.append(tid)
                            pos += len
                            matched = true
                            break
                        }
                    }
                    if !matched {
                        for b in String(chars[pos]).utf8 {
                            let key = String(format: "<0x%02X>", b)
                            if let tid = ctcPieceToID[key], tid != blank { allToks.append(tid) }
                        }
                        pos += 1
                    }
                }
            }
            wordTokRanges.append((w, startIdx, allToks.count))
        }
        guard !allToks.isEmpty else {
            return [TimedTextPiece(startMs: offsetMs, endMs: offsetMs + validMel * 10, text: decoderText)]
        }

        let neededIds = Array(Set(allToks + [blank]))
        var idToCol: [Int: Int] = [:]
        for (col, tid) in neededIds.enumerated() { idToCol[tid] = col }
        let nCols = neededIds.count
        var logProbs = [Float](repeating: -1e9, count: validEnc * nCols)

        for t in 0..<validEnc {
            let base = t * cS1
            var maxV: Float = -Float.infinity
            if cS2 == 1 {
                vDSP_maxv(cPtr + base, 1, &maxV, vDSP_Length(classes))
                var sumExp: Float = 0
                for c in 0..<classes { sumExp += expf(cPtr[base + c] - maxV) }
                let logZ = maxV + logf(max(sumExp, 1e-30))
                for (col, tid) in neededIds.enumerated() {
                    logProbs[t * nCols + col] = cPtr[base + tid] - logZ
                }
            } else {
                for c in 0..<classes {
                    let v = cPtr[base + c * cS2]
                    if v > maxV { maxV = v }
                }
                var sumExp: Float = 0
                for c in 0..<classes { sumExp += expf(cPtr[base + c * cS2] - maxV) }
                let logZ = maxV + logf(max(sumExp, 1e-30))
                for (col, tid) in neededIds.enumerated() {
                    logProbs[t * nCols + col] = cPtr[base + tid * cS2] - logZ
                }
            }
        }

        let S = 2 * allToks.count + 1
        var stateCol = [Int](repeating: idToCol[blank]!, count: S)
        var stateTok = [Int](repeating: blank, count: S)
        for i in 0..<allToks.count {
            stateTok[2 * i + 1] = allToks[i]
            stateCol[2 * i + 1] = idToCol[allToks[i]]!
        }

        let negInf: Float = -1e20
        var dp = [Float](repeating: negInf, count: S)
        var nextDp = [Float](repeating: negInf, count: S)
        var back = [Int32](repeating: 0, count: validEnc * S)
        dp[0] = logProbs[stateCol[0]]
        if S > 1 { dp[1] = logProbs[stateCol[1]] }

        for t in 1..<validEnc {
            let row = t * nCols
            let bRow = t * S
            for s in 0..<S {
                var best = dp[s]
                var prevS = s
                if s > 0 && dp[s - 1] > best {
                    best = dp[s - 1]; prevS = s - 1
                }
                if s > 1 && stateTok[s] != blank && stateTok[s] != stateTok[s - 2] && dp[s - 2] > best {
                    best = dp[s - 2]; prevS = s - 2
                }
                nextDp[s] = best + logProbs[row + stateCol[s]]
                back[bRow + s] = Int32(prevS)
            }
            swap(&dp, &nextDp)
        }

        var curS = (S >= 2 && dp[S - 2] > dp[S - 1]) ? (S - 2) : (S - 1)
        var tokStartF = [Int](repeating: validEnc - 1, count: allToks.count)
        var tokEndF = [Int](repeating: 0, count: allToks.count)
        for t in stride(from: validEnc - 1, through: 0, by: -1) {
            if curS % 2 == 1 {
                let ti = curS / 2
                if t < tokStartF[ti] { tokStartF[ti] = t }
                if t + 1 > tokEndF[ti] { tokEndF[ti] = t + 1 }
            }
            if t > 0 { curS = Int(back[t * S + curS]) }
        }

        let halfWin = max(4, boundaryWindowFrames / 2)
        var coarseWords: [(word: String, startMel: Int, endMel: Int)] = []
        var lastEndMel = 0
        for item in wordTokRanges {
            if item.endIdx > item.startIdx {
                let sF = tokStartF[item.startIdx..<item.endIdx].min() ?? 0
                let eF = max(sF + 1, tokEndF[item.startIdx..<item.endIdx].max() ?? (sF + 1))
                let sMel = min(validMel - 1, sF * 8)
                let eMel = min(validMel, max(sMel + minDur, eF * 8))
                coarseWords.append((item.word, sMel, eMel))
                lastEndMel = eMel
            } else {
                coarseWords.append((item.word, lastEndMel, min(validMel, lastEndMel + minDur)))
            }
        }

        var out: [TimedTextPiece] = []
        out.reserveCapacity(coarseWords.count)
        var prevEnd = 0
        for (idx, cw) in coarseWords.enumerated() {
            let nextStart = (idx + 1 < coarseWords.count) ? coarseWords[idx + 1].startMel : validMel
            let sLo = max(prevEnd, cw.startMel - halfWin)
            let sHi = min(validMel - 1, cw.startMel + halfWin)
            var bestS = cw.startMel
            if sLo <= sHi {
                var bestV: Float = -Float.infinity
                for f in sLo...sHi {
                    let v = bPtr[f * bS1 + 0 * bS2]
                    if v > bestV { bestV = v; bestS = f }
                }
            }
            let eLo = max(bestS + minDur, cw.endMel - halfWin)
            let eHi = min(validMel - 1, min(nextStart + halfWin / 2, cw.endMel + halfWin))
            var bestE = max(bestS + minDur, cw.endMel)
            if eLo <= eHi {
                var bestV: Float = -Float.infinity
                for f in eLo...eHi {
                    let v = bPtr[f * bS1 + 1 * bS2]
                    if v > bestV { bestV = v; bestE = f }
                }
            }
            bestE = min(validMel, max(bestS + 1, bestE))
            prevEnd = bestE
            out.append(
                TimedTextPiece(
                    startMs: offsetMs + bestS * 10,
                    endMs: offsetMs + bestE * 10,
                    text: cw.word
                )
            )
        }
        return out
    }
}

/// Direct Core ML runner for FluidVoice-Labs' 8-bit quantized Cohere Transcribe 2 (2B GPU) and
/// Cohere Transcribe 2.0 Nano (508 MB ANE) models (`Apache License 2.0`).
///
/// Built by Cohere, quantized by FluidVoice.
///
/// Not thread-safe by itself; exclusively owned and serialized inside `CohereModelStore`.
private final class CohereCoreMLRunner: CohereWindowRunner, @unchecked Sendable {
    let backend: CohereRuntimeBackend = .coreML
    func wakeGPUClocks() {}
    private let config: CohereV2Config
    private let isNano: Bool
    private let encoderModels: [MLModel]
    private let crossKVModel: MLModel
    private let decoderModel: MLModel
    private let timingModel: MLModel?
    private let vocab: [Int: String]
    private let ctcPieceToID: [String: Int]
    /// Pre-transposed `[257, 128]` Float32 mel filterbank so `vDSP_mmul` multiplies `[validMel, 257] * [257, 128]`
    /// directly without deprecated `cblas_sgemm`.
    private let melFiltersTransposed: [Float]
    private let paddedWindow: [Float]
    private let fftSetup: vDSP.FFT<DSPSplitComplex>
    private let sortedWindows: [CohereWindowSpec]

    // Reusable decoder buffers (never re-allocated per decode step).
    private let selfKeys: MLMultiArray
    private let selfValues: MLMultiArray
    private let crossKeysBuf: MLMultiArray
    private let crossValuesBuf: MLMultiArray
    private let crossMaskBuf: MLMultiArray
    private let tokenIn: MLMultiArray
    private let posIn: MLMultiArray

    init(modelDir: URL, computeUnits: MLComputeUnits, loadTiming: Bool) throws {
        let cfgData = try Data(contentsOf: modelDir.appendingPathComponent("cohere_v2.json"))
        let config = try JSONDecoder().decode(CohereV2Config.self, from: cfgData)
        self.config = config
        self.isNano = (config.size == "nano")
        self.sortedWindows = config.windows.sorted { $0.mel_frames < $1.mel_frames }
        guard !sortedWindows.isEmpty else {
            throw TranscriptionError.failed(reason: "Cohere model manifest has no window shapes.")
        }

        let mainCfg = MLModelConfiguration()
        mainCfg.computeUnits = computeUnits
        mainCfg.allowLowPrecisionAccumulationOnGPU = true

        if isNano {
            var encs: [MLModel] = []
            encs.reserveCapacity(4)
            for idx in 1...4 {
                encs.append(
                    try MLModel(
                        contentsOf: modelDir.appendingPathComponent("CohereEncoder\(idx).mlmodelc"),
                        configuration: mainCfg
                    )
                )
            }
            self.encoderModels = encs
        } else {
            self.encoderModels = [
                try MLModel(
                    contentsOf: modelDir.appendingPathComponent("CohereEncoder.mlmodelc"),
                    configuration: mainCfg
                )
            ]
        }
        self.crossKVModel = try MLModel(
            contentsOf: modelDir.appendingPathComponent("CohereCrossKV.mlmodelc"),
            configuration: mainCfg
        )
        self.decoderModel = try MLModel(
            contentsOf: modelDir.appendingPathComponent("CohereDecoderStep.mlmodelc"),
            configuration: mainCfg
        )

        if loadTiming {
            let cpuCfg = MLModelConfiguration()
            cpuCfg.computeUnits = .cpuOnly
            self.timingModel = try MLModel(
                contentsOf: modelDir.appendingPathComponent("CohereTimingHeads.mlmodelc"),
                configuration: cpuCfg
            )
        } else {
            self.timingModel = nil
        }

        // Load tokenizer.json vocab.
        let tokData = try Data(contentsOf: modelDir.appendingPathComponent("tokenizer.json"))
        guard let tokObj = try JSONSerialization.jsonObject(with: tokData) as? [String: Any],
              let modelObj = tokObj["model"] as? [String: Any],
              let vocabDict = modelObj["vocab"] as? [String: Int] else {
            throw TranscriptionError.failed(reason: "Invalid Cohere tokenizer.json format.")
        }
        var idToTok: [Int: String] = [:]
        idToTok.reserveCapacity(vocabDict.count + 256)
        for (piece, id) in vocabDict {
            idToTok[id] = piece
        }
        if let added = tokObj["added_tokens"] as? [[String: Any]] {
            for item in added {
                if let id = item["id"] as? Int, let content = item["content"] as? String {
                    idToTok[id] = content
                }
            }
        }
        self.vocab = idToTok

        let ctcVocab = try JSONDecoder().decode(
            [String].self,
            from: Data(contentsOf: modelDir.appendingPathComponent("ctc_vocab.json"))
        )
        var pieceToID: [String: Int] = [:]
        pieceToID.reserveCapacity(ctcVocab.count)
        for (idx, piece) in ctcVocab.enumerated() {
            pieceToID[piece] = idx
        }
        self.ctcPieceToID = pieceToID

        // Load mel_filters.bin [128, 257] Float32 and transpose once to [257, 128] for vDSP_mmul.
        let mfData = try Data(contentsOf: modelDir.appendingPathComponent("mel_filters.bin"))
        let nMels = 128
        let nBins = 257
        var mfRowMajor = [Float](repeating: 0, count: nMels * nBins)
        mfData.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: Float.self)
            for i in 0..<min(mfRowMajor.count, ptr.count) {
                mfRowMajor[i] = ptr[i]
            }
        }
        var mfTransposed = [Float](repeating: 0, count: nBins * nMels)
        for m in 0..<nMels {
            for b in 0..<nBins {
                mfTransposed[b * nMels + m] = mfRowMajor[m * nBins + b]
            }
        }
        self.melFiltersTransposed = mfTransposed

        // Symmetric Hann window len 400 zero-padded to 512.
        var pw = [Float](repeating: 0, count: 512)
        for n in 0..<400 {
            pw[56 + n] = 0.5 * (1.0 - cos(2.0 * .pi * Float(n) / 399.0))
        }
        self.paddedWindow = pw
        guard let fft = vDSP.FFT(log2n: 9, radix: .radix2, ofType: DSPSplitComplex.self) else {
            throw TranscriptionError.failed(reason: "Failed creating vDSP FFT setup for Cohere mel extractor.")
        }
        self.fftSetup = fft

        let L = config.decoder.layers
        let kvH = config.decoder.kv_heads
        let H = config.decoder.heads
        let cacheLen = config.decoder.cache_length
        let D = config.decoder.head_dim
        let maxEnc = config.encoder_frames

        self.selfKeys = try MLMultiArray(shape: [NSNumber(value: L), NSNumber(value: kvH), NSNumber(value: cacheLen), NSNumber(value: D)], dataType: .float16)
        self.selfValues = try MLMultiArray(shape: [NSNumber(value: L), NSNumber(value: kvH), NSNumber(value: cacheLen), NSNumber(value: D)], dataType: .float16)
        self.crossKeysBuf = try MLMultiArray(shape: [NSNumber(value: L), NSNumber(value: H), NSNumber(value: D), NSNumber(value: maxEnc)], dataType: .float16)
        self.crossValuesBuf = try MLMultiArray(shape: [NSNumber(value: L), NSNumber(value: H), NSNumber(value: maxEnc), NSNumber(value: D)], dataType: .float16)
        self.crossMaskBuf = try MLMultiArray(shape: [1, NSNumber(value: maxEnc)], dataType: .float32)
        self.tokenIn = try MLMultiArray(shape: [1], dataType: .int32)
        self.posIn = try MLMultiArray(shape: [1], dataType: .int32)
    }

    private static func encoderValidFrames(validMel: Int, maxEnc: Int) -> Int {
        var n = validMel
        for _ in 0..<3 { n = (n - 1) / 2 + 1 }
        return max(1, min(n, maxEnc))
    }

    private func computeMel(audio: [Float]) throws -> (
        features: MLMultiArray,
        mask: MLMultiArray,
        validMel: Int,
        winSpec: CohereWindowSpec
    ) {
        let nFFT = 512
        let hop = 160
        let nBins = 257
        let nMels = 128

        let rawFrames = 1 + audio.count / hop
        let winSpec = sortedWindows.first { $0.mel_frames >= rawFrames } ?? sortedWindows.last!
        let winMel = winSpec.mel_frames
        let validMel = min(rawFrames, winMel)

        var pre = [Float](repeating: 0, count: audio.count)
        if !audio.isEmpty {
            pre[0] = audio[0]
            for i in 1..<audio.count {
                pre[i] = audio[i] - 0.97 * audio[i - 1]
            }
        }
        var padded = [Float](repeating: 0, count: pre.count + nFFT)
        for i in 0..<pre.count {
            padded[256 + i] = pre[i]
        }

        var power = [Float](repeating: 0, count: validMel * nBins)
        let halfN = 256
        var realp = [Float](repeating: 0, count: halfN)
        var imagp = [Float](repeating: 0, count: halfN)
        var windowed = [Float](repeating: 0, count: nFFT)

        padded.withUnsafeBufferPointer { pPtr in
            let pBase = pPtr.baseAddress!
            for f in 0..<validMel {
                let start = f * hop
                if start + nFFT <= padded.count {
                    vDSP_vmul(pBase.advanced(by: start), 1, paddedWindow, 1, &windowed, 1, vDSP_Length(nFFT))
                } else {
                    for k in 0..<nFFT {
                        windowed[k] = (start + k < padded.count ? pBase[start + k] : 0) * paddedWindow[k]
                    }
                }
                windowed.withUnsafeBufferPointer { buf in
                    buf.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cbuf in
                        realp.withUnsafeMutableBufferPointer { rBuf in
                            imagp.withUnsafeMutableBufferPointer { iBuf in
                                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                                vDSP_ctoz(cbuf, 2, &split, 1, vDSP_Length(halfN))
                                fftSetup.forward(input: split, output: &split)
                            }
                        }
                    }
                }
                let base = f * nBins
                let dc = realp[0] * 0.5
                let ny = imagp[0] * 0.5
                power[base] = dc * dc
                power[base + nBins - 1] = ny * ny
                for k in 1..<halfN {
                    let r = realp[k] * 0.5
                    let im = imagp[k] * 0.5
                    power[base + k] = r * r + im * im
                }
            }
        }

        var mel = [Float](repeating: 0, count: validMel * nMels)
        vDSP_mmul(
            power, 1,
            melFiltersTransposed, 1,
            &mel, 1,
            vDSP_Length(validMel),
            vDSP_Length(nMels),
            vDSP_Length(nBins)
        )

        let guardVal: Float = 5.960_464_5e-08
        for i in 0..<mel.count {
            mel[i] = log(mel[i] + guardVal)
        }

        if validMel > 1 {
            let invN = 1.0 / Float(validMel)
            let invNm1 = 1.0 / Float(validMel - 1)
            for m in 0..<nMels {
                var mean: Float = 0
                for f in 0..<validMel { mean += mel[f * nMels + m] }
                mean *= invN
                var ssq: Float = 0
                for f in 0..<validMel {
                    let d = mel[f * nMels + m] - mean
                    ssq += d * d
                }
                var std = sqrt(ssq * invNm1)
                if !std.isFinite { std = 0 }
                let invDenom = 1.0 / (std + 1e-5)
                for f in 0..<validMel {
                    mel[f * nMels + m] = (mel[f * nMels + m] - mean) * invDenom
                }
            }
        }

        let featArr = try MLMultiArray(shape: [1, NSNumber(value: winMel), 128], dataType: .float32)
        let fPtr = featArr.dataPointer.bindMemory(to: Float.self, capacity: winMel * nMels)
        memset(fPtr, 0, winMel * nMels * MemoryLayout<Float>.size)
        let s1 = featArr.strides[1].intValue
        let s2 = featArr.strides[2].intValue
        if s1 == nMels && s2 == 1 {
            _ = mel.withUnsafeBufferPointer { memcpy(fPtr, $0.baseAddress!, validMel * nMels * MemoryLayout<Float>.size) }
        } else {
            for f in 0..<validMel {
                for m in 0..<nMels {
                    fPtr[f * s1 + m * s2] = mel[f * nMels + m]
                }
            }
        }

        let maskArr = try MLMultiArray(shape: [1, NSNumber(value: winMel)], dataType: .float32)
        let mPtr = maskArr.dataPointer.bindMemory(to: Float.self, capacity: winMel)
        for f in 0..<winMel {
            mPtr[f] = (f < validMel) ? 1.0 : 0.0
        }

        return (featArr, maskArr, validMel, winSpec)
    }

    private func zeroFillUInt16(_ arr: MLMultiArray) {
        let total = arr.strides[0].intValue * arr.shape[0].intValue
        memset(arr.dataPointer, 0, total * MemoryLayout<UInt16>.size)
    }

    private func copyCrossKV(srcKeys: MLMultiArray, srcValues: MLMultiArray, tEnc: Int) {
        let L = config.decoder.layers
        let H = config.decoder.heads
        let D = config.decoder.head_dim

        zeroFillUInt16(crossKeysBuf)
        zeroFillUInt16(crossValuesBuf)

        let skPtr = srcKeys.dataPointer.bindMemory(to: UInt16.self, capacity: srcKeys.strides[0].intValue * L)
        let dkPtr = crossKeysBuf.dataPointer.bindMemory(to: UInt16.self, capacity: crossKeysBuf.strides[0].intValue * L)
        let skS0 = srcKeys.strides[0].intValue, skS1 = srcKeys.strides[1].intValue, skS2 = srcKeys.strides[2].intValue, skS3 = srcKeys.strides[3].intValue
        let dkS0 = crossKeysBuf.strides[0].intValue, dkS1 = crossKeysBuf.strides[1].intValue, dkS2 = crossKeysBuf.strides[2].intValue, dkS3 = crossKeysBuf.strides[3].intValue

        for l in 0..<L {
            for h in 0..<H {
                for d in 0..<D {
                    let sBase = l * skS0 + h * skS1 + d * skS2
                    let dBase = l * dkS0 + h * dkS1 + d * dkS2
                    if skS3 == 1 && dkS3 == 1 {
                        memcpy(dkPtr + dBase, skPtr + sBase, tEnc * MemoryLayout<UInt16>.size)
                    } else {
                        for t in 0..<tEnc { dkPtr[dBase + t * dkS3] = skPtr[sBase + t * skS3] }
                    }
                }
            }
        }

        let svPtr = srcValues.dataPointer.bindMemory(to: UInt16.self, capacity: srcValues.strides[0].intValue * L)
        let dvPtr = crossValuesBuf.dataPointer.bindMemory(to: UInt16.self, capacity: crossValuesBuf.strides[0].intValue * L)
        let svS0 = srcValues.strides[0].intValue, svS1 = srcValues.strides[1].intValue, svS2 = srcValues.strides[2].intValue, svS3 = srcValues.strides[3].intValue
        let dvS0 = crossValuesBuf.strides[0].intValue, dvS1 = crossValuesBuf.strides[1].intValue, dvS2 = crossValuesBuf.strides[2].intValue, dvS3 = crossValuesBuf.strides[3].intValue

        for l in 0..<L {
            for h in 0..<H {
                for t in 0..<tEnc {
                    let sBase = l * svS0 + h * svS1 + t * svS2
                    let dBase = l * dvS0 + h * dvS1 + t * dvS2
                    if svS3 == 1 && dvS3 == 1 {
                        memcpy(dvPtr + dBase, svPtr + sBase, D * MemoryLayout<UInt16>.size)
                    } else {
                        for d in 0..<D { dvPtr[dBase + d * dvS3] = svPtr[sBase + d * svS3] }
                    }
                }
            }
        }
    }

    private func writeSelfCacheSlice(dst: MLMultiArray, src: MLMultiArray, pos: Int) {
        let L = config.decoder.layers
        let kvH = config.decoder.kv_heads
        let D = config.decoder.head_dim
        let sPtr = src.dataPointer.bindMemory(to: UInt16.self, capacity: src.strides[0].intValue * L)
        let dPtr = dst.dataPointer.bindMemory(to: UInt16.self, capacity: dst.strides[0].intValue * L)
        let sS0 = src.strides[0].intValue, sS1 = src.strides[1].intValue, sS3 = src.strides[3].intValue
        let dS0 = dst.strides[0].intValue, dS1 = dst.strides[1].intValue, dS2 = dst.strides[2].intValue, dS3 = dst.strides[3].intValue
        for l in 0..<L {
            for h in 0..<kvH {
                let sBase = l * sS0 + h * sS1
                let dBase = l * dS0 + h * dS1 + pos * dS2
                if sS3 == 1 && dS3 == 1 {
                    memcpy(dPtr + dBase, sPtr + sBase, D * MemoryLayout<UInt16>.size)
                } else {
                    for d in 0..<D { dPtr[dBase + d * dS3] = sPtr[sBase + d * sS3] }
                }
            }
        }
    }

    private func decodeWordsFromTiming(
        decoderText: String,
        ctcLogits: MLMultiArray,
        boundaryLogits: MLMultiArray,
        validEnc: Int,
        validMel: Int,
        offsetMs: Int
    ) -> [TimedTextPiece] {
        let cPtr = ctcLogits.dataPointer.bindMemory(to: Float.self, capacity: ctcLogits.strides[0].intValue)
        let bPtr = boundaryLogits.dataPointer.bindMemory(to: Float.self, capacity: boundaryLogits.strides[0].intValue)
        return CohereWordAligner.decodeWords(
            decoderText: decoderText,
            ctcPieceToID: ctcPieceToID,
            ctcLogits: cPtr,
            ctcRowStride: ctcLogits.strides[1].intValue,
            ctcColStride: ctcLogits.strides[2].intValue,
            ctcClasses: config.timing.ctc_classes,
            blankID: config.timing.blank,
            boundaryLogits: bPtr,
            boundaryRowStride: boundaryLogits.strides[1].intValue,
            boundaryColStride: boundaryLogits.strides[2].intValue,
            boundaryWindowFrames: config.timing.boundary_window_frames,
            boundaryMinDurationFrames: config.timing.boundary_min_duration_frames,
            validEnc: validEnc,
            validMel: validMel,
            offsetMs: offsetMs
        )
    }

    private func detokenize(_ tokenIds: [Int]) -> String {
        guard !tokenIds.isEmpty else { return "" }
        var out = ""
        var byteBuf: [UInt8] = []
        func flush() {
            if !byteBuf.isEmpty {
                out.append(String(decoding: byteBuf, as: UTF8.self))
                byteBuf.removeAll(keepingCapacity: true)
            }
        }
        for tid in tokenIds {
            if tid <= 4 || tid == config.tokens.eos { continue }
            guard let piece = vocab[tid], !piece.isEmpty else { continue }
            if piece.hasPrefix("<|") { continue }
            if piece.count == 6, piece.hasPrefix("<0x"), piece.hasSuffix(">"),
               let b = UInt8(piece.dropFirst(3).dropLast(1), radix: 16) {
                byteBuf.append(b)
                continue
            }
            flush()
            out.append(piece)
        }
        flush()
        return out.replacingOccurrences(of: "\u{2581}", with: " ").trimmingCharacters(in: .whitespaces)
    }

    func transcribeWindow(
        audio: [Float],
        langKey: String,
        modeKey: String = "clean",
        offsetMs: Int = 0,
        includeTiming: Bool = true
    ) throws -> CohereWindowResult {
        guard !audio.isEmpty else {
            return CohereWindowResult(text: "", words: [], windowSeconds: 0, capped: false)
        }
        let (features, featureMask, validMel, winSpec) = try computeMel(audio: audio)
        let validEnc = Self.encoderValidFrames(validMel: validMel, maxEnc: winSpec.encoder_frames)

        var timestampHidden: MLMultiArray?
        var boundaryHidden: MLMultiArray?

        try autoreleasepool {
            let encoderHidden: MLMultiArray
            if isNano {
                let frameMask = try MLMultiArray(shape: [1, NSNumber(value: winSpec.encoder_frames)], dataType: .float32)
                let fmPtr = frameMask.dataPointer.bindMemory(to: Float.self, capacity: winSpec.encoder_frames)
                for i in 0..<winSpec.encoder_frames { fmPtr[i] = (i < validEnc) ? 1.0 : 0.0 }

                let o1 = try encoderModels[0].prediction(from: MLDictionaryFeatureProvider(dictionary: [
                    "features": MLFeatureValue(multiArray: features),
                    "feature_mask": MLFeatureValue(multiArray: featureMask),
                ]))
                guard let h1 = o1.featureValue(for: "hidden_out")?.multiArrayValue else {
                    throw TranscriptionError.failed(reason: "CohereEncoder1 missing hidden_out.")
                }

                let o2 = try encoderModels[1].prediction(from: MLDictionaryFeatureProvider(dictionary: [
                    "hidden_in": MLFeatureValue(multiArray: h1),
                    "frame_mask": MLFeatureValue(multiArray: frameMask),
                ]))
                guard let h2 = o2.featureValue(for: "hidden_out")?.multiArrayValue else {
                    throw TranscriptionError.failed(reason: "CohereEncoder2 missing hidden_out.")
                }
                if includeTiming {
                    timestampHidden = o2.featureValue(for: "timestamp_hidden")?.multiArrayValue
                }

                let o3 = try encoderModels[2].prediction(from: MLDictionaryFeatureProvider(dictionary: [
                    "hidden_in": MLFeatureValue(multiArray: h2),
                    "frame_mask": MLFeatureValue(multiArray: frameMask),
                ]))
                guard let h3 = o3.featureValue(for: "hidden_out")?.multiArrayValue else {
                    throw TranscriptionError.failed(reason: "CohereEncoder3 missing hidden_out.")
                }

                let o4 = try encoderModels[3].prediction(from: MLDictionaryFeatureProvider(dictionary: [
                    "hidden_in": MLFeatureValue(multiArray: h3),
                    "frame_mask": MLFeatureValue(multiArray: frameMask),
                ]))
                guard let encOut = o4.featureValue(for: "encoder_hidden")?.multiArrayValue else {
                    throw TranscriptionError.failed(reason: "CohereEncoder4 missing encoder_hidden.")
                }
                encoderHidden = encOut
                if includeTiming {
                    boundaryHidden = o4.featureValue(for: "boundary_hidden")?.multiArrayValue
                }
            } else {
                let o = try encoderModels[0].prediction(from: MLDictionaryFeatureProvider(dictionary: [
                    "features": MLFeatureValue(multiArray: features),
                    "feature_mask": MLFeatureValue(multiArray: featureMask),
                ]))
                guard let encOut = o.featureValue(for: "encoder_hidden")?.multiArrayValue else {
                    throw TranscriptionError.failed(reason: "CohereEncoder missing encoder_hidden.")
                }
                encoderHidden = encOut
                if includeTiming {
                    timestampHidden = o.featureValue(for: "timestamp_hidden")?.multiArrayValue
                    boundaryHidden = o.featureValue(for: "boundary_hidden")?.multiArrayValue
                }
            }

            let ckOut = try crossKVModel.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                "encoder_hidden": MLFeatureValue(multiArray: encoderHidden),
            ]))
            guard let srcCK = ckOut.featureValue(for: "cross_keys")?.multiArrayValue,
                  let srcCV = ckOut.featureValue(for: "cross_values")?.multiArrayValue else {
                throw TranscriptionError.failed(reason: "CohereCrossKV missing cross_keys/cross_values.")
            }
            copyCrossKV(srcKeys: srcCK, srcValues: srcCV, tEnc: winSpec.encoder_frames)
        }

        let cmPtr = crossMaskBuf.dataPointer.bindMemory(to: Float.self, capacity: config.encoder_frames)
        for i in 0..<config.encoder_frames {
            cmPtr[i] = (i < validEnc) ? 1.0 : 0.0
        }
        zeroFillUInt16(selfKeys)
        zeroFillUInt16(selfValues)

        let modeId = config.tokens.transcript_modes[modeKey] ?? 222
        let langId = config.tokens.languages[langKey] ?? 21
        let prompt = [13764, 7, 4, 5, modeId, langId]
        let cacheLen = config.decoder.cache_length
        let vocabSize = config.decoder.vocab_size
        let eosId = config.tokens.eos

        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "token": MLFeatureValue(multiArray: tokenIn),
            "position": MLFeatureValue(multiArray: posIn),
            "self_keys": MLFeatureValue(multiArray: selfKeys),
            "self_values": MLFeatureValue(multiArray: selfValues),
            "cross_keys": MLFeatureValue(multiArray: crossKeysBuf),
            "cross_values": MLFeatureValue(multiArray: crossValuesBuf),
            "cross_mask": MLFeatureValue(multiArray: crossMaskBuf),
        ])

        let tokPtr = tokenIn.dataPointer.bindMemory(to: Int32.self, capacity: 1)
        let posPtr = posIn.dataPointer.bindMemory(to: Int32.self, capacity: 1)

        var currentToken = prompt[0]
        var outputTokens: [Int] = []
        var sawEos = false

        for step in 0..<cacheLen {
            if step < prompt.count { currentToken = prompt[step] }
            tokPtr[0] = Int32(currentToken)
            posPtr[0] = Int32(step)

            let stepNextToken: Int? = try autoreleasepool {
                let out = try decoderModel.prediction(from: provider)
                guard let logits = out.featureValue(for: "logits")?.multiArrayValue,
                      let newK = out.featureValue(for: "new_keys")?.multiArrayValue,
                      let newV = out.featureValue(for: "new_values")?.multiArrayValue else {
                    throw TranscriptionError.failed(reason: "CohereDecoderStep missing expected outputs.")
                }

                writeSelfCacheSlice(dst: selfKeys, src: newK, pos: step)
                writeSelfCacheSlice(dst: selfValues, src: newV, pos: step)

                guard step >= prompt.count - 1 else { return nil }
                let lPtr = logits.dataPointer.bindMemory(to: Float.self, capacity: vocabSize)
                let lStride = logits.strides.last?.intValue ?? 1
                if lStride == 1 {
                    var maxVal: Float = 0
                    var maxIdx: vDSP_Length = 0
                    vDSP_maxvi(lPtr, 1, &maxVal, &maxIdx, vDSP_Length(vocabSize))
                    return Int(maxIdx)
                } else {
                    var bestV: Float = -Float.infinity
                    var bestI = eosId
                    for i in 0..<vocabSize {
                        let v = lPtr[i * lStride]
                        if v > bestV { bestV = v; bestI = i }
                    }
                    return bestI
                }
            }
            if let nextToken = stepNextToken {
                if nextToken == eosId {
                    sawEos = true
                    break
                }
                outputTokens.append(nextToken)
                currentToken = nextToken
            }
        }

        let decodedText = detokenize(outputTokens)
        var words: [TimedTextPiece] = []
        if includeTiming, !decodedText.isEmpty {
            guard let tm = timingModel,
                  let th = timestampHidden,
                  let bh = boundaryHidden else {
                throw TranscriptionError.failed(reason: "Cohere Core ML timing heads are unavailable for word timestamps.")
            }
            words = try autoreleasepool {
                let tOut = try tm.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                    "timestamp_hidden": MLFeatureValue(multiArray: th),
                    "boundary_hidden": MLFeatureValue(multiArray: bh),
                    "features": MLFeatureValue(multiArray: features),
                    "feature_mask": MLFeatureValue(multiArray: featureMask),
                ]))
                guard let ctcLogits = tOut.featureValue(for: "ctc_logits")?.multiArrayValue,
                      let boundaryLogits = tOut.featureValue(for: "boundary_logits")?.multiArrayValue else {
                    throw TranscriptionError.failed(reason: "CohereTimingHeads missing ctc_logits/boundary_logits outputs.")
                }
                return decodeWordsFromTiming(
                    decoderText: decodedText,
                    ctcLogits: ctcLogits,
                    boundaryLogits: boundaryLogits,
                    validEnc: validEnc,
                    validMel: validMel,
                    offsetMs: offsetMs
                )
            }
        } else if !decodedText.isEmpty {
            words = [TimedTextPiece(startMs: offsetMs, endMs: offsetMs + validMel * 10, text: decodedText)]
        }

        return CohereWindowResult(
            text: decodedText,
            words: words,
            windowSeconds: winSpec.seconds,
            capped: !sawEos
        )
    }
}

// MARK: - Cohere Model Store

/// Manages downloaded Cohere Transcribe 2 & 2.0 Nano models across both the native Metal 4 GPU
/// backend (`Application Support/Afterword/Models/CohereMetal/`, macOS 26+) and the 8-bit Core ML
/// fallback (`Application Support/Afterword/Models/Cohere/`), both `isExcludedFromBackup = true`,
/// with separate batch vs dictation runner slots.
actor CohereModelStore {
    /// What a store does with an installed FP16 (or `0a2d1c2`-layout) Metal 4 folder on an M3-or-newer GPU.
    enum QuantizedUpgradePolicy: Sendable, Equatable {
        /// Never modify installed folders (the default, and CLI verifiers without `--quantize-cohere-metal`).
        case off
        /// Load what is installed now; upgrade to Q8/Q4 on a background queue under the upgrade lock, then
        /// reload on the next use after the swap (the app's dictation, coordinator, and live-recording stores).
        case background
        /// Upgrade before loading, waiting for the lock (`--quantize-cohere-metal` verifiers and benches).
        case synchronous
    }

    /// The policy for the app's own stores (dictation, transcription queue, live recording). Only an installed
    /// Release app upgrades the shared models folder. A DEBUG build (including every `--verify-*` run, which
    /// also starts these stores) never does unless launched with `--cohere-background-upgrade`, because a newer
    /// build upgrading the shared folder would stop an older installed app from loading it.
    static var appDefaultPolicy: QuantizedUpgradePolicy {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("--cohere-background-upgrade") ? .background : .off
        #else
        return .background
        #endif
    }

    let modelsRootURL: URL
    let metalModelsRootURL: URL
    private let log: AppLog
    private let quantizedUpgrade: QuantizedUpgradePolicy

    private static let activeStagingNames = OSAllocatedUnfairLock(initialState: Set<String>())
    /// Model folders with a Q8/Q4 upgrade queued or running in this process (shared by every store).
    private static let upgradesInFlight = OSAllocatedUnfairLock(initialState: Set<String>())

    private var batchRunner: (variant: String, runner: any CohereWindowRunner)?
    private var dictationRunner: (variant: String, runner: any CohereWindowRunner)?
    /// The on-disk Metal files each runner was loaded from, so a swapped folder is picked up on next use.
    private var batchRunnerFiles: MetalFilesIdentity?
    private var dictationRunnerFiles: MetalFilesIdentity?
    private var activeBatchCount = 0
    private var activeDictationCount = 0
    private var downloadingVariants: Set<String> = []
    /// Tracks variants whose Metal 4 load fell back to Core ML for a specific `index.json` mtime.
    private var metalFallbackModDates: [String: Date] = [:]

    init(
        modelsRootURL: URL,
        metalModelsRootURL: URL? = nil,
        quantizedUpgrade: QuantizedUpgradePolicy = .off,
        log: AppLog
    ) {
        self.modelsRootURL = modelsRootURL
        self.metalModelsRootURL = metalModelsRootURL
            ?? modelsRootURL.deletingLastPathComponent().appendingPathComponent("CohereMetal", isDirectory: true)
        self.quantizedUpgrade = quantizedUpgrade
        self.log = log
        for dir in [self.modelsRootURL, self.metalModelsRootURL] {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var excludedURL = dir
            try? excludedURL.setResourceValues(values)
        }
        Self.sweepAbandonedStagingDirectories(in: [self.modelsRootURL, self.metalModelsRootURL])
    }

    nonisolated func modelDirectory(for variant: String) -> URL {
        let folderName = CohereModelCatalog.preset(for: variant)?.folderName ?? variant
        return modelsRootURL.appendingPathComponent(folderName, isDirectory: true)
    }

    nonisolated func metalModelDirectory(for variant: String) -> URL {
        let folderName = CohereModelCatalog.preset(for: variant)?.folderName ?? variant
        return metalModelsRootURL.appendingPathComponent(folderName, isDirectory: true)
    }

    nonisolated func isMetalInstalled(variant: String) -> Bool {
        guard CohereModelCatalog.preset(for: variant) != nil else { return false }
        let dir = metalModelDirectory(for: variant)
        let fm = FileManager.default
        guard CohereMetalModelConverter.requiredOutputFiles.allSatisfy({
            fm.fileExists(atPath: dir.appendingPathComponent($0).path)
        }) else { return false }
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("index.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = obj["format_version"] as? Int,
              version >= CohereMetalModelConverter.currentFormatVersion else {
            return false
        }
        // INT8 / 4-bit weights need an M3-or-newer GPU. Elsewhere such a folder counts as not installed, so
        // the next download converts FP16 weights over it.
        if !CohereMetalAvailability.supportsQuantizedWeights,
           let tensors = obj["tensors"] as? [String: Any],
           tensors.values.contains(where: { entry in
               let dtype = (entry as? [String: Any])?["dtype"] as? String
               return dtype == "i8" || dtype == "q4"
           }) {
            return false
        }
        return true
    }

    nonisolated func isCoreMLInstalled(variant: String) -> Bool {
        guard let preset = CohereModelCatalog.preset(for: variant) else { return false }
        let dir = modelDirectory(for: variant)
        let fm = FileManager.default
        var required = [
            "cohere_v2.json",
            "tokenizer.json",
            "ctc_vocab.json",
            "mel_filters.bin",
            "CohereCrossKV.mlmodelc",
            "CohereDecoderStep.mlmodelc",
            "CohereTimingHeads.mlmodelc",
        ]
        if preset.isNano {
            required.append(contentsOf: [
                "CohereEncoder1.mlmodelc",
                "CohereEncoder2.mlmodelc",
                "CohereEncoder3.mlmodelc",
                "CohereEncoder4.mlmodelc",
            ])
        } else {
            required.append("CohereEncoder.mlmodelc")
        }
        return required.allSatisfy { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
    }

    nonisolated func installedBackend(for variant: String) -> CohereRuntimeBackend? {
        if CohereMetalAvailability.isSupported, isMetalInstalled(variant: variant) {
            return .metal4
        }
        if isCoreMLInstalled(variant: variant) {
            return .coreML
        }
        return nil
    }

    nonisolated func isInstalled(variant: String) -> Bool {
        installedBackend(for: variant) != nil
    }

    func installedVariants() -> Set<String> {
        var result = Set<String>()
        for preset in CohereModelCatalog.presets where isInstalled(variant: preset.id) {
            result.insert(preset.id)
        }
        return result
    }

    func installedBackends() -> [String: CohereRuntimeBackend] {
        var result: [String: CohereRuntimeBackend] = [:]
        for preset in CohereModelCatalog.presets {
            let id = preset.id
            if let active = activeBackend(for: id) {
                result[id] = active
            }
        }
        return result
    }

    /// Returns the preferred backend to load (accounting for any Metal 4 fallback recorded for the
    /// currently installed `index.json` modification date).
    func preferredBackend(for variant: String) -> CohereRuntimeBackend? {
        if let installed = installedBackend(for: variant) {
            if installed == .metal4,
               let failedDate = metalFallbackModDates[variant],
               failedDate == metalIndexModDate(for: variant),
               isCoreMLInstalled(variant: variant) {
                return .coreML
            }
            return installed
        }
        return nil
    }

    /// Returns the actual loaded runner backend when active (truthfully reflecting Core ML fallback),
    /// otherwise the installed on-disk backend.
    func activeBackend(for variant: String) -> CohereRuntimeBackend? {
        if let batch = batchRunner, batch.variant == variant {
            return batch.runner.backend
        }
        if let dict = dictationRunner, dict.variant == variant {
            return dict.runner.backend
        }
        return preferredBackend(for: variant)
    }

    func batchRunnerBackend(for variant: String) -> CohereRuntimeBackend? {
        guard let batch = batchRunner, batch.variant == variant else { return nil }
        return batch.runner.backend
    }

    func dictationRunnerBackend(for variant: String) -> CohereRuntimeBackend? {
        guard let dict = dictationRunner, dict.variant == variant else { return nil }
        return dict.runner.backend
    }

    private func metalIndexModDate(for variant: String) -> Date? {
        let indexURL = metalModelDirectory(for: variant).appendingPathComponent("index.json")
        return (try? FileManager.default.attributesOfItem(atPath: indexURL.path)[.modificationDate]) as? Date
    }

    private static func makeStagingName(prefix: String, folderName: String) -> String {
        CohereMetalModelConverter.stagingName(prefix: prefix, folderName: folderName)
    }

    private static func registerActiveStaging(_ name: String) {
        activeStagingNames.withLock { _ = $0.insert(name) }
    }

    private static func unregisterActiveStaging(_ name: String) {
        activeStagingNames.withLock { _ = $0.remove(name) }
    }

    private static func isActiveStaging(_ name: String) -> Bool {
        activeStagingNames.withLock { $0.contains(name) }
    }

    private func sweepAbandonedStagingDirectories() {
        Self.sweepAbandonedStagingDirectories(in: [modelsRootURL, metalModelsRootURL])
    }

    private static func sweepAbandonedStagingDirectories(in roots: [URL]) {
        let fm = FileManager.default
        for root in roots {
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey]
            ) else {
                continue
            }
            for item in items {
                let name = item.lastPathComponent
                let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                let abandoned = CohereMetalModelConverter.isAbandonedStaging(
                    name: name,
                    modifiedAt: modified,
                    isActiveInThisProcess: isActiveStaging(name),
                    isProcessAlive: { pid in kill(pid, 0) == 0 || errno != ESRCH }
                )
                if abandoned {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }

    /// Verifies every file listed in `<modelDir>/SHA256SUMS` using streaming SHA-256 (Core ML installs).
    nonisolated func verifyInstalledSHA256(variant: String) throws -> Int {
        let dir = modelDirectory(for: variant)
        let sumsURL = dir.appendingPathComponent("SHA256SUMS")
        guard FileManager.default.fileExists(atPath: sumsURL.path) else {
            throw TranscriptionError.failed(reason: "Cohere SHA256SUMS manifest is missing for '\(variant)'.")
        }
        let manifestText = try String(contentsOf: sumsURL, encoding: .utf8)
        let entries = try CohereModelCatalog.parseSHA256Sums(manifestText)
        for entry in entries {
            let fileURL = dir.appendingPathComponent(entry.relativePath)
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                throw TranscriptionError.failed(reason: "Missing Cohere model file: \(entry.relativePath)")
            }
            let actual = try Self.streamingSHA256Hex(fileURL: fileURL)
            guard actual == entry.sha256 else {
                throw TranscriptionError.failed(reason: "SHA-256 mismatch for Cohere file '\(entry.relativePath)'.")
            }
        }
        return entries.count
    }

    /// Verifies a Metal 4 model directory (`index.json` schema, page-aligned `weights.bin`, and vocab files).
    nonisolated func verifyInstalledMetal(variant: String) throws -> Int {
        let dir = metalModelDirectory(for: variant)
        let indexURL = dir.appendingPathComponent("index.json")
        let weightsURL = dir.appendingPathComponent("weights.bin")
        guard FileManager.default.fileExists(atPath: indexURL.path),
              FileManager.default.fileExists(atPath: weightsURL.path) else {
            throw TranscriptionError.failed(reason: "Cohere Metal 4 files missing for '\(variant)'.")
        }
        let index = try JSONDecoder().decode(CohereMetalIndex.self, from: Data(contentsOf: indexURL))
        guard index.format_version >= CohereMetalModelConverter.currentFormatVersion else {
            throw TranscriptionError.failed(reason: "Outdated Cohere Metal 4 format v\(index.format_version).")
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: weightsURL.path)
        let fileSize = (attrs[.size] as? Int) ?? 0
        guard fileSize > 0, fileSize % CohereMetalModelConverter.pageAlignment == 0 else {
            throw TranscriptionError.failed(reason: "Cohere Metal 4 weights.bin is not page-aligned (\(fileSize) bytes).")
        }
        if let failure = CohereMetalModelConverter.validationFailure(index, weightsByteCount: fileSize) {
            throw TranscriptionError.failed(reason: "Cohere Metal 4 model for '\(variant)' is damaged: \(failure).")
        }
        if CohereMetalModelConverter.containsQuantizedTensors(index), !CohereMetalAvailability.supportsQuantizedWeights {
            throw TranscriptionError.failed(reason: "Cohere Metal 4 model for '\(variant)' holds INT8/4-bit weights, which need an M3 or newer GPU.")
        }
        return index.tensors.count
    }

    /// Converts a local HuggingFace snapshot directory (`model.safetensors`, `config.json`, etc.)
    /// directly into the Metal 4 store in pure Swift (zero Python).
    func installMetalModel(
        fromLocalSnapshot snapshotDir: URL,
        variant: String,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) throws -> URL {
        guard let preset = CohereModelCatalog.preset(for: variant) else {
            throw TranscriptionError.engineUnavailable(reason: "Unknown Cohere model variant '\(variant)'.")
        }
        try FileManager.default.createDirectory(at: metalModelsRootURL, withIntermediateDirectories: true)
        sweepAbandonedStagingDirectories()
        let targetDir = metalModelDirectory(for: variant)
        let stagingName = Self.makeStagingName(prefix: ".staging-", folderName: preset.folderName)
        let stagingDir = metalModelsRootURL.appendingPathComponent(stagingName, isDirectory: true)
        Self.registerActiveStaging(stagingName)
        defer {
            Self.unregisterActiveStaging(stagingName)
            try? FileManager.default.removeItem(at: stagingDir)
        }
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let quantization: CohereMetalModelConverter.QuantizationMode =
            CohereMetalAvailability.supportsQuantizedWeights ? .q8q4 : .fp16
        let index = try CohereMetalModelConverter.convert(
            sourceDirectory: snapshotDir,
            outputDirectory: stagingDir,
            modelID: preset.hfRepoID,
            quantization: quantization,
            progressHandler: progressHandler
        )
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var mutableStaging = stagingDir
        try? mutableStaging.setResourceValues(excluded)

        // Evict cached runners for this variant before swapping files on disk.
        if batchRunner?.variant == variant, activeBatchCount == 0 { batchRunner = nil }
        if dictationRunner?.variant == variant, activeDictationCount == 0 { dictationRunner = nil }
        metalFallbackModDates.removeValue(forKey: variant)

        try Self.installDirectoryAtomically(from: stagingDir, to: targetDir)
        log.info("Installed Cohere Metal 4 '\(variant)' (\(quantization.rawValue), \(index.tensors.count) tensors, align=\(index.config.alignment != nil))")
        return targetDir
    }

    func downloadModel(
        variant: String,
        forceMetal4: Bool = false,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        guard let preset = CohereModelCatalog.preset(for: variant) else {
            throw TranscriptionError.engineUnavailable(reason: "Unknown Cohere model variant '\(variant)'.")
        }
        let useMetal = CohereMetalAvailability.canCompileShaders && (forceMetal4 || !isInstalled(variant: variant))
        if useMetal {
            let metalDir = metalModelDirectory(for: variant)
            if isMetalInstalled(variant: variant) {
                progressHandler(1.0)
                return metalDir
            }
            return try await downloadAndConvertMetalModel(preset: preset, progressHandler: progressHandler)
        }
        let targetDir = modelDirectory(for: variant)
        if isInstalled(variant: variant) {
            progressHandler(1.0)
            return targetDir
        }
        return try await downloadCoreMLModel(preset: preset, progressHandler: progressHandler)
    }

    private struct HFRepoMeta: Decodable {
        let sha: String
    }

    private struct HFTreeEntry: Decodable {
        struct LFS: Decodable {
            let oid: String
            let size: Int64?
        }
        let path: String
        let oid: String?
        let size: Int64?
        let lfs: LFS?
    }

    private func downloadAndConvertMetalModel(
        preset: CohereModelPreset,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let variant = preset.id
        guard !downloadingVariants.contains(variant) else {
            throw TranscriptionError.failed(reason: "Cohere '\(variant)' download is already in progress.")
        }
        downloadingVariants.insert(variant)
        defer { downloadingVariants.remove(variant) }

        try FileManager.default.createDirectory(at: metalModelsRootURL, withIntermediateDirectories: true)
        sweepAbandonedStagingDirectories()
        let rawName = Self.makeStagingName(prefix: ".raw-", folderName: preset.folderName)
        let rawStaging = metalModelsRootURL.appendingPathComponent(rawName, isDirectory: true)
        Self.registerActiveStaging(rawName)
        defer {
            Self.unregisterActiveStaging(rawName)
            try? FileManager.default.removeItem(at: rawStaging)
        }
        try FileManager.default.createDirectory(at: rawStaging, withIntermediateDirectories: true)

        // Pin a single immutable commit SHA and fetch expected LFS SHA-256 / git blob SHA-1 digests
        // from HuggingFace's API (never rely on post-redirect CDN ETag headers, which are Xet hashes).
        let metaURL = URL(string: "https://huggingface.co/api/models/\(preset.hfRepoID)")!
        let (metaData, metaResponse) = try await URLSession.shared.data(from: metaURL)
        if let http = metaResponse as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw TranscriptionError.failed(reason: "Failed querying HuggingFace model metadata for \(preset.hfRepoID) (HTTP \(http.statusCode)).")
        }
        let commitSHA = try JSONDecoder().decode(HFRepoMeta.self, from: metaData).sha
        guard Self.isHexDigest(commitSHA, length: 40) else {
            throw TranscriptionError.failed(reason: "Invalid HuggingFace commit SHA '\(commitSHA)' for \(preset.hfRepoID).")
        }

        let treeURL = URL(string: "https://huggingface.co/api/models/\(preset.hfRepoID)/tree/\(commitSHA)?recursive=true")!
        let (treeData, treeResponse) = try await URLSession.shared.data(from: treeURL)
        if let http = treeResponse as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw TranscriptionError.failed(reason: "Failed querying HuggingFace file manifest for \(preset.hfRepoID)@\(commitSHA.prefix(8)) (HTTP \(http.statusCode)).")
        }
        let treeEntries = try JSONDecoder().decode([HFTreeEntry].self, from: treeData)
        let manifestByPath = Dictionary(uniqueKeysWithValues: treeEntries.map { ($0.path, $0) })

        let baseURL = URL(string: "https://huggingface.co/\(preset.hfRepoID)/resolve/\(commitSHA)/")!
        let files: [(path: String, optional: Bool, requiresLFS256: Bool, weight: Double)] = [
            ("config.json", false, false, 0.02),
            ("processor_config.json", false, false, 0.02),
            ("generation_config.json", true, false, 0.01),
            ("tokenizer.json", false, false, 0.03),
            ("alignment_tokenizer/tokenizer.json", true, false, 0.03),
            ("model.safetensors", false, true, 0.69),
        ]

        log.info("Downloading official Cohere '\(preset.hfRepoID)@\(commitSHA.prefix(8))' for Metal 4 conversion")
        var progressBase = 0.0
        for item in files {
            try Task.checkCancellation()
            let treeEntry = manifestByPath[item.path]
            if treeEntry == nil {
                if item.optional {
                    progressBase += item.weight
                    progressHandler(min(0.80, progressBase))
                    continue
                }
                throw TranscriptionError.failed(reason: "Required file '\(item.path)' is missing from \(preset.hfRepoID)@\(commitSHA.prefix(8)).")
            }
            if item.requiresLFS256 {
                guard let oid = treeEntry?.lfs?.oid, Self.isHexDigest(oid, length: 64) else {
                    throw TranscriptionError.failed(reason: "Missing required LFS SHA-256 digest for \(item.path) in \(preset.hfRepoID)@\(commitSHA.prefix(8)).")
                }
            }
            guard let remoteURL = Self.resolveRemoteFileURL(baseURL: baseURL, relativePath: item.path) else {
                throw TranscriptionError.failed(reason: "Invalid HuggingFace path '\(item.path)'.")
            }
            let (tmpURL, response) = try await URLSession.shared.download(from: remoteURL)
            defer { try? FileManager.default.removeItem(at: tmpURL) }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw TranscriptionError.failed(reason: "Failed downloading \(item.path) (HTTP \(http.statusCode)).")
            }

            let fileAttrs = try FileManager.default.attributesOfItem(atPath: tmpURL.path)
            let downloadedSize = (fileAttrs[.size] as? NSNumber)?.int64Value ?? -1
            if let expectedSize = treeEntry?.lfs?.size ?? treeEntry?.size, expectedSize >= 0 {
                guard downloadedSize == expectedSize else {
                    throw TranscriptionError.failed(reason: "Size verification failed for \(item.path) (got \(downloadedSize), expected \(expectedSize)).")
                }
            }

            if let lfsOID = treeEntry?.lfs?.oid.lowercased(), Self.isHexDigest(lfsOID, length: 64) {
                let actual = try Self.streamingSHA256Hex(fileURL: tmpURL)
                guard actual == lfsOID else {
                    throw TranscriptionError.failed(reason: "SHA-256 verification failed for \(item.path).")
                }
            } else if let gitOID = treeEntry?.oid?.lowercased(), Self.isHexDigest(gitOID, length: 40) {
                let actual = try Self.streamingGitBlobSHA1Hex(fileURL: tmpURL, byteCount: downloadedSize)
                guard actual == gitOID else {
                    throw TranscriptionError.failed(reason: "Git blob integrity check failed for \(item.path).")
                }
            } else if item.requiresLFS256 {
                throw TranscriptionError.failed(reason: "No verifiable digest available for \(item.path).")
            }

            let destURL = rawStaging.appendingPathComponent(item.path)
            try FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.moveItem(at: tmpURL, to: destURL)
            progressBase += item.weight
            progressHandler(min(0.80, progressBase))
        }

        try Task.checkCancellation()
        log.info("Converting Cohere '\(preset.id)' safetensors to Metal 4 weights.bin")
        let targetDir = try installMetalModel(fromLocalSnapshot: rawStaging, variant: variant) { convFraction in
            progressHandler(0.80 + 0.19 * convFraction)
        }
        progressHandler(1.0)
        return targetDir
    }

    private func downloadCoreMLModel(
        preset: CohereModelPreset,
        progressHandler: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let variant = preset.id
        let targetDir = modelDirectory(for: variant)
        guard !downloadingVariants.contains(variant) else {
            throw TranscriptionError.failed(reason: "Cohere '\(variant)' download is already in progress.")
        }
        downloadingVariants.insert(variant)
        defer { downloadingVariants.remove(variant) }

        try FileManager.default.createDirectory(at: modelsRootURL, withIntermediateDirectories: true)
        sweepAbandonedStagingDirectories()
        let baseURL = URL(string: "https://huggingface.co/\(preset.repoID)/resolve/main/")!
        let sumsURL = baseURL.appendingPathComponent("SHA256SUMS")
        log.info("Downloading Cohere '\(preset.id)' Core ML SHA256SUMS from \(preset.repoID)")
        let (sumsData, sumsResponse) = try await URLSession.shared.data(from: sumsURL)
        if let http = sumsResponse as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw TranscriptionError.failed(reason: "Failed fetching Cohere SHA256SUMS (HTTP \(http.statusCode)).")
        }
        guard let sumsText = String(data: sumsData, encoding: .utf8) else {
            throw TranscriptionError.failed(reason: "Cohere SHA256SUMS is not valid UTF-8.")
        }
        let entries = try CohereModelCatalog.parseSHA256Sums(sumsText)

        let stagingName = Self.makeStagingName(prefix: ".staging-", folderName: preset.folderName)
        let stagingDir = modelsRootURL.appendingPathComponent(stagingName, isDirectory: true)
        Self.registerActiveStaging(stagingName)
        defer {
            Self.unregisterActiveStaging(stagingName)
            try? FileManager.default.removeItem(at: stagingDir)
        }
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let totalCount = Double(entries.count)
        for (index, entry) in entries.enumerated() {
            try Task.checkCancellation()
            guard let fileRemoteURL = Self.resolveRemoteFileURL(baseURL: baseURL, relativePath: entry.relativePath) else {
                throw TranscriptionError.failed(reason: "Invalid Cohere file path '\(entry.relativePath)'.")
            }
            let (tmpURL, response) = try await URLSession.shared.download(from: fileRemoteURL)
            defer { try? FileManager.default.removeItem(at: tmpURL) }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw TranscriptionError.failed(reason: "Failed downloading \(entry.relativePath) (HTTP \(http.statusCode)).")
            }
            let actualHash = try Self.streamingSHA256Hex(fileURL: tmpURL)
            guard actualHash == entry.sha256 else {
                throw TranscriptionError.failed(reason: "SHA-256 verification failed for \(entry.relativePath).")
            }
            let destURL = stagingDir.appendingPathComponent(entry.relativePath)
            try FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.moveItem(at: tmpURL, to: destURL)
            progressHandler(min(0.98, Double(index + 1) / totalCount))
        }
        try sumsData.write(to: stagingDir.appendingPathComponent("SHA256SUMS"), options: .atomic)

        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var mutableStaging = stagingDir
        try? mutableStaging.setResourceValues(excluded)

        try Self.installDirectoryAtomically(from: stagingDir, to: targetDir)
        progressHandler(1.0)
        log.info("Downloaded & SHA-256 verified Cohere Core ML '\(preset.id)' (\(entries.count) files)")
        return targetDir
    }

    func removeModel(variant: String) throws {
        guard !downloadingVariants.contains(variant) else {
            throw TranscriptionError.failed(reason: "Cohere '\(variant)' is currently downloading.")
        }
        if batchRunner?.variant == variant {
            guard activeBatchCount == 0 else {
                throw TranscriptionError.failed(reason: "Cohere '\(variant)' is currently transcribing.")
            }
            batchRunner = nil
        }
        if dictationRunner?.variant == variant {
            guard activeDictationCount == 0 else {
                throw TranscriptionError.failed(reason: "Dictation is using Cohere '\(variant)' right now.")
            }
            dictationRunner = nil
        }
        for dir in [metalModelDirectory(for: variant), modelDirectory(for: variant)] {
            if FileManager.default.fileExists(atPath: dir.path) {
                try FileManager.default.removeItem(at: dir)
            }
        }
        metalFallbackModDates.removeValue(forKey: variant)
        log.info("Removed Cohere model '\(variant)'")
    }

    func unloadCachedRunner() {
        if activeBatchCount == 0 {
            batchRunner = nil
        }
    }

    func unloadDictationModel() {
        if activeDictationCount == 0 {
            dictationRunner = nil
        }
    }

    func releaseDictationModel(variant: String) -> Bool {
        guard activeDictationCount == 0 else { return false }
        if dictationRunner?.variant == variant {
            dictationRunner = nil
        }
        return true
    }

    @discardableResult
    func loadInstalledForDictation(variant: String) throws -> CohereRuntimeBackend {
        guard isInstalled(variant: variant) else {
            throw TranscriptionError.engineUnavailable(
                reason: "Cohere '\(CohereModelCatalog.displayName(for: variant))' is not downloaded."
            )
        }
        let runner = try ensureDictationRunner(variant: variant)
        return runner.backend
    }

    /// Wakes GPU clocks with a ~1–2 ms silent pass on push-to-talk key-down (no-op on Core ML).
    func wakeDictationGPU(variant: String) {
        guard dictationRunner?.variant == variant else { return }
        dictationRunner?.runner.wakeGPUClocks()
    }

    func transcribeDictationWindow(
        samples: [Float],
        locale: Locale?,
        variant: String = CohereModelCatalog.cohereNanoID,
        includeTiming: Bool = false
    ) throws -> CohereWindowResult {
        activeDictationCount += 1
        defer { activeDictationCount -= 1 }
        let runner = try ensureDictationRunner(variant: variant)
        let langKey = CohereModelCatalog.languageKey(for: locale)
        return try Self.transcribeGuardedWindow(
            runner: runner,
            audio: samples[...],
            langKey: langKey,
            offsetMs: 0,
            includeTiming: includeTiming
        )
    }

    /// A clip of any length on the warm dictation runner, from installed weights only (never downloads): one guarded
    /// window up to 30 s, longer clips chunked like `transcribe`. Throws `engineUnavailable` unless the runner is on
    /// `backend`, so an explicit Metal 4 request can never quietly run on Core ML.
    func transcribeInstalledClip(
        samples: [Float],
        locale: Locale?,
        variant: String,
        backend: CohereRuntimeBackend
    ) throws -> String {
        activeDictationCount += 1
        defer { activeDictationCount -= 1 }
        guard isInstalled(variant: variant) else {
            throw TranscriptionError.engineUnavailable(
                reason: "Cohere '\(CohereModelCatalog.displayName(for: variant))' is not downloaded."
            )
        }
        let runner = try ensureDictationRunner(variant: variant)
        guard runner.backend == backend else {
            throw TranscriptionError.engineUnavailable(
                reason: "Cohere '\(CohereModelCatalog.displayName(for: variant))' is on \(runner.backend.displayName), not \(backend.displayName)."
            )
        }
        let langKey = CohereModelCatalog.languageKey(for: locale)
        if samples.count <= 30 * CohereLoopGuard.sampleRate {
            return try Self.transcribeGuardedWindow(
                runner: runner, audio: samples[...], langKey: langKey, offsetMs: 0, includeTiming: false
            ).text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let words = try decodeBatchWithHoldback(samples: samples, runner: runner, langKey: langKey)
        return Transcript(
            recordingId: UUID(),
            engine: CohereModelCatalog.engineID,
            model: variant,
            localeIdentifier: locale?.identifier ?? "auto",
            completedAt: Date(),
            segments: TranscriptSegmentBuilder.buildSegments(from: words)
        ).plainText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One window with repetition-loop recovery and silence gating (`CohereLoopGuard`): a silent window skips the
    /// model; a window that hits the token cap or loops on a phrase is split at its quietest point near the middle
    /// and both halves are transcribed again, keeping word times absolute through `offsetMs`.
    nonisolated static func transcribeGuardedWindow(
        runner: any CohereWindowRunner,
        audio: ArraySlice<Float>,
        langKey: String,
        offsetMs: Int,
        includeTiming: Bool,
        depth: Int = 0
    ) throws -> CohereWindowResult {
        let seconds = Double(audio.count) / Double(CohereLoopGuard.sampleRate)
        if CohereLoopGuard.isSilent(audio) {
            return CohereWindowResult(text: "", words: [], windowSeconds: seconds, capped: false)
        }
        let result = try runner.transcribeWindow(
            audio: Array(audio),
            langKey: langKey,
            modeKey: "clean",
            offsetMs: offsetMs,
            includeTiming: includeTiming
        )
        guard CohereLoopGuard.shouldSplit(text: result.text, capped: result.capped, sampleCount: audio.count, depth: depth) else {
            return result
        }
        let cut = CohereLoopGuard.quietSplitIndex(audio)
        let left = try transcribeGuardedWindow(
            runner: runner, audio: audio[audio.startIndex..<cut], langKey: langKey,
            offsetMs: offsetMs, includeTiming: includeTiming, depth: depth + 1
        )
        let right = try transcribeGuardedWindow(
            runner: runner, audio: audio[cut..<audio.endIndex], langKey: langKey,
            offsetMs: offsetMs + (cut - audio.startIndex) * 1_000 / CohereLoopGuard.sampleRate,
            includeTiming: includeTiming, depth: depth + 1
        )
        let text = [left.text, right.text]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return CohereWindowResult(
            text: text,
            words: left.words + right.words,
            windowSeconds: seconds,
            capped: left.capped || right.capped
        )
    }

    func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?,
        variant: String,
        diarizedTurns: [DiarizedTurn]? = nil,
        downloadProgressHandler: (@Sendable (String, Double) -> Void)? = nil
    ) async throws -> Transcript {
        guard CohereModelCatalog.supportsLocale(locale) else {
            throw TranscriptionError.unsupportedLocale(locale?.identifier ?? "unknown")
        }
        if !isInstalled(variant: variant) {
            _ = try await downloadModel(variant: variant) { fraction in
                downloadProgressHandler?(variant, fraction)
            }
        }
        try Task.checkCancellation()

        activeBatchCount += 1
        defer { activeBatchCount -= 1 }

        let samples = try Self.loadAudioAs16kMonoFloat(url: audioURL)
        try Task.checkCancellation()

        let runner = try ensureBatchRunner(variant: variant)
        let langKey = CohereModelCatalog.languageKey(for: locale)
        let allWords = try decodeBatchWithHoldback(samples: samples, runner: runner, langKey: langKey)

        let alignedPieces: [TimedTextPiece]
        if let diarizedTurns, !diarizedTurns.isEmpty {
            alignedPieces = SpeakerAlignment.assignSpeakers(to: allWords, turns: diarizedTurns)
        } else {
            alignedPieces = allWords
        }

        let segments = TranscriptSegmentBuilder.buildSegments(from: alignedPieces)
        let resolvedLocaleID = locale?.identifier ?? "auto"
        return Transcript(
            recordingId: recordingId,
            engine: CohereModelCatalog.engineID,
            model: variant,
            localeIdentifier: resolvedLocaleID,
            completedAt: Date(),
            segments: segments
        )
    }

    /// Word-level batch transcription with 10 ms alignment-head timings, the same chunking as `transcribe`
    /// (for benches that compare word timings across weight formats).
    func transcribeWords(audioURL: URL, locale: Locale?, variant: String) throws -> [TimedTextPiece] {
        activeBatchCount += 1
        defer { activeBatchCount -= 1 }
        let samples = try Self.loadAudioAs16kMonoFloat(url: audioURL)
        let runner = try ensureBatchRunner(variant: variant)
        return try decodeBatchWithHoldback(samples: samples, runner: runner, langKey: CohereModelCatalog.languageKey(for: locale))
    }

    // MARK: - Private

    private func makeRunner(variant: String, role: String) throws -> any CohereWindowRunner {
        guard let preset = CohereModelCatalog.preset(for: variant) else {
            throw TranscriptionError.engineUnavailable(reason: "Unknown Cohere variant '\(variant)'.")
        }
        guard let preferredBackend = installedBackend(for: variant) else {
            throw TranscriptionError.engineUnavailable(reason: "Cohere '\(preset.displayName)' is not installed.")
        }
        let start = ContinuousClock.now
        if preferredBackend == .metal4, #available(macOS 26.0, *) {
            do {
                let modelDir = metalModelDirectory(for: variant)
                if quantizedUpgrade == .synchronous {
                    prepareQuantizedWeights(variant: variant, modelDir: modelDir)
                }
                let runner = try CohereMetalRunner(modelDir: modelDir)
                metalFallbackModDates.removeValue(forKey: variant)
                let elapsedMs = Int(Double((ContinuousClock.now - start).components.seconds) * 1000
                    + Double((ContinuousClock.now - start).components.attoseconds) / 1e15)
                log.info("Loaded Cohere '\(variant)' \(role) runner (Metal 4 GPU) in \(elapsedMs) ms")
                if quantizedUpgrade == .background {
                    // Serve what is installed now; the upgraded folder is picked up on the next use after the swap.
                    prepareQuantizedWeights(variant: variant, modelDir: modelDir)
                }
                return runner
            } catch {
                if isCoreMLInstalled(variant: variant) {
                    if let modDate = metalIndexModDate(for: variant) {
                        metalFallbackModDates[variant] = modDate
                    }
                    log.warning("Cohere Metal 4 load failed for '\(variant)', falling back to Core ML: \(error.localizedDescription)")
                } else {
                    throw error
                }
            }
        }
        // Fallback: 8-bit Core ML (2B on GPU, Nano on ANE).
        let units: MLComputeUnits = preset.isNano ? .all : .cpuAndGPU
        let runner = try CohereCoreMLRunner(modelDir: modelDirectory(for: variant), computeUnits: units, loadTiming: true)
        let elapsedMs = Int(Double((ContinuousClock.now - start).components.seconds) * 1000
            + Double((ContinuousClock.now - start).components.attoseconds) / 1e15)
        log.info("Loaded Cohere '\(variant)' \(role) runner (Core ML \(preset.isNano ? "ANE" : "GPU")) in \(elapsedMs) ms")
        return runner
    }

    private func shouldUpgradeLoadedRunner(_ existing: (variant: String, runner: any CohereWindowRunner), activeCount: Int) -> Bool {
        guard activeCount == 0,
              existing.runner.backend == .coreML,
              installedBackend(for: existing.variant) == .metal4 else {
            return false
        }
        // Retry Metal 4 if it hasn't failed on this exact installed `index.json` mtime.
        if let failedDate = metalFallbackModDates[existing.variant],
           failedDate == metalIndexModDate(for: existing.variant) {
            return false
        }
        return true
    }

    private func ensureBatchRunner(variant: String) throws -> any CohereWindowRunner {
        if let existing = batchRunner, existing.variant == variant {
            if shouldUpgradeLoadedRunner(existing, activeCount: activeBatchCount) {
                batchRunner = nil
            } else if let reloaded = reloadIfMetalFilesChanged(existing, loadedFiles: &batchRunnerFiles, role: "batch") {
                batchRunner = (variant, reloaded)
                return reloaded
            } else {
                return existing.runner
            }
        }
        let files = metalFilesIdentity(for: variant)
        let runner = try makeRunner(variant: variant, role: "batch")
        batchRunner = (variant, runner)
        batchRunnerFiles = runner.backend == .metal4 ? files : nil
        return runner
    }

    private func ensureDictationRunner(variant: String) throws -> any CohereWindowRunner {
        if let existing = dictationRunner, existing.variant == variant {
            if shouldUpgradeLoadedRunner(existing, activeCount: activeDictationCount) {
                dictationRunner = nil
            } else if let reloaded = reloadIfMetalFilesChanged(existing, loadedFiles: &dictationRunnerFiles, role: "dictation") {
                dictationRunner = (variant, reloaded)
                return reloaded
            } else {
                return existing.runner
            }
        }
        let files = metalFilesIdentity(for: variant)
        let runner = try makeRunner(variant: variant, role: "dictation")
        dictationRunner = (variant, runner)
        dictationRunnerFiles = runner.backend == .metal4 ? files : nil
        return runner
    }

    // MARK: Q8/Q4 upgrade & reload

    /// Inode identity of a variant's Metal `index.json` + `weights.bin`; changes when the folder is swapped
    /// (Q8/Q4 upgrade, re-download) or `index.json` is re-keyed.
    struct MetalFilesIdentity: Equatable, Sendable {
        let device: UInt64
        let index: UInt64
        let weights: UInt64
    }

    nonisolated private func metalFilesIdentity(for variant: String) -> MetalFilesIdentity? {
        let dir = metalModelDirectory(for: variant)
        var indexInfo = stat()
        var weightsInfo = stat()
        guard stat(dir.appendingPathComponent("index.json").path, &indexInfo) == 0,
              stat(dir.appendingPathComponent("weights.bin").path, &weightsInfo) == 0 else {
            return nil
        }
        return MetalFilesIdentity(
            device: UInt64(bitPattern: Int64(indexInfo.st_dev)),
            index: UInt64(indexInfo.st_ino),
            weights: UInt64(weightsInfo.st_ino)
        )
    }

    /// Reloads a Metal runner whose folder changed on disk since it loaded. Keeps serving the loaded runner when
    /// the reload fails or would land on Core ML, and never retries the same on-disk files twice.
    private func reloadIfMetalFilesChanged(
        _ existing: (variant: String, runner: any CohereWindowRunner),
        loadedFiles: inout MetalFilesIdentity?,
        role: String
    ) -> (any CohereWindowRunner)? {
        guard existing.runner.backend == .metal4,
              let loaded = loadedFiles,
              let current = metalFilesIdentity(for: existing.variant),
              current != loaded else {
            return nil
        }
        loadedFiles = current
        do {
            let runner = try makeRunner(variant: existing.variant, role: role)
            guard runner.backend == .metal4 else {
                log.warning("Cohere '\(existing.variant)' files changed but reloaded on \(runner.backend.displayName); keeping the loaded Metal 4 runner")
                return nil
            }
            log.info("Reloaded Cohere '\(existing.variant)' \(role) runner after its Metal 4 files changed on disk")
            return runner
        } catch {
            log.warning("Cohere '\(existing.variant)' files changed but reload failed; keeping the loaded runner: \(error.localizedDescription)")
            return nil
        }
    }

    /// Starts (or, for `.synchronous`, runs) the Q8/Q4 upgrade or `0a2d1c2` re-key of an installed Metal folder,
    /// on M3-or-newer GPUs only. `.background` never blocks the load: it returns at once, the upgrade runs on a
    /// utility queue, and at most one upgrade per folder is queued per process (other processes are kept out by
    /// the converter's `flock`).
    private func prepareQuantizedWeights(variant: String, modelDir: URL) {
        guard quantizedUpgrade != .off, CohereMetalAvailability.supportsQuantizedWeights else { return }
        let key = modelDir.standardizedFileURL.path
        let stagingName = Self.makeStagingName(prefix: ".staging-", folderName: modelDir.lastPathComponent)
        let stagingDir = modelDir.deletingLastPathComponent().appendingPathComponent(stagingName, isDirectory: true)
        let log = self.log
        switch quantizedUpgrade {
        case .off:
            return
        case .synchronous:
            Self.registerActiveStaging(stagingName)
            defer { Self.unregisterActiveStaging(stagingName) }
            Self.runQuantizedUpgrade(variant: variant, modelDir: modelDir, stagingDir: stagingDir, lockMode: .wait, log: log)
        case .background:
            guard Self.upgradesInFlight.withLock({ $0.insert(key).inserted }) else { return }
            Self.registerActiveStaging(stagingName)
            DispatchQueue.global(qos: .utility).async {
                defer {
                    Self.unregisterActiveStaging(stagingName)
                    _ = Self.upgradesInFlight.withLock { $0.remove(key) }
                }
                Self.runQuantizedUpgrade(variant: variant, modelDir: modelDir, stagingDir: stagingDir, lockMode: .skipIfBusy, log: log)
            }
        }
    }

    private nonisolated static func runQuantizedUpgrade(
        variant: String,
        modelDir: URL,
        stagingDir: URL,
        lockMode: CohereMetalModelConverter.UpgradeLockMode,
        log: AppLog
    ) {
        let weightsPath = modelDir.appendingPathComponent("weights.bin").path
        let beforeBytes = (try? FileManager.default.attributesOfItem(atPath: weightsPath)[.size] as? Int) ?? 0
        let start = ContinuousClock.now
        do {
            let outcome = try CohereMetalModelConverter.upgradeInstalledDirectory(
                modelDir,
                stagingDirectory: stagingDir,
                lockMode: lockMode
            )
            let elapsed = ContinuousClock.now - start
            let ms = Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
            switch outcome {
            case .quantized:
                let afterBytes = (try? FileManager.default.attributesOfItem(atPath: weightsPath)[.size] as? Int) ?? 0
                log.info(String(
                    format: "Upgraded Cohere '%@' Metal 4 weights to Q8/Q4 in %d ms (%.1f MiB -> %.1f MiB)",
                    variant, ms, Double(beforeBytes) / 1_048_576.0, Double(afterBytes) / 1_048_576.0
                ))
            case .rekeyed:
                log.info("Re-keyed Cohere '\(variant)' Q8/Q4 index to .i8/.q4 tensor names in \(ms) ms")
            case .busy:
                log.info("Cohere '\(variant)' Q8/Q4 upgrade is already running elsewhere; will retry on a later load")
            case .alreadyQuantized:
                break
            }
        } catch {
            log.warning("Cohere '\(variant)' Q8/Q4 upgrade skipped (keeping current weights): \(error.localizedDescription)")
        }
    }

    /// Pause-aware batch chunking capped at `<= 20.0 s` with `2.0 s` word-boundary holdback when
    /// continuous speech hits the 20 s cap without a pause (cutting raw PCM at `lastKept.endMs * 16`
    /// samples so words are never split mid-syllable).
    private func decodeBatchWithHoldback(
        samples: [Float],
        runner: any CohereWindowRunner,
        langKey: String
    ) throws -> [TimedTextPiece] {
        let sampleRate = 16_000
        let maxChunkSamples = 20 * sampleRate
        let minChunkSamples = 4 * sampleRate
        let holdbackMs = 2_000

        if samples.count <= maxChunkSamples {
            let result = try Self.transcribeGuardedWindow(
                runner: runner,
                audio: samples[...],
                langKey: langKey,
                offsetMs: 0,
                includeTiming: true
            )
            return result.words
        }

        var allWords: [TimedTextPiece] = []
        var cursor = 0

        while cursor < samples.count {
            try Task.checkCancellation()
            let remaining = samples.count - cursor
            if remaining <= maxChunkSamples {
                let slice = Array(samples[cursor..<samples.count])
                let offsetMs = cursor * 1_000 / sampleRate
                let result = try Self.transcribeGuardedWindow(
                    runner: runner,
                    audio: slice[...],
                    langKey: langKey,
                    offsetMs: offsetMs,
                    includeTiming: true
                )
                allWords.append(contentsOf: result.words)
                break
            }

            // Look for a natural energy pause between 10 s and 20 s into this window first.
            let windowEnd = cursor + maxChunkSamples
            if let pauseSample = Self.findNaturalPause(
                in: samples,
                searchStart: cursor + max(minChunkSamples, 10 * sampleRate),
                searchEnd: windowEnd
            ), (samples.count - pauseSample) >= minChunkSamples {
                let slice = Array(samples[cursor..<pauseSample])
                let offsetMs = cursor * 1_000 / sampleRate
                let result = try Self.transcribeGuardedWindow(
                    runner: runner,
                    audio: slice[...],
                    langKey: langKey,
                    offsetMs: offsetMs,
                    includeTiming: true
                )
                allWords.append(contentsOf: result.words)
                cursor = pauseSample
                continue
            }

            // Continuous speech hit 20 s without a pause: decode 20 s with 10 ms timing heads,
            // keep words ending `<= duration - 2.0 s`, and advance raw PCM to `lastKept.endMs * 16`.
            let slice = Array(samples[cursor..<windowEnd])
            let offsetMs = cursor * 1_000 / sampleRate
            let result = try Self.transcribeGuardedWindow(
                runner: runner,
                audio: slice[...],
                langKey: langKey,
                offsetMs: offsetMs,
                includeTiming: true
            )
            let cutoffAbsMs = offsetMs + (maxChunkSamples * 1_000 / sampleRate) - holdbackMs
            let kept = result.words.filter { $0.endMs <= cutoffAbsMs }
            if let lastKept = kept.last {
                allWords.append(contentsOf: kept)
                let nextCursor = max(cursor + sampleRate, (lastKept.endMs * sampleRate) / 1_000)
                cursor = min(samples.count, nextCursor)
            } else if !result.words.isEmpty {
                // Defensive safeguard: if every piece ran past the cutoff (e.g. a single unaligned
                // span), preserve the decoded text instead of silently dropping the 20 s window.
                allWords.append(contentsOf: result.words)
                cursor = windowEnd
            } else {
                // No speech recognized before cutoff: advance past all but the 2 s tail.
                cursor += maxChunkSamples - (holdbackMs * sampleRate / 1_000)
            }
        }
        return allWords
    }

    /// Finds the midpoint of the lowest-energy >= 360 ms quiet stretch inside `[searchStart, searchEnd]`,
    /// preferring pauses closer to `searchEnd` so chunks stay large (~14–20 s).
    private static func findNaturalPause(in samples: [Float], searchStart: Int, searchEnd: Int) -> Int? {
        let frame = 480 // 30 ms at 16 kHz
        guard searchEnd - searchStart >= frame * 16 else { return nil }
        let frameCount = (searchEnd - searchStart) / frame
        var energies = [Float](repeating: 0, count: frameCount)
        for i in 0..<frameCount {
            let base = searchStart + i * frame
            var meanSq: Float = 0
            samples.withUnsafeBufferPointer { buf in
                vDSP_measqv(buf.baseAddress!.advanced(by: base), 1, &meanSq, vDSP_Length(frame))
            }
            energies[i] = sqrt(meanSq)
        }
        let sorted = energies.sorted()
        let noiseFloor = sorted[min(sorted.count - 1, max(0, sorted.count / 10))]
        let quietThreshold = max(Float(0.008), noiseFloor * 2.5)
        let minPauseFrames = 12 // 360 ms

        var bestMidFrame: Int?
        var runStart: Int?
        for i in 0..<frameCount {
            if energies[i] <= quietThreshold {
                if runStart == nil { runStart = i }
            } else {
                if let start = runStart, (i - start) >= minPauseFrames {
                    bestMidFrame = (start + i) / 2
                }
                runStart = nil
            }
        }
        if let start = runStart, (frameCount - start) >= minPauseFrames {
            bestMidFrame = (start + frameCount) / 2
        }
        return bestMidFrame.map { searchStart + $0 * frame }
    }

    private static func resolveRemoteFileURL(baseURL: URL, relativePath: String) -> URL? {
        var url = baseURL
        for component in relativePath.split(separator: "/") {
            url.appendPathComponent(String(component))
        }
        return url
    }

    private static func installDirectoryAtomically(from stagingDir: URL, to targetDir: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: targetDir.path) {
            _ = try fm.replaceItemAt(targetDir, withItemAt: stagingDir)
        } else {
            try fm.moveItem(at: stagingDir, to: targetDir)
        }
    }

    private static func isHexDigest(_ value: String, length: Int) -> Bool {
        guard value.count == length else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "0" && scalar <= "9") || (scalar >= "a" && scalar <= "f") || (scalar >= "A" && scalar <= "F")
        }
    }

    private static func streamingSHA256Hex(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try autoreleasepool { try handle.read(upToCount: 1_048_576) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func streamingGitBlobSHA1Hex(fileURL: URL, byteCount: Int64) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        hasher.update(data: Data("blob \(byteCount)\0".utf8))
        while true {
            let chunk = try autoreleasepool { try handle.read(upToCount: 1_048_576) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Decodes any AVAudioFile-supported recording (`.aac`, `.m4a`, `.wav`, `.caf`) to 16 kHz mono Float32.
    static func loadAudioAs16kMonoFloat(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else {
            throw TranscriptionError.failed(reason: "Could not allocate 16 kHz PCM format.")
        }
        let sourceFormat = file.processingFormat
        if sourceFormat.sampleRate == 16_000,
           sourceFormat.channelCount == 1,
           sourceFormat.commonFormat == .pcmFormatFloat32 {
            let totalFrames = AVAudioFrameCount(max(0, file.length))
            guard totalFrames > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: totalFrames) else {
                return []
            }
            try file.read(into: buffer)
            guard let channel = buffer.floatChannelData?[0] else { return [] }
            return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }

        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw TranscriptionError.failed(reason: "Could not create audio converter for Cohere.")
        }
        converter.downmix = true

        let inputCapacity: AVAudioFrameCount = 16_384
        let outputCapacity: AVAudioFrameCount = 16_384
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: inputCapacity),
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
            throw TranscriptionError.failed(reason: "Could not allocate conversion buffers.")
        }

        var samples: [Float] = []
        if file.length > 0 {
            let est = Int(Double(file.length) * (16_000.0 / max(1.0, sourceFormat.sampleRate))) + 4_096
            samples.reserveCapacity(est)
        }

        var reachedEOF = false
        while true {
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
                if reachedEOF {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    inputBuffer.frameLength = 0
                    try file.read(into: inputBuffer)
                    if inputBuffer.frameLength == 0 {
                        reachedEOF = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return inputBuffer
                } catch {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
            }
            if let conversionError {
                throw TranscriptionError.failed(reason: "Audio resample failed: \(conversionError.localizedDescription)")
            }
            if outputBuffer.frameLength > 0, let ptr = outputBuffer.floatChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: Int(outputBuffer.frameLength)))
            }
            if status == .endOfStream || status == .error {
                break
            }
        }
        return samples
    }
}

// MARK: - TranscriptionEngine Conformance

struct CohereTranscriptionEngine: TranscriptionEngine, Sendable {
    let modelVariant: String
    private let modelStore: CohereModelStore
    private let downloadProgressHandler: (@Sendable (String, Double) -> Void)?

    init(
        modelVariant: String,
        modelStore: CohereModelStore,
        downloadProgressHandler: (@Sendable (String, Double) -> Void)? = nil
    ) {
        self.modelVariant = modelVariant
        self.modelStore = modelStore
        self.downloadProgressHandler = downloadProgressHandler
    }

    var descriptor: TranscriptionEngineDescriptor {
        TranscriptionEngineDescriptor(
            id: CohereModelCatalog.engineID,
            displayName: "Cohere (\(CohereModelCatalog.shortName(for: modelVariant)))",
            kind: .inProcessModel,
            supportsOffline: true,
            supportsAutomaticLanguageDetection: true
        )
    }

    func isAvailable() async -> Bool {
        true
    }

    func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?
    ) async throws -> Transcript {
        try await transcribe(recordingId: recordingId, audioURL: audioURL, locale: locale, diarizedTurns: nil)
    }

    func transcribe(
        recordingId: UUID,
        audioURL: URL,
        locale: Locale?,
        diarizedTurns: [DiarizedTurn]?
    ) async throws -> Transcript {
        try await modelStore.transcribe(
            recordingId: recordingId,
            audioURL: audioURL,
            locale: locale,
            variant: modelVariant,
            diarizedTurns: diarizedTurns,
            downloadProgressHandler: downloadProgressHandler
        )
    }
}
#endif
