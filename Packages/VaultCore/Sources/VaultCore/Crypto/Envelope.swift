// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Domain-separation labels. Every encryption in the format uses exactly one,
/// so a ciphertext made for one purpose can never be accepted for another.
/// The byte-level meaning of each label's fields is in docs/FORMAT.md.
enum Label: String {
    case vmkPassphrase = "darko.v1.vmk.passphrase"
    case vmkRecovery = "darko.v1.vmk.recovery"
    case spaceKey = "darko.v1.space-key"
    case dek = "darko.v1.dek"
    case item = "darko.v1.item"
    case blob = "darko.v1.blob"
    case backupManifest = "darko.v1.backup.manifest"
    case backupObject = "darko.v1.backup.object"
    case inboxKey = "darko.v1.inbox-key"
}

/// Canonical, length-prefixed encoding of associated data:
///
///     u16be(len(label)) || label || u16be(field_count) || (u32be(len(field)) || field)*
///
/// Length prefixes make the encoding injective, so two different field lists
/// can never produce the same bytes.
enum AssociatedData {
    static func encode(label: Label, fields: [Data]) -> Data {
        var out = Data()
        let labelBytes = Data(label.rawValue.utf8)
        out.appendBigEndian(UInt16(labelBytes.count))
        out.append(labelBytes)
        out.appendBigEndian(UInt16(fields.count))
        for field in fields {
            out.appendBigEndian(UInt32(field.count))
            out.append(field)
        }
        return out
    }
}

/// A sealed blob:
///
///     u8 version (1) || u8 suite (1 = XChaCha20-Poly1305-IETF) || nonce (24) || ciphertext || tag (16)
///
/// The two header bytes are always the first associated-data field, so they
/// cannot be altered without detection.
enum Envelope {
    static let version: UInt8 = 1
    static let suiteXChaCha20Poly1305: UInt8 = 1
    static var header: Data { Data([version, suiteXChaCha20Poly1305]) }
    static var overhead: Int { 2 + Sodium.aeadNonceBytes + Sodium.aeadTagBytes }

    static func seal(
        _ plaintext: some ContiguousBytes,
        key: SecretBytes,
        label: Label,
        fields: [Data]
    ) -> Data {
        let nonce = Sodium.randomData(count: Sodium.aeadNonceBytes)
        return seal(plaintext, key: key, label: label, fields: fields, nonce: nonce)
    }

    /// Deterministic variant, used only to produce known-answer test vectors.
    static func seal(
        _ plaintext: some ContiguousBytes,
        key: SecretBytes,
        label: Label,
        fields: [Data],
        nonce: Data
    ) -> Data {
        let ad = AssociatedData.encode(label: label, fields: [header] + fields)
        var out = header
        out.append(nonce)
        out.append(Sodium.aeadEncrypt(plaintext: plaintext, additionalData: ad, nonce: nonce, key: key))
        return out
    }

    static func open(
        _ sealed: Data,
        key: SecretBytes,
        label: Label,
        fields: [Data]
    ) throws(VaultError) -> SecretBytes {
        let bytes = Data(sealed)
        guard bytes.count >= overhead else { throw .corrupted("sealed value is too short") }
        let headerBytes = bytes.prefix(2)
        guard headerBytes == header else {
            throw .unsupportedFormat("envelope version \(bytes[bytes.startIndex]) suite \(bytes[bytes.startIndex + 1])")
        }
        let nonce = bytes.subdata(in: 2 ..< 2 + Sodium.aeadNonceBytes)
        let ciphertext = bytes.subdata(in: 2 + Sodium.aeadNonceBytes ..< bytes.count)
        let ad = AssociatedData.encode(label: label, fields: [Data(headerBytes)] + fields)
        guard let plaintext = Sodium.aeadDecrypt(ciphertext: ciphertext, additionalData: ad, nonce: nonce, key: key) else {
            throw .authenticationFailed
        }
        return plaintext
    }

    static func openData(
        _ sealed: Data,
        key: SecretBytes,
        label: Label,
        fields: [Data]
    ) throws(VaultError) -> Data {
        let secret = try open(sealed, key: key, label: label, fields: fields)
        return secret.withUnsafeBytes { Data($0) }
    }
}

/// Length framing plus Padmé padding, applied to note content and backup
/// records before encryption so ciphertext sizes reveal less:
///
///     u32be(len) || payload || zero bytes up to padme(max(4 + len, 256))
enum Padding {
    static let minimumPaddedLength = 256

    /// Padmé (Nikitin et al., PETS 2019): leaks O(log log L) bits of the length
    /// with at most ~12% overhead.
    static func padme(_ length: Int) -> Int {
        guard length > 1 else { return length }
        let e = Int.bitWidth - 1 - length.leadingZeroBitCount // floor(log2(L))
        let s = Int.bitWidth - e.leadingZeroBitCount         // floor(log2(E)) + 1
        let lastBits = e - s
        let mask = (1 << lastBits) - 1
        return (length + mask) & ~mask
    }

    static func paddedLength(forPayloadLength length: Int) -> Int {
        padme(max(4 + length, minimumPaddedLength))
    }

    static func frame(_ payload: Data) -> Data {
        var out = Data()
        out.reserveCapacity(paddedLength(forPayloadLength: payload.count))
        out.appendBigEndian(UInt32(payload.count))
        out.append(payload)
        out.append(Data(count: paddedLength(forPayloadLength: payload.count) - out.count))
        return out
    }

    static func unframe(_ framed: Data) throws(VaultError) -> Data {
        let bytes = Data(framed)
        guard bytes.count >= 4 else { throw .corrupted("framed payload is too short") }
        let length = Int(bytes.readBigEndianUInt32(at: 0))
        guard length <= bytes.count - 4 else { throw .corrupted("framed payload length is out of range") }
        // Padding must be all zeros: a reader that ignored it would accept
        // values a correct writer never produces.
        guard bytes[(4 + length)...].allSatisfy({ $0 == 0 }) else { throw .corrupted("nonzero padding") }
        return bytes.subdata(in: 4 ..< 4 + length)
    }
}

extension Data {
    mutating func appendBigEndian(_ value: UInt16) {
        append(contentsOf: [UInt8(value >> 8), UInt8(value & 0xff)])
    }

    mutating func appendBigEndian(_ value: UInt32) {
        append(contentsOf: (0 ..< 4).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    mutating func appendBigEndian(_ value: UInt64) {
        append(contentsOf: (0 ..< 8).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    static func bigEndian(_ value: UInt32) -> Data {
        var data = Data()
        data.appendBigEndian(value)
        return data
    }

    static func bigEndian(_ value: UInt64) -> Data {
        var data = Data()
        data.appendBigEndian(value)
        return data
    }

    /// Reads a big-endian integer at an offset relative to `startIndex`.
    func readBigEndianUInt32(at offset: Int) -> UInt32 {
        let start = startIndex + offset
        return self[start ..< start + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }

    func readBigEndianUInt64(at offset: Int) -> UInt64 {
        let start = startIndex + offset
        return self[start ..< start + 8].reduce(0) { $0 << 8 | UInt64($1) }
    }
}
