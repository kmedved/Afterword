// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import VaultCore

@Suite struct RecoveryPhraseTests {
    @Test func wordListMatchesBIP39File() {
        let file = Data((BIP39English.words.joined(separator: "\n") + "\n").utf8)
        #expect(BIP39English.words.count == 2048)
        #expect(Sodium.sha256(file).hexString == "2f5eed53a4727b4bf8880d8f3f199efc90e58503646d9ff8eff3a2ed3b24dbda")
    }

    /// 256-bit vectors from the BIP-39 reference test set (python-mnemonic vectors.json).
    @Test(arguments: [
        ("00", "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon art"),
        ("7f", "legal winner thank year wave sausage worth useful legal winner thank year wave sausage worth useful legal winner thank year wave sausage worth title"),
        ("80", "letter advice cage absurd amount doctor acoustic avoid letter advice cage absurd amount doctor acoustic avoid letter advice cage absurd amount doctor acoustic bless"),
        ("ff", "zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo vote"),
    ])
    func bip39Vectors(byte: String, phrase: String) throws {
        let key = SecretBytes(copying: Data(repeating: hex(byte)[0], count: 32))
        #expect(RecoveryPhrase(key: key).phrase == phrase)
        let parsed = try RecoveryPhrase(parsing: phrase)
        #expect(parsed.key.constantTimeEquals(key))
    }

    @Test func sequentialKeyVector() {
        // Computed independently with a Python BIP-39 implementation.
        let phrase = RecoveryPhrase(key: SecretBytes(copying: bytes(0x40 ... 0x5f))).phrase
        #expect(phrase == "doctor anxiety move mass federal casual cancel citizen ensure give fatal pact agree powder essence melt film river bind regret remind concert just welcome")
    }

    @Test func parsingIsForgiving() throws {
        let original = RecoveryPhrase.generate()
        // Numbered, mixed case, 4-letter prefixes, commas and newlines.
        let messy = original.words.enumerated().map { index, word in
            "\(index + 1). " + (index.isMultiple(of: 2) ? word.uppercased() : String(word.prefix(4)))
        }.joined(separator: ",\n ")
        let parsed = try RecoveryPhrase(parsing: "  " + messy + "\n")
        #expect(parsed.key.constantTimeEquals(original.key))
    }

    @Test func rejectsBadInput() {
        let words = RecoveryPhrase.generate().words
        #expect(throws: RecoveryPhraseError.wrongWordCount(23)) {
            try RecoveryPhrase(parsing: words.dropLast().joined(separator: " "))
        }
        var unknown = words
        unknown[4] = "qwerty"
        #expect(throws: RecoveryPhraseError.unknownWord(position: 5, word: "qwerty")) {
            try RecoveryPhrase(parsing: unknown.joined(separator: " "))
        }
        // The last word holds the checksum bits; changing it to a word whose
        // final 8 bits differ must be rejected.
        var badChecksum = words
        let lastIndex = RecoveryPhrase.index(of: words[23])!
        badChecksum[23] = BIP39English.words[lastIndex ^ 0x01]
        #expect(throws: RecoveryPhraseError.checksumMismatch) {
            try RecoveryPhrase(parsing: badChecksum.joined(separator: " "))
        }
    }

    @Test func shortPrefixesAreNotGuessed() {
        #expect(RecoveryPhrase.index(of: "aba") == nil)
        #expect(RecoveryPhrase.index(of: "aban") == 0)
        #expect(RecoveryPhrase.index(of: "zoo") == 2047)
    }
}
