// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

public enum RecoveryPhraseError: Error, Equatable, Sendable, CustomStringConvertible {
    case wrongWordCount(Int)
    case unknownWord(position: Int, word: String)
    case checksumMismatch

    public var description: String {
        switch self {
        case .wrongWordCount(let count):
            "A Recovery Key has 24 words; this has \(count)."
        case .unknownWord(let position, let word):
            "Word \(position) (\"\(word)\") isn't in the Recovery Key word list."
        case .checksumMismatch:
            "These words don't form a valid Recovery Key. Check for a mistyped or swapped word."
        }
    }
}

/// The 256-bit Recovery Key, shown to people as 24 BIP-39 words.
///
/// 24 words carry 264 bits: the 256-bit key followed by the first 8 bits of
/// SHA-256(key) as a checksum, so a mistyped word is almost always caught.
/// This is the same encoding as BIP-39 for 256-bit entropy, but the words are
/// used directly as the key; there is no BIP-39 seed derivation.
public struct RecoveryPhrase: Sendable {
    public static let wordCount = 24
    public static let keyBytes = 32

    public let words: [String]
    public let key: SecretBytes

    public static func generate() -> RecoveryPhrase {
        RecoveryPhrase(key: SecretBytes(randomCount: keyBytes))
    }

    public init(key: SecretBytes) {
        precondition(key.count == Self.keyBytes)
        let checksum = Sodium.sha256(key)[0]
        var bits = [Bool]()
        bits.reserveCapacity(264)
        key.withUnsafeBytes { bytes in
            for byte in bytes { for shift in (0 ..< 8).reversed() { bits.append(byte >> shift & 1 == 1) } }
        }
        for shift in (0 ..< 8).reversed() { bits.append(checksum >> shift & 1 == 1) }
        let list = BIP39English.words
        self.words = (0 ..< Self.wordCount).map { index in
            let value = bits[index * 11 ..< index * 11 + 11].reduce(0) { $0 << 1 | ($1 ? 1 : 0) }
            return list[value]
        }
        for i in bits.indices { bits[i] = false }
        self.key = key
    }

    /// Parses typed or pasted words. Accepts any case, extra whitespace, commas,
    /// numbering such as "1." and the unique 4-letter prefix of each word.
    public init(parsing text: String) throws(RecoveryPhraseError) {
        let tokens = text.lowercased()
            .split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == ";" })
            .map { $0.trimmingCharacters(in: CharacterSet.letters.inverted) }
            .filter { !$0.isEmpty }
        guard tokens.count == Self.wordCount else { throw .wrongWordCount(tokens.count) }

        var indices = [Int]()
        for (position, token) in tokens.enumerated() {
            guard let index = Self.index(of: token) else {
                throw .unknownWord(position: position + 1, word: token)
            }
            indices.append(index)
        }

        var bits = [Bool]()
        bits.reserveCapacity(264)
        for index in indices { for shift in (0 ..< 11).reversed() { bits.append(index >> shift & 1 == 1) } }
        var keyBytes = [UInt8](repeating: 0, count: Self.keyBytes)
        for byteIndex in 0 ..< Self.keyBytes {
            keyBytes[byteIndex] = bits[byteIndex * 8 ..< byteIndex * 8 + 8].reduce(0) { $0 << 1 | ($1 ? 1 : 0) }
        }
        let storedChecksum = bits[256 ..< 264].reduce(UInt8(0)) { $0 << 1 | ($1 ? 1 : 0) }
        let key = SecretBytes(copying: keyBytes)
        for i in keyBytes.indices { keyBytes[i] = 0 }
        for i in bits.indices { bits[i] = false }
        for i in indices.indices { indices[i] = 0 }
        guard Sodium.sha256(key)[0] == storedChecksum else { throw .checksumMismatch }
        self.init(key: key)
    }

    /// Exact match, or a token of at least four letters that is a prefix of
    /// exactly one word. BIP-39 words are unique in their first four letters.
    static func index(of token: String) -> Int? {
        if let exact = wordIndex[token] { return exact }
        guard token.count >= 4 else { return nil }
        let matches = BIP39English.words.indices.filter { BIP39English.words[$0].hasPrefix(token) }
        return matches.count == 1 ? matches[0] : nil
    }

    private static let wordIndex: [String: Int] = Dictionary(
        uniqueKeysWithValues: BIP39English.words.enumerated().map { ($1, $0) }
    )

    public var phrase: String { words.joined(separator: " ") }
}

extension RecoveryPhrase {
    /// The Recovery Key ID this phrase will have in the vault `vaultID`,
    /// formatted for the Emergency Kit (`XXXX-XXXX-XXXX-XXXX`).
    public func formattedKeyID(vaultID: UUID) -> String {
        formatRecoveryKeyID(KeyDerivation.recoveryKeyID(recoveryKey: key, vaultID: vaultID))
    }
}
