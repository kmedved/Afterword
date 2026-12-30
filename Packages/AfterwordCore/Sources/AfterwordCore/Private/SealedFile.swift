import CryptoKit
import Foundation

/// A 256-bit key of the Private section. `id` is a fingerprint, written into every file the key seals.
public struct PrivateKey: Sendable, Equatable, Identifiable {
    public let bytes: Data
    public let createdAt: Date

    public init() {
        bytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        createdAt = AfterwordJSONCoding.millisecondRounded(Date())
    }

    /// The key and when it was made, as they are kept in the Keychain. Nil for anything else.
    public init?(keychainData: Data) {
        guard keychainData.count == 40 else { return nil }
        bytes = Data(keychainData.prefix(32))
        createdAt = Date(timeIntervalSince1970: Double(Data(keychainData.suffix(8)).bigEndian(UInt64.self, at: 0)) / 1000)
    }

    public var keychainData: Data { bytes + Data(bigEndian: UInt64(max(0, createdAt.timeIntervalSince1970 * 1000).rounded())) }

    public var id: Data { Data(SHA256.hash(data: Data("Afterword private key ID".utf8) + bytes).prefix(8)) }
    public var name: String { id.map { String(format: "%02x", $0) }.joined() }

    /// An ID no one without the key can tell from any other. The same input always gives the same one.
    public func derivedID(_ purpose: String, _ id: UUID) -> UUID {
        let code = HMAC<SHA256>.authenticationCode(for: Data("\(purpose) \(id.uuidString)".utf8), using: SymmetricKey(data: bytes))
        var hex = Array(Data(code).prefix(16))
        hex[6] = hex[6] & 0x0F | 0x40
        hex[8] = hex[8] & 0x3F | 0x80
        return hex.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }
    }
}

/// The Private section's keys. There is one, unless two devices each made theirs before iCloud Keychain had brought the
/// other's: then every file still opens, and new ones are sealed with the older key everywhere.
public struct PrivateKeyRing: Sendable, Equatable {
    public let keys: [PrivateKey]

    public init?(_ keys: some Sequence<PrivateKey>) {
        var seen: Set<Data> = []
        self.keys = keys.sorted { ($0.createdAt, $0.name) < ($1.createdAt, $1.name) }.filter { seen.insert($0.id).inserted }
        guard !self.keys.isEmpty else { return nil }
    }

    public var sealing: PrivateKey { keys[0] }
    func key(_ id: Data) -> PrivateKey? { keys.first { $0.id == id } }
}

public enum SealedFileError: Error, Sendable, Equatable {
    /// Not a sealed file, or one from a newer Afterword.
    case unreadableFormat
    /// Sealed with a key this device doesn't have (yet).
    case missingKey(String)
    /// Changed, cut short or moved since it was sealed.
    case damaged
}

/// A file of the Private section: AES-GCM over 1 MiB pieces, so audio of any length is sealed and opened without holding
/// it in memory.
///
///     magic "AWPS" · version · 3 zero bytes · key ID (8) · salt (32) · size (8) · piece size (4) · pieces, each with its tag
///
/// Every file has a key of its own, derived from the Private key and the salt, so a piece's number can be its nonce. Each
/// piece is bound to the header, its number and the file's place under `Private/`: pieces can't be reordered or cut off,
/// and one file can't be passed off as another.
public enum SealedFile {
    static let magic = Data("AWPS".utf8)
    static let version: UInt8 = 1
    static let headerSize = 60
    static let tagSize = 16
    public static let pieceSize = 1 << 20

    public static func isSealed(_ data: Data) -> Bool { data.count >= headerSize + tagSize && data.starts(with: magic) }

    // MARK: Whole

    public static func seal(_ plain: Data, path: String, with key: PrivateKey) throws -> Data {
        let header = Header(key: key, size: UInt64(plain.count))
        let box = PieceBox(header: header, key: key, path: path)
        var sealed = header.encoded
        sealed.reserveCapacity(Int(header.sealedSize))
        for index in 0..<header.pieceCount { sealed.append(try box.seal(plain.piece(index, of: header.pieceSize), index)) }
        return sealed
    }

    public static func open(_ sealed: Data, path: String, with keys: PrivateKeyRing) throws -> Data {
        let (header, box) = try PieceBox.reading(sealed.prefix(headerSize), path: path, keys)
        guard sealed.count == header.sealedSize else { throw SealedFileError.damaged }
        var plain = Data(capacity: Int(header.size))
        let body = sealed.dropFirst(headerSize)
        for index in 0..<header.pieceCount { plain.append(try box.open(body.piece(index, of: header.pieceSize + tagSize), index)) }
        return plain
    }

    // MARK: Piece by piece

    /// Seals `source` into a new file at `destination`. `path` is where it will end up.
    public static func seal(_ source: URL, to destination: URL, path: String, with key: PrivateKey) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let size = try input.seekToEnd()
        try input.seek(toOffset: 0)
        let header = Header(key: key, size: size)
        let box = PieceBox(header: header, key: key, path: path)
        let output = try newFile(destination)
        defer { try? output.close() }
        try output.write(contentsOf: header.encoded)
        for index in 0..<header.pieceCount {
            try autoreleasepool {
                let piece = try input.read(upToCount: header.pieceSize) ?? Data()
                guard piece.count == header.plainSize(of: index) else { throw CocoaError(.fileReadUnknown) }
                try output.write(contentsOf: box.seal(piece, index))
            }
        }
        try output.synchronize()
    }

    /// Writes what is in a sealed file to a new file, readable by its owner only.
    public static func open(_ sealed: URL, to destination: URL, path: String, with keys: PrivateKeyRing) throws {
        let output = try newFile(destination)
        defer { try? output.close() }
        try read(sealed, path: path, with: keys) { try output.write(contentsOf: $0) }
    }

    /// Hands over what is in a sealed file, piece by piece, each checked before it is.
    public static func read(_ sealed: URL, path: String, with keys: PrivateKeyRing, _ take: (Data) throws -> Void) throws {
        let input = try FileHandle(forReadingFrom: sealed)
        defer { try? input.close() }
        let (header, box) = try PieceBox.reading(try input.read(upToCount: headerSize) ?? Data(), path: path, keys)
        for index in 0..<header.pieceCount {
            try autoreleasepool {
                try take(box.open(try input.read(upToCount: header.plainSize(of: index) + tagSize) ?? Data(), index))
            }
        }
        guard try input.read(upToCount: 1)?.isEmpty ?? true else { throw SealedFileError.damaged }
    }

    /// The size of what is in a sealed file, from its header, or nil when the file isn't as long as that says.
    static func plainSize(of file: URL) -> Int64? {
        guard let input = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? input.close() }
        guard let header = try? Header(try input.read(upToCount: headerSize) ?? Data()),
              (try? input.seekToEnd()) == header.sealedSize else { return nil }
        return Int64(header.size)
    }

    private static func newFile(_ url: URL) throws -> FileHandle {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        return try FileHandle(forWritingTo: url)
    }
}

private struct Header {
    let keyID: Data
    let salt: Data
    let size: UInt64
    let pieceSize: Int

    init(key: PrivateKey, size: UInt64) {
        keyID = key.id
        salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        self.size = size
        pieceSize = SealedFile.pieceSize
    }

    init(_ data: Data) throws {
        let data = Data(data)
        guard data.count == SealedFile.headerSize, data.starts(with: SealedFile.magic), data[4] == SealedFile.version else {
            throw SealedFileError.unreadableFormat
        }
        keyID = data[8..<16]
        salt = data[16..<48]
        size = data.bigEndian(UInt64.self, at: 48)
        pieceSize = Int(data.bigEndian(UInt32.self, at: 56))
        guard (1...(1 << 24)).contains(pieceSize), size < 1 << 48 else { throw SealedFileError.damaged }
    }

    var encoded: Data {
        SealedFile.magic + [SealedFile.version, 0, 0, 0] + keyID + salt + Data(bigEndian: size) + Data(bigEndian: UInt32(pieceSize))
    }

    /// At least one, so an empty file is checked as well.
    var pieceCount: Int { max(1, Int((size + UInt64(pieceSize) - 1) / UInt64(pieceSize))) }
    var sealedSize: UInt64 { UInt64(SealedFile.headerSize) + size + UInt64(pieceCount * SealedFile.tagSize) }
    func plainSize(of index: Int) -> Int { Int(min(UInt64(pieceSize), size - UInt64(index) * UInt64(pieceSize))) }
}

private struct PieceBox {
    private let key: SymmetricKey
    private let context: Data

    init(header: Header, key: PrivateKey, path: String) {
        self.key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: key.bytes), salt: header.salt, info: Data("Afterword private file".utf8), outputByteCount: 32
        )
        context = header.encoded + Data(path.utf8)
    }

    static func reading(_ data: Data, path: String, _ keys: PrivateKeyRing) throws -> (Header, PieceBox) {
        let header = try Header(data)
        guard let key = keys.key(header.keyID) else {
            throw SealedFileError.missingKey(header.keyID.map { String(format: "%02x", $0) }.joined())
        }
        return (header, PieceBox(header: header, key: key, path: path))
    }

    private func nonce(_ index: Int) throws -> AES.GCM.Nonce { try AES.GCM.Nonce(data: Data(count: 4) + Data(bigEndian: UInt64(index))) }

    func seal(_ piece: Data, _ index: Int) throws -> Data {
        let box = try AES.GCM.seal(piece, using: key, nonce: nonce(index), authenticating: context + Data(bigEndian: UInt64(index)))
        return box.ciphertext + box.tag
    }

    func open(_ piece: Data, _ index: Int) throws -> Data {
        guard piece.count >= SealedFile.tagSize else { throw SealedFileError.damaged }
        do {
            let box = try AES.GCM.SealedBox(nonce: nonce(index), ciphertext: piece.dropLast(SealedFile.tagSize), tag: piece.suffix(SealedFile.tagSize))
            return try AES.GCM.open(box, using: key, authenticating: context + Data(bigEndian: UInt64(index)))
        } catch {
            throw SealedFileError.damaged
        }
    }
}

private extension Data {
    init(bigEndian value: some FixedWidthInteger) { self = Swift.withUnsafeBytes(of: value.bigEndian) { Data($0) } }

    func bigEndian<T: FixedWidthInteger>(_: T.Type, at offset: Int) -> T {
        dropFirst(offset).prefix(MemoryLayout<T>.size).reduce(0) { $0 << 8 | T($1) }
    }

    /// The piece at `index` when split into pieces of `size` bytes, the last of them shorter.
    func piece(_ index: Int, of size: Int) -> Data { dropFirst(index * size).prefix(size) }
}
