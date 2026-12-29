import Foundation

/// Reads when an MP4 or QuickTime file says it was made (its `mvhd` creation time) without decoding any audio. Only the
/// box headers and `moov` are read, so multi-hour files never load into memory.
public enum MediaInspector {
    /// Seconds between 1904-01-01 (QuickTime epoch) and 1970-01-01.
    static let quickTimeEpochOffset: Double = 2_082_844_800

    public static func isMP4Family(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 12), header.count == 12 else { return false }
        return ["ftyp", "moov", "free", "mdat", "wide", "skip"].contains(String(decoding: header[4..<8], as: UTF8.self))
    }

    /// Nil when the file has no `mvhd`, or one whose creation time is zero (unset).
    public static func mp4CreationTime(_ url: URL) throws -> Date? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        var offset: UInt64 = 0
        while offset + 8 <= fileSize {
            try handle.seek(toOffset: offset)
            guard let box = Box([UInt8](try handle.read(upToCount: 16) ?? Data()), available: fileSize - offset) else { return nil }
            if box.type == "moov" {
                guard box.payloadSize < 64 * 1024 * 1024 else { return nil }
                try handle.seek(toOffset: offset + box.headerSize)
                return creationTime(inMoov: [UInt8](try handle.read(upToCount: Int(box.payloadSize)) ?? Data()))
            }
            offset += box.size
        }
        return nil
    }

    private static func creationTime(inMoov moov: [UInt8]) -> Date? {
        var offset = 0
        while offset + 8 <= moov.count {
            guard let box = Box(Array(moov[offset..<min(offset + 16, moov.count)]), available: UInt64(moov.count - offset)) else { return nil }
            if box.type == "mvhd" {
                let mvhd = Array(moov[(offset + Int(box.headerSize))..<(offset + Int(box.size))])
                // One version byte and three of flags, then the creation time: 64-bit in version 1, else 32-bit.
                let seconds = bigEndian(mvhd, at: 4, byteCount: mvhd.first == 1 ? 8 : 4) ?? 0
                return seconds == 0 ? nil : Date(timeIntervalSince1970: Double(seconds) - quickTimeEpochOffset)
            }
            offset += Int(box.size)
        }
        return nil
    }

    private struct Box {
        let type: String
        /// Header included.
        let size: UInt64
        let headerSize: UInt64

        var payloadSize: UInt64 { size - headerSize }

        /// `header`: the box's first 16 bytes, or all there are. Nil when it isn't a box that fits in `available` bytes.
        init?(_ header: [UInt8], available: UInt64) {
            guard let shortSize = bigEndian(header, at: 0, byteCount: 4), header.count >= 8 else { return nil }
            type = String(decoding: header[4..<8], as: UTF8.self)
            switch shortSize {
            case 0: (size, headerSize) = (available, 8) // to the end of the file
            case 1:
                guard let longSize = bigEndian(header, at: 8, byteCount: 8) else { return nil }
                (size, headerSize) = (longSize, 16)
            default: (size, headerSize) = (shortSize, 8)
            }
            guard size >= headerSize, size <= available else { return nil }
        }
    }

    private static func bigEndian(_ bytes: [UInt8], at index: Int, byteCount: Int) -> UInt64? {
        guard index + byteCount <= bytes.count else { return nil }
        return bytes[index..<(index + byteCount)].reduce(0) { $0 << 8 | UInt64($1) }
    }
}
