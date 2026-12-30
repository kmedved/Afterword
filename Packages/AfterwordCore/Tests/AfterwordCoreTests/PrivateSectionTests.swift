@testable import AfterwordCore
import AVFAudio
import Foundation
import Testing

@Suite("Private section")
struct PrivateSectionTests {
    private let folder = TemporaryFolder()
    private let keys = PrivateKeyRing([PrivateKey()])!
    private var library: FileRecordingRepository { FileRecordingRepository(rootURL: folder.url) }
    private var notes: NoteRepository { NoteRepository(rootURL: folder.url) }
    private var stores: PrivateStores { PrivateStores(libraryRoot: folder.url, keys: keys) }
    private var replica: PrivateReplica { PrivateReplica(libraryRoot: folder.url) }

    private func file(_ data: Data, _ name: String = UUID().uuidString) throws -> URL {
        let url = folder.url.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func bytes(_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) }) }

    private func mover() -> PrivateMover {
        PrivateMover(libraryRoot: folder.url, recordings: library, notes: notes, stores: stores, scratch: folder.url.appendingPathComponent("scratch"))
    }

    /// Everything in every file under a folder.
    private func contents(of folder: URL) -> Data {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
        return files.reduce(into: Data()) { $0 += (try? Data(contentsOf: $1)) ?? Data() }
    }

    // MARK: Sealed files

    @Test(arguments: [0, 1, SealedFile.pieceSize - 1, SealedFile.pieceSize, SealedFile.pieceSize * 2 + 5])
    func aSealedFileOpensToWhatWasSealed(size: Int) throws {
        let plain = bytes(size)
        let sealed = try SealedFile.seal(plain, path: "a/b", with: keys.sealing)
        #expect(try SealedFile.open(sealed, path: "a/b", with: keys) == plain)

        let (source, piecewise, opened) = (try file(plain), folder.url.appendingPathComponent("s"), folder.url.appendingPathComponent("o"))
        try SealedFile.seal(source, to: piecewise, path: "a/b", with: keys.sealing)
        #expect(SealedFile.plainSize(of: piecewise) == Int64(size))
        #expect(try SealedFile.open(Data(contentsOf: piecewise), path: "a/b", with: keys) == plain)
        try SealedFile.open(file(sealed), to: opened, path: "a/b", with: keys)
        #expect(try Data(contentsOf: opened) == plain)
    }

    @Test func aSealedFileOpensOnlyUnchangedInItsPlaceAndWithItsKey() throws {
        let sealed = try SealedFile.seal(bytes(SealedFile.pieceSize + 10), path: "Recordings/1/audio.caf", with: keys.sealing)
        let other = PrivateKeyRing([PrivateKey()])!
        #expect(throws: SealedFileError.damaged) { try SealedFile.open(sealed, path: "Recordings/2/audio.caf", with: keys) }
        #expect(throws: SealedFileError.missingKey(keys.sealing.name)) { try SealedFile.open(sealed, path: "Recordings/1/audio.caf", with: other) }
        for index in [20, 50, 57, 100, sealed.count - 1] {
            var changed = sealed
            changed[index] ^= 1
            #expect(throws: SealedFileError.damaged) { try SealedFile.open(changed, path: "Recordings/1/audio.caf", with: keys) }
        }
        let short = try file(sealed.dropLast(26))
        #expect(SealedFile.plainSize(of: short) == nil)
        #expect(throws: SealedFileError.damaged) { try SealedFile.read(short, path: "Recordings/1/audio.caf", with: keys) { _ in } }
        #expect(try SealedFile.seal(Data("x".utf8), path: "p", with: keys.sealing) != SealedFile.seal(Data("x".utf8), path: "p", with: keys.sealing))
    }

    @Test func twoDevicesKeysBothOpenAndTheOlderOneSeals() throws {
        let first = try #require(PrivateKey(keychainData: bytes(32) + Data([0, 0, 1, 0x80, 0, 0, 0, 0])))
        let second = PrivateKey()
        #expect(PrivateKey(keychainData: second.keychainData) == second)
        let ring = try #require(PrivateKeyRing([second, first, second]))
        #expect(ring.sealing == first)
        #expect(ring.keys.count == 2)
        #expect(try SealedFile.open(SealedFile.seal(bytes(9), path: "p", with: second), path: "p", with: ring) == bytes(9))
        #expect(PrivateKeyRing([]) == nil)
        #expect(PrivateKey(keychainData: bytes(39)) == nil)
    }

    // MARK: Recording straight into it

    /// Half a second of a tone.
    private func tone(_ format: AVAudioFormat) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 12_000)!
        buffer.frameLength = buffer.frameCapacity
        for frame in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][frame] = sin(Float(frame) * 0.1) * 0.5 }
        return buffer
    }

    private func draft(seconds: Int, _ id: UUID = UUID()) throws -> (id: UUID, writer: PrivateDraftWriter, file: URL) {
        let details = PrivateDraftDetails(createdAt: Date(timeIntervalSince1970: 1_796_060_000), sourceDevice: .iPhone, localeIdentifier: "en_US")
        let writer = try stores.makeDraft(id, details: details)
        for _ in 0..<(seconds * 2) { try writer.write(from: tone(writer.processingFormat)) }
        return (id, writer, stores.draftFolder(for: id).appendingPathComponent("recording.sealed"))
    }

    @Test func aFinishedDraftBecomesARecordingThatPlays() async throws {
        let (id, writer, _) = try draft(seconds: 3)
        #expect(stores.draftIDs() == [id])
        writer.close()
        try writer.finish(.userStopped)
        // Nothing on the disk is AAC, or says anything.
        #expect(contents(of: replica.rootURL).range(of: Data([0xFF, 0xF1, 0x58, 0x40])) == nil)
        #expect(contents(of: replica.rootURL).range(of: Data("en_US".utf8)) == nil)

        #expect(await stores.takeInDrafts(stores.draftIDs()).saved == [id])
        #expect(!FileManager.default.fileExists(atPath: stores.draftFolder(for: id).path))
        let recording = try #require(try await stores.recordings.loadRecording(id: id))
        #expect(recording.manifest.endReason == .userStopped)
        #expect(recording.manifest.localeIdentifier == "en_US")
        #expect(SealedFile.isSealed(try Data(contentsOf: #require(recording.audioURL))))

        let played = try AVAudioFile(forReading: stores.recordings.openAudio(of: recording, in: folder.url))
        #expect(recording.manifest.durationMs == Int((Double(played.length) / played.processingFormat.sampleRate * 1_000).rounded()))
        #expect((3_000...3_300).contains(recording.manifest.durationMs))
        let heard = try #require(AVAudioPCMBuffer(pcmFormat: played.processingFormat, frameCapacity: 48_000))
        try played.read(into: heard, frameCount: 48_000)
        #expect((0..<48_000).map { abs(heard.floatChannelData![0][$0]) }.max()! > 0.3)
    }

    /// What a kill leaves is a file that ends anywhere. Everything written before that is there.
    @Test func aDraftCutOffAnywhereKeepsWhatWasWritten() async throws {
        let (id, writer, file) = try draft(seconds: 4)
        let bytes = try Data(contentsOf: file)
        var last = 0
        for length in [bytes.count / 4, bytes.count / 2, bytes.count - 1, bytes.count] {
            try bytes.prefix(length).write(to: file)
            let draft = try #require(try PrivateDraft(id, at: file, with: keys))
            #expect(draft.endReason == .recovered)
            // Only the last ends with a whole chunk. The others are kept beside the recording: a size that was changed looks the same.
            #expect(draft.isDamaged == (length < bytes.count))
            #expect(draft.durationMs > last)
            last = draft.durationMs
        }
        withExtendedLifetime(writer) {}
        #expect(last > 3_800)
        // Killed before there was any sound: nothing to keep.
        let (empty, _, _) = try draft(seconds: 0)
        #expect(await stores.takeInDrafts(stores.draftIDs()).problems.isEmpty)
        #expect(try await stores.recordings.manifestState(id: empty) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: stores.draftFolder(for: empty).deletingLastPathComponent().path).isEmpty)
    }

    @Test func aDraftOpensOnlyWithItsKeyUnderItsIDAndUpToWhereItWasChanged() async throws {
        let (id, writer, file) = try draft(seconds: 30)
        writer.close()
        try writer.finish(.userStopped)
        #expect(throws: SealedFileError.missingKey(keys.sealing.name)) { try PrivateDraft(id, at: file, with: PrivateKeyRing([PrivateKey()])!) }
        #expect(throws: SealedFileError.damaged) { try PrivateDraft(UUID(), at: file, with: keys) }
        var bytes = try Data(contentsOf: file)
        bytes[bytes.count / 3] ^= 1
        try bytes.write(to: file)
        let changed = try #require(try PrivateDraft(id, at: file, with: keys))
        #expect(changed.isDamaged)
        // The sound of all chunks before the changed one, and each holds about half a second.
        #expect((bytes.count / 3 - 6_000...bytes.count / 3).contains(Int(changed.byteCount)))
        // What was before that is a recording. The rest isn't thrown away.
        #expect(await stores.takeInDrafts(stores.draftIDs()).saved == [id])
        let folder = stores.draftFolder(for: id), kept = URL(fileURLWithPath: folder.path + ".damaged")
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(await stores.takeInDrafts(stores.draftIDs()).saved.isEmpty)
        // Nor when Afterword stopped between the two.
        try FileManager.default.moveItem(at: kept, to: folder)
        #expect(await stores.takeInDrafts([id]).saved.isEmpty)
        #expect(FileManager.default.fileExists(atPath: kept.path))
    }

    /// The first chunk, or the first sound, or the size of a late one: nothing after it can be read, and all of it is kept.
    @Test func aDraftDamagedAtItsStartIsNotTakenForAnEmptyOne() async throws {
        for place in [60, 260] {
            let (id, writer, file) = try draft(seconds: 2)
            writer.close()
            try writer.finish(.userStopped)
            var bytes = try Data(contentsOf: file)
            bytes[place] ^= 1
            try bytes.write(to: file)
            let (saved, problems) = await stores.takeInDrafts([id])
            #expect(saved.isEmpty)
            #expect(problems.count == 1)
            #expect(FileManager.default.fileExists(atPath: stores.draftFolder(for: id).path + ".damaged"))
        }
        let (id, _, file) = try draft(seconds: 2)
        let bytes = try Data(contentsOf: file)
        try (bytes + [0xFF, 0, 0, 0]).write(to: file)
        #expect(try #require(try PrivateDraft(id, at: file, with: keys)).isDamaged)
        // A size that is possible, and longer than what is left.
        try (bytes.prefix(48) + [0, 0, 0x80, 0] + bytes.dropFirst(52)).write(to: file)
        #expect(throws: SealedFileError.damaged) { try PrivateDraft(id, at: file, with: keys) }
    }

    @Test func aDraftNeverBringsBackADeletedRecording() async throws {
        let (id, writer, file) = try draft(seconds: 1)
        writer.close()
        try writer.finish(.userStopped)
        let copy = try Data(contentsOf: file)
        _ = await stores.takeInDrafts(stores.draftIDs())
        try await stores.recordings.purgeToTombstone(id: id)
        // As if Afterword had stopped before the draft was gone.
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try copy.write(to: file)
        #expect(await stores.takeInDrafts(stores.draftIDs()).saved.isEmpty)
        #expect(try await stores.recordings.manifestState(id: id)?.isTombstoned == true)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: Sharing into it

    @Test func whatIsSharedIntoItOpensOnlyWithTheKey() throws {
        let inbox = ShareInbox(appGroup: folder.url)
        #expect(inbox.privateKey == nil)
        try inbox.publish(keys.sealing.inboxKey)
        let key = try #require(inbox.privateKey)
        let letter = SharedItem.File(name: "../../Severance.pdf", contentType: "com.adobe.pdf")
        let item = SharedItem(kind: .note, text: "Severance letter", files: [letter], stagedAt: Date(timeIntervalSince1970: 1_796_060_000))
        let source = try file(bytes(SealedFile.pieceSize + 7), "source")
        try inbox.addFile(source, letter, of: item.id, sealedWith: key)
        #expect(inbox.pendingPrivate().isEmpty)
        try inbox.add(item, sealedWith: key)

        #expect(contents(of: inbox.folder).range(of: Data("everance".utf8)) == nil)
        #expect(inbox.pending().isEmpty)
        #expect(inbox.pendingPrivate() == [item.id])
        #expect(try inbox.privateItem(item.id, with: keys) == item)
        // Locked meanwhile: the folder for opened files is gone, and stays gone.
        let openedFiles = folder.url.appendingPathComponent("opened")
        #expect(throws: (any Error).self) { try inbox.open(letter, of: item.id, in: openedFiles, with: keys) }
        #expect(!FileManager.default.fileExists(atPath: openedFiles.path))
        try FileManager.default.createDirectory(at: openedFiles, withIntermediateDirectories: false)
        let opened = try inbox.open(letter, of: item.id, in: openedFiles, with: keys)
        #expect(opened.lastPathComponent == "Severance.pdf")
        #expect(try Data(contentsOf: opened) == bytes(SealedFile.pieceSize + 7))
        #expect(throws: SealedFileError.missingKey(keys.sealing.name)) { try inbox.privateItem(item.id, with: PrivateKeyRing([PrivateKey()])!) }
        // Sealed by someone who has only the public half, it is never taken for one of the section's own files.
        let forged = try SealedFile.seal(Data("{}".utf8), path: "p", with: key)
        #expect(throws: SealedFileError.unreadableFormat) { try SealedFile.open(forged, path: "p", with: keys) }

        inbox.remove(item.id)
        #expect(inbox.pendingPrivate().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: inbox.folder.path) == ["private-inbox.pub"])
    }

    @Test func theOpenInboxKeepsWhatIsWholeAndStillReadsOlderShares() throws {
        let inbox = ShareInbox(appGroup: folder.url)
        let clip = SharedItem.File(name: "Memo.m4a", contentType: "public.mpeg-4-audio")
        let item = SharedItem(kind: .recording, title: "Memo", files: [clip], stagedAt: Date(timeIntervalSince1970: 1_796_060_100))
        try inbox.addFile(file(Data("sound".utf8)), clip, of: item.id, sealedWith: nil)
        try inbox.add(item, sealedWith: nil)
        // As the last version of the share sheet left one.
        let old = UUID()
        try FileManager.default.createDirectory(at: inbox.folder.appendingPathComponent(old.uuidString), withIntermediateDirectories: true)
        try Data("video".utf8).write(to: inbox.folder.appendingPathComponent("\(old.uuidString)/Clip.mov"))
        try Data(#"{"id":"\#(old.uuidString)","filename":"Clip.mov","suggestedTitle":"Clip","stagedAt":"2026-12-01T10:00:00Z"}"#.utf8)
            .write(to: inbox.folder.appendingPathComponent("\(old.uuidString).ready.json"))
        // One whose file is missing would fail every time.
        try inbox.add(SharedItem(kind: .note, files: [clip]), sealedWith: nil)

        let pending = inbox.pending()
        #expect(pending.map(\.id) == [old, item.id] || pending.map(\.id) == [item.id, old])
        #expect(pending.first { $0.id == old }?.kind == .recording)
        for item in pending { #expect(try Data(contentsOf: inbox.url(of: item.files[0], in: item)).count == 5) }
    }

    // MARK: Moving

    /// Two captures of one event with a transcript and a summary, and a note with a file, in a nested topic.
    private func sample() async throws -> (recordings: [UUID], note: UUID) {
        let audio = bytes(SealedFile.pieceSize + 300), group = UUID()
        var ids: [UUID] = []
        for trashedAt in [nil, Date(timeIntervalSince1970: 1_796_060_500)] {
            let manifest = RecordingManifest(
                id: UUID(), createdAt: Date(timeIntervalSince1970: 1_796_060_000), sourceDevice: .iPhone, audioFilename: "secret call.caf",
                durationMs: 1000, audioByteCount: Int64(audio.count), audioSHA256: AudioDigest.sha256Hex(data: audio), title: "Severance talk",
                trashedAt: trashedAt, testing: true, captureGroupID: group
            )
            _ = try await library.saveRecording(manifest: manifest, audioSourceURL: file(audio))
            ids.append(manifest.id)
        }
        try await library.saveTranscript(.sample("We discussed the severance", of: ids[0]))
        let stored = try #require(try await library.loadRecording(id: ids[0]))
        let transcript = try #require(stored.preferredTranscript())
        try await library.saveSummary(RecordingSummary(
            recordingId: ids[0], preset: .concise, text: "Severance", generatedAt: Date(timeIntervalSince1970: 1_796_060_100),
            provider: "apple-intelligence", providerName: "Apple Intelligence", sourceEngine: transcript.engine, sourceHash: SummaryInput.hash(of: transcript)
        ))
        let work = try notes.saveTopic(NoteTopic(name: "Work"))
        let pay = try notes.saveTopic(NoteTopic(name: "Pay", parentID: work.id))
        var manifest = NoteManifest()
        manifest.topicIDs = [pay.id]
        manifest.recordingID = ids[0]
        let note = try notes.create(StoredNote(manifest: manifest, text: "Severance, first draft"))
        try notes.restoreVersion(NoteVersion(date: Date(), keptAt: Date(), text: "Severance notes"), of: note.id)
        try notes.addAttachment(from: file(Data("severance letter".utf8)), to: note.id, filename: "letter.txt", contentType: "public.plain-text")
        return (ids, note.id)
    }

    @Test func movingInLeavesOnlySealedCopiesAndTombstones() async throws {
        let (recordings, note) = try await sample()
        let manifests = try await library.listRecordings(includeTrashed: true).map(\.manifest)
        // The other capture goes along, from Recently Deleted too.
        #expect(Set(PrivateMover.wholeGroups(of: [recordings[0]], in: manifests)) == Set(recordings))

        let begun = try await mover().begin(.intoPrivate, recordings: recordings, notes: [note])
        let move = try await mover().run(begun)
        #expect(move.step == .waitingForCloud)
        #expect(PrivateMoveJournal(libraryRoot: folder.url).moves() == [move])

        // Nothing anywhere under the library says what they were about anymore.
        for word in ["everance", "secret call"] { #expect(contents(of: replica.rootURL).range(of: Data(word.utf8)) == nil) }
        #expect(contents(of: folder.url.appendingPathComponent("Recordings")).range(of: Data("everance".utf8)) == nil)
        #expect(contents(of: folder.url.appendingPathComponent("Notes")).range(of: Data("everance".utf8)) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.appendingPathComponent("scratch").path).isEmpty)
        for id in recordings { #expect(try await library.manifestState(id: id)?.isTombstoned == true) }
        #expect(try notes.loadNote(note)?.manifest.isTombstoned == true)

        let copies = try await stores.recordings.listRecordings(includeTrashed: true)
        #expect(copies.count == 2)
        #expect(Set(copies.map(\.id)).isDisjoint(with: recordings))
        #expect(Set(copies.map(\.manifest.captureGroupID)).count == 1)
        #expect(copies.allSatisfy { $0.manifest.testing == nil && $0.manifest.title == "Severance talk" })
        let live = try #require(copies.first { $0.manifest.isLive })
        #expect(live.preferredTranscript()?.segments.first?.text == "We discussed the severance")
        #expect(live.summaries[.concise]?.isStale(in: live) == false)
        #expect(try stores.recordings.audioData(of: live) == bytes(SealedFile.pieceSize + 300))

        let moved = try #require(try stores.notes.listNotes().first)
        #expect(moved.text == "Severance notes")
        #expect(try stores.notes.versions(of: moved.id).map(\.text) == ["Severance, first draft"])
        #expect(moved.manifest.recordingID == live.id)
        #expect(try stores.notes.binder().topicPath(moved.topicIDs[0]) == "Work › Pay")
        let letter = try stores.notes.openAttachment(moved.attachments[0], of: moved.id, in: folder.url)
        #expect(try String(contentsOf: letter, encoding: .utf8) == "severance letter")
    }

    @Test func movingOutAndInAgainNeverReusesAnID() async throws {
        let (recordings, note) = try await sample()
        let inside = try await mover().run(mover().begin(.intoPrivate, recordings: recordings, notes: [note]))
        let out = try await mover().run(mover().begin(.outOfPrivate, recordings: Array(inside.recordings.values), notes: Array(inside.notes.values)))
        let back = try await library.listRecordings(includeTrashed: true)
        #expect(back.count == 2)
        #expect(try notes.listNotes().first?.text == "Severance notes")
        // The topics it had are still there and are used again.
        #expect(try notes.listTopics().count == 2)
        #expect(try await stores.recordings.listRecordings(includeTrashed: true).isEmpty)
        #expect(try stores.notes.listNotes(includeTrashed: true).isEmpty)
        let again = try await mover().run(mover().begin(.intoPrivate, recordings: Array(out.recordings.values), notes: []))
        let used = recordings + inside.recordings.values + out.recordings.values + again.recordings.values
        #expect(Set(used).count == 8)
        for id in recordings { #expect(try await library.manifestState(id: id)?.isTombstoned == true) }
    }

    @Test func anInterruptedMoveIsCarriedOnAndTakesWhatArrivedSince() async throws {
        let (recordings, note) = try await sample()
        let move = try await mover().begin(.intoPrivate, recordings: recordings, notes: [note])
        _ = try await mover().run(move)
        // The same move again, as after a crash that lost only the last step, changes nothing.
        #expect(try await mover().run(move).step == .waitingForCloud)
        #expect(try await stores.recordings.listRecordings(includeTrashed: true).count == 2)
        #expect(try stores.notes.listNotes().count == 1)

        // An original that is no longer what was copied stays.
        let audio = bytes(400)
        let manifest = RecordingManifest.sample(of: audio)
        let copied = try await library.saveRecording(manifest: manifest, audioSourceURL: file(audio))
        try await library.saveTranscript(.sample("late", of: manifest.id))
        #expect(try await library.purgeToTombstone(copied: copied) == false)
        #expect(try await library.manifestState(id: manifest.id)?.isLive == true)
    }

    @Test func aMoveFinishesADeletionThatWasCutShort() async throws {
        let (recordings, note) = try await sample()
        let move = try await mover().run(mover().begin(.intoPrivate, recordings: recordings, notes: [note]))
        // As a crash right after the tombstones were written would leave it.
        let audio = library.layout.recordingDirectoryURL(for: recordings[0]).appendingPathComponent("secret call.caf")
        let text = notes.layout.textURL(for: note)
        for file in [audio, text] { try Data("severance".utf8).write(to: file) }
        _ = try await mover().run(move)
        for file in [audio, text] { #expect(!FileManager.default.fileExists(atPath: file.path)) }
        #expect(try await stores.recordings.listRecordings(includeTrashed: true).count == 2)
    }

    @Test func aRecordingWithATranscriptThatCannotBeReadStays() async throws {
        let (recordings, _) = try await sample()
        // Sealed with a key that hasn't arrived here, or from a newer Afterword.
        let unread = library.layout.transcriptURL(for: recordings[0], engineKey: "unknown")
        try Data("AWPS".utf8).write(to: unread)
        await #expect(throws: PrivateMoveError.unreadable(recordings[0])) {
            try await mover().begin(.intoPrivate, recordings: recordings, notes: [])
        }
        let stored = try #require(try await library.loadRecording(id: recordings[0]))
        await #expect(throws: PrivateMoveError.unreadable(recordings[0])) { try await library.purgeToTombstone(copied: stored) }
        #expect(FileManager.default.fileExists(atPath: unread.path))
        #expect(PrivateMoveJournal(libraryRoot: folder.url).moves().isEmpty)
    }

    @Test func aMovedImportNoLongerWaitsForItsBatch() async throws {
        let audio = bytes(400), origin = RecordingOrigin(app: .macWhisper, importBatchID: "batch")
        let manifest = RecordingManifest(
            id: UUID(), createdAt: Date(timeIntervalSince1970: 1_796_060_000), sourceDevice: .mac, audioFilename: "a.caf", durationMs: 1000,
            audioByteCount: Int64(audio.count), audioSHA256: AudioDigest.sha256Hex(data: audio), origin: origin
        )
        _ = try await library.saveRecording(manifest: manifest, audioSourceURL: file(audio))
        let provenance = TranscriptProvenance(importedFrom: .macWhisper, quality: .gold, importBatchID: "batch", sourceKey: "macwhisper:session:1")
        try await library.saveTranscript(Transcript(
            recordingId: manifest.id, engine: "imported.macwhisper.unknown", localeIdentifier: "en_US", completedAt: Date(timeIntervalSince1970: 1_796_060_000),
            segments: [TranscriptSegment(startMs: 0, endMs: 1000, text: "Hello")], provenance: provenance
        ))
        _ = try await mover().run(mover().begin(.intoPrivate, recordings: [manifest.id], notes: []))
        let copy = try #require(try await stores.recordings.listRecordings().first)
        let moved = try #require(copy.transcriptsByEngine.values.first?.provenance)
        #expect(copy.manifest.origin?.importBatchID == nil)
        #expect(moved.importBatchID == nil)
        #expect(moved.sourceKey == provenance.sourceKey)
        #expect(moved.quality == .gold)
    }

    @Test func aRecordingWithoutItsAudioHereDoesNotMove() async throws {
        let audio = bytes(400)
        let manifest = RecordingManifest.sample(of: audio)
        try await library.saveManifestOnly(manifest)
        await #expect(throws: PrivateMoveError.fileNotHere(manifest.id)) { try await mover().begin(.intoPrivate, recordings: [manifest.id], notes: []) }
        #expect(PrivateMoveJournal(libraryRoot: folder.url).moves().isEmpty)
        #expect(try await library.manifestState(id: manifest.id)?.isLive == true)
    }

    // MARK: Without the key

    /// Another device with the same key and nothing on it.
    private struct Device {
        let folder = TemporaryFolder()
        let stores: PrivateStores
        var replica: PrivateReplica { PrivateReplica(libraryRoot: folder.url) }
        init(_ keys: PrivateKeyRing) { stores = PrivateStores(libraryRoot: folder.url, keys: keys) }
    }

    @Test func aLockedDeviceKeepsUpWithoutTheKey() async throws {
        let (recordings, note) = try await sample()
        _ = try await mover().run(mover().begin(.intoPrivate, recordings: recordings, notes: [note]))
        let other = Device(keys)
        for item in replica.items() {
            #expect(PrivateItem(name: item.name) == item)
            if item.isAsset {
                let file = try #require(replica.fileURL(of: item))
                try other.replica.storeAsset(from: file, as: item, fileExtension: file.pathExtension)
            } else {
                let content = try #require(try replica.content(of: item))
                #expect(try other.replica.store(content, as: item, lastExchanged: nil) == .stored)
            }
        }
        #expect(Set(other.replica.items()) == Set(replica.items()))
        let live = try #require(try await other.stores.recordings.listRecordings().first)
        #expect(try other.stores.recordings.audioData(of: live) == bytes(SealedFile.pieceSize + 300))
        let theirNote = try #require(try other.stores.notes.listNotes().first)
        #expect(theirNote.localAttachmentIDs.count == 1)
        #expect(try other.stores.notes.versions(of: theirNote.id).count == 1)

        // A newer state replaces the one iCloud had last, and nothing else.
        let item = PrivateItem.recording(live.id)
        let before = try #require(try replica.content(of: item))
        _ = try await stores.recordings.updateTitle(id: live.id, title: "Renamed")
        let after = try #require(try replica.content(of: item))
        #expect(try other.replica.store(after, as: item, lastExchanged: before.digest) == .stored)
        #expect(try other.replica.store(after, as: item, lastExchanged: before.digest) == .unchanged)
        _ = try await other.stores.recordings.updateTags(id: live.id, tags: ["pay"])
        _ = try await stores.recordings.updateTitle(id: live.id, title: "Renamed again")
        let newest = try #require(try replica.content(of: item))
        #expect(try other.replica.store(newest, as: item, lastExchanged: after.digest) == .conflict)
        try await other.stores.merge(newest, as: item, base: after.main)
        let merged = try #require(try await other.stores.recordings.loadRecording(id: live.id)).manifest
        #expect(merged.title == "Renamed again")
        #expect(merged.tags == ["pay"])

        // A deletion needs no key either, and stays.
        try await stores.recordings.purgeToTombstone(id: live.id)
        let tombstone = try #require(try replica.content(of: item))
        #expect(try other.replica.store(tombstone, as: item, lastExchanged: nil) == .stored)
        #expect(other.replica.isDeleted(.transcript(live.id, engineKey: "apple-speech")))
        #expect(other.replica.fileURL(of: .audio(live.id)) == nil)
        #expect(try other.replica.store(newest, as: item, lastExchanged: tombstone.digest) == .deletedHere)
        #expect(try await other.stores.recordings.loadRecording(id: live.id)?.manifest.isTombstoned == true)
    }

    @Test func nothingReadableIsTakenInButTombstones() async throws {
        let audio = bytes(10)
        let manifest = RecordingManifest.sample(of: audio)
        let plain = PrivateContent(main: try AfterwordJSONCoding.makeEncoder().encode(manifest))
        #expect(throws: SealedFileError.unreadableFormat) { try replica.store(plain, as: .recording(manifest.id), lastExchanged: nil) }
        #expect(throws: SealedFileError.damaged) { try replica.storeAsset(from: file(audio), as: .audio(manifest.id), fileExtension: "caf") }
        // Nor read, had something else put it there.
        let url = replica.recordings.manifestURL(for: manifest.id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try plain.main.write(to: url)
        #expect(try await stores.recordings.listRecordings().isEmpty)
    }

    @Test func twoEditsOfOnePrivateNoteAreMergedFromTheCopyICloudHad() async throws {
        let note = try stores.notes.create(StoredNote(manifest: NoteManifest(), text: "One"))
        let item = PrivateItem.note(note.id), other = Device(keys)
        let base = try #require(try replica.content(of: item))
        #expect(try other.replica.store(base, as: item, lastExchanged: nil) == .stored)
        try other.stores.notes.update(note.id, isEdit: false) { $0.isPinned = true }
        try stores.notes.saveText("One\nTwo", of: note.id)
        let edited = try #require(try replica.content(of: item))
        #expect(try other.replica.store(edited, as: item, lastExchanged: base.digest) == .conflict)
        try await other.stores.merge(edited, as: item, base: base.main)
        let merged = try #require(try other.stores.notes.loadNote(note.id))
        #expect(merged.text == "One\nTwo")
        #expect(merged.isPinned)
        #expect(try other.stores.notes.listNotes().count == 1)
    }

    /// Its Afterword was from before there were versions, and is newer now.
    @Test func versionsLeftOutBeforeAnUpdateAreNotLost() async throws {
        let first = "Version one, as it was first written down"
        let note = try stores.notes.create(StoredNote(manifest: NoteManifest(), text: first))
        try stores.notes.saveText("Two", of: note.id)
        let item = PrivateItem.note(note.id), other = Device(keys)
        let sent = try #require(try replica.content(of: item))
        #expect(sent.history != nil)
        let without = PrivateContent(main: sent.main, text: sent.text)
        #expect(try other.replica.store(without, as: item, lastExchanged: nil) == .stored)
        #expect(throws: NoteRepositoryError.versionsNotHere(note.id)) { try other.stores.notes.versions(of: note.id) }
        // Fetched once more, they are there.
        #expect(try other.replica.store(sent, as: item, lastExchanged: sent.digest) == .stored)
        #expect(try other.stores.notes.versions(of: note.id).map(\.text) == [first])
        #expect(try other.replica.store(sent, as: item, lastExchanged: sent.digest) == .unchanged)

        // Also after something was written here first.
        let third = Device(keys)
        #expect(try third.replica.store(without, as: item, lastExchanged: nil) == .stored)
        try third.stores.notes.saveText("Two and a half, which is longer than the forty bytes", of: note.id)
        try third.stores.notes.saveText("Three", of: note.id)
        #expect(try third.replica.store(sent, as: item, lastExchanged: sent.digest) == .conflict)
        try await third.stores.merge(sent, as: item, base: sent.main)
        #expect(try third.stores.notes.loadNote(note.id)?.text == "Three")
        #expect(try third.stores.notes.versions(of: note.id).map(\.text) == [first])

        // Or when the older one had written in it, which left out that there were any, and the newer one has put one aside since.
        let fourth = Device(keys)
        var older = try #require(try stores.notes.loadNote(note.id)).manifest
        older.history = nil
        let own = "Two and a half, which is longer than the forty bytes"
        _ = try fourth.stores.notes.merge(remote: older, text: own, base: nil)
        try fourth.stores.notes.saveText("Four", of: note.id)
        #expect(try fourth.stores.notes.versions(of: note.id).map(\.text) == [own])
        #expect(try fourth.replica.store(sent, as: item, lastExchanged: sent.digest) == .conflict)
        try await fourth.stores.merge(sent, as: item, base: sent.main, keptVersions: false)
        #expect(try fourth.stores.notes.versions(of: note.id).map(\.text) == [first, own])
    }

    @Test func whatAnotherDeviceWroteIsNeverDropped() async throws {
        let note = try stores.notes.create(StoredNote(manifest: NoteManifest(), text: "One"))
        let item = PrivateItem.note(note.id), other = Device(keys)
        let base = try #require(try replica.content(of: item))
        #expect(try other.replica.store(base, as: item, lastExchanged: nil) == .stored)
        try other.stores.notes.saveText("Theirs", of: note.id)
        try stores.notes.saveText("Ours", of: note.id)
        let theirs = try #require(try other.replica.content(of: item))

        // Both wrote: the text that lost is a note of its own, which has to go up too.
        let copy = try #require(try await stores.merge(theirs, as: item, base: base.main))
        guard case .note(let id) = copy else { return #expect(Bool(false)) }
        #expect(id != note.id)
        #expect(Set(try stores.notes.listNotes().map { $0.text.contains("Theirs") }) == [true, false])

        // Moved out here before their text arrived: the original stays, as they left it. That takes no key.
        try stores.notes.purge(note.id)
        try other.stores.notes.saveText("Theirs, later", of: note.id)
        let later = try #require(try other.replica.content(of: item))
        #expect(try replica.store(later, as: item, lastExchanged: theirs.digest) == .deletedHere)
        try replica.bringBack(later, as: item)
        #expect(try stores.notes.loadNote(note.id)?.text == "Theirs, later")
    }

    @Test func aNoteMovedAwayComesBackOnlyForWhatWouldBeLost() throws {
        let note = try notes.create(StoredNote(manifest: NoteManifest(), text: "One"))
        try notes.purge(note.id)
        var theirs = note.manifest
        theirs.isPinned = true
        #expect(try notes.bringBack(theirs, text: "One", base: note.manifest) == nil)
        // A picture that was attached on another device, with nothing written.
        theirs.attachments = [NoteAttachment(filename: "Bill.jpg", contentType: "public.jpeg", byteCount: 3, sha256: "abc")]
        #expect(try notes.bringBack(theirs, text: "One", base: note.manifest)?.attachments == theirs.attachments)
        // Written there and put back: what it said in between is only there.
        try notes.purge(note.id)
        let between = NoteVersion(date: Date(), keptAt: Date(), text: "Two")
        #expect(try notes.bringBack(note.manifest, text: "One", versions: [between], base: note.manifest) != nil)
        #expect(try notes.versions(of: note.id).map(\.text) == ["Two"])
        // Deleted there too: it stays deleted.
        try notes.purge(note.id)
        #expect(try notes.bringBack(theirs.strippedTombstone(deletedAt: Date()), text: "", base: note.manifest) == nil)
        #expect(try notes.loadNote(note.id)?.manifest.isTombstoned == true)
    }

    // MARK: Command line

    @Test func theCommandLineToolSeesNothingPrivate() async throws {
        let (recordings, note) = try await sample()
        _ = try await mover().run(mover().begin(.intoPrivate, recordings: recordings, notes: [note]))
        let moved = try #require(try await stores.recordings.listRecordings().first)
        for arguments in [["list", "--json"], ["search", "severance"], ["show", moved.id.uuidString], ["notes", "list"], ["notes", "search", "severance"]] {
            let output = await AfterwordCLI.run(arguments: arguments + ["--root", folder.url.path])
            // What was searched for is all it may repeat.
            #expect(!(output.stdout + output.stderr).contains("Severance"), "\(arguments)")
        }
    }

    // MARK: Locking

    @Test func itLocksAMinuteAfterLeavingAndFiveMinutesAfterTheLastUse() {
        let start = ContinuousClock.now
        func after(_ seconds: Int) -> ContinuousClock.Instant { start.advanced(by: .seconds(seconds)) }
        var timer = PrivateLockTimer(unlockedAt: start)
        #expect(!timer.isOver(at: after(299)))
        #expect(timer.isOver(at: after(300)))
        timer.use(at: after(200))
        #expect(!timer.isOver(at: after(499)))
        timer.leave(at: after(210))
        timer.leave(at: after(260))
        // Something still playing in the background doesn't keep it open.
        timer.use(at: after(265))
        #expect(!timer.isOver(at: after(269)))
        #expect(timer.isOver(at: after(270)))
        timer.comeBack(at: after(269))
        #expect(!timer.isOver(at: after(568)))
        #expect(timer.isOver(at: after(569)))
    }
}
