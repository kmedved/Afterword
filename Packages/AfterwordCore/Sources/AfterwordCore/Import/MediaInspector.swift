import CryptoKit
import Foundation

/// Read-only structural inspection of imported media without decoding audio: top-level MP4/QuickTime boxes, the
/// `mvhd` creation time, a hash of the `mdat` payload (the coded audio, independent of the container wrapper),
/// Just Press Record's `JPR2` user-data box, and ID3 tag presence for MP3 files.
///
/// Streams through `FileHandle`, so multi-hour files never load into memory.
public enum MediaInspector {
    public struct Box: Sendable, Equatable {
        public let type: String
        public let offset: UInt64
        public let size: UInt64
        public let headerSize: UInt64

        public var payloadOffset: UInt64 { offset + headerSize }
        public var payloadSize: UInt64 { size - headerSize }
    }

    public struct MP4Summary: Sendable, Equatable {
        public let boxes: [Box]
        /// Bytes after the last well-formed top-level box (some tools append data past the box list).
        public let trailingByteCount: UInt64
        public let creationTime: Date?
        public let movieDurationSeconds: Double?
        public let mdatPayloadSHA256: String?
        public let jprUserData: Data?
    }

    /// Seconds between 1904-01-01 (QuickTime epoch) and 1970-01-01.
    static let quickTimeEpochOffset: Double = 2_082_844_800

    public static func isMP4Family(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 12), header.count == 12 else { return false }
        let type = String(decoding: header[4..<8], as: UTF8.self)
        return ["ftyp", "moov", "free", "mdat", "wide", "skip"].contains(type)
    }

    public static func topLevelBoxes(_ handle: FileHandle, fileSize: UInt64) throws -> (boxes: [Box], end: UInt64) {
        var boxes: [Box] = []
        var offset: UInt64 = 0
        while offset + 8 <= fileSize {
            try handle.seek(toOffset: offset)
            guard let header = try handle.read(upToCount: 16), header.count >= 8 else { break }
            var size = UInt64(readUInt32(header, 0))
            let type = String(decoding: header[4..<8], as: UTF8.self)
            var headerSize: UInt64 = 8
            if size == 1 {
                guard header.count >= 16 else { break }
                size = readUInt64(header, 8)
                headerSize = 16
            } else if size == 0 {
                size = fileSize - offset
            }
            guard size >= headerSize, offset + size <= fileSize,
                  type.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value < 0x7F }) else {
                break
            }
            boxes.append(Box(type: type, offset: offset, size: size, headerSize: headerSize))
            offset += size
        }
        return (boxes, offset)
    }

    public static func inspectMP4(_ url: URL, hashPayload: Bool = true) throws -> MP4Summary {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        let (boxes, end) = try topLevelBoxes(handle, fileSize: fileSize)

        var creationTime: Date?
        var duration: Double?
        if let moov = boxes.first(where: { $0.type == "moov" }), moov.payloadSize < 64 * 1024 * 1024 {
            try handle.seek(toOffset: moov.payloadOffset)
            let data = try handle.read(upToCount: Int(moov.payloadSize)) ?? Data()
            if let mvhd = findChild("mvhd", in: data) {
                (creationTime, duration) = parseMVHD(mvhd)
            }
        }

        var payloadHash: String?
        let mdats = boxes.filter { $0.type == "mdat" }
        if hashPayload, !mdats.isEmpty {
            var hasher = SHA256()
            for mdat in mdats {
                try handle.seek(toOffset: mdat.payloadOffset)
                var remaining = mdat.payloadSize
                while remaining > 0 {
                    let chunk = try handle.read(upToCount: Int(min(remaining, 1 << 20))) ?? Data()
                    if chunk.isEmpty { break }
                    hasher.update(data: chunk)
                    remaining -= UInt64(chunk.count)
                }
            }
            payloadHash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }

        var jpr: Data?
        if let box = boxes.last(where: { $0.type == "JPR2" }), box.payloadSize < 16 * 1024 * 1024 {
            try handle.seek(toOffset: box.payloadOffset)
            jpr = try handle.read(upToCount: Int(box.payloadSize))
        }
        if jpr == nil, end < fileSize, fileSize - end < 16 * 1024 * 1024 {
            // Older Just Press Record builds append the JSON after the box list instead of inside a box.
            try handle.seek(toOffset: end)
            let tail = try handle.read(upToCount: Int(fileSize - end)) ?? Data()
            if let start = tail.firstIndex(of: UInt8(ascii: "{")) {
                jpr = tail[start...]
            }
        }

        return MP4Summary(
            boxes: boxes,
            trailingByteCount: fileSize - end,
            creationTime: creationTime,
            movieDurationSeconds: duration,
            mdatPayloadSHA256: payloadHash,
            jprUserData: jpr
        )
    }

    /// Finds a direct child box of `type` in a box payload.
    static func findChild(_ type: String, in data: Data) -> Data? {
        var offset = 0
        let bytes = [UInt8](data)
        while offset + 8 <= bytes.count {
            var size = Int(readUInt32(bytes, offset))
            let childType = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            var header = 8
            if size == 1, offset + 16 <= bytes.count {
                size = Int(readUInt64(bytes, offset + 8))
                header = 16
            } else if size == 0 {
                size = bytes.count - offset
            }
            guard size >= header, offset + size <= bytes.count else { return nil }
            if childType == type {
                return Data(bytes[(offset + header)..<(offset + size)])
            }
            offset += size
        }
        return nil
    }

    /// `(creationTime, durationSeconds)`; a zero creation time means "unset" and returns nil.
    static func parseMVHD(_ payload: Data) -> (Date?, Double?) {
        let b = [UInt8](payload)
        guard b.count >= 20 else { return (nil, nil) }
        let version = b[0]
        let created: UInt64
        let timescale: UInt32
        let duration: UInt64
        if version == 1 {
            guard b.count >= 32 else { return (nil, nil) }
            created = readUInt64(b, 4)
            timescale = readUInt32(b, 20)
            duration = readUInt64(b, 24)
        } else {
            created = UInt64(readUInt32(b, 4))
            timescale = readUInt32(b, 12)
            duration = UInt64(readUInt32(b, 16))
        }
        let date = created == 0 ? nil : Date(timeIntervalSince1970: Double(created) - quickTimeEpochOffset)
        let seconds = timescale == 0 ? nil : Double(duration) / Double(timescale)
        return (date, seconds)
    }

    // MARK: - ID3 (MP3)

    /// Presence flags for the ID3v2 frames that identify downloaded podcast episodes. Never returns values except
    /// the genre, which is compared but never logged.
    public struct ID3Summary: Sendable, Equatable {
        public var hasTitle = false
        public var hasAlbum = false
        public var hasGenre = false
        public var hasYear = false
        public var hasLyrics = false
        public var hasPicture = false
        public var genreIsPodcast = false

        /// Downloaded podcast episode: titled, from an album/show, with artwork or lyrics (show notes) or a
        /// podcast genre. Spoken notes recorded by the owner don't carry this tag set.
        public var looksLikePodcastEpisode: Bool {
            genreIsPodcast || (hasTitle && hasAlbum && (hasPicture || hasLyrics) && (hasGenre || hasYear))
        }
    }

    public static func inspectID3(_ url: URL) -> ID3Summary? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 10), header.count == 10,
              header[0] == UInt8(ascii: "I"), header[1] == UInt8(ascii: "D"), header[2] == UInt8(ascii: "3") else {
            return nil
        }
        let major = header[3]
        let tagSize = syncSafe(header, 6)
        guard tagSize > 0, tagSize < 64 * 1024 * 1024,
              let body = try? handle.read(upToCount: tagSize) else { return nil }
        let bytes = [UInt8](body)
        var summary = ID3Summary()
        var offset = 0
        let idLength = major == 2 ? 3 : 4
        let headerLength = major == 2 ? 6 : 10
        while offset + headerLength <= bytes.count {
            let id = String(decoding: bytes[offset..<(offset + idLength)], as: UTF8.self)
            guard id.unicodeScalars.allSatisfy({ ($0.value >= 0x30 && $0.value <= 0x39) || ($0.value >= 0x41 && $0.value <= 0x5A) }) else {
                break
            }
            let size: Int
            if major == 2 {
                size = Int(bytes[offset + 3]) << 16 | Int(bytes[offset + 4]) << 8 | Int(bytes[offset + 5])
            } else if major == 4 {
                size = syncSafe(Data(bytes), offset + 4)
            } else {
                size = Int(readUInt32(bytes, offset + 4))
            }
            guard size > 0, offset + headerLength + size <= bytes.count else { break }
            switch id {
            case "TIT2", "TT2": summary.hasTitle = true
            case "TALB", "TAL": summary.hasAlbum = true
            case "TCON", "TCO":
                summary.hasGenre = true
                let text = String(decoding: bytes[(offset + headerLength + 1)..<(offset + headerLength + size)], as: UTF8.self)
                    .replacingOccurrences(of: "\0", with: "")
                    .lowercased()
                if text.contains("podcast") || text == "(186)" || text == "186" { summary.genreIsPodcast = true }
            case "TYER", "TDRC", "TYE": summary.hasYear = true
            case "USLT", "ULT": summary.hasLyrics = true
            case "APIC", "PIC": summary.hasPicture = true
            case "PCST", "TGID", "WFED": summary.genreIsPodcast = true
            default: break
            }
            offset += headerLength + size
        }
        return summary
    }

    static func syncSafe(_ data: Data, _ index: Int) -> Int {
        let b = [UInt8](data)
        guard index + 4 <= b.count else { return 0 }
        return Int(b[index] & 0x7F) << 21 | Int(b[index + 1] & 0x7F) << 14 | Int(b[index + 2] & 0x7F) << 7 | Int(b[index + 3] & 0x7F)
    }

    static func readUInt32(_ data: Data, _ index: Int) -> UInt32 {
        readUInt32([UInt8](data.prefix(index + 4)), index)
    }

    static func readUInt64(_ data: Data, _ index: Int) -> UInt64 {
        readUInt64([UInt8](data.prefix(index + 8)), index)
    }

    static func readUInt32(_ b: [UInt8], _ i: Int) -> UInt32 {
        guard i + 4 <= b.count else { return 0 }
        return UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }

    static func readUInt64(_ b: [UInt8], _ i: Int) -> UInt64 {
        guard i + 8 <= b.count else { return 0 }
        return (UInt64(readUInt32(b, i)) << 32) | UInt64(readUInt32(b, i + 4))
    }
}

/// Just Press Record's per-file user data (`JPR2` box JSON). Transcript text is decoded only to build transcript
/// segments and is never logged.
public struct JustPressRecordUserData: Sendable, Equatable {
    public struct Word: Sendable, Equatable {
        public let startSeconds: Double
        public let durationSeconds: Double
        public let text: String
    }

    public let recordedOnWatch: Bool?
    public let lengthSeconds: Double?
    public let localeIdentifier: String?
    public let words: [Word]

    public var hasTranscript: Bool { !words.isEmpty }

    public static func parse(_ data: Data) -> JustPressRecordUserData? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let root = object["_root"] as? [String: Any] else {
            return nil
        }
        let watch = root["srcwatch"] as? Bool
        let length = Self.double(root["len"])
        var words: [Word] = []
        var locale: String?
        if let tx = root["txscriptv2"] as? [String: Any],
           let encoded = (tx["tx"] as? [String: Any])?["_data"] as? String,
           let textData = Data(base64Encoded: encoded),
           let text = String(data: textData, encoding: .utf8),
           let segments = tx["sd"] as? [[String: Any]] {
            locale = (tx["li"] as? String)?.replacingOccurrences(of: "-", with: "_")
            let utf16 = text as NSString
            for segment in segments {
                guard let position = segment["p"] as? Int, let length = segment["l"] as? Int,
                      position >= 0, length > 0, position + length <= utf16.length,
                      let start = Self.double(segment["t"]) else { continue }
                let duration = Self.double(segment["d"]) ?? 0
                let word = utf16.substring(with: NSRange(location: position, length: length))
                words.append(Word(startSeconds: start, durationSeconds: max(0, duration), text: word))
            }
        }
        return JustPressRecordUserData(recordedOnWatch: watch, lengthSeconds: length, localeIdentifier: locale, words: words)
    }

    static func double(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }
}
