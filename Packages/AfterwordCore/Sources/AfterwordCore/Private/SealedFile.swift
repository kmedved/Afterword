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

    /// A key for one file, made from this one and the random `salt` that lies in the file. `purpose` keeps the formats apart.
    func fileKey(_ purpose: String, salt: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: bytes), salt: salt, info: Data(purpose.utf8), outputByteCount: 32)
    }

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

    func find(_ id: Data) throws -> PrivateKey {
        guard let key = keys.first(where: { $0.id == id }) else {
            throw SealedFileError.missingKey(id.map { String(format: "%02x", $0) }.joined())
        }
        return key
    }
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
///     magic "AWPS" · version · kind · 2 zero bytes · key ID (8) · salt (32) · size (8) · piece size (4) · pieces, each with its tag
///
/// Every file has a key of its own, derived from the Private key and the salt, so a piece's number can be its nonce. Each
/// piece is bound to the header, its number and the file's place under `Private/`: pieces can't be reordered or cut off,
/// and one file can't be passed off as another.
///
/// A file of the other kind was sealed by the share sheet, which has only a `PrivateInboxKey`. Its salt is the public key it
/// used for this one file (HPKE), and it opens as nothing but that.
public enum SealedFile {
    static let magic = Data("AWPS".utf8)
    static let version: UInt8 = 1
    static let headerSize = 60
    static let tagSize = 16
    public static let pieceSize = 1 << 20

    public static func isSealed(_ data: Data) -> Bool { data.count >= headerSize + tagSize && data.starts(with: magic) }

    // MARK: Whole

    public static func seal(_ plain: Data, path: String, with key: some SealingKey) throws -> Data {
        let (header, box) = try PieceBox.sealing(size: UInt64(plain.count), path: path, key)
        var sealed = header.encoded
        sealed.reserveCapacity(Int(header.sealedSize))
        for index in 0..<header.pieceCount { sealed.append(try box.seal(plain.piece(index, of: header.pieceSize), index)) }
        return sealed
    }

    public static func open(_ sealed: Data, path: String, with keys: PrivateKeyRing, _ kind: SealedFileKind = .own) throws -> Data {
        let (header, box) = try PieceBox.reading(sealed.prefix(headerSize), path: path, keys, kind)
        guard sealed.count == header.sealedSize else { throw SealedFileError.damaged }
        var plain = Data(capacity: Int(header.size))
        let body = sealed.dropFirst(headerSize)
        for index in 0..<header.pieceCount { plain.append(try box.open(body.piece(index, of: header.pieceSize + tagSize), index)) }
        return plain
    }

    // MARK: Piece by piece

    /// Seals `source` into a new file at `destination`. `path` is where it will end up.
    public static func seal(_ source: URL, to destination: URL, path: String, with key: some SealingKey) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let size = try input.seekToEnd()
        try input.seek(toOffset: 0)
        try seal(size: size, to: destination, path: path, with: key) { try input.read(upToCount: $0) ?? Data() }
    }

    /// Seals `size` bytes, which `next` hands over as many at a time as it is asked for.
    static func seal(size: UInt64, to destination: URL, path: String, with key: some SealingKey, next: (Int) throws -> Data) throws {
        let (header, box) = try PieceBox.sealing(size: size, path: path, key)
        let output = try newFile(destination)
        defer { try? output.close() }
        try output.write(contentsOf: header.encoded)
        for index in 0..<header.pieceCount {
            try autoreleasepool {
                let piece = try next(header.plainSize(of: index))
                guard piece.count == header.plainSize(of: index) else { throw CocoaError(.fileReadUnknown) }
                try output.write(contentsOf: box.seal(piece, index))
            }
        }
        try output.synchronize()
    }

    /// Writes what is in a sealed file to a new file, readable by its owner only.
    public static func open(
        _ sealed: URL, to destination: URL, path: String, with keys: PrivateKeyRing, _ kind: SealedFileKind = .own
    ) throws {
        let output = try newFile(destination)
        defer { try? output.close() }
        try read(sealed, path: path, with: keys, kind) { try output.write(contentsOf: $0) }
    }

    /// Hands over what is in a sealed file, piece by piece, each checked before it is.
    public static func read(
        _ sealed: URL, path: String, with keys: PrivateKeyRing, _ kind: SealedFileKind = .own, _ take: (Data) throws -> Void
    ) throws {
        let input = try FileHandle(forReadingFrom: sealed)
        defer { try? input.close() }
        let (header, box) = try PieceBox.reading(try input.read(upToCount: headerSize) ?? Data(), path: path, keys, kind)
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

    static func newFile(_ url: URL) throws -> FileHandle {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        return try FileHandle(forWritingTo: url)
    }
}

/// What sealed a file.
public enum SealedFileKind: UInt8, Sendable {
    /// Afterword itself, with the Private key.
    case own = 0
    /// The share sheet, with a `PrivateInboxKey`.
    case inbox = 1
}

/// Something a file can be sealed with.
public protocol SealingKey: Sendable {
    var id: Data { get }
    var kind: SealedFileKind { get }
    /// A new key for one file, and the 32 bytes that lie in the file, from which its reader makes the same one.
    func newFileKey() throws -> (key: SymmetricKey, salt: Data)
}

extension PrivateKey: SealingKey {
    public var kind: SealedFileKind { .own }

    public func newFileKey() throws -> (key: SymmetricKey, salt: Data) {
        let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        return (fileKey(Self.filePurpose, salt: salt), salt)
    }

    fileprivate static let filePurpose = "Afterword private file"
    fileprivate static let (inboxPurpose, inboxSuite) = (Data("Afterword private inbox".utf8), HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly)

    private var inboxPrivateKey: Curve25519.KeyAgreement.PrivateKey {
        get throws {
            try Curve25519.KeyAgreement.PrivateKey(
                rawRepresentation: fileKey("Afterword private inbox key", salt: Data()).withUnsafeBytes { Data($0) }
            )
        }
    }

    /// Its public half for the share sheet. The same on every device.
    public var inboxKey: PrivateInboxKey {
        get throws { PrivateInboxKey(id: id, publicKey: try inboxPrivateKey.publicKey.rawRepresentation) }
    }

    fileprivate func inboxFileKey(_ salt: Data) throws -> SymmetricKey {
        try HPKE.Recipient(privateKey: inboxPrivateKey, ciphersuite: Self.inboxSuite, info: Self.inboxPurpose, encapsulatedKey: salt)
            .exportSecret(context: Self.inboxPurpose, outputByteCount: 32)
    }
}

/// Seals something for the Private section and opens nothing, not even what it sealed: all the share sheet has of the key.
public struct PrivateInboxKey: SealingKey, Equatable {
    public let id: Data
    let publicKey: Data

    init(id: Data, publicKey: Data) { (self.id, self.publicKey) = (id, publicKey) }

    /// As it lies in the App Group.
    public init?(_ data: Data) {
        guard data.count == 40 else { return nil }
        self.init(id: Data(data.prefix(8)), publicKey: Data(data.suffix(32)))
    }

    public var data: Data { id + publicKey }
    public var kind: SealedFileKind { .inbox }

    public func newFileKey() throws -> (key: SymmetricKey, salt: Data) {
        let sender = try HPKE.Sender(
            recipientKey: Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey), ciphersuite: PrivateKey.inboxSuite,
            info: PrivateKey.inboxPurpose
        )
        return (try sender.exportSecret(context: PrivateKey.inboxPurpose, outputByteCount: 32), sender.encapsulatedKey)
    }
}

private struct Header {
    let kind: SealedFileKind
    let keyID: Data
    let salt: Data
    let size: UInt64
    let pieceSize: Int

    init(kind: SealedFileKind, keyID: Data, salt: Data, size: UInt64) {
        (self.kind, self.keyID, self.salt, self.size) = (kind, keyID, salt, size)
        pieceSize = SealedFile.pieceSize
    }

    init(_ data: Data) throws {
        let data = Data(data)
        guard data.count == SealedFile.headerSize, data.starts(with: SealedFile.magic), data[4] == SealedFile.version,
              let kind = SealedFileKind(rawValue: data[5]) else {
            throw SealedFileError.unreadableFormat
        }
        self.kind = kind
        keyID = data[8..<16]
        salt = data[16..<48]
        size = data.bigEndian(UInt64.self, at: 48)
        pieceSize = Int(data.bigEndian(UInt32.self, at: 56))
        guard (1...(1 << 24)).contains(pieceSize), size < 1 << 48 else { throw SealedFileError.damaged }
    }

    var encoded: Data {
        SealedFile.magic + [SealedFile.version, kind.rawValue, 0, 0] + keyID + salt + Data(bigEndian: size) + Data(bigEndian: UInt32(pieceSize))
    }

    /// At least one, so an empty file is checked as well.
    var pieceCount: Int { max(1, Int((size + UInt64(pieceSize) - 1) / UInt64(pieceSize))) }
    var sealedSize: UInt64 { UInt64(SealedFile.headerSize) + size + UInt64(pieceCount * SealedFile.tagSize) }
    func plainSize(of index: Int) -> Int { Int(min(UInt64(pieceSize), size - UInt64(index) * UInt64(pieceSize))) }
}

private struct PieceBox {
    private let key: SymmetricKey
    private let context: Data

    private init(header: Header, key: SymmetricKey, path: String) {
        self.key = key
        context = header.encoded + Data(path.utf8)
    }

    static func sealing(size: UInt64, path: String, _ key: some SealingKey) throws -> (Header, PieceBox) {
        let (fileKey, salt) = try key.newFileKey()
        let header = Header(kind: key.kind, keyID: key.id, salt: salt, size: size)
        return (header, PieceBox(header: header, key: fileKey, path: path))
    }

    static func reading(_ data: Data, path: String, _ keys: PrivateKeyRing, _ kind: SealedFileKind) throws -> (Header, PieceBox) {
        let header = try Header(data)
        guard header.kind == kind else { throw SealedFileError.unreadableFormat }
        let key = try keys.find(header.keyID)
        let fileKey = switch kind {
        case .own: key.fileKey(PrivateKey.filePurpose, salt: header.salt)
        case .inbox: try key.inboxFileKey(header.salt)
        }
        return (header, PieceBox(header: header, key: fileKey, path: path))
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

extension Data {
    init(bigEndian value: some FixedWidthInteger) { self = Swift.withUnsafeBytes(of: value.bigEndian) { Data($0) } }

    func bigEndian<T: FixedWidthInteger>(_: T.Type, at offset: Int) -> T {
        dropFirst(offset).prefix(MemoryLayout<T>.size).reduce(0) { $0 << 8 | T($1) }
    }

    /// The piece at `index` when split into pieces of `size` bytes, the last of them shorter.
    fileprivate func piece(_ index: Int, of size: Int) -> Data { dropFirst(index * size).prefix(size) }
}
