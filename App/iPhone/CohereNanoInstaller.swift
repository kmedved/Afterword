#if os(iOS)
import AfterwordKeyboardKit
@preconcurrency import CoreML
import CryptoKit
import Foundation

/// Gets Cohere Transcribe 2.0 Nano onto the iPhone, in the app only (adapted from anomalyco/hex's
/// `CohereNanoInstaller`, MIT). The pinned zip downloads to a `.partial` in the App Group's
/// `models` folder (resumed from where it stopped), must match the release's exact size and
/// SHA-256 before anything in it is read (a wrong file is deleted), unpacks with
/// `ModelZipArchive` into a hidden staging folder, and both `.mlpackage`s compile to `.mlmodelc`
/// there. The staging folder then moves into place in one step and the `.complete` marker is
/// written last, so the keyboard never loads half a model. Everything is excluded from backup.
enum CohereNanoInstaller {
    enum InstallError: Error, Equatable, LocalizedError {
        case noAppGroup
        case badStatus(Int)
        case sizeMismatch(got: Int64, expected: Int64)
        case checksumMismatch
        case invalidBundle
        case compileFailed(String)
        case notEnoughSpace(needed: Int64)

        var errorDescription: String? {
            switch self {
            case .noAppGroup: "The App Group isn't available, so the keyboard couldn't use Cohere Nano."
            case .badStatus(let status): "Cohere Nano's download failed with HTTP \(status)."
            case .sizeMismatch(let got, let expected): "Downloaded \(got) bytes of Cohere Nano, expected \(expected)."
            case .checksumMismatch: "Cohere Nano's download didn't match its checksum."
            case .invalidBundle: "Cohere Nano's download is missing files."
            case .compileFailed(let message): "Couldn't prepare Cohere Nano: \(message)"
            case .notEnoughSpace(let needed):
                "Free up \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) to download Cohere Nano."
            }
        }
    }

    /// The release holds two model packages and a handful of files.
    static let archiveLimits = ModelZipArchive.Limits(entries: 64, bytes: 600 << 20)
    /// The zip, what it unpacks to and the compiled copies are all on disk for a moment
    /// (about 1.33 GB, upstream); the installed model takes about 440 MB.
    static let freeSpaceNeeded: Int64 = 1_500_000_000

    static func partialURL(for release: CohereNanoModelStore.Release, in root: URL) -> URL {
        root.appendingPathComponent("\(release.asset).partial", isDirectory: false)
    }

    private static func stagingURL(in root: URL) -> URL {
        root.appendingPathComponent(".\(CohereNanoModelStore.folderName).unpacking", isDirectory: true)
    }

    /// Downloads, verifies, unpacks, compiles and marks complete; returns the installed folder.
    /// One already installed for `release` is returned as it is. `progress` gets the share
    /// downloaded; `preparing` is told once the download is in and checked.
    @discardableResult
    static func install(
        release: CohereNanoModelStore.Release = CohereNanoModelStore.release,
        root: URL? = CohereNanoModelStore.modelsRoot,
        session: URLSession = .shared,
        progress: @escaping @Sendable (Double) -> Void = { _ in },
        preparing: @Sendable () -> Void = {}
    ) async throws -> URL {
        guard let root else { throw InstallError.noAppGroup }
        let fm = FileManager.default
        try CohereNanoModelStore.prepareRoot(root)
        let target = root.appendingPathComponent(CohereNanoModelStore.folderName, isDirectory: true)
        if CohereNanoModelStore.installed(in: target, release: release) != nil { return target }
        if let free = freeBytes(at: root), free < freeSpaceNeeded {
            throw InstallError.notEnoughSpace(needed: freeSpaceNeeded)
        }

        let partial = partialURL(for: release, in: root)
        if let size = fileSize(of: partial), size > release.bytes {
            try? fm.removeItem(at: partial)
        }
        try await fetchArchive(release: release, to: partial, session: session, progress: progress)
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
        do {
            try ModelZipArchive.unpack(
                archive: partial, destination: staging, roots: CohereNanoModelStore.archiveEntries, limits: archiveLimits
            )
            let encoderPackage = staging.appendingPathComponent(CohereNanoModelStore.encoderPackageName, isDirectory: true)
            let decoderPackage = staging.appendingPathComponent(CohereNanoModelStore.decoderPackageName, isDirectory: true)
            guard isDirectory(encoderPackage), isDirectory(decoderPackage),
                  CohereNanoModelStore.requiredFiles.allSatisfy({ fm.fileExists(atPath: staging.appendingPathComponent($0).path) }) else {
                throw InstallError.invalidBundle
            }
            try Task.checkCancellation()

            // Each package compiles and its raw copy goes at once, to keep the peak on disk down.
            try await compileAndReplace(
                package: encoderPackage,
                destination: staging.appendingPathComponent(release.compiledEncoderName, isDirectory: true)
            )
            try Task.checkCancellation()
            try await compileAndReplace(
                package: decoderPackage,
                destination: staging.appendingPathComponent(release.compiledDecoderName, isDirectory: true)
            )
            try Task.checkCancellation()

            if fm.fileExists(atPath: target.path) {
                try? fm.removeItem(at: target.appendingPathComponent(CohereNanoModelStore.completeMarker))
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: staging, to: target)
            CohereNanoModelStore.excludeFromBackup(target)
            try Data(release.sha256.utf8).write(
                to: target.appendingPathComponent(CohereNanoModelStore.completeMarker), options: .atomic
            )
            try? fm.removeItem(at: partial)
            return target
        } catch {
            try? fm.removeItem(at: staging)
            // A zip that verified but wouldn't unpack or compile is no use kept; one a cancel
            // interrupted is still good.
            if !(error is CancellationError) { try? fm.removeItem(at: partial) }
            throw error
        }
    }

    private static func compileAndReplace(package: URL, destination: URL) async throws {
        let compiled: URL
        do {
            compiled = try await MLModel.compileModel(at: package)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            throw InstallError.compileFailed(error.localizedDescription)
        }
        let fm = FileManager.default
        do {
            try fm.moveItem(at: compiled, to: destination)
        } catch {
            try? fm.removeItem(at: compiled)
            throw error
        }
        try fm.removeItem(at: package)
    }

    /// The zip must be the release's, byte for byte, before anything in it is read.
    static func verify(_ archive: URL, release: CohereNanoModelStore.Release) throws {
        let got = fileSize(of: archive) ?? 0
        guard got == release.bytes else { throw InstallError.sizeMismatch(got: got, expected: release.bytes) }
        guard try sha256(of: archive) == release.sha256 else { throw InstallError.checksumMismatch }
    }

    /// Downloads the release's zip to `partial`, from where an earlier try stopped.
    static func fetchArchive(
        release: CohereNanoModelStore.Release = CohereNanoModelStore.release,
        to partial: URL,
        session: URLSession = .shared,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        let offset = fileSize(of: partial) ?? 0
        guard offset < release.bytes else { return }
        var request = URLRequest(url: release.downloadURL)
        if offset > 0 {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }
        let writer = CohereNanoArchiveWriter(url: partial, offset: offset, expected: release.bytes, progress: progress)
        try await writer.run(request, session: session)
    }

    // MARK: - Files

    static func fileSize(of url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    /// The SHA-256 of `url` as lowercase hex, read in 1 MB pieces.
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Free space for important downloads on the volume holding `url`, nil if unknown.
    static func freeBytes(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }
}

/// Writes the download to its `.partial` as it arrives, never past the release's size, and says
/// how far it is.
private final class CohereNanoArchiveWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private let offset: Int64
    private let expected: Int64
    private let progress: @Sendable (Double) -> Void
    private var handle: FileHandle?
    private var written: Int64 = 0
    private var reported = 0.0
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?
    /// Set by `didCompleteWithError`, which can come before `run` stores its continuation (a
    /// cancel landing first): `run` then finishes with it at once instead of waiting forever.
    private var completion: Result<Void, Error>?

    init(url: URL, offset: Int64, expected: Int64, progress: @escaping @Sendable (Double) -> Void) {
        self.url = url
        self.offset = offset
        self.expected = expected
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
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let opened: Bool = lock.withLock {
            guard status == 200 || status == 206, let handle = try? FileHandle(forWritingTo: url) else {
                failure = CohereNanoInstaller.InstallError.badStatus(status)
                return false
            }
            // 200 is the whole file again: start over.
            let start = status == 206 ? offset : 0
            try? handle.truncate(atOffset: UInt64(start))
            _ = try? handle.seekToEnd()
            written = start
            self.handle = handle
            return true
        }
        completionHandler(opened ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let share: Double? = lock.withLock {
            guard let handle else { return nil }
            guard written + Int64(data.count) <= expected else {
                failure = CohereNanoInstaller.InstallError.sizeMismatch(got: written + Int64(data.count), expected: expected)
                dataTask.cancel()
                return nil
            }
            do {
                try handle.write(contentsOf: data)
            } catch {
                failure = error
                dataTask.cancel()
                return nil
            }
            written += Int64(data.count)
            let share = expected > 0 ? Double(written) / Double(expected) : 0
            guard share - reported >= 0.005 || written == expected else { return nil }
            reported = share
            return share
        }
        if let share { progress(share) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let (continuation, result): (CheckedContinuation<Void, Error>?, Error?) = lock.withLock {
            try? handle?.close()
            handle = nil
            let continuation = self.continuation
            self.continuation = nil
            let result = failure ?? error
            completion = result.map { .failure($0) } ?? .success(())
            return (continuation, result)
        }
        if let result {
            continuation?.resume(throwing: result)
        } else {
            continuation?.resume()
        }
    }
}
#endif
