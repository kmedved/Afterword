#if !AFTERWORD_DISTRIBUTION
import Compression
import Foundation
import os

/// `hub.json` in a phone's Training folder: where to send it over the tailnet (DEC-44). The hub
/// writes it during a home `devicectl` pull, bound to this device's id; the token is this
/// phone's alone.
public struct TrainingHubEndpoint: Codable, Equatable, Sendable {
    public var schema = "afterword.training.hub-endpoint"
    public var v = 1
    public var url: String
    public var token: String
    public var deviceID: String
    public var hubName: String?
    public var updatedAt: Double = Date().timeIntervalSince1970

    /// HTTPS with a token (plain HTTP only to this machine, for the local check).
    var isUsable: Bool {
        guard schema == "afterword.training.hub-endpoint", !token.isEmpty,
              let parts = URLComponents(string: url), let host = parts.host, !host.isEmpty else { return false }
        return parts.scheme == "https" || (parts.scheme == "http" && (host == "127.0.0.1" || host == "localhost"))
    }
}

/// `upload.json`: how the last tailnet upload went, for Settings and for sending only what changed.
public struct TrainingHubUploadStatus: Codable, Equatable, Sendable {
    /// The hub the snapshot below went to; another hub gets everything.
    public var hubURL: String?
    public var lastAttemptAt: Double?
    public var lastSuccessAt: Double?
    /// When the last snapshot the hub accepted was taken (this device's clock).
    public var lastSnapshotAt: Double?
    /// When diagnostics were last sent off (whether or not they arrived).
    public var lastDiagnosticsAt: Double?
    public var lastError: String?
    public var lastBytes: Int?
    /// Clips the last receipt let this device delete.
    public var lastCollectedAudio: Int?

    public init() {}
}

/// A ustar archive, raw-DEFLATE compressed (RFC 1951: what `zlib.decompressobj(-15)` reads),
/// written a block at a time so a day of audio never sits in memory.
enum TrainingArchive {
    struct Entry {
        var name: String
        var url: URL
        var isDirectory: Bool
    }

    enum Failure: Error {
        case cannotWrite, nameTooLong, changed
    }

    /// Every folder and regular file under `folder`, by relative name, parents first.
    static func entries(in folder: URL) -> [Entry] {
        let fileManager = FileManager.default
        let names = (fileManager.enumerator(atPath: folder.path)?.allObjects as? [String]) ?? []
        return names.sorted().compactMap { name in
            let url = folder.appendingPathComponent(name)
            switch (try? fileManager.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType {
            case .typeDirectory?: return Entry(name: name + "/", url: url, isDirectory: true)
            case .typeRegular?: return Entry(name: name, url: url, isDirectory: false)
            default: return nil
            }
        }
    }

    /// Writes `entries` to `destination` (replacing it). Returns the compressed size.
    @discardableResult
    static func write(_ entries: [Entry], to destination: URL) throws -> Int {
        try? FileManager.default.removeItem(at: destination)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else { throw Failure.cannotWrite }
        let out = try FileHandle(forWritingTo: destination)
        defer { try? out.close() }
        var written = 0
        let filter = try OutputFilter(.compress, using: .zlib) { data in
            guard let data else { return }
            try out.write(contentsOf: data)
            written += data.count
        }
        let mtime = Int(Date().timeIntervalSince1970)
        for entry in entries {
            if entry.isDirectory {
                try filter.write(header(name: entry.name, size: 0, directory: true, mtime: mtime))
                continue
            }
            // The size read from the open file: a log appended to meanwhile goes up to here.
            let input = try FileHandle(forReadingFrom: entry.url)
            defer { try? input.close() }
            let size = Int(try input.seekToEnd())
            try input.seek(toOffset: 0)
            try filter.write(header(name: entry.name, size: size, directory: false, mtime: mtime))
            var left = size
            while left > 0 {
                guard let chunk = try input.read(upToCount: min(left, 256 * 1_024)), !chunk.isEmpty else { throw Failure.changed }
                try filter.write(chunk)
                left -= chunk.count
            }
            if size % 512 != 0 { try filter.write(Data(count: 512 - size % 512)) }
        }
        try filter.write(Data(count: 1_024))
        try filter.finalize()
        return written
    }

    static func header(name: String, size: Int, directory: Bool, mtime: Int) throws -> Data {
        var block = [UInt8](repeating: 0, count: 512)
        let nameBytes = Array(name.utf8)
        guard nameBytes.count <= 100 else { throw Failure.nameTooLong }
        block.replaceSubrange(0..<nameBytes.count, with: nameBytes)
        func octal(_ value: Int, _ offset: Int, _ width: Int) {
            let digits = Array(String(value, radix: 8).utf8)
            let padded = [UInt8](repeating: 0x30, count: max(0, width - 1 - digits.count)) + digits
            block.replaceSubrange(offset..<(offset + width - 1), with: padded.suffix(width - 1))
            block[offset + width - 1] = 0
        }
        octal(directory ? 0o700 : 0o600, 100, 8)
        octal(0, 108, 8)
        octal(0, 116, 8)
        octal(size, 124, 12)
        octal(mtime, 136, 12)
        block[156] = directory ? 0x35 : 0x30
        block.replaceSubrange(257..<263, with: Array("ustar".utf8) + [0])
        block.replaceSubrange(263..<265, with: Array("00".utf8))
        block.replaceSubrange(148..<156, with: [UInt8](repeating: 0x20, count: 8))
        let sum = block.reduce(0) { $0 + Int($1) }
        let digits = Array(String(sum, radix: 8).utf8)
        block.replaceSubrange(148..<154, with: ([UInt8](repeating: 0x30, count: max(0, 6 - digits.count)) + digits).suffix(6))
        block[154] = 0
        block[155] = 0x20
        return Data(block)
    }
}

/// Sends this device's Training Capture store (and the keyboard's diagnostics) to the hub over
/// the tailnet (DEC-44): `POST <hub>/v1/handoff` with the store as a deflated tar, answered by
/// the hub's receipt, which then lets this device delete the clips it lists. A background
/// session, so an upload outlives the keyboard and waits out a dead zone; cellular is fine,
/// Low Data Mode waits. The home `devicectl` pull stays as the backstop.
public final class TrainingHubUploader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public static let appSessionID = "com.kmedved.afterword.training-upload.app"
    public static let keyboardSessionID = "com.kmedved.afterword.training-upload.keyboard"
    /// A handoff another process packed this recently is taken to be under way still.
    static let inFlightSeconds: Double = 10 * 60
    /// Diagnostics go at most this often unless forced.
    static let diagnosticsInterval: Double = 15 * 60
    /// Days changed within this much before the last accepted snapshot go again.
    public static let snapshotSlack: Double = 120

    public enum Outcome: Equatable, Sendable {
        case started
        /// No `hub.json` for this device yet (the next home pull writes it).
        case notPaired
        /// An earlier upload isn't answered yet, or diagnostics went recently.
        case busy
        case nothingToSend
        case failed(String)
    }

    enum Kind: String, Codable {
        case handoff, diagnostics
    }

    /// Carried in `taskDescription`, which outlives this process.
    struct TaskInfo: Codable {
        var kind: Kind
        var file: String
        var snapshotAt: Double
        var hubURL: String
        var bytes: Int
    }

    private struct Reply: Decodable {
        var ok: Bool?
        var error: String?
        var receipt: TrainingCollectionReceipt?
    }

    /// The background configuration: cellular yes, Low Data Mode waits, files from the App Group.
    public static func backgroundConfiguration(identifier: String, appGroup: String?) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.sharedContainerIdentifier = appGroup
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.allowsCellularAccess = true
        configuration.allowsExpensiveNetworkAccess = true
        configuration.allowsConstrainedNetworkAccess = false
        // The hub answers only once it has filed the upload, after any pull holding its vault.
        configuration.timeoutIntervalForRequest = 15 * 60
        configuration.timeoutIntervalForResource = 6 * 3_600
        return configuration
    }

    public let store: TrainingStore
    private let configuration: URLSessionConfiguration
    private let lock = NSLock()
    private var sessionStorage: URLSession?
    private var bodies: [Int: Data] = [:]
    private var eventsCompletion: (() -> Void)?
    /// Called on the session's queue once an upload is answered (or fails).
    public var onFinish: (@Sendable () -> Void)?
    /// Another process's session (the app filing the keyboard's answers): let go of it once its
    /// events are in, since only one process at a time may hold a background session.
    public var releasesAfterEvents = false

    public init(store: TrainingStore, configuration: URLSessionConfiguration) {
        self.store = store
        self.configuration = configuration
        super.init()
    }

    private var session: URLSession {
        lock.withLock {
            if let sessionStorage { return sessionStorage }
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            sessionStorage = session
            return session
        }
    }

    /// Reconnects to the session, so answers to uploads started before a relaunch arrive.
    public func connect() {
        _ = session
    }

    /// The app was launched for this session's events (`handleEventsForBackgroundURLSession`).
    public func handleBackgroundEvents(completion: @escaping () -> Void) {
        lock.withLock { eventsCompletion = completion }
        connect()
    }

    /// Sends the store: `full` sends every day; otherwise only days changed since the hub's last
    /// accepted snapshot, and every day still holding audio. Expired records are swept first and
    /// never leave. Blocks while it packs, so call it off the main thread.
    @discardableResult
    public func sendStore(full: Bool = false, force: Bool = false) -> Outcome {
        guard let endpoint = store.hubEndpoint(), let folder = store.uploadFolder() else { return .notPaired }
        if !force, recentHandoff(in: folder) || isWaiting(.handoff) { return .busy }
        store.sweep()
        let status = store.uploadStatus()
        let since = full || status.hubURL != endpoint.url ? nil : status.lastSnapshotAt.map { $0 - Self.snapshotSlack }
        let id = UUID().uuidString
        let staging = folder.appendingPathComponent("snapshot-\(id)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let snapshotAt = Date().timeIntervalSince1970
        guard store.exportSnapshot(to: staging, changedSince: since) else { return .failed("Couldn't copy what's kept.") }
        return upload(.handoff, TrainingArchive.entries(in: staging), snapshotAt: snapshotAt, to: endpoint, folder: folder)
    }

    /// Sends the latest diagnostics logs (each by its file name) for the hub to keep 7 days.
    @discardableResult
    public func sendDiagnostics(_ files: [URL], force: Bool = false) -> Outcome {
        guard let endpoint = store.hubEndpoint(), let folder = store.uploadFolder() else { return .notPaired }
        let now = Date().timeIntervalSince1970
        if !force, now - (store.uploadStatus().lastDiagnosticsAt ?? 0) < Self.diagnosticsInterval || isWaiting(.diagnostics) { return .busy }
        let entries = files.filter { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.type] as? FileAttributeType == .typeRegular }
            .map { TrainingArchive.Entry(name: $0.lastPathComponent, url: $0, isDirectory: false) }
        guard !entries.isEmpty else { return .nothingToSend }
        return upload(.diagnostics, entries, snapshotAt: now, to: endpoint, folder: folder)
    }

    /// Whether an upload of `kind` from this session isn't answered yet: while the hub can't be
    /// reached, one waits for hours, and another would only repeat what it carries.
    private func isWaiting(_ kind: Kind) -> Bool {
        let tasks = OSAllocatedUnfairLock<[TaskInfo]>(initialState: []), listed = DispatchSemaphore(value: 0)
        session.getAllTasks { all in
            let infos = all.compactMap(Self.info)
            tasks.withLock { $0 = infos }
            listed.signal()
        }
        _ = listed.wait(timeout: .now() + 5)
        return tasks.withLock { $0.contains { $0.kind == kind } }
    }

    private static func info(of task: URLSessionTask) -> TaskInfo? {
        task.taskDescription.flatMap { try? JSONDecoder().decode(TaskInfo.self, from: Data($0.utf8)) }
    }

    private func recentHandoff(in folder: URL) -> Bool {
        let fileManager = FileManager.default
        let cutoff = Date().timeIntervalSince1970 - Self.inFlightSeconds
        return ((try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []).contains { name in
            guard name.hasPrefix("handoff-"),
                  let modified = (try? fileManager.attributesOfItem(atPath: folder.appendingPathComponent(name).path))?[.modificationDate] as? Date else { return false }
            return modified.timeIntervalSince1970 > cutoff
        }
    }

    /// Packs `entries` and hands the archive to the session.
    private func upload(_ kind: Kind, _ entries: [TrainingArchive.Entry], snapshotAt: Double, to endpoint: TrainingHubEndpoint, folder: URL) -> Outcome {
        let archive = folder.appendingPathComponent("\(kind.rawValue)-\(UUID().uuidString).deflate")
        guard let base = URL(string: endpoint.url),
              let bytes = try? TrainingArchive.write(entries, to: archive),
              let description = try? JSONEncoder().encode(
                  TaskInfo(kind: kind, file: archive.lastPathComponent, snapshotAt: snapshotAt, hubURL: endpoint.url, bytes: bytes)
              ) else {
            try? FileManager.default.removeItem(at: archive)
            return .failed(kind == .handoff ? "Couldn't pack what's kept." : "Couldn't pack the diagnostics.")
        }
        var request = URLRequest(url: base.appendingPathComponent("v1").appendingPathComponent(kind.rawValue))
        request.httpMethod = "POST"
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("deflate", forHTTPHeaderField: "X-Afterword-Encoding")
        let task = session.uploadTask(with: request, fromFile: archive)
        task.taskDescription = String(decoding: description, as: UTF8.self)
        store.updateUploadStatus {
            $0.lastAttemptAt = Date().timeIntervalSince1970
            if kind == .diagnostics { $0.lastDiagnosticsAt = $0.lastAttemptAt }
        }
        task.resume()
        return .started
    }

    // MARK: URLSessionDataDelegate

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock {
            var body = bodies[dataTask.taskIdentifier] ?? Data()
            if body.count < 1 << 20 { body.append(data) }
            bodies[dataTask.taskIdentifier] = body
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let body = lock.withLock { bodies.removeValue(forKey: task.taskIdentifier) } ?? Data()
        guard let info = Self.info(of: task) else { return }
        if !info.file.contains("/"), let folder = store.uploadFolder() {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(info.file))
        }
        finish(info, code: (task.response as? HTTPURLResponse)?.statusCode, body: body, error: error)
        onFinish?()
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let completion = lock.withLock {
            let completion = eventsCompletion
            eventsCompletion = nil
            if releasesAfterEvents, sessionStorage === session {
                session.finishTasksAndInvalidate()
                sessionStorage = nil
            }
            return completion
        }
        // UIKit's handler isn't Sendable; it is only ever called once, on the main queue.
        struct Handler: @unchecked Sendable { let call: () -> Void }
        if let completion {
            let handler = Handler(call: completion)
            DispatchQueue.main.async { handler.call() }
        }
    }

    /// Files the hub's answer: a receipt is kept and swept against at once.
    func finish(_ info: TaskInfo, code: Int?, body: Data, error: Error?) {
        let now = Date().timeIntervalSince1970
        let reply = try? JSONDecoder().decode(Reply.self, from: body)
        func failed(_ message: String) {
            store.updateUploadStatus { $0.lastError = message }
        }
        if error != nil {
            return failed("Couldn't reach the hub. Is Tailscale on?")
        }
        guard code == 200 else {
            if code == 401 { return failed("The hub didn't recognize this iPhone; it pairs again at the next home pull.") }
            return failed("The hub refused it (\(code.map(String.init) ?? "no answer"))\(reply?.error.map { ": \($0)" } ?? "").")
        }
        guard info.kind == .handoff else { return }
        guard let receipt = reply?.receipt, store.saveReceipt(receipt) else {
            return failed("The hub's receipt didn't match this iPhone.")
        }
        let swept = store.sweep()
        store.updateUploadStatus {
            $0.hubURL = info.hubURL
            $0.lastSuccessAt = now
            $0.lastSnapshotAt = max($0.lastSnapshotAt ?? -.infinity, info.snapshotAt)
            $0.lastBytes = info.bytes
            $0.lastCollectedAudio = swept.collectedAudio
            $0.lastError = nil
        }
    }
}
#endif
