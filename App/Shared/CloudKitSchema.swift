#if os(iOS) || os(macOS)
import AfterwordCore
import CloudKit
import Foundation
import zlib

/// Two-zone Private CloudKit record schema:
/// - `Library` zone: `Recording` (`rec-<uuid>`), per-engine `Transcript` (`tx-<uuid>-<engineKey>`),
///   and small per-entry dictation dictionary/profile records (`DictationTerm`, `DictationReplacement`,
///   `DictationProfile` — never carrying audio assets, preserving Invariant #3).
/// - `Audio` zone: immutable `AudioFile` (`audio-<uuid>`) carrying the audio `CKAsset`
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

enum CloudKitSchema {
    static let libraryZoneID = CKRecordZone.ID(zoneName: "Library")
    static let audioZoneID = CKRecordZone.ID(zoneName: "Audio")

    enum RecordKind: Equatable, Hashable, Sendable {
        case recording(UUID)
        case audio(UUID)
        case transcript(recordingID: UUID, engineKey: String)
        case dictationTerm(String)
        case dictationReplacement(UUID)
        case dictationProfile(String)

        var recordType: String {
            switch self {
            case .recording: return "Recording"
            case .audio: return "AudioFile"
            case .transcript: return "Transcript"
            case .dictationTerm: return "DictationTerm"
            case .dictationReplacement: return "DictationReplacement"
            case .dictationProfile: return "DictationProfile"
            }
        }

        var recordingID: UUID? {
            switch self {
            case .recording(let id), .audio(let id), .transcript(let id, _):
                return id
            case .dictationTerm, .dictationReplacement, .dictationProfile:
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
            case .dictationTerm(let key):
                return CKRecord.ID(recordName: key, zoneID: libraryZoneID)
            case .dictationReplacement(let id):
                return CKRecord.ID(recordName: "drep-\(id.uuidString.lowercased())", zoneID: libraryZoneID)
            case .dictationProfile(let key):
                return CKRecord.ID(recordName: key, zoneID: libraryZoneID)
            }
        }

        init?(recordID: CKRecord.ID) {
            let name = recordID.recordName
            if recordID.zoneID == libraryZoneID, name.hasPrefix("rec-") {
                let raw = String(name.dropFirst(4))
                guard let uuid = UUID(uuidString: raw),
                      name == "rec-\(uuid.uuidString.lowercased())" else { return nil }
                self = .recording(uuid)
            } else if recordID.zoneID == audioZoneID, name.hasPrefix("audio-") {
                let raw = String(name.dropFirst(6))
                guard let uuid = UUID(uuidString: raw),
                      name == "audio-\(uuid.uuidString.lowercased())" else { return nil }
                self = .audio(uuid)
            } else if recordID.zoneID == libraryZoneID, name.hasPrefix("tx-") {
                let remainder = name.dropFirst(3)
                guard remainder.count > 37 else { return nil }
                let uuidPart = String(remainder.prefix(36))
                let separatorIndex = remainder.index(remainder.startIndex, offsetBy: 36)
                guard remainder[separatorIndex] == "-" else { return nil }
                let enginePart = String(remainder[remainder.index(after: separatorIndex)...])
                guard !enginePart.isEmpty, let uuid = UUID(uuidString: uuidPart) else { return nil }
                self = .transcript(recordingID: uuid, engineKey: enginePart)
            } else if recordID.zoneID == libraryZoneID, name.hasPrefix("dterm-"), name.count > 6 {
                self = .dictationTerm(name)
            } else if recordID.zoneID == libraryZoneID, name.hasPrefix("drep-") {
                let raw = String(name.dropFirst(5))
                guard let uuid = UUID(uuidString: raw),
                      name == "drep-\(uuid.uuidString.lowercased())" else { return nil }
                self = .dictationReplacement(uuid)
            } else if recordID.zoneID == libraryZoneID, name.hasPrefix("dprof-"), name.count > 6 {
                self = .dictationProfile(name)
            } else {
                return nil
            }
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
            captureGroupID: (record["captureGroupID"] as? String).flatMap(UUID.init(uuidString:))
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
        record["model"] = transcript.model
        record["localeIdentifier"] = transcript.localeIdentifier
        record["completedAt"] = transcript.completedAt
        record["file"] = CKAsset(fileURL: assetStagingURL)
        return record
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

    // MARK: - Dictation Dictionary & App Profiles (Library Zone Only)

    static func apply(dictationTerm entry: SyncedDictationTerm, to existing: CKRecord? = nil) -> CKRecord {
        let record = existing ?? CKRecord(
            recordType: "DictationTerm",
            recordID: RecordKind.dictationTerm(entry.id).recordID
        )
        record["term"] = entry.term
        record["modifiedAt"] = entry.modifiedAt
        record["deletedAt"] = entry.deletedAt
        return record
    }

    static func decodeDictationTerm(from record: CKRecord) throws -> SyncedDictationTerm {
        guard record.recordType == "DictationTerm",
              case .dictationTerm(let key) = RecordKind(recordID: record.recordID),
              let modifiedAt = record["modifiedAt"] as? Date else {
            throw SchemaError.invalidRecord(record.recordID.recordName)
        }
        return SyncedDictationTerm(
            id: key,
            term: record["term"] as? String ?? "",
            modifiedAt: modifiedAt,
            deletedAt: record["deletedAt"] as? Date
        )
    }

    static func apply(dictationReplacement entry: SyncedDictationReplacement, to existing: CKRecord? = nil) -> CKRecord {
        let record = existing ?? CKRecord(
            recordType: "DictationReplacement",
            recordID: RecordKind.dictationReplacement(entry.id).recordID
        )
        record["from"] = entry.from
        record["to"] = entry.to
        record["modifiedAt"] = entry.modifiedAt
        record["deletedAt"] = entry.deletedAt
        return record
    }

    static func decodeDictationReplacement(from record: CKRecord) throws -> SyncedDictationReplacement {
        guard record.recordType == "DictationReplacement",
              case .dictationReplacement(let id) = RecordKind(recordID: record.recordID),
              let modifiedAt = record["modifiedAt"] as? Date else {
            throw SchemaError.invalidRecord(record.recordID.recordName)
        }
        return SyncedDictationReplacement(
            id: id,
            from: record["from"] as? String ?? "",
            to: record["to"] as? String ?? "",
            modifiedAt: modifiedAt,
            deletedAt: record["deletedAt"] as? Date
        )
    }

    static func apply(dictationProfile entry: SyncedDictationAppProfile, to existing: CKRecord? = nil) -> CKRecord {
        let record = existing ?? CKRecord(
            recordType: "DictationProfile",
            recordID: RecordKind.dictationProfile(entry.id).recordID
        )
        record["bundleID"] = entry.bundleID
        if let profile = entry.profile,
           let data = try? AfterwordJSONCoding.makeEncoder().encode(profile),
           let json = String(data: data, encoding: .utf8) {
            record["profileJSON"] = json
        } else {
            record["profileJSON"] = nil
        }
        record["modifiedAt"] = entry.modifiedAt
        record["deletedAt"] = entry.deletedAt
        return record
    }

    static func decodeDictationProfile(from record: CKRecord) throws -> SyncedDictationAppProfile {
        guard record.recordType == "DictationProfile",
              case .dictationProfile = RecordKind(recordID: record.recordID),
              let bundleID = record["bundleID"] as? String, !bundleID.isEmpty,
              let modifiedAt = record["modifiedAt"] as? Date else {
            throw SchemaError.invalidRecord(record.recordID.recordName)
        }
        let profile: DictationAppProfile?
        if let json = record["profileJSON"] as? String, !json.isEmpty {
            profile = try? AfterwordJSONCoding.makeDecoder().decode(DictationAppProfile.self, from: Data(json.utf8))
        } else {
            profile = nil
        }
        return SyncedDictationAppProfile(
            bundleID: bundleID,
            profile: profile,
            modifiedAt: modifiedAt,
            deletedAt: record["deletedAt"] as? Date
        )
    }

    // MARK: - Gzip Helpers

    static func gzip(_ data: Data) throws -> Data {
        var stream = z_stream()
        guard deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            MAX_WBITS + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        ) == Z_OK else {
            throw SchemaError.gzipFailure
        }
        defer { deflateEnd(&stream) }

        var output = Data(count: max(64, Int(deflateBound(&stream, UInt(data.count)))))
        let status: Int32 = data.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { outBuf in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = UInt32(input.count)
                stream.next_out = outBuf.bindMemory(to: UInt8.self).baseAddress
                stream.avail_out = UInt32(outBuf.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else {
            throw SchemaError.gzipFailure
        }
        return output.prefix(Int(stream.total_out))
    }

    static func gunzip(_ data: Data) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(
            &stream,
            MAX_WBITS + 16,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        ) == Z_OK else {
            throw SchemaError.gzipFailure
        }
        defer { inflateEnd(&stream) }

        return try data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = UInt32(input.count)
            var output = Data()
            var chunk = Data(count: 64 * 1024)
            let maxDecodedBytes = 32 * 1024 * 1024
            while output.count < maxDecodedBytes {
                let status: Int32 = chunk.withUnsafeMutableBytes { outBuf in
                    stream.next_out = outBuf.bindMemory(to: UInt8.self).baseAddress
                    stream.avail_out = UInt32(outBuf.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let written = chunk.count - Int(stream.avail_out)
                if written > 0 {
                    output.append(chunk.prefix(written))
                }
                if status == Z_STREAM_END {
                    return output
                }
                guard status == Z_OK else { break }
            }
            throw SchemaError.gzipFailure
        }
    }
}
#endif
