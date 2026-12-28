// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Chunked, padded encryption for attachments, using libsodium's
/// secretstream (docs/FORMAT.md §14):
///
///     u8 version (1) || u8 suite (2 = secretstream XChaCha20-Poly1305) || stream header (24) || chunk*
///
/// The stream's plaintext is framed and padded, so a blob's size reveals
/// only its Padmé bucket, not the exact file size:
///
///     u64be(len) || data || zero bytes up to padme(max(8 + len, 256))
///
/// That framed plaintext is cut into 64 KiB chunks; each ciphertext chunk is
/// the plaintext chunk plus 17 bytes. The last chunk carries the FINAL tag,
/// so truncation, reordering and appended data are all detected. Every
/// chunk's associated data is `AAD("darko.v1.blob", [header, blob_id])`.
///
/// Both directions stream: a large file never has to fit in memory.
public enum BlobCipher {
    public static let chunkSize = 64 * 1024
    static let version: UInt8 = 1
    static let suiteSecretStream: UInt8 = 2
    static var header: Data { Data([version, suiteSecretStream]) }
    static let minimumPaddedLength = 256

    /// Bytes before the first chunk.
    static var prefixLength: Int { 2 + Sodium.streamHeaderBytes }

    /// The framed, padded plaintext length for `length` bytes of data.
    public static func paddedLength(forPlaintextLength length: Int) -> Int {
        Padding.padme(max(8 + length, minimumPaddedLength))
    }

    /// The size of the encrypted file for `length` bytes of data.
    public static func sealedLength(forPlaintextLength length: Int) -> Int {
        let padded = paddedLength(forPlaintextLength: length)
        let chunks = (padded + chunkSize - 1) / chunkSize
        return prefixLength + padded + chunks * Sodium.streamABytes
    }

    // MARK: Streaming

    /// Encrypts exactly `length` bytes, read from `read` (called with the
    /// largest number of bytes wanted; returning fewer than asked, or empty
    /// data, means the source ended early, which is an error), writing the
    /// encrypted blob through `write` piece by piece.
    public static func encrypt(length: Int, key: SecretBytes, blobID: UUID,
                               read: (Int) throws -> Data, write: (Data) throws -> Void) throws {
        precondition(length >= 0)
        let pusher = SecretStreamPusher(key: key)
        let ad = AssociatedData.encode(label: .blob, fields: [header, blobID.data])
        try write(header + pusher.header)

        let padded = paddedLength(forPlaintextLength: length)
        var framePrefix = Data()
        framePrefix.appendBigEndian(UInt64(length))
        var produced = 0          // framed plaintext bytes produced so far
        var dataRemaining = length
        while produced < padded {
            var chunk = Data()
            chunk.reserveCapacity(min(chunkSize, padded - produced))
            while chunk.count < chunkSize && produced + chunk.count < padded {
                let position = produced + chunk.count
                let room = chunkSize - chunk.count
                if position < 8 {
                    chunk.append(framePrefix.subdata(in: position ..< min(8, position + room)))
                } else if dataRemaining > 0 {
                    let wanted = min(room, dataRemaining)
                    let piece = try read(wanted)
                    guard piece.count == wanted else { throw VaultError.invalidArgument("the file changed while it was being added") }
                    chunk.append(piece)
                    dataRemaining -= wanted
                } else {
                    chunk.append(Data(count: min(room, padded - position)))
                }
            }
            produced += chunk.count
            try write(pusher.push(chunk, additionalData: ad, final: produced == padded))
            chunk.resetBytes(in: 0 ..< chunk.count)
        }
    }

    /// Decrypts a blob read through `read` (called with the largest number of
    /// bytes wanted; empty data means the end), handing the plaintext to
    /// `write` piece by piece. Throws if anything doesn't check out; by then
    /// some plaintext may already have been written, so callers writing to a
    /// file must delete it on failure.
    public static func decrypt(key: SecretBytes, blobID: UUID,
                               read: (Int) throws -> Data, write: (Data) throws -> Void) throws {
        let prefix = try readFully(prefixLength, read)
        guard prefix.count == prefixLength else { throw VaultError.corrupted("blob is too short") }
        guard prefix.prefix(2) == header else { throw VaultError.unsupportedFormat("blob version/suite") }
        guard let puller = SecretStreamPuller(key: key, header: prefix.subdata(in: 2 ..< prefixLength)) else {
            throw VaultError.corrupted("blob stream header")
        }
        let ad = AssociatedData.encode(label: .blob, fields: [header, blobID.data])
        let cipherChunk = chunkSize + Sodium.streamABytes

        var position = 0          // framed plaintext bytes seen so far
        var length: Int?
        var lengthBytes = Data()
        var sawFinal = false
        while true {
            let sealedChunk = try readFully(cipherChunk, read)
            if sealedChunk.isEmpty { break }
            guard !sawFinal else { throw VaultError.corrupted("data after final chunk") }
            guard let pulled = puller.pull(sealedChunk, additionalData: ad) else {
                throw VaultError.authenticationFailed
            }
            var chunk = pulled.0
            let isFinal = pulled.isFinal
            defer { chunk.resetBytes(in: 0 ..< chunk.count) }
            sawFinal = isFinal
            var offset = 0
            if length == nil {
                let take = min(8 - lengthBytes.count, chunk.count)
                lengthBytes.append(chunk.prefix(take))
                offset = take
                if lengthBytes.count == 8 {
                    let value = lengthBytes.readBigEndianUInt64(at: 0)
                    guard value <= UInt64(Int.max - 8) else { throw VaultError.corrupted("blob length is out of range") }
                    length = Int(value)
                }
            }
            if let length {
                let dataEnd = 8 + length
                let chunkStart = position + offset
                let chunkEnd = position + chunk.count
                if chunkStart < dataEnd {
                    let end = min(chunkEnd, dataEnd)
                    try write(chunk.subdata(in: offset ..< offset + (end - chunkStart)))
                }
                // Everything after the data must be zero padding.
                let paddingStart = max(chunkStart, dataEnd) - position
                if paddingStart < chunk.count, !chunk[chunk.startIndex + paddingStart ..< chunk.endIndex].allSatisfy({ $0 == 0 }) {
                    throw VaultError.corrupted("nonzero padding")
                }
            }
            position += chunk.count
        }
        guard sawFinal else { throw VaultError.corrupted("blob is truncated") }
        // `length` is checked against what was actually decrypted before it's
        // used in arithmetic, so a forged length can't overflow.
        guard let length, length <= position - 8, position == paddedLength(forPlaintextLength: length) else {
            throw VaultError.corrupted("blob length doesn't match its padding")
        }
    }

    /// Reads until `count` bytes or the end.
    private static func readFully(_ count: Int, _ read: (Int) throws -> Data) throws -> Data {
        var out = Data()
        while out.count < count {
            let piece = try read(count - out.count)
            if piece.isEmpty { break }
            out.append(piece)
        }
        return out
    }

    // MARK: In memory

    public static func encrypt(_ plaintext: Data, key: SecretBytes, blobID: UUID) -> Data {
        var out = Data()
        out.reserveCapacity(sealedLength(forPlaintextLength: plaintext.count))
        var offset = plaintext.startIndex
        // Reading from memory can't fail.
        try! encrypt(length: plaintext.count, key: key, blobID: blobID, read: { count in
            let end = min(offset + count, plaintext.endIndex)
            defer { offset = end }
            return plaintext.subdata(in: offset ..< end)
        }, write: { out.append($0) })
        return out
    }

    public static func decrypt(_ sealed: Data, key: SecretBytes, blobID: UUID) throws(VaultError) -> Data {
        var out = Data()
        var offset = sealed.startIndex
        do {
            try decrypt(key: key, blobID: blobID, read: { count in
                let end = min(offset + count, sealed.endIndex)
                defer { offset = end }
                return sealed.subdata(in: offset ..< end)
            }, write: { out.append($0) })
        } catch let error as VaultError {
            out.resetBytes(in: 0 ..< out.count)
            throw error
        } catch {
            throw .corrupted("blob")
        }
        return out
    }
}
