#if canImport(CoreML) && !os(watchOS)
import Foundation

/// Fast Local cleanup: Hex's `CleanupTaggerV3.1` (MIT runtime from anomalyco/hex; model weights
/// fine-tuned by Hex from Apache-2.0 `jhu-clsp/ettin-encoder-32m`; see THIRD_PARTY_NOTICES.md).
///
/// A 32M-parameter encoder labels each word of a formatted transcript keep, delete (filler,
/// stutter, restart, retracted words before a correction cue), re-punctuate or re-case, and
/// formats tagged numbers, times, emails and code spans. It never writes words it didn't hear.
/// About 3 ms per dictation on an M5 Max CPU; about 33 MB of memory while loaded.
///
/// One instance per process owns the loaded model. `cleanIfLoaded` never waits for a cold load:
/// the first call starts loading and the dictation keeps its formatter's text.
public final class CleanupTagger: @unchecked Sendable {
    /// How the transcript the tagger reads was written. Afterword runs it after
    /// `DictationFormatter`, whose output is always cased and punctuated (`punctuated`).
    public enum Policy: String, CaseIterable, Sendable {
        /// Cased, punctuated text: Hex's `qwen3` policy (Cohere, Whisper, formatted text).
        case punctuated
        /// Parakeet's raw output.
        case parakeet
        /// Apple Speech's raw output.
        case apple

        var asr: CleanupV3Asr {
            switch self {
            case .punctuated: .qwen3
            case .parakeet: .parakeet
            case .apple: .apple
            }
        }
    }

    private let engine: CleanupV3Engine?

    /// `modelRoot`: the folder holding `cleanup-v3` (`CleanupTaggerModel.install(root:)`); nil
    /// (no App Group, say) makes a tagger that is never installed.
    public init(modelRoot: URL?, unloadsUnderMemoryPressure: Bool = true) {
        engine = modelRoot.map {
            CleanupV3Engine(
                directory: CleanupTaggerModel.directory(in: $0),
                unloadsUnderMemoryPressure: unloadsUnderMemoryPressure
            )
        }
    }

    /// Tests: a deterministic scorer instead of Core ML.
    init(engine: CleanupV3Engine) {
        self.engine = engine
    }

    public var isInstalled: Bool { engine?.isInstalled ?? false }
    public var isLoaded: Bool { engine?.isLoaded ?? false }
    public var isLoading: Bool { engine?.isLoading ?? false }

    /// Starts loading the installed model off the caller's thread; a no-op when it's loaded,
    /// loading, or not installed. Returns whether a load started; `completion` then says whether
    /// it succeeded (the keyboard's crash-loop guard brackets the load with it).
    @discardableResult
    public func prepare(completion: (@Sendable (Bool) -> Void)? = nil) -> Bool {
        engine?.prepare(completion: completion) ?? false
    }

    /// Lets the model go (memory pressure also does this on its own).
    public func unload() { engine?.unload() }

    /// Loads the model now, waiting at most `timeout` (benchmarks and tests).
    @discardableResult
    public func warm(timeout: TimeInterval = 30) async -> Bool {
        guard let engine else { return false }
        engine.prepare()
        let start = Date()
        // `prepare` marks the load in flight before it returns, so this waits for that load.
        while !engine.isLoaded, engine.isLoading, Date().timeIntervalSince(start) < timeout {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return engine.isLoaded
    }

    /// The cleaned text, or nil (keep the formatter's) when the model isn't loaded yet, which
    /// starts it loading, or the budget runs out, or anything fails.
    public func cleanIfLoaded(
        _ text: String,
        casual: Bool,
        protectedTerms: [String],
        policy: Policy = .punctuated,
        budget: TimeInterval? = nil
    ) async -> String? {
        await engine?.cleanIfLoaded(
            text, asr: policy.asr, casual: casual, protectedTerms: protectedTerms, within: budget
        )
    }

    /// As `cleanIfLoaded`, but a cold model loads inside the budget (benchmarks).
    public func clean(
        _ text: String,
        casual: Bool,
        protectedTerms: [String],
        policy: Policy = .punctuated,
        budget: TimeInterval? = nil
    ) async -> String? {
        await engine?.clean(
            text, asr: policy.asr, casual: casual, protectedTerms: protectedTerms, within: budget
        )
    }
}

/// `DictationCleanupTier.localTagger`'s stage. It fails (so the pipeline keeps the formatter's
/// text) while the model is still loading, for Select-to-Rewrite, and for secure or verbatim
/// targets, and its output still goes through `DictationCleanupGuard`.
public struct CleanupTaggerStage: DictationCleanupStage, Sendable {
    public enum Failure: Error, Equatable, LocalizedError {
        case notReady
        case notApplicable

        public var errorDescription: String? {
            switch self {
            case .notReady: "The Fast Local cleanup model isn't loaded yet."
            case .notApplicable: "Fast Local cleanup doesn't rewrite selections or secure text."
            }
        }
    }

    /// Generous next to the tagger's few milliseconds, so it only trips when something is wrong.
    public static let deadline: Duration = .milliseconds(250)

    public var displayName: String { "Fast Local" }

    private let tagger: CleanupTagger

    public init(tagger: CleanupTagger) {
        self.tagger = tagger
    }

    public func cleanup(_ request: DictationCleanupRequest) async throws -> String {
        guard !request.isSecureTarget, request.selectedText == nil, request.style != .verbatim else {
            throw Failure.notApplicable
        }
        guard let cleaned = await tagger.cleanIfLoaded(
            request.text,
            casual: request.style == .casual,
            protectedTerms: request.vocabulary.recognitionHints,
            budget: 0.2
        ) else {
            throw Failure.notReady
        }
        return cleaned
    }
}

/// The pinned cleanup model: one Hex release asset, installed by `PinnedModelInstaller`.
public enum CleanupTaggerModel {
    public struct Release: Equatable, Sendable {
        public let tag: String
        public let asset: String
        public let bytes: Int64
        public let sha256: String

        public var downloadURL: URL {
            URL(string: "https://github.com/anomalyco/hex/releases/download/\(tag)/\(asset)")!
        }

        var compiledModelName: String { "CleanupTaggerV3.\(sha256.prefix(16)).mlmodelc" }
    }

    /// `HexCleanupTagger-3-macos.zip` serves macOS and iOS (Core ML).
    public static let release = Release(
        tag: "model-cleanup-tagger-3",
        asset: "HexCleanupTagger-3-macos.zip",
        bytes: 30_444_561,
        sha256: "7fe0c6d2d0330ad0ed7ceaf82c518cef4c04b12b28dfd12490a7dca9cdc1f603"
    )

    public static let folderName = "cleanup-v3"
    static let runtimeName = "runtime.json"
    static let tokenizerName = "tokenizer.json"

    static func model(_ release: Release = release) -> PinnedModel {
        PinnedModel(
            name: "the cleanup model",
            downloadURL: release.downloadURL,
            asset: release.asset,
            bytes: release.bytes,
            sha256: release.sha256,
            folderName: folderName,
            freeSpaceNeeded: 200_000_000,
            maximumEntries: 32,
            maximumUnpackedBytes: 64 << 20,
            archiveEntries: [folderName],
            packages: [("CleanupTaggerV3.mlpackage", release.compiledModelName)],
            requiredFiles: [runtimeName, tokenizerName],
            isInstalled: { installed(in: $0, release: release) != nil },
            prepare: { _ = try CleanupV3Config.parse(try Data(contentsOf: $0.appendingPathComponent(runtimeName))) }
        )
    }

    public struct Installed: Equatable, Sendable {
        public let directory: URL
        public let compiledModel: URL
        public let runtime: URL
        public let tokenizer: URL
    }

    /// `root/cleanup-v3`.
    public static func directory(in root: URL) -> URL {
        root.appendingPathComponent(folderName, isDirectory: true)
    }

    /// The model in `directory` when its `.complete` marker names `release` and the compiled
    /// model, runtime and tokenizer are all there.
    public static func installed(in directory: URL, release: Release = release) -> Installed? {
        guard let marker = try? String(contentsOf: directory.appendingPathComponent(PinnedModelInstaller.completeMarker), encoding: .utf8),
              marker.trimmingCharacters(in: .whitespacesAndNewlines) == release.sha256 else {
            return nil
        }
        let compiled = directory.appendingPathComponent(release.compiledModelName, isDirectory: true)
        let runtime = directory.appendingPathComponent(runtimeName)
        let tokenizer = directory.appendingPathComponent(tokenizerName)
        guard [compiled, runtime, tokenizer].allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { return nil }
        return Installed(directory: directory, compiledModel: compiled, runtime: runtime, tokenizer: tokenizer)
    }

    public static func isInstalled(root: URL?) -> Bool {
        root.map { installed(in: directory(in: $0)) != nil } ?? false
    }

    public static func remove(root: URL) {
        PinnedModelInstaller.remove(model(), root: root)
    }

    @discardableResult
    public static func install(
        root: URL,
        release: Release = release,
        session: URLSession = .shared,
        progress: @escaping @Sendable (Double) -> Void = { _ in },
        preparing: @Sendable () -> Void = {}
    ) async throws -> URL {
        try await PinnedModelInstaller.install(model(release), root: root, session: session, progress: progress, preparing: preparing)
    }
}
#endif
