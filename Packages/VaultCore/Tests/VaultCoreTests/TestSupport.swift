// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
@testable import VaultCore

/// Fast Argon2id settings. Production code refuses these; tests use the
/// unchecked initializer to keep the suite quick.
func fastKDF() -> KDFParams {
    KDFParams(unchecked: 1, memLimitBytes: 64 * 1024, salt: Sodium.randomData(count: KDFParams.saltBytes))
}

func temporaryDirectory(_ name: String = "vault") -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("darko-tests-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent(name, isDirectory: true)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    return url
}

func hex(_ string: String) -> Data {
    guard let data = Data(hexString: string) else { fatalError("bad hex in test: \(string)") }
    return data
}

func secret(_ string: String) -> SecretBytes {
    SecretBytes(copying: hex(string))
}

func bytes(_ range: ClosedRange<UInt8>) -> Data {
    Data(range)
}

struct TestVault {
    let directory: URL
    let passphrase: String
    let deviceSecret: SecretBytes
    let deviceID: UUID
    let recovery: RecoveryPhrase
    let vault: Vault

    static func make(passphrase: String = "correct horse battery staple") throws -> TestVault {
        let directory = temporaryDirectory()
        let deviceSecret = SecretBytes(randomCount: 32)
        let deviceID = UUID()
        let recovery = RecoveryPhrase.generate()
        let key = try PassphraseKey.derive(passphrase: passphrase, deviceSecret: deviceSecret, kdf: fastKDF(), vaultID: UUID())
        let vault = try Vault.create(in: directory, passphraseKey: key, recoveryPhrase: recovery, deviceID: deviceID)
        return TestVault(directory: directory, passphrase: passphrase, deviceSecret: deviceSecret,
                         deviceID: deviceID, recovery: recovery, vault: vault)
    }

    func reopen() throws -> Vault {
        vault.close()
        return try Vault.open(in: directory, passphrase: passphrase, deviceSecret: deviceSecret, deviceID: deviceID)
    }
}

func note(_ text: String, topic: UUID? = nil, parent: UUID? = nil, properties: [PropertyValue] = [],
          at ms: Int64 = 1_700_000_000_000) -> ItemContent {
    .note(NoteContent(text: text, topicIDs: topic.map { [$0] } ?? [], parentID: parent, properties: properties,
                      createdMs: ms, modifiedMs: ms))
}

func topic(_ name: String, parent: UUID? = nil, template: TopicTemplate? = nil, at ms: Int64 = 1) -> ItemContent {
    .topic(TopicContent(name: name, parentID: parent, template: template, createdMs: ms, modifiedMs: ms))
}
