@testable import AfterwordCore
import Foundation
import Testing

@Suite("Notes")
struct NoteTests {
    private let folder = TemporaryFolder()
    private var notes: NoteRepository { NoteRepository(rootURL: folder.url) }

    private func make(_ text: String, _ change: (inout NoteManifest) -> Void = { _ in }) throws -> StoredNote {
        var manifest = NoteManifest(createdAt: Date(timeIntervalSince1970: 1_796_060_000))
        change(&manifest)
        return try notes.create(StoredNote(manifest: manifest, text: text))
    }

    private func file(_ contents: String) throws -> URL {
        let url = folder.url.appendingPathComponent("\(UUID().uuidString).txt")
        try Data(contents.utf8).write(to: url)
        return url
    }

    // MARK: Files

    @Test func aNoteIsPlainFiles() throws {
        let topic = try notes.saveTopic(NoteTopic(name: "Coffee"))
        let note = try make("# Beans\nEthiopia") {
            $0.topicIDs = [topic.id]
            $0.setField(UUID(), name: "Rating", data: .rating(4))
        }
        #expect(try String(contentsOf: notes.layout.textURL(for: note.id), encoding: .utf8) == "# Beans\nEthiopia")
        #expect(try notes.loadNote(note.id) == note)
        #expect(note.title == "Beans")
        #expect(note.preview == "Ethiopia")
        #expect(throws: NoteRepositoryError.alreadyExists(note.id)) { try notes.create(note) }
    }

    @Test func anotherProgramsEditCountsAndAMissingTextIsNeverAnEmptyNote() throws {
        let note = try make("One")
        let repository = notes
        _ = try repository.loadNote(note.id)
        let url = repository.layout.textURL(for: note.id)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\nTwo".utf8))
        try handle.close()

        let edited = try #require(try repository.loadNote(note.id))
        #expect(edited.text == "One\nTwo")
        #expect(edited.manifest.textSHA256 == NoteText.digest("One\nTwo"))
        #expect(edited.modifiedAt > note.modifiedAt)

        try FileManager.default.removeItem(at: url)
        #expect(throws: NoteRepositoryError.unreadable(note.id)) { try repository.loadNote(note.id) }
        #expect(try repository.listNotes().isEmpty)
    }

    @Test func attachmentsAreCheckedAndLeaveWithTheNote() throws {
        let note = try make("Trip")
        let added = try notes.addAttachment(from: file("boarding pass"), to: note.id, filename: "../../pass.PDF", contentType: "com.adobe.pdf")
        let attachment = try #require(added.attachments.first)
        let stored = notes.layout.attachmentURL(attachment, of: note.id)
        #expect(stored.deletingLastPathComponent() == notes.layout.attachmentsDirectoryURL(for: note.id))
        #expect(attachment.storedFilename == "\(attachment.id.uuidString).pdf")
        #expect(added.localAttachmentIDs == [attachment.id])

        // Not downloaded yet, as on an iPhone: still listed, and only the right bytes are taken for it.
        try FileManager.default.removeItem(at: stored)
        #expect(try notes.loadNote(note.id)?.localAttachmentIDs == [])
        #expect(throws: NoteRepositoryError.attachmentMismatch(attachment.id)) {
            try notes.storeAttachment(attachment.id, of: note.id, from: file("something else"))
        }
        #expect(try notes.storeAttachment(attachment.id, of: note.id, from: file("boarding pass")).localAttachmentIDs == [attachment.id])

        try notes.update(note.id) { $0.removeAttachment(attachment.id) }
        #expect(!FileManager.default.fileExists(atPath: stored.path))
    }

    @Test func aDeletedNoteNeverComesBack() throws {
        let note = try make("Secret plan")
        try notes.addAttachment(from: file("map"), to: note.id, filename: "map.txt", contentType: "public.plain-text")
        try notes.trash(note.id)
        #expect(try notes.listNotes().isEmpty)
        #expect(try notes.restore(note.id).manifest.isLive)
        let tombstone = try notes.purge(note.id)
        #expect(tombstone.manifest.removedAttachmentIDs.count == 1)
        let left = try FileManager.default.contentsOfDirectory(atPath: notes.layout.noteDirectoryURL(for: note.id).path)
        #expect(left == ["manifest.json"])

        // Not by a late save, a new note with its ID, nor an older or newer copy from iCloud.
        #expect(throws: NoteRepositoryError.noteNotLive(note.id)) { try notes.saveText("Secret plan 2", of: note.id) }
        #expect(throws: NoteRepositoryError.alreadyExists(note.id)) { try notes.create(note) }
        var newer = note.manifest
        newer.modifiedAt = Date().addingTimeInterval(1_000)
        let outcome = try notes.merge(remote: newer, text: "Secret plan 3", base: note.manifest)
        #expect(outcome.note.manifest.isTombstoned)
        #expect(outcome.note.text.isEmpty)
        #expect(outcome.needsUpload)
        #expect(outcome.conflictCopy == nil)
    }

    @Test func deletingForGoodSparesARestoredNoteAndRestoringEndsAfter30Days() throws {
        let note = try make("Plan")
        let trashed = try notes.trash(note.id)
        try notes.restore(note.id)
        #expect(try notes.purge(note.id, ifTrashedAt: trashed.manifest.trashedAt).manifest.isLive)
        try notes.trash(note.id, at: Date().addingTimeInterval(-31 * 86_400))
        #expect(throws: NoteRepositoryError.noteNotLive(note.id)) { try notes.restore(note.id) }
    }

    // MARK: Typing against other writers

    @Test func textAppendedWhileTypingIsKept() throws {
        let note = try make("List\n- milk")
        try notes.append("- eggs", to: note.id)
        let saved = try notes.saveText("List\n- milk\n- bread", of: note.id, basedOn: note.text)
        #expect(saved.note.text == "List\n- milk\n- bread\n- eggs")
        #expect(saved.conflictCopy == nil)
    }

    @Test func aChangeUnderTheTypingIsKeptAsANoteOfItsOwn() throws {
        let note = try make("Plan\nMonday")
        try notes.saveText("Plan\nTuesday", of: note.id)
        let saved = try notes.saveText("Plan\nMonday morning", of: note.id, basedOn: note.text)
        #expect(saved.note.text == "Plan\nMonday morning")
        #expect(saved.conflictCopy?.text == "Plan (conflicting copy)\nTuesday")
        #expect(try notes.listNotes().count == 2)
    }

    @Test func onlyWholeLinesAddedUnderTheTypingAreJoinedToIt() throws {
        let note = try make("Price\n1")
        try notes.saveText("Price\n10", of: note.id)
        let saved = try notes.saveText("Price\n2", of: note.id, basedOn: note.text)
        #expect(saved.note.text == "Price\n2")
        #expect(saved.conflictCopy?.text == "Price (conflicting copy)\n10")
    }

    @Test func undoneTypingLeavesAChangeMadeElsewhereAlone() throws {
        let note = try make("Plan\nMonday morning")
        try notes.saveText("Plan\nMonday", of: note.id)
        #expect(try notes.saveText(note.text, of: note.id, basedOn: note.text).note.text == "Plan\nMonday")
    }

    // MARK: iCloud

    /// This device's note, and the same one as another device left it, both from what iCloud had before.
    private func diverge(
        local: (inout NoteManifest) -> Void = { _ in }, localText: String? = nil,
        remote: (inout NoteManifest) -> Void = { _ in }, remoteText: String? = nil
    ) throws -> NoteMergeOutcome {
        let base = try make("Plan\nMonday")
        try notes.update(base.id, local)
        if let localText { try notes.saveText(localText, of: base.id) }
        var manifest = base.manifest
        remote(&manifest)
        manifest.modifiedAt = Date().addingTimeInterval(60)
        return try notes.merge(remote: manifest, text: remoteText ?? base.text, base: base.manifest)
    }

    @Test func changesToDifferentThingsAreBothKept() throws {
        let (mine, theirs) = (UUID(), UUID())
        let outcome = try diverge(
            local: { $0.topicIDs = [mine]; $0.setField(mine, name: "Price", data: .number("4")) }, localText: "Plan\nTuesday",
            remote: { $0.topicIDs = [theirs]; $0.isPinned = true; $0.setField(theirs, name: "Rating", data: .rating(5)) }
        )
        #expect(outcome.note.text == "Plan\nTuesday")
        #expect(outcome.note.isPinned)
        #expect(outcome.note.topicIDs == [mine, theirs])
        #expect(outcome.note.fields.map(\.name) == ["Price", "Rating"])
        #expect(outcome.conflictCopy == nil)
        #expect(outcome.needsUpload)
    }

    @Test func theNewerTextWinsAndTheOtherIsKept() throws {
        let outcome = try diverge(localText: "Plan\nTuesday", remoteText: "Plan\nFriday")
        #expect(outcome.note.text == "Plan\nFriday")
        let copy = try #require(outcome.conflictCopy)
        #expect(copy.text == "Plan (conflicting copy)\nTuesday")

        // Met again, as after a crash before the exchange was recorded: no second copy.
        try notes.saveText("Plan\nTuesday", of: outcome.note.id)
        var again = outcome.note.manifest
        again.modifiedAt = Date().addingTimeInterval(120)
        #expect(try notes.merge(remote: again, text: "Plan\nFriday", base: nil).conflictCopy == nil)
        #expect(try notes.listNotes().count == 2)
    }

    @Test func anOlderTextFromElsewhereIsKeptTooWhenThisOneWins() throws {
        let base = try make("Plan\nMonday")
        var remote = base.manifest
        remote.modifiedAt = Date().addingTimeInterval(-60)
        try notes.saveText("Plan\nFriday", of: base.id)
        let outcome = try notes.merge(remote: remote, text: "Plan\nTuesday", base: base.manifest)
        #expect(outcome.note.text == "Plan\nFriday")
        #expect(outcome.conflictCopy?.text == "Plan (conflicting copy)\nTuesday")
        #expect(outcome.needsUpload)
    }

    @Test func aRemoteEditReplacesAnUntouchedNoteAndNeedsNoUpload() throws {
        let outcome = try diverge(remoteText: "Plan\nFriday")
        #expect(outcome.note.text == "Plan\nFriday")
        #expect(!outcome.needsUpload)
        #expect(outcome.conflictCopy == nil)
    }

    /// Both devices added a topic, so they hold the lists in different orders. The one that merged sends its result, and
    /// the other takes it as it is instead of sending its own order back, forever.
    @Test func twoDevicesSettleOnOneResult() throws {
        let merged = try diverge(local: { $0.topicIDs = [UUID()] }, remote: { $0.topicIDs = [UUID()] }).note
        let other = NoteRepository(rootURL: folder.url.appendingPathComponent("other"))
        var sent = merged.manifest
        sent.topicIDs.reverse()
        try other.create(StoredNote(manifest: sent, text: merged.text))
        let outcome = try other.merge(remote: merged.manifest, text: merged.text, base: other.loadNote(merged.id)?.manifest)
        #expect(outcome.note.manifest == merged.manifest)
        #expect(!outcome.needsUpload)
    }

    @Test func anAttachmentRemovedElsewhereGoesAndOneAddedHereStays() throws {
        let base = try make("Trip")
        let old = try #require(try notes.addAttachment(from: file("old"), to: base.id, filename: "old.txt", contentType: "public.plain-text").attachments.last)
        let shared = try #require(try notes.loadNote(base.id))
        let new = try #require(try notes.addAttachment(from: file("new"), to: base.id, filename: "new.txt", contentType: "public.plain-text").attachments.last)
        var remote = shared.manifest
        remote.removeAttachment(old.id)
        let outcome = try notes.merge(remote: remote, text: base.text, base: shared.manifest)
        #expect(outcome.note.attachments.map(\.id) == [new.id])
        #expect(outcome.note.localAttachmentIDs == [new.id])
        // Even for a device that lost track of what it last exchanged.
        #expect(try notes.merge(remote: shared.manifest, text: base.text, base: nil).note.attachments.map(\.id) == [new.id])
    }

    @Test func topicsMergeAndStayDeleted() throws {
        let base = try notes.saveTopic(NoteTopic(name: "Food"))
        var local = base
        local.icon = "fork.knife"
        try notes.saveTopic(local)
        var remote = base
        remote.name = "Restaurants"
        remote.modifiedAt = Date().addingTimeInterval(60)
        let merged = try notes.merge(remote: remote, base: base)
        #expect(merged.topic.name == "Restaurants")
        #expect(merged.topic.icon == "fork.knife")
        #expect(merged.needsUpload)
        try notes.deleteTopic(base.id)
        #expect(try notes.merge(remote: remote, base: base).topic.isTombstoned)
        #expect(try notes.listTopics().isEmpty)
    }

    @Test func aTopicSavedFromAnOlderCopyKeepsWhatChangedSince() throws {
        let cost = NoteFieldDefinition(name: "Cost", type: .number)
        let opened = try notes.saveTopic(NoteTopic(name: "Food", template: NoteTopicTemplate(entryLabel: "Visits", entryFields: [cost])))
        var changed = opened
        changed.name = "Restaurants"
        changed.template?.entryFields.append(NoteFieldDefinition(name: "Rating", type: .rating))
        try notes.saveTopic(changed)
        var local = opened
        local.color = "green"
        local.template?.entryLabel = "Dishes"
        let saved = try notes.saveTopic(local, basedOn: opened)
        #expect(saved.name == "Restaurants")
        #expect(saved.color == "green")
        #expect(saved.template?.entryLabel == "Dishes")
        #expect(saved.template?.entryFields.map(\.name) == ["Cost", "Rating"])
    }

    @Test func topicsPutInEachOtherStayInSight() {
        var (first, second) = (NoteTopic(name: "First"), NoteTopic(name: "Second"))
        first.parentID = second.id
        second.parentID = first.id
        let binder = NoteBinder(topics: [first, second])
        let top = binder.childTopics(of: nil)
        #expect(top.count == 1)
        #expect(top.flatMap { binder.childTopics(of: $0.id) }.count == 1)
        #expect(binder.topicAndDescendants(top[0].id) == [first.id, second.id])
    }

    // MARK: Earlier versions

    @Test func aTextThatStoodIsKeptOnceAndComesBack() throws {
        // Written long ago: the first change puts it aside, the typing that follows adds nothing.
        let note = try make("Eggs, flour, milk and a pinch of salt for the pancakes")
        for text in ["Eggs, flour, milk and a pinch of salt for the pancakes.", "Eggs, flour, milk and a pinch of salt for the pancakes. Whisk"] {
            try notes.saveText(text, of: note.id)
        }
        #expect(try notes.versions(of: note.id).map(\.text) == [note.text])
        // Half of it gone at once is kept, however fresh.
        try notes.saveText("Eggs", of: note.id)
        let versions = try notes.versions(of: note.id)
        #expect(versions.map(\.text) == [note.text, "Eggs, flour, milk and a pinch of salt for the pancakes. Whisk"])

        let restored = try notes.restoreVersion(versions[1], of: note.id)
        #expect(restored.text == versions[1].text)
        #expect(try notes.versions(of: note.id).last?.text == "Eggs")
        #expect(try notes.loadNote(note.id) == restored)

        try notes.purge(note.id)
        #expect(try notes.versions(of: note.id).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: notes.layout.noteDirectoryURL(for: note.id).path) == ["manifest.json"])
    }

    @Test func twoDevicesHistoriesBecomeOne() throws {
        let elsewhere = TemporaryFolder()
        let theirs = NoteRepository(rootURL: elsewhere.url)
        let note = try make("Version one, as it was first written down")
        try theirs.create(note)
        // Each puts a text aside. Only what both know now is on both.
        try notes.saveText("Mine", of: note.id)
        try theirs.saveText("Version one, as it was first written down, and more", of: note.id)
        try theirs.saveText("Theirs", of: note.id)
        func exchange(_ from: NoteRepository, _ to: NoteRepository, base: NoteManifest?) throws -> NoteMergeOutcome {
            let sent = try #require(try from.loadNote(note.id))
            return try to.merge(remote: sent.manifest, text: sent.text, versions: from.versions(of: note.id), base: base)
        }
        #expect(try exchange(theirs, notes, base: note.manifest).needsUpload)
        let merged = try #require(try notes.loadNote(note.id)).manifest
        #expect(try !exchange(notes, theirs, base: theirs.loadNote(note.id)?.manifest).needsUpload)
        #expect(try notes.versions(of: note.id) == theirs.versions(of: note.id))
        #expect(try notes.versions(of: note.id).count == 2)
        #expect(try theirs.loadNote(note.id)?.manifest == merged)

        // An Afterword from before there were versions says nothing of them. They stay, and go back up.
        var old = merged
        old.history = nil
        old.isPinned = true
        let outcome = try notes.merge(remote: old, text: "Theirs", base: merged)
        #expect(outcome.needsUpload)
        #expect(outcome.note.isPinned)
        #expect(outcome.note.manifest.history == merged.history)
        // Nor does it know of any once it is newer, and starts over: both stay.
        let started = NoteVersion(date: Date(), keptAt: Date(), text: "Started over")
        #expect(try notes.merge(remote: outcome.note.manifest, text: "Theirs", versions: [started], base: outcome.note.manifest).needsUpload)
        #expect(try notes.versions(of: note.id).count == 3)
    }

    @Test func aLongHistoryThinsOutButReachesBack() {
        let start = Date(timeIntervalSince1970: 1_796_060_000)
        let versions = (0..<200).map { index in
            let date = start.addingTimeInterval(Double(index * index))
            return NoteVersion(date: date, keptAt: date, text: "Version \(index)")
        }
        let kept = NoteHistory.merge(Array(versions[..<120]), Array(versions[80...]))
        #expect(kept.count == NoteHistory.maximumCount)
        #expect(kept.last == versions.last)
        #expect(kept.first == versions.first)
        #expect(NoteHistory.merge(kept, kept) == kept)
    }

    // MARK: Search and links

    @Test func searchReadsWordsFieldsTopicsAndPins() throws {
        let parent = NoteTopic(name: "Going Out")
        let topic = NoteTopic(name: "Restaurants", parentID: parent.id)
        let rating = UUID(), visited = UUID()
        func note(_ text: String, _ change: (inout NoteManifest) -> Void) -> StoredNote {
            var manifest = NoteManifest()
            change(&manifest)
            return StoredNote(manifest: manifest, text: text)
        }
        let luigi = note("Luigi's\nGreat café") {
            $0.topicIDs = [topic.id]
            $0.setField(rating, name: "My Rating", data: .rating(5))
            $0.setField(visited, name: "Visited", data: .date("2026-11-20"))
        }
        let diner = note("Diner\nSee [[luigi's]]") {
            $0.topicIDs = [topic.id]
            $0.isPinned = true
            $0.setField(rating, name: "My Rating", data: .rating(2))
        }
        let binder = NoteBinder(notes: [luigi, diner], topics: [parent, topic])
        let titles = { (query: String) in binder.search(query).map(\.title) }
        #expect(titles("cafe") == ["Luigi's"])
        #expect(titles("myrating>=4") == ["Luigi's"])
        #expect(titles("visited<=2026-11") == ["Luigi's"])
        #expect(titles("#going is:pinned") == ["Diner"])
        #expect(titles("nofield:x").isEmpty)
        #expect(binder.topicPath(topic.id) == "Going Out › Restaurants")
        #expect(binder.notes(.topic(topic.id), sort: .title).map(\.title) == ["Diner", "Luigi's"])
        #expect(binder.note(titled: "luigi's")?.id == luigi.id)
        #expect(binder.backlinks(to: luigi.id).map(\.title) == ["Diner"])
    }

    @Test func subNotesFollowTheirParent() throws {
        let topic = NoteTopic(name: "Restaurants", template: NoteTopicTemplate(entryLabel: "Visits", entryFields: [.init(name: "Cost", type: .number)]))
        var manifest = NoteManifest()
        manifest.topicIDs = [topic.id]
        let parent = StoredNote(manifest: manifest, text: "Luigi's")
        var child = NoteManifest()
        child.parentID = parent.id
        var binder = NoteBinder(notes: [parent, StoredNote(manifest: child, text: "Lunch")], topics: [topic])
        #expect(binder.subNotes(of: parent.id).map(\.text) == ["Lunch"])
        #expect(binder.notes(.all).map(\.text) == ["Luigi's"])
        #expect(binder.entries(inTopic: topic.id).map(\.text) == ["Lunch"])
        #expect(binder.suggestedFields(for: binder.notes[child.id]!).map(\.name) == ["Cost"])
        binder.remove(parent.id)
        #expect(binder.notes(.unfiled).map(\.text) == ["Lunch"])
    }

    // MARK: CLI

    private func run(_ arguments: String..., input: String = "") async -> AfterwordCLI.Output {
        await AfterwordCLI.run(arguments: ["notes"] + arguments, defaultRootURL: folder.url, standardInput: { input })
    }

    @Test func theCLICreatesAppendsFindsAndShows() async throws {
        let topic = try notes.saveTopic(NoteTopic(name: "Work"))
        #expect(await run("create", "Standup", "- [ ] ship notes", "--topic", "work").exitCode == 0)
        let note = try #require(try notes.listNotes().first)
        #expect(note.topicIDs == [topic.id])
        #expect(await run("append", "standup", "-", input: "- [ ] review\n").exitCode == 0)
        #expect(try notes.loadNote(note.id)?.text == "Standup\n- [ ] ship notes\n- [ ] review")
        #expect(FileManager.default.fileExists(atPath: notes.layout.notesDirectoryURL.appendingPathComponent(".changed").path))

        #expect(await run("search", "review").stdout.contains("Standup  [Work]"))
        #expect(await run("show", String(note.id.uuidString.prefix(8))).stdout.hasPrefix("Standup\n- [ ] ship notes"))
        let listed = try JSONSerialization.jsonObject(with: Data(await run("list", "--json").stdout.utf8)) as? [[String: Any]]
        #expect(listed?.first?["title"] as? String == "Standup")
        #expect(listed?.first?["topics"] as? [String] == ["Work"])
        #expect(await run("create", "Lost", "--topic", "wrok").exitCode == 2)
        #expect(await run("append", "nowhere", "text").exitCode == 2)
        try notes.trash(note.id)
        #expect(await run("list").stdout == "No matching notes.\n")
        #expect(await run("append", "standup", "text").exitCode == 2)
    }
}
