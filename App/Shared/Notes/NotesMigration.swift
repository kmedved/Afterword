import AfterwordCore
import Foundation
import UniformTypeIdentifiers
import VaultCore

extension UTType {
    /// DARKO Notes' encrypted archive (`.darkoarchive`).
    static let darkoArchive = UTType(importedAs: "org.darkonotes.archive")
}

/// Where Notes keeps its files: `NotesVault/` in Afterword's folder, apart from recordings and sync state. On iPhone
/// only this folder has complete file protection, so a recording or a Watch transfer never depends on it.
struct NotesFolder: Sendable {
    let root: URL

    init(appRoot: URL) { root = appRoot.appendingPathComponent("NotesVault", isDirectory: true) }

    /// The vault in use. A restore builds a new one beside it and moves it here once it's verified.
    var vault: URL { root.appendingPathComponent("Vault", isDirectory: true) }

    func prepare() throws {
        #if os(iOS)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        // Covers what an interrupted write left with the default protection.
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: root.path)
        for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) ?? .init() {
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        }
        #else
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        #endif
    }
}

/// Moving DARKO Notes into Afterword, both steps (docs/NOTES.md). The Mac checks the archive with the 24-word
/// Recovery Key and puts the vault's key in iCloud Keychain; the iPhone restores the same archive with that key.
/// Slow for large archives, so nothing here runs on the main actor.
enum NotesMigration {
    enum Problem: LocalizedError {
        case needsRecoveryKey

        var errorDescription: String? {
            "This archive’s key isn’t in iCloud Keychain on this device yet. Enter its 24-word Recovery Key, or check the archive on your Mac first and try again in a minute."
        }
    }

    /// Checks everything in the archive, then saves its key. The archive isn't changed, and no notes are kept here.
    @concurrent
    static func verify(archive: URL, phrase: RecoveryPhrase, keys: NotesKeyStore, folder: NotesFolder) async throws -> MigrationReceipt {
        try access(archive) { url in
            let backup = try BackupReader(url: url).unlock(phrase)
            let receipt = try OpenVault.verify(backup, archive: ArchiveFingerprint(contentsOf: url))
            try keys.save(backup.masterKey, vaultID: backup.header.vaultID, recoveryKeyID: backup.header.recoveryKeyID)
            try folder.prepare()
            try receipt.encoded().write(to: folder.root.appendingPathComponent("checked-\(receipt.code).json"), options: .atomic)
            return receipt
        }
    }

    /// Restores the archive as this device's vault. With no phrase it uses the key in the Keychain.
    @concurrent
    static func restore(archive: URL, phrase: RecoveryPhrase?, keys: NotesKeyStore, folder: NotesFolder) async throws -> MigrationReceipt {
        try access(archive) { url in
            let reader = try BackupReader(url: url)
            let (vaultID, recoveryKeyID) = (reader.header.vaultID, reader.header.recoveryKeyID)
            let backup: UnlockedBackup
            if let phrase {
                backup = try reader.unlock(phrase)
            } else {
                let stored = keys.load(vaultID: vaultID, recoveryKeyID: recoveryKeyID)
                guard let key = stored.candidates.first else { throw stored.problem ?? Problem.needsRecoveryKey }
                backup = try reader.unlock(masterKey: key)
            }
            try folder.prepare()
            return try OpenVault.restore(
                backup, archive: ArchiveFingerprint(contentsOf: url), to: folder.vault, deviceID: keys.deviceID(),
                saveKey: { try keys.save($0, vaultID: vaultID, recoveryKeyID: recoveryKeyID) },
                loadKeys: { keys.load(vaultID: vaultID, recoveryKeyID: recoveryKeyID).candidates }
            )
        }
    }

    private static func access<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        return try body(url)
    }

    static func message(for error: any Error) -> String {
        switch error {
        case let error as VaultError: error.description
        case let error as RecoveryPhraseError: error.description
        default: error.localizedDescription
        }
    }
}

extension MigrationReceipt {
    /// What was found, for the Mac's and the iPhone's receipt.
    var rows: [(label: String, value: String)] {
        [
            ("Notes", inventory.count(.note).formatted()),
            ("Sub-notes", inventory.count(.subNote).formatted()),
            ("Topics", inventory.count(.topic).formatted()),
            ("Recently deleted", inventory.deletedItemCount.formatted()),
            ("Saved versions", inventory.revisions.count.formatted()),
            ("Attachment files", inventory.blobs.count.formatted()),
        ]
    }
}
