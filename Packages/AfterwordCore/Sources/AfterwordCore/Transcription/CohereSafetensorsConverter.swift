#if os(macOS)
import Accelerate
import Foundation

// MARK: - Mel Filterbank & Window

/// Pure-Swift Slaney mel filterbank and Hann window matching HuggingFace's
/// `CohereAsrFeatureExtractor` (`norm="slaney"`, `mel_scale="slaney"`, `periodic=False`).
public enum CohereMelFilterbank {
    /// Generates the `[numMels, nFFT/2 + 1]` row-major FP32 Slaney mel filterbank for 0 Hz to half the sample rate.
    public static func slaney(sampleRate: Int = 16_000, nFFT: Int = 512, numMels: Int = 128) -> [Float] {
        // Slaney's scale: linear to 1 kHz (mel 15), logarithmic above.
        func hzToMel(_ hz: Double) -> Double { hz >= 1000 ? 15 + log(hz / 1000) * (27 / log(6.4)) : 3 * hz / 200 }
        func melToHz(_ mel: Double) -> Double { mel >= 15 ? 1000 * exp((log(6.4) / 27) * (mel - 15)) : 200 * mel / 3 }

        let nyquist = Double(sampleRate) / 2
        let melMax = hzToMel(nyquist)
        // Filter m rises from edge m to m + 1 and falls to m + 2.
        let edges = (0..<(numMels + 2)).map { melToHz(melMax * (Double($0) / Double(numMels + 1))) }
        let bins = (0...(nFFT / 2)).map { nyquist * Double($0) / Double(nFFT / 2) }
        return (0..<numMels).flatMap { m -> [Float] in
            let (left, center, right) = (edges[m], edges[m + 1], edges[m + 2])
            let area = Float(2 / (right - left))
            return bins.map { Float(max(0, min(($0 - left) / (center - left), (right - $0) / (right - center)))) * area }
        }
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
        let headerLen = UInt64(littleEndian: mapped.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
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
        let tensor = try meta(name)
        let count = tensor.elementCount
        guard ["BF16", "F16", "F32"].contains(tensor.dtype) else { throw SafetensorsError.unsupportedDType(name, tensor.dtype) }
        let (byteCount, overflow) = count.multipliedReportingOverflow(by: tensor.dtype == "F32" ? 4 : 2)
        guard !overflow, tensor.endOffset - tensor.startOffset == byteCount else { throw SafetensorsError.outOfBounds(name) }
        return data.withUnsafeBytes { raw in
            let source = raw.baseAddress! + dataBaseOffset + tensor.startOffset
            if tensor.dtype == "F16" { return CohereMetalModelConverter.float16ToFloat32(source, count: count) }
            return [Float](unsafeUninitializedCapacity: count) { floats, initialized in
                if tensor.dtype == "F32" {
                    UnsafeMutableRawBufferPointer(floats).copyMemory(from: UnsafeRawBufferPointer(start: source, count: byteCount))
                } else {
                    for i in 0..<count { // BF16 is the upper half of a Float
                        let bits = UInt16(littleEndian: source.loadUnaligned(fromByteOffset: i * 2, as: UInt16.self))
                        floats[i] = Float(bitPattern: UInt32(bits) << 16)
                    }
                }
                initialized = count
            }
        }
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
    /// `.q8q4` quantizes Conformer encoder linear weights to per-row symmetric INT8 (stored as
    /// `<name>.i8` with `f32` scales `<name>.i8.s`) and decoder linear weights + output head to group-32
    /// 4-bit (`<name>.q4` with `f16` scale/offset pairs `<name>.q4.s`), cutting Cohere 2B on disk and in
    /// unified RAM from ~4.1 GiB to ~2.1 GiB with zero measured WER loss across 545 clips. Callers pick
    /// `.q8q4` only on GPUs where the INT8 kernels are validated (Apple GPU family 9, M3 and newer).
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

    /// A new `weights.bin`: every tensor starts on a page, so Metal can map the file without copying.
    private struct WeightsWriter {
        private let file: FileHandle
        private(set) var byteCount = 0
        private(set) var tensors: [String: CohereMetalIndex.TensorEntry] = [:]

        init(_ url: URL) throws {
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            file = try FileHandle(forWritingTo: url)
        }

        private mutating func padToPage() throws {
            let padding = (pageAlignment - byteCount % pageAlignment) % pageAlignment
            try file.write(contentsOf: Data(count: padding))
            byteCount += padding
        }

        mutating func write(_ name: String, _ bytes: Data, shape: [Int], dtype: String) throws {
            try padToPage()
            tensors[name] = CohereMetalIndex.TensorEntry(offset: byteCount, shape: shape, dtype: dtype)
            try file.write(contentsOf: bytes)
            byteCount += bytes.count
        }

        private mutating func write(_ name: String, _ values: [some BitwiseCopyable], shape: [Int], dtype: String) throws {
            try write(name, values.withUnsafeBytes { Data($0) }, shape: shape, dtype: dtype)
        }

        mutating func writeF32(_ name: String, _ values: [Float], shape: [Int]) throws {
            try write(name, values, shape: shape, dtype: "f32")
        }

        mutating func writeF16(_ name: String, _ values: [Float], shape: [Int]) throws {
            try write(name, float32ToFloat16(values, name: name), shape: shape, dtype: "f16")
        }

        /// Per-row INT8 as `<name>.i8`, its scales as `<name>.i8.s`.
        mutating func writeInt8(_ name: String, _ values: [Float], shape: [Int]) throws {
            let (quantized, scales) = quantizeInt8PerRow(values, rows: shape[0], cols: shape[1])
            try write(name + int8Suffix, quantized, shape: shape, dtype: "i8")
            try writeF32(name + int8Suffix + scaleSuffix, scales, shape: [shape[0]])
        }

        /// Group-32 4-bit as `<name>.q4`, its scale/offset pairs as `<name>.q4.s`.
        mutating func writeQ4(_ name: String, _ values: [Float], shape: [Int]) throws {
            let (packed, scalesAndOffsets) = try quantizeQ4Group32(values, rows: shape[0], cols: shape[1])
            try write(name + q4Suffix, packed, shape: shape, dtype: "q4")
            try write(name + q4Suffix + scaleSuffix, scalesAndOffsets, shape: [shape[0], shape[1] / 32, 2], dtype: "f16")
        }

        /// The file's length is a whole number of pages too.
        mutating func finish() throws {
            try padToPage()
            try file.synchronize()
            try file.close()
        }
    }

    /// Converts a HuggingFace Cohere Transcribe 2.0 / 2.0 Nano snapshot directory into a Metal 4 directory.
    public static func convert(
        sourceDirectory: URL,
        outputDirectory: URL,
        modelID: String,
        quantization: QuantizationMode = .fp16,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) throws -> CohereMetalIndex {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

        let config = try parseHFConfig(at: sourceDirectory.appendingPathComponent("config.json"))
        let mel = parseProcessorConfig(at: sourceDirectory.appendingPathComponent("processor_config.json"))
        let (vocabPieces, specialIDs, tokensConfig) = try parseTokenizer(at: sourceDirectory.appendingPathComponent("tokenizer.json"))
        let (ctcVocab, ctcBlankID) = try parseAlignmentTokenizer(
            at: sourceDirectory.appendingPathComponent("alignment_tokenizer/tokenizer.json"),
            fallbackVocabSize: config.alignment_head_config?.vocab_size ?? 14_965
        )
        progressHandler?(0.05)

        let source = try SafetensorsFile(url: sourceDirectory.appendingPathComponent("model.safetensors"))
        var output = try WeightsWriter(outputDirectory.appendingPathComponent("weights.bin"))

        enum Format { case f32, f16, encoderLinear, decoderLinear }
        func put(_ name: String, _ shape: [Int], _ values: [Float], as format: Format = .f32) throws {
            guard values.count == shape.reduce(1, *) else {
                throw ConversionError.shapeMismatch(name, expected: shape, actual: [values.count])
            }
            switch format {
            case .f32: try output.writeF32(name, values, shape: shape)
            case .encoderLinear where quantization == .q8q4: try output.writeInt8(name, values, shape: shape)
            case .decoderLinear where quantization == .q8q4 && shape[1] % 32 == 0: try output.writeQ4(name, values, shape: shape)
            case .f16, .encoderLinear, .decoderLinear: try output.writeF16(name, values, shape: shape)
            }
        }
        /// Copies one tensor, or several stacked on top of each other.
        func copy(_ name: String, _ shape: [Int], from sources: String..., as format: Format = .f32) throws {
            try put(name, shape, sources.flatMap { try source.readFloats($0) }, as: format)
        }

        // 1. Mel front end (exact FP32 Slaney filterbank + symmetric Hann window)
        try put("mel.filters", [mel.bins, mel.n_fft / 2 + 1], CohereMelFilterbank.slaney(nFFT: mel.n_fft, numMels: mel.bins))
        try put("mel.window", [mel.win], CohereMelFilterbank.hannWindow(length: mel.win))

        // 2. Subsampler
        let encoder = config.encoder_config, D = encoder.hidden_size, F = encoder.intermediate_size
        for (name, layer) in [("conv0", 0), ("dw1", 2), ("pw1", 3), ("dw2", 5), ("pw2", 6)] {
            let isPointwise = name.hasPrefix("pw")
            let p = "encoder.pre_encode.conv.\(layer)."
            try copy("sub.\(name).w", [256, isPointwise ? 256 : 9], from: p + "weight", as: isPointwise ? .f16 : .f32)
            try copy("sub.\(name).b", [256], from: p + "bias")
        }
        // Reorder [D, 256 channels, 16 bins] -> [D, 16, 256] for channel-last activations.
        try put("sub.out.w", [D, 4096], transposed(source.readFloats("encoder.pre_encode.out.weight"), blocks: D, rows: 256, cols: 16), as: .f16)
        try copy("sub.out.b", [D], from: "encoder.pre_encode.out.bias")
        progressHandler?(0.12)

        // 3. Encoder blocks (fold BatchNorm1d into depthwise conv, fuse gate|up and Q|K|V)
        for i in 0..<encoder.num_hidden_layers {
            let p = "encoder.layers.\(i).", o = "enc.\(i)."
            for (ff, short) in [("feed_forward1", "ff1"), ("feed_forward2", "ff2")] {
                let p = p + ff + ".", o = o + short + "."
                try copy(o + "gu.w", [2 * F, D], from: p + "gate_proj.weight", p + "up_proj.weight", as: .encoderLinear)
                try copy(o + "gu.b", [2 * F], from: p + "gate_proj.bias", p + "up_proj.bias")
                try copy(o + "down.w", [D, F], from: p + "down_proj.weight", as: .encoderLinear)
                try copy(o + "down.b", [D], from: p + "down_proj.bias")
            }

            let a = p + "self_attn.", headDim = D / encoder.num_attention_heads
            try copy(o + "attn.qkv.w", [3 * D, D], from: a + "linear_q.weight", a + "linear_k.weight", a + "linear_v.weight", as: .encoderLinear)
            try copy(o + "attn.o.w", [D, D], from: a + "linear_out.weight", as: .encoderLinear)
            try copy(o + "attn.o.b", [D], from: a + "linear_out.bias")
            try copy(o + "attn.qn", [headDim], from: a + "q_norm.weight")
            try copy(o + "attn.kn", [headDim], from: a + "k_norm.weight")

            let c = p + "conv."
            try copy(o + "conv.pw1.w", [2 * D, D], from: c + "pointwise_conv1.weight", as: .encoderLinear)
            try copy(o + "conv.pw1.b", [2 * D], from: c + "pointwise_conv1.bias")
            let kernel = encoder.conv_kernel_size
            var weight = try source.readFloats(c + "depthwise_conv.weight")
            var bias = try source.readFloats(c + "depthwise_conv.bias")
            let normWeight = try source.readFloats(c + "batch_norm.weight"), normBias = try source.readFloats(c + "batch_norm.bias")
            let mean = try source.readFloats(c + "batch_norm.running_mean"), variance = try source.readFloats(c + "batch_norm.running_var")
            for channel in 0..<D {
                let scale = normWeight[channel] / sqrt(variance[channel] + 1e-5)
                for k in 0..<kernel { weight[channel * kernel + k] *= scale }
                bias[channel] = (bias[channel] - mean[channel]) * scale + normBias[channel]
            }
            try put(o + "conv.dw.w", [D, kernel], weight)
            try put(o + "conv.dw.b", [D], bias)
            try copy(o + "conv.pw2.w", [D, D], from: c + "pointwise_conv2.weight", as: .encoderLinear)
            try copy(o + "conv.pw2.b", [D], from: c + "pointwise_conv2.bias")

            for norm in ["norm_feed_forward1", "norm_self_att", "norm_conv", "norm_feed_forward2"] {
                try copy(o + norm, [D], from: p + norm + ".weight")
            }
            progressHandler?(0.12 + 0.63 * Double(i + 1) / Double(encoder.num_hidden_layers))
        }
        try copy("enc.out_norm", [D], from: "encoder.final_norm.weight")

        // 4. Decoder (absorb encoder_bridge into cross K/V)
        let decoder = config.decoder_config, DD = decoder.hidden_size, DF = decoder.intermediate_size, headDim = decoder.head_dim
        let bridge = try source.readFloats("transf_decoder._decoder.encoder_bridge.weight") // [DD, D]
        let embedding = "transf_decoder._decoder.embedding.token_embedding.weight"
        try copy("dec.embed", [decoder.vocab_size, DD], from: embedding, as: .f16)
        if quantization == .q8q4, DD % 32 == 0 {
            try copy("dec.head.w", [decoder.vocab_size, DD], from: embedding, as: .decoderLinear)
        }
        for i in 0..<decoder.num_hidden_layers {
            let p = "transf_decoder._decoder.layers.\(i).", o = "dec.\(i)."

            let sa = p + "self_attention."
            try copy(o + "self.qkv.w", [DD + 2 * decoder.num_key_value_heads * headDim, DD],
                     from: sa + "q_proj.weight", sa + "k_proj.weight", sa + "v_proj.weight", as: .decoderLinear)
            try copy(o + "self.o.w", [DD, DD], from: sa + "o_proj.weight", as: .decoderLinear)
            try copy(o + "self.qn", [headDim], from: sa + "q_norm.weight")
            try copy(o + "self.kn", [headDim], from: sa + "k_norm.weight")

            let ca = p + "cross_attention."
            try copy(o + "cross.q.w", [DD, DD], from: ca + "q_proj.weight", as: .decoderLinear)
            let keysAndValues = try source.readFloats(ca + "k_proj.weight") + source.readFloats(ca + "v_proj.weight") // [2 * DD, DD]
            try put(o + "cross.kv.w", [2 * DD, D], matMul(a: keysAndValues, b: bridge, m: 2 * DD, k: DD, n: D), as: .f16)
            try copy(o + "cross.o.w", [DD, DD], from: ca + "o_proj.weight", as: .decoderLinear)
            try copy(o + "cross.qn", [headDim], from: ca + "q_norm.weight")
            try copy(o + "cross.kn", [headDim], from: ca + "k_norm.weight")

            try copy(o + "mlp.gu.w", [2 * DF, DD], from: p + "ffn.gate_proj.weight", p + "ffn.up_proj.weight", as: .decoderLinear)
            try copy(o + "mlp.down.w", [DD, DF], from: p + "ffn.down_proj.weight", as: .decoderLinear)

            try copy(o + "input_layernorm", [DD], from: p + "self_norm.weight")
            try copy(o + "post_attention_layernorm", [DD], from: p + "cross_norm.weight")
            try copy(o + "final_layernorm", [DD], from: p + "ffn_norm.weight")
            progressHandler?(0.75 + 0.15 * Double(i + 1) / Double(decoder.num_hidden_layers))
        }
        try copy("dec.norm", [DD], from: "transf_decoder._decoder.final_norm.weight")

        // 5. Optional native 10 ms alignment heads (CTC + dilated conv word boundary head)
        var alignment: CohereMetalIndex.AlignmentConfig?
        if let align = config.alignment_head_config,
           source.contains("aux_ctc.heads.\(align.word_timestamp_layer).net.1.weight"),
           source.contains("aux_ctc.boundary_head.out.weight") {
            let ctc = "aux_ctc.heads.\(align.word_timestamp_layer).net.1.", b = "aux_ctc.boundary_head."
            let hidden = align.hidden_size, kernel = align.kernel_size
            try copy("align.ctc.w", [align.vocab_size, D], from: ctc + "weight", as: .f16)
            try copy("align.ctc.b", [align.vocab_size], from: ctc + "bias")
            try copy("align.bnd.enc.w", [hidden, D], from: b + "enc_proj.weight", as: .f16)
            try copy("align.bnd.enc.b", [hidden], from: b + "enc_proj.bias")
            try copy("align.bnd.sub", [8, hidden], from: b + "sub")

            // Conv1d weights [out, in, kernel] -> [out, kernel, in], so im2col rows are [tap0_in, tap1_in, ...].
            func putConv(_ name: String, from p: String, inputs: Int) throws {
                let weight = try transposed(source.readFloats(p + "weight"), blocks: hidden, rows: inputs, cols: kernel)
                try put(name + ".w", [hidden, kernel * inputs], weight, as: .f16)
                try copy(name + ".b", [hidden], from: p + "bias")
            }
            try putConv("align.bnd.mel", from: b + "mel_proj.", inputs: mel.bins)
            for block in align.word_boundary_dilations.indices {
                let p = b + "blocks.\(block).", o = "align.bnd.\(block)."
                try copy(o + "norm.w", [hidden], from: p + "norm.weight")
                try copy(o + "norm.b", [hidden], from: p + "norm.bias")
                try putConv(o + "conv", from: p + "conv.", inputs: hidden)
                try copy(o + "pw.w", [hidden, hidden], from: p + "pw.weight", as: .f16)
                try copy(o + "pw.b", [hidden], from: p + "pw.bias")
            }
            try copy("align.bnd.out.w", [2, hidden], from: b + "out.weight")
            try copy("align.bnd.out.b", [2], from: b + "out.bias")

            alignment = CohereMetalIndex.AlignmentConfig(
                timestamp_layer: align.word_timestamp_layer,
                boundary_layer: align.word_boundary_layer,
                ctc_classes: align.vocab_size,
                blank: ctcBlankID,
                hidden_size: hidden,
                kernel_size: kernel,
                dilations: align.word_boundary_dilations,
                boundary_window_frames: 48,
                boundary_min_duration_frames: 6
            )
        }
        try output.finish()

        let index = CohereMetalIndex(
            format_version: currentFormatVersion,
            config: CohereMetalIndex.Config(
                model: modelID,
                mel: mel,
                encoder: CohereMetalIndex.EncoderConfig(
                    layers: encoder.num_hidden_layers,
                    dim: D,
                    heads: encoder.num_attention_heads,
                    ffn: F,
                    conv_kernel: encoder.conv_kernel_size,
                    eps: encoder.rms_norm_eps,
                    rope_theta: encoder.rope_parameters.rope_theta
                ),
                decoder: CohereMetalIndex.DecoderConfig(
                    layers: decoder.num_hidden_layers,
                    dim: DD,
                    heads: decoder.num_attention_heads,
                    kv_heads: decoder.num_key_value_heads,
                    head_dim: headDim,
                    ffn: DF,
                    vocab: decoder.vocab_size,
                    eps: decoder.rms_norm_eps,
                    rope_theta: decoder.rope_parameters.rope_theta,
                    max_positions: decoder.max_position_embeddings
                ),
                alignment: alignment,
                eos: config.eos_token_id,
                max_length: parseMaxLength(at: sourceDirectory.appendingPathComponent("generation_config.json")) ?? 512,
                tokens: tokensConfig
            ),
            tensors: output.tensors
        )
        try encodeIndex(index).write(to: outputDirectory.appendingPathComponent("index.json"), options: .atomic)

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

    // MARK: Quantized tensor naming & layout

    /// Quantized linear weights never sit under their plain FP16 name. INT8 encoder linears are stored as
    /// `<name>.i8` (per-row `f32` scales `<name>.i8.s`) and 4-bit decoder linears + head as `<name>.q4`
    /// (group-32 `f16` scale/offset pairs `<name>.q4.s`). A build that predates Q8/Q4 (or `0a2d1c2`, which
    /// stored them under the plain name) looks up `<name>`, finds nothing, and refuses to load with
    /// "Missing tensor", instead of binding INT8 / 4-bit bytes as FP16 and transcribing garbage.
    public static let int8Suffix = ".i8"
    public static let q4Suffix = ".q4"
    public static let scaleSuffix = ".s"

    static let encoderLinearSuffixes = [
        ".ff1.gu.w", ".ff1.down.w", ".attn.qkv.w", ".attn.o.w",
        ".conv.pw1.w", ".conv.pw2.w", ".ff2.gu.w", ".ff2.down.w",
    ]
    static let decoderLinearSuffixes = [
        ".self.qkv.w", ".self.o.w", ".cross.q.w", ".cross.o.w", ".mlp.gu.w", ".mlp.down.w",
    ]

    /// Where a logical weight (`enc.0.ff1.gu.w`, `dec.head.w`, `sub.out.w`, ...) is stored in `index.json`.
    public struct StoredTensor: Sendable, Equatable {
        /// Key in `index.tensors` (`<name>`, `<name>.i8`, or `<name>.q4`).
        public let name: String
        public let entry: CohereMetalIndex.TensorEntry

        public var isQuantized: Bool { entry.dtype == "i8" || entry.dtype == "q4" }
        /// Key of the scale tensor for INT8 / 4-bit weights (`<stored name>.s`), nil otherwise.
        public var scaleName: String? { isQuantized ? name + CohereMetalModelConverter.scaleSuffix : nil }
    }

    /// Resolves a logical weight name: `<name>.i8`, then `<name>.q4`, then `<name>` itself (FP16/FP32, or an
    /// unsuffixed `0a2d1c2` INT8 / 4-bit tensor whose scales are `<name>.s`).
    public static func storedTensor(
        _ name: String,
        in tensors: [String: CohereMetalIndex.TensorEntry]
    ) -> StoredTensor? {
        if let entry = tensors[name + int8Suffix] { return StoredTensor(name: name + int8Suffix, entry: entry) }
        if let entry = tensors[name + q4Suffix] { return StoredTensor(name: name + q4Suffix, entry: entry) }
        guard let entry = tensors[name] else { return nil }
        return StoredTensor(name: name, entry: entry)
    }

    /// True if `name` is one of the 8 Conformer encoder linear weight matrices per block quantized to INT8.
    public static func isEncoderLinearWeight(_ name: String) -> Bool {
        guard name.hasPrefix("enc.") else { return false }
        return encoderLinearSuffixes.contains { name.hasSuffix($0) }
    }

    /// True if `name` is one of the 6 decoder linear weight matrices per block pre-packed to 4-bit.
    public static func isDecoderLinearWeight(_ name: String) -> Bool {
        guard name.hasPrefix("dec.") else { return false }
        return decoderLinearSuffixes.contains { name.hasSuffix($0) }
    }

    /// Every logical weight a Q8/Q4 export quantizes, with its quantized dtype, from the index's layer counts.
    public static func quantizableLinearNames(_ index: CohereMetalIndex) -> [(name: String, dtype: String)] {
        var names: [(name: String, dtype: String)] = []
        for i in 0..<max(0, index.config.encoder.layers) {
            for suffix in encoderLinearSuffixes { names.append(("enc.\(i)\(suffix)", "i8")) }
        }
        for i in 0..<max(0, index.config.decoder.layers) {
            for suffix in decoderLinearSuffixes { names.append(("dec.\(i)\(suffix)", "q4")) }
        }
        names.append(("dec.head.w", "q4"))
        return names
    }

    /// How an installed Metal 4 model stores its encoder/decoder linear weights.
    public enum WeightLayout: String, Sendable, Equatable {
        /// Every linear is FP16 (pre-Q8/Q4 export, or a Mac whose GPU is not cleared for the INT8 kernels).
        case fp16
        /// Every linear is INT8 / 4-bit under `.i8` / `.q4` names (the current layout).
        case q8q4
        /// Every linear is INT8 / 4-bit, some under their plain name (`0a2d1c2`): needs an `index.json` re-key only.
        case legacyUnsuffixedQ8Q4
        /// A mix of FP16 and quantized linears, or missing/unknown ones.
        case mixed
    }

    public static func weightLayout(_ index: CohereMetalIndex) -> WeightLayout {
        var fp16 = 0, suffixed = 0, legacy = 0, other = 0
        let embedCols = index.tensors["dec.embed"]?.shape.last ?? 0
        for (name, quantizedDType) in quantizableLinearNames(index) {
            guard let stored = storedTensor(name, in: index.tensors) else {
                // FP16 exports carry no separate head; the decoder packs `dec.embed` at load.
                if name == "dec.head.w" {
                    if embedCols > 0, embedCols % 32 == 0 { fp16 += 1 }
                } else {
                    other += 1
                }
                continue
            }
            switch stored.entry.dtype {
            case quantizedDType:
                if stored.name == name { legacy += 1 } else { suffixed += 1 }
            case "f16":
                // A 4-bit export keeps decoder matrices whose width is not a multiple of 32 in FP16.
                if quantizedDType == "q4", (stored.entry.shape.last ?? 0) % 32 != 0 { continue }
                fp16 += 1
            default:
                other += 1
            }
        }
        if other > 0 { return .mixed }
        if fp16 == 0, legacy == 0, suffixed > 0 { return .q8q4 }
        if fp16 == 0, legacy > 0 { return .legacyUnsuffixedQ8Q4 }
        if suffixed == 0, legacy == 0 { return .fp16 }
        return .mixed
    }

    /// True when an installed Metal 4 model index stores every encoder linear as `.i8` and every decoder
    /// linear + `dec.head.w` (when widths are multiples of 32) as `.q4`, each with its scales.
    public static func isQuantizedQ8Q4(_ index: CohereMetalIndex) -> Bool {
        weightLayout(index) == .q8q4
    }

    /// Whether any tensor in the index is INT8 or 4-bit (either naming).
    public static func containsQuantizedTensors(_ index: CohereMetalIndex) -> Bool {
        index.tensors.values.contains { $0.dtype == "i8" || $0.dtype == "q4" }
    }

    /// Why an index cannot be trusted against a `weights.bin` of `weightsByteCount` bytes, or nil when every
    /// tensor lies inside the file and every INT8 / 4-bit tensor has a scale tensor of the right dtype and shape.
    public static func validationFailure(_ index: CohereMetalIndex, weightsByteCount: Int) -> String? {
        for (name, entry) in index.tensors {
            guard let nBytes = byteCount(for: entry),
                  entry.offset >= 0,
                  entry.offset <= weightsByteCount,
                  nBytes <= weightsByteCount - entry.offset else {
                return "tensor '\(name)' (\(entry.dtype) \(entry.shape) at \(entry.offset)) lies outside weights.bin (\(weightsByteCount) bytes)"
            }
            switch entry.dtype {
            case "i8":
                guard entry.shape.count == 2,
                      let scale = index.tensors[name + scaleSuffix],
                      scale.dtype == "f32",
                      scale.shape == [entry.shape[0]] else {
                    return "INT8 tensor '\(name)' has no f32 scales '\(name)\(scaleSuffix)' of shape [\(entry.shape.first ?? 0)]"
                }
            case "q4":
                guard entry.shape.count == 2, entry.shape[1] % 32 == 0,
                      let scale = index.tensors[name + scaleSuffix],
                      scale.dtype == "f16",
                      scale.shape == [entry.shape[0], entry.shape[1] / 32, 2] else {
                    return "4-bit tensor '\(name)' has no f16 scale/offset pairs '\(name)\(scaleSuffix)'"
                }
            default:
                break
            }
        }
        return nil
    }

    /// The `.i8` / `.q4` names of an index's unsuffixed `0a2d1c2` INT8 / 4-bit tensors and their `.s` scales.
    private static func legacyRenames(in index: CohereMetalIndex) -> [String: String] {
        var renames: [String: String] = [:]
        for (name, entry) in index.tensors {
            guard let suffix = ["i8": int8Suffix, "q4": q4Suffix][entry.dtype], !name.hasSuffix(suffix) else { continue }
            renames[name] = name + suffix
            renames[name + scaleSuffix] = name + suffix + scaleSuffix
        }
        return renames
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
        values.withUnsafeBufferPointer { values in
            quantized.withUnsafeMutableBufferPointer { quantized in
                scales.withUnsafeMutableBufferPointer { scales in
                    forEachRow(rows, cols: cols) { r in
                        let row = values.baseAddress! + r * cols
                        var maxAbs: Float = 0
                        vDSP_maxmgv(row, 1, &maxAbs, vDSP_Length(cols))
                        scales[r] = maxAbs / 127
                        let inverse = maxAbs > 0 ? 127 / maxAbs : 0
                        for c in 0..<cols {
                            quantized[r * cols + c] = Int8(min(127, max(-127, (row[c] * inverse).rounded(.toNearestOrEven))))
                        }
                    }
                }
            }
        }
        return (quantized, scales)
    }

    /// Calls `body` for every row, on several cores for a large matrix. Each row must write only its own output.
    private static func forEachRow(_ rows: Int, cols: Int, _ body: (Int) -> Void) {
        let chunks = rows * cols >= 65_536 ? min(rows, 16) : 1
        withoutActuallyEscaping(body) { body in
            nonisolated(unsafe) let body = body
            DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                for row in (rows * chunk / chunks)..<(rows * (chunk + 1) / chunks) { body(row) }
            }
        }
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
        var scalesAndOffsets = [UInt16](repeating: 0, count: rows * groups * 2)
        values.withUnsafeBufferPointer { values in
            packed.withUnsafeMutableBufferPointer { packed in
                scalesAndOffsets.withUnsafeMutableBufferPointer { scalesAndOffsets in
                    forEachRow(rows, cols: cols) { r in
                        for group in (r * groups)..<((r + 1) * groups) {
                            let source = values.baseAddress! + group * 32
                            var low: Float = 65_504, high: Float = -65_504
                            for j in 0..<32 {
                                low = min(low, source[j])
                                high = max(high, source[j])
                            }
                            // Quantize with the FP16 scale and offset the GPU will read, not the exact ones.
                            let scaleBits = floatToFloat16Bits((high - low) / 15), offsetBits = floatToFloat16Bits(low)
                            let scale = float16BitsToFloat(scaleBits), offset = float16BitsToFloat(offsetBits)
                            let inverse = scale > 0 ? 1 / scale : 0
                            scalesAndOffsets[group * 2] = scaleBits
                            scalesAndOffsets[group * 2 + 1] = offsetBits
                            func nibble(_ j: Int) -> UInt8 {
                                UInt8(min(15, max(0, ((source[j] - offset) * inverse).rounded(.toNearestOrEven))))
                            }
                            for j in 0..<16 { packed[group * 16 + j] = nibble(j) | (nibble(j + 16) << 4) }
                        }
                    }
                }
            }
        }
        return (packed, scalesAndOffsets)
    }

    // MARK: In-place FP16 → Q8/Q4 upgrade

    /// What `upgradeInstalledDirectory` did.
    public enum UpgradeOutcome: String, Sendable, Equatable {
        /// Already `.i8` / `.q4`; nothing changed.
        case alreadyQuantized
        /// A `0a2d1c2` folder: `index.json` re-keyed to `.i8` / `.q4` names; `weights.bin` untouched.
        case rekeyed
        /// FP16 linears quantized into a new folder that atomically replaced the old one.
        case quantized
        /// Another thread or process holds the upgrade lock (`.skipIfBusy` only); nothing changed.
        case busy
    }

    public enum UpgradeLockMode: Sendable {
        /// Block until the upgrade lock is free (CLI verifiers).
        case wait
        /// Return `.busy` at once if another thread or process is upgrading (the app's background upgrade).
        case skipIfBusy
    }

    public enum UpgradeError: Error, LocalizedError, Sendable, Equatable {
        case lockFailed(String)
        case sourceChanged(String)
        case invalidModel(String)

        public var errorDescription: String? {
            switch self {
            case .lockFailed(let why): "Could not take the Cohere Q8/Q4 upgrade lock: \(why)"
            case .sourceChanged(let why): "Cohere model folder changed during the Q8/Q4 upgrade (\(why)); left it as it is."
            case .invalidModel(let why): "Cohere model folder can't be upgraded: \(why)"
            }
        }
    }

    /// The lock file every upgrade of `modelDirectory` holds (`flock`, shared by all threads and processes).
    public static func upgradeLockURL(for modelDirectory: URL) -> URL {
        modelDirectory.deletingLastPathComponent()
            .appendingPathComponent(".\(modelDirectory.lastPathComponent).q8q4.lock", isDirectory: false)
    }

    /// Upgrades an installed Metal 4 folder (`weights.bin` + `index.json`) in place to the `.i8` / `.q4` layout
    /// with no network access, keeping the subsampler, cross-KV, embedding, and 10 ms alignment weights byte-identical.
    ///
    /// - Holds an exclusive `flock` on `upgradeLockURL(for:)` for the whole upgrade, so app stores, verifiers,
    ///   and other processes never upgrade the same folder at once.
    /// - A `0a2d1c2` folder only gets `index.json` re-keyed (atomic `rename`).
    /// - An FP16 folder is quantized into a temporary folder on the same volume (`URL.replacementDirectory`, which
    ///   macOS deletes if this process dies), `fsync`ed, then swapped with the original by one
    ///   `renamex_np(RENAME_SWAP)`. The swap fails rather than resurrect a folder deleted mid-upgrade, and the
    ///   upgrade aborts if `index.json` or `weights.bin` changed since it started. The old FP16 files are deleted
    ///   after the swap; a runner that already mapped them keeps reading them until it lets go.
    @discardableResult
    public static func upgradeInstalledDirectory(
        _ modelDirectory: URL,
        lockMode: UpgradeLockMode = .wait
    ) throws -> UpgradeOutcome {
        try upgradeInstalledDirectory(modelDirectory, lockMode: lockMode, beforeSwap: { _ in })
    }

    /// `beforeSwap` gets the staging folder once it is complete, before the source check + swap (tests only).
    static func upgradeInstalledDirectory(
        _ modelDirectory: URL,
        lockMode: UpgradeLockMode,
        beforeSwap: (URL) throws -> Void
    ) throws -> UpgradeOutcome {
        let fm = FileManager.default
        let lockFD = open(upgradeLockURL(for: modelDirectory).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard lockFD >= 0 else { throw UpgradeError.lockFailed(String(cString: strerror(errno))) }
        defer { close(lockFD) } // closing the descriptor releases the flock
        while flock(lockFD, lockMode == .wait ? LOCK_EX : (LOCK_EX | LOCK_NB)) != 0 {
            if errno == EINTR { continue }
            if errno == EWOULDBLOCK { return .busy }
            throw UpgradeError.lockFailed(String(cString: strerror(errno)))
        }

        let indexURL = modelDirectory.appendingPathComponent("index.json")
        let weightsURL = modelDirectory.appendingPathComponent("weights.bin")
        let sourceBefore = try SourceIdentity(modelDirectory)
        let oldIndex = try JSONDecoder().decode(CohereMetalIndex.self, from: Data(contentsOf: indexURL))
        if let failure = validationFailure(oldIndex, weightsByteCount: sourceBefore.weightsSize) {
            throw UpgradeError.invalidModel(failure)
        }

        let layout = weightLayout(oldIndex)
        switch layout {
        case .q8q4:
            return .alreadyQuantized
        case .legacyUnsuffixedQ8Q4:
            let renames = legacyRenames(in: oldIndex)
            let tensors = Dictionary(uniqueKeysWithValues: oldIndex.tensors.map { (renames[$0.key] ?? $0.key, $0.value) })
            let rekeyed = CohereMetalIndex(format_version: oldIndex.format_version, config: oldIndex.config, tensors: tensors)
            let tmpURL = modelDirectory.appendingPathComponent(".index.json.rekey-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: tmpURL) }
            try writeSynced(encodeIndex(rekeyed), to: tmpURL)
            try beforeSwap(modelDirectory)
            guard try SourceIdentity(modelDirectory) == sourceBefore else {
                throw UpgradeError.sourceChanged("index.json or weights.bin was replaced")
            }
            guard rename(tmpURL.path, indexURL.path) == 0 else {
                throw UpgradeError.sourceChanged("could not replace index.json: \(String(cString: strerror(errno)))")
            }
            return .rekeyed
        case .fp16, .mixed:
            break
        }

        let mapped = try Data(contentsOf: weightsURL, options: .alwaysMapped)
        guard mapped.count == sourceBefore.weightsSize else {
            throw UpgradeError.sourceChanged("weights.bin changed size while opening it")
        }
        let stagingDir = try modelDirectory.replacementDirectory()
        // After a successful swap this path holds the old FP16 folder, so this also deletes it.
        defer { try? fm.removeItem(at: stagingDir) }

        // Copy auxiliary vocab/metadata files into the atomic swap directory.
        for file in ["vocab.json", "ctc_vocab.json"] {
            let src = modelDirectory.appendingPathComponent(file)
            if fm.fileExists(atPath: src.path) {
                try fm.copyItem(at: src, to: stagingDir.appendingPathComponent(file))
            }
        }

        var output = try WeightsWriter(stagingDir.appendingPathComponent("weights.bin"))

        // `validationFailure` already proved every entry lies inside `mapped`.
        func bytes(of entry: CohereMetalIndex.TensorEntry) -> Data {
            mapped.subdata(in: entry.offset..<(entry.offset + byteCount(for: entry)!))
        }
        func floats(of entry: CohereMetalIndex.TensorEntry) -> [Float] {
            mapped.withUnsafeBytes { float16ToFloat32($0.baseAddress! + entry.offset, count: byteCount(for: entry)! / 2) }
        }

        let renames = legacyRenames(in: oldIndex)
        let hasHead = storedTensor("dec.head.w", in: oldIndex.tensors) != nil
        // Preserve original file order so layout stays deterministic and streaming-friendly.
        for (name, entry) in oldIndex.tensors.sorted(by: { $0.value.offset < $1.value.offset }) {
            let isMatrix = entry.dtype == "f16" && entry.shape.count == 2
            let canPack = isMatrix && entry.shape[1] % 32 == 0
            if isEncoderLinearWeight(name), isMatrix {
                try output.writeInt8(name, floats(of: entry), shape: entry.shape)
            } else if isDecoderLinearWeight(name), canPack {
                try output.writeQ4(name, floats(of: entry), shape: entry.shape)
            } else {
                try output.write(renames[name] ?? name, bytes(of: entry), shape: entry.shape, dtype: entry.dtype)
                if name == "dec.embed", !hasHead, canPack {
                    try output.writeQ4("dec.head.w", floats(of: entry), shape: entry.shape)
                }
            }
        }
        try output.finish()

        let newIndex = CohereMetalIndex(format_version: oldIndex.format_version, config: oldIndex.config, tensors: output.tensors)
        if let failure = validationFailure(newIndex, weightsByteCount: output.byteCount) {
            throw UpgradeError.invalidModel("upgraded index failed validation: \(failure)")
        }
        try writeSynced(encodeIndex(newIndex), to: stagingDir.appendingPathComponent("index.json"))
        stagingDir.excludeFromBackup()

        try beforeSwap(stagingDir)
        guard try SourceIdentity(modelDirectory) == sourceBefore else {
            throw UpgradeError.sourceChanged("index.json or weights.bin was replaced")
        }
        guard renamex_np(stagingDir.path, modelDirectory.path, UInt32(RENAME_SWAP)) == 0 else {
            let code = errno
            if code == ENOENT { throw UpgradeError.sourceChanged("the model folder was removed") }
            throw UpgradeError.sourceChanged("swap failed: \(String(cString: strerror(code)))")
        }
        return .quantized
    }

    private static func encodeIndex(_ index: CohereMetalIndex) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(index)
    }

    /// Writes `data` to a new file at `url` and `fsync`s it before returning.
    private static func writeSynced(_ data: Data, to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw UpgradeError.invalidModel("could not create \(url.path)")
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    /// Identity of a model folder and its two data files, to detect a swap or re-download mid-upgrade.
    private struct SourceIdentity: Equatable {
        let folder: [Int64]
        let index: [Int64]
        let weights: [Int64]
        var weightsSize: Int { Int(weights[2]) }

        init(_ folder: URL) throws {
            func identity(_ url: URL) throws -> [Int64] {
                var info = stat()
                guard stat(url.path, &info) == 0 else {
                    throw UpgradeError.sourceChanged("\(url.lastPathComponent) is missing")
                }
                return [Int64(info.st_dev), Int64(bitPattern: UInt64(info.st_ino)), Int64(info.st_size),
                        Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec)]
            }
            // Device + inode only: the folder's own mtime moves whenever anything inside it is created.
            self.folder = Array(try identity(folder).prefix(2))
            self.index = try identity(folder.appendingPathComponent("index.json"))
            self.weights = try identity(folder.appendingPathComponent("weights.bin"))
        }
    }

    // MARK: - Numeric Helpers

    /// One value to FP16 (round-to-nearest-even). `Float16` doesn't exist on Intel, where nothing gets this far: Cohere
    /// needs a Metal 4 GPU.
    public static func floatToFloat16Bits(_ value: Float) -> UInt16 {
        #if arch(arm64)
        return Float16(value).bitPattern
        #else
        fatalError("Cohere conversion needs Apple silicon")
        #endif
    }

    public static func float16BitsToFloat(_ bits: UInt16) -> Float {
        #if arch(arm64)
        return Float(Float16(bitPattern: bits))
        #else
        fatalError("Cohere conversion needs Apple silicon")
        #endif
    }

    private static func float32ToFloat16(_ values: [Float], name: String) throws -> [UInt16] {
        var maxAbs: Float = 0
        vDSP_maxmgv(values, 1, &maxAbs, vDSP_Length(values.count))
        guard maxAbs.isFinite, maxAbs <= 65_504 else { throw ConversionError.fp16Overflow(name) }
        return values.withUnsafeBytes { source in
            [UInt16](unsafeUninitializedCapacity: values.count) { halves, initialized in
                var input = vImageRow(UnsafeMutableRawPointer(mutating: source.baseAddress!), count: values.count, elementSize: 4)
                var output = vImageRow(halves.baseAddress!, count: values.count, elementSize: 2)
                vImageConvert_PlanarFtoPlanar16F(&input, &output, 0)
                initialized = values.count
            }
        }
    }

    static func float16ToFloat32(_ source: UnsafeRawPointer, count: Int) -> [Float] {
        [Float](unsafeUninitializedCapacity: count) { floats, initialized in
            guard count > 0 else { return }
            var input = vImageRow(UnsafeMutableRawPointer(mutating: source), count: count, elementSize: 2)
            var output = vImageRow(floats.baseAddress!, count: count, elementSize: 4)
            vImageConvert_Planar16FtoPlanarF(&input, &output, 0)
            initialized = count
        }
    }

    private static func vImageRow(_ data: UnsafeMutableRawPointer, count: Int, elementSize: Int) -> vImage_Buffer {
        vImage_Buffer(data: data, height: 1, width: vImagePixelCount(count), rowBytes: count * elementSize)
    }

    private static func matMul(a: [Float], b: [Float], m: Int, k: Int, n: Int) -> [Float] {
        var out = [Float](repeating: 0, count: m * n)
        vDSP_mmul(a, 1, b, 1, &out, 1, vDSP_Length(m), vDSP_Length(n), vDSP_Length(k))
        return out
    }

    /// `[blocks, rows, cols]` as `[blocks, cols, rows]`.
    private static func transposed(_ values: [Float], blocks: Int, rows: Int, cols: Int) throws -> [Float] {
        guard values.count == blocks * rows * cols else {
            throw ConversionError.shapeMismatch("transpose", expected: [blocks, rows, cols], actual: [values.count])
        }
        var out = [Float](repeating: 0, count: values.count)
        for block in stride(from: 0, to: values.count, by: rows * cols) {
            for row in 0..<rows {
                for col in 0..<cols { out[block + col * rows + row] = values[block + row * cols + col] }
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
    }

    private static func parseHFConfig(at url: URL) throws -> RawHFConfig {
        do {
            return try JSONDecoder().decode(RawHFConfig.self, from: Data(contentsOf: url))
        } catch {
            throw ConversionError.invalidConfig(error.localizedDescription)
        }
    }

    private static func parseProcessorConfig(at url: URL) -> CohereMetalIndex.MelConfig {
        let config = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]) ?? [:]
        let extractor = config["feature_extractor"] as? [String: Any] ?? config
        func value<Value>(_ key: String, _ fallback: Value) -> Value { extractor[key] as? Value ?? fallback }
        return CohereMetalIndex.MelConfig(
            n_fft: value("n_fft", 512),
            hop: value("hop_length", 160),
            win: value("win_length", 400),
            bins: value("feature_size", 128),
            preemphasis: value("preemphasis", 0.97),
            log_guard: pow(2.0, -24.0),
            norm_eps: 1e-5,
            max_clip_s: value("max_audio_clip_s", 35.0),
            overlap_s: value("overlap_chunk_second", 5.0),
            min_energy_window: value("min_energy_window_samples", 1_600)
        )
    }

    private static func parseMaxLength(at url: URL) -> Int? {
        let config = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return config?["max_length"] as? Int
    }

    /// A `tokenizer.json`'s vocabulary, and its added tokens (which win over a vocabulary piece with the same ID).
    private static func readTokenizer(at url: URL) throws -> (vocab: [String: Int], added: [String: Int]) {
        guard let tokenizer = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              let vocab = (tokenizer["model"] as? [String: Any])?["vocab"] as? [String: Int] else {
            throw ConversionError.invalidTokenizer("missing model.vocab in \(url.path)")
        }
        var added: [String: Int] = [:]
        for token in tokenizer["added_tokens"] as? [[String: Any]] ?? [] {
            if let id = token["id"] as? Int, let content = token["content"] as? String { added[content] = id }
        }
        return (vocab, added)
    }

    /// Token texts by ID, empty where an ID has none, for at least `count` IDs.
    private static func pieceTable(vocab: [String: Int], added: [String: Int], count: Int = 0) -> [String] {
        let highest = max(vocab.values.max() ?? 0, added.values.max() ?? 0)
        var pieces = [String](repeating: "", count: max(count, highest + 1))
        for tokens in [vocab, added] {
            for (piece, id) in tokens where id >= 0 { pieces[id] = piece }
        }
        return pieces
    }

    private static func parseTokenizer(at url: URL) throws -> (
        pieces: [String],
        specialIDs: [Int],
        tokens: CohereMetalIndex.TokensConfig
    ) {
        let (vocab, added) = try readTokenizer(at: url)
        func id(_ token: String) -> Int? { added[token] ?? vocab[token] }
        var languages = ["auto": id("<|unklang|>") ?? 21]
        for code in CohereModelCatalog.supportedLanguageCodes { languages[code] = id("<|\(code)|>") }
        let tokens = CohereMetalIndex.TokensConfig(
            prompt_prefix: [
                id("\u{2581}") ?? 13_764,
                id("<|startofcontext|>") ?? 7,
                id("<|startoftranscript|>") ?? 4,
                id("<|pnc|>") ?? 5,
            ],
            languages: languages,
            modes: ["verbatim": id("<|verbatim|>") ?? 221, "clean": id("<|clean|>") ?? 222]
        )
        return (pieceTable(vocab: vocab, added: added), Set(added.values).sorted(), tokens)
    }

    private static func parseAlignmentTokenizer(
        at url: URL,
        fallbackVocabSize: Int
    ) throws -> (pieces: [String], blankID: Int) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ([], max(0, fallbackVocabSize - 1))
        }
        let (vocab, added) = try readTokenizer(at: url)
        return (pieceTable(vocab: vocab, added: added, count: fallbackVocabSize), vocab["\u{2581}"] ?? fallbackVocabSize - 1)
    }
}
#endif
