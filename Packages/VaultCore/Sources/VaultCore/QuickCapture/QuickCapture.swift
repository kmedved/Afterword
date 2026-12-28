// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Quick Capture: notes written while the vault is locked (docs/FORMAT.md §17).
///
/// While unlocked, the app keeps an X25519 key pair for the vault. Its secret
/// key is wrapped by the VMK (label `darko.v1.inbox-key`); its public key sits
/// beside it in plain text. While locked, a capture is encrypted to the public
/// key with a libsodium sealed box, so writing one needs no secret and reading
/// one needs the unlocked vault. On the next unlock the app opens each
/// capture, saves it as an ordinary note, and deletes the capture file.
public enum QuickCapture {
    public static let keyFileVersion = 1
    public static let captureVersion = 1
    /// `u8 version (1) || u8 suite (3 = X25519 sealed box)` in front of every capture.
    static let captureHeader = Data([1, 3])

    /// `inbox-key.json`: nothing in it is secret.
    public struct KeyFile: Codable, Equatable, Sendable {
        public let version: Int
        public let vaultID: UUID
        public let publicKey: Data
        public let wrappedSecretKey: Data

        enum CodingKeys: String, CodingKey {
            case version = "v", vaultID = "vault_id", publicKey = "public_key", wrappedSecretKey = "wrapped_secret_key"
        }

        public func encoded() -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
            return (try? encoder.encode(self)) ?? Data()
        }

        public static func decode(_ data: Data) throws(VaultError) -> KeyFile {
            let file: KeyFile
            do { file = try JSONDecoder().decode(KeyFile.self, from: data) } catch {
                throw .unsupportedFormat("quick capture key: \(error)")
            }
            guard file.version == keyFileVersion else { throw .unsupportedFormat("quick capture key version \(file.version)") }
            guard file.publicKey.count == Sodium.boxPublicKeyBytes else { throw .corrupted("quick capture public key") }
            return file
        }
    }

    /// One note written while locked.
    public struct Capture: Equatable, Sendable {
        public let text: String
        public let createdMs: Int64

        public init(text: String, createdMs: Int64) {
            self.text = text
            self.createdMs = createdMs
        }
    }

    /// The JSON inside a capture's sealed box. A sealed box has no associated
    /// data, so the vault it was written for is bound inside it.
    struct Payload: Codable {
        let version: Int
        let vaultID: UUID
        let text: String
        let createdMs: Int64

        enum CodingKeys: String, CodingKey {
            case version = "v", vaultID = "vault_id", text, createdMs = "created_ms"
        }
    }

    // MARK: Unlocked side

    /// A new key pair for this vault, its secret key wrapped by the VMK.
    public static func makeKeyFile(vaultID: UUID, masterKey: SecretBytes) -> KeyFile {
        let pair = Sodium.boxKeyPair()
        let wrapped = Envelope.seal(pair.secretKey, key: masterKey, label: .inboxKey, fields: [vaultID.data, pair.publicKey])
        return KeyFile(version: keyFileVersion, vaultID: vaultID, publicKey: pair.publicKey, wrappedSecretKey: wrapped)
    }

    /// Unwraps the secret key, after checking the file belongs to this vault
    /// and that its public key really is the secret key's.
    public static func secretKey(from file: KeyFile, vaultID: UUID, masterKey: SecretBytes) throws(VaultError) -> SecretBytes {
        guard file.vaultID == vaultID else { throw .vaultMismatch }
        let secretKey = try Envelope.open(file.wrappedSecretKey, key: masterKey, label: .inboxKey, fields: [vaultID.data, file.publicKey])
        guard secretKey.count == Sodium.boxSecretKeyBytes, Sodium.boxPublicKey(forSecretKey: secretKey) == file.publicKey else {
            throw .authenticationFailed
        }
        return secretKey
    }

    /// Opens a capture made for this key file's vault.
    public static func open(_ sealed: Data, file: KeyFile, secretKey: SecretBytes) throws(VaultError) -> Capture {
        let bytes = Data(sealed)
        guard bytes.count > captureHeader.count + Sodium.boxSealBytes else { throw .corrupted("capture is too short") }
        guard bytes.prefix(2) == captureHeader else {
            throw .unsupportedFormat("capture version \(bytes[bytes.startIndex]) suite \(bytes[bytes.startIndex + 1])")
        }
        guard let framed = Sodium.openSealedBox(bytes.subdata(in: 2 ..< bytes.count), publicKey: file.publicKey, secretKey: secretKey) else {
            throw .authenticationFailed
        }
        let json = try Padding.unframe(framed.withUnsafeBytes { Data($0) })
        let payload: Payload
        do { payload = try JSONDecoder().decode(Payload.self, from: json) } catch {
            throw .corrupted("capture payload: \(error)")
        }
        guard payload.version >= 1, payload.version <= captureVersion else { throw .unsupportedFormat("capture payload version \(payload.version)") }
        guard payload.vaultID == file.vaultID else { throw .vaultMismatch }
        return Capture(text: payload.text, createdMs: payload.createdMs)
    }

    // MARK: Locked side

    /// Encrypts a capture to the vault's public key. Needs no secret.
    public static func seal(_ capture: Capture, to file: KeyFile) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = Payload(version: captureVersion, vaultID: file.vaultID, text: capture.text, createdMs: capture.createdMs)
        let json = (try? encoder.encode(payload)) ?? Data()
        return captureHeader + Sodium.sealBox(Padding.frame(json), publicKey: file.publicKey)
    }
}
