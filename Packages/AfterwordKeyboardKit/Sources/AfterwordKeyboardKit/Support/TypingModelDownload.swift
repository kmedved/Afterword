import AfterwordCore
import CoreML
import CryptoKit
import Foundation
import Network
import Observation
import SwiftUI

// Smart context autocorrect's neural typing model (HexTypingLM-38M), got onto the iPhone by the
// Afterword app. Adapted from Hex's `TypingLMDownload` (MIT, anomalyco/hex; see
// THIRD_PARTY_NOTICES.md). This file is compiled into the keyboard extension too (it lives in
// the shared package), but only the app calls it, and every entry point is a no-op inside an
// app extension: the keyboard makes no network request and compiles nothing.

/// Downloads the pinned release zip to a `.partial` (resumed from where it stopped), checks its
/// exact size and SHA-256 before anything is unpacked (a wrong file is deleted), unpacks it
/// with `ModelZipArchive`, compiles the Core ML package here, writes the tokenizer as the table
/// the keyboard maps (`TypingLMTokenizer.compile`), and marks the folder complete last, so the
/// keyboard never loads half of one.
enum TypingLMInstaller {
    enum InstallError: Error, Equatable, LocalizedError {
        case badStatus(Int)
        case sizeMismatch(got: Int64, expected: Int64)
        case checksumMismatch
        case invalidBundle
        case compileFailed(String)

        var errorDescription: String? {
            switch self {
            case .badStatus(let status): "typing model download failed with HTTP \(status)"
            case .sizeMismatch(let got, let expected): "downloaded \(got) bytes for the typing model, expected \(expected)"
            case .checksumMismatch: "checksum mismatch for the typing model"
            case .invalidBundle: "the typing model bundle is invalid"
            case .compileFailed(let message): "could not compile the typing model: \(message)"
            }
        }
    }

    /// A model package is a handful of files; anything past these is not the release.
    static let archiveLimits = ModelZipArchive.Limits(entries: 128, bytes: 256 << 20)
    /// Free space a download needs: the zip (70 MB), what it unpacks to (79 MB) and the
    /// compiled copy (72 MB) are all there for a moment, 221 MB, with room to spare.
    static let freeSpaceNeeded: Int64 = 300_000_000

    static func partialURL(for release: TypingLMModelStore.Release, in root: URL) -> URL {
        root.appendingPathComponent("\(release.asset).partial", isDirectory: false)
    }

    private static func stagingURL(in root: URL) -> URL {
        root.appendingPathComponent(".\(TypingLMModelStore.folderName).unpacking", isDirectory: true)
    }

    /// Downloads (`fetch` writes the zip to the URL it is given), verifies, unpacks, compiles
    /// and marks complete. Returns the installed folder; one already there for `release` is
    /// returned as it is. `preparing` is told once the download is in and checked.
    @discardableResult
    static func install(
        release: TypingLMModelStore.Release = TypingLMModelStore.release,
        root: URL = TypingLMModelStore.modelsRoot,
        fetch: (URL) async throws -> Void,
        compile: (URL) async throws -> URL = { try await MLModel.compileModel(at: $0) },
        preparing: () -> Void = {}
    ) async throws -> URL {
        let fm = FileManager.default
        try TypingLMModelStore.prepareRoot(root)
        let target = root.appendingPathComponent(TypingLMModelStore.folderName, isDirectory: true)
        if TypingLMModelStore.installed(in: target, release: release, requiresMarker: true) != nil { return target }

        let partial = partialURL(for: release, in: root)
        if let size = fileSize(of: partial), size > release.bytes {
            try? fm.removeItem(at: partial)
        }
        try await fetch(partial)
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
                archive: partial, destination: staging, roots: TypingLMModelStore.archiveEntries, limits: archiveLimits
            )
            let package = staging.appendingPathComponent(TypingLMModelStore.packageName, isDirectory: true)
            var isFolder: ObjCBool = false
            guard fm.fileExists(atPath: package.path, isDirectory: &isFolder), isFolder.boolValue,
                  [TypingLMModelStore.tokenizerName, TypingLMModelStore.metadataName, TypingLMModelStore.licensesName]
                      .allSatisfy({ fm.fileExists(atPath: staging.appendingPathComponent($0).path) }) else {
                throw InstallError.invalidBundle
            }
            // The tokenizer as the keyboard maps it; one the keyboard would read differently
            // than the model was trained with fails here, not in the keyboard.
            let json = try Data(contentsOf: staging.appendingPathComponent(TypingLMModelStore.tokenizerName))
            guard let table = try? TypingLMTokenizer.compile(tokenizerJSON: json), TypingLMTokenizer(table: table) != nil else {
                throw InstallError.invalidBundle
            }
            try table.write(to: staging.appendingPathComponent(TypingLMModelStore.tokenizerTableName), options: .atomic)
            try Task.checkCancellation()

            let compiled: URL
            do {
                compiled = try await compile(package)
            } catch {
                // A cancel that interrupted the compile is a cancel: the verified zip stays.
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                throw InstallError.compileFailed(error.localizedDescription)
            }
            try fm.moveItem(at: compiled, to: staging.appendingPathComponent(release.compiledName, isDirectory: true))
            try fm.removeItem(at: package)
            try Task.checkCancellation()

            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.moveItem(at: staging, to: target)
            try Data(release.sha256.utf8).write(
                to: target.appendingPathComponent(TypingLMModelStore.completeMarker), options: .atomic
            )
            try? fm.removeItem(at: partial)
            return target
        } catch {
            try? fm.removeItem(at: staging)
            // A zip that verified but would not unpack or compile is no use kept; one a
            // cancel interrupted is still good.
            if !(error is CancellationError) { try? fm.removeItem(at: partial) }
            throw error
        }
    }

    /// The zip must be the release's, byte for byte, before anything in it is read.
    static func verify(_ archive: URL, release: TypingLMModelStore.Release) throws {
        let got = fileSize(of: archive) ?? 0
        guard got == release.bytes else { throw InstallError.sizeMismatch(got: got, expected: release.bytes) }
        guard try sha256(of: archive) == release.sha256 else { throw InstallError.checksumMismatch }
    }

    /// Deletes the model and anything a download left; returns the bytes that freed. The
    /// marker goes first, so a keyboard that looks meanwhile finds nothing to load.
    @discardableResult
    static func remove(
        release: TypingLMModelStore.Release = TypingLMModelStore.release,
        root: URL = TypingLMModelStore.modelsRoot
    ) -> Int64 {
        let fm = FileManager.default
        let target = root.appendingPathComponent(TypingLMModelStore.folderName, isDirectory: true)
        let partial = partialURL(for: release, in: root)
        let staging = stagingURL(in: root)
        let freed = bytesOnDisk(target) + bytesOnDisk(staging) + (fileSize(of: partial) ?? 0)
        try? fm.removeItem(at: target.appendingPathComponent(TypingLMModelStore.completeMarker))
        for url in [target, staging, partial] { try? fm.removeItem(at: url) }
        return freed
    }

    /// Downloads the release's zip to `partial`, from where an earlier try stopped.
    /// `progress`: the share downloaded, as it grows.
    static func fetchArchive(
        release: TypingLMModelStore.Release = TypingLMModelStore.release,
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
        let writer = TypingLMArchiveWriter(url: partial, offset: offset, expected: release.bytes, progress: progress)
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

    /// What a file or folder takes on disk.
    static func bytesOnDisk(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isFolder: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isFolder) else { return 0 }
        guard isFolder.boolValue else { return fileSize(of: url) ?? 0 }
        var total: Int64 = 0
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileSizeKey, .isRegularFileKey]
        let items = fm.enumerator(at: url, includingPropertiesForKeys: keys)
        while let item = items?.nextObject() as? URL {
            guard let values = try? item.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }

    /// Free space for important downloads on the volume holding the App Group, nil if unknown.
    static func freeBytes() -> Int64? {
        let probe = KeyboardKitStorage.containerURL ?? URL(fileURLWithPath: NSHomeDirectory())
        let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}

/// Writes a download to its `.partial` as it arrives, never past the size the release
/// names, and says how far it is.
private final class TypingLMArchiveWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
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
        // A file URL (a simulator override) has no status: it is the whole file.
        let status = (response as? HTTPURLResponse)?.statusCode ?? (response.url?.isFileURL == true ? 200 : 0)
        let opened: Bool = lock.withLock {
            guard status == 200 || status == 206, let handle = try? FileHandle(forWritingTo: url) else {
                failure = TypingLMInstaller.InstallError.badStatus(status)
                return false
            }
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
                failure = TypingLMInstaller.InstallError.sizeMismatch(got: written + Int64(data.count), expected: expected)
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
            guard share - reported >= 0.01 || written == expected else { return nil }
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

/// Whether the connection is one to download a large model on by itself: satisfied, not
/// cellular, not expensive (a personal hotspot) and not constrained (Low Data Mode).
@MainActor
final class TypingModelNetwork {
    static let shared = TypingModelNetwork()

    /// Nil until the monitor first reports.
    private(set) var isUnmetered: Bool?
    private var monitor: NWPathMonitor?
    private var observers: [@MainActor (Bool) -> Void] = []

    func observe(_ observer: @escaping @MainActor (Bool) -> Void) {
        observers.append(observer)
    }

    func watch() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let unmetered = path.status == .satisfied && !path.isExpensive && !path.isConstrained
                && !path.usesInterfaceType(.cellular)
            Task { @MainActor in self?.report(unmetered: unmetered) }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        self.monitor = monitor
    }

    private func report(unmetered: Bool) {
        guard unmetered != isUnmetered else { return }
        isUnmetered = unmetered
        for observer in observers { observer(unmetered) }
    }
}

/// Smart context autocorrect's download as Settings shows it. Runs in the app only: starts by
/// itself on unmetered Wi-Fi with `TypingLMInstaller.freeSpaceNeeded` free on iPhones that pass
/// `TypingLMHardwareGate.isEligible()`, pauses if the iPhone leaves Wi-Fi, and stops until asked
/// again when cancelled (for this session) or removed (`removedByUserKey`). Tapping Download is
/// the go-ahead for any connection.
@MainActor
@Observable
public final class TypingModelDownload {
    public static let shared = TypingModelDownload()
    /// Persisted when the user taps Remove so the model is not re-downloaded automatically until
    /// they tap Download, Try again, or switch Smart context autocorrect back on.
    static let removedByUserKey = "experiments.smartContextAutocorrect.removed"

    public enum State: Equatable, Sendable {
        case idle
        /// The share downloaded.
        case downloading(Double)
        /// Downloaded and checked: unpacking and compiling.
        case preparing
        case failed(String)
    }

    public private(set) var state = State.idle
    /// Bumped when what is on the iPhone changed, so views read it again.
    private(set) var revision = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The last run `stopTask` cancelled, until it has wound down: the next run waits for it, as
    /// both use the same `.partial` zip and unpacking folder.
    @ObservationIgnored private var stoppedTask: Task<Void, Never>?
    @ObservationIgnored private var runGeneration = 0
    @ObservationIgnored private var startedAutomatically = false
    /// Set when the user cancels or turns the switch off in this session.
    @ObservationIgnored private var suppressedForSession = false
    @ObservationIgnored private var watching = false
    @ObservationIgnored private let defaults: UserDefaults?

    init(defaults: UserDefaults? = KeyboardKitStorage.defaults) {
        self.defaults = defaults
    }

    /// App extensions (the keyboard) never download or compile the model.
    private static var runsInExtension: Bool { Bundle.main.bundleURL.pathExtension == "appex" }

    /// Snapshot fixtures and unit tests never start a download by themselves.
    private static var mayAutoDownloadInProcess: Bool {
        !runsInExtension && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    }

    /// Whether this iPhone runs the model at all (Afterword targets iPhone 17 and later, which all do).
    public var isEligible: Bool { TypingLMHardwareGate.isEligible() }

    public var isInstalled: Bool {
        _ = revision
        return TypingLMModelStore.installed() != nil
    }

    var isRemovedByUser: Bool {
        defaults?.bool(forKey: Self.removedByUserKey) ?? false
    }

    /// What the model takes on the iPhone now.
    public var installedBytes: Int64 {
        _ = revision
        return TypingLMInstaller.bytesOnDisk(TypingLMModelStore.directory)
    }

    /// The release's download size.
    public var downloadBytes: Int64 { TypingLMModelStore.release.bytes }

    /// Starts the download by itself on launch and on foreground when the switch is on, the
    /// iPhone is eligible, the model is absent, the user has not cancelled or removed it, the
    /// connection is unmetered Wi-Fi, and `TypingLMInstaller.freeSpaceNeeded` is free. Tight
    /// space and failures of an automatic try stay quietly at `.idle` ("Not downloaded").
    public func startAutomaticallyIfNeeded() {
        guard Self.mayAutoDownloadInProcess,
              FullKeyboardSettings(defaults: defaults).smartContextAutocorrect,
              isEligible,
              !isInstalled,
              task == nil,
              !suppressedForSession,
              !isRemovedByUser,
              case .idle = state else {
            return
        }
        watch()
        guard TypingModelNetwork.shared.isUnmetered == true else { return }
        beginDownload(automatic: true)
    }

    /// The switch was turned on: the keyboard may try a load it had set aside again, and the
    /// model downloads by itself on unmetered Wi-Fi.
    public func switchTurnedOn() {
        guard !Self.runsInExtension else { return }
        defaults?.removeObject(forKey: KeyboardNeuralLM.loadingKey)
        defaults?.removeObject(forKey: Self.removedByUserKey)
        suppressedForSession = false
        if case .failed = state { state = .idle }
        startAutomaticallyIfNeeded()
    }

    /// The switch was turned off: a download under way stops. What is on the iPhone stays
    /// until Remove.
    public func switchTurnedOff() {
        suppressedForSession = true
        stopTask()
        if case .failed = state { state = .idle }
    }

    /// Download, tapped: clears earlier cancel/remove guards and runs on any connection.
    public func start() {
        guard !Self.runsInExtension else { return }
        suppressedForSession = false
        defaults?.removeObject(forKey: Self.removedByUserKey)
        beginDownload(automatic: false)
    }

    private func beginDownload(automatic: Bool) {
        guard task == nil, !isInstalled, isEligible else { return }
        if let free = TypingLMInstaller.freeBytes(), free < TypingLMInstaller.freeSpaceNeeded {
            if !automatic {
                let needed = ByteCountFormatter.string(fromByteCount: TypingLMInstaller.freeSpaceNeeded, countStyle: .file)
                state = .failed("Free up \(needed) to download the typing model.")
            }
            return
        }
        startedAutomatically = automatic
        runGeneration += 1
        let generation = runGeneration
        state = .downloading(0)
        let onProgress: @Sendable (Double) -> Void = { [weak self] share in
            Task { @MainActor [weak self] in self?.show(.downloading(share), generation: generation) }
        }
        let onPreparing: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.show(.preparing, generation: generation) }
        }
        let previous = stoppedTask
        stoppedTask = nil
        task = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            do {
                try Task.checkCancellation()
                try await TypingLMInstaller.install(
                    fetch: { partial in try await TypingLMInstaller.fetchArchive(to: partial, progress: onProgress) },
                    preparing: onPreparing
                )
                guard !Task.isCancelled else { return }
                await self?.finish(.idle, generation: generation)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                var isNetworkError = error is URLError
                if case TypingLMInstaller.InstallError.badStatus = error { isNetworkError = true }
                let next: State = automatic
                    ? .idle
                    : .failed(isNetworkError ? Self.downloadFailed : Self.prepareFailed)
                await self?.finish(next, generation: generation)
            }
        }
    }

    private func watch() {
        TypingModelNetwork.shared.watch()
        guard !watching else { return }
        watching = true
        TypingModelNetwork.shared.observe { [weak self] unmetered in
            self?.networkChanged(unmetered)
        }
    }

    /// Off Wi-Fi, an automatic download stops (resuming from `.partial` back on Wi-Fi) without
    /// counting as a user cancellation.
    private func networkChanged(_ unmetered: Bool) {
        if unmetered {
            startAutomaticallyIfNeeded()
        } else if task != nil, startedAutomatically {
            if case .preparing = state { return }
            stopTask()
        }
    }

    private nonisolated static var downloadFailed: String {
        "The typing model didn't download. Check your connection and try again."
    }

    private nonisolated static var prepareFailed: String {
        "The typing model couldn't be prepared. Try again."
    }

    private func show(_ next: State, generation: Int) {
        guard task != nil, generation == runGeneration else { return }
        switch (state, next) {
        case (.downloading(let shown), .downloading(let share)) where share <= shown: return
        case (.preparing, .downloading): return
        default: state = next
        }
    }

    private func finish(_ next: State, generation: Int) {
        guard generation == runGeneration else { return }
        task = nil
        startedAutomatically = false
        state = next
        revision += 1
        // A keyboard that set a load aside may try this copy.
        defaults?.removeObject(forKey: KeyboardNeuralLM.loadingKey)
    }

    private func stopTask() {
        runGeneration += 1
        guard let running = task else { return }
        task = nil
        startedAutomatically = false
        running.cancel()
        stoppedTask = running
        state = .idle
    }

    /// Stops a download for this session; what it has stays for the next one to go on from.
    public func cancel() {
        suppressedForSession = true
        stopTask()
    }

    public func retry() {
        if case .failed = state { state = .idle }
        start()
    }

    /// Remove: the download stops, the model goes, and automatic download stays off until the
    /// user taps Download or switches Smart context autocorrect back on. Returns the bytes freed.
    @discardableResult
    public func removeDownload() -> Int64 {
        defaults?.set(true, forKey: Self.removedByUserKey)
        suppressedForSession = true
        stopTask()
        let freed = TypingLMInstaller.remove()
        state = .idle
        revision += 1
        return freed
    }
}

/// Settings › Keyboard: Smart context autocorrect's switch, where its model stands in a few
/// words, and the one thing to do about it (Download, Cancel, Try again, Remove).
public struct SmartContextAutocorrectSection: View {
    @State private var isOn = FullKeyboardSettings().smartContextAutocorrect
    private let download: TypingModelDownload

    public init(download: TypingModelDownload = .shared) {
        self.download = download
    }

    public var body: some View {
        Section {
            Toggle("Smart context autocorrect", isOn: $isOn)
                .disabled(!download.isEligible)
                .onChange(of: isOn) { _, on in
                    FullKeyboardSettings().smartContextAutocorrect = on
                    if on { download.switchTurnedOn() } else { download.switchTurnedOff() }
                    KeyboardBridgeSignal.preferences.post()
                }
            if isOn || download.isInstalled {
                status
            }
        } footer: {
            Text("""
            An on-device language model (HexTypingLM, 38M parameters) reads the line you're typing, \
            catches real-word typos like "how can we fix thus", and fixes the word before once the \
            next one is in. Never used in password, one-time code, card or address fields. Downloads \
            once over Wi-Fi (\(Self.megabytes(download.downloadBytes))); nothing you type leaves the iPhone.
            """)
        }
    }

    @ViewBuilder
    private var status: some View {
        let installed = download.isEligible && download.isInstalled
        let bytes = installed ? download.installedBytes : 0
        let runtime = installed ? TypingModelRuntimeTelemetry.read() : nil
        VStack(alignment: .leading, spacing: 6) {
            Text(Self.line(eligible: download.isEligible, state: download.state, installed: installed, downloadBytes: download.downloadBytes, runtime: runtime))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("smart-context-status")
            if case .downloading(let share) = download.state {
                ProgressView(value: share)
            }
        }
        if download.isEligible {
            switch download.state {
            case .downloading:
                Button("Cancel Download") { download.cancel() }
            case .preparing:
                EmptyView()
            case .failed:
                Button("Try Again") { download.retry() }
            case .idle where installed:
                Button("Remove Model (\(Self.megabytes(bytes)))", role: .destructive) { download.removeDownload() }
            case .idle:
                Button("Download Model") { download.start() }
            }
        }
    }

    static func line(
        eligible: Bool,
        state: TypingModelDownload.State,
        installed: Bool,
        downloadBytes: Int64,
        runtime: TypingModelRuntimeSnapshot? = nil
    ) -> String {
        guard eligible else { return "Needs an iPhone with 6 GB of memory or more." }
        switch state {
        case .downloading: return "Downloading…"
        case .preparing: return "Preparing model…"
        case .failed(let message): return message
        case .idle:
            guard installed else { return "Not downloaded · \(megabytes(downloadBytes))" }
            if let runtime {
                return "Ready · \(runtime.displayDetail)"
            }
            return "Ready · Open keyboard to load"
        }
    }

    static func megabytes(_ bytes: Int64) -> String {
        "\(Int((Double(bytes) / 1_000_000).rounded())) MB"
    }
}
