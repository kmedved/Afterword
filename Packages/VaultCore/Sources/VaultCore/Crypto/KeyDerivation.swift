// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Argon2id settings for the passphrase. Stored in the vault header and bound
/// into the associated data of the passphrase-wrapped master key.
public struct KDFParams: Equatable, Sendable {
    /// Format code for Argon2id v1.3 (not libsodium's internal constant).
    public static let argon2id13: UInt8 = 1

    public static let minimumOpsLimit: UInt64 = 3
    /// Upper bounds accepted when reading a header. A tampered header can't
    /// unlock anything, but without bounds it could make unlocking hang.
    public static let maximumOpsLimit: UInt64 = 64
    public static let maximumMemLimitBytes: UInt64 = 1 << 30
    public static let minimumMemLimitBytes: UInt64 = 128 << 20
    public static let preferredMemLimitBytes: UInt64 = 256 << 20
    public static let saltBytes = 16

    public let algorithm: UInt8
    public let opsLimit: UInt64
    public let memLimitBytes: UInt64
    public let salt: Data

    /// Parameters for a new vault. Refuses anything below the production floors.
    public init(opsLimit: UInt64, memLimitBytes: UInt64, salt: Data? = nil) throws(VaultError) {
        guard opsLimit >= Self.minimumOpsLimit else {
            throw .weakKDFParameters("opsLimit \(opsLimit) < \(Self.minimumOpsLimit)")
        }
        guard memLimitBytes >= Self.minimumMemLimitBytes else {
            throw .weakKDFParameters("memLimit \(memLimitBytes) < \(Self.minimumMemLimitBytes)")
        }
        self.init(unchecked: opsLimit, memLimitBytes: memLimitBytes, salt: salt ?? Sodium.randomData(count: Self.saltBytes))
    }

    /// No floor checks. Used when reading an existing header (the values are
    /// authenticated by the wrapped key) and by tests that need fast hashing.
    init(unchecked opsLimit: UInt64, memLimitBytes: UInt64, salt: Data, algorithm: UInt8 = argon2id13) {
        self.algorithm = algorithm
        self.opsLimit = opsLimit
        self.memLimitBytes = memLimitBytes
        self.salt = salt
    }

    /// `u8 algorithm || u64be opsLimit || u64be memLimitBytes || salt(16)`.
    var encoded: Data {
        var out = Data([algorithm])
        out.appendBigEndian(opsLimit)
        out.appendBigEndian(memLimitBytes)
        out.append(salt)
        return out
    }

    /// Picks parameters that take roughly `targetSeconds` on this device.
    /// Tries 256 MiB first and falls back to 128 MiB if the allocation fails.
    /// Takes about one hashing run to measure.
    public static func calibrate(targetSeconds: Double = 0.85) throws(VaultError) -> KDFParams {
        let salt = Sodium.randomData(count: saltBytes)
        let probe = Data("calibration".utf8)
        for memory in [preferredMemLimitBytes, minimumMemLimitBytes] {
            let start = DispatchTime.now().uptimeNanoseconds
            guard Sodium.argon2id(password: probe, salt: salt, opsLimit: minimumOpsLimit, memLimitBytes: memory) != nil else {
                continue
            }
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            let scaled = Double(minimumOpsLimit) * targetSeconds / max(seconds, 0.001)
            let ops = min(max(UInt64(scaled.rounded()), minimumOpsLimit), 32)
            return try KDFParams(opsLimit: ops, memLimitBytes: memory, salt: salt)
        }
        throw .kdfFailed
    }
}

public enum KeyDerivation {
    public static let deviceSecretBytes = 32

    /// `KEK = HKDF-SHA256(ikm = Argon2id(NFKD(passphrase)) || deviceSecret, salt = vault_id, info = "darko.v1.kek")`.
    ///
    /// Slow by design (Argon2id). Safe to call off the main thread.
    public static func passphraseKEK(
        passphrase: String,
        deviceSecret: SecretBytes,
        params: KDFParams,
        vaultID: UUID
    ) throws(VaultError) -> SecretBytes {
        guard deviceSecret.count == deviceSecretBytes else { throw .invalidArgument("device secret must be 32 bytes") }
        guard params.algorithm == KDFParams.argon2id13 else { throw .unsupportedFormat("KDF algorithm \(params.algorithm)") }
        guard params.opsLimit <= KDFParams.maximumOpsLimit, params.memLimitBytes <= KDFParams.maximumMemLimitBytes else {
            throw .unsupportedFormat("passphrase hashing settings are out of range")
        }
        var passwordBytes = normalizedPassphrase(passphrase)
        defer { passwordBytes.wipe() }
        guard let stretched = Sodium.argon2id(
            password: passwordBytes,
            salt: params.salt,
            opsLimit: params.opsLimit,
            memLimitBytes: params.memLimitBytes
        ) else { throw .kdfFailed }
        let ikm = SecretBytes.concatenating([stretched, deviceSecret])
        return Sodium.hkdfSHA256(inputKeyMaterial: ikm, salt: vaultID.data, info: "darko.v1.kek", outputBytes: 32)
    }

    /// Unicode NFKD, then UTF-8. Whitespace is significant and kept as typed.
    static func normalizedPassphrase(_ passphrase: String) -> Data {
        Data(passphrase.decomposedStringWithCompatibilityMapping.utf8)
    }

    /// `RKEK = HKDF-SHA256(ikm = recovery key, salt = vault_id, info = "darko.v1.rkek")`.
    static func recoveryKEK(recoveryKey: SecretBytes, vaultID: UUID) -> SecretBytes {
        Sodium.hkdfSHA256(inputKeyMaterial: recoveryKey, salt: vaultID.data, info: "darko.v1.rkek", outputBytes: 32)
    }

    /// Non-secret 8-byte identifier printed on the Emergency Kit and stored in
    /// backup headers, so people can tell which kit opens which backup.
    static func recoveryKeyID(recoveryKey: SecretBytes, vaultID: UUID) -> Data {
        let id = Sodium.hkdfSHA256(inputKeyMaterial: recoveryKey, salt: vaultID.data, info: "darko.v1.recovery-key-id", outputBytes: 8)
        return id.withUnsafeBytes { Data($0) }
    }

    /// Key that encrypts backup manifests and objects.
    static func backupKey(masterKey: SecretBytes, vaultID: UUID) -> SecretBytes {
        Sodium.hkdfSHA256(inputKeyMaterial: masterKey, salt: vaultID.data, info: "darko.v1.backup-key", outputBytes: 32)
    }
}

/// Formats an 8-byte Recovery Key ID as `XXXX-XXXX-XXXX-XXXX`.
public func formatRecoveryKeyID(_ id: Data) -> String {
    let hex = id.hexString.uppercased()
    return stride(from: 0, to: hex.count, by: 4).map { offset -> String in
        let start = hex.index(hex.startIndex, offsetBy: offset)
        let end = hex.index(start, offsetBy: min(4, hex.count - offset))
        return String(hex[start ..< end])
    }.joined(separator: "-")
}

extension UUID {
    /// The 16 raw bytes, in RFC 4122 order.
    public var data: Data {
        withUnsafeBytes(of: uuid) { Data($0) }
    }

    public init?(data: Data) {
        guard data.count == 16 else { return nil }
        let bytes = [UInt8](data)
        self.init(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                         bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
