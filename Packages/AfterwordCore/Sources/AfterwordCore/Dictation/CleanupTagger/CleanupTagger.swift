#if canImport(CoreML) && !os(watchOS)
@preconcurrency import CoreML
import CryptoKit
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

/// The pinned cleanup model: one Hex release asset, checked against its exact size and SHA-256
/// before anything in it is read, unpacked with `CleanupV3Archive`, and compiled once. The
/// `.complete` marker (holding the SHA-256) is written last, so nothing loads half a model.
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
    static let packageName = "CleanupTaggerV3.mlpackage"
    static let completeMarker = ".complete"
    /// Three files and the package's folders.
    static let archiveLimits = CleanupV3Archive.Limits(entries: 32, bytes: 64 << 20)
    /// The zip, its unpacked copy and the compiled model are on disk together for a moment.
    static let freeSpaceNeeded: Int64 = 200_000_000

    public enum InstallError: Error, Equatable, LocalizedError {
        case badStatus(Int)
        case sizeMismatch(got: Int64, expected: Int64)
        case checksumMismatch
        case invalidBundle
        case compileFailed(String)
        case notEnoughSpace(needed: Int64)

        public var errorDescription: String? {
            switch self {
            case .badStatus(let status): "The cleanup model's download failed with HTTP \(status)."
            case .sizeMismatch(let got, let expected): "Downloaded \(got) bytes of the cleanup model, expected \(expected)."
            case .checksumMismatch: "The cleanup model's download didn't match its checksum."
            case .invalidBundle: "The cleanup model's download is missing files."
            case .compileFailed(let message): "Couldn't prepare the cleanup model: \(message)"
            case .notEnoughSpace(let needed):
                "Free up \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) to download the cleanup model."
            }
        }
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
        let fm = FileManager.default
        guard let marker = try? String(contentsOf: directory.appendingPathComponent(completeMarker), encoding: .utf8),
              marker.trimmingCharacters(in: .whitespacesAndNewlines) == release.sha256 else {
            return nil
        }
        let compiled = directory.appendingPathComponent(release.compiledModelName, isDirectory: true)
        let runtime = directory.appendingPathComponent(runtimeName)
        let tokenizer = directory.appendingPathComponent(tokenizerName)
        guard isDirectory(compiled, fm), isRegularFile(runtime, fm), isRegularFile(tokenizer, fm) else {
            return nil
        }
        return Installed(directory: directory, compiledModel: compiled, runtime: runtime, tokenizer: tokenizer)
    }

    public static func isInstalled(root: URL?) -> Bool {
        root.map { installed(in: directory(in: $0)) != nil } ?? false
    }

    /// Removes the installed model and anything a stopped install left.
    public static func remove(root: URL) {
        let fm = FileManager.default
        let target = directory(in: root)
        try? fm.removeItem(at: target.appendingPathComponent(completeMarker))
        try? fm.removeItem(at: target)
        try? fm.removeItem(at: stagingURL(in: root))
        try? fm.removeItem(at: partialURL(for: release, in: root))
    }

    /// Downloads, verifies, unpacks, compiles and marks complete; returns the installed folder.
    /// One already installed is returned as it is. `progress` gets the share downloaded;
    /// `preparing` is told once the download is in and checked.
    @discardableResult
    public static func install(
        root: URL,
        release: Release = release,
        session: URLSession = .shared,
        progress: @escaping @Sendable (Double) -> Void = { _ in },
        preparing: @Sendable () -> Void = {}
    ) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        excludeFromBackup(root)
        let target = directory(in: root)
        if installed(in: target, release: release) != nil { return target }
        if let free = freeBytes(at: root), free < freeSpaceNeeded {
            throw InstallError.notEnoughSpace(needed: freeSpaceNeeded)
        }

        let partial = partialURL(for: release, in: root)
        try? fm.removeItem(at: partial)
        try await download(release: release, to: partial, session: session, progress: progress)
        try Task.checkCancellation()
        do {
            try verify(partial, release: release)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        preparing()

        let staging = stagingURL(in: root)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        do {
            try CleanupV3Archive.unpack(archive: partial, destination: staging, root: folderName, limits: archiveLimits)
            let unpacked = staging.appendingPathComponent(folderName, isDirectory: true)
            let package = unpacked.appendingPathComponent(packageName, isDirectory: true)
            guard isDirectory(package, fm),
                  isRegularFile(unpacked.appendingPathComponent(runtimeName), fm),
                  isRegularFile(unpacked.appendingPathComponent(tokenizerName), fm) else {
                throw InstallError.invalidBundle
            }
            _ = try CleanupV3Config.parse(try Data(contentsOf: unpacked.appendingPathComponent(runtimeName)))
            try Task.checkCancellation()

            let compiled: URL
            do {
                compiled = try await MLModel.compileModel(at: package)
            } catch {
                throw InstallError.compileFailed(error.localizedDescription)
            }
            let destination = unpacked.appendingPathComponent(release.compiledModelName, isDirectory: true)
            try? fm.removeItem(at: destination)
            try fm.moveItem(at: compiled, to: destination)
            try fm.removeItem(at: package)
            try Task.checkCancellation()

            if fm.fileExists(atPath: target.path) {
                try? fm.removeItem(at: target.appendingPathComponent(completeMarker))
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: unpacked, to: target)
            excludeFromBackup(target)
            try Data(release.sha256.utf8).write(to: target.appendingPathComponent(completeMarker), options: .atomic)
            try? fm.removeItem(at: partial)
            return target
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
    }

    static func partialURL(for release: Release, in root: URL) -> URL {
        root.appendingPathComponent("\(release.asset).partial", isDirectory: false)
    }

    static func stagingURL(in root: URL) -> URL {
        root.appendingPathComponent(".\(folderName).unpacking", isDirectory: true)
    }

    static func verify(_ archive: URL, release: Release) throws {
        let size = (try? FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? NSNumber)?.int64Value ?? -1
        guard size == release.bytes else { throw InstallError.sizeMismatch(got: size, expected: release.bytes) }
        guard try sha256(of: archive) == release.sha256 else { throw InstallError.checksumMismatch }
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func download(
        release: Release,
        to destination: URL,
        session: URLSession,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let reporter = DownloadProgressReporter(expected: release.bytes, progress: progress)
        let (temporary, response) = try await session.download(from: release.downloadURL, delegate: reporter)
        reporter.finish()
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: temporary)
            throw InstallError.badStatus(http.statusCode)
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
        progress(1)
    }

    private static func freeBytes(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    private static func excludeFromBackup(_ url: URL) {
        var folder = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    private static func isDirectory(_ url: URL, _ fm: FileManager) -> Bool {
        var isFolder: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    private static func isRegularFile(_ url: URL, _ fm: FileManager) -> Bool {
        var isFolder: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isFolder) && !isFolder.boolValue
    }
}

/// Polls the download task's received bytes (the async `download` API doesn't call
/// `didWriteData`), at most every 100 ms.
private final class DownloadProgressReporter: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let expected: Int64
    private let progress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var poller: Task<Void, Never>?

    init(expected: Int64, progress: @escaping @Sendable (Double) -> Void) {
        self.expected = max(1, expected)
        self.progress = progress
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let expected = expected
        let progress = progress
        let poll = Task.detached {
            while !Task.isCancelled {
                progress(min(1, Double(task.countOfBytesReceived) / Double(expected)))
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        lock.lock()
        poller = poll
        lock.unlock()
    }

    func finish() {
        lock.lock()
        poller?.cancel()
        poller = nil
        lock.unlock()
    }
}
#endif
