#if os(iOS) || os(macOS)
import AfterwordCore
import CloudKit
import Foundation
import zlib

/// Two-zone Private CloudKit record schema:
/// - `Library` zone: `Recording` (`rec-<uuid>`) and per-engine `Transcript` (`tx-<uuid>-<engineKey>`)
/// - `Audio` zone: immutable `AudioFile` (`audio-<uuid>`) carrying the audio `CKAsset`
enum CloudKitSchema {
    static let libraryZoneID = CKRecordZone.ID(zoneName: "Library")
    static let audioZoneID = CKRecordZone.ID(zoneName: "Audio")

    enum RecordKind: Equatable, Hashable, Sendable {
        case recording(UUID)
        case audio(UUID)
        case transcript(recordingID: UUID, engineKey: String)

        var recordType: String {
            switch self {
            case .recording: return "Recording"
            case .audio: return "AudioFile"
            case .transcript: return "Transcript"
            }
        }

        var recordingID: UUID {
            switch self {
            case .recording(let id), .audio(let id), .transcript(let id, _):
                return id
            }
        }

        var recordID: CKRecord.ID {
            let uuidString = recordingID.uuidString.lowercased()
            switch self {
            case .recording:
                return CKRecord.ID(recordName: "rec-\(uuidString)", zoneID: libraryZoneID)
            case .audio:
                return CKRecord.ID(recordName: "audio-\(uuidString)", zoneID: audioZoneID)
            case .transcript(_, let engineKey):
                let safeEngine = RecordingStoreLayout.sanitizeEngineKey(engineKey)
                return CKRecord.ID(recordName: "tx-\(uuidString)-\(safeEngine)", zoneID: libraryZoneID)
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
        return record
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
            deletedAt: record["deletedAt"] as? Date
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
