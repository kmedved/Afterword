import Foundation
import os
import OSLog

/// Thread-safe logger that emits to both unified OSLog and a bounded file under Application Support
/// so detached physical-device and simulator runs preserve full diagnostic timelines.
struct AppLog: Sendable {
    let rootURL: URL
    let logFileURL: URL
    private let maxBytes: Int
    /// The log file, kept open: opening it for every line cost twenty times the write.
    private let file = OSAllocatedUnfairLock(initialState: (descriptor: Int32(-1), inode: ino_t(0)))
    private let logger: Logger

    init(
        rootURL: URL,
        filename: String = "afterword.log",
        subsystem: String = "com.kmedved.afterword",
        category: String = "App",
        maxBytes: Int = 2 * 1024 * 1024
    ) {
        self.rootURL = rootURL
        self.logFileURL = rootURL.appendingPathComponent(filename)
        self.maxBytes = maxBytes
        self.logger = Logger(subsystem: subsystem, category: category)
    }

    func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
        appendLine("INFO", message)
    }

    func warning(_ message: String) {
        logger.warning("\(message, privacy: .public)")
        appendLine("WARN", message)
    }

    func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
        appendLine("ERROR", message)
    }

    /// Reads the log tail without holding the write lock for the whole (up to 2 MB) read, so logging from
    /// other threads never stalls behind the Settings log viewer. Only the last ~256 KB are read.
    func recentLines(maxLines: Int = 120) -> [String] {
        let data: Data? = {
            guard let handle = try? FileHandle(forReadingFrom: logFileURL) else { return nil }
            defer { try? handle.close() }
            let tailBytes: UInt64 = 256 * 1024
            if let end = try? handle.seekToEnd(), end > tailBytes {
                try? handle.seek(toOffset: end - tailBytes)
            } else {
                try? handle.seek(toOffset: 0)
            }
            return try? handle.readToEnd()
        }()
        guard let data else { return [] }
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        if lines.count <= maxLines { return lines }
        return Array(lines.suffix(maxLines))
    }

    private func appendLine(_ level: String, _ message: String) {
        let line = Data("\(Date().ISO8601Format()) [\(level)] \(message)\n".utf8)
        let path = logFileURL.path
        let written = file.withLock { file -> Int in
            var info = stat()
            var exists = stat(path, &info) == 0
            if exists, info.st_size > maxBytes {
                rename(path, logFileURL.deletingPathExtension().appendingPathExtension("prev.log").path)
                exists = false
            }
            // Also when another copy of the app started a new file, or someone deleted this one.
            if file.descriptor < 0 || !exists || info.st_ino != file.inode {
                if file.descriptor >= 0 { close(file.descriptor) }
                try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
                file.descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o644)
                guard fstat(file.descriptor, &info) == 0 else { return -1 }
                file.inode = info.st_ino
            }
            return line.withUnsafeBytes { write(file.descriptor, $0.baseAddress, $0.count) }
        }
        if written != line.count {
            logger.error("Failed writing file log: \(String(cString: strerror(errno)), privacy: .public)")
        }
    }
}
