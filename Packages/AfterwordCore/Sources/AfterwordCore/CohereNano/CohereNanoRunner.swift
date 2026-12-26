#if os(iOS) || os(macOS)
import Foundation

/// Also compiled on macOS (with `CohereNanoFrontend`) so `swift test` covers the frontend; only
/// iOS runs the model.
public enum CohereNanoRunnerError: Error, LocalizedError, Equatable {
    case invalidResourceSize(String)
    case invalidTokenizer
    case invalidModelShape
    case invalidAudio
    case nonFiniteLogits
    case missingOutput(String)

    public var errorDescription: String? {
        switch self {
        case .invalidResourceSize(let name): "Cohere Nano's files are damaged (\(name))."
        case .invalidTokenizer: "Cohere Nano's vocabulary couldn't be read."
        case .invalidModelShape: "Cohere Nano's model has an unexpected layout."
        case .invalidAudio: "Couldn't read the recording."
        case .nonFiniteLogits: "Cohere Nano produced an invalid result."
        case .missingOutput(let name): "Cohere Nano didn't return a result (\(name))."
        }
    }
}

/// Token log-probability summary from greedy Cohere Nano decoding (all values <= 0; 0 = certain).
public struct CohereNanoConfidence: Equatable, Sendable {
    public var minLogProb: Double
    public var meanLogProb: Double
    public var tokenCount: Int

    public init(minLogProb: Double, meanLogProb: Double, tokenCount: Int) {
        self.minLogProb = minLogProb
        self.meanLogProb = meanLogProb
        self.tokenCount = tokenCount
    }
}

/// A Cohere Nano transcript paired with its token confidence summary (nil when empty).
public struct CohereNanoTranscript: Equatable, Sendable {
    public var text: String
    public var confidence: CohereNanoConfidence?

    public init(text: String, confidence: CohereNanoConfidence? = nil) {
        self.text = text
        self.confidence = confidence
    }
}
#endif

#if os(iOS)
@preconcurrency import CoreML
import Foundation

/// Core ML runtime for Cohere Transcribe 2.0 Nano's 35 s `int8` encoder and external-embedding
/// decoder (adapted from anomalyco/hex's `CohereNanoRuntime`, MIT). Runs only on
/// `.cpuAndNeuralEngine` (never `.all`: GPU copies spike memory in the app and the keyboard),
/// memory-maps the `int8` token embedding table, makes no network request and compiles nothing,
/// and drops each chunk's buffers after it, so its idle footprint stays small. Greedy decoding,
/// English only (Afterword dictates English).
///
/// The same runtime the Afterword keyboard and the app's warm session use; other apps load the
/// shared-speech copy (`SharedSpeechExport.installedCohereNano(in:)`). Callers serialize
/// `transcribe` calls on one instance and keep them off the main thread.
public final class CohereNanoRunner: @unchecked Sendable {
    static let tMel = 3504
    static let tEnc = 438
    static let melBins = 128
    static let vocabSize = 16_384
    static let embedDim = 1024
    static let decoderLayers = 4
    static let kvHeads = 4
    static let crossHeads = 8
    static let headDim = 128
    static let maxDecodeTokens = 256
    static let eosTokenID = 3
    /// `[▁, <|startofcontext|>, <|startoftranscript|>, <|pnc|>, <|clean| or <|verbatim|>]`,
    /// then the language. Matches Mac Metal 4 Cohere (`222` `<|clean|>` by default; `221`
    /// `<|verbatim|>` only when the user chose Verbatim style so whispered breath noises don't
    /// decode as "uh" / "um").
    static let verbatimModeTokenID: Int32 = 221
    static let cleanModeTokenID: Int32 = 222
    static func promptPrefix(verbatim: Bool = false) -> [Int32] {
        [13764, 7, 4, 5, verbatim ? verbatimModeTokenID : cleanModeTokenID]
    }
    /// `<|en|>`: the decoder's prompt token for English.
    public static let englishTokenID: Int32 = 62
    /// A chunk stops if greedy decoding emits the same token more than 16 times in a row.
    static let maxConsecutiveRepeat = 16
    private static let maskNegInf = Float16(-10_000.0)

    private let encoder: MLModel
    private let decoder: MLModel
    private let embedTokensData: Data
    private let embedScalesData: Data
    private let ropeCosData: Data
    private let ropeSinData: Data
    private let melFiltersTransposed: [Float]
    private let tokenizer: CohereNanoTokenizer

    /// Loads both Core ML models (`.cpuAndNeuralEngine`) and memory-maps the sidecar files. The
    /// first load from a new path compiles for the Neural Engine (about 26 s on an iPhone Duo);
    /// later loads come from the OS cache in well under a second.
    public init(installed: CohereNanoModel.Installed) throws {
        try Task.checkCancellation()
        embedTokensData = try Self.mapFile(installed.embedTokens, expectedBytes: Self.vocabSize * Self.embedDim)
        embedScalesData = try Self.mapFile(installed.embedScales, expectedBytes: Self.vocabSize * MemoryLayout<Float16>.size)
        let ropeBytes = Self.maxDecodeTokens * Self.headDim * MemoryLayout<Float16>.size
        ropeCosData = try Self.mapFile(installed.ropeCos, expectedBytes: ropeBytes)
        ropeSinData = try Self.mapFile(installed.ropeSin, expectedBytes: ropeBytes)
        melFiltersTransposed = try CohereNanoFrontend.loadTransposedMelFilters(from: installed.melFilters)
        tokenizer = try CohereNanoTokenizer(contentsOf: installed.tokenizer, expectedVocabSize: Self.vocabSize)

        try Task.checkCancellation()
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        encoder = try MLModel(contentsOf: installed.encoder, configuration: config)

        try Task.checkCancellation()
        decoder = try MLModel(contentsOf: installed.decoder, configuration: config)

        guard Self.matchesShape(encoder, input: "mel", expected: [1, Self.tMel, Self.melBins]),
              Self.matchesShape(decoder, input: "token_embed", expected: [1, 1, Self.embedDim]),
              Self.matchesShape(decoder, input: "cross_k", expected: [Self.decoderLayers, Self.crossHeads, Self.tEnc, Self.headDim]) else {
            throw CohereNanoRunnerError.invalidModelShape
        }
    }

    /// Transcribes any recording `AVAudioFile` reads, split at quiet points into 35 s windows.
    /// The windows stream from the file one at a time (`CohereNanoFrontend.forEachChunk`), so a
    /// recording of any length holds about one window of audio (2.5 MB) and memory stays flat
    /// across a multi-minute dictation. Silent windows give nothing, a silent recording "".
    public func transcribe(audioURL: URL, languageTokenID: Int32 = englishTokenID, verbatim: Bool = false) throws -> String {
        try transcribeWithConfidence(audioURL: audioURL, languageTokenID: languageTokenID, verbatim: verbatim).text
    }

    /// Like `transcribe(audioURL:...)`, also returning per-token greedy log-probability confidence.
    public func transcribeWithConfidence(
        audioURL: URL, languageTokenID: Int32 = englishTokenID, verbatim: Bool = false
    ) throws -> CohereNanoTranscript {
        var parts: [String] = []
        var minLP = Double.infinity
        var sumLP = 0.0
        var tokenCount = 0
        try CohereNanoFrontend.forEachChunk(of: audioURL) { chunk in
            try Task.checkCancellation()
            guard !CohereNanoFrontend.isSilent(chunk) else { return }
            let result = try autoreleasepool {
                try transcribeChunk(chunk, languageTokenID: languageTokenID, verbatim: verbatim)
            }
            if !result.text.isEmpty { parts.append(result.text) }
            if let conf = result.confidence, conf.tokenCount > 0 {
                minLP = min(minLP, conf.minLogProb)
                sumLP += conf.meanLogProb * Double(conf.tokenCount)
                tokenCount += conf.tokenCount
            }
        }
        let confidence = tokenCount > 0
            ? CohereNanoConfidence(minLogProb: minLP, meanLogProb: sumLP / Double(tokenCount), tokenCount: tokenCount)
            : nil
        return CohereNanoTranscript(text: CohereNanoFrontend.joinTranscripts(parts), confidence: confidence)
    }

    /// Transcribes 16 kHz mono samples; silence (and silent chunks) give "".
    public func transcribe(samples: [Float], languageTokenID: Int32 = englishTokenID, verbatim: Bool = false) throws -> String {
        guard !CohereNanoFrontend.isSilent(samples[...]) else { return "" }
        var parts: [String] = []
        for chunk in CohereNanoFrontend.splitChunks(samples) {
            try Task.checkCancellation()
            guard !CohereNanoFrontend.isSilent(chunk) else { continue }
            let result = try autoreleasepool {
                try transcribeChunk(chunk, languageTokenID: languageTokenID, verbatim: verbatim)
            }
            if !result.text.isEmpty { parts.append(result.text) }
        }
        return CohereNanoFrontend.joinTranscripts(parts)
    }

    private func transcribeChunk(_ samples: ArraySlice<Float>, languageTokenID: Int32, verbatim: Bool) throws -> CohereNanoTranscript {
        let (melF32, validMel) = CohereNanoFrontend.extractMel(samples: samples, melFiltersTransposed: melFiltersTransposed)
        guard validMel > 0 else { return CohereNanoTranscript(text: "") }

        let melArr = try MLMultiArray(shape: [1, NSNumber(value: Self.tMel), NSNumber(value: Self.melBins)], dataType: .float16)
        let m1Arr = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.tMel / 2), 1], dataType: .float16)
        let m2Arr = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.tMel / 4), 1], dataType: .float16)
        let m3Arr = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.tMel / 8), 1], dataType: .float16)
        let emArr = try MLMultiArray(shape: [1, NSNumber(value: Self.tEnc)], dataType: .float16)

        let melPtr = melArr.dataPointer.bindMemory(to: Float16.self, capacity: Self.tMel * Self.melBins)
        memset(melPtr, 0, Self.tMel * Self.melBins * MemoryLayout<Float16>.size)
        for i in 0..<(validMel * Self.melBins) {
            melPtr[i] = Float16(melF32[i])
        }

        let (l1, l2, l3) = CohereNanoFrontend.subsamplingStepLens(validMel)
        Self.fillBinaryMask(m1Arr, count: Self.tMel / 2, valid: l1)
        Self.fillBinaryMask(m2Arr, count: Self.tMel / 4, valid: l2)
        Self.fillBinaryMask(m3Arr, count: Self.tMel / 8, valid: l3)
        Self.fillBinaryMask(emArr, count: Self.tEnc, valid: l3)

        let encProvider = try MLDictionaryFeatureProvider(dictionary: [
            "mel": MLFeatureValue(multiArray: melArr),
            "sub_mask1": MLFeatureValue(multiArray: m1Arr),
            "sub_mask2": MLFeatureValue(multiArray: m2Arr),
            "sub_mask3": MLFeatureValue(multiArray: m3Arr),
            "enc_mask": MLFeatureValue(multiArray: emArr),
        ])
        let encOut = try encoder.prediction(from: encProvider)
        guard let srcCK = encOut.featureValue(for: "cross_k")?.multiArrayValue,
              let srcCV = encOut.featureValue(for: "cross_v")?.multiArrayValue else {
            throw CohereNanoRunnerError.missingOutput("cross_kv")
        }

        let crossShape = [Self.decoderLayers, Self.crossHeads, Self.tEnc, Self.headDim].map { NSNumber(value: $0) }
        let ckArr = try MLMultiArray(shape: crossShape, dataType: .float16)
        let cvArr = try MLMultiArray(shape: crossShape, dataType: .float16)
        Self.copyFloat16(from: srcCK, to: ckArr)
        Self.copyFloat16(from: srcCV, to: cvArr)

        let cbArr = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.tEnc)], dataType: .float16)
        let cbPtr = cbArr.dataPointer.bindMemory(to: Float16.self, capacity: Self.tEnc)
        for i in 0..<Self.tEnc {
            cbPtr[i] = i < l3 ? Float16(0.0) : Self.maskNegInf
        }

        let cacheShape = [Self.decoderLayers, Self.kvHeads, Self.maxDecodeTokens, Self.headDim].map { NSNumber(value: $0) }
        let skArr = try MLMultiArray(shape: cacheShape, dataType: .float16)
        let svArr = try MLMultiArray(shape: cacheShape, dataType: .float16)
        let cacheCount = Self.decoderLayers * Self.kvHeads * Self.maxDecodeTokens * Self.headDim
        let skPtr = skArr.dataPointer.bindMemory(to: Float16.self, capacity: cacheCount)
        let svPtr = svArr.dataPointer.bindMemory(to: Float16.self, capacity: cacheCount)
        memset(skPtr, 0, cacheCount * MemoryLayout<Float16>.size)
        memset(svPtr, 0, cacheCount * MemoryLayout<Float16>.size)

        let tokEmbArr = try MLMultiArray(shape: [1, 1, NSNumber(value: Self.embedDim)], dataType: .float16)
        let cosArr = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.headDim)], dataType: .float16)
        let sinArr = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.headDim)], dataType: .float16)
        let sbArr = try MLMultiArray(shape: [1, 1, 1, NSNumber(value: Self.maxDecodeTokens + 1)], dataType: .float16)

        let tokEmbPtr = tokEmbArr.dataPointer.bindMemory(to: Float16.self, capacity: Self.embedDim)
        let cosPtr = cosArr.dataPointer.bindMemory(to: Float16.self, capacity: Self.headDim)
        let sinPtr = sinArr.dataPointer.bindMemory(to: Float16.self, capacity: Self.headDim)
        let sbPtr = sbArr.dataPointer.bindMemory(to: Float16.self, capacity: Self.maxDecodeTokens + 1)

        let decProvider = try MLDictionaryFeatureProvider(dictionary: [
            "token_embed": MLFeatureValue(multiArray: tokEmbArr),
            "rope_cos": MLFeatureValue(multiArray: cosArr),
            "rope_sin": MLFeatureValue(multiArray: sinArr),
            "self_k_cache": MLFeatureValue(multiArray: skArr),
            "self_v_cache": MLFeatureValue(multiArray: svArr),
            "self_attn_bias": MLFeatureValue(multiArray: sbArr),
            "cross_k": MLFeatureValue(multiArray: ckArr),
            "cross_v": MLFeatureValue(multiArray: cvArr),
            "cross_attn_bias": MLFeatureValue(multiArray: cbArr),
        ])

        func runStep(tokenID: Int, step: Int) throws -> MLMultiArray {
            guard tokenID >= 0 && tokenID < Self.vocabSize else {
                throw CohereNanoRunnerError.nonFiniteLogits
            }
            fillTokenEmbedding(tokenID: tokenID, into: tokEmbPtr)
            let ropeByteOffset = step * Self.headDim * MemoryLayout<Float16>.size
            let ropeBytes = Self.headDim * MemoryLayout<Float16>.size
            ropeCosData.withUnsafeBytes { raw in
                _ = memcpy(cosPtr, raw.baseAddress!.advanced(by: ropeByteOffset), ropeBytes)
            }
            ropeSinData.withUnsafeBytes { raw in
                _ = memcpy(sinPtr, raw.baseAddress!.advanced(by: ropeByteOffset), ropeBytes)
            }
            for i in 0..<Self.maxDecodeTokens {
                sbPtr[i] = i < step ? Float16(0.0) : Self.maskNegInf
            }
            sbPtr[Self.maxDecodeTokens] = Float16(0.0)

            let decOut = try decoder.prediction(from: decProvider)
            guard let nkArr = decOut.featureValue(for: "new_self_k")?.multiArrayValue,
                  let nvArr = decOut.featureValue(for: "new_self_v")?.multiArrayValue,
                  let logits = decOut.featureValue(for: "logits")?.multiArrayValue else {
                throw CohereNanoRunnerError.missingOutput("decoder")
            }
            Self.scatterSelfKV(from: nkArr, into: skPtr, step: step)
            Self.scatterSelfKV(from: nvArr, into: svPtr, step: step)
            return logits
        }

        let prompt = Self.promptPrefix(verbatim: verbatim) + [languageTokenID]
        var lastLogits: MLMultiArray?
        for (step, tokenID) in prompt.enumerated() {
            lastLogits = try runStep(tokenID: Int(tokenID), step: step)
        }
        guard let initialLogits = lastLogits else { return CohereNanoTranscript(text: "") }

        var generated: [Int] = []
        generated.reserveCapacity(64)
        var minLP = Double.infinity
        var sumLP = 0.0
        var next = try Self.argmaxFiniteWithLogProb(initialLogits)
        var step = prompt.count
        var prevToken = -1
        var repeatCount = 0

        while next.index != Self.eosTokenID {
            if next.index == prevToken {
                repeatCount += 1
                if repeatCount > Self.maxConsecutiveRepeat { break }
            } else {
                prevToken = next.index
                repeatCount = 1
            }
            generated.append(next.index)
            minLP = min(minLP, next.logProb)
            sumLP += next.logProb
            guard step < Self.maxDecodeTokens else { break }
            let logits = try runStep(tokenID: next.index, step: step)
            next = try Self.argmaxFiniteWithLogProb(logits)
            step += 1
        }
        let confidence = generated.isEmpty
            ? nil
            : CohereNanoConfidence(minLogProb: minLP, meanLogProb: sumLP / Double(generated.count), tokenCount: generated.count)
        return CohereNanoTranscript(text: tokenizer.decode(generated), confidence: confidence)
    }

    /// Reads one 1,024-byte row of the memory-mapped `int8` table and dequantizes it with its
    /// `fp16` scale.
    private func fillTokenEmbedding(tokenID: Int, into dest: UnsafeMutablePointer<Float16>) {
        let scale: Float = embedScalesData.withUnsafeBytes { raw in
            Float(raw.bindMemory(to: Float16.self)[tokenID])
        }
        embedTokensData.withUnsafeBytes { raw in
            let row = raw.baseAddress!
                .advanced(by: tokenID * Self.embedDim)
                .assumingMemoryBound(to: Int8.self)
            for j in 0..<Self.embedDim {
                dest[j] = Float16(Float(row[j]) * scale)
            }
        }
    }

    private static func fillBinaryMask(_ array: MLMultiArray, count: Int, valid: Int) {
        let ptr = array.dataPointer.bindMemory(to: Float16.self, capacity: count)
        for i in 0..<count {
            ptr[i] = i < valid ? Float16(1.0) : Float16(0.0)
        }
    }

    private static func isCompact(_ array: MLMultiArray) -> Bool {
        let shape = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        guard shape.count == strides.count else { return false }
        var expected = 1
        for i in stride(from: shape.count - 1, through: 0, by: -1) {
            if shape[i] > 1 && strides[i] != expected { return false }
            expected *= shape[i]
        }
        return true
    }

    private static func copyFloat16(from src: MLMultiArray, to dst: MLMultiArray) {
        let count = dst.count
        let dstPtr = dst.dataPointer.bindMemory(to: Float16.self, capacity: count)
        if src.dataType == .float16 && isCompact(src) && isCompact(dst) {
            memcpy(dstPtr, src.dataPointer, count * MemoryLayout<Float16>.size)
            return
        }
        let s = src.strides.map(\.intValue)
        let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: src.count)
        var outIdx = 0
        for l in 0..<decoderLayers {
            for h in 0..<crossHeads {
                for t in 0..<tEnc {
                    let base = l * s[0] + h * s[1] + t * s[2]
                    for d in 0..<headDim {
                        dstPtr[outIdx] = srcPtr[base + d * s[3]]
                        outIdx += 1
                    }
                }
            }
        }
    }

    private static func scatterSelfKV(from src: MLMultiArray, into dst: UnsafeMutablePointer<Float16>, step: Int) {
        let rowBytes = headDim * MemoryLayout<Float16>.size
        let layerHeads = decoderLayers * kvHeads
        if src.dataType == .float16 && isCompact(src) {
            let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: layerHeads * headDim)
            for lh in 0..<layerHeads {
                memcpy(dst + (lh * maxDecodeTokens + step) * headDim, srcPtr + lh * headDim, rowBytes)
            }
            return
        }
        let s = src.strides.map(\.intValue)
        let srcPtr = src.dataPointer.bindMemory(to: Float16.self, capacity: src.count)
        for l in 0..<decoderLayers {
            for h in 0..<kvHeads {
                let dstRow = dst + ((l * kvHeads + h) * maxDecodeTokens + step) * headDim
                let base = l * s[0] + h * s[1]
                for d in 0..<headDim {
                    dstRow[d] = srcPtr[base + d * s[3]]
                }
            }
        }
    }

    private static func argmaxFiniteWithLogProb(_ logits: MLMultiArray) throws -> (index: Int, logProb: Double) {
        let n = logits.count
        guard n > 0 else { throw CohereNanoRunnerError.nonFiniteLogits }
        let stride = logits.strides.last?.intValue ?? 1
        var bestIdx = 0
        var bestVal = -Float.infinity
        var sumExp: Double = 0
        switch logits.dataType {
        case .float16:
            let ptr = logits.dataPointer.bindMemory(to: Float16.self, capacity: n * stride)
            for i in 0..<n {
                let v = Float(ptr[i * stride])
                guard v.isFinite else { throw CohereNanoRunnerError.nonFiniteLogits }
                if v > bestVal {
                    bestVal = v
                    bestIdx = i
                }
            }
            let cutoff = bestVal - 20.0
            for i in 0..<n {
                let v = Float(ptr[i * stride])
                if v > cutoff { sumExp += exp(Double(v - bestVal)) }
            }
        case .float32:
            let ptr = logits.dataPointer.bindMemory(to: Float.self, capacity: n * stride)
            for i in 0..<n {
                let v = ptr[i * stride]
                guard v.isFinite else { throw CohereNanoRunnerError.nonFiniteLogits }
                if v > bestVal {
                    bestVal = v
                    bestIdx = i
                }
            }
            let cutoff = bestVal - 20.0
            for i in 0..<n {
                let v = ptr[i * stride]
                if v > cutoff { sumExp += exp(Double(v - bestVal)) }
            }
        default:
            throw CohereNanoRunnerError.invalidModelShape
        }
        let logProb = sumExp > 0 ? -log(sumExp) : 0.0
        return (bestIdx, logProb)
    }

    private static func mapFile(_ url: URL, expectedBytes: Int) throws -> Data {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count == expectedBytes else {
            throw CohereNanoRunnerError.invalidResourceSize(url.lastPathComponent)
        }
        return data
    }

    private static func matchesShape(_ model: MLModel, input name: String, expected: [Int]) -> Bool {
        guard let shape = model.modelDescription.inputDescriptionsByName[name]?.multiArrayConstraint?.shape else {
            return false
        }
        return shape.map(\.intValue) == expected
    }
}
#endif
