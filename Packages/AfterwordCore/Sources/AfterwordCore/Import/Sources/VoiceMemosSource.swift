#if os(macOS)
import Foundation

/// Apple Voice Memos: either the library folder (`~/Library/Group Containers/group.com.apple.VoiceMemos.shared/
/// Recordings`, which macOS privacy protection guards — the importer reports "needs Full Disk Access or an export
/// folder" instead of hanging) or a folder of exported `.m4a` files.
///
/// The library database is copied into staging first and read from the copy; the Voice Memos library itself is only
/// ever listed and read.
public struct VoiceMemosSource: ImportSourceReader {
    public let descriptor: ImportSourceDescriptor
    let stagingDirectory: URL

    public static var defaultLibraryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings", isDirectory: true)
    }

    public init(path: URL, stagingDirectory: URL) {
        self.descriptor = ImportSourceDescriptor(kind: .voiceMemos, path: path.path)
        self.stagingDirectory = stagingDirectory
    }

    static let audioExtensions: Set<String> = ["m4a", "qta", "aac", "caf"]

    public func candidates() throws -> [ImportCandidate] {
        let root = URL(fileURLWithPath: descriptor.path)
        let entries = try ImportSourceSupport.listDirectory(root, what: "Voice Memos")
        let names = Set(entries.map(\.lastPathComponent))
        if names.contains("CloudRecordings.db") {
            return try libraryCandidates(root: root)
        }
        return entries
            .filter { Self.audioExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { exportCandidate($0) }
    }

    func exportCandidate(_ file: URL) -> ImportCandidate {
        var dates: [RecordedAtCandidate] = []
        if MediaInspector.isMP4Family(file), let mvhd = try? MediaInspector.inspectMP4(file, hashPayload: false).creationTime {
            dates.append(RecordedAtCandidate(date: mvhd, source: .mvhd))
        }
        if let created = try? file.resourceValues(forKeys: [.creationDateKey]).creationDate {
            dates.append(RecordedAtCandidate(date: created, source: .fileDate))
        }
        // Keyed by content, not by name: exports from different folders often share names ("New Recording.m4a"), and
        // the permanent ledger never stores file names.
        let contentKey = (try? AudioDigest.sha256Hex(fileURL: file)).map { String($0.prefix(32)) }
            ?? String(AudioDigest.sha256Hex(data: Data(file.path.utf8)).prefix(32))
        return ImportCandidate(
            sourceApp: .voiceMemos,
            sourceID: "file:\(contentKey)",
            descriptor: descriptor,
            stagedAudioPath: file.path,
            originalFilename: file.lastPathComponent,
            title: file.deletingPathExtension().lastPathComponent,
            dateCandidates: dates
        )
    }

    func libraryCandidates(root: URL) throws -> [ImportCandidate] {
        // Copy the database (and its WAL) so SQLite never writes next to the live library.
        let snapshot = stagingDirectory.appendingPathComponent("voicememos-db", isDirectory: true)
        try? FileManager.default.removeItem(at: snapshot)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        for suffix in ["", "-wal", "-shm"] {
            let source = root.appendingPathComponent("CloudRecordings.db\(suffix)")
            if FileManager.default.fileExists(atPath: source.path) {
                try ImportSourceSupport.withTimeout(30, what: "Voice Memos") {
                    try FileManager.default.copyItem(at: source, to: snapshot.appendingPathComponent("CloudRecordings.db\(suffix)"))
                }
            }
        }
        let db = try SQLiteReader(path: snapshot.appendingPathComponent("CloudRecordings.db").path, immutable: false)
        guard db.tableExists("ZCLOUDRECORDING") else { throw ImportSourceError.unreadable("Voice Memos database") }
        let columns = db.columns(of: "ZCLOUDRECORDING")
        func col(_ name: String) -> String { columns.contains(name) ? name : "NULL" }
        let rows = try db.query("""
            SELECT \(col("ZUNIQUEID")) AS uid, \(col("ZPATH")) AS path, \(col("ZDATE")) AS date,
                   \(col("ZCUSTOMLABEL")) AS label, \(col("ZENCRYPTEDTITLE")) AS etitle,
                   \(col("ZEVICTIONDATE")) AS evicted, \(col("ZFLAGS")) AS flags
            FROM ZCLOUDRECORDING
            """)
        var results: [ImportCandidate] = []
        for row in rows {
            guard let relative = row["path"]?.string, !relative.isEmpty else { continue }
            let file = root.appendingPathComponent((relative as NSString).lastPathComponent)
            // Voice Memos' unique ID; never the file name (the permanent ledger stores no names).
            let uid = row["uid"]?.string.flatMap { $0.isEmpty ? nil : $0 }
                ?? "path:\(AudioDigest.sha256Hex(data: Data(relative.utf8)).prefix(32))"
            var dates: [RecordedAtCandidate] = []
            if let seconds = row["date"]?.double {
                // Core Data timestamps count from 2001-01-01.
                dates.append(RecordedAtCandidate(date: Date(timeIntervalSinceReferenceDate: seconds), source: .voiceMemos))
            }
            var skip: ImportSkipReason?
            if !(row["evicted"]?.isNull ?? true) { skip = .deletedInSource }
            else if !FileManager.default.fileExists(atPath: file.path) { skip = .missingAudio }
            if skip == nil, MediaInspector.isMP4Family(file),
               let mvhd = try? MediaInspector.inspectMP4(file, hashPayload: false).creationTime {
                dates.append(RecordedAtCandidate(date: mvhd, source: .mvhd))
            }
            let title = [row["label"]?.string, row["etitle"]?.string]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            results.append(ImportCandidate(
                sourceApp: .voiceMemos,
                sourceID: uid,
                descriptor: descriptor,
                stagedAudioPath: skip == nil ? file.path : nil,
                originalFilename: file.lastPathComponent,
                title: title,
                dateCandidates: dates,
                skipReason: skip
            ))
        }
        return results.sorted { $0.sourceKey < $1.sourceKey }
    }

    public func transcripts(for candidate: ImportCandidate, recordingID: UUID) throws -> [Transcript] {
        []
    }
}
#endif
