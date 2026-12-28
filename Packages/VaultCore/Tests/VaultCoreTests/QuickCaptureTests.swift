// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import VaultCore

@Suite struct QuickCaptureTests {
    let vaultID = UUID()
    let masterKey = SecretBytes(randomCount: 32)

    @Test func captureRoundTrips() throws {
        let file = QuickCapture.makeKeyFile(vaultID: vaultID, masterKey: masterKey)
        let capture = QuickCapture.Capture(text: "Call the broker\n- [ ] ask about the spread", createdMs: 1_765_000_000_123)
        let sealed = QuickCapture.seal(capture, to: file)
        // Header, sealed-box overhead, and a Padmé-padded payload of at least 256 bytes.
        #expect(sealed.prefix(2) == Data([1, 3]))
        #expect(sealed.count >= 2 + Sodium.boxSealBytes + 256)
        let secretKey = try QuickCapture.secretKey(from: file, vaultID: vaultID, masterKey: masterKey)
        #expect(try QuickCapture.open(sealed, file: file, secretKey: secretKey) == capture)
    }

    @Test func sizesArePadded() {
        let file = QuickCapture.makeKeyFile(vaultID: vaultID, masterKey: masterKey)
        let short = QuickCapture.seal(.init(text: "a", createdMs: 1), to: file)
        let longer = QuickCapture.seal(.init(text: String(repeating: "b", count: 100), createdMs: 1), to: file)
        #expect(short.count == longer.count)
    }

    @Test func keyFileRoundTripsThroughJSON() throws {
        let file = QuickCapture.makeKeyFile(vaultID: vaultID, masterKey: masterKey)
        let decoded = try QuickCapture.KeyFile.decode(file.encoded())
        #expect(decoded == file)
        let json = try #require(String(data: file.encoded(), encoding: .utf8))
        #expect(json.contains("\"wrapped_secret_key\""))
        #expect(json.contains("\"v\" : 1"))
    }

    @Test func newerKeyFileVersionIsRejected() throws {
        let file = QuickCapture.makeKeyFile(vaultID: vaultID, masterKey: masterKey)
        let json = try #require(String(data: file.encoded(), encoding: .utf8)).replacingOccurrences(of: "\"v\" : 1", with: "\"v\" : 2")
        #expect(throws: VaultError.self) { try QuickCapture.KeyFile.decode(Data(json.utf8)) }
    }

    @Test func wrongMasterKeyCantUnwrap() {
        let file = QuickCapture.makeKeyFile(vaultID: vaultID, masterKey: masterKey)
        #expect(throws: VaultError.authenticationFailed) {
            try QuickCapture.secretKey(from: file, vaultID: vaultID, masterKey: SecretBytes(randomCount: 32))
        }
    }

    @Test func keyFileForAnotherVaultIsRejected() {
        let file = QuickCapture.makeKeyFile(vaultID: vaultID, masterKey: masterKey)
        #expect(throws: VaultError.vaultMismatch) {
            try QuickCapture.secretKey(from: file, vaultID: UUID(), masterKey: masterKey)
        }
    }

    @Test func swappedPublicKeyIsDetected() {
        let file = QuickCapture.makeKeyFile(vaultID: vaultID, masterKey: masterKey)
        let attacker = Sodium.boxKeyPair()
        let swapped = QuickCapture.KeyFile(version: 1, vaultID: vaultID, publicKey: attacker.publicKey, wrappedSecretKey: file.wrappedSecretKey)
        // The public key is bound into the wrap's AAD.
        #expect(throws: VaultError.authenticationFailed) {
            try QuickCapture.secretKey(from: swapped, vaultID: vaultID, masterKey: masterKey)
        }
    }

    @Test func tamperedCaptureFails() throws {
        let file = QuickCapture.makeKeyFile(vaultID: vaultID, masterKey: masterKey)
        var sealed = QuickCapture.seal(.init(text: "hello", createdMs: 1), to: file)
        sealed[sealed.count - 5] ^= 0x01
        let secretKey = try QuickCapture.secretKey(from: file, vaultID: vaultID, masterKey: masterKey)
        #expect(throws: VaultError.authenticationFailed) { try QuickCapture.open(sealed, file: file, secretKey: secretKey) }
    }

    @Test func unknownCaptureVersionIsRejected() throws {
        let file = QuickCapture.makeKeyFile(vaultID: vaultID, masterKey: masterKey)
        var sealed = QuickCapture.seal(.init(text: "hello", createdMs: 1), to: file)
        sealed[sealed.startIndex] = 2
        let secretKey = try QuickCapture.secretKey(from: file, vaultID: vaultID, masterKey: masterKey)
        #expect(throws: VaultError.self) { try QuickCapture.open(sealed, file: file, secretKey: secretKey) }
    }

    @Test func captureForAnotherVaultIsRejected() throws {
        let file = QuickCapture.makeKeyFile(vaultID: vaultID, masterKey: masterKey)
        // Same public key, but the payload names a different vault.
        let other = QuickCapture.KeyFile(version: 1, vaultID: UUID(), publicKey: file.publicKey, wrappedSecretKey: file.wrappedSecretKey)
        let sealed = QuickCapture.seal(.init(text: "hello", createdMs: 1), to: other)
        let secretKey = try QuickCapture.secretKey(from: file, vaultID: vaultID, masterKey: masterKey)
        #expect(throws: VaultError.vaultMismatch) { try QuickCapture.open(sealed, file: file, secretKey: secretKey) }
    }

    @Test func captureForAnotherKeyPairFails() throws {
        let file = QuickCapture.makeKeyFile(vaultID: vaultID, masterKey: masterKey)
        let other = QuickCapture.makeKeyFile(vaultID: vaultID, masterKey: masterKey)
        let sealed = QuickCapture.seal(.init(text: "hello", createdMs: 1), to: other)
        let secretKey = try QuickCapture.secretKey(from: file, vaultID: vaultID, masterKey: masterKey)
        #expect(throws: VaultError.authenticationFailed) { try QuickCapture.open(sealed, file: file, secretKey: secretKey) }
    }

    /// Rotating the vault's keys replaces the VMK, so a key file wrapped
    /// under the old one no longer opens: the app drains captures before
    /// rotating and then writes a fresh key file.
    @Test func keyFileStopsOpeningAfterRotation() throws {
        let test = try TestVault.make()
        let vault = test.vault
        let file = QuickCapture.makeKeyFile(vaultID: vault.vaultID, masterKey: vault.masterKeyCopy())
        _ = try QuickCapture.secretKey(from: file, vaultID: vault.vaultID, masterKey: vault.masterKeyCopy())
        let key = try PassphraseKey.derive(passphrase: test.passphrase, deviceSecret: test.deviceSecret,
                                           kdf: vault.header.kdf, vaultID: vault.vaultID)
        try vault.rotateKeys(currentPassphraseKey: key, newRecoveryPhrase: RecoveryPhrase.generate())
        #expect(throws: VaultError.authenticationFailed) {
            try QuickCapture.secretKey(from: file, vaultID: vault.vaultID, masterKey: vault.masterKeyCopy())
        }
        let fresh = QuickCapture.makeKeyFile(vaultID: vault.vaultID, masterKey: vault.masterKeyCopy())
        _ = try QuickCapture.secretKey(from: fresh, vaultID: vault.vaultID, masterKey: vault.masterKeyCopy())
    }
}
