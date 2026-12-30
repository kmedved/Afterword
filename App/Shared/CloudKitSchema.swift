#if os(iOS) || os(macOS)
import AfterwordCore
import CloudKit
import Foundation
import zlib

/// The record schema of the user's private CloudKit database (`CloudZone`):
/// - `Library` zone: `Recording` (`rec-<uuid>`), per-engine `Transcript` (`tx-<uuid>-<engineKey>`), per-preset AI
///   `Summary` (`sum-<uuid>-<preset>`, text only),
///   and small per-entry dictation dictionary/profile records (`DictationTerm`, `DictationReplacement`,
///   `DictationProfile` — never carrying audio assets, preserving Invariant #3). `CloudSyncEngine.swift` holds the
///   zone's two others, `DictationProjectSymbols` and `DictationCloudSettings`; `NotesCloudSync.swift` its `Note`
///   (`note-<uuid>`, with the text and its earlier versions) and `NoteTopic` (`topic-<uuid>`).
/// - `Audio` zone: immutable `AudioFile` (`audio-<uuid>`) carrying the audio `CKAsset`, and `NoteAttachment`
///   (`natt-<uuid>`), any file attached to a note
/// - `Private` and `PrivateAssets` zones: the Private section, sealed (`PrivateCloudSync.swift`)
extension CloudFieldUpdate {
    /// nil: leave the field alone; `.some(nil)`: clear it; `.some(value)`: write it.
    func resolved(_ encode: (Value) -> __CKRecordObjCValue?) -> __CKRecordObjCValue?? {
        switch self {
        case .keep: return nil
        case .set(let value): return .some(encode(value))
        case .clear: return .some(nil)
        }
    }
}

extension CloudZone {
    var id: CKRecordZone.ID { CKRecordZone.ID(zoneName: rawValue) }

    init?(_ id: CKRecordZone.ID) {
        guard id == CKRecordZone.ID(zoneName: id.zoneName) else { return nil }
        self.init(rawValue: id.zoneName)
    }
}

enum CloudKitSchema {
    static let libraryZoneID = CloudZone.library.id
    static let audioZoneID = CloudZone.audio.id

    enum NoteRecord: Hashable, Sendable {
        case note(UUID)
        case topic(UUID)
        case attachment(UUID)
    }

    enum RecordKind: Equatable, Hashable, Sendable {
        case recording(UUID)
        case audio(UUID)
        case transcript(recordingID: UUID, engineKey: String)
        case summary(recordingID: UUID, preset: SummaryPreset)
        /// A `DictationSyncLedger` entry, by record name.
        case dictation(String)
        /// Notes, their topics and their attached files (`NotesCloudSync.swift`).
        case notes(NoteRecord)
        /// Anything in the Private section.
        case privateItem(PrivateItem)

        private static let dictationTypes = ["dterm-": "DictationTerm", "drep-": "DictationReplacement", "dprof-": "DictationProfile"]

        var recordType: String {
            switch self {
            case .recording: return "Recording"
            case .audio: return "AudioFile"
            case .transcript: return "Transcript"
            case .summary: return "Summary"
            case .dictation(let name): return Self.dictationTypes.first { name.hasPrefix($0.key) }?.value ?? ""
            case .notes(.note): return "Note"
            case .notes(.topic): return "NoteTopic"
            case .notes(.attachment): return "NoteAttachment"
            case .privateItem(let item): return item.isAsset ? "PrivateAsset" : "PrivateItem"
            }
        }

        var recordingID: UUID? {
            switch self {
            case .recording(let id), .audio(let id), .transcript(let id, _), .summary(let id, _):
                return id
            case .dictation, .notes, .privateItem:
                return nil
            }
        }

        var recordID: CKRecord.ID {
            switch self {
            case .recording(let id):
                return CKRecord.ID(recordName: "rec-\(id.uuidString.lowercased())", zoneID: libraryZoneID)
            case .audio(let id):
                return CKRecord.ID(recordName: "audio-\(id.uuidString.lowercased())", zoneID: audioZoneID)
            case .transcript(let id, let engineKey):
                let safeEngine = RecordingStoreLayout.sanitizeEngineKey(engineKey)
                return CKRecord.ID(recordName: "tx-\(id.uuidString.lowercased())-\(safeEngine)", zoneID: libraryZoneID)
            case .summary(let id, let preset):
                return CKRecord.ID(recordName: "sum-\(id.uuidString.lowercased())-\(preset.rawValue)", zoneID: libraryZoneID)
            case .dictation(let name):
                return CKRecord.ID(recordName: name, zoneID: libraryZoneID)
            case .notes(.note(let id)):
                return CKRecord.ID(recordName: "note-\(id.uuidString.lowercased())", zoneID: libraryZoneID)
            case .notes(.topic(let id)):
                return CKRecord.ID(recordName: "topic-\(id.uuidString.lowercased())", zoneID: libraryZoneID)
            case .notes(.attachment(let id)):
                return CKRecord.ID(recordName: "natt-\(id.uuidString.lowercased())", zoneID: audioZoneID)
            case .privateItem(let item):
                return CKRecord.ID(recordName: item.name, zoneID: (item.isAsset ? CloudZone.privateAssets : .privateItems).id)
            }
        }

        init?(recordID: CKRecord.ID) {
            let name = recordID.recordName
            if CloudZone(recordID.zoneID)?.isPrivate == true {
                guard let item = PrivateItem(name: name), Self.privateItem(item).recordID == recordID else { return nil }
                self = .privateItem(item)
                return
            }
            func id(after prefix: String) -> UUID? {
                name.hasPrefix(prefix) ? UUID(uuidString: String(name.dropFirst(prefix.count).prefix(36))) : nil
            }
            let kind: RecordKind?
            if let recording = id(after: "rec-") {
                kind = .recording(recording)
            } else if let recording = id(after: "audio-") {
                kind = .audio(recording)
            } else if let recording = id(after: "tx-") {
                kind = .transcript(recordingID: recording, engineKey: String(name.dropFirst(40)))
            } else if let recording = id(after: "sum-"), let preset = SummaryPreset(rawValue: String(name.dropFirst(41))) {
                // A preset this build doesn't know (added later) is left alone.
                kind = .summary(recordingID: recording, preset: preset)
            } else if Self.dictationTypes.keys.contains(where: { name.hasPrefix($0) && name.count > $0.count }) {
                kind = .dictation(name)
            } else if let note = id(after: "note-") {
                kind = .notes(.note(note))
            } else if let topic = id(after: "topic-") {
                kind = .notes(.topic(topic))
            } else if let attachment = id(after: "natt-") {
                kind = .notes(.attachment(attachment))
            } else {
                kind = nil
            }
            // Only the exact spelling this app writes, in the zone it writes it to.
            guard let kind, kind.recordID == recordID, name != "tx-", !name.hasSuffix("-") else { return nil }
            self = kind
        }
    }

    enum SchemaError: Error, LocalizedError {
        case invalidRecord(String)
        case missingAsset
        case gzipFailure

        var errorDescription: String? {
            switch self {
            case .invalidRecord(let name): return "Malformed CloudKit record: \(name)"
            case .missingAsset: return "CloudKit record is missing its CKAsset payload."
            case .gzipFailure: return "Failed compressing or decompressing transcript JSON."
            }
        }
    }

    /// Populates a new or existing `Recording` CKRecord (preserving server change tags when updating).
    static func apply(manifest: RecordingManifest, to existing: CKRecord? = nil) -> CKRecord {
        let record = existing ?? CKRecord(
            recordType: "Recording",
            recordID: RecordKind.recording(manifest.id).recordID
        )
        record["createdAt"] = manifest.createdAt
        record["sourceDevice"] = manifest.sourceDevice.rawValue
        record["audioFilename"] = manifest.audioFilename
        record["durationMs"] = manifest.durationMs
        record["audioByteCount"] = manifest.audioByteCount
        record["audioSHA256"] = manifest.audioSHA256
        record["localeIdentifier"] = manifest.localeIdentifier
        record["endReason"] = manifest.endReason.rawValue
        record["continuationOf"] = manifest.continuationOf?.uuidString
        record["title"] = manifest.title
        record["titleModifiedAt"] = manifest.titleModifiedAt
        record["trashedAt"] = manifest.trashedAt
        record["trashedModifiedAt"] = manifest.trashedModifiedAt
        record["deletedAt"] = manifest.deletedAt
        // Manifest v3 (all optional; older builds ignore these fields and keep them when they re-save the record,
        // because they only ever update the fields they know on the cached server record). A field the local
        // manifest merely lacks (e.g. rewritten by a pre-v3 build) is left alone, never written as nil.
        let v3 = ManifestV3CloudUpdates.updates(for: manifest, storedTagsModifiedAt: record["tagsModifiedAt"] as? Date)
        if let value = v3.origin.resolved({ encodeJSONField($0) as NSString? }) { record["originJSON"] = value }
        if let value = v3.recordedAt.resolved({ encodeJSONField($0) as NSString? }) { record["recordedAtJSON"] = value }
        if let value = v3.tags.resolved({ $0 as NSArray }) { record["tags"] = value }
        if let value = v3.tagsModifiedAt.resolved({ $0 as NSDate }) { record["tagsModifiedAt"] = value }
        if let value = v3.testing.resolved({ NSNumber(value: $0 ? 1 : 0) }) { record["testing"] = value }
        if let value = v3.testingModifiedAt.resolved({ $0 as NSDate }) { record["testingModifiedAt"] = value }
        if let value = v3.captureGroupID.resolved({ $0.uuidString as NSString }) { record["captureGroupID"] = value }
        if let value = v3.audioLayout.resolved({ $0.rawValue as NSString }) { record["audioLayout"] = value }
        if let value = v3.callApp.resolved({ $0 as NSString }) { record["callApp"] = value }
        return record
    }

    private static func encodeJSONField<T: Encodable>(_ value: T?) -> String? {
        guard let value, let data = try? AfterwordJSONCoding.makeEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func decodeJSONField<T: Decodable>(_ type: T.Type, _ value: Any?) -> T? {
        guard let string = value as? String, !string.isEmpty else { return nil }
        return try? AfterwordJSONCoding.makeDecoder().decode(type, from: Data(string.utf8))
    }

    static func decodeManifest(from record: CKRecord) throws -> RecordingManifest {
        guard record.recordType == "Recording",
              case .recording(let id) = RecordKind(recordID: record.recordID),
              let createdAt = record["createdAt"] as? Date,
              let source = (record["sourceDevice"] as? String).flatMap(SourceDevice.init(rawValue:)),
              let reason = (record["endReason"] as? String).flatMap(RecordingEndReason.init(rawValue:)) else {
            throw SchemaError.invalidRecord(record.recordID.recordName)
        }

        let manifest = RecordingManifest(
            id: id,
            createdAt: createdAt,
            sourceDevice: source,
            audioFilename: record["audioFilename"] as? String ?? "",
            durationMs: record["durationMs"] as? Int ?? 0,
            audioByteCount: record["audioByteCount"] as? Int64 ?? 0,
            audioSHA256: record["audioSHA256"] as? String ?? "",
            localeIdentifier: record["localeIdentifier"] as? String,
            endReason: reason,
            continuationOf: (record["continuationOf"] as? String).flatMap(UUID.init(uuidString:)),
            title: record["title"] as? String,
            titleModifiedAt: record["titleModifiedAt"] as? Date,
            trashedAt: record["trashedAt"] as? Date,
            trashedModifiedAt: record["trashedModifiedAt"] as? Date,
            deletedAt: record["deletedAt"] as? Date,
            origin: decodeJSONField(RecordingOrigin.self, record["originJSON"]),
            recordedAt: decodeJSONField(RecordedAtEvidence.self, record["recordedAtJSON"]),
            tags: record["tags"] as? [String],
            tagsModifiedAt: record["tagsModifiedAt"] as? Date,
            testing: (record["testing"] as? NSNumber).map { $0.intValue != 0 },
            testingModifiedAt: record["testingModifiedAt"] as? Date,
            captureGroupID: (record["captureGroupID"] as? String).flatMap(UUID.init(uuidString:)),
            audioLayout: (record["audioLayout"] as? String).map(RecordingAudioLayout.init(rawValue:)),
            callApp: record["callApp"] as? String
        )

        if !manifest.isTombstoned {
            guard manifest.hasSafeAudioFilename,
                  AudioDigest.isValidSHA256Hex(manifest.audioSHA256),
                  manifest.audioByteCount > 0 else {
                throw SchemaError.invalidRecord(record.recordID.recordName)
            }
        }
        return manifest
    }

    static func makeAudioRecord(manifest: RecordingManifest, audioFileURL: URL) -> CKRecord {
        let record = CKRecord(
            recordType: "AudioFile",
            recordID: RecordKind.audio(manifest.id).recordID
        )
        record["audioSHA256"] = manifest.audioSHA256
        record["file"] = CKAsset(fileURL: audioFileURL)
        return record
    }

    static func makeTranscriptRecord(
        transcript: Transcript,
        assetStagingURL: URL,
        existing: CKRecord? = nil
    ) throws -> CKRecord {
        let encoded = try AfterwordJSONCoding.makeEncoder().encode(transcript)
        let compressed = try gzip(encoded)
        try compressed.write(to: assetStagingURL, options: .atomic)

        let record = existing ?? CKRecord(
            recordType: "Transcript",
            recordID: RecordKind.transcript(recordingID: transcript.recordingId, engineKey: transcript.engine).recordID
        )
        record["recording"] = CKRecord.Reference(
            recordID: RecordKind.recording(transcript.recordingId).recordID,
            action: .deleteSelf
        )
        record["engine"] = transcript.engine
        // Marked for a live preview, so `transcriptGrade(of:)` sees it without a field of its own.
        record["model"] = TranscriptModelQuality.grade(
            model: transcript.model, audioLayout: nil, isLivePreview: transcript.isLivePreview
        )
        record["audioLayout"] = transcript.audioLayout?.rawValue
        record["localeIdentifier"] = transcript.localeIdentifier
        record["completedAt"] = transcript.completedAt
        record["file"] = CKAsset(fileURL: assetStagingURL)
        return record
    }

    /// The fields `transcriptGrade(of:)` reads.
    static let transcriptGradeKeys = ["model", "audioLayout"]

    /// `Transcript.grade` of the transcript in `record`, without opening its file.
    static func transcriptGrade(of record: CKRecord) -> String? {
        TranscriptModelQuality.grade(
            model: record["model"] as? String,
            audioLayout: (record["audioLayout"] as? String).map(RecordingAudioLayout.init(rawValue:))
        )
    }

    static func decodeTranscript(from assetFileURL: URL, expectedRecordingID: UUID) throws -> Transcript {
        let compressed = try Data(contentsOf: assetFileURL)
        let raw = try gunzip(compressed)
        let transcript = try AfterwordJSONCoding.makeDecoder().decode(Transcript.self, from: raw)
        guard transcript.recordingId == expectedRecordingID else {
            throw SchemaError.invalidRecord(assetFileURL.lastPathComponent)
        }
        return transcript
    }

    // MARK: - Summaries (Library Zone Only, text only)

    /// A summary is a few KB of text, so its JSON travels in a string field, not an asset.
    static func makeSummaryRecord(summary: RecordingSummary, existing: CKRecord? = nil) throws -> CKRecord {
        let kind = RecordKind.summary(recordingID: summary.recordingId, preset: summary.preset)
        let record = existing ?? CKRecord(recordType: kind.recordType, recordID: kind.recordID)
        record["recording"] = CKRecord.Reference(
            recordID: RecordKind.recording(summary.recordingId).recordID,
            action: .deleteSelf
        )
        record["preset"] = summary.preset.rawValue
        record["generatedAt"] = summary.generatedAt
        record["summaryJSON"] = String(decoding: try AfterwordJSONCoding.makeEncoder().encode(summary), as: UTF8.self)
        return record
    }

    static func decodeSummary(from record: CKRecord) throws -> RecordingSummary {
        guard case .summary(let id, let preset) = RecordKind(recordID: record.recordID),
              let json = record["summaryJSON"] as? String else {
            throw SchemaError.invalidRecord(record.recordID.recordName)
        }
        let summary = try AfterwordJSONCoding.makeDecoder().decode(RecordingSummary.self, from: Data(json.utf8))
        guard summary.recordingId == id, summary.preset == preset else {
            throw SchemaError.invalidRecord(record.recordID.recordName)
        }
        return summary
    }

    // MARK: - Dictation Dictionary & App Profiles (Library Zone Only)

    static func apply(dictation entry: SyncedDictationEntry, to existing: CKRecord? = nil) -> CKRecord {
        let kind = RecordKind.dictation(entry.id)
        let record = existing ?? CKRecord(recordType: kind.recordType, recordID: kind.recordID)
        switch entry.value {
        case .term(let term): record["term"] = term
        case .replacement(let from, let to): (record["from"], record["to"]) = (from, to)
        case .profile(let bundleID, let profile): (record["bundleID"], record["profileJSON"]) = (bundleID, encodeJSONField(profile))
        case nil:
            // Overwrite what the record said: the cached copy `existing` holds only system fields, so the server would
            // keep the deleted entry's text otherwise.
            switch kind.recordType {
            case "DictationTerm": record["term"] = ""
            case "DictationReplacement": (record["from"], record["to"]) = ("", "")
            default:
                if let bundleID = entry.bundleID { record["bundleID"] = bundleID }
                record["profileJSON"] = nil
            }
        }
        record["modifiedAt"] = entry.modifiedAt
        record["deletedAt"] = entry.value == nil ? entry.modifiedAt : nil
        return record
    }

    static func decodeDictation(from record: CKRecord) throws -> SyncedDictationEntry {
        guard case .dictation(let name)? = RecordKind(recordID: record.recordID),
              let modifiedAt = record["modifiedAt"] as? Date else {
            throw SchemaError.invalidRecord(record.recordID.recordName)
        }
        var value: DictationValue?
        if record["deletedAt"] == nil {
            if let term = record["term"] as? String {
                value = .term(term)
            } else if let from = record["from"] as? String {
                value = .replacement(from: from, to: record["to"] as? String ?? "")
            } else if let bundleID = record["bundleID"] as? String,
                      let profile = decodeJSONField(DictationAppProfile.self, record["profileJSON"]) {
                value = .profile(bundleID: bundleID, profile)
            }
        }
        return SyncedDictationEntry(id: name, value: value, modifiedAt: modifiedAt, bundleID: record["bundleID"] as? String)
    }

    // MARK: - Gzip

    private static func checksum(_ data: Data) -> UInt32 {
        UInt32(data.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count)) })
    }

    static func gzip(_ data: Data) throws -> Data {
        var out = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0x13])
        out += try (data as NSData).compressed(using: .zlib)
        for value in [checksum(data), UInt32(data.count)] { withUnsafeBytes(of: value.littleEndian) { out += Data($0) } }
        return out
    }

    /// Reads what `gzip` writes, here and in older builds: a plain 10-byte header, raw deflate, an 8-byte trailer. A
    /// damaged file is malformed (its record is dropped), never a passing disk error (which would be retried forever).
    static func gunzip(_ data: Data) throws -> Data {
        guard data.count > 18, data.starts(with: [0x1f, 0x8b, 8, 0]),
              let raw = try? (data.dropFirst(10).dropLast(8) as NSData).decompressed(using: .zlib) as Data,
              withUnsafeBytes(of: checksum(raw).littleEndian, { data.suffix(8).prefix(4).elementsEqual($0) }) else {
            throw SchemaError.gzipFailure
        }
        return raw
    }
}
#endif
