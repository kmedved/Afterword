#if canImport(CoreML) && !os(watchOS)
@preconcurrency import CoreML
import Foundation

// Adapted from MIT-licensed anomalyco/hex `ios/HEXMobile/CleanupV3/CleanupV3Engine.swift`
// (see THIRD_PARTY_NOTICES.md). Afterword changes: an explicit model folder instead of Hex's
// model store, one ASR policy and the style passed directly, a dispatch memory-pressure source in
// place of UIKit's memory warning, the caller's own time budget, and `cleanIfLoaded`, which fails
// open at once while the model is still loading so a dictation never waits on a cold load.

/// Schema-3 `CleanupTaggerV3.1` engine (`src/dictation/cleanup/v2/v3/`). Loads the compiled
/// model on `.cpuOnly`, warms on a dedicated serial queue, unloads under memory pressure or on
/// request, and fails open within its time budget while preserving every newline.
nonisolated final class CleanupV3Engine: @unchecked Sendable {
    /// The tagger reads text `DictationFormatter` wrote, always cased and punctuated: Hex's policy
    /// for Cohere and Whisper.
    private static let asr = CleanupV3Asr.qwen3
    private static let warmUpLine =
        "Um, so I was going to send the notes at two thirty, actually let's meet tomorrow."

    enum EngineError: Error, Equatable, LocalizedError {
        case emptyInput
        case deadlineExpired
        case badOutputShape(String)
        case missingAtomScores
        case notInstalled

        var errorDescription: String? {
            switch self {
            case .emptyInput: "the cleanup v3 model was given no words"
            case .deadlineExpired: "cleanup deadline expired"
            case .badOutputShape(let name): "the cleanup v3 model's \(name) has the wrong shape"
            case .missingAtomScores: "cleanup v3 missing atom scores"
            case .notInstalled: "the cleanup model is not installed"
            }
        }
    }

    typealias LineScorer = @Sendable (
        _ words: [String],
        _ asr: CleanupV3Asr,
        _ casual: Bool
    ) throws -> ([CleanupV3Logits], CleanupV3Config)

    private struct Loaded {
        let model: MLModel
        let tokenizer: BpeTokenizer
        let config: CleanupV3Config
    }

    private let queue = DispatchQueue(label: "afterword.cleanup-tagger-v3", qos: .userInitiated)
    private let directory: URL?
    private let injectedScorer: LineScorer?
    private let stateLock = NSLock()
    /// Guarded by `stateLock` for reads off the queue; written only on `queue`.
    private var loaded: Loaded?
    private var loading = false
    private var memoryPressure: DispatchSourceMemoryPressure?

    /// `directory`: the installed `cleanup-v3` folder (`CleanupTaggerModel.installed(in:)`).
    init(directory: URL, unloadsUnderMemoryPressure: Bool = true) {
        self.directory = directory
        self.injectedScorer = nil
        if unloadsUnderMemoryPressure {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
            source.setEventHandler { [weak self] in self?.unload() }
            source.resume()
            memoryPressure = source
        }
    }

    /// Deterministic test initializer that exercises multi-line splitting, atomization,
    /// Span-CRF decoding, permanent safety, and post-processing without Core ML weights on disk.
    init(scorer: @escaping LineScorer) {
        self.directory = nil
        self.injectedScorer = scorer
    }

    deinit {
        memoryPressure?.cancel()
    }

    var isInstalled: Bool {
        if injectedScorer != nil { return true }
        return directory.flatMap { CleanupTaggerModel.installed(in: $0) } != nil
    }

    var isLoaded: Bool {
        if injectedScorer != nil { return true }
        stateLock.lock()
        defer { stateLock.unlock() }
        return loaded != nil
    }

    var isLoading: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return loading
    }

    /// Loads and warms the model on its queue when it's installed and not loaded yet.
    /// `completion` (on that queue) says whether this call's load succeeded; it isn't called
    /// when no load starts (already loaded, already loading, or not installed).
    @discardableResult
    func prepare(completion: (@Sendable (Bool) -> Void)? = nil) -> Bool {
        guard injectedScorer == nil, isInstalled else { return false }
        stateLock.lock()
        let start = loaded == nil && !loading
        if start { loading = true }
        stateLock.unlock()
        guard start else { return false }
        queue.async {
            let ok = (try? self.loadedOnQueue()) != nil
            self.stateLock.lock()
            self.loading = false
            self.stateLock.unlock()
            completion?(ok)
        }
        return true
    }

    func unload() {
        queue.async {
            self.stateLock.lock()
            self.loaded = nil
            self.stateLock.unlock()
        }
    }

    /// The cleaned text, or nil when the model isn't loaded yet (it starts loading; this call
    /// never waits for it), the budget runs out, or anything fails.
    func cleanIfLoaded(_ text: String, casual: Bool, protectedTerms: [String], within budget: TimeInterval) async -> String? {
        guard isLoaded else {
            prepare()
            return nil
        }
        return await clean(text, casual: casual, protectedTerms: protectedTerms, within: budget)
    }

    /// The cleaned text, or nil when the budget runs out or anything fails. The model's queue is
    /// never waited for past the budget: it may be loading, or busy with an earlier dictation.
    func clean(_ text: String, casual: Bool, protectedTerms: [String], within budget: TimeInterval) async -> String? {
        guard !Task.isCancelled, isInstalled else { return nil }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        let deadline = ContinuousClock.now.advanced(by: .seconds(budget))
        // Its own registry: a keyboard hiding doesn't cut off a few milliseconds of work.
        let race = await DictationCleanupDeadlineGate.race(deadline: .seconds(budget), registry: .init()) { [self] in
            try queue.sync {
                guard ContinuousClock.now < deadline, !Task.isCancelled else { throw EngineError.deadlineExpired }
                return try cleanOnQueue(text, casual: casual, protectedTerms: protectedTerms, deadline: deadline)
            }
        }
        guard case .value(.success(let cleaned)) = race else { return nil }
        return cleaned
    }

    /// Overlapping whole-word BPE window scoring with central-emission stitching (`v3/runtime.rs::score`).
    static func scoreWords(
        _ words: [String],
        tokenizer: BpeTokenizer,
        config: CleanupV3Config,
        asr: CleanupV3Asr,
        casual: Bool,
        deadline: ContinuousClock.Instant? = nil,
        runWindow: ([Int32]) throws -> [[Float]]
    ) throws -> [CleanupV3Logits] {
        guard !words.isEmpty else { return [] }
        let prefix: [Int32]
        if config.prefixTokens {
            prefix = [
                try tokenizer.prefixID("<asr:\(asr.name)>"),
                try tokenizer.prefixID(casual ? "<style:casual>" : "<style:prose>"),
            ]
        } else {
            prefix = []
        }
        let maxTokens = min(512, config.maxSeqLen)
        var logits = [CleanupV3Logits](repeating: CleanupV3Logits(), count: words.count)
        var margins = [Int](repeating: 0, count: words.count)

        for window in tokenizer.overlapping(words: words, maxTokens: maxTokens, prefix: prefix, overlap: 16) {
            if let deadline, ContinuousClock.now >= deadline {
                throw EngineError.deadlineExpired
            }
            let heads = try runWindow(window.inputIDs)
            if let deadline, ContinuousClock.now >= deadline {
                throw EngineError.deadlineExpired
            }
            let tokenLogits = try CleanupV3Logits.fromHeads(heads, count: window.inputIDs.count)
            let windowCount = window.firstTokenPositions.count
            for (local, at) in window.firstTokenPositions.enumerated() {
                let wordIndex = window.wordRange.lowerBound + local
                let margin = min(local, windowCount - 1 - local) + 1
                if margin > margins[wordIndex] {
                    logits[wordIndex] = tokenLogits[at]
                    margins[wordIndex] = margin
                }
            }
        }

        if margins.contains(0) {
            throw EngineError.missingAtomScores
        }
        return logits
    }

    // MARK: Queue-Isolated Pipeline

    private func cleanOnQueue(
        _ text: String,
        casual: Bool,
        protectedTerms: [String],
        deadline: ContinuousClock.Instant
    ) throws -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let hasWords = lines.contains { line in
            line.unicodeScalars.contains { !$0.properties.isWhitespace }
        }
        guard hasWords else { return text }

        let protected = CleanupV3ProtectedTerms(protectedTerms)
        let compounds = CleanupV3Post.CompoundVocabulary(terms: protectedTerms)

        var cleanedLines: [String] = []
        cleanedLines.reserveCapacity(lines.count)
        for line in lines {
            let atoms = CleanupV3Atoms(line)
            if atoms.items.isEmpty {
                cleanedLines.append(line)
                continue
            }
            let modelWords = atoms.modelWords()
            let (logits, config) = try scoreLineOnQueue(
                words: modelWords,
                casual: casual,
                deadline: deadline
            )
            let (rendered, _, _) = try CleanupV3Decoder.decode(
                atoms: atoms,
                logits: logits,
                config: config,
                asr: Self.asr,
                protectedTerms: protected
            )
            cleanedLines.append(compounds.join(rendered))
        }

        let joined = cleanedLines.joined(separator: "\n")
        return CleanupV3Post.finish(joined)
    }

    private func scoreLineOnQueue(
        words: [String],
        casual: Bool,
        deadline: ContinuousClock.Instant
    ) throws -> ([CleanupV3Logits], CleanupV3Config) {
        if let injectedScorer {
            return try injectedScorer(words, Self.asr, casual)
        }
        let state = try loadedOnQueue()
        let logits = try Self.scoreWords(
            words,
            tokenizer: state.tokenizer,
            config: state.config,
            asr: Self.asr,
            casual: casual,
            deadline: deadline
        ) { inputIDs in
            try Self.runCoreML(model: state.model, inputIDs: inputIDs)
        }
        return (logits, state.config)
    }

    private func loadedOnQueue() throws -> Loaded {
        stateLock.lock()
        let current = loaded
        stateLock.unlock()
        if let current { return current }
        guard let directory, let installed = CleanupTaggerModel.installed(in: directory) else {
            throw EngineError.notInstalled
        }

        let config = try CleanupV3Config.parse(try Data(contentsOf: installed.runtime))
        let tokenizer = try BpeTokenizer.fromJSON(try Data(contentsOf: installed.tokenizer))
        if config.prefixTokens {
            for token in CleanupV3Config.requiredPrefixTokens {
                _ = try tokenizer.prefixID(token)
            }
        }

        let configuration = MLModelConfiguration()
        // Weight-only INT8 ModernBERT/GeGLU gives only 44% fixture agreement on
        // GPU/ANE versus 100% on CPU_ONLY. This is a correctness lock, not a preference.
        configuration.computeUnits = .cpuOnly
        let model = try MLModel(contentsOf: installed.compiledModel, configuration: configuration)

        let warmWords = CleanupV3Atoms(Self.warmUpLine).modelWords()
        _ = try Self.scoreWords(
            warmWords,
            tokenizer: tokenizer,
            config: config,
            asr: Self.asr,
            casual: false
        ) { ids in
            try Self.runCoreML(model: model, inputIDs: ids)
        }

        let state = Loaded(model: model, tokenizer: tokenizer, config: config)
        stateLock.lock()
        loaded = state
        stateLock.unlock()
        return state
    }

    private static func runCoreML(model: MLModel, inputIDs: [Int32]) throws -> [[Float]] {
        let count = inputIDs.count
        guard count > 0 else { throw EngineError.emptyInput }

        let ids = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .int32)
        let mask = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .int32)
        ids.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, strides in
            let step = strides[1]
            for position in 0..<count {
                buffer[position * step] = inputIDs[position]
            }
        }
        mask.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, strides in
            let step = strides[1]
            for position in 0..<count {
                buffer[position * step] = 1
            }
        }

        let input = try MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: ids),
            "attention_mask": MLFeatureValue(multiArray: mask),
        ])
        let output = try model.prediction(from: input)

        return try zip(CleanupV3Config.outputs, CleanupV3Config.widths).map { name, width in
            try readHeadFlat(output, name: name, length: count, classes: width)
        }
    }

    private static func readHeadFlat(
        _ output: MLFeatureProvider,
        name: String,
        length: Int,
        classes: Int
    ) throws -> [Float] {
        guard let scores = output.featureValue(for: name)?.multiArrayValue,
              scores.shape.count == 3,
              scores.shape[0].intValue == 1,
              scores.shape[1].intValue == length,
              scores.shape[2].intValue == classes else {
            throw EngineError.badOutputShape(name)
        }
        let rowStride = scores.strides[1].intValue
        let classStride = scores.strides[2].intValue
        var flat = [Float](repeating: 0, count: length * classes)
        if scores.dataType == .float32 {
            scores.withUnsafeBufferPointer(ofType: Float.self) { buffer in
                for row in 0..<length {
                    let dstBase = row * classes
                    let srcBase = row * rowStride
                    for col in 0..<classes {
                        flat[dstBase + col] = buffer[srcBase + col * classStride]
                    }
                }
            }
        } else {
            for row in 0..<length {
                let dstBase = row * classes
                for col in 0..<classes {
                    flat[dstBase + col] = scores[[0, NSNumber(value: row), NSNumber(value: col)]].floatValue
                }
            }
        }
        return flat
    }
}
#endif
