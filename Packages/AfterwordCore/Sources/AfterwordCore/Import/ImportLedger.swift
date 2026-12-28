import Darwin
import Foundation

/// One line of the hub's permanent import ledger.
///
/// The ledger is append-only and is never rewritten or pruned: it outlives the recordings it points at, so a
/// source item whose recording was trashed or permanently deleted is recognized on every later run and is never
/// imported again (recording tombstones blank `audioSHA256`, so the library alone can't stop a resurrection).
///
/// Entries hold IDs and hashes only — never titles, filenames, or transcript text.
public struct ImportLedgerEntry: Codable, Sendable, Equatable {
    public enum Event: String, Codable, Sendable {
        /// An identity was reserved for a new recording before staging its audio (resume reuses it).
        case reserved
        /// The source item's audio became `recordingID` (the cluster winner).
        case committed
        /// The source item was a duplicate copy; its metadata was donated to `recordingID`.
        case merged
        /// The source item's recording was found trashed or deleted; it is suppressed forever.
        case suppressed
    }

    public let event: Event
    public let at: Date
    public let batchID: String
    /// `<source token>:<stable source ID>`, e.g. `jpr:2025-03-03/09-40-12`, `macwhisper:session:<uuid>`.
    public let sourceKey: String
    public let recordingID: UUID?
    public let originalSHA256: String?
    public let payloadSHA256: String?
    public let pcmSHA256: String?

    public init(
        event: Event,
        at: Date = Date(),
        batchID: String,
        sourceKey: String,
        recordingID: UUID?,
        originalSHA256: String? = nil,
        payloadSHA256: String? = nil,
        pcmSHA256: String? = nil
    ) {
        self.event = event
        self.at = AfterwordJSONCoding.millisecondRounded(at)
        self.batchID = batchID
        self.sourceKey = sourceKey
        self.recordingID = recordingID
        self.originalSHA256 = originalSHA256?.lowercased()
        self.payloadSHA256 = payloadSHA256?.lowercased()
        self.pcmSHA256 = pcmSHA256?.lowercased()
    }
}

public enum ImportLedgerError: Error, Equatable {
    case corruptLine(Int)
    case io(String)
}

/// Append-only JSON-lines ledger (`Imports/ledger.jsonl` under the library root on the hub), `flock`-serialized
/// across processes and `fsync`ed after every append.
public final class ImportLedger: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()

    public init(url: URL) {
        self.url = url
    }

    public static func defaultURL(libraryRoot: URL) -> URL {
        libraryRoot.appendingPathComponent("Imports", isDirectory: true).appendingPathComponent("ledger.jsonl")
    }

    /// All entries in append order. A torn final line (crash mid-append) is ignored; any other unreadable line
    /// is an error, because silently dropping history could let a deleted import come back.
    public func entries() throws -> [ImportLedgerEntry] {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try withFileLock {
            let data = try Data(contentsOf: url)
            let lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            let decoder = AfterwordJSONCoding.makeDecoder()
            var result: [ImportLedgerEntry] = []
            for (index, line) in lines.enumerated() where !line.isEmpty {
                do {
                    result.append(try decoder.decode(ImportLedgerEntry.self, from: Data(line)))
                } catch {
                    let isLast = index == lines.count - 1 || (index == lines.count - 2 && lines.last?.isEmpty == true)
                    if isLast && data.last != UInt8(ascii: "\n") { break }
                    throw ImportLedgerError.corruptLine(index + 1)
                }
            }
            return result
        }
    }

    public func append(_ newEntries: [ImportLedgerEntry]) throws {
        guard !newEntries.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = AfterwordJSONCoding.makeEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes] // one line per entry
        var blob = Data()
        for entry in newEntries {
            blob.append(try encoder.encode(entry))
            blob.append(UInt8(ascii: "\n"))
        }
        try withFileLock {
            let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
            guard fd >= 0 else { throw ImportLedgerError.io("open \(errno)") }
            defer { close(fd) }
            // A torn last line (a crash mid-append, never completed or fsynced) carries no committed history:
            // drop it so the new entries start cleanly instead of sealing the fragment into the ledger.
            let size = lseek(fd, 0, SEEK_END)
            if size > 0 {
                let rfd = open(url.path, O_RDONLY)
                if rfd >= 0 {
                    defer { close(rfd) }
                    var last: UInt8 = 0
                    if pread(rfd, &last, 1, size - 1) == 1, last != UInt8(ascii: "\n") {
                        var keep: off_t = 0
                        var position = size - 1
                        var byte: UInt8 = 0
                        while position >= 0 {
                            if pread(rfd, &byte, 1, position) == 1, byte == UInt8(ascii: "\n") {
                                keep = position + 1
                                break
                            }
                            position -= 1
                        }
                        guard ftruncate(fd, keep) == 0 else { throw ImportLedgerError.io("truncate \(errno)") }
                    }
                }
            }
            let written = blob.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard written == blob.count else { throw ImportLedgerError.io("write \(errno)") }
            guard fsync(fd) == 0 else { throw ImportLedgerError.io("fsync \(errno)") }
        }
    }

    private func withFileLock<T>(_ body: () throws -> T) throws -> T {
        switch ExclusiveFileLock.claim(url.appendingPathExtension("lock"), waiting: true) {
        case .held(let lock): return try withExtendedLifetime(lock, body)
        case .unavailable(let reason): throw ImportLedgerError.io("lock: \(reason)")
        case .inUse: throw ImportLedgerError.io("lock in use")
        }
    }
}

/// What the ledger knows, indexed for planning.
public struct ImportLedgerIndex: Sendable {
    public enum SourceState: Sendable, Equatable {
        case unknown
        /// Identity reserved by an interrupted batch; resume with this ID.
        case reserved(UUID)
        case committed(UUID)
        case merged(UUID)
        case suppressed(UUID?)
    }

    public private(set) var bySource: [String: SourceState] = [:]
    /// Every recording a hash (original file, coded payload, or decoded audio) was finally committed, merged, or
    /// suppressed into. Reservations are apart: an in-flight identity that was never saved is not a deletion.
    public private(set) var recordingsByHash: [String: Set<UUID>] = [:]
    /// The identity a hash was reserved for. A batch can stop after it saved the recording and before it said so here, so
    /// one of these whose manifest is trashed or deleted counts as a deletion too.
    private var reservationsByHash: [String: Set<UUID>] = [:]
    public private(set) var reservedBatchBySource: [String: String] = [:]

    public init(entries: [ImportLedgerEntry]) {
        for entry in entries {
            let current = bySource[entry.sourceKey] ?? .unknown
            switch entry.event {
            case .reserved:
                if case .unknown = current, let id = entry.recordingID {
                    bySource[entry.sourceKey] = .reserved(id)
                    reservedBatchBySource[entry.sourceKey] = entry.batchID
                }
            case .committed:
                if case .suppressed = current { break }
                if let id = entry.recordingID { bySource[entry.sourceKey] = .committed(id) }
            case .merged:
                if case .suppressed = current { break }
                if let id = entry.recordingID { bySource[entry.sourceKey] = .merged(id) }
            case .suppressed:
                bySource[entry.sourceKey] = .suppressed(entry.recordingID)
            }
            if let id = entry.recordingID {
                for hash in [entry.originalSHA256, entry.payloadSHA256, entry.pcmSHA256].compactMap({ $0 }) where !hash.isEmpty {
                    if entry.event == .reserved {
                        reservationsByHash[hash, default: []].insert(id)
                    } else {
                        recordingsByHash[hash, default: []].insert(id)
                    }
                }
            }
        }
    }

    public func state(forSourceKey key: String) -> SourceState {
        bySource[key] ?? .unknown
    }

    /// The identity reserved for a source item by an interrupted batch, if that is its latest state.
    public func reservedID(forSourceKey key: String) -> UUID? {
        if case .reserved(let id) = state(forSourceKey: key) { return id }
        return nil
    }

    public func recordings(forHashes hashes: [String?]) -> Set<UUID> {
        hashes.compactMap { $0 }.reduce(into: Set<UUID>()) { $0.formUnion(recordingsByHash[$1] ?? []) }
    }

    /// The identities reserved for a file with any of these hashes, saved or not.
    public func reservations(forHashes hashes: [String?]) -> Set<UUID> {
        hashes.compactMap { $0 }.reduce(into: Set<UUID>()) { $0.formUnion(reservationsByHash[$1] ?? []) }
    }
}
