import Foundation

/// Fixes the header of a keyboard capture WAV whose writer never closed it (iOS ended the
/// keyboard mid-dictation, or locked the screen before the file was finished): the samples are on
/// disk, but the RIFF and `data` sizes still say nothing (or less) was written, so a reader sees
/// an empty file. Only plain PCM WAVs (`RIFF`/`WAVE` with a `data` chunk) are touched, and only
/// their two size fields.
public enum KeyboardWAVRepair {
    /// Sets the `data` chunk's size to the whole samples that follow it (and the RIFF size to
    /// the file's) when the header says fewer. Returns whether it changed the file.
    @discardableResult
    public static func repairIfNeeded(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forUpdating: url) else { return false }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize >= 44, fileSize <= UInt64(UInt32.max) else { return false }
        try? handle.seek(toOffset: 0)
        guard let header = try? handle.read(upToCount: Int(min(fileSize, 64 * 1024))), header.count >= 12,
              ascii(header, 0) == "RIFF", ascii(header, 8) == "WAVE" else { return false }
        var offset = 12
        var blockAlign = 2
        while offset + 8 <= header.count {
            let id = ascii(header, offset)
            let size = Int(uint32(header, offset + 4))
            if id == "fmt ", offset + 8 + 14 <= header.count {
                blockAlign = max(1, Int(uint16(header, offset + 8 + 12)))
            }
            if id == "data" {
                let dataStart = UInt64(offset + 8)
                guard fileSize > dataStart else { return false }
                let available = fileSize - dataStart
                let whole = available - available % UInt64(blockAlign)
                let declared = UInt64(size)
                // A size the writer never filled in (0, or the "unknown" 0xFFFFFFFF), one past the
                // end of the file, or one short of the samples there with no chunk after it.
                let unfilled = declared == 0 || declared == UInt64(UInt32.max) || declared > available
                let short = declared < whole && !startsChunk(handle, at: dataStart + declared + declared % 2, fileSize: fileSize)
                guard unfilled || short else { return false }
                write(UInt32(whole), at: UInt64(offset + 4), to: handle)
                write(UInt32(fileSize - 8), at: 4, to: handle)
                return true
            }
            // Chunks are padded to an even length.
            let next = offset + 8 + size + (size % 2)
            guard next > offset else { return false }
            offset = next
        }
        return false
    }

    /// Whether a chunk header (four printable ASCII letters and a size that fits) starts at `offset`.
    private static func startsChunk(_ handle: FileHandle, at offset: UInt64, fileSize: UInt64) -> Bool {
        guard offset + 8 <= fileSize else { return false }
        try? handle.seek(toOffset: offset)
        guard let bytes = try? handle.read(upToCount: 8), bytes.count == 8 else { return false }
        let printable = bytes.prefix(4).allSatisfy { $0 >= 0x20 && $0 < 0x7F }
        return printable && UInt64(uint32(bytes, 4)) <= fileSize - offset - 8
    }

    private static func ascii(_ data: Data, _ offset: Int) -> String {
        guard offset + 4 <= data.count else { return "" }
        return String(decoding: data[data.startIndex + offset ..< data.startIndex + offset + 4], as: UTF8.self)
    }

    private static func uint32(_ data: Data, _ offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base]) | UInt32(data[base + 1]) << 8 | UInt32(data[base + 2]) << 16 | UInt32(data[base + 3]) << 24
    }

    private static func uint16(_ data: Data, _ offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return UInt16(data[base]) | UInt16(data[base + 1]) << 8
    }

    private static func write(_ value: UInt32, at offset: UInt64, to handle: FileHandle) {
        var little = value.littleEndian
        let bytes = withUnsafeBytes(of: &little) { Data($0) }
        try? handle.seek(toOffset: offset)
        try? handle.write(contentsOf: bytes)
    }
}
