// SPDX-License-Identifier: GPL-3.0-or-later

import Clibsodium
import Foundation

/// Thin, typed wrappers over the libsodium primitives Darko Notes uses.
/// Nothing here invents a construction; each function maps to one libsodium call.
enum Sodium {
    private static let initialized: Bool = sodium_init() >= 0

    static func ensureReady() {
        precondition(initialized, "libsodium failed to initialize")
    }

    // MARK: Randomness

    static func randomData(count: Int) -> Data {
        ensureReady()
        var data = Data(count: count)
        data.withUnsafeMutableBytes { buffer in
            if let base = buffer.baseAddress { randombytes_buf(base, count) }
        }
        return data
    }

    // MARK: X25519 sealed boxes (Quick Capture)

    static let boxPublicKeyBytes = Int(crypto_box_publickeybytes())
    static let boxSecretKeyBytes = Int(crypto_box_secretkeybytes())
    static let boxSealBytes = Int(crypto_box_sealbytes())

    /// `crypto_box_keypair`.
    static func boxKeyPair() -> (publicKey: Data, secretKey: SecretBytes) {
        ensureReady()
        var publicKey = Data(count: boxPublicKeyBytes)
        let secretKey = SecretBytes(count: boxSecretKeyBytes) { secret in
            publicKey.withUnsafeMutableBytes { pk in
                let result = crypto_box_keypair(pk.bindMemory(to: UInt8.self).baseAddress!, secret.bindMemory(to: UInt8.self).baseAddress!)
                precondition(result == 0, "crypto_box_keypair failed")
            }
        }
        return (publicKey, secretKey)
    }

    /// `crypto_scalarmult_base`: the public key that belongs to a secret key.
    static func boxPublicKey(forSecretKey secretKey: SecretBytes) -> Data {
        ensureReady()
        var publicKey = Data(count: boxPublicKeyBytes)
        secretKey.withUnsafeBytes { secret in
            publicKey.withUnsafeMutableBytes { pk in
                let result = crypto_scalarmult_base(pk.bindMemory(to: UInt8.self).baseAddress!, secret.bindMemory(to: UInt8.self).baseAddress!)
                precondition(result == 0, "crypto_scalarmult_base failed")
            }
        }
        return publicKey
    }

    /// `crypto_box_seal`: anonymous encryption to a public key.
    static func sealBox(_ message: Data, publicKey: Data) -> Data {
        ensureReady()
        precondition(publicKey.count == boxPublicKeyBytes && !message.isEmpty)
        var sealed = Data(count: message.count + boxSealBytes)
        sealed.withUnsafeMutableBytes { out in
            message.withUnsafeBytes { input in
                publicKey.withUnsafeBytes { pk in
                    let result = crypto_box_seal(out.bindMemory(to: UInt8.self).baseAddress!, input.bindMemory(to: UInt8.self).baseAddress!,
                                                 UInt64(input.count), pk.bindMemory(to: UInt8.self).baseAddress!)
                    precondition(result == 0, "crypto_box_seal failed")
                }
            }
        }
        return sealed
    }

    /// `crypto_box_seal_open`. Nil if the box wasn't made for this key pair or was altered.
    static func openSealedBox(_ sealed: Data, publicKey: Data, secretKey: SecretBytes) -> SecretBytes? {
        ensureReady()
        guard sealed.count > boxSealBytes, publicKey.count == boxPublicKeyBytes, secretKey.count == boxSecretKeyBytes else { return nil }
        var succeeded = false
        let plaintext = SecretBytes(count: sealed.count - boxSealBytes) { out in
            sealed.withUnsafeBytes { input in
                publicKey.withUnsafeBytes { pk in
                    secretKey.withUnsafeBytes { sk in
                        succeeded = crypto_box_seal_open(out.bindMemory(to: UInt8.self).baseAddress!, input.bindMemory(to: UInt8.self).baseAddress!,
                                                         UInt64(input.count), pk.bindMemory(to: UInt8.self).baseAddress!,
                                                         sk.bindMemory(to: UInt8.self).baseAddress!) == 0
                    }
                }
            }
        }
        return succeeded ? plaintext : nil
    }

    // MARK: XChaCha20-Poly1305-IETF

    static let aeadKeyBytes = Int(crypto_aead_xchacha20poly1305_ietf_keybytes())
    static let aeadNonceBytes = Int(crypto_aead_xchacha20poly1305_ietf_npubbytes())
    static let aeadTagBytes = Int(crypto_aead_xchacha20poly1305_ietf_abytes())

    static func aeadEncrypt(
        plaintext: some ContiguousBytes,
        additionalData: Data,
        nonce: Data,
        key: SecretBytes
    ) -> Data {
        ensureReady()
        precondition(key.count == aeadKeyBytes && nonce.count == aeadNonceBytes)
        let plaintextCount = plaintext.withUnsafeBytes { $0.count }
        var ciphertext = Data(count: plaintextCount + aeadTagBytes)
        var ciphertextLength: UInt64 = 0
        let result = ciphertext.withUnsafeMutableBytes { out in
            plaintext.withUnsafeBytes { message in
                additionalData.withUnsafeBytes { ad in
                    nonce.withUnsafeBytes { npub in
                        key.withUnsafeBytes { k in
                            crypto_aead_xchacha20poly1305_ietf_encrypt(
                                out.u8, &ciphertextLength,
                                message.u8, UInt64(message.count),
                                ad.u8, UInt64(ad.count),
                                nil, npub.u8, k.u8
                            )
                        }
                    }
                }
            }
        }
        precondition(result == 0 && Int(ciphertextLength) == ciphertext.count)
        return ciphertext
    }

    /// Decrypts into a `SecretBytes`. Returns nil if authentication fails.
    static func aeadDecrypt(
        ciphertext: Data,
        additionalData: Data,
        nonce: Data,
        key: SecretBytes
    ) -> SecretBytes? {
        ensureReady()
        guard key.count == aeadKeyBytes, nonce.count == aeadNonceBytes,
              ciphertext.count >= aeadTagBytes else { return nil }
        var ok = false
        let plaintext = SecretBytes(count: ciphertext.count - aeadTagBytes) { out in
            var plaintextLength: UInt64 = 0
            let result = ciphertext.withUnsafeBytes { c in
                additionalData.withUnsafeBytes { ad in
                    nonce.withUnsafeBytes { npub in
                        key.withUnsafeBytes { k in
                            crypto_aead_xchacha20poly1305_ietf_decrypt(
                                out.u8Mutable, &plaintextLength, nil,
                                c.u8, UInt64(c.count),
                                ad.u8, UInt64(ad.count),
                                npub.u8, k.u8
                            )
                        }
                    }
                }
            }
            ok = result == 0 && Int(plaintextLength) == out.count
        }
        return ok ? plaintext : nil
    }

    // MARK: Argon2id (crypto_pwhash)

    static let pwhashSaltBytes = Int(crypto_pwhash_saltbytes())
    static let argon2id13 = crypto_pwhash_alg_argon2id13()

    /// Returns nil if libsodium refuses the parameters or cannot allocate the memory.
    static func argon2id(
        password: some ContiguousBytes,
        salt: Data,
        opsLimit: UInt64,
        memLimitBytes: UInt64,
        outputBytes: Int = 32
    ) -> SecretBytes? {
        ensureReady()
        guard salt.count == pwhashSaltBytes else { return nil }
        var ok = false
        let output = SecretBytes(count: outputBytes) { out in
            let result = password.withUnsafeBytes { pw in
                salt.withUnsafeBytes { s in
                    crypto_pwhash(
                        out.u8Mutable, UInt64(outputBytes),
                        pw.bindMemory(to: CChar.self).baseAddress ?? emptyCString, UInt64(pw.count),
                        s.u8, opsLimit, Int(memLimitBytes), argon2id13
                    )
                }
            }
            ok = result == 0
        }
        return ok ? output : nil
    }

    // MARK: HKDF-SHA256 (RFC 5869)

    static func hkdfSHA256(
        inputKeyMaterial: SecretBytes,
        salt: Data,
        info: String,
        outputBytes: Int
    ) -> SecretBytes {
        ensureReady()
        let prk = SecretBytes(count: Int(crypto_kdf_hkdf_sha256_keybytes())) { prkBuffer in
            let result = salt.withUnsafeBytes { s in
                inputKeyMaterial.withUnsafeBytes { ikm in
                    crypto_kdf_hkdf_sha256_extract(prkBuffer.u8Mutable, s.u8, s.count, ikm.u8, ikm.count)
                }
            }
            precondition(result == 0)
        }
        let infoBytes = Data(info.utf8)
        return SecretBytes(count: outputBytes) { out in
            let result = infoBytes.withUnsafeBytes { ctx in
                prk.withUnsafeBytes { p in
                    crypto_kdf_hkdf_sha256_expand(
                        out.u8Mutable, outputBytes,
                        ctx.bindMemory(to: CChar.self).baseAddress ?? emptyCString, ctx.count,
                        p.u8
                    )
                }
            }
            precondition(result == 0)
        }
    }

    // MARK: Hashes

    static func blake2b256(_ data: Data) -> Data {
        ensureReady()
        var digest = Data(count: 32)
        let result = digest.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                crypto_generichash(out.u8Mutable, 32, input.u8, UInt64(input.count), nil, 0)
            }
        }
        precondition(result == 0)
        return digest
    }

    static func sha256(_ bytes: some ContiguousBytes) -> Data {
        ensureReady()
        var digest = Data(count: Int(crypto_hash_sha256_bytes()))
        let result = digest.withUnsafeMutableBytes { out in
            bytes.withUnsafeBytes { input in
                crypto_hash_sha256(out.u8Mutable, input.u8, UInt64(input.count))
            }
        }
        precondition(result == 0)
        return digest
    }

    // MARK: secretstream (XChaCha20-Poly1305)

    static let streamKeyBytes = Int(crypto_secretstream_xchacha20poly1305_keybytes())
    static let streamHeaderBytes = Int(crypto_secretstream_xchacha20poly1305_headerbytes())
    static let streamABytes = Int(crypto_secretstream_xchacha20poly1305_abytes())
    static let streamTagMessage = crypto_secretstream_xchacha20poly1305_tag_message()
    static let streamTagFinal = crypto_secretstream_xchacha20poly1305_tag_final()

    nonisolated(unsafe) private static let emptyCString: UnsafePointer<CChar> = {
        let pointer = UnsafeMutablePointer<CChar>.allocate(capacity: 1)
        pointer.initialize(to: 0)
        return UnsafePointer(pointer)
    }()
}

/// BLAKE2b-256 over data that arrives in pieces (a large file read in chunks).
public final class Blake2bHasher {
    // libsodium's state struct is 64-byte aligned, which Swift doesn't
    // import, so it lives in memory allocated here and is passed as a pointer.
    private let state: UnsafeMutableRawPointer
    private let stateSize = crypto_generichash_statebytes()

    public init() {
        Sodium.ensureReady()
        state = UnsafeMutableRawPointer.allocate(byteCount: stateSize, alignment: 64)
        precondition(crypto_generichash_init(OpaquePointer(state), nil, 0, 32) == 0)
    }

    deinit {
        sodium_memzero(state, stateSize)
        state.deallocate()
    }

    public func update(_ data: Data) {
        let result = data.withUnsafeBytes { input in
            crypto_generichash_update(OpaquePointer(state), input.u8, UInt64(input.count))
        }
        precondition(result == 0)
    }

    /// The 32-byte digest. Call once.
    public func finish() -> Data {
        var digest = Data(count: 32)
        let result = digest.withUnsafeMutableBytes { out in
            crypto_generichash_final(OpaquePointer(state), out.u8Mutable, 32)
        }
        precondition(result == 0)
        return digest
    }

    /// The digest of a file, read in 1 MiB pieces.
    public static func hash(of handle: FileHandle) throws -> Data {
        let hasher = Blake2bHasher()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(chunk)
        }
        return hasher.finish()
    }
}

/// Encrypting side of a libsodium secretstream.
final class SecretStreamPusher {
    private var state = crypto_secretstream_xchacha20poly1305_state()
    let header: Data

    init(key: SecretBytes) {
        Sodium.ensureReady()
        precondition(key.count == Sodium.streamKeyBytes)
        var header = Data(count: Sodium.streamHeaderBytes)
        var initialState = crypto_secretstream_xchacha20poly1305_state()
        let result = header.withUnsafeMutableBytes { h in
            key.withUnsafeBytes { k in
                crypto_secretstream_xchacha20poly1305_init_push(&initialState, h.u8Mutable, k.u8)
            }
        }
        precondition(result == 0)
        self.header = header
        self.state = initialState
        withUnsafeMutableBytes(of: &initialState) { sodium_memzero($0.baseAddress!, $0.count) }
    }

    func push(_ message: Data, additionalData: Data, final: Bool) -> Data {
        var ciphertext = Data(count: message.count + Sodium.streamABytes)
        var length: UInt64 = 0
        let tag = final ? Sodium.streamTagFinal : Sodium.streamTagMessage
        let result = ciphertext.withUnsafeMutableBytes { out in
            message.withUnsafeBytes { m in
                additionalData.withUnsafeBytes { ad in
                    crypto_secretstream_xchacha20poly1305_push(
                        &state, out.u8Mutable, &length,
                        m.u8, UInt64(m.count), ad.u8, UInt64(ad.count), tag
                    )
                }
            }
        }
        precondition(result == 0 && Int(length) == ciphertext.count)
        return ciphertext
    }

    deinit {
        withUnsafeMutableBytes(of: &state) { sodium_memzero($0.baseAddress!, $0.count) }
    }
}

/// Decrypting side of a libsodium secretstream.
final class SecretStreamPuller {
    private var state = crypto_secretstream_xchacha20poly1305_state()

    init?(key: SecretBytes, header: Data) {
        Sodium.ensureReady()
        guard key.count == Sodium.streamKeyBytes, header.count == Sodium.streamHeaderBytes else { return nil }
        let result = header.withUnsafeBytes { h in
            key.withUnsafeBytes { k in
                crypto_secretstream_xchacha20poly1305_init_pull(&state, h.u8, k.u8)
            }
        }
        guard result == 0 else { return nil }
    }

    /// Returns the plaintext and whether this chunk carried the FINAL tag, or nil on failure.
    func pull(_ ciphertext: Data, additionalData: Data) -> (Data, isFinal: Bool)? {
        guard ciphertext.count >= Sodium.streamABytes else { return nil }
        var message = Data(count: ciphertext.count - Sodium.streamABytes)
        var length: UInt64 = 0
        var tag: UInt8 = 0
        let result = message.withUnsafeMutableBytes { out in
            ciphertext.withUnsafeBytes { c in
                additionalData.withUnsafeBytes { ad in
                    crypto_secretstream_xchacha20poly1305_pull(
                        &state, out.u8Mutable, &length, &tag,
                        c.u8, UInt64(c.count), ad.u8, UInt64(ad.count)
                    )
                }
            }
        }
        guard result == 0, Int(length) == message.count else { return nil }
        guard tag == Sodium.streamTagMessage || tag == Sodium.streamTagFinal else { return nil }
        return (message, tag == Sodium.streamTagFinal)
    }

    deinit {
        withUnsafeMutableBytes(of: &state) { sodium_memzero($0.baseAddress!, $0.count) }
    }
}

extension UnsafeRawBufferPointer {
    /// Typed pointer for C APIs. Uses a stable non-null address for empty buffers.
    var u8: UnsafePointer<UInt8> {
        if let base = baseAddress { return base.assumingMemoryBound(to: UInt8.self) }
        return UnsafePointer(emptyBytePointer)
    }
}

extension UnsafeMutableRawBufferPointer {
    var u8: UnsafeMutablePointer<UInt8> { u8Mutable }

    var u8Mutable: UnsafeMutablePointer<UInt8> {
        if let base = baseAddress { return base.assumingMemoryBound(to: UInt8.self) }
        return emptyBytePointer
    }
}

private nonisolated(unsafe) let emptyBytePointer: UnsafeMutablePointer<UInt8> = {
    let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: 16)
    pointer.initialize(repeating: 0, count: 16)
    return pointer
}()
