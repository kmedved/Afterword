#if os(macOS)
import AfterwordCore
import Darwin
import Foundation
import Metal
import os

enum CohereMetalError: LocalizedError, Sendable {
    case unavailable(String)
    case missingModel(String)
    case badModel(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let why): why
        case .missingModel(let path): "Cohere Metal 4 model files are missing at \(path)."
        case .badModel(let why): "Cohere Metal 4 model is not usable: \(why)"
        }
    }
}

// MARK: - Device & Shaders

/// This Mac's GPU, and `CohereMetalKernels.metal` compiled for it (adapted from BradleyFarquharson/cohere-metal, MIT).
enum CohereMetalAvailability {
    fileprivate static let device = MTLCreateSystemDefaultDevice()
    private static let kernelsURL = Bundle.main.url(forResource: "CohereMetalKernels", withExtension: "metal")

    /// Fast hardware/bundle capability check safe for SwiftUI view bodies (no shader compilation).
    static let isSupported = device.map { $0.supportsFamily(.metal4) && $0.supportsFamily(.apple7) } == true && kernelsURL != nil

    /// Whether this Mac converts and upgrades Cohere Metal 4 weights to INT8 / 4-bit (Q8/Q4) and loads such
    /// folders: Apple GPU family 9 (M3) and newer, where those kernels were validated (M3/M4 upstream, M5 here).
    /// Older GPUs keep FP16 weights.
    static let supportsQuantizedWeights = isSupported && device?.supportsFamily(.apple9) == true

    /// Whether the bundled shaders compile on this GPU. Call off the main thread, before downloading weights.
    static var canCompileShaders: Bool { (try? library()) != nil }

    private static let compiled = OSAllocatedUnfairLock<MTLLibrary?>(uncheckedState: nil)

    /// The compiled kernels. A failed compile isn't remembered: a transient one succeeds next time.
    fileprivate static func library() throws -> MTLLibrary {
        try compiled.withLockUnchecked { compiled in
            if let compiled { return compiled }
            guard isSupported, let device, let kernelsURL else {
                throw CohereMetalError.unavailable("Cohere needs Metal 4, which this Mac's GPU doesn't support.")
            }
            let options = MTLCompileOptions()
            options.languageVersion = .version4_0
            options.mathMode = .fast
            do {
                let library = try device.makeLibrary(source: String(contentsOf: kernelsURL, encoding: .utf8), options: options)
                compiled = library
                return library
            } catch {
                throw CohereMetalError.unavailable("Metal 4 shader compile failed: \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - GPU Pipeline Cache & Mapped Weights

private final class CohereMetalGPU {
    private struct PipelineKey: Hashable {
        let name: String
        let epilogue: Int32?
        let hasBias, gated, norm: Bool?
    }

    let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary
    private var pipelines: [PipelineKey: MTLComputePipelineState] = [:]

    init() throws {
        library = try CohereMetalAvailability.library()
        guard let device = CohereMetalAvailability.device, let queue = device.makeCommandQueue() else {
            throw CohereMetalError.unavailable("Failed creating Metal command queue.")
        }
        self.device = device
        self.queue = queue
    }

    func makeBuffer(_ byteCount: Int) throws -> MTLBuffer {
        guard let buffer = device.makeBuffer(length: max(byteCount, 16), options: .storageModeShared) else {
            throw CohereMetalError.unavailable("Failed allocating \(byteCount)-byte Metal buffer")
        }
        return buffer
    }

    func makeBuffer(_ values: [Float]) throws -> MTLBuffer {
        let buffer = try makeBuffer(values.count * MemoryLayout<Float>.stride)
        values.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        return buffer
    }

    /// Encodes `body` into a new command buffer and starts it.
    func submit(_ body: (MTLComputeCommandEncoder) throws -> Void) throws -> MTLCommandBuffer {
        guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else {
            throw CohereMetalError.unavailable("Failed creating Metal command buffer.")
        }
        do {
            try body(encoder)
        } catch {
            encoder.endEncoding() // Metal asserts when an encoder goes away without it
            throw error
        }
        encoder.endEncoding()
        commands.commit()
        return commands
    }

    func pipeline(_ name: String, epi: Int32? = nil, hasBias: Bool? = nil, gated: Bool? = nil, norm: Bool? = nil) throws -> MTLComputePipelineState {
        let key = PipelineKey(name: name, epilogue: epi, hasBias: hasBias, gated: gated, norm: norm)
        if let cached = pipelines[key] { return cached }
        let constants = MTLFunctionConstantValues()
        if var v = epi { constants.setConstantValue(&v, type: .int, index: 0) }
        if var v = hasBias { constants.setConstantValue(&v, type: .bool, index: 1) }
        if var v = gated { constants.setConstantValue(&v, type: .bool, index: 2) }
        if var v = norm { constants.setConstantValue(&v, type: .bool, index: 4) }
        let function = try library.makeFunction(name: name, constantValues: constants)
        let state = try device.makeComputePipelineState(function: function)
        pipelines[key] = state
        return state
    }
}

private final class CohereMetalWeights {
    let index: CohereMetalIndex
    let buffer: MTLBuffer
    /// Logical weight name -> where it is stored, for every INT8 / 4-bit weight (`.i8`, `.q4`, or `0a2d1c2`'s
    /// unsuffixed layout). Every other name is stored under itself.
    private let quantized: [String: CohereMetalModelConverter.StoredTensor]

    /// Reads `index.json` and maps `weights.bin` through one descriptor of the model folder (`openat`), so an
    /// upgrade or re-download that atomically swaps the folder can never pair one version's index with the
    /// other's weights. Every tensor is then checked against the mapped length, and every INT8 / 4-bit tensor
    /// must carry scales of the right dtype and shape.
    init(device: MTLDevice, folder: URL) throws {
        let dirFD = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dirFD >= 0 else { throw CohereMetalError.missingModel(folder.path) }
        defer { close(dirFD) }

        let indexFD = openat(dirFD, "index.json", O_RDONLY | O_CLOEXEC)
        guard indexFD >= 0 else { throw CohereMetalError.missingModel(folder.appendingPathComponent("index.json").path) }
        let indexData = try FileHandle(fileDescriptor: indexFD, closeOnDealloc: true).readToEnd() ?? Data()
        let index = try JSONDecoder().decode(CohereMetalIndex.self, from: indexData)
        guard index.format_version >= CohereMetalModelConverter.currentFormatVersion else {
            throw CohereMetalError.badModel("Outdated Metal weight format v\(index.format_version)")
        }

        let fd = openat(dirFD, "weights.bin", O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw CohereMetalError.missingModel(folder.appendingPathComponent("weights.bin").path) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw CohereMetalError.badModel("Cannot stat weights.bin")
        }
        let length = Int(info.st_size)
        guard length > 0, length % Int(getpagesize()) == 0 else {
            throw CohereMetalError.badModel("weights.bin size (\(length)) is not page-aligned")
        }
        if let failure = CohereMetalModelConverter.validationFailure(index, weightsByteCount: length) {
            throw CohereMetalError.badModel(failure)
        }
        var quantized: [String: CohereMetalModelConverter.StoredTensor] = [:]
        for (name, _) in CohereMetalModelConverter.quantizableLinearNames(index) {
            if let stored = CohereMetalModelConverter.storedTensor(name, in: index.tensors), stored.isQuantized {
                quantized[name] = stored
            }
        }
        if !quantized.isEmpty, !CohereMetalAvailability.supportsQuantizedWeights {
            throw CohereMetalError.unavailable(
                "This Cohere model folder holds INT8/4-bit weights, which need an M3 or newer GPU. Remove and re-download the model."
            )
        }
        self.index = index
        self.quantized = quantized

        guard let pointer = mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0), pointer != MAP_FAILED else {
            throw CohereMetalError.badModel("mmap failed for weights.bin")
        }
        // The buffer owns the mapping and unmaps it when Metal releases the buffer, not when this object goes
        // away while a command buffer that reads the weights may still be in flight (upstream cohere-metal d9926b8).
        guard let buffer = device.makeBuffer(
            bytesNoCopy: pointer,
            length: length,
            options: .storageModeShared,
            deallocator: { pointer, length in munmap(pointer, length) }
        ) else {
            munmap(pointer, length)
            throw CohereMetalError.badModel("Could not wrap weights.bin in Metal buffer")
        }
        self.buffer = buffer
    }

    /// A weight matrix's offset, shape, and dtype (`f16`, `i8`, `q4`), plus its scale tensor's offset when quantized.
    func matrix(_ name: String) throws -> (offset: Int, shape: [Int], dtype: String, scaleOffset: Int?) {
        if let stored = quantized[name], let scaleName = stored.scaleName {
            return (stored.entry.offset, stored.entry.shape, stored.entry.dtype, try offset(scaleName))
        }
        guard let entry = index.tensors[name] else {
            throw CohereMetalError.badModel("Missing tensor '\(name)' in index.json")
        }
        guard entry.dtype == "f16" else {
            throw CohereMetalError.badModel("Weight '\(name)' is \(entry.dtype), expected f16")
        }
        return (entry.offset, entry.shape, entry.dtype, nil)
    }

    /// Whether `name` is stored as an INT8 / 4-bit matrix.
    func isQuantized(_ name: String) -> Bool { quantized[name] != nil }

    func offset(_ name: String) throws -> Int {
        guard let entry = index.tensors[name] else {
            throw CohereMetalError.badModel("Missing tensor '\(name)' in index.json")
        }
        return entry.offset
    }

    func floats(_ name: String) throws -> [Float] {
        guard let entry = index.tensors[name], entry.dtype == "f32" else {
            throw CohereMetalError.badModel("Expected f32 tensor '\(name)'")
        }
        let count = entry.shape.reduce(1, *)
        let base = buffer.contents().advanced(by: entry.offset).assumingMemoryBound(to: Float.self)
        return Array(UnsafeBufferPointer(start: base, count: count))
    }
}

// MARK: - Kernel Dispatch

/// What a kernel reads at one buffer index.
private enum KernelArgument {
    case at(MTLBuffer, Int = 0)
    /// Up to eight packed `int` / `float` values.
    case words(SIMD8<UInt32>, count: Int)

    static func values(_ values: any KernelValue...) -> KernelArgument {
        var words = SIMD8<UInt32>()
        for (i, value) in values.enumerated() { words[i] = value.word }
        return .words(words, count: values.count)
    }
}

private protocol KernelValue {
    var word: UInt32 { get }
}

extension Int: KernelValue {
    fileprivate var word: UInt32 { UInt32(bitPattern: Int32(self)) }
}

extension Double: KernelValue {
    fileprivate var word: UInt32 { Float(self).bitPattern }
}

private func size(_ width: Int, _ height: Int = 1, _ depth: Int = 1) -> MTLSize {
    MTLSize(width: width, height: height, depth: depth)
}

extension MTLComputeCommandEncoder {
    /// Binds `arguments` to buffer indices 0, 1, 2, ... and dispatches `groups` threadgroups of `width` threads.
    fileprivate func run(_ pipeline: MTLComputePipelineState, _ arguments: KernelArgument..., groups: MTLSize, of width: Int) {
        bind(pipeline, arguments)
        dispatchThreadgroups(groups, threadsPerThreadgroup: size(width))
    }

    /// The same for one call per element of `grid`.
    fileprivate func run(_ pipeline: MTLComputePipelineState, _ arguments: KernelArgument..., grid: MTLSize, of width: Int) {
        bind(pipeline, arguments)
        dispatchThreads(grid, threadsPerThreadgroup: size(width))
    }

    private func bind(_ pipeline: MTLComputePipelineState, _ arguments: [KernelArgument]) {
        setComputePipelineState(pipeline)
        for (index, argument) in arguments.enumerated() {
            switch argument {
            case .at(let buffer, let offset): setBuffer(buffer, offset: offset, index: index)
            case .words(var words, let count): setBytes(&words, length: count * 4, index: index)
            }
        }
    }
}

// MARK: - Metal 4 Cohere Runner (Nano + 2B, 14 Languages, Optional 10 ms Alignment Heads)

/// Native Swift + Metal 4 GPU runner for Cohere Transcribe 2.0 (2B) and 2.0 Nano.
///
/// Encoder runs in FP16 with Metal 4 tensor ops and fused SwiGLU/GLU/SiLU/residual epilogues;
/// decoder matrices are re-packed to 4-bit groups on the GPU at load and decoded in a
/// GPU-resident loop. When `includeTiming` is requested, runs the native CTC + 10 ms word-boundary
/// alignment heads on the GPU and delegates alignment to `CohereWordAligner`.
///
/// Not thread-safe by itself; exclusively owned and serialized inside `CohereModelStore`.
final class CohereMetalRunner: @unchecked Sendable {
    private static let maxClipSeconds = 35.0
    private static let maxRows = 8

    private enum Epi: Int32 {
        case store = 0, swiglu = 1, glu = 2, silu = 3, residual = 4, float = 5, gelu = 6
    }

    private struct Mat {
        let wBuf: MTLBuffer
        let q: Int
        let s: Int
        let pipeline: MTLComputePipelineState
        let rowsPerSimdgroup: Int
        let multiRow: MTLComputePipelineState
    }

    private struct DecoderRefs {
        struct Layer {
            let qkv, selfO, crossQ, crossO, gateUp, down: Mat
            let inputNorm, crossNorm, mlpNorm: Int
            let qNorm, kNorm, crossQNorm: Int
            let cache, crossKV: Int
        }
        let layers: [Layer]
        let head: Mat
        let embed, finalNorm: Int
        let prep, selfAttn, selfAttnOne, selfAttnBeam, crossAttn, next, embedRow: MTLComputePipelineState
    }

    /// The self-attention caches, laid out by layer, head and position.
    private struct SelfCache {
        let k, v: MTLBuffer
    }

    /// What a beam search needs besides the greedy decoder's buffers.
    private struct BeamBuffers {
        /// One `SelfCache` a hypothesis, one after the other. The prompt is in the first.
        let cache: SelfCache
        let slotStride: Int
        /// [hypothesis][position]: whose cache has that position's key and value.
        let slots: MTLBuffer
        let logits: MTLBuffer
    }

    private struct AlignmentBuffers {
        let tsTap: MTLBuffer
        let bndTap: MTLBuffer
        let ctcLogits: MTLBuffer
        let bndEncProj: MTLBuffer
        let bndX: MTLBuffer
        let bndNorm: MTLBuffer
        let bndIm2Col: MTLBuffer
        let gnStats: MTLBuffer
        let bndLogits: MTLBuffer
    }

    private struct VocabFile: Decodable {
        let pieces: [String]
        let special: [Int]
    }

    private let gpu: CohereMetalGPU
    private let weights: CohereMetalWeights
    private let cfg: CohereMetalIndex.Config
    private let vocabPieces: [String]
    private let specialTokens: Set<Int>
    private let ctcPieceToID: [String: Int]

    private let maxFrames: Int
    private let maxT3: Int
    private let maxLen: Int
    private let encHD: Int

    // Encoder buffers
    private let audioBuf, melBuf, melStats, melCos, melSin, sub0, sub1, sub1p, sub2, sub2p: MTLBuffer
    private let x, xn, h, qkv, ah, g, g2, enc: MTLBuffer
    private let encCos, encSin, decCos, decSin: MTLBuffer

    // Decoder buffers
    private let crossKV, xd, dqkv, dah, dq, dh, logits, tokens, state: MTLBuffer
    private let selfCache: SelfCache
    private let dec: DecoderRefs

    // Allocated by the first window with terms to lean towards.
    private var beamBuffers: BeamBuffers?
    /// The last trie, and the terms it was made of: the same ones come with every window.
    private var bias: (terms: [String], trie: VocabularyBiasTrie)?

    // Lazily allocated alignment head scratch buffers (zero RAM cost for dictation-only instances).
    private var alignBuffers: AlignmentBuffers?

    init(modelDir: URL) throws {
        let gpu = try CohereMetalGPU()
        let weights = try CohereMetalWeights(device: gpu.device, folder: modelDir)
        let cfg = weights.index.config

        let encHD = cfg.encoder.dim / max(1, cfg.encoder.heads)
        guard encHD == 96 || encHD == 160 else {
            throw CohereMetalError.badModel("Unsupported encoder head_dim \(encHD)")
        }
        guard cfg.encoder.dim == 768 || cfg.encoder.dim == 1280 else {
            throw CohereMetalError.badModel("Unsupported encoder dim \(cfg.encoder.dim)")
        }
        guard cfg.decoder.dim == 1024 else {
            throw CohereMetalError.badModel("Unsupported decoder dim \(cfg.decoder.dim)")
        }

        let vocabData = try Data(contentsOf: modelDir.appendingPathComponent("vocab.json"))
        let vocabFile = try JSONDecoder().decode(VocabFile.self, from: vocabData)
        let ctcVocabURL = modelDir.appendingPathComponent("ctc_vocab.json")
        var pieceToID: [String: Int] = [:]
        if cfg.alignment != nil {
            guard FileManager.default.fileExists(atPath: ctcVocabURL.path) else {
                throw CohereMetalError.badModel("Missing ctc_vocab.json required for alignment heads.")
            }
            let ctcVocab = try JSONDecoder().decode([String].self, from: Data(contentsOf: ctcVocabURL))
            pieceToID.reserveCapacity(ctcVocab.count)
            for (idx, piece) in ctcVocab.enumerated() where !piece.isEmpty {
                pieceToID[piece] = idx
            }
            guard !pieceToID.isEmpty else {
                throw CohereMetalError.badModel("ctc_vocab.json is empty.")
            }
        }

        self.gpu = gpu
        self.weights = weights
        self.cfg = cfg
        self.vocabPieces = vocabFile.pieces
        self.specialTokens = Set(vocabFile.special)
        self.ctcPieceToID = pieceToID
        self.encHD = encHD

        maxFrames = Int(Self.maxClipSeconds * 16_000) / cfg.mel.hop + 1
        maxT3 = Self.subsampled(Self.subsampled(Self.subsampled(maxFrames)))
        maxLen = cfg.max_length
        let maxT1 = Self.subsampled(maxFrames), maxT2 = Self.subsampled(maxT1)
        let D = cfg.encoder.dim, F = cfg.encoder.ffn
        let decoder = cfg.decoder, DD = decoder.dim, L = decoder.layers, R = Self.maxRows

        audioBuf = try gpu.makeBuffer(Int(Self.maxClipSeconds * 16_000 + 16_000) * 4)
        melBuf = try gpu.makeBuffer(maxFrames * 128 * 4)
        melStats = try gpu.makeBuffer(128 * 8)
        (melCos, melSin) = try Self.melTables(gpu, window: weights.floats("mel.window"), nFFT: cfg.mel.n_fft)

        sub0 = try gpu.makeBuffer(maxT1 * 64 * 256 * 2)
        sub1 = try gpu.makeBuffer(maxT2 * 32 * 256 * 2)
        sub1p = try gpu.makeBuffer(maxT2 * 32 * 256 * 2)
        sub2 = try gpu.makeBuffer(maxT3 * 16 * 256 * 2)
        sub2p = try gpu.makeBuffer(maxT3 * 16 * 256 * 2)
        x = try gpu.makeBuffer(maxT3 * D * 4)
        xn = try gpu.makeBuffer(maxT3 * D * 2)
        h = try gpu.makeBuffer(maxT3 * F * 2)
        qkv = try gpu.makeBuffer((maxT3 + 32) * 3 * D * 2)
        ah = try gpu.makeBuffer(maxT3 * D * 2)
        g = try gpu.makeBuffer(maxT3 * D * 2)
        g2 = try gpu.makeBuffer(maxT3 * D * 2)
        enc = try gpu.makeBuffer(maxT3 * D * 2)
        crossKV = try gpu.makeBuffer(L * maxT3 * 2 * DD * 2)

        xd = try gpu.makeBuffer(R * DD * 4)
        dqkv = try gpu.makeBuffer(R * (decoder.heads + 2 * decoder.kv_heads) * decoder.head_dim * 2)
        dah = try gpu.makeBuffer(R * DD * 2)
        dq = try gpu.makeBuffer(R * DD * 2)
        dh = try gpu.makeBuffer(R * decoder.ffn * 2)
        logits = try gpu.makeBuffer(decoder.vocab * 4)
        let cacheBytes = L * decoder.kv_heads * maxLen * decoder.head_dim * 2
        selfCache = SelfCache(k: try gpu.makeBuffer(cacheBytes), v: try gpu.makeBuffer(cacheBytes))
        tokens = try gpu.makeBuffer(maxLen * 4)
        state = try gpu.makeBuffer(32)
        (encCos, encSin) = try Self.ropeTables(gpu, positions: maxT3 + 8, headDim: encHD, theta: cfg.encoder.rope_theta)
        (decCos, decSin) = try Self.ropeTables(gpu, positions: maxLen + 8, headDim: decoder.head_dim, theta: decoder.rope_theta)
        dec = try Self.makeDecoder(gpu: gpu, weights: weights, cfg: cfg, maxLen: maxLen, maxT3: maxT3)

        try warmPipelines()
    }

    /// Frames left by one of the subsampler's three stride-2 convolutions.
    private static func subsampled(_ frames: Int) -> Int { (frames - 1) / 2 + 1 }

    /// The windowed DFT basis, `[window, nFFT / 2 + 1]`.
    private static func melTables(_ gpu: CohereMetalGPU, window: [Float], nFFT: Int) throws -> (MTLBuffer, MTLBuffer) {
        let bins = nFFT / 2 + 1, left = (nFFT - window.count) / 2
        var cosines = [Float](repeating: 0, count: window.count * bins)
        var sines = cosines
        for i in 0..<window.count {
            for k in 0..<bins {
                let angle = 2.0 * Double.pi * Double(k) * Double(i + left) / Double(nFFT)
                cosines[i * bins + k] = Float(Double(window[i]) * cos(angle))
                sines[i * bins + k] = Float(Double(window[i]) * sin(angle))
            }
        }
        return (try gpu.makeBuffer(cosines), try gpu.makeBuffer(sines))
    }

    private static func ropeTables(_ gpu: CohereMetalGPU, positions: Int, headDim: Int, theta: Double) throws -> (MTLBuffer, MTLBuffer) {
        let half = headDim / 2
        var cosines = [Float](repeating: 0, count: positions * half)
        var sines = cosines
        for i in 0..<half {
            // Rounded to Float twice, like the reference implementation.
            let frequency = Double(Float(1.0 / pow(theta, Double(2 * i) / Double(headDim))))
            for position in 0..<positions {
                let angle = Double(Float(Double(position) * frequency))
                cosines[position * half + i] = Float(cos(angle))
                sines[position * half + i] = Float(sin(angle))
            }
        }
        return (try gpu.makeBuffer(cosines), try gpu.makeBuffer(sines))
    }

    // MARK: - Transcription

    /// Lightweight GPU clock wake (~0.3 ms, mel front-end only — does not stream encoder/decoder weights).
    func wakeGPUClocks() {
        let samples = 2_560 // 160 ms -> 16 frames
        memset(audioBuf.contents(), 0, samples * MemoryLayout<Float>.size)
        let commands = try? gpu.submit { try encodeMel($0, samples: samples, T: samples / cfg.mel.hop) }
        commands?.waitUntilCompleted()
    }

    func transcribeWindow(
        audio: [Float],
        langKey: String,
        modeKey: String = "clean",
        offsetMs: Int = 0,
        includeTiming: Bool = true,
        biasTerms: [String] = [],
        biasWeight: Float = VocabularyBiasTrie.defaultWeight
    ) throws -> CohereWindowResult {
        let clippedCount = min(audio.count, Int(Self.maxClipSeconds * 16_000))
        let T = clippedCount / cfg.mel.hop
        guard T >= 2 else {
            return CohereWindowResult(text: "", words: [], capped: false)
        }
        let T3 = Self.subsampled(Self.subsampled(Self.subsampled(T)))
        let timingBufs = includeTiming ? try ensureAlignmentBuffers() : nil
        let trie = biasWeight > 0 ? biasTrie(for: biasTerms) : nil

        audio.withUnsafeBytes { raw in
            _ = memcpy(audioBuf.contents(), raw.baseAddress!, clippedCount * MemoryLayout<Float>.size)
        }

        let prompt = buildPrompt(langKey: langKey, modeKey: modeKey)
        let tok = tokens.contents().assumingMemoryBound(to: Int32.self)
        for (i, id) in prompt.enumerated() { tok[i] = Int32(id) }
        let st = state.contents().assumingMemoryBound(to: Int32.self)
        st[0] = Int32(prompt.count - 1)
        st[1] = 0
        st[2] = Int32(prompt.count)
        st[3] = Int32(maxLen)
        st[4] = Int32(cfg.eos)

        let encCB = try gpu.submit { e in
            try encodeEncoder(e, samples: clippedCount, T: T, timingBufs: timingBufs)
            encodeEmbedding(e, rows: prompt.count)
        }

        // A decoder that lost the audio runs on to `max_length`; capping the text by the window's length stops it up to
        // about three times sooner, and the capped window goes through `CohereLoopGuard`'s split-and-retry as before.
        let maxSteps = min(maxLen - prompt.count, Self.tokenCap(encoderFrames: T3))
        let ids: [Int], sawEos: Bool
        if let trie {
            (ids, sawEos) = try decodeBeams(
                after: encCB, prompt: prompt.count, S: T3, maxSteps: maxSteps, trie: trie, weight: biasWeight
            )
        } else {
            (ids, sawEos) = try decodeGreedily(
                after: encCB, prompt: prompt.count, S: T3, maxSteps: maxSteps, audioSeconds: Double(clippedCount) / 16_000.0
            )
        }
        let decodedText = detokenize(ids)

        var words: [TimedTextPiece] = []
        if let timingBufs, let align = cfg.alignment, !decodedText.isEmpty {
            let alignCB = try gpu.submit { try encodeAlignmentHeads($0, T: T, T3: T3, align: align, bufs: timingBufs) }
            alignCB.waitUntilCompleted()
            if let err = alignCB.error { throw err }

            words = CohereWordAligner.alignWords(
                in: decodedText,
                pieceToID: ctcPieceToID,
                ctcLogits: timingBufs.ctcLogits.contents().assumingMemoryBound(to: Float.self),
                boundaryLogits: timingBufs.bndLogits.contents().assumingMemoryBound(to: Float.self),
                alignment: align,
                encoderFrames: T3,
                melFrames: T,
                offsetMs: offsetMs
            )
        } else if !decodedText.isEmpty {
            words = [TimedTextPiece(startMs: offsetMs, endMs: offsetMs + T * 10, text: decodedText)]
        }

        return CohereWindowResult(
            text: decodedText,
            words: words,
            capped: !sawEos
        )
    }

    /// The likeliest token at each step, picked on the GPU, with steps queued ahead of the CPU.
    private func decodeGreedily(
        after encoder: MTLCommandBuffer, prompt: Int, S: Int, maxSteps: Int, audioSeconds: Double
    ) throws -> (ids: [Int], sawEos: Bool) {
        let tok = tokens.contents().assumingMemoryBound(to: Int32.self)
        let st = state.contents().assumingMemoryBound(to: Int32.self)
        let estimate = min(1 + Int(audioSeconds * 5.0) + 4, maxSteps)
        var encodedSteps = 0
        var inflight: [MTLCommandBuffer] = [encoder]
        var firstGPUError: Error?
        while encodedSteps < maxSteps && st[1] == 0 {
            if encodedSteps >= estimate {
                while inflight.count >= 2 {
                    let completed = inflight.removeFirst()
                    completed.waitUntilCompleted()
                    if firstGPUError == nil, let err = completed.error {
                        firstGPUError = err
                    }
                }
                if firstGPUError != nil || st[1] != 0 { break }
            }
            let n = min(encodedSteps < estimate ? min(8, estimate - encodedSteps) : 4, maxSteps - encodedSteps)
            inflight.append(try gpu.submit {
                encodeSteps($0, count: n, S: S, firstRows: encodedSteps == 0 ? prompt : 1)
            })
            encodedSteps += n
        }
        for cb in inflight {
            cb.waitUntilCompleted()
            if firstGPUError == nil, let err = cb.error {
                firstGPUError = err
            }
        }
        if let firstGPUError { throw firstGPUError }

        let endPos = Int(st[0]) + 1
        let sawEos = (endPos < maxLen) && (Int(tok[endPos]) == cfg.eos)
        let tokenCount = min(endPos + 1, maxLen)
        let ids: [Int] = prompt < tokenCount ? (prompt..<tokenCount).map { Int(tok[$0]) } : []
        return (ids, sawEos)
    }

    /// `VocabularyBeamSearch` picks on the CPU, so each step waits for the one before it.
    private func decodeBeams(
        after encoder: MTLCommandBuffer, prompt: Int, S: Int, maxSteps: Int, trie: VocabularyBiasTrie, weight: Float
    ) throws -> (ids: [Int], sawEos: Bool) {
        func finish(_ commands: MTLCommandBuffer) throws {
            commands.waitUntilCompleted()
            if let error = commands.error { throw error }
        }
        let beams = try ensureBeamBuffers(), vocab = cfg.decoder.vocab
        let tok = tokens.contents().assumingMemoryBound(to: Int32.self)
        let st = state.contents().assumingMemoryBound(to: Int32.self)
        let slots = beams.slots.contents().assumingMemoryBound(to: UInt8.self)
        var search = VocabularyBeamSearch(trie: trie, weight: weight, vocabulary: vocab, end: cfg.eos, maximumTokens: maxSteps)

        let promptStep = try gpu.submit { encodeSteps($0, count: 1, S: S, firstRows: prompt, cache: beams.cache) }
        try finish(encoder)
        try finish(promptStep)
        search.advance(logits: UnsafeBufferPointer(start: logits.contents().assumingMemoryBound(to: Float.self), count: vocab))

        // Whose cache each hypothesis reads, by position: at first the one the prompt is in.
        var lineages = [[UInt8]](repeating: [UInt8](repeating: 0, count: maxLen), count: VocabularyBeamSearch.width)
        var position = prompt
        while !search.active.isEmpty {
            let rows = search.active.count
            lineages = search.active.enumerated().map { row, hypothesis in
                var lineage = lineages[hypothesis.parent]
                lineage[position] = UInt8(row)
                return lineage
            }
            for (row, lineage) in lineages.enumerated() {
                lineage.withUnsafeBufferPointer { (slots + row * maxLen).update(from: $0.baseAddress!, count: maxLen) }
                // Where `dec_embed` reads the tokens of `rows` rows.
                tok[position - (rows - 1) + row] = Int32(search.active[row].tokens.last!)
            }
            st[0] = Int32(position)
            st[1] = 0 // the prompt step's greedy pick may have been the end
            try finish(try gpu.submit { encodeBeamStep($0, rows: rows, S: S, beams: beams) })
            search.advance(logits: UnsafeBufferPointer(
                start: beams.logits.contents().assumingMemoryBound(to: Float.self), count: rows * vocab
            ))
            position += 1
        }
        let best = search.best
        return (best.tokens, best.isFinished)
    }

    /// The trie of `terms`; nil when none of them is worth leaning towards.
    private func biasTrie(for terms: [String]) -> VocabularyBiasTrie? {
        guard !terms.isEmpty else { return nil }
        if bias?.terms != terms {
            bias = (terms, VocabularyBiasTrie(terms: terms, tokenizer: CoherePieceTokenizer(pieces: vocabPieces)))
        }
        return bias.flatMap { $0.trie.isEmpty ? nil : $0.trie }
    }

    private func ensureBeamBuffers() throws -> BeamBuffers {
        if let beamBuffers { return beamBuffers }
        let width = VocabularyBeamSearch.width
        let buffers = BeamBuffers(
            cache: SelfCache(k: try gpu.makeBuffer(width * selfCache.k.length), v: try gpu.makeBuffer(width * selfCache.v.length)),
            slotStride: selfCache.k.length / 2,
            slots: try gpu.makeBuffer(width * maxLen),
            logits: try gpu.makeBuffer(width * cfg.decoder.vocab * 4)
        )
        beamBuffers = buffers
        return buffers
    }

    /// The most tokens a window's text may have: 25 a second (two per 80 ms encoder frame) plus 16, several times
    /// faster than speech. Adapted from upstream `cohere-metal` `a7f8ac8`.
    static func tokenCap(encoderFrames: Int) -> Int { 2 * encoderFrames + 16 }

    // MARK: - Prompt & Detokenizer

    private func buildPrompt(langKey: String, modeKey: String) -> [Int] {
        let modeID = cfg.tokens.modes[modeKey] ?? cfg.tokens.modes["clean"] ?? 222
        let langID = cfg.tokens.languages[langKey] ?? cfg.tokens.languages["auto"] ?? 21
        return cfg.tokens.prompt_prefix + [modeID, langID]
    }

    private func detokenize(_ ids: [Int]) -> String {
        var out = ""
        var byteBuf: [UInt8] = []
        func flush() {
            if !byteBuf.isEmpty {
                out.append(String(decoding: byteBuf, as: UTF8.self))
                byteBuf.removeAll(keepingCapacity: true)
            }
        }
        for tid in ids {
            if tid == cfg.eos { break }
            if specialTokens.contains(tid) || tid < 0 || tid >= vocabPieces.count { continue }
            let piece = vocabPieces[tid]
            if piece.isEmpty || piece.hasPrefix("<|") { continue }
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

    // MARK: - Decoder

    private static func makeDecoder(
        gpu: CohereMetalGPU,
        weights: CohereMetalWeights,
        cfg: CohereMetalIndex.Config,
        maxLen: Int,
        maxT3: Int
    ) throws -> DecoderRefs {
        let dc = cfg.decoder
        let headName = weights.isQuantized("dec.head.w") ? "dec.head.w" : "dec.embed"
        let suffixes = ["self.qkv.w", "self.o.w", "cross.q.w", "cross.o.w", "mlp.gu.w", "mlp.down.w"]
        let names = [headName] + (0..<dc.layers).flatMap { i in suffixes.map { "dec.\(i).\($0)" } }
        let packed = try packMatrices(names, gpu: gpu, weights: weights)

        func mat(_ name: String, _ epi: Epi, norm: Bool = true, rowsPerSimdgroup: Int = 1) throws -> Mat {
            guard let (buffer, q, s) = packed[name] else {
                throw CohereMetalError.badModel("Missing packed decoder tensor '\(name)'")
            }
            return Mat(
                wBuf: buffer, q: q, s: s,
                pipeline: try gpu.pipeline("gemv_q4_r\(rowsPerSimdgroup)", epi: epi.rawValue, gated: true, norm: norm),
                rowsPerSimdgroup: rowsPerSimdgroup,
                multiRow: try gpu.pipeline("gemv_q4_r1_rows", epi: epi.rawValue, gated: true, norm: norm)
            )
        }

        let cacheStride = dc.kv_heads * maxLen * dc.head_dim * 2
        let layers = try (0..<dc.layers).map { i -> DecoderRefs.Layer in
            let o = "dec.\(i)."
            return DecoderRefs.Layer(
                qkv: try mat(o + "self.qkv.w", .store),
                selfO: try mat(o + "self.o.w", .residual, norm: false),
                crossQ: try mat(o + "cross.q.w", .store),
                crossO: try mat(o + "cross.o.w", .residual, norm: false),
                gateUp: try mat(o + "mlp.gu.w", .swiglu),
                down: try mat(o + "mlp.down.w", .residual, norm: false),
                inputNorm: try weights.offset(o + "input_layernorm"),
                crossNorm: try weights.offset(o + "post_attention_layernorm"),
                mlpNorm: try weights.offset(o + "final_layernorm"),
                qNorm: try weights.offset(o + "self.qn"),
                kNorm: try weights.offset(o + "self.kn"),
                crossQNorm: try weights.offset(o + "cross.qn"),
                cache: i * cacheStride,
                crossKV: i * maxT3 * 2 * dc.dim * 2
            )
        }
        return DecoderRefs(
            layers: layers,
            head: try mat(headName, .float, rowsPerSimdgroup: 2),
            embed: try weights.offset("dec.embed"),
            finalNorm: try weights.offset("dec.norm"),
            prep: try gpu.pipeline("dec_prep"),
            selfAttn: try gpu.pipeline("dec_self_attn"),
            selfAttnOne: try gpu.pipeline("dec_self_attn_one"),
            selfAttnBeam: try gpu.pipeline("dec_self_attn_beam"),
            crossAttn: try gpu.pipeline("dec_cross_attn"),
            next: try gpu.pipeline("dec_next"),
            embedRow: try gpu.pipeline("dec_embed")
        )
    }

    /// Where each decoder matrix's 4-bit values and scales are: mapped straight from `weights.bin`, or for an FP16
    /// folder packed into a private buffer on the GPU now.
    private static func packMatrices(
        _ names: [String],
        gpu: CohereMetalGPU,
        weights: CohereMetalWeights
    ) throws -> [String: (buffer: MTLBuffer, q: Int, s: Int)] {
        var located: [String: (buffer: MTLBuffer, q: Int, s: Int)] = [:]
        var toPack: [(name: String, source: Int, rows: Int, cols: Int, q: Int, s: Int)] = []
        var byteCount = 0
        for name in names {
            let m = try weights.matrix(name)
            if m.dtype == "q4", let scaleOffset = m.scaleOffset {
                located[name] = (weights.buffer, m.offset, scaleOffset)
                continue
            }
            guard m.dtype == "f16", m.shape.count == 2, m.shape[1] % 32 == 0 else {
                throw CohereMetalError.badModel("Decoder weight '\(name)' (\(m.dtype) \(m.shape)) can't be 4-bit packed")
            }
            let (rows, cols) = (m.shape[0], m.shape[1])
            let scales = byteCount + rows * cols / 2
            toPack.append((name, m.offset, rows, cols, byteCount, scales))
            byteCount = (scales + rows * cols / 32 * 4 + 255) / 256 * 256
        }
        guard !toPack.isEmpty else { return located }

        guard let buffer = gpu.device.makeBuffer(length: byteCount, options: .storageModePrivate) else {
            throw CohereMetalError.unavailable("Failed creating Metal buffer for 4-bit decoder packing.")
        }
        let pack = try gpu.pipeline("quantize_rows_q4")
        let commands = try gpu.submit { e in
            for job in toPack {
                e.run(pack, .at(weights.buffer, job.source), .at(buffer, job.q), .at(buffer, job.s), .values(job.cols),
                      grid: size(job.cols / 32, job.rows), of: 32)
                located[job.name] = (buffer, job.q, job.s)
            }
        }
        commands.waitUntilCompleted()
        if let error = commands.error { throw error }
        return located
    }

    // MARK: - Kernel Encoding Helpers

    /// Unpaired (D, D) and (D, F) shapes take the residual epilogue (`out += y`). They must never use 16x32/4 or
    /// 32x16/4: with 4 simdgroups on those tiles, matmul2d can hand one output element to two simdgroups, so the
    /// residual is added twice and the two adds race (upstream cohere-metal 0acad39 and bcd0895). That hit every
    /// clip under ~6.4 s (M <= 80), so the same short clip could transcribe differently from run to run.
    private static func gemmTile(isQ8: Bool, M: Int, N: Int, K: Int, paired: Bool) -> (Int, Int, Int) {
        if isQ8 {
            switch (N, K, paired) {
            // Nano Q8 (D=768, F=2304) — tuned for Metal 4 int8, keeping residual shapes off 16x32/4 & 32x16/4
            case (2304, 768, true):  return M <= 110 ? (32, 16, 4) : (64, 32, 4)
            case (768, 2304, false): return (32, 32, 4)
            case (2304, 768, false): return M <= 110 ? (16, 32, 2) : (64, 32, 4)
            case (768, 768, true):   return (32, 16, 4)
            case (768, 768, false):  return M <= 110 ? (16, 32, 2) : (16, 64, 4)
            // 2B Q8 (D=1280, F=3840) — INT8 weights halve memory traffic, so (16, 32, 2) maximizes wide-GPU
            // threadgroup saturation across 2–15 s dictation clips (M <= 200) while preserving Afterword's
            // large-M 2B encoder tiles for 20–35 s windows (M > 200).
            case (3840, 1280, true):  return M <= 200 ? (16, 32, 2) : (32, 128, 4)
            case (1280, 3840, false): return M <= 200 ? (16, 32, 2) : (64, 64, 4)
            case (3840, 1280, false): return M <= 200 ? (16, 32, 2) : (32, 128, 4)
            case (1280, 1280, true):  return M <= 200 ? (16, 32, 2) : (64, 64, 4)
            case (1280, 1280, false): return M <= 200 ? (16, 32, 2) : (32, 64, 4)
            default: break
            }
        }
        switch (N, K, paired) {
        // Nano FP16 (D=768, F=2304)
        case (2304, 768, true): return M <= 80 ? (32, 32, 2) : (32, 128, 4)
        case (768, 2304, false): return M <= 160 ? (32, 32, 4) : (64, 32, 2)
        case (2304, 768, false), (2048, 768, false): return M <= 160 ? (64, 32, 4) : (32, 128, 4)
        case (768, 768, true): return M <= 80 ? (16, 32, 2) : M <= 160 ? (32, 32, 4) : (64, 32, 2)
        case (768, 768, false): return M <= 160 ? (16, 32, 2) : (32, 64, 4)
        // 2B FP16 (D=1280, F=3840)
        case (3840, 1280, true): return M <= 80 ? (32, 32, 2) : (32, 128, 4)
        case (1280, 3840, false): return M <= 160 ? (32, 32, 4) : (64, 64, 4)
        case (3840, 1280, false), (2048, 1280, false): return M <= 160 ? (64, 32, 4) : (32, 128, 4)
        case (1280, 1280, true): return M <= 80 ? (16, 32, 2) : M <= 160 ? (32, 32, 4) : (64, 64, 4)
        case (1280, 1280, false): return M <= 80 ? (16, 32, 2) : M <= 160 ? (32, 32, 4) : (32, 64, 4)
        default: return (64, 32, 4)
        }
    }

    /// The matrix-multiply pipeline for these shapes, and the output tile each of its threadgroups writes.
    private func gemmPipeline(
        isQ8: Bool, M: Int, N: Int, K: Int, epi: Epi, hasBias: Bool
    ) throws -> (pipeline: MTLComputePipelineState, rows: Int, cols: Int, simdgroups: Int) {
        let (rows, cols, simdgroups) = Self.gemmTile(isQ8: isQ8, M: M, N: N, K: K, paired: epi == .swiglu || epi == .glu)
        let name = "\(isQ8 ? "gemm_q8" : "gemm")_\(rows)x\(cols)_\(simdgroups)"
        return (try gpu.pipeline(name, epi: epi.rawValue, hasBias: hasBias), rows, cols, simdgroups)
    }

    /// `out[M, N] = epilogue(x[M, K] * w[N, K]^T + bias)`. An encoder block's bias sits beside its weight (`.w` -> `.b`).
    private func gemm(
        _ e: MTLComputeCommandEncoder,
        x: MTLBuffer,
        w name: String,
        hasBias: Bool = true,
        out: (MTLBuffer, Int),
        M: Int,
        N: Int,
        K: Int,
        epi: Epi,
        scale: Double = 1
    ) throws {
        let w = try weights.matrix(name)
        guard w.dtype == "f16" || w.dtype == "i8" else {
            throw CohereMetalError.badModel("Encoder weight '\(name)' is \(w.dtype); gemm takes f16 or i8")
        }
        let tile = try gemmPipeline(isQ8: w.dtype == "i8", M: M, N: N, K: K, epi: epi, hasBias: hasBias)
        let bias = hasBias ? try weight(String(name.dropLast()) + "b") : .at(weights.buffer)
        // Kernels for FP16 weights ignore the last argument.
        e.run(tile.pipeline, .at(x), .at(weights.buffer, w.offset), bias, .at(out.0, out.1), .values(M, N, K, scale),
              .at(weights.buffer, w.scaleOffset ?? 0),
              groups: size((N + tile.cols - 1) / tile.cols, (M + tile.rows - 1) / tile.rows), of: 32 * tile.simdgroups)
    }

    /// A tensor of the model as a kernel argument.
    private func weight(_ name: String) throws -> KernelArgument {
        .at(weights.buffer, try weights.offset(name))
    }

    private func gemv(
        _ e: MTLComputeCommandEncoder,
        _ w: Mat,
        x: MTLBuffer,
        xOffset: Int = 0,
        out: MTLBuffer,
        N: Int,
        K: Int,
        rows: Int,
        norm: Int = 0
    ) {
        e.setComputePipelineState(rows > 1 ? w.multiRow : w.pipeline)
        e.setBuffer(w.wBuf, offset: w.q, index: 0)
        e.setBuffer(x, offset: xOffset, index: 1)
        e.setBuffer(w.wBuf, offset: w.s, index: 2)
        e.setBuffer(out, offset: 0, index: 3)
        var params = (Int32(N), Int32(K), Int32(rows), Float(1), Float(cfg.decoder.eps))
        e.setBytes(&params, length: 20, index: 4)
        e.setBuffer(state, offset: 0, index: 5)
        e.setBuffer(weights.buffer, offset: norm, index: 6)
        let perGroup = 8 * (rows > 1 ? 1 : w.rowsPerSimdgroup)
        e.dispatchThreadgroups(
            MTLSize(width: (N + perGroup - 1) / perGroup, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
    }

    private func rmsnorm(
        _ e: MTLComputeCommandEncoder, x: MTLBuffer, w name: String, y: MTLBuffer, rows: Int, D: Int, eps: Double
    ) throws {
        e.run(try gpu.pipeline("rmsnorm_rows"), .at(x), try weight(name), .at(y), .values(D, eps), groups: size(rows), of: 256)
    }

    /// Mel features of the first `samples` of `audioBuf`, and their per-bin statistics.
    private func encodeMel(_ e: MTLComputeCommandEncoder, samples: Int, T: Int) throws {
        e.run(try gpu.pipeline("mel_frames"), .at(audioBuf), .at(melCos), .at(melSin), try weight("mel.filters"), .at(melBuf),
              .values(samples, T), .values(cfg.mel.preemphasis, cfg.mel.log_guard), groups: size((T + 7) / 8), of: 256)
        e.run(try gpu.pipeline("mel_stats"), .at(melBuf), .at(melStats), .values(T), .values(cfg.mel.norm_eps),
              groups: size(128), of: 256)
    }

    private func encodeEncoder(_ e: MTLComputeCommandEncoder, samples: Int, T: Int, timingBufs: AlignmentBuffers?) throws {
        let c = cfg.encoder, D = c.dim, F = c.ffn
        let T1 = Self.subsampled(T), T2 = Self.subsampled(T1), T3 = Self.subsampled(T2)
        try encodeMel(e, samples: samples, T: T)

        // Subsampler
        func depthwise(_ input: MTLBuffer, _ output: MTLBuffer, Ti: Int, To: Int, Fi: Int, w: String) throws {
            e.run(try gpu.pipeline("sub_dw"), .at(input), try weight(w + ".w"), try weight(w + ".b"), .at(output),
                  .values(Ti, To, Fi, 0), grid: size(256, Fi / 2, To), of: 256)
        }
        e.run(try gpu.pipeline("sub_conv0"), .at(melBuf), try weight("sub.conv0.w"), try weight("sub.conv0.b"), .at(sub0),
              .values(T, T1), .at(melStats), grid: size(256, 64, T1), of: 256)
        try depthwise(sub0, sub1, Ti: T1, To: T2, Fi: 64, w: "sub.dw1")
        try gemm(e, x: sub1, w: "sub.pw1.w", out: (sub1p, 0), M: T2 * 32, N: 256, K: 256, epi: .silu)
        try depthwise(sub1p, sub2, Ti: T2, To: T3, Fi: 32, w: "sub.dw2")
        try gemm(e, x: sub2, w: "sub.pw2.w", out: (sub2p, 0), M: T3 * 16, N: 256, K: 256, epi: .silu)
        try gemm(e, x: sub2p, w: "sub.out.w", out: (x, 0), M: T3, N: D, K: 4096, epi: .float)

        func feedForward(_ o: String, norm: String) throws {
            try rmsnorm(e, x: x, w: norm, y: xn, rows: T3, D: D, eps: c.eps)
            try gemm(e, x: xn, w: o + ".gu.w", out: (h, 0), M: T3, N: F, K: D, epi: .swiglu)
            try gemm(e, x: h, w: o + ".down.w", out: (x, 0), M: T3, N: D, K: F, epi: .residual, scale: 0.5)
        }
        let normRope = try gpu.pipeline("qk_norm_rope\(encHD)"), attention = try gpu.pipeline("attn_enc\(encHD)")
        let depthwiseConv = try gpu.pipeline("dwconv_silu\(D)"), tap = try gpu.pipeline("copy_f32_to_f16")
        for i in 0..<c.layers {
            let o = "enc.\(i)."
            try feedForward(o + "ff1", norm: o + "norm_feed_forward1")

            try rmsnorm(e, x: x, w: o + "norm_self_att", y: xn, rows: T3, D: D, eps: c.eps)
            try gemm(e, x: xn, w: o + "attn.qkv.w", hasBias: false, out: (qkv, 0), M: T3, N: 3 * D, K: D, epi: .store)
            // Row stride, Q and K heads, their offsets in a row, unused, whether to rotate, epsilon.
            e.run(normRope, .at(qkv), try weight(o + "attn.qn"), try weight(o + "attn.kn"), .at(encCos), .at(encSin),
                  .values(3 * D, c.heads, c.heads, 0, D, 0, 1, c.eps), groups: size(T3, 2 * c.heads), of: 32)
            e.run(attention, .at(qkv), .at(ah), .values(T3), groups: size((T3 + 31) / 32, c.heads), of: 128)
            try gemm(e, x: ah, w: o + "attn.o.w", out: (x, 0), M: T3, N: D, K: D, epi: .residual)

            try rmsnorm(e, x: x, w: o + "norm_conv", y: xn, rows: T3, D: D, eps: c.eps)
            try gemm(e, x: xn, w: o + "conv.pw1.w", out: (g, 0), M: T3, N: D, K: D, epi: .glu)
            e.run(depthwiseConv, .at(g), try weight(o + "conv.dw.w"), try weight(o + "conv.dw.b"), .at(g2), .values(T3),
                  grid: size(D, T3), of: 256)
            try gemm(e, x: g2, w: o + "conv.pw2.w", out: (x, 0), M: T3, N: D, K: D, epi: .residual)

            try feedForward(o + "ff2", norm: o + "norm_feed_forward2")

            // The alignment heads read two layers' outputs.
            guard let timingBufs, let alignment = cfg.alignment else { continue }
            for (layer, buffer) in [(alignment.timestamp_layer, timingBufs.tsTap), (alignment.boundary_layer, timingBufs.bndTap)]
            where layer == i {
                e.run(tap, .at(x), .at(buffer), .values(T3 * D), grid: size(T3 * D), of: 256)
            }
        }
        try rmsnorm(e, x: x, w: "enc.out_norm", y: enc, rows: T3, D: D, eps: c.eps)

        let dc = cfg.decoder, DD = dc.dim
        for i in 0..<dc.layers {
            let offset = i * maxT3 * 2 * DD * 2, keyNorm = try weight("dec.\(i).cross.kn")
            try gemm(e, x: enc, w: "dec.\(i).cross.kv.w", hasBias: false, out: (crossKV, offset), M: T3, N: 2 * DD, K: D, epi: .store)
            e.run(try gpu.pipeline("qk_norm_rope128"), .at(crossKV, offset), keyNorm, keyNorm, .at(decCos), .at(decSin),
                  .values(2 * DD, 0, dc.heads, 0, 0, 0, 0, dc.eps), groups: size(T3, dc.heads), of: 32)
        }
    }

    private func encodeEmbedding(_ e: MTLComputeCommandEncoder, rows: Int) {
        e.run(dec.embedRow, .at(weights.buffer, dec.embed), .at(tokens), .at(xd), .at(state), .values(rows),
              grid: size(rows * cfg.decoder.dim), of: 256)
    }

    private func encodeSteps(_ e: MTLComputeCommandEncoder, count: Int, S: Int, firstRows: Int, cache: SelfCache? = nil) {
        let dc = cfg.decoder, DD = dc.dim
        var vocab = Int32(dc.vocab)
        for step in 0..<count {
            let rows = step == 0 ? firstRows : 1
            encodeLayers(e, rows: rows, S: S, cache: cache ?? selfCache)
            gemv(e, dec.head, x: xd, xOffset: (rows - 1) * DD * 4, out: logits, N: dc.vocab, K: DD, rows: 1, norm: dec.finalNorm)
            e.setComputePipelineState(dec.next)
            e.setBuffer(logits, offset: 0, index: 0)
            e.setBuffer(tokens, offset: 0, index: 1)
            e.setBuffer(state, offset: 0, index: 2)
            e.setBytes(&vocab, length: 4, index: 3)
            e.setBuffer(weights.buffer, offset: dec.embed, index: 4)
            e.setBuffer(xd, offset: 0, index: 5)
            e.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1024, height: 1, depth: 1))
        }
    }

    /// One token for each of `rows` hypotheses, and the logits after it.
    private func encodeBeamStep(_ e: MTLComputeCommandEncoder, rows: Int, S: Int, beams: BeamBuffers) {
        let dc = cfg.decoder
        encodeEmbedding(e, rows: rows)
        encodeLayers(e, rows: rows, S: S, cache: beams.cache, beams: beams)
        gemv(e, dec.head, x: xd, out: beams.logits, N: dc.vocab, K: dc.dim, rows: rows, norm: dec.finalNorm)
    }

    /// The decoder's layers for `rows` rows of `xd`: consecutive tokens of one text or, with `beams`, the next token of as
    /// many hypotheses.
    private func encodeLayers(_ e: MTLComputeCommandEncoder, rows: Int, S: Int, cache: SelfCache, beams: BeamBuffers? = nil) {
        let dc = cfg.decoder, DD = dc.dim
        let qkvN = (dc.heads + 2 * dc.kv_heads) * dc.head_dim
        var sBytes = Int32(S), eps = Float(dc.eps), M = Int32(rows)
        let attnThreads = MTLSize(width: 1024, height: 1, depth: 1)
        let heads = MTLSize(width: dc.heads, height: rows, depth: 1)
        let isOneKernel = beams != nil || rows == 1
        for l in dec.layers {
            gemv(e, l.qkv, x: xd, out: dqkv, N: qkvN, K: DD, rows: rows, norm: l.inputNorm)
            e.setComputePipelineState(beams != nil ? dec.selfAttnBeam : rows == 1 ? dec.selfAttnOne : dec.prep)
            e.setBuffer(dqkv, offset: 0, index: 0)
            e.setBuffer(weights.buffer, offset: l.qNorm, index: 1)
            e.setBuffer(weights.buffer, offset: l.kNorm, index: 2)
            e.setBuffer(decCos, offset: 0, index: 3)
            e.setBuffer(decSin, offset: 0, index: 4)
            e.setBuffer(cache.k, offset: l.cache, index: 5)
            e.setBuffer(cache.v, offset: l.cache, index: 6)
            e.setBuffer(state, offset: 0, index: 7)
            e.setBytes(&eps, length: 4, index: 8)
            if isOneKernel {
                e.setBuffer(dah, offset: 0, index: 9)
                if let beams {
                    var slotStride = Int32(beams.slotStride)
                    e.setBuffer(beams.slots, offset: 0, index: 10)
                    e.setBytes(&slotStride, length: 4, index: 11)
                }
                e.dispatchThreadgroups(heads, threadsPerThreadgroup: attnThreads)
            } else {
                e.setBytes(&M, length: 4, index: 9)
                e.dispatchThreadgroups(
                    MTLSize(width: dc.heads + dc.kv_heads, height: rows, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                )
                e.setComputePipelineState(dec.selfAttn)
                e.setBuffer(dqkv, offset: 0, index: 0)
                e.setBuffer(cache.k, offset: l.cache, index: 1)
                e.setBuffer(cache.v, offset: l.cache, index: 2)
                e.setBuffer(dah, offset: 0, index: 3)
                e.setBuffer(state, offset: 0, index: 4)
                e.setBytes(&M, length: 4, index: 5)
                e.dispatchThreadgroups(heads, threadsPerThreadgroup: attnThreads)
            }
            gemv(e, l.selfO, x: dah, out: xd, N: DD, K: DD, rows: rows)
            gemv(e, l.crossQ, x: xd, out: dq, N: DD, K: DD, rows: rows, norm: l.crossNorm)
            e.setComputePipelineState(dec.crossAttn)
            e.setBuffer(dq, offset: 0, index: 0)
            e.setBuffer(weights.buffer, offset: l.crossQNorm, index: 1)
            e.setBuffer(crossKV, offset: l.crossKV, index: 2)
            e.setBuffer(dah, offset: 0, index: 3)
            e.setBuffer(state, offset: 0, index: 4)
            e.setBytes(&sBytes, length: 4, index: 5)
            e.setBytes(&eps, length: 4, index: 6)
            e.dispatchThreadgroups(heads, threadsPerThreadgroup: attnThreads)
            gemv(e, l.crossO, x: dah, out: xd, N: DD, K: DD, rows: rows)
            gemv(e, l.gateUp, x: xd, out: dh, N: dc.ffn, K: DD, rows: rows, norm: l.mlpNorm)
            gemv(e, l.down, x: dh, out: xd, N: DD, K: dc.ffn, rows: rows)
        }
    }

    // MARK: - GPU Alignment Heads (CTC + 10 ms Dilated-Conv Boundary Head)

    private func ensureAlignmentBuffers() throws -> AlignmentBuffers {
        if let alignBuffers { return alignBuffers }
        guard let align = cfg.alignment, !ctcPieceToID.isEmpty else {
            throw CohereMetalError.badModel("Cohere Metal 4 model is missing alignment heads required for word timestamps.")
        }
        let D = cfg.encoder.dim, hidden = align.hidden_size
        let buffers = AlignmentBuffers(
            tsTap: try gpu.makeBuffer(maxT3 * D * 2),
            bndTap: try gpu.makeBuffer(maxT3 * D * 2),
            ctcLogits: try gpu.makeBuffer(maxT3 * align.ctc_classes * 4),
            bndEncProj: try gpu.makeBuffer(maxT3 * hidden * 4),
            bndX: try gpu.makeBuffer(maxFrames * hidden * 4),
            bndNorm: try gpu.makeBuffer(maxFrames * hidden * 2),
            bndIm2Col: try gpu.makeBuffer(maxFrames * align.kernel_size * hidden * 2),
            gnStats: try gpu.makeBuffer(16),
            bndLogits: try gpu.makeBuffer(maxFrames * 2 * 4)
        )
        alignBuffers = buffers
        return buffers
    }

    private func encodeAlignmentHeads(
        _ e: MTLComputeCommandEncoder,
        T: Int,
        T3: Int,
        align: CohereMetalIndex.AlignmentConfig,
        bufs: AlignmentBuffers
    ) throws {
        let D = cfg.encoder.dim, hidden = align.hidden_size
        // 1. Word timestamp CTC head: [T3, D] * [ctc_classes, D]^T + bias -> [T3, ctc_classes] float
        try gemm(e, x: bufs.tsTap, w: "align.ctc.w", out: (bufs.ctcLogits, 0), M: T3, N: align.ctc_classes, K: D, epi: .float)

        // 2. Boundary projector: enc_proj + mel_proj + subframe embeddings
        try gemm(e, x: bufs.bndTap, w: "align.bnd.enc.w", out: (bufs.bndEncProj, 0), M: T3, N: hidden, K: D, epi: .float)
        e.run(try gpu.pipeline("mel_norm_im2col"), .at(melBuf), .at(melStats), .at(bufs.bndIm2Col), .values(T),
              grid: size(640, T), of: 128)
        try gemm(e, x: bufs.bndIm2Col, w: "align.bnd.mel.w", out: (bufs.bndX, 0), M: T, N: hidden, K: 640, epi: .float)
        e.run(try gpu.pipeline("bnd_add_enc_subframe"), .at(bufs.bndX), .at(bufs.bndEncProj), try weight("align.bnd.sub"),
              .values(T, T3), grid: size(hidden, T), of: 256)

        // 3. Dilated residual blocks (GroupNorm(1, 256) -> Conv1d(k=5, dilation) -> GELU -> PW Conv1d -> Residual)
        for (block, dilation) in align.dilations.enumerated() {
            let o = "align.bnd.\(block)."
            for statistic in ["gn1_mean", "gn1_var"] {
                e.run(try gpu.pipeline(statistic), .at(bufs.bndX), .at(bufs.gnStats), .values(T * hidden), groups: size(1), of: 1024)
            }
            e.run(try gpu.pipeline("gn1_apply"), .at(bufs.bndX), .at(bufs.gnStats), try weight(o + "norm.w"), try weight(o + "norm.b"),
                  .at(bufs.bndNorm), .values(T), grid: size(hidden, T), of: 256)
            e.run(try gpu.pipeline("im2col_1d_256"), .at(bufs.bndNorm), .at(bufs.bndIm2Col), .values(T, dilation),
                  grid: size(1280, T), of: 256)
            try gemm(e, x: bufs.bndIm2Col, w: o + "conv.w", out: (bufs.bndNorm, 0), M: T, N: hidden, K: 1280, epi: .gelu)
            try gemm(e, x: bufs.bndNorm, w: o + "pw.w", out: (bufs.bndX, 0), M: T, N: hidden, K: hidden, epi: .residual)
        }

        // 4. Final classifier -> [T, 2] float
        e.run(try gpu.pipeline("bnd_out_2"), .at(bufs.bndX), try weight("align.bnd.out.w"), try weight("align.bnd.out.b"),
              .at(bufs.bndLogits), .values(T), groups: size(T, 2), of: 256)
    }

    /// Builds the pipelines a dictation needs now, for every clip-length tier, so the first window doesn't wait for them.
    private func warmPipelines() throws {
        let D = cfg.encoder.dim, F = cfg.encoder.ffn
        let fp16Shapes: [(N: Int, K: Int, epi: Epi, bias: Bool)] = [
            (256, 256, .silu, true),
            (D, 4096, .float, true),
            (2 * cfg.decoder.dim, D, .store, false),
        ]
        let encShapes: [(N: Int, K: Int, epi: Epi, bias: Bool)] = [
            (F, D, .swiglu, true),
            (D, F, .residual, true),
            (3 * D, D, .store, false),
            (D, D, .residual, true),
            (D, D, .glu, true),
        ]
        for (shapes, isQ8) in [(fp16Shapes, false), (encShapes, weights.isQuantized("enc.0.ff1.gu.w"))] {
            for shape in shapes {
                for M in [32, 80, 128, 160, 200, 400] {
                    _ = try gemmPipeline(isQ8: isQ8, M: M, N: shape.N, K: shape.K, epi: shape.epi, hasBias: shape.bias)
                }
            }
        }
        for name in [
            "rmsnorm_rows", "qk_norm_rope\(encHD)", "qk_norm_rope128",
            "attn_enc\(encHD)", "dwconv_silu\(D)",
            "sub_conv0", "sub_dw", "mel_frames", "mel_stats",
        ] {
            _ = try gpu.pipeline(name)
        }
    }
}
#endif
