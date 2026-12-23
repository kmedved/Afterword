import Foundation

/// Tells a running Afterword app that `afterword-import` changed the library behind its back (a commit added
/// recordings, or `approve-upload` released a batch), so it reconciles and queues them for sync without a relaunch.
/// A second copy of the app, open beside the one that owns the library, posts it for what it records or imports.
///
/// The signal is a token file, `Imports/library-changed`, replaced atomically on every change; the app watches the
/// `Imports/` directory. A relaunch reconciles everything anyway, so a missed signal only delays, never loses.
public enum ImportLibraryChangeSignal {
    public static func url(libraryRoot: URL) -> URL {
        libraryRoot.appendingPathComponent("Imports", isDirectory: true).appendingPathComponent("library-changed")
    }

    @discardableResult
    public static func post(libraryRoot: URL, reason: String, now: Date = Date()) throws -> String {
        let target = url(libraryRoot: libraryRoot)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let token = "\(AfterwordJSONCoding.formatMillisecondTimestamp(now)) \(reason) \(UUID().uuidString)"
        try Data(token.utf8).write(to: target, options: .atomic)
        return token
    }

    public static func token(libraryRoot: URL) -> String? {
        (try? Data(contentsOf: url(libraryRoot: libraryRoot))).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// Watches `Imports/` for a new `ImportLibraryChangeSignal` token and calls `onChange` once per new token.
public final class ImportLibraryChangeWatcher: @unchecked Sendable {
    private let libraryRoot: URL
    private let queue: DispatchQueue
    private let onChange: @Sendable () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var lastToken: String?

    public init(libraryRoot: URL, queue: DispatchQueue = DispatchQueue(label: "afterword.import.watch"), onChange: @escaping @Sendable () -> Void) {
        self.libraryRoot = libraryRoot
        self.queue = queue
        self.onChange = onChange
    }

    deinit {
        source?.cancel()
    }

    public func start() {
        queue.sync {
            guard source == nil else { return }
            let directory = ImportLibraryChangeSignal.url(libraryRoot: libraryRoot).deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            lastToken = ImportLibraryChangeSignal.token(libraryRoot: libraryRoot)
            let fd = open(directory.path, O_EVTONLY)
            guard fd >= 0 else { return }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: queue)
            source.setEventHandler { [weak self] in self?.check() }
            source.setCancelHandler { close(fd) }
            self.source = source
            source.resume()
        }
    }

    public func stop() {
        queue.sync {
            source?.cancel()
            source = nil
        }
    }

    private func check() {
        let token = ImportLibraryChangeSignal.token(libraryRoot: libraryRoot)
        guard let token, token != lastToken else { return }
        lastToken = token
        onChange()
    }
}
