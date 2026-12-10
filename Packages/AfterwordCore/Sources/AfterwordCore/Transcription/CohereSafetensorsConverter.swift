import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

// MARK: - Mel Filterbank & Window

/// Pure-Swift Slaney mel filterbank and Hann window matching HuggingFace's
/// `CohereAsrFeatureExtractor` (`norm="slaney"`, `mel_scale="slaney"`, `periodic=False`).
public enum CohereMelFilterbank {
    /// Generates the `[numMels, nFFT/2 + 1]` row-major FP32 Slaney mel filterbank.
    public static func slaney(
        sampleRate: Int = 16_000,
        nFFT: Int = 512,
        numMels: Int = 128,
        minFrequency: Double = 0.0,
        maxFrequency: Double? = nil
    ) -> [Float] {
        let numBins = nFFT / 2 + 1
        let maxFreq = maxFrequency ?? Double(sampleRate) / 2.0

        func hzToMel(_ freq: Double) -> Double {
            let minLogHz = 1000.0
            let minLogMel = 15.0
            let logStep = 27.0 / log(6.4)
            if freq >= minLogHz {
                return minLogMel + log(freq / minLogHz) * logStep
            }
            return 3.0 * freq / 200.0
        }

        func melToHz(_ mel: Double) -> Double {
            let minLogHz = 1000.0
            let minLogMel = 15.0
            let logStep = log(6.4) / 27.0
            if mel >= minLogMel {
                return minLogHz * exp(logStep * (mel - minLogMel))
            }
            return 200.0 * mel / 3.0
        }

        let melMin = hzToMel(minFrequency)
        let melMax = hzToMel(maxFreq)
        let filterCount = numMels + 2
        var filterFreqs = [Double](repeating: 0, count: filterCount)
        for i in 0..<filterCount {
            let t = Double(i) / Double(filterCount - 1)
            filterFreqs[i] = melToHz(melMin + (melMax - melMin) * t)
        }

        var fftFreqs = [Double](repeating: 0, count: numBins)
        let nyquist = Double(sampleRate / 2)
        for b in 0..<numBins {
            fftFreqs[b] = nyquist * Double(b) / Double(numBins - 1)
        }

        // Row-major [numMels, numBins], matching `mel_filter_bank(...).T`.
        var out = [Float](repeating: 0, count: numMels * numBins)
        for m in 0..<numMels {
            let fLeft = filterFreqs[m]
            let fCenter = filterFreqs[m + 1]
            let fRight = filterFreqs[m + 2]
            let downDenom = fCenter - fLeft
            let upDenom = fRight - fCenter
            let enorm = Float(2.0 / (fRight - fLeft))
            for b in 0..<numBins {
                let f = fftFreqs[b]
                let lower = downDenom > 0 ? (f - fLeft) / downDenom : 0
                let upper = upDenom > 0 ? (fRight - f) / upDenom : 0
                let tri = Float(max(0.0, min(lower, upper)))
                out[m * numBins + b] = tri * enorm
            }
        }
        return out
    }

    /// Generates a symmetric (`periodic=False`) Hann window matching `torch.hann_window(length, periodic=False)`.
    public static func hannWindow(length: Int = 400) -> [Float] {
        guard length > 1 else { return length == 1 ? [1.0] : [] }
        let denom = Double(length - 1)
        return (0..<length).map { i in
            Float(0.5 * (1.0 - cos(2.0 * Double.pi * Double(i) / denom)))
        }
    }
}

// MARK: - Safetensors Reader

/// Zero-copy memory-mapped reader for HuggingFace `.safetensors` files (`BF16`, `F16`, `F32`).
public final class SafetensorsFile: @unchecked Sendable {
    public static let maxHeaderBytes: UInt64 = 64 * 1024 * 1024

    public enum SafetensorsError: Error, LocalizedError, Equatable, Sendable {
        case truncatedHeader
        case headerTooLarge(UInt64)
        case invalidHeaderJSON(String)
        case missingTensor(String)
        case unsupportedDType(String, String)
        case outOfBounds(String)

        public var errorDescription: String? {
            switch self {
            case .truncatedHeader: "Safetensors file header is truncated."
            case .headerTooLarge(let bytes): "Safetensors header length (\(bytes) bytes) exceeds limit."
            case .invalidHeaderJSON(let detail): "Invalid safetensors header JSON: \(detail)"
            case .missingTensor(let name): "Missing tensor '\(name)' in safetensors file."
            case .unsupportedDType(let name, let dtype): "Unsupported dtype '\(dtype)' for tensor '\(name)'."
            case .outOfBounds(let name): "Tensor '\(name)' byte offsets exceed safetensors file length."
            }
        }
    }

    public struct TensorMeta: Sendable, Equatable {
        public let dtype: String
        public let shape: [Int]
        public let startOffset: Int
        public let endOffset: Int
        public let elementCount: Int
    }

    private let data: Data
    private let dataBaseOffset: Int
    public let tensors: [String: TensorMeta]

    public init(url: URL) throws {
        let mapped = try Data(contentsOf: url, options: .mappedIfSafe)
        guard mapped.count >= 8 else { throw SafetensorsError.truncatedHeader }
        let headerLen = mapped.withUnsafeBytes { raw -> UInt64 in
            var v: UInt64 = 0
            withUnsafeMutableBytes(of: &v) { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(start: raw.baseAddress, count: 8))
            }
            return UInt64(littleEndian: v)
        }
        guard headerLen <= Self.maxHeaderBytes else { throw SafetensorsError.headerTooLarge(headerLen) }
        guard headerLen <= UInt64(mapped.count - 8) else { throw SafetensorsError.truncatedHeader }
        let headerEnd = 8 + Int(headerLen)
        let headerData = mapped.subdata(in: 8..<headerEnd)
        guard let rawObj = try JSONSerialization.jsonObject(with: headerData) as? [String: Any] else {
            throw SafetensorsError.invalidHeaderJSON("top-level JSON is not an object")
        }

        var parsed: [String: TensorMeta] = [:]
        parsed.reserveCapacity(rawObj.count)
        let payloadLength = mapped.count - headerEnd
        for (key, value) in rawObj {
            if key == "__metadata__" { continue }
            guard let dict = value as? [String: Any],
                  let dtype = dict["dtype"] as? String,
                  let shape = dict["shape"] as? [Int],
                  let offsets = dict["data_offsets"] as? [Int],
                  offsets.count == 2 else {
                throw SafetensorsError.invalidHeaderJSON("malformed entry '\(key)'")
            }
            var count = 1
            for dim in shape {
                guard dim >= 0 else {
                    throw SafetensorsError.invalidHeaderJSON("negative dimension in '\(key)'")
                }
                let (next, overflow) = count.multipliedReportingOverflow(by: dim)
                guard !overflow else {
                    throw SafetensorsError.invalidHeaderJSON("shape element count overflow in '\(key)'")
                }
                count = next
            }
            let start = offsets[0]
            let end = offsets[1]
            guard start >= 0, end >= start, end <= payloadLength else {
                throw SafetensorsError.outOfBounds(key)
            }
            parsed[key] = TensorMeta(
                dtype: dtype,
                shape: shape,
                startOffset: start,
                endOffset: end,
                elementCount: count
            )
        }

        self.data = mapped
        self.dataBaseOffset = headerEnd
        self.tensors = parsed
    }

    public func contains(_ name: String) -> Bool {
        tensors[name] != nil
    }

    public func meta(_ name: String) throws -> TensorMeta {
        guard let m = tensors[name] else { throw SafetensorsError.missingTensor(name) }
        return m
    }

    public func readFloats(_ name: String) throws -> [Float] {
        let m = try meta(name)
        let count = m.elementCount
        let byteCount = m.endOffset - m.startOffset
        let elemBytes: Int
        switch m.dtype {
        case "BF16", "F16": elemBytes = 2
        case "F32": elemBytes = 4
        default: throw SafetensorsError.unsupportedDType(name, m.dtype)
        }
        let (expectedBytes, byteOverflow) = count.multipliedReportingOverflow(by: elemBytes)
        guard !byteOverflow, byteCount == expectedBytes else {
            throw SafetensorsError.outOfBounds(name)
        }
        var out = [Float](repeating: 0, count: count)
        let absStart = dataBaseOffset + m.startOffset

        switch m.dtype {
        case "BF16":
            data.withUnsafeBytes { raw in
                let srcBase = raw.baseAddress!.advanced(by: absStart)
                out.withUnsafeMutableBytes { dstRaw in
                    let dstU32 = dstRaw.bindMemory(to: UInt32.self)
                    if Int(bitPattern: srcBase) % 2 == 0 {
                        let srcU16 = UnsafeBufferPointer(
                            start: srcBase.assumingMemoryBound(to: UInt16.self),
                            count: count
                        )
                        for i in 0..<count {
                            dstU32[i] = UInt32(UInt16(littleEndian: srcU16[i])) << 16
                        }
                    } else {
                        let srcU8 = srcBase.assumingMemoryBound(to: UInt8.self)
                        for i in 0..<count {
                            let lo = UInt32(srcU8[i * 2])
                            let hi = UInt32(srcU8[i * 2 + 1])
                            dstU32[i] = (lo | (hi << 8)) << 16
                        }
                    }
                }
            }
        case "F32":
            data.withUnsafeBytes { raw in
                let src = raw.baseAddress!.advanced(by: absStart)
                out.withUnsafeMutableBytes { dst in
                    dst.copyMemory(from: UnsafeRawBufferPointer(start: src, count: byteCount))
                }
            }
        case "F16":
            data.withUnsafeBytes { raw in
                let src = raw.baseAddress!.advanced(by: absStart).assumingMemoryBound(to: UInt8.self)
                out.withUnsafeMutableBufferPointer { dst in
                    for i in 0..<count {
                        let bits = UInt16(src[i * 2]) | (UInt16(src[i * 2 + 1]) << 8)
                        dst[i] = CohereMetalModelConverter.float16BitsToFloat(bits)
                    }
                }
            }
        default:
            throw SafetensorsError.unsupportedDType(name, m.dtype)
        }
        return out
    }
}

// MARK: - Metal 4 Index Schema

/// Serializable index and model metadata emitted by `CohereMetalModelConverter` (`index.json`).
public struct CohereMetalIndex: Codable, Sendable, Equatable {
    public struct MelConfig: Codable, Sendable, Equatable {
        public let n_fft: Int
        public let hop: Int
        public let win: Int
        public let bins: Int
        public let preemphasis: Double
        public let log_guard: Double
        public let norm_eps: Double
        public let max_clip_s: Double
        public let overlap_s: Double
        public let min_energy_window: Int
    }

    public struct EncoderConfig: Codable, Sendable, Equatable {
        public let layers: Int
        public let dim: Int
        public let heads: Int
        public let ffn: Int
        public let conv_kernel: Int
        public let eps: Double
        public let rope_theta: Double
    }

    public struct DecoderConfig: Codable, Sendable, Equatable {
        public let layers: Int
        public let dim: Int
        public let heads: Int
        public let kv_heads: Int
        public let head_dim: Int
        public let ffn: Int
        public let vocab: Int
        public let eps: Double
        public let rope_theta: Double
        public let max_positions: Int
    }

    public struct AlignmentConfig: Codable, Sendable, Equatable {
        public let timestamp_layer: Int
        public let boundary_layer: Int
        public let ctc_classes: Int
        public let blank: Int
        public let hidden_size: Int
        public let kernel_size: Int
        public let dilations: [Int]
        public let boundary_window_frames: Int
        public let boundary_min_duration_frames: Int
    }

    public struct TokensConfig: Codable, Sendable, Equatable {
        public let prompt_prefix: [Int]
        public let languages: [String: Int]
        public let modes: [String: Int]
    }

    public struct Config: Codable, Sendable, Equatable {
        public let model: String
        public let mel: MelConfig
        public let encoder: EncoderConfig
        public let decoder: DecoderConfig
        public let alignment: AlignmentConfig?
        public let eos: Int
        public let max_length: Int
        public let tokens: TokensConfig
    }

    public struct TensorEntry: Codable, Sendable, Equatable {
        public let offset: Int
        public let shape: [Int]
        public let dtype: String
    }

    public let format_version: Int
    public let config: Config
    public let tensors: [String: TensorEntry]
}

// MARK: - Pure-Swift Cohere Safetensors → Metal 4 Converter

/// Pure-Swift converter transforming an official HuggingFace `CohereLabs/cohere-transcribe-2.0`
/// or `cohere-transcribe-2.0-nano` directory (`model.safetensors`, `config.json`, `processor_config.json`,
/// `tokenizer.json`, `alignment_tokenizer/tokenizer.json`) into page-aligned Metal 4 weight files
/// (`weights.bin`, `index.json`, `vocab.json`, `ctc_vocab.json`) with zero Python dependency.
public enum CohereMetalModelConverter {
    public static let currentFormatVersion = 2
    public static let pageAlignment = 16_384
    public static let requiredOutputFiles = ["weights.bin", "index.json", "vocab.json", "ctc_vocab.json"]

    /// Weight precision for Metal 4 `weights.bin` exports.
    /// `.q8q4` quantizes Conformer encoder linear weights to per-row symmetric INT8 (`i8` + `.s` `f32`)
    /// and decoder linear weights + output head to group-32 4-bit (`q4` + `.s` `f16`), cutting Cohere 2B
    /// on disk and in unified RAM from ~4.1 GiB to ~2.1 GiB with zero measured WER loss across 545 clips.
    public enum QuantizationMode: String, Sendable, Equatable {
        case fp16
        case q8q4
    }

    public enum ConversionError: Error, LocalizedError, Sendable {
        case invalidConfig(String)
        case fp16Overflow(String)
        case shapeMismatch(String, expected: [Int], actual: [Int])
        case invalidTokenizer(String)

        public var errorDescription: String? {
            switch self {
            case .invalidConfig(let msg): "Invalid Cohere model config: \(msg)"
            case .fp16Overflow(let name): "Tensor '\(name)' overflows FP16."
            case .shapeMismatch(let name, let expected, let actual):
                "Tensor '\(name)' shape mismatch: expected \(expected), got \(actual)."
            case .invalidTokenizer(let msg): "Invalid Cohere tokenizer: \(msg)"
            }
        }
    }

    /// Converts a HuggingFace Cohere Transcribe 2.0 / 2.0 Nano snapshot directory into a Metal 4 directory.
    public static func convert(
        sourceDirectory: URL,
        outputDirectory: URL,
        modelID: String,
        quantization: QuantizationMode = .q8q4,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) throws -> CohereMetalIndex {
        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let rawConfig = try parseHFConfig(at: sourceDirectory.appendingPathComponent("config.json"))
        let procConfig = try parseProcessorConfig(at: sourceDirectory.appendingPathComponent("processor_config.json"))
        let maxLength = parseMaxLength(at: sourceDirectory.appendingPathComponent("generation_config.json")) ?? 512

        let (vocabPieces, specialIDs, tokensConfig) = try parseTokenizer(
            at: sourceDirectory.appendingPathComponent("tokenizer.json")
        )
        let alignmentTokenizerURL = sourceDirectory
            .appendingPathComponent("alignment_tokenizer", isDirectory: true)
            .appendingPathComponent("tokenizer.json")
        let (ctcVocab, ctcBlankID) = try parseAlignmentTokenizer(
            at: alignmentTokenizerURL,
            fallbackVocabSize: rawConfig.alignment?.vocab_size ?? 14_965
        )

        progressHandler?(0.05)

        let sf = try SafetensorsFile(url: sourceDirectory.appendingPathComponent("model.safetensors"))
        let encLayers = rawConfig.encoder_config.num_hidden_layers
        let encDim = rawConfig.encoder_config.hidden_size
        let encFFN = rawConfig.encoder_config.intermediate_size
        let decLayers = rawConfig.decoder_config.num_hidden_layers
        let decDim = rawConfig.decoder_config.hidden_size

        let weightsURL = outputDirectory.appendingPathComponent("weights.bin")
        fm.createFile(atPath: weightsURL.path, contents: nil)
        let fh = try FileHandle(forWritingTo: weightsURL)
        defer { try? fh.close() }

        var offset = 0
        var entries: [String: CohereMetalIndex.TensorEntry] = [:]
        let zeroPadChunk = Data(count: pageAlignment)

        func writeAligned(name: String, bytes: Data, shape: [Int], dtype: String) throws {
            let pad = (pageAlignment - (offset % pageAlignment)) % pageAlignment
            if pad > 0 {
                try fh.write(contentsOf: zeroPadChunk.prefix(pad))
                offset += pad
            }
            entries[name] = CohereMetalIndex.TensorEntry(offset: offset, shape: shape, dtype: dtype)
            try fh.write(contentsOf: bytes)
            offset += bytes.count
        }

        func putF32(_ name: String, _ values: [Float], shape: [Int]) throws {
            let bytes = values.withUnsafeBufferPointer { buf in
                Data(bytes: buf.baseAddress!, count: buf.count * MemoryLayout<Float>.size)
            }
            try writeAligned(name: name, bytes: bytes, shape: shape, dtype: "f32")
        }

        func putF16(_ name: String, _ values: [Float], shape: [Int]) throws {
            let count = values.count
            var halfBits = [UInt16](repeating: 0, count: count)
            #if canImport(Accelerate)
            if count > 0 {
                var maxAbs: Float = 0
                vDSP_maxmgv(values, 1, &maxAbs, vDSP_Length(count))
                guard maxAbs.isFinite, maxAbs <= 65_504.0 else {
                    throw ConversionError.fp16Overflow(name)
                }
                let status: vImage_Error = values.withUnsafeBufferPointer { src in
                    halfBits.withUnsafeMutableBufferPointer { dst in
                        var sBuf = vImage_Buffer(
                            data: UnsafeMutableRawPointer(mutating: src.baseAddress!),
                            height: 1,
                            width: vImagePixelCount(count),
                            rowBytes: count * MemoryLayout<Float>.size
                        )
                        var dBuf = vImage_Buffer(
                            data: UnsafeMutableRawPointer(dst.baseAddress!),
                            height: 1,
                            width: vImagePixelCount(count),
                            rowBytes: count * MemoryLayout<UInt16>.size
                        )
                        return vImageConvert_PlanarFtoPlanar16F(&sBuf, &dBuf, 0)
                    }
                }
                guard status == kvImageNoError else {
                    throw ConversionError.fp16Overflow(name)
                }
            }
            #else
            var overflowed = false
            values.withUnsafeBufferPointer { src in
                halfBits.withUnsafeMutableBufferPointer { dst in
                    guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                    for i in 0..<count {
                        let v = s[i]
                        if !v.isFinite || abs(v) > 65_504.0 {
                            overflowed = true
                            return
                        }
                        d[i] = Self.floatToFloat16Bits(v)
                    }
                }
            }
            if overflowed {
                throw ConversionError.fp16Overflow(name)
            }
            #endif
            let bytes = halfBits.withUnsafeBufferPointer { buf in
                Data(bytes: buf.baseAddress!, count: buf.count * MemoryLayout<UInt16>.size)
            }
            try writeAligned(name: name, bytes: bytes, shape: shape, dtype: "f16")
        }

        func putI8(_ name: String, _ values: [Float], shape: [Int]) throws {
            guard shape.count == 2 else {
                throw ConversionError.shapeMismatch(name, expected: [0, 0], actual: shape)
            }
            let (rows, cols) = (shape[0], shape[1])
            let (quantized, scales) = Self.quantizeInt8PerRow(values, rows: rows, cols: cols)
            let qBytes = quantized.withUnsafeBufferPointer { buf in
                Data(bytes: buf.baseAddress!, count: buf.count)
            }
            try writeAligned(name: name, bytes: qBytes, shape: shape, dtype: "i8")
            try putF32(name + ".s", scales, shape: [rows])
        }

        func putQ4(_ name: String, _ values: [Float], shape: [Int]) throws {
            guard shape.count == 2 else {
                throw ConversionError.shapeMismatch(name, expected: [0, 0], actual: shape)
            }
            let (rows, cols) = (shape[0], shape[1])
            guard cols % 32 == 0 else {
                try putF16(name, values, shape: shape)
                return
            }
            let (packed, scalesAndOffsets) = try Self.quantizeQ4Group32(values, rows: rows, cols: cols)
            let qBytes = packed.withUnsafeBufferPointer { buf in
                Data(bytes: buf.baseAddress!, count: buf.count)
            }
            let sBytes = scalesAndOffsets.withUnsafeBufferPointer { buf in
                Data(bytes: buf.baseAddress!, count: buf.count * MemoryLayout<UInt16>.size)
            }
            try writeAligned(name: name, bytes: qBytes, shape: shape, dtype: "q4")
            try writeAligned(name: name + ".s", bytes: sBytes, shape: [rows, cols / 32, 2], dtype: "f16")
        }

        func putEncLinear(_ name: String, _ values: [Float], shape: [Int]) throws {
            switch quantization {
            case .q8q4: try putI8(name, values, shape: shape)
            case .fp16: try putF16(name, values, shape: shape)
            }
        }

        func putDecLinear(_ name: String, _ values: [Float], shape: [Int]) throws {
            switch quantization {
            case .q8q4: try putQ4(name, values, shape: shape)
            case .fp16: try putF16(name, values, shape: shape)
            }
        }

        // 1. Mel front end (exact FP32 Slaney filterbank + symmetric Hann window)
        let melFilters = CohereMelFilterbank.slaney(
            sampleRate: 16_000,
            nFFT: procConfig.nFFT,
            numMels: procConfig.bins
        )
        let melWindow = CohereMelFilterbank.hannWindow(length: procConfig.win)
        try putF32("mel.filters", melFilters, shape: [procConfig.bins, procConfig.nFFT / 2 + 1])
        try putF32("mel.window", melWindow, shape: [procConfig.win])

        // 2. Subsampler
        try putF32("sub.conv0.w", try sf.readFloats("encoder.pre_encode.conv.0.weight"), shape: [256, 9])
        try putF32("sub.conv0.b", try sf.readFloats("encoder.pre_encode.conv.0.bias"), shape: [256])
        try putF32("sub.dw1.w", try sf.readFloats("encoder.pre_encode.conv.2.weight"), shape: [256, 9])
        try putF32("sub.dw1.b", try sf.readFloats("encoder.pre_encode.conv.2.bias"), shape: [256])
        try putF16("sub.pw1.w", try sf.readFloats("encoder.pre_encode.conv.3.weight"), shape: [256, 256])
        try putF32("sub.pw1.b", try sf.readFloats("encoder.pre_encode.conv.3.bias"), shape: [256])
        try putF32("sub.dw2.w", try sf.readFloats("encoder.pre_encode.conv.5.weight"), shape: [256, 9])
        try putF32("sub.dw2.b", try sf.readFloats("encoder.pre_encode.conv.5.bias"), shape: [256])
        try putF16("sub.pw2.w", try sf.readFloats("encoder.pre_encode.conv.6.weight"), shape: [256, 256])
        try putF32("sub.pw2.b", try sf.readFloats("encoder.pre_encode.conv.6.bias"), shape: [256])

        // Reorder [D, 256, 16] -> [D, 16, 256] -> [D, 4096] for channel-last activations.
        let rawSubOut = try sf.readFloats("encoder.pre_encode.out.weight")
        guard rawSubOut.count == encDim * 4096 else {
            throw ConversionError.shapeMismatch("encoder.pre_encode.out.weight", expected: [encDim, 4096], actual: [rawSubOut.count])
        }
        var subOutReordered = [Float](repeating: 0, count: encDim * 4096)
        for d in 0..<encDim {
            let base = d * 4096
            for ch in 0..<256 {
                for bin in 0..<16 {
                    subOutReordered[base + bin * 256 + ch] = rawSubOut[base + ch * 16 + bin]
                }
            }
        }
        try putF16("sub.out.w", subOutReordered, shape: [encDim, 4096])
        try putF32("sub.out.b", try sf.readFloats("encoder.pre_encode.out.bias"), shape: [encDim])

        progressHandler?(0.12)

        // 3. Encoder blocks (fold BatchNorm1d into depthwise conv, fuse gate|up and Q|K|V)
        let bnEps: Float = 1e-5
        for i in 0..<encLayers {
            let p = "encoder.layers.\(i)."
            let o = "enc.\(i)."

            for (ff, short) in [("feed_forward1", "ff1"), ("feed_forward2", "ff2")] {
                let gateW = try sf.readFloats(p + ff + ".gate_proj.weight")
                let upW = try sf.readFloats(p + ff + ".up_proj.weight")
                try putEncLinear(o + short + ".gu.w", gateW + upW, shape: [2 * encFFN, encDim])
                let gateB = try sf.readFloats(p + ff + ".gate_proj.bias")
                let upB = try sf.readFloats(p + ff + ".up_proj.bias")
                try putF32(o + short + ".gu.b", gateB + upB, shape: [2 * encFFN])
                try putEncLinear(o + short + ".down.w", try sf.readFloats(p + ff + ".down_proj.weight"), shape: [encDim, encFFN])
                try putF32(o + short + ".down.b", try sf.readFloats(p + ff + ".down_proj.bias"), shape: [encDim])
            }

            let a = p + "self_attn."
            let qW = try sf.readFloats(a + "linear_q.weight")
            let kW = try sf.readFloats(a + "linear_k.weight")
            let vW = try sf.readFloats(a + "linear_v.weight")
            try putEncLinear(o + "attn.qkv.w", qW + kW + vW, shape: [3 * encDim, encDim])
            try putEncLinear(o + "attn.o.w", try sf.readFloats(a + "linear_out.weight"), shape: [encDim, encDim])
            try putF32(o + "attn.o.b", try sf.readFloats(a + "linear_out.bias"), shape: [encDim])
            let encHD = encDim / rawConfig.encoder_config.num_attention_heads
            try putF32(o + "attn.qn", try sf.readFloats(a + "q_norm.weight"), shape: [encHD])
            try putF32(o + "attn.kn", try sf.readFloats(a + "k_norm.weight"), shape: [encHD])

            let c = p + "conv."
            try putEncLinear(o + "conv.pw1.w", try sf.readFloats(c + "pointwise_conv1.weight"), shape: [2 * encDim, encDim])
            try putF32(o + "conv.pw1.b", try sf.readFloats(c + "pointwise_conv1.bias"), shape: [2 * encDim])

            let dwW = try sf.readFloats(c + "depthwise_conv.weight")
            let dwB = try sf.readFloats(c + "depthwise_conv.bias")
            let bnW = try sf.readFloats(c + "batch_norm.weight")
            let bnB = try sf.readFloats(c + "batch_norm.bias")
            let bnMean = try sf.readFloats(c + "batch_norm.running_mean")
            let bnVar = try sf.readFloats(c + "batch_norm.running_var")
            let ks = rawConfig.encoder_config.conv_kernel_size
            var foldedW = [Float](repeating: 0, count: encDim * ks)
            var foldedB = [Float](repeating: 0, count: encDim)
            for ch in 0..<encDim {
                let scale = bnW[ch] / sqrt(bnVar[ch] + bnEps)
                for k in 0..<ks {
                    foldedW[ch * ks + k] = dwW[ch * ks + k] * scale
                }
                foldedB[ch] = (dwB[ch] - bnMean[ch]) * scale + bnB[ch]
            }
            try putF32(o + "conv.dw.w", foldedW, shape: [encDim, ks])
            try putF32(o + "conv.dw.b", foldedB, shape: [encDim])
            try putEncLinear(o + "conv.pw2.w", try sf.readFloats(c + "pointwise_conv2.weight"), shape: [encDim, encDim])
            try putF32(o + "conv.pw2.b", try sf.readFloats(c + "pointwise_conv2.bias"), shape: [encDim])

            for norm in ["norm_feed_forward1", "norm_self_att", "norm_conv", "norm_feed_forward2"] {
                try putF32(o + norm, try sf.readFloats(p + norm + ".weight"), shape: [encDim])
            }
            progressHandler?(0.12 + 0.63 * Double(i + 1) / Double(max(1, encLayers)))
        }
        try putF32("enc.out_norm", try sf.readFloats("encoder.final_norm.weight"), shape: [encDim])

        // 4. Decoder (absorb encoder_bridge into cross K/V)
        let bridge = try sf.readFloats("transf_decoder._decoder.encoder_bridge.weight") // [decDim, encDim]
        let decVocab = rawConfig.decoder_config.vocab_size
        let decFFN = rawConfig.decoder_config.intermediate_size
        let decHD = rawConfig.decoder_config.head_dim
        let decKVDim = rawConfig.decoder_config.num_key_value_heads * decHD
        let embedFloats = try sf.readFloats("transf_decoder._decoder.embedding.token_embedding.weight")
        try putF16("dec.embed", embedFloats, shape: [decVocab, decDim])
        if quantization == .q8q4, decDim % 32 == 0 {
            try putQ4("dec.head.w", embedFloats, shape: [decVocab, decDim])
        }

        for i in 0..<decLayers {
            let p = "transf_decoder._decoder.layers.\(i)."
            let o = "dec.\(i)."

            let sa = p + "self_attention."
            let sq = try sf.readFloats(sa + "q_proj.weight")
            let sk = try sf.readFloats(sa + "k_proj.weight")
            let sv = try sf.readFloats(sa + "v_proj.weight")
            try putDecLinear(o + "self.qkv.w", sq + sk + sv, shape: [decDim + 2 * decKVDim, decDim])
            try putDecLinear(o + "self.o.w", try sf.readFloats(sa + "o_proj.weight"), shape: [decDim, decDim])
            try putF32(o + "self.qn", try sf.readFloats(sa + "q_norm.weight"), shape: [decHD])
            try putF32(o + "self.kn", try sf.readFloats(sa + "k_norm.weight"), shape: [decHD])

            let ca = p + "cross_attention."
            try putDecLinear(o + "cross.q.w", try sf.readFloats(ca + "q_proj.weight"), shape: [decDim, decDim])
            let ck = try sf.readFloats(ca + "k_proj.weight") // [decDim, decDim]
            let cv = try sf.readFloats(ca + "v_proj.weight") // [decDim, decDim]
            let ckFolded = Self.matMul(a: ck, b: bridge, m: decDim, k: decDim, n: encDim)
            let cvFolded = Self.matMul(a: cv, b: bridge, m: decDim, k: decDim, n: encDim)
            try putF16(o + "cross.kv.w", ckFolded + cvFolded, shape: [2 * decDim, encDim])
            try putDecLinear(o + "cross.o.w", try sf.readFloats(ca + "o_proj.weight"), shape: [decDim, decDim])
            try putF32(o + "cross.qn", try sf.readFloats(ca + "q_norm.weight"), shape: [decHD])
            try putF32(o + "cross.kn", try sf.readFloats(ca + "k_norm.weight"), shape: [decHD])

            let mlp = p + "ffn."
            let mg = try sf.readFloats(mlp + "gate_proj.weight")
            let mu = try sf.readFloats(mlp + "up_proj.weight")
            try putDecLinear(o + "mlp.gu.w", mg + mu, shape: [2 * decFFN, decDim])
            try putDecLinear(o + "mlp.down.w", try sf.readFloats(mlp + "down_proj.weight"), shape: [decDim, decFFN])

            try putF32(o + "input_layernorm", try sf.readFloats(p + "self_norm.weight"), shape: [decDim])
            try putF32(o + "post_attention_layernorm", try sf.readFloats(p + "cross_norm.weight"), shape: [decDim])
            try putF32(o + "final_layernorm", try sf.readFloats(p + "ffn_norm.weight"), shape: [decDim])
            progressHandler?(0.75 + 0.15 * Double(i + 1) / Double(max(1, decLayers)))
        }
        try putF32("dec.norm", try sf.readFloats("transf_decoder._decoder.final_norm.weight"), shape: [decDim])

        // 5. Optional native 10 ms alignment heads (CTC + dilated conv word boundary head)
        var alignmentConfig: CohereMetalIndex.AlignmentConfig?
        if let align = rawConfig.alignment {
            let tsLayer = align.word_timestamp_layer
            let ctcWKey = "aux_ctc.heads.\(tsLayer).net.1.weight"
            let ctcBKey = "aux_ctc.heads.\(tsLayer).net.1.bias"
            if sf.contains(ctcWKey), sf.contains("aux_ctc.boundary_head.out.weight") {
                let ctcClasses = align.vocab_size
                let bh = align.hidden_size
                let bk = align.kernel_size

                try putF16("align.ctc.w", try sf.readFloats(ctcWKey), shape: [ctcClasses, encDim])
                try putF32("align.ctc.b", try sf.readFloats(ctcBKey), shape: [ctcClasses])

                try putF16("align.bnd.enc.w", try sf.readFloats("aux_ctc.boundary_head.enc_proj.weight"), shape: [bh, encDim])
                try putF32("align.bnd.enc.b", try sf.readFloats("aux_ctc.boundary_head.enc_proj.bias"), shape: [bh])
                try putF32("align.bnd.sub", try sf.readFloats("aux_ctc.boundary_head.sub"), shape: [8, bh])

                // Transpose [outC, inC, K] -> [outC, K, inC] so im2col rows are [tap0_inC, tap1_inC, ...].
                let rawMelProj = try sf.readFloats("aux_ctc.boundary_head.mel_proj.weight")
                let melProjPermuted = Self.transposeConv1DWeight(rawMelProj, outC: bh, inC: procConfig.bins, kernel: bk)
                try putF16("align.bnd.mel.w", melProjPermuted, shape: [bh, bk * procConfig.bins])
                try putF32("align.bnd.mel.b", try sf.readFloats("aux_ctc.boundary_head.mel_proj.bias"), shape: [bh])

                for bi in 0..<align.word_boundary_dilations.count {
                    let bp = "aux_ctc.boundary_head.blocks.\(bi)."
                    let bo = "align.bnd.\(bi)."
                    try putF32(bo + "norm.w", try sf.readFloats(bp + "norm.weight"), shape: [bh])
                    try putF32(bo + "norm.b", try sf.readFloats(bp + "norm.bias"), shape: [bh])
                    let rawConv = try sf.readFloats(bp + "conv.weight")
                    let convPermuted = Self.transposeConv1DWeight(rawConv, outC: bh, inC: bh, kernel: bk)
                    try putF16(bo + "conv.w", convPermuted, shape: [bh, bk * bh])
                    try putF32(bo + "conv.b", try sf.readFloats(bp + "conv.bias"), shape: [bh])
                    try putF16(bo + "pw.w", try sf.readFloats(bp + "pw.weight"), shape: [bh, bh])
                    try putF32(bo + "pw.b", try sf.readFloats(bp + "pw.bias"), shape: [bh])
                }

                try putF32("align.bnd.out.w", try sf.readFloats("aux_ctc.boundary_head.out.weight"), shape: [2, bh])
                try putF32("align.bnd.out.b", try sf.readFloats("aux_ctc.boundary_head.out.bias"), shape: [2])

                alignmentConfig = CohereMetalIndex.AlignmentConfig(
                    timestamp_layer: tsLayer,
                    boundary_layer: align.word_boundary_layer,
                    ctc_classes: ctcClasses,
                    blank: ctcBlankID,
                    hidden_size: bh,
                    kernel_size: bk,
                    dilations: align.word_boundary_dilations,
                    boundary_window_frames: 48,
                    boundary_min_duration_frames: 6
                )
            }
        }

        // Pad final weights.bin length to a page boundary for mmap alignment.
        let tailPad = (pageAlignment - (offset % pageAlignment)) % pageAlignment
        if tailPad > 0 {
            try fh.write(contentsOf: zeroPadChunk.prefix(tailPad))
            offset += tailPad
        }

        let index = CohereMetalIndex(
            format_version: currentFormatVersion,
            config: CohereMetalIndex.Config(
                model: modelID,
                mel: CohereMetalIndex.MelConfig(
                    n_fft: procConfig.nFFT,
                    hop: procConfig.hop,
                    win: procConfig.win,
                    bins: procConfig.bins,
                    preemphasis: procConfig.preemphasis,
                    log_guard: pow(2.0, -24.0),
                    norm_eps: 1e-5,
                    max_clip_s: procConfig.maxClipS,
                    overlap_s: procConfig.overlapS,
                    min_energy_window: procConfig.minEnergyWindow
                ),
                encoder: CohereMetalIndex.EncoderConfig(
                    layers: encLayers,
                    dim: encDim,
                    heads: rawConfig.encoder_config.num_attention_heads,
                    ffn: encFFN,
                    conv_kernel: rawConfig.encoder_config.conv_kernel_size,
                    eps: rawConfig.encoder_config.rms_norm_eps,
                    rope_theta: rawConfig.encoder_config.rope_parameters.rope_theta
                ),
                decoder: CohereMetalIndex.DecoderConfig(
                    layers: decLayers,
                    dim: decDim,
                    heads: rawConfig.decoder_config.num_attention_heads,
                    kv_heads: rawConfig.decoder_config.num_key_value_heads,
                    head_dim: decHD,
                    ffn: decFFN,
                    vocab: decVocab,
                    eps: rawConfig.decoder_config.rms_norm_eps,
                    rope_theta: rawConfig.decoder_config.rope_parameters.rope_theta,
                    max_positions: rawConfig.decoder_config.max_position_embeddings
                ),
                alignment: alignmentConfig,
                eos: rawConfig.eos_token_id,
                max_length: maxLength,
                tokens: tokensConfig
            ),
            tensors: entries
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(index).write(to: outputDirectory.appendingPathComponent("index.json"), options: .atomic)

        struct VocabFile: Encodable {
            let pieces: [String]
            let special: [Int]
        }
        try JSONEncoder().encode(VocabFile(pieces: vocabPieces, special: specialIDs))
            .write(to: outputDirectory.appendingPathComponent("vocab.json"), options: .atomic)

        try JSONEncoder().encode(ctcVocab)
            .write(to: outputDirectory.appendingPathComponent("ctc_vocab.json"), options: .atomic)

        progressHandler?(1.0)
        return index
    }

    // MARK: - Quantization & Offline FP16 → Q8/Q4 Migration

    /// Exact byte length of an entry in `weights.bin`, or nil for unknown dtypes / invalid shapes.
    public static func byteCount(for entry: CohereMetalIndex.TensorEntry) -> Int? {
        var elements = 1
        for dim in entry.shape {
            guard dim >= 0 else { return nil }
            let (next, overflow) = elements.multipliedReportingOverflow(by: dim)
            guard !overflow else { return nil }
            elements = next
        }
        switch entry.dtype {
        case "f32": return elements * 4
        case "f16": return elements * 2
        case "i8": return elements
        case "q4":
            guard elements % 2 == 0 else { return nil }
            return elements / 2
        default: return nil
        }
    }

    /// True if `name` is one of the 8 Conformer encoder linear weight matrices per block quantized to INT8.
    public static func isEncoderLinearWeight(_ name: String) -> Bool {
        guard name.hasPrefix("enc.") else { return false }
        return name.hasSuffix(".ff1.gu.w")
            || name.hasSuffix(".ff1.down.w")
            || name.hasSuffix(".attn.qkv.w")
            || name.hasSuffix(".attn.o.w")
            || name.hasSuffix(".conv.pw1.w")
            || name.hasSuffix(".conv.pw2.w")
            || name.hasSuffix(".ff2.gu.w")
            || name.hasSuffix(".ff2.down.w")
    }

    /// True if `name` is one of the 6 decoder linear weight matrices per block pre-packed to 4-bit.
    public static func isDecoderLinearWeight(_ name: String) -> Bool {
        guard name.hasPrefix("dec.") else { return false }
        return name.hasSuffix(".self.qkv.w")
            || name.hasSuffix(".self.o.w")
            || name.hasSuffix(".cross.q.w")
            || name.hasSuffix(".cross.o.w")
            || name.hasSuffix(".mlp.gu.w")
            || name.hasSuffix(".mlp.down.w")
    }

    /// True when an installed Metal 4 model index already stores encoder linears in `i8`
    /// and (when dimensions are divisible by 32) decoder linears + `dec.head.w` in `q4`.
    public static func isQuantizedQ8Q4(_ index: CohereMetalIndex) -> Bool {
        for (name, entry) in index.tensors {
            if isEncoderLinearWeight(name) {
                guard entry.dtype == "i8", index.tensors[name + ".s"]?.dtype == "f32" else {
                    return false
                }
            } else if isDecoderLinearWeight(name), entry.shape.count == 2, entry.shape[1] % 32 == 0 {
                guard entry.dtype == "q4", index.tensors[name + ".s"]?.dtype == "f16" else {
                    return false
                }
            }
        }
        if let embed = index.tensors["dec.embed"], embed.shape.count == 2, embed.shape[1] % 32 == 0 {
            guard index.tensors["dec.head.w"]?.dtype == "q4",
                  index.tensors["dec.head.w.s"]?.dtype == "f16" else {
                return false
            }
        }
        return true
    }

    /// Per-row symmetric INT8 quantization matching `cohere-metal` `export.py:quantize_i8` and
    /// `CohereMetalKernels.metal:gemm_q8`.
    public static func quantizeInt8PerRow(
        _ values: [Float],
        rows: Int,
        cols: Int
    ) -> (quantized: [Int8], scales: [Float]) {
        guard rows > 0, cols > 0, values.count == rows * cols else { return ([], []) }
        var quantized = [Int8](repeating: 0, count: rows * cols)
        var scales = [Float](repeating: 0, count: rows)
        values.withUnsafeBufferPointer { srcBuf in
            quantized.withUnsafeMutableBufferPointer { dstBuf in
                scales.withUnsafeMutableBufferPointer { scaleBuf in
                    guard let src = srcBuf.baseAddress,
                          let dst = dstBuf.baseAddress,
                          let scl = scaleBuf.baseAddress else { return }
                    let srcAddr = Int(bitPattern: src)
                    let dstAddr = Int(bitPattern: dst)
                    let sclAddr = Int(bitPattern: scl)
                    let chunkCount = rows * cols >= 65_536 ? min(rows, 16) : 1
                    let rowsPerChunk = (rows + chunkCount - 1) / chunkCount
                    let processChunk: @Sendable (Int) -> Void = { chunk in
                        let rStart = chunk * rowsPerChunk
                        let rEnd = min(rows, rStart + rowsPerChunk)
                        guard rStart < rEnd else { return }
                        let sPtr = UnsafePointer<Float>(bitPattern: srcAddr)!
                        let dPtr = UnsafeMutablePointer<Int8>(bitPattern: dstAddr)!
                        let cPtr = UnsafeMutablePointer<Float>(bitPattern: sclAddr)!
                        for r in rStart..<rEnd {
                            let rowBase = r * cols
                            let rowPtr = sPtr.advanced(by: rowBase)
                            var maxAbs: Float = 0
                            #if canImport(Accelerate)
                            vDSP_maxmgv(rowPtr, 1, &maxAbs, vDSP_Length(cols))
                            #else
                            for c in 0..<cols {
                                let a = abs(rowPtr[c])
                                if a > maxAbs { maxAbs = a }
                            }
                            #endif
                            cPtr[r] = maxAbs / 127.0
                            let inv: Float = maxAbs > 0 ? (127.0 / maxAbs) : 0
                            let outPtr = dPtr.advanced(by: rowBase)
                            for c in 0..<cols {
                                let rounded = (rowPtr[c] * inv).rounded(.toNearestOrEven)
                                let clamped = min(127.0, max(-127.0, rounded))
                                outPtr[c] = Int8(clamped)
                            }
                        }
                    }
                    if chunkCount > 1 {
                        DispatchQueue.concurrentPerform(iterations: chunkCount, execute: processChunk)
                    } else {
                        processChunk(0)
                    }
                }
            }
        }
        return (quantized, scales)
    }

    /// Group-32 asymmetric 4-bit quantization matching `cohere-metal` `export.py:quantize_q4`
    /// and `CohereMetalKernels.metal:quantize_rows_q4` / `gemv_q4`.
    public static func quantizeQ4Group32(
        _ values: [Float],
        rows: Int,
        cols: Int
    ) throws -> (packed: [UInt8], scalesAndOffsets: [UInt16]) {
        guard rows > 0, cols > 0, cols % 32 == 0, values.count == rows * cols else {
            throw ConversionError.shapeMismatch("q4", expected: [rows, cols], actual: [values.count])
        }
        let groups = cols / 32
        var packed = [UInt8](repeating: 0, count: rows * groups * 16)
        var sm = [UInt16](repeating: 0, count: rows * groups * 2)
        values.withUnsafeBufferPointer { srcBuf in
            packed.withUnsafeMutableBufferPointer { qBuf in
                sm.withUnsafeMutableBufferPointer { smBuf in
                    guard let src = srcBuf.baseAddress,
                          let qDst = qBuf.baseAddress,
                          let smDst = smBuf.baseAddress else { return }
                    let srcAddr = Int(bitPattern: src)
                    let qAddr = Int(bitPattern: qDst)
                    let smAddr = Int(bitPattern: smDst)
                    let chunkCount = rows * cols >= 65_536 ? min(rows, 16) : 1
                    let rowsPerChunk = (rows + chunkCount - 1) / chunkCount
                    let processChunk: @Sendable (Int) -> Void = { chunk in
                        let rStart = chunk * rowsPerChunk
                        let rEnd = min(rows, rStart + rowsPerChunk)
                        guard rStart < rEnd else { return }
                        let sPtr = UnsafePointer<Float>(bitPattern: srcAddr)!
                        let qPtr = UnsafeMutablePointer<UInt8>(bitPattern: qAddr)!
                        let mPtr = UnsafeMutablePointer<UInt16>(bitPattern: smAddr)!
                        for r in rStart..<rEnd {
                            let rowPtr = sPtr.advanced(by: r * cols)
                            for g in 0..<groups {
                                let grp = rowPtr.advanced(by: g * 32)
                                var lo: Float = 65_504.0
                                var hi: Float = -65_504.0
                                for j in 0..<32 {
                                    let v = grp[j]
                                    if v < lo { lo = v }
                                    if v > hi { hi = v }
                                }
                                let scaleBits = Self.floatToFloat16Bits((hi - lo) / 15.0)
                                let offsetBits = Self.floatToFloat16Bits(lo)
                                let scaleF = Self.float16BitsToFloat(scaleBits)
                                let offsetF = Self.float16BitsToFloat(offsetBits)
                                let inv: Float = scaleF > 0 ? (1.0 / scaleF) : 0
                                let grpIdx = r * groups + g
                                mPtr[grpIdx * 2] = scaleBits
                                mPtr[grpIdx * 2 + 1] = offsetBits
                                let out = qPtr.advanced(by: grpIdx * 16)
                                for j in 0..<16 {
                                    let a = UInt8(min(15.0, max(0.0, ((grp[j] - offsetF) * inv).rounded(.toNearestOrEven))))
                                    let b = UInt8(min(15.0, max(0.0, ((grp[j + 16] - offsetF) * inv).rounded(.toNearestOrEven))))
                                    out[j] = a | (b << 4)
                                }
                            }
                        }
                    }
                    if chunkCount > 1 {
                        DispatchQueue.concurrentPerform(iterations: chunkCount, execute: processChunk)
                    } else {
                        processChunk(0)
                    }
                }
            }
        }
        return (packed, sm)
    }

    /// Atomically upgrades an installed FP16 Metal 4 directory (`weights.bin` + `index.json`) in place
    /// to Q8/Q4 (`i8` encoder linears + `q4` decoder linears & head) with zero network access while
    /// preserving all subsampler, cross-KV, embedding, and 10 ms alignment weights verbatim.
    /// Returns `true` if the directory was upgraded, `false` if it was already Q8/Q4.
    @discardableResult
    public static func quantizeInstalledDirectoryIfFP16(
        _ modelDirectory: URL
    ) throws -> Bool {
        let fm = FileManager.default
        let indexURL = modelDirectory.appendingPathComponent("index.json")
        let weightsURL = modelDirectory.appendingPathComponent("weights.bin")
        let oldIndex = try JSONDecoder().decode(CohereMetalIndex.self, from: Data(contentsOf: indexURL))
        if isQuantizedQ8Q4(oldIndex) {
            return false
        }

        let mapped = try Data(contentsOf: weightsURL, options: .mappedIfSafe)
        let stagingDir = modelDirectory.deletingLastPathComponent()
            .appendingPathComponent(".\(modelDirectory.lastPathComponent).q8upgrade-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        // Copy auxiliary vocab/metadata files into the atomic swap directory.
        for file in ["vocab.json", "ctc_vocab.json"] {
            let src = modelDirectory.appendingPathComponent(file)
            if fm.fileExists(atPath: src.path) {
                try fm.copyItem(at: src, to: stagingDir.appendingPathComponent(file))
            }
        }

        let outWeightsURL = stagingDir.appendingPathComponent("weights.bin")
        fm.createFile(atPath: outWeightsURL.path, contents: nil)
        let fh = try FileHandle(forWritingTo: outWeightsURL)
        defer { try? fh.close() }

        var offset = 0
        var newEntries: [String: CohereMetalIndex.TensorEntry] = [:]
        let zeroPadChunk = Data(count: pageAlignment)

        func writeAligned(name: String, bytes: Data, shape: [Int], dtype: String) throws {
            let pad = (pageAlignment - (offset % pageAlignment)) % pageAlignment
            if pad > 0 {
                try fh.write(contentsOf: zeroPadChunk.prefix(pad))
                offset += pad
            }
            newEntries[name] = CohereMetalIndex.TensorEntry(offset: offset, shape: shape, dtype: dtype)
            try fh.write(contentsOf: bytes)
            offset += bytes.count
        }

        func readF16AsFloats(_ entry: CohereMetalIndex.TensorEntry, name: String) throws -> [Float] {
            guard entry.dtype == "f16", let nBytes = Self.byteCount(for: entry),
                  entry.offset >= 0, entry.offset + nBytes <= mapped.count else {
                throw ConversionError.invalidConfig("Invalid f16 tensor '\(name)' during Q8/Q4 upgrade.")
            }
            let count = nBytes / 2
            var out = [Float](repeating: 0, count: count)
            #if canImport(Accelerate)
            if count > 0 {
                let status: vImage_Error = mapped.withUnsafeBytes { raw in
                    out.withUnsafeMutableBufferPointer { dst in
                        var sBuf = vImage_Buffer(
                            data: UnsafeMutableRawPointer(mutating: raw.baseAddress!.advanced(by: entry.offset)),
                            height: 1,
                            width: vImagePixelCount(count),
                            rowBytes: count * MemoryLayout<UInt16>.size
                        )
                        var dBuf = vImage_Buffer(
                            data: UnsafeMutableRawPointer(dst.baseAddress!),
                            height: 1,
                            width: vImagePixelCount(count),
                            rowBytes: count * MemoryLayout<Float>.size
                        )
                        return vImageConvert_Planar16FtoPlanarF(&sBuf, &dBuf, 0)
                    }
                }
                if status == kvImageNoError { return out }
            }
            #endif
            mapped.withUnsafeBytes { raw in
                let src = raw.baseAddress!.advanced(by: entry.offset).assumingMemoryBound(to: UInt16.self)
                out.withUnsafeMutableBufferPointer { dst in
                    guard let d = dst.baseAddress else { return }
                    for i in 0..<count {
                        d[i] = Self.float16BitsToFloat(UInt16(littleEndian: src[i]))
                    }
                }
            }
            return out
        }

        // Preserve original file order so layout stays deterministic and streaming-friendly.
        let ordered = oldIndex.tensors.sorted { $0.value.offset < $1.value.offset }
        for (name, entry) in ordered {
            guard let nBytes = Self.byteCount(for: entry),
                  entry.offset >= 0, entry.offset + nBytes <= mapped.count else {
                throw ConversionError.invalidConfig("Tensor '\(name)' out of bounds in weights.bin.")
            }

            if isEncoderLinearWeight(name), entry.dtype == "f16", entry.shape.count == 2 {
                let floats = try readF16AsFloats(entry, name: name)
                let (q, s) = Self.quantizeInt8PerRow(floats, rows: entry.shape[0], cols: entry.shape[1])
                let qBytes = q.withUnsafeBufferPointer { Data(bytes: $0.baseAddress!, count: $0.count) }
                let sBytes = s.withUnsafeBufferPointer { Data(bytes: $0.baseAddress!, count: $0.count * MemoryLayout<Float>.size) }
                try writeAligned(name: name, bytes: qBytes, shape: entry.shape, dtype: "i8")
                try writeAligned(name: name + ".s", bytes: sBytes, shape: [entry.shape[0]], dtype: "f32")
            } else if isDecoderLinearWeight(name), entry.dtype == "f16", entry.shape.count == 2, entry.shape[1] % 32 == 0 {
                let floats = try readF16AsFloats(entry, name: name)
                let (packed, sm) = try Self.quantizeQ4Group32(floats, rows: entry.shape[0], cols: entry.shape[1])
                let qBytes = packed.withUnsafeBufferPointer { Data(bytes: $0.baseAddress!, count: $0.count) }
                let sBytes = sm.withUnsafeBufferPointer { Data(bytes: $0.baseAddress!, count: $0.count * MemoryLayout<UInt16>.size) }
                try writeAligned(name: name, bytes: qBytes, shape: entry.shape, dtype: "q4")
                try writeAligned(name: name + ".s", bytes: sBytes, shape: [entry.shape[0], entry.shape[1] / 32, 2], dtype: "f16")
            } else {
                let slice = mapped.subdata(in: entry.offset..<(entry.offset + nBytes))
                try writeAligned(name: name, bytes: slice, shape: entry.shape, dtype: entry.dtype)
                if name == "dec.embed",
                   oldIndex.tensors["dec.head.w"] == nil,
                   entry.dtype == "f16",
                   entry.shape.count == 2,
                   entry.shape[1] % 32 == 0 {
                    let floats = try readF16AsFloats(entry, name: name)
                    let (packed, sm) = try Self.quantizeQ4Group32(floats, rows: entry.shape[0], cols: entry.shape[1])
                    let qBytes = packed.withUnsafeBufferPointer { Data(bytes: $0.baseAddress!, count: $0.count) }
                    let sBytes = sm.withUnsafeBufferPointer { Data(bytes: $0.baseAddress!, count: $0.count * MemoryLayout<UInt16>.size) }
                    try writeAligned(name: "dec.head.w", bytes: qBytes, shape: entry.shape, dtype: "q4")
                    try writeAligned(name: "dec.head.w.s", bytes: sBytes, shape: [entry.shape[0], entry.shape[1] / 32, 2], dtype: "f16")
                }
            }
        }

        let tailPad = (pageAlignment - (offset % pageAlignment)) % pageAlignment
        if tailPad > 0 {
            try fh.write(contentsOf: zeroPadChunk.prefix(tailPad))
            offset += tailPad
        }
        try fh.close()

        let newIndex = CohereMetalIndex(
            format_version: oldIndex.format_version,
            config: oldIndex.config,
            tensors: newEntries
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(newIndex).write(to: stagingDir.appendingPathComponent("index.json"), options: .atomic)

        _ = try fm.replaceItemAt(modelDirectory, withItemAt: stagingDir, backupItemName: nil, options: [])
        return true
    }

    // MARK: - Numeric Helpers

    /// Converts IEEE-754 binary32 to binary16 (round-to-nearest-even) portably across architectures.
    public static func floatToFloat16Bits(_ value: Float) -> UInt16 {
        #if arch(arm64)
        return Float16(value).bitPattern
        #else
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exp = Int((bits >> 23) & 0xFF) - 127
        let mant = bits & 0x007F_FFFF
        if exp == 128 {
            return sign | 0x7C00 | (mant != 0 ? 0x0200 : 0)
        }
        if exp > 15 {
            return sign | 0x7C00
        }
        if exp < -14 {
            if exp < -24 { return sign }
            let m = mant | 0x0080_0000
            let shift = UInt32(-14 - exp + 13)
            let halfMant = m >> shift
            let rem = m & ((UInt32(1) << shift) - 1)
            let halfBit = UInt32(1) << (shift - 1)
            let rounded = (rem > halfBit || (rem == halfBit && (halfMant & 1) == 1)) ? (halfMant + 1) : halfMant
            return sign | UInt16(rounded)
        }
        let biasedExp = UInt16(exp + 15) << 10
        let halfMant = UInt16(mant >> 13)
        let rem = mant & 0x1FFF
        let rounded = (rem > 0x1000 || (rem == 0x1000 && (halfMant & 1) == 1)) ? (halfMant + 1) : halfMant
        return sign | (biasedExp + rounded)
        #endif
    }

    /// Converts IEEE-754 binary16 bit pattern to binary32 portably across architectures.
    public static func float16BitsToFloat(_ bits: UInt16) -> Float {
        #if arch(arm64)
        return Float(Float16(bitPattern: bits))
        #else
        let sign = UInt32(bits & 0x8000) << 16
        let exp = Int((bits >> 10) & 0x1F)
        let mant = UInt32(bits & 0x03FF)
        if exp == 0 {
            if mant == 0 { return Float(bitPattern: sign) }
            var m = mant
            var e = -14
            while (m & 0x0400) == 0 { m <<= 1; e -= 1 }
            m &= 0x03FF
            let fExp = UInt32(e + 127) << 23
            return Float(bitPattern: sign | fExp | (m << 13))
        }
        if exp == 31 {
            let fExp: UInt32 = 0xFF << 23
            return Float(bitPattern: sign | fExp | (mant << 13))
        }
        let fExp = UInt32(exp - 15 + 127) << 23
        return Float(bitPattern: sign | fExp | (mant << 13))
        #endif
    }

    static func matMul(a: [Float], b: [Float], m: Int, k: Int, n: Int) -> [Float] {
        var out = [Float](repeating: 0, count: m * n)
        #if canImport(Accelerate)
        vDSP_mmul(a, 1, b, 1, &out, 1, vDSP_Length(m), vDSP_Length(n), vDSP_Length(k))
        #else
        for r in 0..<m {
            for c in 0..<n {
                var sum: Float = 0
                for p in 0..<k {
                    sum += a[r * k + p] * b[p * n + c]
                }
                out[r * n + c] = sum
            }
        }
        #endif
        return out
    }

    static func transposeConv1DWeight(_ raw: [Float], outC: Int, inC: Int, kernel: Int) -> [Float] {
        var out = [Float](repeating: 0, count: outC * kernel * inC)
        for o in 0..<outC {
            let srcBase = o * inC * kernel
            let dstBase = o * kernel * inC
            for i in 0..<inC {
                for k in 0..<kernel {
                    out[dstBase + k * inC + i] = raw[srcBase + i * kernel + k]
                }
            }
        }
        return out
    }

    // MARK: - Config / Tokenizer Parsing

    private struct RawHFConfig: Decodable {
        struct RopeParams: Decodable { let rope_theta: Double }
        struct Enc: Decodable {
            let hidden_size: Int
            let num_hidden_layers: Int
            let num_attention_heads: Int
            let intermediate_size: Int
            let conv_kernel_size: Int
            let rms_norm_eps: Double
            let rope_parameters: RopeParams
        }
        struct Dec: Decodable {
            let vocab_size: Int
            let hidden_size: Int
            let num_hidden_layers: Int
            let num_attention_heads: Int
            let num_key_value_heads: Int
            let head_dim: Int
            let intermediate_size: Int
            let rms_norm_eps: Double
            let rope_parameters: RopeParams
            let max_position_embeddings: Int
        }
        struct Align: Decodable {
            let word_timestamp_layer: Int
            let vocab_size: Int
            let word_boundary_layer: Int
            let hidden_size: Int
            let kernel_size: Int
            let word_boundary_dilations: [Int]
        }
        let encoder_config: Enc
        let decoder_config: Dec
        let alignment_head_config: Align?
        let eos_token_id: Int
        var alignment: Align? { alignment_head_config }
    }

    private struct RawProcConfig {
        let nFFT: Int
        let hop: Int
        let win: Int
        let bins: Int
        let preemphasis: Double
        let maxClipS: Double
        let overlapS: Double
        let minEnergyWindow: Int
    }

    private static func parseHFConfig(at url: URL) throws -> RawHFConfig {
        do {
            return try JSONDecoder().decode(RawHFConfig.self, from: Data(contentsOf: url))
        } catch {
            throw ConversionError.invalidConfig(error.localizedDescription)
        }
    }

    private static func parseProcessorConfig(at url: URL) throws -> RawProcConfig {
        let obj = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]) ?? [:]
        let fe = (obj["feature_extractor"] as? [String: Any]) ?? obj
        return RawProcConfig(
            nFFT: (fe["n_fft"] as? Int) ?? 512,
            hop: (fe["hop_length"] as? Int) ?? 160,
            win: (fe["win_length"] as? Int) ?? 400,
            bins: (fe["feature_size"] as? Int) ?? 128,
            preemphasis: (fe["preemphasis"] as? Double) ?? 0.97,
            maxClipS: (fe["max_audio_clip_s"] as? Double) ?? 35.0,
            overlapS: (fe["overlap_chunk_second"] as? Double) ?? 5.0,
            minEnergyWindow: (fe["min_energy_window_samples"] as? Int) ?? 1600
        )
    }

    private static func parseMaxLength(at url: URL) -> Int? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj["max_length"] as? Int
    }

    private static func parseTokenizer(at url: URL) throws -> (
        pieces: [String],
        specialIDs: [Int],
        tokens: CohereMetalIndex.TokensConfig
    ) {
        let data = try Data(contentsOf: url)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = obj["model"] as? [String: Any],
              let vocab = model["vocab"] as? [String: Int] else {
            throw ConversionError.invalidTokenizer("missing model.vocab in tokenizer.json")
        }

        var tokenToID = vocab
        var maxID = vocab.values.max() ?? 0
        var specialSet = Set<Int>()
        if let added = obj["added_tokens"] as? [[String: Any]] {
            for item in added {
                guard let id = item["id"] as? Int, let content = item["content"] as? String else { continue }
                tokenToID[content] = id
                if id > maxID { maxID = id }
                specialSet.insert(id)
            }
        }

        var pieces = [String](repeating: "", count: maxID + 1)
        for (piece, id) in tokenToID where id >= 0 && id < pieces.count {
            pieces[id] = piece
        }

        let spaceID = tokenToID["\u{2581}"] ?? 13_764
        let startCtx = tokenToID["<|startofcontext|>"] ?? 7
        let startTx = tokenToID["<|startoftranscript|>"] ?? 4
        let pnc = tokenToID["<|pnc|>"] ?? 5
        let verbatim = tokenToID["<|verbatim|>"] ?? 221
        let clean = tokenToID["<|clean|>"] ?? 222
        let unklang = tokenToID["<|unklang|>"] ?? 21

        var languages: [String: Int] = ["auto": unklang]
        for code in CohereModelCatalog.supportedLanguageCodes.sorted() {
            if let tid = tokenToID["<|\(code)|>"] {
                languages[code] = tid
            }
        }

        let tokens = CohereMetalIndex.TokensConfig(
            prompt_prefix: [spaceID, startCtx, startTx, pnc],
            languages: languages,
            modes: ["verbatim": verbatim, "clean": clean]
        )
        return (pieces, specialSet.sorted(), tokens)
    }

    private static func parseAlignmentTokenizer(
        at url: URL,
        fallbackVocabSize: Int
    ) throws -> (pieces: [String], blankID: Int) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ([], max(0, fallbackVocabSize - 1))
        }
        let data = try Data(contentsOf: url)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = obj["model"] as? [String: Any],
              let vocab = model["vocab"] as? [String: Int] else {
            throw ConversionError.invalidTokenizer("missing model.vocab in alignment_tokenizer/tokenizer.json")
        }

        var idToPiece: [Int: String] = [:]
        var maxID = fallbackVocabSize - 1
        for (piece, id) in vocab {
            idToPiece[id] = piece
            if id > maxID { maxID = id }
        }
        if let added = obj["added_tokens"] as? [[String: Any]] {
            for item in added {
                if let id = item["id"] as? Int, let content = item["content"] as? String {
                    idToPiece[id] = content
                    if id > maxID { maxID = id }
                }
            }
        }
        let blankID = vocab["\u{2581}"] ?? (fallbackVocabSize - 1)
        var arr = [String](repeating: "", count: maxID + 1)
        for (id, piece) in idToPiece where id >= 0 && id < arr.count {
            arr[id] = piece
        }
        return (arr, blankID)
    }
}
