// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// An encrypted attachment file as the vault and backups record it: its ID,
/// the size of the encrypted file, and the BLAKE2b-256 of the encrypted file.
/// Nothing here is secret; the key lives in the note's payload.
public struct BlobRecord: Equatable, Hashable, Sendable {
    public let id: UUID
    public let byteCount: Int64
    public let hash: Data

    public init(id: UUID, byteCount: Int64, hash: Data) {
        self.id = id
        self.byteCount = byteCount
        self.hash = hash
    }
}

/// Encrypted attachment files in a vault's `blobs/` folder
/// (docs/FORMAT.md §10.12). These functions don't need an open vault, so
/// slow work (encrypting a large file, decrypting for export) can run off
/// the main actor; recording a blob in the database is `Vault`'s job.
public enum BlobFiles {
    public static let maximumPlaintextLength = 100 * 1024 * 1024
    static let fileExtension = "blob"
    /// Files written but not recorded, and temporary files, younger than this
    /// are left alone by garbage collection (an import may be in progress).
    public static let orphanGracePeriod: TimeInterval = 60 * 60

    public static func directory(in vaultDirectory: URL) -> URL {
        vaultDirectory.appendingPathComponent("blobs", isDirectory: true)
    }

    public static func url(_ id: UUID, in vaultDirectory: URL) -> URL {
        directory(in: vaultDirectory).appendingPathComponent("\(id.data.hexString).\(fileExtension)")
    }

    static func id(fromFileName name: String) -> UUID? {
        guard name.hasSuffix(".\(fileExtension)") else { return nil }
        return Data(hexString: String(name.dropLast(fileExtension.count + 1))).flatMap(UUID.init(data:))
    }

    static func prepareDirectory(in vaultDirectory: URL) throws(VaultError) {
        let url = directory(in: vaultDirectory)
        do {
            #if os(iOS)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.protectionKey: FileProtectionType.complete])
            #else
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            #endif
        } catch {
            throw .io("could not create the attachments folder: \(error.localizedDescription)")
        }
    }

    /// Creates an empty file only this app can read while the phone is unlocked.
    static func createProtectedFile(at url: URL) throws {
        #if os(iOS)
        let attributes: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete, .posixPermissions: 0o600]
        #else
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        #endif
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: attributes) else {
            throw VaultError.io("could not create \(url.lastPathComponent)")
        }
    }

    /// Creates a new file and opens it for writing, failing if anything
    /// (a file, a folder, a link) already has that name: an atomic
    /// `O_CREAT | O_EXCL`, so nothing is ever overwritten or truncated.
    public static func createExclusively(at url: URL, permissions: mode_t = 0o600) throws -> FileHandle {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, permissions)
        guard descriptor >= 0 else {
            if errno == EEXIST { throw VaultError.invalidArgument("\(url.lastPathComponent) already exists") }
            throw VaultError.io("could not create \(url.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    // MARK: Writing

    /// Encrypts `length` bytes from `read` into a new blob file with a fresh
    /// ID. The file appears under its final name only once it's complete.
    /// The caller records it with `Vault.update(_:_:adding:)`; until then it's
    /// an unrecorded file that garbage collection removes after a while.
    public static func write(length: Int, key: SecretBytes, in vaultDirectory: URL,
                             read: (Int) throws -> Data) throws -> BlobRecord {
        guard length >= 0, length <= maximumPlaintextLength else {
            throw VaultError.invalidArgument("attachments can be at most \(maximumPlaintextLength / (1024 * 1024)) MB")
        }
        try prepareDirectory(in: vaultDirectory)
        let id = UUID()
        let temporary = directory(in: vaultDirectory).appendingPathComponent(".\(UUID().uuidString).tmp")
        try createProtectedFile(at: temporary)
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            let hasher = Blake2bHasher()
            var written: Int64 = 0
            do {
                try BlobCipher.encrypt(length: length, key: key, blobID: id, read: read) { piece in
                    hasher.update(piece)
                    try handle.write(contentsOf: piece)
                    written += Int64(piece.count)
                }
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            let destination = url(id, in: vaultDirectory)
            try FileManager.default.moveItem(at: temporary, to: destination)
            return BlobRecord(id: id, byteCount: written, hash: hasher.finish())
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    /// Encrypts data that's already in memory (a photo, a thumbnail).
    public static func write(_ data: Data, key: SecretBytes, in vaultDirectory: URL) throws -> BlobRecord {
        var offset = data.startIndex
        return try write(length: data.count, key: key, in: vaultDirectory) { count in
            let end = min(offset + count, data.endIndex)
            defer { offset = end }
            return data.subdata(in: offset ..< end)
        }
    }

    /// Encrypts a file, reading it in pieces. The size is taken up front, and
    /// a file that changes size while it's read is refused. Returns the blob
    /// and the plaintext length that was encrypted.
    public static func write(contentsOf source: URL, key: SecretBytes, in vaultDirectory: URL) throws -> (record: BlobRecord, length: Int) {
        let size = (try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.intValue ?? -1
        guard size >= 0 else { throw VaultError.io("could not read the size of \(source.lastPathComponent)") }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw VaultError.invalidArgument("folders and packages can't be attached; zip it first")
        }
        guard size <= maximumPlaintextLength else {
            throw VaultError.invalidArgument("attachments can be at most \(maximumPlaintextLength / (1024 * 1024)) MB")
        }
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        let record = try write(length: size, key: key, in: vaultDirectory) { count in
            try handle.read(upToCount: count) ?? Data()
        }
        // A file that grew while it was read is refused too.
        if let extra = try handle.read(upToCount: 1), !extra.isEmpty {
            try? FileManager.default.removeItem(at: url(record.id, in: vaultDirectory))
            throw VaultError.invalidArgument("the file changed while it was being added")
        }
        return (record, size)
    }

    // MARK: Reading

    /// Decrypts a whole blob into memory (for showing a photo or PDF).
    public static func read(_ id: UUID, key: SecretBytes, in vaultDirectory: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url(id, in: vaultDirectory))
        defer { try? handle.close() }
        var out = Data()
        do {
            try BlobCipher.decrypt(key: key, blobID: id, read: { try handle.read(upToCount: $0) ?? Data() },
                                   write: { out.append($0) })
        } catch {
            out.resetBytes(in: 0 ..< out.count)
            throw error
        }
        return out
    }

    /// Decrypts a blob piece by piece into `write` (for exporting a large file).
    public static func decrypt(_ id: UUID, key: SecretBytes, in vaultDirectory: URL, write: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url(id, in: vaultDirectory))
        defer { try? handle.close() }
        try BlobCipher.decrypt(key: key, blobID: id, read: { try handle.read(upToCount: $0) ?? Data() }, write: write)
    }

    /// Reads an encrypted file in 1 MiB pieces.
    static func stream(_ url: URL, _ body: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            try body(chunk)
        }
    }

    /// Writes an encrypted blob that arrives in pieces (from a backup) to
    /// `destination`, atomically, checking its size and hash. Nothing is left
    /// behind if they don't match.
    static func copyVerified(_ record: BlobRecord, to destination: URL, protected: Bool,
                             source: ((Data) throws -> Void) throws -> Void) throws {
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        if protected {
            try createProtectedFile(at: temporary)
        } else {
            guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
                throw VaultError.io("could not create \(temporary.lastPathComponent)")
            }
        }
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            let hasher = Blake2bHasher()
            var count: Int64 = 0
            do {
                try source { piece in
                    hasher.update(piece)
                    count += Int64(piece.count)
                    guard count <= record.byteCount else { throw VaultError.corrupted("attachment \(record.id) is too long") }
                    try handle.write(contentsOf: piece)
                }
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            guard count == record.byteCount, hasher.finish() == record.hash else {
                throw VaultError.corrupted("attachment \(record.id) doesn't match its hash")
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: destination)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    /// True if the file at `url` has `record`'s size and hash.
    static func matches(_ url: URL, _ record: BlobRecord) -> Bool {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
              size.int64Value == record.byteCount,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? Blake2bHasher.hash(of: handle)) == record.hash
    }
}
