import Foundation

/// One dictation in the local, text-only history (never audio, never synced).
public struct DictationHistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public enum Insertion: String, Codable, Sendable {
        case accessibility
        case paste
        /// Not inserted (focus changed, secure field, insertion failed); use Paste Last.
        case notInserted
    }

    public var id: UUID
    public var createdAt: Date
    /// What was (or would have been) inserted, after formatting and cleanup.
    public var text: String
    /// The engine's raw transcript.
    public var rawText: String
    public var engineID: String
    public var model: String?
    public var style: DictationStyle
    public var appBundleID: String?
    public var appName: String?
    public var audioDurationMs: Int
    public var insertion: Insertion
    public var timings: DictationStageTimings

    public init(
        id: UUID = UUID(),
        createdAt: Date,
        text: String,
        rawText: String,
        engineID: String,
        model: String?,
        style: DictationStyle,
        appBundleID: String?,
        appName: String?,
        audioDurationMs: Int,
        insertion: Insertion,
        timings: DictationStageTimings
    ) {
        self.id = id
        self.createdAt = createdAt
        self.text = text
        self.rawText = rawText
        self.engineID = engineID
        self.model = model
        self.style = style
        self.appBundleID = appBundleID
        self.appName = appName
        self.audioDurationMs = audioDurationMs
        self.insertion = insertion
        self.timings = timings
    }
}

/// Local dictation history, newest first, pruned by age and count.
public struct DictationHistory: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let maxEntries = 1_000

    public var version: Int = DictationHistory.currentVersion
    public private(set) var entries: [DictationHistoryEntry] = []

    public init(entries: [DictationHistoryEntry] = []) {
        self.entries = entries
    }

    /// The newest entry with non-empty text (Paste Last).
    public var last: DictationHistoryEntry? {
        entries.first { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Inserts at the front, then prunes. One that arrived after something newer (`isNewest` false) goes behind it, so
    /// it never becomes `last`.
    public mutating func add(_ entry: DictationHistoryEntry, now: Date, retention: TimeInterval, isNewest: Bool = true) {
        entries.insert(entry, at: isNewest ? 0 : entries.firstIndex { $0.createdAt <= entry.createdAt } ?? entries.count)
        prune(now: now, retention: retention)
    }

    /// Drops entries older than `retention` and beyond `maxEntries`.
    ///
    /// The count limit drops from the end (the oldest added); entries dated in the future are kept.
    public mutating func prune(now: Date, retention: TimeInterval) {
        let cutoff = now.addingTimeInterval(-retention)
        entries.removeAll { $0.createdAt < cutoff }
        if entries.count > Self.maxEntries {
            entries.removeLast(entries.count - Self.maxEntries)
        }
    }

    public mutating func remove(id: UUID) {
        entries.removeAll { $0.id == id }
    }

    public mutating func removeAll() {
        entries.removeAll()
    }

    /// Missing file → empty; unreadable file is moved aside (`CorruptStateBackup`) → empty.
    public static func load(from url: URL) -> DictationHistory {
        guard FileManager.default.fileExists(atPath: url.path) else { return DictationHistory() }
        guard let data = try? Data(contentsOf: url),
              let history = try? AfterwordJSONCoding.makeDecoder().decode(DictationHistory.self, from: data)
        else {
            CorruptStateBackup.backUp(url)
            return DictationHistory()
        }
        return history
    }

    /// Atomic write with owner-only (0600) permissions, excluded from backup.
    ///
    /// The data goes to an owner-only temporary file beside `url` that is renamed over it, so the
    /// text is never readable by others, even for a moment. The parent folder is created
    /// (owner-only) if needed.
    public func save(to url: URL) throws {
        let fileManager = FileManager.default
        let folder = url.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: folder.path) {
            try fileManager.createDirectory(
                at: folder,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let data = try AfterwordJSONCoding.makeEncoder().encode(self)

        let temporary = folder.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard fileManager.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
        }
        do {
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            let handle = try FileHandle(forWritingTo: temporary)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            guard rename(temporary.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? target.setResourceValues(values)
    }
}
