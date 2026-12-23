#if canImport(CoreML) && !os(watchOS)
@preconcurrency import CoreML
import Foundation

/// A Core ML model Afterword gets as one pinned release zip: Fast Local's cleanup tagger, the
/// keyboard's Cohere Nano and its typing model (all anomalyco/hex releases; see
/// THIRD_PARTY_NOTICES.md). Each has a descriptor beside the code that loads it.
public struct PinnedModel: Sendable {
    /// Its name inside a sentence ("Cohere Nano", "the typing model").
    let name: String
    let downloadURL: URL
    let asset: String
    let bytes: Int64
    let sha256: String
    /// Its folder in the models root.
    let folderName: String
    /// The zip, what it unpacks to and the compiled copy are all on disk for a moment.
    public let freeSpaceNeeded: Int64
    let maximumEntries: Int
    let maximumUnpackedBytes: UInt64
    /// What the zip holds at its top level, and nothing else: the model's own folder, or its files.
    let archiveEntries: [String]
    /// Each Core ML package, and the name its compiled model loads under.
    let packages: [(name: String, compiledName: String)]
    let requiredFiles: [String]
    /// Whether a folder holds this release, complete.
    let isInstalled: @Sendable (URL) -> Bool
    /// Checks (or adds to) the unpacked files before anything compiles.
    let prepare: @Sendable (URL) throws -> Void

    public init(
        name: String,
        downloadURL: URL,
        asset: String,
        bytes: Int64,
        sha256: String,
        folderName: String,
        freeSpaceNeeded: Int64,
        maximumEntries: Int,
        maximumUnpackedBytes: UInt64,
        archiveEntries: [String],
        packages: [(name: String, compiledName: String)],
        requiredFiles: [String],
        isInstalled: @escaping @Sendable (URL) -> Bool,
        prepare: @escaping @Sendable (URL) throws -> Void = { _ in }
    ) {
        self.name = name
        self.downloadURL = downloadURL
        self.asset = asset
        self.bytes = bytes
        self.sha256 = sha256
        self.folderName = folderName
        self.freeSpaceNeeded = freeSpaceNeeded
        self.maximumEntries = maximumEntries
        self.maximumUnpackedBytes = maximumUnpackedBytes
        self.archiveEntries = archiveEntries
        self.packages = packages
        self.requiredFiles = requiredFiles
        self.isInstalled = isInstalled
        self.prepare = prepare
    }

    public func directory(in root: URL) -> URL { root.appendingPathComponent(folderName, isDirectory: true) }

    /// The download so far: a stopped one goes on from there.
    public func partialURL(in root: URL) -> URL { root.appendingPathComponent("\(asset).partial", isDirectory: false) }

    fileprivate func stagingURL(in root: URL) -> URL { root.appendingPathComponent(".\(folderName).unpacking", isDirectory: true) }
}

/// Downloads a `PinnedModel` to a `.partial` (resumed from where it stopped), checks its exact size
/// and SHA-256 before anything in it is read (a wrong file is deleted), unpacks it with
/// `ModelZipArchive` into a hidden folder and compiles its packages there. That folder then moves
/// into place in one step and its `.complete` marker (the SHA-256) is written last, so nothing ever
/// loads half a model. Everything is left out of backups.
public enum PinnedModelInstaller {
    public struct InstallError: Error, LocalizedError {
        public enum Reason: Equatable, Sendable {
            case badStatus(Int)
            case sizeMismatch(got: Int64, expected: Int64)
            case checksumMismatch
            case invalidBundle
            case compileFailed(String)
            case notEnoughSpace(needed: Int64)
            /// The keyboard could never load it.
            case noAppGroup
        }

        public let model: String
        public let reason: Reason

        public init(model: String, reason: Reason) {
            self.model = model
            self.reason = reason
        }

        public var errorDescription: String? {
            switch reason {
            case .badStatus(let status): "Downloading \(model) failed with HTTP \(status)."
            case .sizeMismatch(let got, let expected): "Downloaded \(got) bytes of \(model), expected \(expected)."
            case .checksumMismatch: "The download of \(model) didn't match its checksum."
            case .invalidBundle: "The download of \(model) is missing files."
            case .compileFailed(let message): "Couldn't prepare \(model): \(message)"
            case .notEnoughSpace(let needed):
                "Free up \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) to download \(model)."
            case .noAppGroup: "The App Group isn't available, so the keyboard couldn't use \(model)."
            }
        }
    }

    /// The connection or the server failed, not the file: trying again may work.
    public static func isDownloadFailure(_ error: Error) -> Bool {
        if case .badStatus? = (error as? InstallError)?.reason { return true }
        return error is URLError
    }

    /// Returns the installed folder; one already installed is returned as it is. `progress` gets
    /// the share downloaded; `preparing` is told once the download is in and checked.
    @discardableResult
    public static func install(
        _ model: PinnedModel,
        root: URL,
        session: URLSession = .shared,
        progress: @escaping @Sendable (Double) -> Void = { _ in },
        preparing: @Sendable () -> Void = {}
    ) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        excludeFromBackup(root)
        let target = model.directory(in: root)
        if model.isInstalled(target) { return target }
        if let free = freeBytes(at: root), free < model.freeSpaceNeeded {
            throw InstallError(model: model.name, reason: .notEnoughSpace(needed: model.freeSpaceNeeded))
        }

        let partial = model.partialURL(in: root)
        if let size = fileSize(of: partial), size > model.bytes { try? fm.removeItem(at: partial) }
        try await download(model, to: partial, session: session, progress: progress)
        try Task.checkCancellation()
        do {
            try verify(partial, is: model)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        preparing()

        let staging = model.stagingURL(in: root)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        do {
            try ModelZipArchive.unpack(
                archive: partial, destination: staging, roots: model.archiveEntries,
                limits: ModelZipArchive.Limits(entries: model.maximumEntries, bytes: model.maximumUnpackedBytes)
            )
            let unpacked = model.archiveEntries == [model.folderName] ? model.directory(in: staging) : staging
            guard model.packages.allSatisfy({ isDirectory(unpacked.appendingPathComponent($0.name)) }),
                  model.requiredFiles.allSatisfy({ fm.fileExists(atPath: unpacked.appendingPathComponent($0).path) }) else {
                throw InstallError(model: model.name, reason: .invalidBundle)
            }
            try model.prepare(unpacked)
            // Each package compiles and its raw copy goes at once, to keep the peak on disk down.
            for package in model.packages {
                try Task.checkCancellation()
                try await compile(package, in: unpacked, model: model.name)
            }
            try Task.checkCancellation()

            // The marker goes first: a keyboard looking meanwhile finds nothing to load.
            try? fm.removeItem(at: target.appendingPathComponent(completeMarker))
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.moveItem(at: unpacked, to: target)
            excludeFromBackup(target)
            try Data(model.sha256.utf8).write(to: target.appendingPathComponent(completeMarker), options: .atomic)
            try? fm.removeItem(at: partial)
            return target
        } catch {
            // A zip that verified but won't unpack or compile is no use kept; one a cancel
            // interrupted is still good.
            if !(error is CancellationError) { try? fm.removeItem(at: partial) }
            throw error
        }
    }

    /// Deletes the model and anything a stopped install left; returns the bytes that freed.
    @discardableResult
    public static func remove(_ model: PinnedModel, root: URL) -> Int64 {
        let fm = FileManager.default
        let target = model.directory(in: root)
        let leftovers = [target, model.stagingURL(in: root), model.partialURL(in: root)]
        let freed = leftovers.reduce(0) { $0 + bytesOnDisk($1) }
        try? fm.removeItem(at: target.appendingPathComponent(completeMarker))
        for url in leftovers { try? fm.removeItem(at: url) }
        return freed
    }

    static let completeMarker = ".complete"

    private static func compile(_ package: (name: String, compiledName: String), in folder: URL, model: String) async throws {
        let source = folder.appendingPathComponent(package.name, isDirectory: true)
        let compiled: URL
        do {
            compiled = try await MLModel.compileModel(at: source)
        } catch {
            // A cancel that interrupted the compile is a cancel: the verified zip stays.
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw InstallError(model: model, reason: .compileFailed(error.localizedDescription))
        }
        try FileManager.default.moveItem(at: compiled, to: folder.appendingPathComponent(package.compiledName, isDirectory: true))
        try FileManager.default.removeItem(at: source)
    }

    /// The zip must be the release's, byte for byte, before anything in it is read.
    private static func verify(_ archive: URL, is model: PinnedModel) throws {
        let got = fileSize(of: archive) ?? 0
        guard got == model.bytes else {
            throw InstallError(model: model.name, reason: .sizeMismatch(got: got, expected: model.bytes))
        }
        guard try AudioDigest.sha256Hex(fileURL: archive, chunkSize: 1 << 20) == model.sha256 else {
            throw InstallError(model: model.name, reason: .checksumMismatch)
        }
    }

    /// Downloads the zip to `partial`, from where an earlier try stopped.
    public static func download(
        _ model: PinnedModel,
        to partial: URL,
        session: URLSession = .shared,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        let offset = fileSize(of: partial) ?? 0
        guard offset < model.bytes else { return }
        var request = URLRequest(url: model.downloadURL)
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        try await ArchiveWriter(model: model, url: partial, offset: offset, progress: progress).run(request, session: session)
    }

    // MARK: - Files

    private static func fileSize(of url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    /// What a file or folder takes on disk.
    public static func bytesOnDisk(_ url: URL) -> Int64 {
        guard isDirectory(url) else { return fileSize(of: url) ?? 0 }
        var total: Int64 = 0
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey]
        let items = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys))
        while let item = items?.nextObject() as? URL {
            guard let values = try? item.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }

    /// Free space for important downloads on the volume holding `url`, nil if unknown.
    public static func freeBytes(at url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    private static func excludeFromBackup(_ url: URL) {
        var folder = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }
}

/// Writes a download to its `.partial` as it arrives, never past the release's size, and says how
/// far it is.
private final class ArchiveWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let model: PinnedModel
    private let url: URL
    private let offset: Int64
    private let progress: @Sendable (Double) -> Void
    private var handle: FileHandle?
    private var written: Int64 = 0
    private var reported = 0.0
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?
    /// Set by `didCompleteWithError`, which can come before `run` stores its continuation (a
    /// cancel landing first): `run` then finishes with it at once instead of waiting forever.
    private var completion: Result<Void, Error>?

    init(model: PinnedModel, url: URL, offset: Int64, progress: @escaping @Sendable (Double) -> Void) {
        self.model = model
        self.url = url
        self.offset = offset
        self.progress = progress
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
    }

    func run(_ request: URLRequest, session: URLSession) async throws {
        let task = session.dataTask(with: request)
        task.delegate = self
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let finished: Result<Void, Error>? = lock.withLock {
                    if let completion { return completion }
                    self.continuation = continuation
                    return nil
                }
                if let finished {
                    continuation.resume(with: finished)
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        // A file URL (the typing model's Simulator override) has no status: it's the whole file.
        let status = (response as? HTTPURLResponse)?.statusCode ?? (response.url?.isFileURL == true ? 200 : 0)
        let opened: Bool = lock.withLock {
            guard status == 200 || status == 206, let handle = try? FileHandle(forWritingTo: url) else {
                failure = PinnedModelInstaller.InstallError(model: model.name, reason: .badStatus(status))
                return false
            }
            // 200 is the whole file again: start over.
            written = status == 206 ? offset : 0
            try? handle.truncate(atOffset: UInt64(written))
            _ = try? handle.seekToEnd()
            self.handle = handle
            return true
        }
        completionHandler(opened ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let share: Double? = lock.withLock {
            guard let handle else { return nil }
            do {
                let total = written + Int64(data.count)
                guard total <= model.bytes else {
                    throw PinnedModelInstaller.InstallError(model: model.name, reason: .sizeMismatch(got: total, expected: model.bytes))
                }
                try handle.write(contentsOf: data)
                written = total
            } catch {
                failure = error
                dataTask.cancel()
                return nil
            }
            let share = Double(written) / Double(max(1, model.bytes))
            guard share - reported >= 0.005 || written == model.bytes else { return nil }
            reported = share
            return share
        }
        if let share { progress(share) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, result) = lock.withLock {
            try? handle?.close()
            handle = nil
            let result: Result<Void, Error> = (failure ?? error).map { .failure($0) } ?? .success(())
            completion = result
            defer { self.continuation = nil }
            return (self.continuation, result)
        }
        continuation?.resume(with: result)
    }
}
#endif
