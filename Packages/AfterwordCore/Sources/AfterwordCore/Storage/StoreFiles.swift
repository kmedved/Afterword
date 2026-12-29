import CryptoKit
import Foundation

/// How a store's files are kept: as they are, or, with keys, each one sealed (`SealedFile`). What a store says about a
/// file (its size, its SHA-256) is always about what is in it.
struct StoreFiles: Sendable {
    let root: URL
    let keys: PrivateKeyRing?

    /// A file's place in the store, which a sealed file is bound to.
    func path(_ url: URL) -> String {
        let (root, full) = (self.root.path, url.path)
        precondition(full.hasPrefix(root + "/"))
        return String(full.dropFirst(root.count + 1))
    }

    /// Among sealed files only what `isTombstone` accepts may lie in the clear: it says nothing, and a device without the
    /// key must be able to follow a deletion.
    func decode<T: Decodable>(_ type: T.Type, at url: URL, isTombstone: (T) -> Bool = { _ in false }) throws -> T {
        let data = try Data(contentsOf: url)
        let decoder = AfterwordJSONCoding.makeDecoder()
        guard let keys else { return try decoder.decode(type, from: data) }
        if SealedFile.isSealed(data) { return try decoder.decode(type, from: SealedFile.open(data, path: path(url), with: keys)) }
        guard let value = try? decoder.decode(type, from: data), isTombstone(value) else { throw SealedFileError.unreadableFormat }
        return value
    }

    func data(at url: URL) throws -> Data {
        let data = try Data(contentsOf: url)
        return try keys.map { try SealedFile.open(data, path: path(url), with: $0) } ?? data
    }

    func write(_ value: some Encodable, to url: URL, inTheClear: Bool = false) throws {
        try write(AfterwordJSONCoding.makeEncoder().encode(value), to: url, inTheClear: inTheClear)
    }

    func write(_ data: Data, to url: URL, inTheClear: Bool = false) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = try inTheClear ? data : keys.map { try SealedFile.seal(data, path: path(url), with: $0.sealing) } ?? data
        try bytes.write(to: url, options: .atomic)
    }

    /// Puts a copy of `source` at `temporary`, to be renamed to `destination`.
    func copy(_ source: URL, to temporary: URL, for destination: URL) throws {
        guard let keys else { return try FileManager.default.copyItem(at: source, to: temporary) }
        try SealedFile.seal(source, to: temporary, path: path(destination), with: keys.sealing)
    }

    /// The file itself, or an opened copy of a sealed one in `folder`.
    func open(_ url: URL, in folder: URL) throws -> URL {
        guard let keys else { return url }
        let copy = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(url.pathExtension)
        do {
            try SealedFile.open(url, to: copy, path: path(url), with: keys)
        } catch {
            try? FileManager.default.removeItem(at: copy)
            throw error
        }
        return copy
    }

    func byteCount(at url: URL) throws -> Int64 {
        guard keys != nil else { return try Self.plainByteCount(at: url) }
        guard let size = SealedFile.plainSize(of: url) else { throw SealedFileError.damaged }
        return size
    }

    /// `destination` is where the file belongs, when it isn't there yet.
    func sha256(of url: URL, for destination: URL? = nil) throws -> String {
        guard let keys else { return try AudioDigest.sha256Hex(fileURL: url) }
        var hasher = SHA256()
        try SealedFile.read(url, path: path(destination ?? url), with: keys) { hasher.update(data: $0) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func plainByteCount(at url: URL) throws -> Int64 {
        Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
    }
}
