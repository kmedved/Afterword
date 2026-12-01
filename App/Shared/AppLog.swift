import Foundation
import os
import OSLog

/// Thread-safe logger that emits to both unified OSLog and a bounded file under Application Support
/// so detached physical-device and simulator runs preserve full diagnostic timelines.
struct AppLog: Sendable {
    let rootURL: URL
    let logFileURL: URL
    private let maxBytes: Int
    private let lock = OSAllocatedUnfairLock()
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
        lock.withLock {
            let fm = FileManager.default
            let line = Data("\(Date().ISO8601Format()) [\(level)] \(message)\n".utf8)
            do {
                try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
                if fm.fileExists(atPath: logFileURL.path),
                   let size = (try? logFileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                   size > maxBytes {
                    let backupURL = logFileURL.deletingPathExtension().appendingPathExtension("prev.log")
                    try? fm.removeItem(at: backupURL)
                    try? fm.moveItem(at: logFileURL, to: backupURL)
                }
                if !fm.fileExists(atPath: logFileURL.path) {
                    try line.write(to: logFileURL, options: .atomic)
                    return
                }
                let handle = try FileHandle(forWritingTo: logFileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } catch {
                logger.error("Failed writing file log: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
