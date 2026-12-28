// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import VaultCore

/// Known-answer tests. Expected values come from independent implementations:
/// Argon2id from OpenSSL 3.6 (`openssl kdf ... ARGON2ID`), HKDF and the
/// associated-data encoding from a short Python stdlib script, and
/// XChaCha20-Poly1305 from draft-irtf-cfrg-xchacha-03 appendix A.3.1.
/// docs/FORMAT.md lists the same vectors.
@Suite struct KnownAnswerTests {
    @Test func argon2idMatchesReferenceImplementation() throws {
        // Argon2id v1.3, t=3, m=8 MiB, p=1. Computed with OpenSSL, whose output
        // was first checked against the phc-winner-argon2 reference vector
        // ("password"/"somesalt", t=2, m=64 MiB -> 09316115...). That vector
        // can't run here because libsodium requires a 16-byte salt.
        let output = try #require(Sodium.argon2id(
            password: Data("correct horse battery staple".utf8),
            salt: hex("000102030405060708090a0b0c0d0e0f"),
            opsLimit: 3,
            memLimitBytes: 8192 * 1024
        ))
        #expect(output.hexString == "947312f62e4ac86f63c9b622f147b0061846739f53dd00f2d2236cd03db413ac")
    }

    @Test func hkdfMatchesRFC5869TestCase3() {
        let okm = Sodium.hkdfSHA256(inputKeyMaterial: SecretBytes(copying: Data(repeating: 0x0b, count: 22)),
                                    salt: Data(), info: "", outputBytes: 42)
        #expect(okm.hexString == "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8")
    }

    @Test func passphraseKEK() throws {
        let params = KDFParams(unchecked: 3, memLimitBytes: 8192 * 1024, salt: hex("000102030405060708090a0b0c0d0e0f"))
        let kek = try KeyDerivation.passphraseKEK(
            passphrase: "correct horse battery staple",
            deviceSecret: SecretBytes(copying: bytes(0x20 ... 0x3f)),
            params: params,
            vaultID: try #require(UUID(data: bytes(0xf0 ... 0xff)))
        )
        #expect(kek.hexString == "009c554fdbe2bc91c714595b25403328131d24dcd764a96d08d49dae7e607f70")
    }

    @Test func recoveryAndBackupKeys() throws {
        let vaultID = try #require(UUID(data: bytes(0xf0 ... 0xff)))
        let recoveryKey = SecretBytes(copying: bytes(0x40 ... 0x5f))
        #expect(KeyDerivation.recoveryKEK(recoveryKey: recoveryKey, vaultID: vaultID).hexString
            == "5ac4dd4ae4cd51a07daf32cb51bb6629926722d8708b9e6d1522f975e867e622")
        #expect(KeyDerivation.recoveryKeyID(recoveryKey: recoveryKey, vaultID: vaultID).hexString == "da4f208f4de0d699")
        #expect(formatRecoveryKeyID(hex("da4f208f4de0d699")) == "DA4F-208F-4DE0-D699")
        #expect(KeyDerivation.backupKey(masterKey: SecretBytes(copying: bytes(0x60 ... 0x7f)), vaultID: vaultID).hexString
            == "6b1e1ff6cd079b5e44a7556671c2b8635e4eb3675162b59e302d304ad9ccb9c2")
    }

    @Test func associatedDataEncoding() {
        let encoded = AssociatedData.encode(label: .item, fields: [Data([1, 1]), bytes(0x00 ... 0x0f), bytes(0x10 ... 0x1f), Data([1])])
        #expect(encoded.hexString == "000d6461726b6f2e76312e6974656d000400000002010100000010000102030405060708090a0b0c0d0e0f00000010101112131415161718191a1b1c1d1e1f0000000101")
    }

    @Test func xchacha20poly1305DraftVector() {
        let plaintext = Data("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.".utf8)
        let ciphertext = Sodium.aeadEncrypt(
            plaintext: plaintext,
            additionalData: hex("50515253c0c1c2c3c4c5c6c7"),
            nonce: hex("404142434445464748494a4b4c4d4e4f5051525354555657"),
            key: secret("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f")
        )
        #expect(ciphertext.hexString == "bd6d179d3e83d43b9576579493c0e939572a1700252bfaccbed2902c21396cbb731c7f1b0b4aa6440bf3a82f4eda7e39ae64c6708c54c216cb96b72e1213b4522f8c9ba40db5d945b11b69b982c1bb9e3f3fac2bc369488f76b2383565d3fff921f9664c97637da9768812f615c68b13b52e" + "c0875924c1c7987947deafd8780acf49")
    }

    @Test func padmeLengths() {
        let expected: [(Int, Int)] = [(0, 256), (1, 256), (252, 256), (253, 272), (300, 304), (1000, 1024), (5000, 5120), (100_000, 100_352)]
        for (payload, padded) in expected {
            #expect(Padding.paddedLength(forPayloadLength: payload) == padded, "payload \(payload)")
        }
    }
}

@Suite struct EnvelopeTests {
    let key = SecretBytes(randomCount: 32)
    let fields = [Data("a".utf8), Data("b".utf8)]

    @Test func roundTrip() throws {
        let sealed = Envelope.seal(Data("hello".utf8), key: key, label: .item, fields: fields)
        #expect(sealed.count == 5 + Envelope.overhead)
        #expect(try Envelope.openData(sealed, key: key, label: .item, fields: fields) == Data("hello".utf8))
    }

    @Test func everyByteIsAuthenticated() {
        let sealed = Envelope.seal(Data("hello".utf8), key: key, label: .item, fields: fields)
        for index in sealed.indices {
            var tampered = sealed
            tampered[index] ^= 0x01
            #expect(throws: VaultError.self) { try Envelope.open(tampered, key: key, label: .item, fields: fields) }
        }
    }

    @Test func contextIsBound() {
        let sealed = Envelope.seal(Data("hello".utf8), key: key, label: .item, fields: fields)
        #expect(throws: VaultError.authenticationFailed) { try Envelope.open(sealed, key: key, label: .dek, fields: fields) }
        #expect(throws: VaultError.authenticationFailed) { try Envelope.open(sealed, key: key, label: .item, fields: [Data("a".utf8)]) }
        #expect(throws: VaultError.authenticationFailed) {
            try Envelope.open(sealed, key: key, label: .item, fields: [Data("ab".utf8), Data()])
        }
        #expect(throws: VaultError.authenticationFailed) {
            try Envelope.open(sealed, key: SecretBytes(randomCount: 32), label: .item, fields: fields)
        }
    }

    @Test func truncatedInputIsRejected() {
        let sealed = Envelope.seal(Data(), key: key, label: .item, fields: fields)
        #expect(throws: VaultError.self) { try Envelope.open(sealed.dropLast(), key: key, label: .item, fields: fields) }
    }
}

@Suite struct PaddingTests {
    @Test func frameRoundTrip() throws {
        for length in [0, 1, 251, 252, 253, 4096, 70_000] {
            let payload = Sodium.randomData(count: length)
            let framed = Padding.frame(payload)
            #expect(framed.count == Padding.paddedLength(forPayloadLength: length))
            #expect(try Padding.unframe(framed) == payload)
        }
    }

    @Test func rejectsBadFraming() {
        var framed = Padding.frame(Data("x".utf8))
        framed[framed.count - 1] = 1
        #expect(throws: VaultError.self) { try Padding.unframe(framed) }
        var tooLong = Padding.frame(Data("x".utf8))
        tooLong[3] = 0xff
        #expect(throws: VaultError.self) { try Padding.unframe(tooLong) }
    }
}

@Suite struct BlobCipherTests {
    let key = SecretBytes(randomCount: 32)
    let blobID = UUID()

    @Test func roundTripAcrossChunkBoundaries() throws {
        for length in [0, 1, BlobCipher.chunkSize - 1, BlobCipher.chunkSize, BlobCipher.chunkSize + 1, 3 * BlobCipher.chunkSize + 7] {
            let plaintext = Sodium.randomData(count: length)
            let sealed = BlobCipher.encrypt(plaintext, key: key, blobID: blobID)
            #expect(try BlobCipher.decrypt(sealed, key: key, blobID: blobID) == plaintext)
        }
    }

    @Test func detectsTruncationReorderingAndSubstitution() throws {
        let plaintext = Sodium.randomData(count: 2 * BlobCipher.chunkSize + 100)
        let sealed = BlobCipher.encrypt(plaintext, key: key, blobID: blobID)
        let headerLength = 2 + Sodium.streamHeaderBytes
        let chunk = BlobCipher.chunkSize + Sodium.streamABytes

        // Drop the final chunk.
        #expect(throws: VaultError.self) {
            try BlobCipher.decrypt(sealed.prefix(headerLength + 2 * chunk), key: key, blobID: blobID)
        }
        // Swap the first two chunks.
        var swapped = sealed.prefix(headerLength)
        swapped.append(sealed.subdata(in: headerLength + chunk ..< headerLength + 2 * chunk))
        swapped.append(sealed.subdata(in: headerLength ..< headerLength + chunk))
        swapped.append(sealed.suffix(from: headerLength + 2 * chunk))
        #expect(throws: VaultError.self) { try BlobCipher.decrypt(swapped, key: key, blobID: blobID) }
        // Wrong blob ID.
        #expect(throws: VaultError.self) { try BlobCipher.decrypt(sealed, key: key, blobID: UUID()) }
        // Flipped bit.
        var flipped = sealed
        flipped[headerLength + 5] ^= 1
        #expect(throws: VaultError.self) { try BlobCipher.decrypt(flipped, key: key, blobID: blobID) }
        // Appended data.
        #expect(throws: VaultError.self) {
            try BlobCipher.decrypt(sealed + Data(repeating: 0, count: 40), key: key, blobID: blobID)
        }
    }

    @Test func sizesRevealOnlyThePadmeBucket() {
        for length in [0, 1, 100, 5_000, BlobCipher.chunkSize, 1_000_000] {
            let sealed = BlobCipher.encrypt(Data(count: length), key: key, blobID: blobID)
            #expect(sealed.count == BlobCipher.sealedLength(forPlaintextLength: length))
        }
        // Small files all look the same size.
        #expect(BlobCipher.encrypt(Data(count: 3), key: key, blobID: blobID).count
                == BlobCipher.encrypt(Data(count: 200), key: key, blobID: blobID).count)
        // Nearby large sizes share a bucket.
        #expect(BlobCipher.sealedLength(forPlaintextLength: 1_000_000) == BlobCipher.sealedLength(forPlaintextLength: 1_000_100))
        // Overhead stays within about 12%.
        let length = 3_000_001
        #expect(Double(BlobCipher.sealedLength(forPlaintextLength: length)) < Double(length) * 1.13)
    }

    @Test func streamsInSmallPiecesBothWays() throws {
        let plaintext = Sodium.randomData(count: 2 * BlobCipher.chunkSize + 12_345)
        var sealed = Data()
        var readOffset = 0
        try BlobCipher.encrypt(length: plaintext.count, key: key, blobID: blobID, read: { wanted in
            let end = min(readOffset + wanted, plaintext.count)
            defer { readOffset = end }
            return plaintext.subdata(in: readOffset ..< end)
        }, write: { sealed.append($0) })
        #expect(sealed.count == BlobCipher.sealedLength(forPlaintextLength: plaintext.count))

        // The reader hands out at most 1000 bytes at a time.
        var out = Data()
        var offset = 0
        try BlobCipher.decrypt(key: key, blobID: blobID, read: { wanted in
            let end = min(offset + min(wanted, 1000), sealed.count)
            defer { offset = end }
            return sealed.subdata(in: offset ..< end)
        }, write: { out.append($0) })
        #expect(out == plaintext)
    }

    @Test func streamingHashMatchesOneShot() throws {
        let data = Sodium.randomData(count: 3_000_000)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hash-\(UUID().uuidString)")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        #expect(try Blake2bHasher.hash(of: handle) == Sodium.blake2b256(data))
    }

    @Test func aSourceThatEndsEarlyIsAnError() {
        #expect(throws: VaultError.self) {
            try BlobCipher.encrypt(length: 10_000, key: key, blobID: blobID, read: { _ in Data(count: 10) }, write: { _ in })
        }
    }

    @Test func aForgedHugeLengthIsAnErrorNotACrash() {
        // A validly encrypted stream whose length field claims far more data
        // than it holds (only someone with the key could make one).
        let pusher = SecretStreamPusher(key: key)
        let ad = AssociatedData.encode(label: .blob, fields: [BlobCipher.header, blobID.data])
        var framed = Data()
        framed.appendBigEndian(UInt64(Int.max - 8))
        framed.append(Data(count: 248))
        let sealed = BlobCipher.header + pusher.header + pusher.push(framed, additionalData: ad, final: true)
        #expect(throws: VaultError.self) { try BlobCipher.decrypt(sealed, key: key, blobID: blobID) }
    }

    @Test func otherVersionsAreRejected() {
        var sealed = BlobCipher.encrypt(Data("x".utf8), key: key, blobID: blobID)
        sealed[0] = 2
        #expect(throws: VaultError.unsupportedFormat("blob version/suite")) {
            try BlobCipher.decrypt(sealed, key: key, blobID: blobID)
        }
    }
}

@Suite struct KDFParamsTests {
    @Test func productionFloorsAreEnforced() {
        #expect(throws: VaultError.self) { try KDFParams(opsLimit: 2, memLimitBytes: KDFParams.preferredMemLimitBytes) }
        #expect(throws: VaultError.self) { try KDFParams(opsLimit: 3, memLimitBytes: 64 << 20) }
        #expect((try? KDFParams(opsLimit: 3, memLimitBytes: 128 << 20)) != nil)
    }

    @Test func encodingIsStable() {
        let params = KDFParams(unchecked: 3, memLimitBytes: 256 << 20, salt: bytes(0x00 ... 0x0f))
        #expect(params.encoded.hexString == "01" + "0000000000000003" + "0000000010000000" + "000102030405060708090a0b0c0d0e0f")
    }

    @Test func passphrasesAreNFKDNormalized() {
        // "é" precomposed (U+00E9) and decomposed (e + U+0301) hash the same.
        #expect(KeyDerivation.normalizedPassphrase("caf\u{00e9}") == KeyDerivation.normalizedPassphrase("cafe\u{0301}"))
        #expect(KeyDerivation.normalizedPassphrase(" padded ") == Data(" padded ".utf8))
    }
}

@Suite struct SecretBytesTests {
    @Test func comparisonAndCopying() {
        let a = SecretBytes(copying: Data([1, 2, 3]))
        #expect(a.constantTimeEquals(SecretBytes(copying: Data([1, 2, 3]))))
        #expect(!a.constantTimeEquals(SecretBytes(copying: Data([1, 2, 4]))))
        #expect(!a.constantTimeEquals(SecretBytes(copying: Data([1, 2]))))
        #expect(SecretBytes.concatenating([a, SecretBytes(copying: Data([9]))]).hexString == "01020309")
    }
}
