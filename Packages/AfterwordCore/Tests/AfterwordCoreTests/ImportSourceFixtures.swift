#if os(macOS)
import AVFoundation
import Foundation
import SQLite3
@testable import AfterwordCore

/// Synthetic sources shaped like the real ones (Just Press Record archive, MacWhisper snapshot, Voice Memos export).
/// All audio is generated; all text is placeholder.
enum ImportSourceFixtures {
    /// Writes `<root>/<relative>.m4a` the way Just Press Record does: AAC in MP4 with an `mvhd` creation time at the
    /// end of the recording (`recordedAt` is the start) and a trailing `JPR2` box of JSON (`srcwatch`, optional
    /// `txscriptv2` words).
    @discardableResult
    static func writeJPR(
        root: URL, relative: String, samples: [Float], watch: Bool, recordedAt: Date,
        words: [(start: Double, duration: Double, text: String)] = []
    ) throws -> URL {
        let url = root.appendingPathComponent(relative + ".m4a")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temp = url.deletingLastPathComponent().appendingPathComponent(".tmp-\(UUID().uuidString).m4a")
        try ImportFixtures.writeM4A(samples, to: temp)
        var rootJSON: [String: Any] = ["_class": "JPRAudioFileUserData", "playcnt": 0, "len": String(Double(samples.count) / 16_000), "srcwatch": watch]
        if !words.isEmpty {
            var text = ""
            var segments: [[String: Any]] = []
            for word in words {
                if !text.isEmpty { text += " " }
                let position = (text as NSString).length
                text += word.text
                segments.append(["_class": "ts", "p": position, "l": (word.text as NSString).length,
                                 "t": String(word.start), "d": String(word.duration)])
            }
            rootJSON["txscriptv2"] = [
                "_class": "JPRTranscript", "li": "en-US", "ld": true, "ev": 0, "fl": 0, "td": "60.0",
                "sd": segments, "tx": ["_data": Data(text.utf8).base64EncodedString()]
            ]
        }
        // Like Just Press Record: `mvhd` is stamped when the file is finalized, at the end of the recording.
        try ImportFixtures.rewrap(temp, to: url, creationTime: recordedAt.addingTimeInterval(Double(samples.count) / 16_000),
                                  jprJSON: ["_root": rootJSON])
        try FileManager.default.removeItem(at: temp)
        return url
    }

    /// A MacWhisper-like snapshot database.
    final class MacWhisperSnapshot {
        let directory: URL
        private var db: OpaquePointer?
        private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

        init(directory: URL) throws {
            self.directory = directory
            try FileManager.default.createDirectory(at: directory.appendingPathComponent("ExternalMedia"), withIntermediateDirectories: true)
            guard sqlite3_open(directory.appendingPathComponent("main.sqlite").path, &db) == SQLITE_OK else { throw ImportSourceError.unreadable("fixture") }
            try exec("""
                CREATE TABLE session (id BLOB PRIMARY KEY, dateCreated DATETIME NOT NULL, dateUpdated DATETIME, userChosenTitle TEXT,
                  aiTitle TEXT, originalFilename TEXT, originalExtension TEXT, modelEngine TEXT, modelIdentifer TEXT, voiceMemoID BLOB,
                  dateDeleted DOUBLE, isTransient BOOLEAN NOT NULL DEFAULT 0, startTimeOffset DOUBLE NOT NULL DEFAULT 0,
                  detectedLanguage TEXT, modelInputLanguage TEXT, dateRetranscribed DATETIME);
                CREATE TABLE mediafile (id BLOB PRIMARY KEY, sessionID BLOB, filename TEXT NOT NULL, type TEXT NOT NULL,
                  dateCreated DATETIME NOT NULL, fileExtension TEXT, voiceMemoID BLOB);
                CREATE TABLE voicememos (id BLOB PRIMARY KEY, dateCreated DATETIME NOT NULL, mediaFileID BLOB, title TEXT, dateDeleted DOUBLE);
                CREATE TABLE speaker (id BLOB PRIMARY KEY, name TEXT NOT NULL, color TEXT, isStub BOOLEAN NOT NULL DEFAULT 0);
                CREATE TABLE transcriptline (id BLOB PRIMARY KEY, dateCreated DATETIME NOT NULL, text TEXT NOT NULL, start INTEGER NOT NULL,
                  "end" INTEGER NOT NULL, isFavorite BOOLEAN NOT NULL DEFAULT 0, sessionId BLOB NOT NULL, speakerID BLOB, wordsJson TEXT,
                  orderIndex INTEGER);
                """)
        }

        deinit { sqlite3_close(db) }

        func exec(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw ImportSourceError.unreadable("fixture sql") }
        }

        static func blob(_ id: UUID) -> Data { withUnsafeBytes(of: id.uuid) { Data($0) } }

        static func dateText(_ date: Date) -> String {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
            return f.string(from: date)
        }

        enum Bind { case blob(Data), text(String), int(Int64), real(Double), null }

        func insert(_ sql: String, _ values: [Bind]) throws {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw ImportSourceError.unreadable("prepare") }
            defer { sqlite3_finalize(statement) }
            for (i, value) in values.enumerated() {
                let index = Int32(i + 1)
                switch value {
                case .blob(let data): _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), transient) }
                case .text(let s): sqlite3_bind_text(statement, index, s, -1, transient)
                case .int(let v): sqlite3_bind_int64(statement, index, v)
                case .real(let v): sqlite3_bind_double(statement, index, v)
                case .null: sqlite3_bind_null(statement, index)
                }
            }
            guard sqlite3_step(statement) == SQLITE_DONE else { throw ImportSourceError.unreadable("insert") }
        }

        /// Adds a session whose audio is a copy of `audio`, returning the session ID.
        @discardableResult
        func addSession(
            audio: URL, created: Date, title: String?, engine: String = "parakeetKitPro", model: String = "nvidia_parakeet-v3",
            voiceMemoID: UUID? = nil, deleted: Bool = false,
            lines: [(start: Int, end: Int, text: String, speaker: UUID?)] = []
        ) throws -> UUID {
            let id = UUID()
            let ext = audio.pathExtension
            let filename = "\(UUID().uuidString)_\(voiceMemoID == nil ? "transcription" : "voicememo")_\(String(format: "%08X", id.hashValue & 0x7FFFFFFF)).\(ext)"
            try FileManager.default.copyItem(at: audio, to: directory.appendingPathComponent("ExternalMedia").appendingPathComponent(filename))
            try insert("""
                INSERT INTO session (id, dateCreated, userChosenTitle, originalFilename, originalExtension, modelEngine, modelIdentifer, voiceMemoID, dateDeleted)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [.blob(Self.blob(id)), .text(Self.dateText(created)), title.map { .text($0) } ?? .null,
                      .text("original-name"), .text(ext), .text(engine), .text(model),
                      voiceMemoID.map { .blob(Self.blob($0)) } ?? .null, deleted ? .real(created.timeIntervalSince1970) : .null])
            try insert("INSERT INTO mediafile (id, sessionID, filename, type, dateCreated, fileExtension) VALUES (?, ?, ?, 'original', ?, ?)",
                       [.blob(Self.blob(UUID())), .blob(Self.blob(id)), .text(filename), .text(Self.dateText(created)), .text(ext)])
            for (n, line) in lines.enumerated() {
                try insert("INSERT INTO transcriptline (id, dateCreated, text, start, \"end\", sessionId, speakerID, orderIndex) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                           [.blob(Self.blob(UUID())), .text(Self.dateText(created)), .text(line.text), .int(Int64(line.start)),
                            .int(Int64(line.end)), .blob(Self.blob(id)), line.speaker.map { .blob(Self.blob($0)) } ?? .null, .int(Int64(n))])
            }
            return id
        }

        /// Adds a Voice Memo row plus MacWhisper's own (second) copy of its audio.
        func addVoiceMemo(id: UUID, audio: URL, created: Date, title: String) throws {
            let filename = "\(UUID().uuidString)_voicememo_0000ABCD.\(audio.pathExtension)"
            try FileManager.default.copyItem(at: audio, to: directory.appendingPathComponent("ExternalMedia").appendingPathComponent(filename))
            let mediaID = UUID()
            try insert("INSERT INTO mediafile (id, voiceMemoID, filename, type, dateCreated, fileExtension) VALUES (?, ?, ?, 'original', ?, ?)",
                       [.blob(Self.blob(mediaID)), .blob(Self.blob(id)), .text(filename), .text(Self.dateText(created)), .text(audio.pathExtension)])
            try insert("INSERT INTO voicememos (id, dateCreated, mediaFileID, title) VALUES (?, ?, ?, ?)",
                       [.blob(Self.blob(id)), .text(Self.dateText(created)), .blob(Self.blob(mediaID)), .text(title)])
        }

        func addSpeaker(name: String, stub: Bool) throws -> UUID {
            let id = UUID()
            try insert("INSERT INTO speaker (id, name, isStub) VALUES (?, ?, ?)", [.blob(Self.blob(id)), .text(name), .int(stub ? 1 : 0)])
            return id
        }

        /// A fake downloaded podcast episode: an ID3v2.3 tag with show/episode frames (no decodable audio needed —
        /// podcasts are skipped before analysis).
        func addPodcastSession(created: Date) throws {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("podcast-\(UUID().uuidString).mp3")
            var frames = Data()
            for (id, body) in [("TIT2", "Episode"), ("TALB", "Show"), ("TCON", "Podcast"), ("TYER", "2026")] {
                var frame = Data(id.utf8)
                let payload = Data([0]) + Data(body.utf8)
                var size = UInt32(payload.count).bigEndian
                withUnsafeBytes(of: &size) { frame.append(contentsOf: $0) }
                frame.append(contentsOf: [0, 0])
                frame.append(payload)
                frames.append(frame)
            }
            let n = frames.count
            var header = Data("ID3".utf8) + Data([3, 0, 0])
            header.append(contentsOf: [UInt8((n >> 21) & 0x7F), UInt8((n >> 14) & 0x7F), UInt8((n >> 7) & 0x7F), UInt8(n & 0x7F)])
            try (header + frames + Data(repeating: 0xFF, count: 4_096)).write(to: url)
            try addSession(audio: url, created: created, title: "Episode")
            try FileManager.default.removeItem(at: url)
        }
    }
}
#endif
