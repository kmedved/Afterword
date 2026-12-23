#if os(macOS)
import AfterwordCore
import Darwin
import Foundation
import Metal

// MARK: - Shared Metal 4 Shader Compiler & Capability Check

/// Compiles and caches `CohereMetalKernels.metal` using Metal 4 (`languageVersion = .version4_0`).
/// Adapted from BradleyFarquharson/cohere-metal (MIT License).
@available(macOS 26.0, *)
private final class CohereMetalLibraryCache: @unchecked Sendable {
    static let shared = CohereMetalLibraryCache()

    private let lock = NSLock()
    private var cachedDevice: MTLDevice?
    private var cachedLibrary: MTLLibrary?

    /// Fast, non-blocking capability check suitable for SwiftUI view bodies (no shader compilation).
    func isDeviceAndShaderAvailable() -> Bool {
        lock.lock()
        let existingDevice = cachedDevice
        lock.unlock()
        let device: MTLDevice
        if let existingDevice {
            device = existingDevice
        } else {
            guard let created = MTLCreateSystemDefaultDevice() else { return false }
            lock.lock()
            if cachedDevice == nil { cachedDevice = created }
            device = cachedDevice ?? created
            lock.unlock()
        }
        guard device.supportsFamily(.metal4), device.supportsFamily(.apple7),
              Bundle.main.url(forResource: "CohereMetalKernels", withExtension: "metal") != nil else {
            return false
        }
        return true
    }

    /// Whether this GPU may run INT8 `gemm_q8` / Q4 weights: Apple GPU family 9 (M3) and newer, where the
    /// Q8/Q4 kernels were validated (M3/M4 upstream, M5 here). M1/M2 stay on FP16 weights.
    func supportsQuantizedWeights() -> Bool {
        guard isDeviceAndShaderAvailable() else { return false }
        lock.lock()
        let device = cachedDevice
        lock.unlock()
        return device?.supportsFamily(.apple9) == true
    }

    func deviceAndLibrary() throws -> (MTLDevice, MTLLibrary) {
        lock.lock()
        if let dev = cachedDevice, let lib = cachedLibrary {
            lock.unlock()
            return (dev, lib)
        }
        let existingDevice = cachedDevice
        lock.unlock()

        guard let device = existingDevice ?? MTLCreateSystemDefaultDevice() else {
            throw CohereMetalError.unavailable("No Metal GPU device available.")
        }
        guard let kernelURL = Bundle.main.url(forResource: "CohereMetalKernels", withExtension: "metal") else {
            throw CohereMetalError.unavailable("CohereMetalKernels.metal is missing from the app bundle.")
        }
        let source = try String(contentsOf: kernelURL, encoding: .utf8)
        let options = MTLCompileOptions()
        options.languageVersion = .version4_0
        options.mathMode = .fast
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: source, options: options)
        } catch {
            // Do not permanently poison the cache on a transient compiler failure.
            throw CohereMetalError.unavailable("Metal 4 shader compile failed: \(error.localizedDescription)")
        }

        lock.lock()
        cachedDevice = device
        cachedLibrary = library
        lock.unlock()
        return (device, library)
    }
}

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

/// Checks whether the current Mac can run the Metal 4 Cohere GPU backend without stalling on shader compilation.
enum CohereMetalAvailability {
    /// Fast hardware/bundle capability check safe for SwiftUI view bodies (no shader compilation).
    static var isSupported: Bool {
        if #available(macOS 26.0, *) {
            return CohereMetalLibraryCache.shared.isDeviceAndShaderAvailable()
        }
        return false
    }

    /// Whether this Mac converts and upgrades Cohere Metal 4 weights to INT8 / 4-bit (Q8/Q4) and loads such
    /// folders: Apple GPU family 9 (M3) and newer. Older GPUs keep FP16 weights, and a Q8/Q4 folder there is
    /// treated as not installed so a re-download converts FP16 again.
    static var supportsQuantizedWeights: Bool {
        if #available(macOS 26.0, *) {
            return CohereMetalLibraryCache.shared.supportsQuantizedWeights()
        }
        return false
    }

    /// Full off-main-thread verification that the bundled Metal 4 shaders actually compile on this GPU.
    /// Call from background/actor contexts (e.g. `CohereModelStore.downloadModel`) before downloading Metal weights.
    static var canCompileShaders: Bool {
        guard isSupported else { return false }
        if #available(macOS 26.0, *) {
            return (try? CohereMetalLibraryCache.shared.deviceAndLibrary()) != nil
        }
        return false
    }
}

// MARK: - GPU Pipeline Cache & Mapped Weights

@available(macOS 26.0, *)
private final class CohereMetalGPU {
    private struct PipelineKey: Hashable {
        let name: String
        let i0: Int32
        let hasI0: Bool
        let b1: Bool
        let hasB1: Bool
        let b2: Bool
        let hasB2: Bool
        let b4: Bool
        let hasB4: Bool
    }

    let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary
    private var pipelines: [PipelineKey: MTLComputePipelineState] = [:]

    init() throws {
        let (device, library) = try CohereMetalLibraryCache.shared.deviceAndLibrary()
        guard let queue = device.makeCommandQueue() else {
            throw CohereMetalError.unavailable("Failed creating Metal command queue.")
        }
        self.device = device
        self.queue = queue
        self.library = library
    }

    func pipeline(_ name: String, epi: Int32? = nil, hasBias: Bool? = nil, gated: Bool? = nil, norm: Bool? = nil) throws -> MTLComputePipelineState {
        let key = PipelineKey(
            name: name,
            i0: epi ?? 0, hasI0: epi != nil,
            b1: hasBias ?? false, hasB1: hasBias != nil,
            b2: gated ?? false, hasB2: gated != nil,
            b4: norm ?? false, hasB4: norm != nil
        )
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

@available(macOS 26.0, *)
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

    func shape(_ name: String) throws -> [Int] {
        guard let entry = index.tensors[name] else {
            throw CohereMetalError.badModel("Missing tensor '\(name)' in index.json")
        }
        return entry.shape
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

// MARK: - Metal 4 Cohere Runner (Nano + 2B, 14 Languages, Optional 10 ms Alignment Heads)

/// Native Swift + Metal 4 GPU runner for Cohere Transcribe 2.0 (2B) and 2.0 Nano.
///
/// Encoder runs in FP16 with Metal 4 tensor ops and fused SwiGLU/GLU/SiLU/residual epilogues;
/// decoder matrices are re-packed to 4-bit groups on the GPU at load and decoded in a
/// GPU-resident loop. When `includeTiming` is requested, runs the native CTC + 10 ms word-boundary
/// alignment heads on the GPU and delegates alignment to `CohereWordAligner`.
///
/// Not thread-safe by itself; exclusively owned and serialized inside `CohereModelStore`.
@available(macOS 26.0, *)
final class CohereMetalRunner: CohereWindowRunner, @unchecked Sendable {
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
        let prep, selfAttn, selfAttnOne, crossAttn, next, embedRow: MTLComputePipelineState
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

    let backend: CohereRuntimeBackend = .metal4

    private let gpu: CohereMetalGPU
    private let weights: CohereMetalWeights
    private let cfg: CohereMetalIndex.Config
    private let vocabPieces: [String]
    private let specialTokens: Set<Int>
    private let ctcPieceToID: [String: Int]

    private let maxFrames: Int
    private let maxT1: Int
    private let maxT2: Int
    private let maxT3: Int
    private let maxLen: Int
    private let encHD: Int

    // Encoder buffers
    private let audioBuf, melBuf, melStats, melCos, melSin, sub0, sub1, sub1p, sub2, sub2p: MTLBuffer
    private let x, xn, h, qkv, ah, g, g2, enc: MTLBuffer
    private let encCos, encSin, decCos, decSin: MTLBuffer

    // Decoder buffers (`packed` is nil when decoder matrices are pre-packed zero-copy in `weights.bin`)
    private let crossKV, xd, dqkv, dah, dq, dh, logits, cacheK, cacheV, tokens, state: MTLBuffer
    private let packed: MTLBuffer?
    private let dec: DecoderRefs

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

        let maxFrames = Int(Self.maxClipSeconds * 16_000) / cfg.mel.hop + 1
        let maxT1 = (maxFrames - 1) / 2 + 1
        let maxT2 = (maxT1 - 1) / 2 + 1
        let maxT3 = (maxT2 - 1) / 2 + 1
        let maxLen = cfg.max_length
        self.maxFrames = maxFrames
        self.maxT1 = maxT1
        self.maxT2 = maxT2
        self.maxT3 = maxT3
        self.maxLen = maxLen

        let D = cfg.encoder.dim
        let F = cfg.encoder.ffn
        let DD = cfg.decoder.dim
        let L = cfg.decoder.layers
        let device = gpu.device
        func makeBuf(_ n: Int) throws -> MTLBuffer {
            guard let buf = device.makeBuffer(length: max(n, 16), options: .storageModeShared) else {
                throw CohereMetalError.unavailable("Failed allocating \(n)-byte Metal buffer")
            }
            return buf
        }

        self.audioBuf = try makeBuf(Int(Self.maxClipSeconds * 16_000 + 16_000) * 4)
        self.melBuf = try makeBuf(maxFrames * 128 * 4)
        self.melStats = try makeBuf(128 * 8)

        let win = try weights.floats("mel.window")
        let nb = cfg.mel.n_fft / 2 + 1
        let left = (cfg.mel.n_fft - win.count) / 2
        var cosT = [Float](repeating: 0, count: win.count * nb)
        var sinT = cosT
        for i in 0..<win.count {
            for k in 0..<nb {
                let a = 2.0 * Double.pi * Double(k) * Double(i + left) / Double(cfg.mel.n_fft)
                cosT[i * nb + k] = Float(Double(win[i]) * cos(a))
                sinT[i * nb + k] = Float(Double(win[i]) * sin(a))
            }
        }
        guard let melCos = device.makeBuffer(bytes: cosT, length: cosT.count * 4),
              let melSin = device.makeBuffer(bytes: sinT, length: sinT.count * 4) else {
            throw CohereMetalError.unavailable("Failed allocating mel DFT buffers")
        }
        self.melCos = melCos
        self.melSin = melSin

        self.sub0 = try makeBuf(maxT1 * 64 * 256 * 2)
        self.sub1 = try makeBuf(maxT2 * 32 * 256 * 2)
        self.sub1p = try makeBuf(maxT2 * 32 * 256 * 2)
        self.sub2 = try makeBuf(maxT3 * 16 * 256 * 2)
        self.sub2p = try makeBuf(maxT3 * 16 * 256 * 2)
        self.x = try makeBuf(maxT3 * D * 4)
        self.xn = try makeBuf(maxT3 * D * 2)
        self.h = try makeBuf(maxT3 * F * 2)
        self.qkv = try makeBuf((maxT3 + 32) * 3 * D * 2)
        self.ah = try makeBuf(maxT3 * D * 2)
        self.g = try makeBuf(maxT3 * D * 2)
        self.g2 = try makeBuf(maxT3 * D * 2)
        self.enc = try makeBuf(maxT3 * D * 2)
        self.crossKV = try makeBuf(L * maxT3 * 2 * DD * 2)

        let R = Self.maxRows
        self.xd = try makeBuf(R * DD * 4)
        self.dqkv = try makeBuf(R * (cfg.decoder.heads + 2 * cfg.decoder.kv_heads) * cfg.decoder.head_dim * 2)
        self.dah = try makeBuf(R * DD * 2)
        self.dq = try makeBuf(R * DD * 2)
        self.dh = try makeBuf(R * cfg.decoder.ffn * 2)
        self.logits = try makeBuf(cfg.decoder.vocab * 4)
        self.cacheK = try makeBuf(L * cfg.decoder.kv_heads * maxLen * cfg.decoder.head_dim * 2)
        self.cacheV = try makeBuf(L * cfg.decoder.kv_heads * maxLen * cfg.decoder.head_dim * 2)
        self.tokens = try makeBuf(maxLen * 4)
        self.state = try makeBuf(32)

        func ropeTables(_ positions: Int, _ headDim: Int, _ theta: Double) throws -> (MTLBuffer, MTLBuffer) {
            let half = headDim / 2
            var c = [Float](repeating: 0, count: positions * half)
            var s = c
            for p in 0..<positions {
                for i in 0..<half {
                    let inv = 1.0 / pow(theta, Double(2 * i) / Double(headDim))
                    let a = Double(p) * Double(Float(inv))
                    c[p * half + i] = Float(cos(Double(Float(a))))
                    s[p * half + i] = Float(sin(Double(Float(a))))
                }
            }
            guard let cb = device.makeBuffer(bytes: c, length: c.count * 4),
                  let sb = device.makeBuffer(bytes: s, length: s.count * 4) else {
                throw CohereMetalError.unavailable("Failed allocating RoPE tables")
            }
            return (cb, sb)
        }
        (self.encCos, self.encSin) = try ropeTables(maxT3 + 8, encHD, cfg.encoder.rope_theta)
        (self.decCos, self.decSin) = try ropeTables(maxLen + 8, cfg.decoder.head_dim, cfg.decoder.rope_theta)

        let (packedBuf, decoderRefs) = try Self.buildQuantizedDecoder(gpu: gpu, weights: weights, cfg: cfg, maxLen: maxLen, maxT3: maxT3)
        self.packed = packedBuf
        self.dec = decoderRefs

        try warmPipelines()
    }

    // MARK: - Public CohereWindowRunner API

    /// Lightweight GPU clock wake (~0.3 ms, mel front-end only — does not stream encoder/decoder weights).
    func wakeGPUClocks() {
        let wakeSamples = 2_560 // 160 ms -> 16 frames
        let wakeT = wakeSamples / cfg.mel.hop
        memset(audioBuf.contents(), 0, wakeSamples * MemoryLayout<Float>.size)
        guard let cb = gpu.queue.makeCommandBuffer(),
              let e = cb.makeComputeCommandEncoder(),
              let melFramesPipe = try? gpu.pipeline("mel_frames"),
              let melStatsPipe = try? gpu.pipeline("mel_stats"),
              let melFiltersOffset = try? weights.offset("mel.filters") else {
            return
        }
        e.setComputePipelineState(melFramesPipe)
        e.setBuffer(audioBuf, offset: 0, index: 0)
        e.setBuffer(melCos, offset: 0, index: 1)
        e.setBuffer(melSin, offset: 0, index: 2)
        e.setBuffer(weights.buffer, offset: melFiltersOffset, index: 3)
        e.setBuffer(melBuf, offset: 0, index: 4)
        var nt = SIMD2<Int32>(Int32(wakeSamples), Int32(wakeT))
        var pg = SIMD2<Float>(Float(cfg.mel.preemphasis), Float(cfg.mel.log_guard))
        e.setBytes(&nt, length: 8, index: 5)
        e.setBytes(&pg, length: 8, index: 6)
        e.dispatchThreadgroups(
            MTLSize(width: (wakeT + 7) / 8, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )

        e.setComputePipelineState(melStatsPipe)
        e.setBuffer(melBuf, offset: 0, index: 0)
        e.setBuffer(melStats, offset: 0, index: 1)
        var tFrames = Int32(wakeT), normEps = Float(cfg.mel.norm_eps)
        e.setBytes(&tFrames, length: 4, index: 2)
        e.setBytes(&normEps, length: 4, index: 3)
        e.dispatchThreadgroups(
            MTLSize(width: 128, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
        e.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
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
        let maxSamples = Int(Self.maxClipSeconds * 16_000)
        let clippedCount = min(audio.count, maxSamples)
        let T = clippedCount / cfg.mel.hop
        guard T >= 2 else {
            return CohereWindowResult(text: "", words: [], windowSeconds: Double(clippedCount) / 16_000.0, capped: false)
        }
        let T1 = (T - 1) / 2 + 1
        let T2 = (T1 - 1) / 2 + 1
        let T3 = (T2 - 1) / 2 + 1

        if includeTiming {
            guard cfg.alignment != nil, !ctcPieceToID.isEmpty else {
                throw CohereMetalError.badModel("Cohere Metal 4 model is missing alignment heads required for word timestamps.")
            }
        }
        let timingBufs = includeTiming ? try ensureAlignmentBuffers() : nil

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

        guard let encCB = gpu.queue.makeCommandBuffer(),
              let encEncoder = encCB.makeComputeCommandEncoder() else {
            throw CohereMetalError.unavailable("Failed creating Metal encoder command buffer.")
        }
        try encodeEncoder(
            encEncoder,
            samples: clippedCount,
            T: T,
            T1: T1,
            T2: T2,
            T3: T3,
            timingBufs: timingBufs
        )
        encodeEmbedding(encEncoder, rows: prompt.count)
        encEncoder.endEncoding()
        encCB.commit()

        // A decoder that lost the audio runs on to `max_length`; capping the text by the window's length stops it up to
        // about three times sooner, and the capped window goes through `CohereLoopGuard`'s split-and-retry as before.
        let maxSteps = min(maxLen - prompt.count, Self.tokenCap(encoderFrames: T3))
        let estimate = min(1 + Int(Double(clippedCount) / 16_000.0 * 5.0) + 4, maxSteps)
        var encodedSteps = 0
        var inflight: [MTLCommandBuffer] = [encCB]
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
            guard let cbStep = gpu.queue.makeCommandBuffer(),
                  let stepEncoder = cbStep.makeComputeCommandEncoder() else {
                throw CohereMetalError.unavailable("Failed creating Metal decoder command buffer.")
            }
            encodeSteps(stepEncoder, count: n, S: T3, firstRows: encodedSteps == 0 ? prompt.count : 1)
            stepEncoder.endEncoding()
            cbStep.commit()
            inflight.append(cbStep)
            encodedSteps += n
        }
        for cb in inflight {
            cb.waitUntilCompleted()
            if firstGPUError == nil, let err = cb.error {
                firstGPUError = err
            }
        }
        if let error = firstGPUError ?? encCB.error {
            throw error
        }

        let endPos = Int(st[0]) + 1
        let sawEos = (endPos < maxLen) && (Int(tok[endPos]) == cfg.eos)
        let tokenCount = min(endPos + 1, maxLen)
        let ids: [Int] = prompt.count < tokenCount ? (prompt.count..<tokenCount).map { Int(tok[$0]) } : []
        let decodedText = detokenize(ids)

        var words: [TimedTextPiece] = []
        if let timingBufs, let align = cfg.alignment, !decodedText.isEmpty {
            guard let alignCB = gpu.queue.makeCommandBuffer(),
                  let alignEnc = alignCB.makeComputeCommandEncoder() else {
                throw CohereMetalError.unavailable("Failed creating Metal alignment command buffer.")
            }
            try encodeAlignmentHeads(alignEnc, T: T, T3: T3, align: align, bufs: timingBufs)
            alignEnc.endEncoding()
            alignCB.commit()
            alignCB.waitUntilCompleted()
            if let err = alignCB.error { throw err }

            let ctcPtr = timingBufs.ctcLogits.contents().assumingMemoryBound(to: Float.self)
            let bndPtr = timingBufs.bndLogits.contents().assumingMemoryBound(to: Float.self)
            words = CohereWordAligner.decodeWords(
                decoderText: decodedText,
                ctcPieceToID: ctcPieceToID,
                ctcLogits: ctcPtr,
                ctcRowStride: align.ctc_classes,
                ctcColStride: 1,
                ctcClasses: align.ctc_classes,
                blankID: align.blank,
                boundaryLogits: bndPtr,
                boundaryRowStride: 2,
                boundaryColStride: 1,
                boundaryWindowFrames: align.boundary_window_frames,
                boundaryMinDurationFrames: align.boundary_min_duration_frames,
                validEnc: T3,
                validMel: T,
                offsetMs: offsetMs
            )
        } else if !decodedText.isEmpty {
            words = [TimedTextPiece(startMs: offsetMs, endMs: offsetMs + T * 10, text: decodedText)]
        }

        return CohereWindowResult(
            text: decodedText,
            words: words,
            windowSeconds: Double(clippedCount) / 16_000.0,
            capped: !sawEos
        )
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
        guard !ids.isEmpty else { return "" }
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

    // MARK: - Decoder 4-Bit Packing

    private static func buildQuantizedDecoder(
        gpu: CohereMetalGPU,
        weights: CohereMetalWeights,
        cfg: CohereMetalIndex.Config,
        maxLen: Int,
        maxT3: Int
    ) throws -> (MTLBuffer?, DecoderRefs) {
        let dc = cfg.decoder
        enum Role: CaseIterable { case qkv, selfO, crossQ, crossO, gateUp, down, head }
        let names: [(Role, String)] = [
            (.qkv, "self.qkv.w"), (.selfO, "self.o.w"),
            (.crossQ, "cross.q.w"), (.crossO, "cross.o.w"),
            (.gateUp, "mlp.gu.w"), (.down, "mlp.down.w")
        ]
        let headName = weights.isQuantized("dec.head.w") ? "dec.head.w" : "dec.embed"
        var jobs: [(role: Role, name: String)] = [(.head, headName)]
        for i in 0..<dc.layers { jobs += names.map { ($0.0, "dec.\(i).\($0.1)") } }

        var runtimeJobs: [(role: Role, name: String)] = []
        var loc: [String: (buf: MTLBuffer, q: Int, s: Int, four: Bool)] = [:]
        var at: [String: (q: Int, s: Int)] = [:]
        var size = 0
        for job in jobs {
            let m = try weights.matrix(job.name)
            if let scaleOffset = m.scaleOffset {
                loc[job.name] = (weights.buffer, m.offset, scaleOffset, m.dtype == "q4")
                continue
            }
            guard m.shape.count == 2, m.shape[1] % 32 == 0 else {
                throw CohereMetalError.badModel("Decoder weight '\(job.name)' shape \(m.shape) can't be 4-bit packed")
            }
            runtimeJobs.append(job)
            let rows = m.shape[0], K = m.shape[1]
            let q = size
            let sc = q + rows * K / 2
            size = (sc + rows * K / 32 * 4 + 255) / 256 * 256
            at[job.name] = (q, sc)
        }

        let packedBuffer: MTLBuffer?
        if !runtimeJobs.isEmpty {
            guard let buffer = gpu.device.makeBuffer(length: max(size, 16), options: .storageModePrivate),
                  let cb = gpu.queue.makeCommandBuffer(),
                  let e = cb.makeComputeCommandEncoder() else {
                throw CohereMetalError.unavailable("Failed creating Metal buffer for 4-bit decoder packing.")
            }
            let q4Pipe = try gpu.pipeline("quantize_rows_q4")
            e.setComputePipelineState(q4Pipe)
            for job in runtimeJobs {
                let shape = try weights.shape(job.name)
                let (q, sc) = at[job.name]!
                var K = Int32(shape[1])
                e.setBuffer(weights.buffer, offset: try weights.offset(job.name), index: 0)
                e.setBuffer(buffer, offset: q, index: 1)
                e.setBuffer(buffer, offset: sc, index: 2)
                e.setBytes(&K, length: 4, index: 3)
                e.dispatchThreads(
                    MTLSize(width: shape[1] / 32, height: shape[0], depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1)
                )
                loc[job.name] = (buffer, q, sc, true)
            }
            e.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            if let error = cb.error { throw error }
            packedBuffer = buffer
        } else {
            packedBuffer = nil
        }

        func mat(_ name: String, _ role: Role) throws -> Mat {
            let (epi, norm): (Epi, Bool) = switch role {
            case .qkv, .crossQ: (.store, true)
            case .selfO, .crossO, .down: (.residual, false)
            case .gateUp: (.swiglu, true)
            case .head: (.float, true)
            }
            guard let info = loc[name] else {
                throw CohereMetalError.badModel("Missing packed decoder tensor '\(name)'")
            }
            let prefix = info.four ? "gemv_q4" : "gemv_q8"
            let rows = (role == .head) ? 2 : 1
            let pipeline = try gpu.pipeline("\(prefix)_r\(rows)", epi: epi.rawValue, gated: true, norm: norm)
            let multiRow = try gpu.pipeline("\(prefix)_r1_rows", epi: epi.rawValue, gated: true, norm: norm)
            return Mat(wBuf: info.buf, q: info.q, s: info.s, pipeline: pipeline, rowsPerSimdgroup: rows, multiRow: multiRow)
        }

        let cacheStride = dc.kv_heads * maxLen * dc.head_dim * 2
        let layers = try (0..<dc.layers).map { i -> DecoderRefs.Layer in
            let o = "dec.\(i)."
            return DecoderRefs.Layer(
                qkv: try mat(o + "self.qkv.w", .qkv),
                selfO: try mat(o + "self.o.w", .selfO),
                crossQ: try mat(o + "cross.q.w", .crossQ),
                crossO: try mat(o + "cross.o.w", .crossO),
                gateUp: try mat(o + "mlp.gu.w", .gateUp),
                down: try mat(o + "mlp.down.w", .down),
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
        let refs = DecoderRefs(
            layers: layers,
            head: try mat(headName, .head),
            embed: try weights.offset("dec.embed"),
            finalNorm: try weights.offset("dec.norm"),
            prep: try gpu.pipeline("dec_prep"),
            selfAttn: try gpu.pipeline("dec_self_attn"),
            selfAttnOne: try gpu.pipeline("dec_self_attn_one"),
            crossAttn: try gpu.pipeline("dec_cross_attn"),
            next: try gpu.pipeline("dec_next"),
            embedRow: try gpu.pipeline("dec_embed")
        )
        return (packedBuffer, refs)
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

    private func gemm(
        _ e: MTLComputeCommandEncoder,
        x: (MTLBuffer, Int),
        w wt: String,
        bias: String?,
        out: (MTLBuffer, Int),
        M: Int,
        N: Int,
        K: Int,
        epi: Epi,
        scale: Float = 1
    ) throws {
        let m = try weights.matrix(wt)
        guard m.dtype == "f16" || m.dtype == "i8" else {
            throw CohereMetalError.badModel("Encoder weight '\(wt)' is \(m.dtype); gemm takes f16 or i8")
        }
        let isQ8 = m.dtype == "i8"
        let (tm, tn, sgs) = Self.gemmTile(isQ8: isQ8, M: M, N: N, K: K, paired: epi == .swiglu || epi == .glu)
        let prefix = isQ8 ? "gemm_q8" : "gemm"
        let p = try gpu.pipeline("\(prefix)_\(tm)x\(tn)_\(sgs)", epi: epi.rawValue, hasBias: bias != nil)
        e.setComputePipelineState(p)
        e.setBuffer(x.0, offset: x.1, index: 0)
        e.setBuffer(weights.buffer, offset: m.offset, index: 1)
        if let bias {
            e.setBuffer(weights.buffer, offset: try weights.offset(bias), index: 2)
        } else {
            e.setBuffer(weights.buffer, offset: 0, index: 2)
        }
        e.setBuffer(out.0, offset: out.1, index: 3)
        var params = (Int32(M), Int32(N), Int32(K), scale)
        e.setBytes(&params, length: 16, index: 4)
        if isQ8, let scaleOffset = m.scaleOffset {
            e.setBuffer(weights.buffer, offset: scaleOffset, index: 5)
        }
        e.dispatchThreadgroups(
            MTLSize(width: (N + tn - 1) / tn, height: (M + tm - 1) / tm, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 32 * sgs, height: 1, depth: 1)
        )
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
        _ e: MTLComputeCommandEncoder,
        x xin: MTLBuffer,
        w wt: String,
        y: MTLBuffer,
        rows: Int,
        D: Int,
        eps: Double
    ) throws {
        e.setComputePipelineState(try gpu.pipeline("rmsnorm_rows"))
        e.setBuffer(xin, offset: 0, index: 0)
        e.setBuffer(weights.buffer, offset: try weights.offset(wt), index: 1)
        e.setBuffer(y, offset: 0, index: 2)
        var params = (Int32(D), Float(eps))
        e.setBytes(&params, length: 8, index: 3)
        e.dispatchThreadgroups(
            MTLSize(width: rows, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
    }

    private func normRope(
        _ e: MTLComputeCommandEncoder,
        buf: (MTLBuffer, Int),
        hd: Int,
        isEncoder: Bool,
        rows: Int,
        rowStride: Int,
        qHeads: Int,
        kHeads: Int,
        qOff: Int,
        kOff: Int,
        qw: String?,
        kw: String,
        rope: Bool,
        eps: Double
    ) throws {
        e.setComputePipelineState(try gpu.pipeline("qk_norm_rope\(hd)"))
        e.setBuffer(buf.0, offset: buf.1, index: 0)
        e.setBuffer(weights.buffer, offset: try weights.offset(qw ?? kw), index: 1)
        e.setBuffer(weights.buffer, offset: try weights.offset(kw), index: 2)
        e.setBuffer(isEncoder ? encCos : decCos, offset: 0, index: 3)
        e.setBuffer(isEncoder ? encSin : decSin, offset: 0, index: 4)
        var params = (Int32(rowStride), Int32(qHeads), Int32(kHeads), Int32(qOff), Int32(kOff), Int32(0), Int32(rope ? 1 : 0), Float(eps))
        e.setBytes(&params, length: 32, index: 5)
        e.dispatchThreadgroups(
            MTLSize(width: rows, height: qHeads + kHeads, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
        )
    }

    private func encodeCopyF32ToF16(
        _ e: MTLComputeCommandEncoder,
        src: MTLBuffer,
        dst: MTLBuffer,
        count: Int
    ) throws {
        e.setComputePipelineState(try gpu.pipeline("copy_f32_to_f16"))
        e.setBuffer(src, offset: 0, index: 0)
        e.setBuffer(dst, offset: 0, index: 1)
        var c = Int32(count)
        e.setBytes(&c, length: 4, index: 2)
        e.dispatchThreads(
            MTLSize(width: count, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
    }

    private func encodeEncoder(
        _ e: MTLComputeCommandEncoder,
        samples: Int,
        T: Int,
        T1: Int,
        T2: Int,
        T3: Int,
        timingBufs: AlignmentBuffers?
    ) throws {
        let c = cfg.encoder, D = c.dim, F = c.ffn
        // Mel features
        e.setComputePipelineState(try gpu.pipeline("mel_frames"))
        e.setBuffer(audioBuf, offset: 0, index: 0)
        e.setBuffer(melCos, offset: 0, index: 1)
        e.setBuffer(melSin, offset: 0, index: 2)
        e.setBuffer(weights.buffer, offset: try weights.offset("mel.filters"), index: 3)
        e.setBuffer(melBuf, offset: 0, index: 4)
        var nt = SIMD2<Int32>(Int32(samples), Int32(T))
        var pg = SIMD2<Float>(Float(cfg.mel.preemphasis), Float(cfg.mel.log_guard))
        e.setBytes(&nt, length: 8, index: 5)
        e.setBytes(&pg, length: 8, index: 6)
        e.dispatchThreadgroups(MTLSize(width: (T + 7) / 8, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

        e.setComputePipelineState(try gpu.pipeline("mel_stats"))
        e.setBuffer(melBuf, offset: 0, index: 0)
        e.setBuffer(melStats, offset: 0, index: 1)
        var tFrames = Int32(T), normEps = Float(cfg.mel.norm_eps)
        e.setBytes(&tFrames, length: 4, index: 2)
        e.setBytes(&normEps, length: 4, index: 3)
        e.dispatchThreadgroups(MTLSize(width: 128, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

        // Subsampler
        e.setComputePipelineState(try gpu.pipeline("sub_conv0"))
        e.setBuffer(melBuf, offset: 0, index: 0)
        e.setBuffer(weights.buffer, offset: try weights.offset("sub.conv0.w"), index: 1)
        e.setBuffer(weights.buffer, offset: try weights.offset("sub.conv0.b"), index: 2)
        e.setBuffer(sub0, offset: 0, index: 3)
        var d2 = SIMD2<Int32>(Int32(T), Int32(T1))
        e.setBytes(&d2, length: 8, index: 4)
        e.setBuffer(melStats, offset: 0, index: 5)
        e.dispatchThreads(MTLSize(width: 256, height: 64, depth: T1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

        func dw(_ input: MTLBuffer, _ output: MTLBuffer, Ti: Int, To: Int, Fi: Int, w: String, b: String) throws {
            e.setComputePipelineState(try gpu.pipeline("sub_dw"))
            e.setBuffer(input, offset: 0, index: 0)
            e.setBuffer(weights.buffer, offset: try weights.offset(w), index: 1)
            e.setBuffer(weights.buffer, offset: try weights.offset(b), index: 2)
            e.setBuffer(output, offset: 0, index: 3)
            var d3 = SIMD3<Int32>(Int32(Ti), Int32(To), Int32(Fi))
            e.setBytes(&d3, length: 16, index: 4)
            e.dispatchThreads(MTLSize(width: 256, height: Fi / 2, depth: To), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        }
        try dw(sub0, sub1, Ti: T1, To: T2, Fi: 64, w: "sub.dw1.w", b: "sub.dw1.b")
        try gemm(e, x: (sub1, 0), w: "sub.pw1.w", bias: "sub.pw1.b", out: (sub1p, 0), M: T2 * 32, N: 256, K: 256, epi: .silu)
        try dw(sub1p, sub2, Ti: T2, To: T3, Fi: 32, w: "sub.dw2.w", b: "sub.dw2.b")
        try gemm(e, x: (sub2, 0), w: "sub.pw2.w", bias: "sub.pw2.b", out: (sub2p, 0), M: T3 * 16, N: 256, K: 256, epi: .silu)
        try gemm(e, x: (sub2p, 0), w: "sub.out.w", bias: "sub.out.b", out: (x, 0), M: T3, N: D, K: 4096, epi: .float)

        let tsLayer = cfg.alignment?.timestamp_layer
        let bndLayer = cfg.alignment?.boundary_layer
        var tBytes = Int32(T3)

        for i in 0..<c.layers {
            let o = "enc.\(i)."
            try rmsnorm(e, x: x, w: o + "norm_feed_forward1", y: xn, rows: T3, D: D, eps: c.eps)
            try gemm(e, x: (xn, 0), w: o + "ff1.gu.w", bias: o + "ff1.gu.b", out: (h, 0), M: T3, N: F, K: D, epi: .swiglu)
            try gemm(e, x: (h, 0), w: o + "ff1.down.w", bias: o + "ff1.down.b", out: (x, 0), M: T3, N: D, K: F, epi: .residual, scale: 0.5)

            try rmsnorm(e, x: x, w: o + "norm_self_att", y: xn, rows: T3, D: D, eps: c.eps)
            try gemm(e, x: (xn, 0), w: o + "attn.qkv.w", bias: nil, out: (qkv, 0), M: T3, N: 3 * D, K: D, epi: .store)
            try normRope(e, buf: (qkv, 0), hd: encHD, isEncoder: true, rows: T3, rowStride: 3 * D, qHeads: c.heads, kHeads: c.heads, qOff: 0, kOff: D,
                         qw: o + "attn.qn", kw: o + "attn.kn", rope: true, eps: c.eps)
            e.setComputePipelineState(try gpu.pipeline("attn_enc\(encHD)"))
            e.setBuffer(qkv, offset: 0, index: 0)
            e.setBuffer(ah, offset: 0, index: 1)
            e.setBytes(&tBytes, length: 4, index: 2)
            e.dispatchThreadgroups(MTLSize(width: (T3 + 31) / 32, height: c.heads, depth: 1), threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
            try gemm(e, x: (ah, 0), w: o + "attn.o.w", bias: o + "attn.o.b", out: (x, 0), M: T3, N: D, K: D, epi: .residual)

            try rmsnorm(e, x: x, w: o + "norm_conv", y: xn, rows: T3, D: D, eps: c.eps)
            try gemm(e, x: (xn, 0), w: o + "conv.pw1.w", bias: o + "conv.pw1.b", out: (g, 0), M: T3, N: D, K: D, epi: .glu)
            e.setComputePipelineState(try gpu.pipeline("dwconv_silu\(D)"))
            e.setBuffer(g, offset: 0, index: 0)
            e.setBuffer(weights.buffer, offset: try weights.offset(o + "conv.dw.w"), index: 1)
            e.setBuffer(weights.buffer, offset: try weights.offset(o + "conv.dw.b"), index: 2)
            e.setBuffer(g2, offset: 0, index: 3)
            e.setBytes(&tBytes, length: 4, index: 4)
            e.dispatchThreads(MTLSize(width: D, height: T3, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            try gemm(e, x: (g2, 0), w: o + "conv.pw2.w", bias: o + "conv.pw2.b", out: (x, 0), M: T3, N: D, K: D, epi: .residual)

            try rmsnorm(e, x: x, w: o + "norm_feed_forward2", y: xn, rows: T3, D: D, eps: c.eps)
            try gemm(e, x: (xn, 0), w: o + "ff2.gu.w", bias: o + "ff2.gu.b", out: (h, 0), M: T3, N: F, K: D, epi: .swiglu)
            try gemm(e, x: (h, 0), w: o + "ff2.down.w", bias: o + "ff2.down.b", out: (x, 0), M: T3, N: D, K: F, epi: .residual, scale: 0.5)

            if let timingBufs {
                if i == tsLayer {
                    try encodeCopyF32ToF16(e, src: x, dst: timingBufs.tsTap, count: T3 * D)
                }
                if i == bndLayer {
                    try encodeCopyF32ToF16(e, src: x, dst: timingBufs.bndTap, count: T3 * D)
                }
            }
        }
        try rmsnorm(e, x: x, w: "enc.out_norm", y: enc, rows: T3, D: D, eps: c.eps)

        let dc = cfg.decoder, DD = dc.dim
        for i in 0..<dc.layers {
            let off = i * maxT3 * 2 * DD * 2
            try gemm(e, x: (enc, 0), w: "dec.\(i).cross.kv.w", bias: nil, out: (crossKV, off), M: T3, N: 2 * DD, K: D, epi: .store)
            try normRope(e, buf: (crossKV, off), hd: 128, isEncoder: false, rows: T3, rowStride: 2 * DD, qHeads: 0, kHeads: dc.heads, qOff: 0, kOff: 0,
                         qw: nil, kw: "dec.\(i).cross.kn", rope: false, eps: dc.eps)
        }
    }

    private func encodeEmbedding(_ e: MTLComputeCommandEncoder, rows: Int) {
        var M = Int32(rows)
        e.setComputePipelineState(dec.embedRow)
        e.setBuffer(weights.buffer, offset: dec.embed, index: 0)
        e.setBuffer(tokens, offset: 0, index: 1)
        e.setBuffer(xd, offset: 0, index: 2)
        e.setBuffer(state, offset: 0, index: 3)
        e.setBytes(&M, length: 4, index: 4)
        e.dispatchThreads(
            MTLSize(width: rows * cfg.decoder.dim, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
    }

    private func encodeSteps(_ e: MTLComputeCommandEncoder, count: Int, S: Int, firstRows: Int) {
        let dc = cfg.decoder, DD = dc.dim
        let qkvN = (dc.heads + 2 * dc.kv_heads) * dc.head_dim
        var sBytes = Int32(S), eps = Float(dc.eps), vocab = Int32(dc.vocab)
        let attnThreads = MTLSize(width: 1024, height: 1, depth: 1)
        for step in 0..<count {
            let rows = step == 0 ? firstRows : 1
            var M = Int32(rows)
            let heads = MTLSize(width: dc.heads, height: rows, depth: 1)
            for l in dec.layers {
                gemv(e, l.qkv, x: xd, out: dqkv, N: qkvN, K: DD, rows: rows, norm: l.inputNorm)
                if rows == 1 {
                    e.setComputePipelineState(dec.selfAttnOne)
                } else {
                    e.setComputePipelineState(dec.prep)
                }
                e.setBuffer(dqkv, offset: 0, index: 0)
                e.setBuffer(weights.buffer, offset: l.qNorm, index: 1)
                e.setBuffer(weights.buffer, offset: l.kNorm, index: 2)
                e.setBuffer(decCos, offset: 0, index: 3)
                e.setBuffer(decSin, offset: 0, index: 4)
                e.setBuffer(cacheK, offset: l.cache, index: 5)
                e.setBuffer(cacheV, offset: l.cache, index: 6)
                e.setBuffer(state, offset: 0, index: 7)
                e.setBytes(&eps, length: 4, index: 8)
                if rows == 1 {
                    e.setBuffer(dah, offset: 0, index: 9)
                    e.dispatchThreadgroups(heads, threadsPerThreadgroup: attnThreads)
                } else {
                    e.setBytes(&M, length: 4, index: 9)
                    e.dispatchThreadgroups(
                        MTLSize(width: dc.heads + dc.kv_heads, height: rows, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                    )
                    e.setComputePipelineState(dec.selfAttn)
                    e.setBuffer(dqkv, offset: 0, index: 0)
                    e.setBuffer(cacheK, offset: l.cache, index: 1)
                    e.setBuffer(cacheV, offset: l.cache, index: 2)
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

    // MARK: - GPU Alignment Heads (CTC + 10 ms Dilated-Conv Boundary Head)

    private func ensureAlignmentBuffers() throws -> AlignmentBuffers {
        if let alignBuffers { return alignBuffers }
        guard let align = cfg.alignment else {
            throw CohereMetalError.badModel("Model does not include alignment head weights.")
        }
        let device = gpu.device
        func makeBuf(_ n: Int) throws -> MTLBuffer {
            guard let b = device.makeBuffer(length: max(n, 16), options: .storageModeShared) else {
                throw CohereMetalError.unavailable("Failed allocating alignment Metal buffer (\(n) bytes).")
            }
            return b
        }
        let D = cfg.encoder.dim
        let bh = align.hidden_size
        let bk = align.kernel_size
        let bufs = AlignmentBuffers(
            tsTap: try makeBuf(maxT3 * D * 2),
            bndTap: try makeBuf(maxT3 * D * 2),
            ctcLogits: try makeBuf(maxT3 * align.ctc_classes * 4),
            bndEncProj: try makeBuf(maxT3 * bh * 4),
            bndX: try makeBuf(maxFrames * bh * 4),
            bndNorm: try makeBuf(maxFrames * bh * 2),
            bndIm2Col: try makeBuf(maxFrames * bk * bh * 2),
            gnStats: try makeBuf(16),
            bndLogits: try makeBuf(maxFrames * 2 * 4)
        )
        self.alignBuffers = bufs
        return bufs
    }

    private func encodeAlignmentHeads(
        _ e: MTLComputeCommandEncoder,
        T: Int,
        T3: Int,
        align: CohereMetalIndex.AlignmentConfig,
        bufs: AlignmentBuffers
    ) throws {
        let D = cfg.encoder.dim
        let bh = align.hidden_size

        // 1. Word timestamp CTC head: [T3, D] * [ctc_classes, D]^T + bias -> [T3, ctc_classes] float
        try gemm(e, x: (bufs.tsTap, 0), w: "align.ctc.w", bias: "align.ctc.b", out: (bufs.ctcLogits, 0),
                 M: T3, N: align.ctc_classes, K: D, epi: .float)

        // 2. Boundary projector: enc_proj + mel_proj + subframe embeddings
        try gemm(e, x: (bufs.bndTap, 0), w: "align.bnd.enc.w", bias: "align.bnd.enc.b", out: (bufs.bndEncProj, 0),
                 M: T3, N: bh, K: D, epi: .float)

        var t32 = Int32(T)
        e.setComputePipelineState(try gpu.pipeline("mel_norm_im2col"))
        e.setBuffer(melBuf, offset: 0, index: 0)
        e.setBuffer(melStats, offset: 0, index: 1)
        e.setBuffer(bufs.bndIm2Col, offset: 0, index: 2)
        e.setBytes(&t32, length: 4, index: 3)
        e.dispatchThreads(MTLSize(width: 640, height: T, depth: 1), threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))

        try gemm(e, x: (bufs.bndIm2Col, 0), w: "align.bnd.mel.w", bias: "align.bnd.mel.b", out: (bufs.bndX, 0),
                 M: T, N: bh, K: 640, epi: .float)

        var dims = SIMD2<Int32>(Int32(T), Int32(T3))
        e.setComputePipelineState(try gpu.pipeline("bnd_add_enc_subframe"))
        e.setBuffer(bufs.bndX, offset: 0, index: 0)
        e.setBuffer(bufs.bndEncProj, offset: 0, index: 1)
        e.setBuffer(weights.buffer, offset: try weights.offset("align.bnd.sub"), index: 2)
        e.setBytes(&dims, length: 8, index: 3)
        e.dispatchThreads(MTLSize(width: bh, height: T, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

        // 3. 4 dilated residual blocks (GroupNorm(1, 256) -> Conv1d(k=5, dilation) -> GELU -> PW Conv1d -> Residual)
        var elemCount = Int32(T * bh)
        let gnMeanPipe = try gpu.pipeline("gn1_mean")
        let gnVarPipe = try gpu.pipeline("gn1_var")
        let gnApplyPipe = try gpu.pipeline("gn1_apply")
        let im2colPipe = try gpu.pipeline("im2col_1d_256")

        for (bi, dilation) in align.dilations.enumerated() {
            let bo = "align.bnd.\(bi)."
            e.setComputePipelineState(gnMeanPipe)
            e.setBuffer(bufs.bndX, offset: 0, index: 0)
            e.setBuffer(bufs.gnStats, offset: 0, index: 1)
            e.setBytes(&elemCount, length: 4, index: 2)
            e.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1024, height: 1, depth: 1))

            e.setComputePipelineState(gnVarPipe)
            e.setBuffer(bufs.bndX, offset: 0, index: 0)
            e.setBuffer(bufs.gnStats, offset: 0, index: 1)
            e.setBytes(&elemCount, length: 4, index: 2)
            e.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1024, height: 1, depth: 1))

            e.setComputePipelineState(gnApplyPipe)
            e.setBuffer(bufs.bndX, offset: 0, index: 0)
            e.setBuffer(bufs.gnStats, offset: 0, index: 1)
            e.setBuffer(weights.buffer, offset: try weights.offset(bo + "norm.w"), index: 2)
            e.setBuffer(weights.buffer, offset: try weights.offset(bo + "norm.b"), index: 3)
            e.setBuffer(bufs.bndNorm, offset: 0, index: 4)
            e.setBytes(&t32, length: 4, index: 5)
            e.dispatchThreads(MTLSize(width: bh, height: T, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

            var imParams = SIMD2<Int32>(Int32(T), Int32(dilation))
            e.setComputePipelineState(im2colPipe)
            e.setBuffer(bufs.bndNorm, offset: 0, index: 0)
            e.setBuffer(bufs.bndIm2Col, offset: 0, index: 1)
            e.setBytes(&imParams, length: 8, index: 2)
            e.dispatchThreads(MTLSize(width: 1280, height: T, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))

            try gemm(e, x: (bufs.bndIm2Col, 0), w: bo + "conv.w", bias: bo + "conv.b", out: (bufs.bndNorm, 0),
                     M: T, N: bh, K: 1280, epi: .gelu)
            try gemm(e, x: (bufs.bndNorm, 0), w: bo + "pw.w", bias: bo + "pw.b", out: (bufs.bndX, 0),
                     M: T, N: bh, K: bh, epi: .residual)
        }

        // 4. Final classifier -> [T, 2] float
        e.setComputePipelineState(try gpu.pipeline("bnd_out_2"))
        e.setBuffer(bufs.bndX, offset: 0, index: 0)
        e.setBuffer(weights.buffer, offset: try weights.offset("align.bnd.out.w"), index: 1)
        e.setBuffer(weights.buffer, offset: try weights.offset("align.bnd.out.b"), index: 2)
        e.setBuffer(bufs.bndLogits, offset: 0, index: 3)
        e.setBytes(&t32, length: 4, index: 4)
        e.dispatchThreadgroups(MTLSize(width: T, height: 2, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
    }

    private func warmPipelines() throws {
        let D = cfg.encoder.dim, F = cfg.encoder.ffn
        let encIsQ8 = weights.isQuantized("enc.0.ff1.gu.w")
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
        for shape in fp16Shapes {
            for M in [32, 80, 160, 400] {
                let (tm, tn, sgs) = Self.gemmTile(isQ8: false, M: M, N: shape.N, K: shape.K, paired: shape.epi == .swiglu || shape.epi == .glu)
                _ = try gpu.pipeline("gemm_\(tm)x\(tn)_\(sgs)", epi: shape.epi.rawValue, hasBias: shape.bias)
            }
        }
        let encPrefix = encIsQ8 ? "gemm_q8" : "gemm"
        for shape in encShapes {
            for M in [32, 80, 128, 200, 400] {
                let (tm, tn, sgs) = Self.gemmTile(isQ8: encIsQ8, M: M, N: shape.N, K: shape.K, paired: shape.epi == .swiglu || shape.epi == .glu)
                _ = try gpu.pipeline("\(encPrefix)_\(tm)x\(tn)_\(sgs)", epi: shape.epi.rawValue, hasBias: shape.bias)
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
