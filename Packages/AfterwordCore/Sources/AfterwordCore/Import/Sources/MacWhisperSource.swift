#if os(macOS)
import Foundation

/// A read-only MacWhisper snapshot: `main.sqlite` (an `sqlite3 .backup` copy taken with `mode=ro`, so MacWhisper's
/// live database is never touched) and `ExternalMedia/` holding copies of the referenced audio. Build one with
/// `scripts/import-macwhisper-snapshot.sh`.
///
/// Items:
/// - every live MacWhisper session with audio (Voice Memo sessions become `voiceMemos` via `macWhisper`;
///   imported files become `macWhisper`, MP3 podcast episodes are flagged and skipped by default);
/// - Voice Memos MacWhisper stores without a session ("store-only" memos).
/// The second copy MacWhisper keeps of each session's Voice Memo audio is skipped as a source duplicate.
public struct MacWhisperSource: ImportSourceReader {
    public let descriptor: ImportSourceDescriptor

    public init(snapshotDirectory: URL) {
        self.descriptor = ImportSourceDescriptor(kind: .macWhisper, path: snapshotDirectory.path)
    }

    var databaseURL: URL { URL(fileURLWithPath: descriptor.path).appendingPathComponent("main.sqlite") }
    var mediaDirectory: URL { URL(fileURLWithPath: descriptor.path).appendingPathComponent("ExternalMedia", isDirectory: true) }

    struct Session {
        let id: String
        let created: Date?
        let title: String?
        let originalFilename: String?
        let engine: String?
        let model: String?
        let voiceMemoID: String?
        let deleted: Bool
        let transient: Bool
        let startOffsetMs: Int
        let language: String?
        let completedAt: Date?
    }

    func open() throws -> SQLiteReader {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            throw ImportSourceError.notFound("MacWhisper snapshot")
        }
        return try SQLiteReader(path: databaseURL.path)
    }

    func sessions(_ db: SQLiteReader) throws -> [Session] {
        let columns = db.columns(of: "session")
        func col(_ name: String) -> String { columns.contains(name) ? "\"\(name)\"" : "NULL" }
        let rows = try db.query("""
            SELECT id, dateCreated, \(col("userChosenTitle")) AS userTitle, \(col("aiTitle")) AS aiTitle,
                   \(col("originalFilename")) AS originalFilename, \(col("originalExtension")) AS originalExtension,
                   \(col("modelEngine")) AS engine, \(col("modelIdentifer")) AS model, \(col("voiceMemoID")) AS voiceMemoID,
                   \(col("dateDeleted")) AS dateDeleted, \(col("isTransient")) AS isTransient,
                   \(col("startTimeOffset")) AS startTimeOffset, \(col("detectedLanguage")) AS detectedLanguage,
                   \(col("modelInputLanguage")) AS inputLanguage, \(col("dateRetranscribed")) AS retranscribed,
                   \(col("dateUpdated")) AS updated
            FROM session
            """)
        return rows.compactMap { row in
            guard let id = row["id"]?.uuidString else { return nil }
            let filename: String? = {
                guard let base = row["originalFilename"]?.string, !base.isEmpty else { return nil }
                if let ext = row["originalExtension"]?.string, !ext.isEmpty, !base.lowercased().hasSuffix("." + ext.lowercased()) {
                    return "\(base).\(ext)"
                }
                return base
            }()
            let title = [row["userTitle"]?.string, row["aiTitle"]?.string]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            return Session(
                id: id,
                created: SQLiteReader.date(row["dateCreated"]),
                title: title,
                originalFilename: filename,
                engine: row["engine"]?.string,
                model: row["model"]?.string,
                voiceMemoID: row["voiceMemoID"].flatMap { $0.isNull ? nil : $0.uuidString },
                deleted: !(row["dateDeleted"]?.isNull ?? true),
                transient: row["isTransient"]?.bool ?? false,
                startOffsetMs: Int(((row["startTimeOffset"]?.double ?? 0) * 1_000).rounded()),
                language: row["detectedLanguage"]?.string ?? row["inputLanguage"]?.string,
                completedAt: SQLiteReader.date(row["retranscribed"]) ?? SQLiteReader.date(row["updated"]) ?? SQLiteReader.date(row["dateCreated"])
            )
        }
    }

    /// Maps MacWhisper's engine/model to an imported engine ID, e.g. `imported.macwhisper.parakeet-v3`.
    static func engineID(engine: String?, model: String?) -> String {
        let raw = (model ?? engine ?? "unknown").lowercased()
        let short: String
        if raw.contains("parakeet-v3") || raw.contains("parakeet_v3") { short = "parakeet-v3" }
        else if raw.contains("parakeet-v2") || raw.contains("parakeet_v2") { short = "parakeet-v2" }
        else if raw.contains("whisper-large-v3") || raw.contains("whisper_large_v3") || raw.contains("large-v3") { short = "whisper-large-v3" }
        else { short = raw.replacingOccurrences(of: "openai_", with: "").replacingOccurrences(of: "nvidia_", with: "") }
        return ImportedTranscriptEngine.engineID(source: .macWhisper, engine: short)
    }

    public func candidates() throws -> [ImportCandidate] {
        let db = try open()
        let sessionList = try sessions(db)
        let media = try db.query("SELECT sessionID, voiceMemoID, filename, type FROM mediafile")
        var sessionFile: [String: String] = [:]
        var memoFile: [String: String] = [:]
        for row in media {
            guard let filename = row["filename"]?.string else { continue }
            let type = row["type"]?.string ?? "original"
            guard type == "original" else { continue }
            if let session = row["sessionID"].flatMap({ $0.isNull ? nil : $0.uuidString }) {
                sessionFile[session] = sessionFile[session] ?? filename
            } else if let memo = row["voiceMemoID"].flatMap({ $0.isNull ? nil : $0.uuidString }) {
                memoFile[memo] = memoFile[memo] ?? filename
            }
        }
        struct Memo { let created: Date?; let title: String?; let deleted: Bool }
        var memos: [String: Memo] = [:]
        if db.tableExists("voicememos") {
            for row in try db.query("SELECT id, dateCreated, title, dateDeleted FROM voicememos") {
                guard let id = row["id"]?.uuidString else { continue }
                memos[id] = Memo(
                    created: SQLiteReader.date(row["dateCreated"]),
                    title: row["title"]?.string,
                    deleted: !(row["dateDeleted"]?.isNull ?? true)
                )
            }
        }
        // Transcript shape per session, counted exactly the way `transcripts(for:)` builds it (non-empty lines,
        // speakers on those lines, named = non-stub speakers with a name), so verification can compare.
        var speakerInfo: [String: (name: String, stub: Bool)] = [:]
        if db.tableExists("speaker") {
            for row in try db.query("SELECT id, name, isStub FROM speaker") {
                if let id = row["id"]?.uuidString { speakerInfo[id] = (row["name"]?.string ?? "", row["isStub"]?.bool ?? true) }
            }
        }
        var shapes: [String: (lines: Int, speakers: Set<String>)] = [:]
        for row in try db.query("SELECT sessionId, text, speakerID FROM transcriptline") {
            guard let id = row["sessionId"]?.uuidString else { continue }
            let text = (row["text"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            var shape = shapes[id] ?? (0, [])
            shape.lines += 1
            if let speaker = row["speakerID"].flatMap({ $0.isNull ? nil : $0.uuidString }) { shape.speakers.insert(speaker) }
            shapes[id] = shape
        }
        func namedCount(_ speakers: Set<String>) -> Int {
            speakers.filter { id in
                guard let info = speakerInfo[id], !info.stub else { return false }
                return !info.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }.count
        }

        var results: [ImportCandidate] = []
        // Voice Memos whose audio a LIVE session holds with byte-identical media (checked by SHA-256 below).
        var liveSessionMediaByMemo: [String: [String]] = [:]
        for session in sessionList.sorted(by: { $0.id < $1.id }) {
            let file = sessionFile[session.id]
            let path = file.map { mediaDirectory.appendingPathComponent($0).path }
            let isMemo = session.voiceMemoID != nil
            if let memo = session.voiceMemoID, !session.deleted, !session.transient,
               let path, FileManager.default.fileExists(atPath: path) {
                liveSessionMediaByMemo[memo, default: []].append(path)
            }
            let memo = session.voiceMemoID.flatMap { memos[$0] }
            var skip: ImportSkipReason?
            if session.deleted || session.transient { skip = .deletedInSource }
            else if path == nil || !FileManager.default.fileExists(atPath: path!) { skip = .missingAudio }

            var dates: [RecordedAtCandidate] = []
            var podcast = false
            if let path, FileManager.default.fileExists(atPath: path) {
                let url = URL(fileURLWithPath: path)
                if MediaInspector.isMP4Family(url), let mvhd = try? MediaInspector.inspectMP4(url, hashPayload: false).creationTime {
                    dates.append(RecordedAtCandidate(date: mvhd, source: .mvhd))
                }
                if url.pathExtension.lowercased() == "mp3", let id3 = MediaInspector.inspectID3(url) {
                    podcast = id3.looksLikePodcastEpisode
                }
            }
            if let memoDate = memo?.created { dates.append(RecordedAtCandidate(date: memoDate, source: .voiceMemos)) }
            if let created = session.created { dates.append(RecordedAtCandidate(date: created, source: .macWhisperSession)) }

            var transcripts: [ImportTranscriptRef] = []
            if let shape = shapes[session.id], shape.lines > 0 {
                transcripts.append(ImportTranscriptRef(
                    engineID: Self.engineID(engine: session.engine, model: session.model),
                    segmentCount: shape.lines,
                    speakerCount: shape.speakers.count,
                    namedSpeakerCount: namedCount(shape.speakers)
                ))
            }
            results.append(ImportCandidate(
                sourceApp: isMemo ? .voiceMemos : .macWhisper,
                via: .macWhisper,
                sourceID: "session:\(session.id)",
                descriptor: descriptor,
                stagedAudioPath: path,
                originalFilename: session.originalFilename ?? file,
                title: session.title ?? memo?.title,
                captureDevice: .unknown,
                dateCandidates: dates,
                localeIdentifier: session.language,
                transcripts: transcripts,
                skipReason: skip,
                podcastLike: podcast
            ))
        }
        // Voice Memos MacWhisper stores itself. A memo is only "the second copy" of a session when a live session holds
        // byte-identical audio; a memo whose session was deleted, lost its media, or holds different bytes is imported
        // from its own copy.
        for (memoID, memo) in memos.sorted(by: { $0.key < $1.key }) {
            let file = memoFile[memoID]
            let path = file.map { mediaDirectory.appendingPathComponent($0).path }
            let hasOwnAudio = path.map { FileManager.default.fileExists(atPath: $0) } ?? false
            var skip: ImportSkipReason?
            if memo.deleted { skip = .deletedInSource }
            else if !hasOwnAudio { skip = .missingAudio }
            else if let ownSHA = try? AudioDigest.sha256Hex(fileURL: URL(fileURLWithPath: path!)),
                    (liveSessionMediaByMemo[memoID] ?? []).contains(where: { (try? AudioDigest.sha256Hex(fileURL: URL(fileURLWithPath: $0))) == ownSHA }) {
                skip = .sourceDuplicateCopy
            }
            var dates: [RecordedAtCandidate] = []
            if skip == nil, let path, MediaInspector.isMP4Family(URL(fileURLWithPath: path)),
               let mvhd = try? MediaInspector.inspectMP4(URL(fileURLWithPath: path), hashPayload: false).creationTime {
                dates.append(RecordedAtCandidate(date: mvhd, source: .mvhd))
            }
            if let created = memo.created { dates.append(RecordedAtCandidate(date: created, source: .voiceMemos)) }
            results.append(ImportCandidate(
                sourceApp: .voiceMemos,
                via: .macWhisper,
                sourceID: "voicememo:\(memoID)",
                descriptor: descriptor,
                stagedAudioPath: skip == .sourceDuplicateCopy ? nil : path,
                originalFilename: file,
                title: memo.title,
                captureDevice: .unknown,
                dateCandidates: dates,
                skipReason: skip
            ))
        }
        return results
    }

    public func transcripts(for candidate: ImportCandidate, recordingID: UUID) throws -> [Transcript] {
        guard candidate.sourceID.hasPrefix("session:") else { return [] }
        let sessionID = String(candidate.sourceID.dropFirst("session:".count))
        let db = try open()
        guard let session = try sessions(db).first(where: { $0.id == sessionID }) else { return [] }
        var speakers: [String: (name: String, stub: Bool)] = [:]
        if db.tableExists("speaker") {
            for row in try db.query("SELECT id, name, isStub FROM speaker") {
                if let id = row["id"]?.uuidString {
                    speakers[id] = (row["name"]?.string ?? "", row["isStub"]?.bool ?? true)
                }
            }
        }
        return try transcriptsFiltered(db: db, session: session, speakers: speakers, recordingID: recordingID)
    }

    private func transcriptsFiltered(
        db: SQLiteReader,
        session: Session,
        speakers: [String: (name: String, stub: Bool)],
        recordingID: UUID
    ) throws -> [Transcript] {
        // `hex(sessionId)` lets SQLite match the 16-byte blob against the session's UUID.
        let hex = session.id.replacingOccurrences(of: "-", with: "").uppercased()
        let rows = try db.query("""
            SELECT start, "end" AS finish, text, speakerID, orderIndex FROM transcriptline
            WHERE hex(sessionId) = ? OR sessionId = ?
            ORDER BY CASE WHEN orderIndex IS NULL THEN 1 ELSE 0 END, orderIndex, start
            """, [hex, session.id])
        guard !rows.isEmpty else { return [] }
        var labels: [String: String] = [:]
        var names: [String: String] = [:]
        var segments: [TranscriptSegment] = []
        for row in rows {
            let text = (row["text"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            var label: String?
            if let speakerID = row["speakerID"].flatMap({ $0.isNull ? nil : $0.uuidString }) {
                if let existing = labels[speakerID] {
                    label = existing
                } else {
                    let raw = "Speaker \(labels.count + 1)"
                    labels[speakerID] = raw
                    label = raw
                    if let info = speakers[speakerID], !info.stub {
                        let name = info.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !name.isEmpty { names[raw] = name }
                    }
                }
            }
            let start = Int(row["start"]?.int ?? 0) + session.startOffsetMs
            let end = Int(row["finish"]?.int ?? 0) + session.startOffsetMs
            segments.append(TranscriptSegment(startMs: start, endMs: end, text: text, speaker: label))
        }
        let locale = session.language.map { $0.count == 2 ? $0 : $0.replacingOccurrences(of: "-", with: "_") } ?? "en"
        return [Transcript(
            recordingId: recordingID,
            engine: Self.engineID(engine: session.engine, model: session.model),
            model: session.model,
            localeIdentifier: locale,
            completedAt: session.completedAt ?? Date(timeIntervalSince1970: 0),
            segments: segments,
            speakerNames: names.isEmpty ? nil : names,
            provenance: TranscriptProvenance(
                importedFrom: .macWhisper,
                originalEngine: session.engine,
                originalModel: session.model,
                quality: .silver
            )
        )]
    }
}
#endif
