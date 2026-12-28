// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import Testing
@testable import VaultCore

@Suite struct MarkdownExportTests {
    @Test func filesMirrorTopicsSubNotesAndAvoidCollisions() {
        let travel = UUID(), trips = UUID(), passport = UUID()
        let ratingID = UUID()
        let items = [
            Item(id: travel, type: .topic, content: .topic(TopicContent(name: "Travel", createdMs: 0, modifiedMs: 0)),
                 currentRevisionID: UUID(), hasUncommittedDraft: false),
            Item(id: trips, type: .topic, content: .topic(TopicContent(name: "2025/26", parentID: travel, createdMs: 0, modifiedMs: 0)),
                 currentRevisionID: UUID(), hasUncommittedDraft: false),
            Item(id: passport, type: .note, content: .note(NoteContent(
                text: "# Passport\nnumber", topicIDs: [trips, travel],
                properties: [PropertyValue(id: ratingID, name: "Rating", data: .rating(4)),
                             PropertyValue(id: UUID(), name: "Cost", data: .number("42.50"))],
                tags: ["id"], createdMs: 1, modifiedMs: 2)),
                 currentRevisionID: UUID(), hasUncommittedDraft: false),
            Item(id: UUID(), type: .note, content: .note(NoteContent(text: "Passport\nold", topicIDs: [trips], createdMs: 3, modifiedMs: 3)),
                 currentRevisionID: UUID(), hasUncommittedDraft: false),
            Item(id: UUID(), type: .note, content: .note(NoteContent(text: "Renewal", parentID: passport, createdMs: 4, modifiedMs: 4)),
                 currentRevisionID: UUID(), hasUncommittedDraft: false),
            Item(id: UUID(), type: .note, content: .note(NoteContent(text: "Orphan", parentID: UUID(), createdMs: 5, modifiedMs: 5)),
                 currentRevisionID: UUID(), hasUncommittedDraft: false),
            Item(id: UUID(), type: .note, content: .note(NoteContent(text: "", createdMs: 6, modifiedMs: 6)),
                 currentRevisionID: UUID(), hasUncommittedDraft: false),
        ]
        let files = MarkdownExport.files(from: items)
        #expect(files.map(\.path) == [
            "Travel/2025-26/Passport.md", "Travel/2025-26/Passport (2).md", "Orphan.md", "Untitled.md",
            "Travel/2025-26/Passport/Renewal.md",
        ])
        #expect(files[0].contents.hasPrefix("""
            ---
            title: "Passport"
            topics: ["Travel › 2025/26", "Travel"]
            properties:
              "Rating": 4
              "Cost": 42.50
            tags: ["id"]
            pinned: false
            created: 1970-01-01T00:00:00Z
            """))
        #expect(files[0].contents.hasSuffix("---\n# Passport\nnumber\n"))
        #expect(files[4].contents.contains("parent: \"Passport\""))
    }
}

@Suite struct MarkdownExportEdgeCaseTests {
    @Test func nestedSubNotesLoopsAndMissingTopicsAreNeverDropped() {
        let a = UUID(), b = UUID(), c = UUID(), loop1 = UUID(), loop2 = UUID(), topic = UUID()
        func note(_ id: UUID, _ text: String, parent: UUID? = nil, topics: [UUID] = []) -> Item {
            Item(id: id, type: .note, content: .note(NoteContent(text: text, topicIDs: topics, parentID: parent, createdMs: 0, modifiedMs: 0)),
                 currentRevisionID: UUID(), hasUncommittedDraft: false)
        }
        let items = [
            Item(id: topic, type: .topic, content: .topic(TopicContent(name: "Real", createdMs: 0, modifiedMs: 0)),
                 currentRevisionID: UUID(), hasUncommittedDraft: false),
            note(a, "A", topics: [UUID(), topic]),
            note(b, "B", parent: a),
            note(c, "C", parent: b),
            note(loop1, "Loop one", parent: loop2),
            note(loop2, "Loop two", parent: loop1),
        ]
        let paths = Set(MarkdownExport.files(from: items).map(\.path))
        #expect(paths.count == 5)
        #expect(paths.contains("Real/A.md"))
        #expect(paths.contains("Real/A/B.md"))
        #expect(paths.contains("Real/A/B/C.md"))
        #expect(paths.contains("Loop one.md") && paths.contains("Loop two.md"))
    }

    @Test func oneUnreadableItemDoesNotHideTheRest() throws {
        let t = try TestVault.make()
        let good = try t.vault.create(note("fine"), commit: true)
        let bad = try t.vault.create(note("damaged"), commit: true)
        t.vault.close()
        let db = try SQLiteDatabase(url: Vault.databaseURL(in: t.directory), create: false)
        try db.run("UPDATE revisions SET content = X'00' WHERE revision_id = ?", [.blob(bad.currentRevisionID.data)])
        db.close()
        let vault = try t.reopen()
        defer { vault.close() }
        let result = try vault.readableItems()
        #expect(result.items.map(\.id) == [good.id])
        #expect(result.unreadable == [bad.id])
    }
}

/// Runs the real `darko-recover` binary against the committed fixtures.
@Suite struct RecoverToolTests {
    /// The products directory holds both the test bundle and the tool.
    static var tool: URL {
        var url = Bundle.module.bundleURL
        while url.pathExtension != "xctest" && url.path != "/" { url.deleteLastPathComponent() }
        if url.path == "/" { url = Bundle.module.bundleURL }
        return url.deletingLastPathComponent().appendingPathComponent("darko-recover")
    }

    static func run(_ arguments: [String], input: String) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = Pipe()
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: output, as: UTF8.self))
    }

    @Test func verifyAndExportFixtureBackup() throws {
        let fixture = try FixtureTests.manifest()
        let backup = FixtureTests.fixturesDirectory("v1").appendingPathComponent("backup").path

        let verify = try Self.run(["verify", backup], input: fixture.recoveryPhrase + "\n")
        #expect(verify.status == 0)
        #expect(verify.output.contains("Every generation is intact."))

        let output = temporaryDirectory("export")
        let export = try Self.run(["export", backup, output.path], input: fixture.recoveryPhrase + "\n")
        #expect(export.status == 0)
        let groceries = try String(contentsOf: output.appendingPathComponent("Fixture Folder/Groceries.md"), encoding: .utf8)
        #expect(groceries.hasSuffix("---\nGroceries\nmilk\neggs\nbread\n"))

        let old = try Self.run(["export", backup, temporaryDirectory("export-old").path, "--generation", "1"], input: fixture.recoveryPhrase)
        #expect(old.status == 0)
        #expect(old.output.contains("Exported 3 notes"))
    }

    @Test func numberedWordsAreAccepted() throws {
        let fixture = try FixtureTests.manifest()
        let numbered = fixture.recoveryPhrase.split(separator: " ").enumerated().map { "\($0 + 1). \($1)" }.joined(separator: "\n")
        let backup = FixtureTests.fixturesDirectory("v1").appendingPathComponent("archive.darkoarchive").path
        #expect(try Self.run(["verify", backup], input: numbered + "\n").status == 0)
    }

    @Test func wrongRecoveryKeyFails() throws {
        let backup = FixtureTests.fixturesDirectory("v1").appendingPathComponent("archive.darkoarchive").path
        let result = try Self.run(["verify", backup], input: RecoveryPhrase.generate().phrase)
        #expect(result.status != 0)
    }
}
