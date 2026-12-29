import AVFAudio
import AfterwordCore
@testable import AfterwordKeyboardKit
import Foundation
import JavaScriptCore
import Testing
import UIKit

/// A bridge in its own temporary folder.
private func makeBridge(in folder: TemporaryFolder) -> KeyboardBridge {
    KeyboardBridge(directory: folder.url.appendingPathComponent("KeyboardBridge", isDirectory: true))
}

// MARK: - P1: warm-session Paste offer

@MainActor
@Suite("Dictation Delivery")
struct DictationDeliveryTests {
    private let folder = TemporaryFolder()
    private let bridge: KeyboardBridge

    init() { bridge = makeBridge(in: folder) }

    @Test("Stop holds the selected engine even after the controller's preferences are gone")
    func stopSnapshotsEngine() {
        var controllerPreferences: KeyboardPreferences? = .default
        controllerPreferences?.automaticEngine = false
        controllerPreferences?.warmEngine = .appleSpeech
        let stopped = KeyboardDictationStop { controllerPreferences ?? .default }

        controllerPreferences = nil
        #expect(stopped.preferences.warmEngine == .appleSpeech)
        #expect(!stopped.preferences.automaticEngine)
    }

    @Test("A private text offered while the Private section is open can't be pasted once it closed")
    func privateOffer() {
        bridge.setPrivateField(until: Date(timeIntervalSinceNow: 30))
        var result = KeyboardResult(jobID: "job-1", text: "Private words.", style: .clean, document: UUID())
        result.isPrivate = true
        bridge.publishResult(result)
        let delivery = KeyboardDictationDelivery()
        let context = KeyboardDictationDelivery.Context(isShown: true, currentDocument: UUID())
        delivery.poll(bridge: bridge, context: context, insert: { _, _ in Issue.record("typed by itself") })
        #expect(delivery.offer?.isPrivate == true)

        bridge.setPrivateField(until: nil)
        #expect(!delivery.paste(bridge: bridge) { _, _ in Issue.record("pasted") })
        delivery.poll(bridge: bridge, context: context, insert: { _, _ in Issue.record("typed by itself") })
        #expect(delivery.offer == nil)
    }

    @Test("A result offered after a field switch stays offered across polls, then pastes exactly once and clears")
    func offerSurvivesPolls() throws {
        let started = UUID()
        let elsewhere = UUID()
        let result = KeyboardResult(jobID: "job-1", text: "Ship it today.", style: .clean, document: started)
        bridge.publishResult(result)

        let buffer = KeyboardTextBuffer(text: "Done.")
        let host = AfterwordKeyboardHost(buffer: buffer, model: KeyboardDictationModel())
        let delivery = KeyboardDictationDelivery()
        var inserted: [String] = []
        let insert: (String, DictationStyle?) -> Void = { text, style in
            inserted.append(text)
            host.insertDictation(text, style: style)
        }

        // The warm dictation finishes while the keyboard shows in another field: offered.
        var context = KeyboardDictationDelivery.Context(
            isShown: true, currentDocument: elsewhere, warmJobID: "job-1", warmJobDocument: started
        )
        let first = delivery.poll(bridge: bridge, context: context, insert: insert)
        #expect(first.finishedJobID == "job-1" && first.offeredJobID == "job-1")
        #expect(delivery.offer?.text == "Ship it today.")
        #expect(inserted.isEmpty)

        // The controller settles its job; two more polls (the 50 ms timer) keep the offer and
        // never consume the result unseen.
        context.warmJobID = nil
        context.warmJobDocument = nil
        for _ in 0..<2 {
            let report = delivery.poll(bridge: bridge, context: context, insert: insert)
            #expect(report.finishedJobID == nil && report.offeredJobID == nil)
            #expect(delivery.offer?.id == result.id)
        }
        #expect(inserted.isEmpty)
        #expect(bridge.pendingResult() == result)

        // Paste: in once, then gone everywhere.
        #expect(delivery.paste(bridge: bridge, insert: insert))
        #expect(inserted == ["Ship it today."])
        #expect(buffer.text == "Done. Ship it today.")
        #expect(delivery.offer == nil)
        #expect(bridge.pendingResult() == nil)
        #expect(!delivery.paste(bridge: bridge, insert: insert))
        delivery.poll(bridge: bridge, context: context, insert: insert)
        #expect(delivery.offer == nil)
        #expect(inserted.count == 1)
    }

    @Test("A result for the field the keyboard is in types itself in once; a cancelled job's is consumed unseen")
    func autoInsertAndCancel() throws {
        let field = UUID()
        let delivery = KeyboardDictationDelivery()
        var inserted: [String] = []
        let insert: (String, DictationStyle?) -> Void = { text, _ in inserted.append(text) }

        bridge.publishResult(KeyboardResult(jobID: "job-a", text: "Here.", style: .clean, document: field))
        let context = KeyboardDictationDelivery.Context(isShown: true, currentDocument: field, warmJobID: "job-a", warmJobDocument: field)
        let typed = delivery.poll(bridge: bridge, context: context, insert: insert)
        #expect(typed.insertedIDs.count == 1 && typed.offeredJobID == nil)
        delivery.poll(bridge: bridge, context: context, insert: insert)
        #expect(inserted == ["Here."])
        #expect(delivery.offer == nil)

        delivery.cancel(jobID: "job-b")
        let late = KeyboardResult(jobID: "job-b", text: "Never mind.", style: .clean, document: field)
        bridge.publishResult(late)
        delivery.poll(bridge: bridge, context: KeyboardDictationDelivery.Context(isShown: true, currentDocument: field), insert: insert)
        #expect(inserted == ["Here."])
        #expect(delivery.offer == nil)
        #expect(bridge.pendingResult() == nil)
    }

    @Test("Dismissing the offer drops it for good; a held dictation pastes once")
    func dismissAndHeld() throws {
        let delivery = KeyboardDictationDelivery()
        var inserted: [String] = []
        let insert: (String, DictationStyle?) -> Void = { text, _ in inserted.append(text) }
        let context = KeyboardDictationDelivery.Context(isShown: true, currentDocument: UUID())

        let result = KeyboardResult(jobID: "other", text: "From elsewhere.", style: .clean)
        bridge.publishResult(result)
        #expect(delivery.poll(bridge: bridge, context: context, insert: insert).offeredJobID == "other")
        #expect(delivery.offer?.held == false)
        delivery.dismiss(bridge: bridge)
        #expect(delivery.offer == nil)
        delivery.poll(bridge: bridge, context: context, insert: insert)
        #expect(delivery.offer == nil)
        #expect(bridge.pendingResult() == nil)

        let held = KeyboardHeldDictation(text: "Held text.", document: UUID(), style: .clean)
        #expect(bridge.holdDictation(held))
        delivery.poll(bridge: bridge, context: context, insert: insert)
        delivery.poll(bridge: bridge, context: context, insert: insert)
        #expect(delivery.offer == KeyboardDictationDelivery.Offer(id: held.id, text: held.text, held: true, style: .clean))
        #expect(delivery.paste(bridge: bridge, insert: insert))
        #expect(bridge.heldDictation == nil)
        #expect(!delivery.paste(bridge: bridge, insert: insert))
        #expect(inserted == ["Held text."])
    }

    @Test("The strip keeps Paste (with ✕) and Retry (with ✕) up until acted on")
    func stripNotices() {
        let model = KeyboardDictationModel()
        model.hasFullAccess = true
        let keyboard = FullKeyboardView(model: model, target: KeyboardTextBuffer())
        var dismissedOffer = 0
        var dismissedSaved = 0
        model.onDismissOfferedDictation = {
            dismissedOffer += 1
            model.offeredDictation = nil
        }
        model.onDismissSavedRecording = {
            dismissedSaved += 1
            model.savedRecording = nil
        }

        model.offeredDictation = "Ship it."
        model.savedRecording = KeyboardSavedRecording(id: "r1", seconds: 12.4, isRetrying: false)
        #expect(keyboard.stoppedNotice?.button == "Paste")
        #expect(keyboard.stoppedNotice?.dismissible == true)
        // Paste comes first; its ✕ puts away only the offer.
        keyboard.dismissStripNotice()
        #expect(dismissedOffer == 1 && dismissedSaved == 0)
        #expect(keyboard.stoppedNotice == nil)

        let notice = keyboard.savedRecordingNotice
        #expect(notice?.button == "Retry")
        #expect(notice?.dismissible == true)
        #expect(notice?.detail.contains("12 s") == true)
        model.savedRecording?.isRetrying = true
        #expect(keyboard.savedRecordingNotice?.button == "")
        #expect(keyboard.savedRecordingNotice?.dismissible == false)
        model.savedRecording?.isRetrying = false
        keyboard.dismissStripNotice()
        #expect(dismissedSaved == 1)
        #expect(keyboard.savedRecordingNotice == nil)

        // Without Full Access neither shows.
        model.hasFullAccess = false
        model.offeredDictation = "x"
        model.savedRecording = KeyboardSavedRecording(id: "r2", seconds: 1, isRetrying: false)
        #expect(keyboard.stoppedNotice == nil && keyboard.savedRecordingNotice == nil)
    }
}

// MARK: - P1: pending-recording retry never deletes unsaved text

/// Opens when the test says so (a recognizer still working).
@MainActor
private final class Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private extension KeyboardPendingRecording {
    /// Itself as a retry sees it: one more attempt begun.
    var retried: KeyboardPendingRecording { retried(reported: reported) }

    func retried(reported: Bool) -> KeyboardPendingRecording {
        var record = self
        record.attempts += 1
        record.reported = reported
        return record
    }
}

/// Stands in for the keyboard's controller, which only hears about a settled retry.
@MainActor
private final class FakeController {
    var settled: [KeyboardPendingRecordingStore.Settlement] = []
}

/// Serialized: the store tries one recording at a time in a process.
@MainActor
@Suite("Pending Recording Durability", .serialized)
struct PendingRecordingDurabilityTests {
    private let folder = TemporaryFolder()
    private let bridge: KeyboardBridge
    private var directory: URL { folder.url }

    init() { bridge = makeBridge(in: folder) }

    private func makeRecording(
        in directory: URL,
        bridge: KeyboardBridge,
        recordedAt: TimeInterval = Date().timeIntervalSince1970,
        attempts: Int = 1
    ) throws -> (KeyboardPendingRecording, URL) {
        let audio = directory.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let url = KeyboardCaptureFiles.makeURL(in: audio)
        try Data(repeating: 1, count: 4096).write(to: url)
        let record = KeyboardPendingRecording(
            fileName: url.lastPathComponent, document: UUID(), style: .clean, seconds: 4,
            recordedAt: recordedAt, attempts: attempts, reported: true
        )
        bridge.savePendingRecording(record)
        return (record, url)
    }

    /// Retries the next recording to its end, with `text` heard (nil: no engine could take it).
    private func retryNext(bridge: KeyboardBridge, audio: URL, again: Bool = false, text: String?) async throws -> (KeyboardPendingRecording, KeyboardPendingRecordingStore.Settlement) {
        var tried: KeyboardPendingRecording?
        let started = KeyboardPendingRecordingStore.retry(bridge: bridge, directory: audio, again: again, transcribe: { _, record in
            tried = record
            return .init(text: text, style: record.style, keep: text == nil)
        })
        let settlement = await (try #require(started)).value
        return (try #require(tried), settlement)
    }

    @Test("A controller released before recognition finishes: the text is held on disk before the WAV goes")
    func controllerReleasedMidRetry() async throws {
        let (record, wav) = try makeRecording(in: directory, bridge: bridge)
        let audio = wav.deletingLastPathComponent()

        let gate = Gate()
        var controller: FakeController? = FakeController()
        weak let released = controller
        var heldWhenWAVWent: KeyboardHeldDictation?
        let started = KeyboardPendingRecordingStore.retry(
            bridge: bridge,
            directory: audio,
            transcribe: { _, retried in
                #expect(retried.attempts == record.attempts + 1)
                await gate.wait()
                return .init(text: "Recovered words.", style: .clean, keep: false)
            },
            settled: { [weak controller] settlement in controller?.settled.append(settlement) },
            discard: { url in
                heldWhenWAVWent = bridge.heldDictation
                KeyboardCaptureFiles.discard(url)
            }
        )
        let task = try #require(started)
        #expect(KeyboardPendingRecordingStore.savedRecording(bridge: bridge, directory: audio)?.isRetrying == true)

        // The keyboard hides and its controller goes while the recognizer still works.
        controller = nil
        #expect(released == nil)
        gate.open()
        let settlement = await task.value

        #expect(settlement == .held)
        #expect(heldWhenWAVWent?.text == "Recovered words.")
        #expect(bridge.heldDictation?.text == "Recovered words.")
        // Reported earlier: never typed by itself, only offered.
        #expect(bridge.heldDictation?.document == nil)
        #expect(!FileManager.default.fileExists(atPath: wav.path))
        #expect(bridge.pendingRecordings.isEmpty)
        #expect(KeyboardPendingRecordingStore.savedRecording(bridge: bridge, directory: audio) == nil)
    }

    @Test("A hold that can't be confirmed on disk keeps the WAV and its record")
    func holdFailureKeepsAudio() async throws {
        let (record, wav) = try makeRecording(in: directory, bridge: bridge)
        let audio = wav.deletingLastPathComponent()
        var discarded: [URL] = []

        let started = KeyboardPendingRecordingStore.retry(
            bridge: bridge,
            directory: audio,
            transcribe: { _, _ in
                // The App Group refuses the held dictation's file (a folder sits in its place).
                let blocker = bridge.directory.appendingPathComponent("held-dictation.json", isDirectory: true)
                try? FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
                try? Data([1]).write(to: blocker.appendingPathComponent("x"))
                return .init(text: "Words that must not be lost.", style: .clean, keep: false)
            },
            discard: { discarded.append($0) }
        )
        let task = try #require(started)
        let settlement = await task.value

        #expect(settlement == .holdFailed)
        #expect(discarded.isEmpty)
        #expect(FileManager.default.fileExists(atPath: wav.path))
        #expect(bridge.heldDictation == nil)
        #expect(bridge.pendingRecordings.map(\.id) == [record.id])
        #expect(bridge.pendingRecordings.first?.attempts == record.attempts + 1)
        // Offered for another try in the strip.
        #expect(KeyboardPendingRecordingStore.savedRecording(bridge: bridge, directory: audio)?.isRetrying == false)
        KeyboardCaptureFiles.discard(wav)
    }

    @Test("A dictation settles by its text: typed or held reclaim the WAV, none keeps it for a retry")
    func settleDeliveries() throws {
        let (typedRecord, typedWAV) = try makeRecording(in: directory, bridge: bridge)
        let audio = typedWAV.deletingLastPathComponent()
        KeyboardPendingRecordingStore.begin(typedRecord, bridge: bridge, directory: audio)
        #expect(KeyboardPendingRecordingStore.savedRecording(bridge: bridge, directory: audio) == nil)
        #expect(KeyboardPendingRecordingStore.settle(typedRecord, delivery: .typed, bridge: bridge, directory: audio) == .typed)
        #expect(!FileManager.default.fileExists(atPath: typedWAV.path))
        #expect(bridge.pendingRecordings.isEmpty)

        let (keptRecord, keptWAV) = try makeRecording(in: directory, bridge: bridge)
        KeyboardPendingRecordingStore.begin(keptRecord, bridge: bridge, directory: audio)
        #expect(KeyboardPendingRecordingStore.settle(keptRecord, delivery: .none(keep: true), bridge: bridge, directory: audio) == .kept)
        #expect(FileManager.default.fileExists(atPath: keptWAV.path))
        #expect(KeyboardPendingRecordingStore.savedRecording(bridge: bridge, directory: audio)?.id == keptRecord.id)

        // The strip's ✕ deletes it unheard.
        KeyboardPendingRecordingStore.discardSaved(id: keptRecord.id, bridge: bridge, directory: audio)
        #expect(!FileManager.default.fileExists(atPath: keptWAV.path))
        #expect(bridge.pendingRecordings.isEmpty)
    }

    @Test("A new dictation is saved beside an earlier one still waiting, and its end leaves that one alone")
    func beginKeepsEarlier() throws {
        let (older, olderWAV) = try makeRecording(in: directory, bridge: bridge)
        let audio = olderWAV.deletingLastPathComponent()
        let newerWAV = KeyboardCaptureFiles.makeURL(in: audio)
        try Data(repeating: 2, count: 512).write(to: newerWAV)
        let newer = KeyboardPendingRecording(fileName: newerWAV.lastPathComponent, document: nil, style: .clean, seconds: 2)

        KeyboardPendingRecordingStore.begin(newer, bridge: bridge, directory: audio)
        #expect(FileManager.default.fileExists(atPath: olderWAV.path))
        #expect(bridge.pendingRecordings.map(\.id) == [older.id, newer.id])
        // The earlier one waits while the new one is transcribed.
        #expect(KeyboardPendingRecordingStore.savedRecording(bridge: bridge, directory: audio)?.id == older.id)
        #expect(!KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: audio))

        #expect(KeyboardPendingRecordingStore.settle(newer, delivery: .typed, bridge: bridge, directory: audio) == .typed)
        #expect(!FileManager.default.fileExists(atPath: newerWAV.path))
        #expect(FileManager.default.fileExists(atPath: olderWAV.path))
        #expect(bridge.pendingRecordings == [older])
        #expect(KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: audio))

        // The strip's ✕ removes the one it shows, never another.
        let (other, otherWAV) = try makeRecording(in: directory, bridge: bridge)
        KeyboardPendingRecordingStore.discardSaved(id: older.id, bridge: bridge, directory: audio)
        #expect(!FileManager.default.fileExists(atPath: olderWAV.path))
        #expect(FileManager.default.fileExists(atPath: otherWAV.path))
        #expect(bridge.pendingRecordings == [other])
    }

    @Test("Saved recordings are transcribed oldest first; the next waits until the held text is taken, so none is lost")
    func retriesInOrder() async throws {
        let now = Date().timeIntervalSince1970
        let (second, secondWAV) = try makeRecording(in: directory, bridge: bridge, recordedAt: now - 60)
        let (first, _) = try makeRecording(in: directory, bridge: bridge, recordedAt: now - 120)
        let audio = secondWAV.deletingLastPathComponent()
        let delivery = KeyboardDictationDelivery()
        let context = KeyboardDictationDelivery.Context(isShown: true, currentDocument: UUID())
        var pasted: [String] = []

        #expect(try await retryNext(bridge: bridge, audio: audio, text: "First.") == (first.retried, .held))
        // Its text waits to be pasted: the second isn't transcribed over it, and keeps its audio.
        #expect(!KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: audio))
        #expect(KeyboardPendingRecordingStore.retry(bridge: bridge, directory: audio, transcribe: { _, _ in nil }) == nil)
        #expect(FileManager.default.fileExists(atPath: secondWAV.path))
        #expect(bridge.heldDictation?.text == "First.")

        delivery.poll(bridge: bridge, context: context) { _, _ in }
        #expect(delivery.paste(bridge: bridge) { text, _ in pasted.append(text) })
        #expect(KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: audio))
        #expect(try await retryNext(bridge: bridge, audio: audio, text: "Second.") == (second.retried, .held))
        delivery.poll(bridge: bridge, context: context) { _, _ in }
        #expect(delivery.paste(bridge: bridge) { text, _ in pasted.append(text) })
        #expect(pasted == ["First.", "Second."])
        #expect(bridge.pendingRecordings.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: secondWAV.path))
    }

    @Test("A recording iOS ended the keyboard during is as long as its WAV, not as its record said when it began")
    func retryReadsTheLength() async throws {
        let (saved, wav) = try makeRecording(in: directory, bridge: bridge)
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 40_000))
        buffer.frameLength = 40_000
        try AVAudioFile(forWriting: wav, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true).write(from: buffer)
        var begun = saved
        begun.seconds = 0
        bridge.savePendingRecording(begun)
        let (tried, settlement) = try await retryNext(bridge: bridge, audio: wav.deletingLastPathComponent(), text: "Heard.")
        #expect(settlement == .held)
        #expect(tried.seconds == 2.5)
    }

    @Test("A retried recording moves to training only when its saved record allows it (DEC-125)", arguments: [true, false, nil])
    func retriedForTraining(keeps: Bool?) async throws {
        let store = TrainingStore(root: directory.appendingPathComponent("Training", isDirectory: true))
        store.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone", enrolled: true), { _ in })
        var (saved, wav) = try makeRecording(in: directory, bridge: bridge)
        saved.keepsForTraining = keeps
        bridge.savePendingRecording(saved)

        var tried: KeyboardPendingRecording?
        // As the keyboard's own `discard` does.
        let retry = KeyboardPendingRecordingStore.retry(bridge: bridge, directory: wav.deletingLastPathComponent(), transcribe: { _, record in
            tried = record
            return .init(text: "Said earlier.", style: .clean, keep: false)
        }, discard: { url in
            guard let tried, tried.keepsForTraining == true, bridge.heldDictation?.text == "Said earlier." else {
                return KeyboardCaptureFiles.discard(url)
            }
            var record = TrainingDictationRecord(id: tried.id, capturedAt: tried.recordedAt, source: .iosKeyboard, rawText: "said earlier")
            KeyboardTrainingDelivery.retried.write(to: &record)
            #expect(store.appendDictation(record, audio: url)?.audioFile != nil)
        })
        #expect(await (try #require(retry)).value == .held)
        #expect(tried?.keepsForTraining == keeps)
        #expect(!FileManager.default.fileExists(atPath: wav.path))
        #expect(store.summary(now: Date()).audioFiles == (keeps == true ? 1 : 0))
        #expect(bridge.heldDictation?.text == "Said earlier." && bridge.pendingRecordings.isEmpty)
    }

    @Test("A recording this keyboard couldn't transcribe waits for Retry or the next keyboard; the others go on")
    func failedRetryIsSetAside() async throws {
        let now = Date().timeIntervalSince1970
        let (first, firstWAV) = try makeRecording(in: directory, bridge: bridge, recordedAt: now - 120)
        let (second, _) = try makeRecording(in: directory, bridge: bridge, recordedAt: now - 60)
        let audio = firstWAV.deletingLastPathComponent()

        #expect(try await retryNext(bridge: bridge, audio: audio, text: nil) == (first.retried, .kept))
        #expect(try await retryNext(bridge: bridge, audio: audio, text: "Second.") == (second.retried, .held))
        bridge.clearHeldDictation(id: try #require(bridge.heldDictation).id)
        // Not tried again by itself, which would soon use up its attempts and delete it.
        #expect(!KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: audio))
        #expect(FileManager.default.fileExists(atPath: firstWAV.path))
        #expect(KeyboardPendingRecordingStore.savedRecording(bridge: bridge, directory: audio)?.id == first.id)
        #expect(KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: audio, again: true))
        KeyboardPendingRecordingStore.keyboardAppeared()
        #expect(KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: audio))
        #expect(try await retryNext(bridge: bridge, audio: audio, again: true, text: "First.").1 == .held)
        #expect(bridge.pendingRecordings.isEmpty)
    }

    @Test("A dictation finished while another's text waits to be pasted keeps its audio instead of replacing that text")
    func holdKeepsWaitingText() throws {
        let waiting = KeyboardHeldDictation(text: "Still waiting.", document: nil, style: .clean)
        #expect(KeyboardPendingRecordingStore.persistHeld(waiting, bridge: bridge))
        // Even on its last attempt: its words were heard, so it isn't deleted for its attempts.
        let (record, wav) = try makeRecording(in: directory, bridge: bridge, attempts: KeyboardPendingRecording.maxAttempts)
        let audio = wav.deletingLastPathComponent()
        KeyboardPendingRecordingStore.begin(record, bridge: bridge, directory: audio)
        let held = KeyboardHeldDictation(text: "Finished meanwhile.", document: nil, style: .clean)
        #expect(KeyboardPendingRecordingStore.settle(record, delivery: .hold(held), bridge: bridge, directory: audio) == .holdFailed)
        #expect(bridge.heldDictation?.text == "Still waiting.")
        #expect(KeyboardPendingRecordingStore.protectFromSweep(bridge: bridge, directory: audio))
        #expect(FileManager.default.fileExists(atPath: wav.path))

        bridge.clearHeldDictation(id: waiting.id)
        KeyboardPendingRecordingStore.keyboardAppeared()
        #expect(KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: audio))
        KeyboardPendingRecordingStore.discardSaved(id: record.id, bridge: bridge, directory: audio)
    }

    @Test("A keyboard's sweep keeps every saved recording and drops only expired, over-tried or missing ones")
    func sweepKeepsEverySaved() throws {
        let now = Date().timeIntervalSince1970
        let (_, expiredWAV) = try makeRecording(in: directory, bridge: bridge, recordedAt: now - KeyboardPendingRecording.keptFor - 60)
        let (_, overTriedWAV) = try makeRecording(in: directory, bridge: bridge, recordedAt: now - 300, attempts: KeyboardPendingRecording.maxAttempts)
        let (_, missingWAV) = try makeRecording(in: directory, bridge: bridge, recordedAt: now - 200)
        try FileManager.default.removeItem(at: missingWAV)
        let (first, firstWAV) = try makeRecording(in: directory, bridge: bridge, recordedAt: now - 100)
        let (second, secondWAV) = try makeRecording(in: directory, bridge: bridge, recordedAt: now - 50)
        let audio = firstWAV.deletingLastPathComponent()

        #expect(KeyboardPendingRecordingStore.protectFromSweep(bridge: bridge, directory: audio))
        KeyboardCaptureFiles.sweepStale(in: audio)
        #expect(bridge.pendingRecordings == [first, second])
        #expect(FileManager.default.fileExists(atPath: firstWAV.path) && FileManager.default.fileExists(atPath: secondWAV.path))
        #expect(!FileManager.default.fileExists(atPath: expiredWAV.path) && !FileManager.default.fileExists(atPath: overTriedWAV.path))
        KeyboardCaptureFiles.discard(firstWAV)
        KeyboardCaptureFiles.discard(secondWAV)
    }

    /// A dictation as the warm session records it: the input's own rate and channels, 16-bit. Not
    /// `finished`, it's as iOS ending Afterword mid-recording leaves it: its record has no length,
    /// and its WAV was never closed.
    private func makeWarmRecording(
        in temporary: URL, id: String = "job-1", recordedAt: TimeInterval = Date().timeIntervalSince1970,
        frames: Int = 48_000, loudness: Double = 0.4, finished: Bool = true
    ) throws -> (KeyboardPendingRecording, URL) {
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let url = temporary.appendingPathComponent("afterword-dictation-\(UUID().uuidString).wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<2 {
            for frame in 0..<frames { buffer.floatChannelData?[channel][frame] = Float(sin(Double(frame) / 20) * loudness) }
        }
        try file.write(from: buffer)
        let unclosed = try Data(contentsOf: url)
        file.close()
        if !finished { try unclosed.write(to: url) }
        let record = KeyboardPendingRecording(
            id: id, fileName: url.lastPathComponent, place: .appGroup, document: UUID(), style: .verbatim,
            blocksCleanup: true, seconds: finished ? Double(frames) / 48_000 : 0, recordedAt: recordedAt, attempts: 0, reported: true
        )
        return (record, url)
    }

    @Test("A dictation the warm session couldn't transcribe is the keyboard's to retry, whole and with its field's rules")
    func warmHandOver() async throws {
        let (record, warmWAV) = try makeWarmRecording(in: directory.appendingPathComponent("app-tmp", isDirectory: true))
        let keyboardTemporary = directory.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: keyboardTemporary, withIntermediateDirectories: true)
        let audio = try Data(contentsOf: warmWAV)

        #expect(KeyboardPendingRecordingStore.handOver(warmWAV, as: record, bridge: bridge))
        let shared = bridge.pendingAudioDirectory.appendingPathComponent(record.fileName)
        #expect(!FileManager.default.fileExists(atPath: warmWAV.path))
        #expect(try bridge.pendingAudioDirectory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        // A keyboard that loads now keeps it; one already up finds it without appearing again.
        #expect(KeyboardPendingRecordingStore.protectFromSweep(bridge: bridge, directory: keyboardTemporary))
        KeyboardCaptureFiles.sweepStale(in: keyboardTemporary)
        #expect(KeyboardPendingRecordingStore.savedRecording(bridge: bridge, directory: keyboardTemporary)?.id == "job-1")
        #expect(KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: keyboardTemporary))

        let started = KeyboardPendingRecordingStore.retry(bridge: bridge, directory: keyboardTemporary, transcribe: { url, retried in
            // The repair leaves a finished 48 kHz stereo WAV alone, and it reads back whole.
            #expect((try? Data(contentsOf: url)) == audio)
            #expect((try? AVAudioFile(forReading: url).length) == 48_000)
            #expect(retried.blocksCleanup && retried.style == .verbatim)
            return .init(text: "Said to Afterword.", style: retried.style, keep: false)
        })
        #expect(await (try #require(started)).value == .held)
        // Said to have failed, so it's offered and never typed by itself.
        #expect(bridge.heldDictation?.text == "Said to Afterword.")
        #expect(bridge.heldDictation?.document == nil && bridge.heldDictation?.style == .verbatim)
        #expect(!FileManager.default.fileExists(atPath: shared.path))
        #expect(bridge.pendingRecordings.isEmpty)
    }

    @Test("A handed-over recording goes with the strip's ✕, or once it's expired")
    func warmHandOverIsReclaimed() throws {
        let temporary = directory.appendingPathComponent("app-tmp", isDirectory: true)
        let expired = Date().timeIntervalSince1970 - KeyboardPendingRecording.keptFor - 60
        let sweeps: [(String, TimeInterval, () -> Void)] = [
            ("dismissed", Date().timeIntervalSince1970, { KeyboardPendingRecordingStore.discardSaved(id: "job-1", bridge: bridge) }),
            ("keyboard loads", expired, { _ = KeyboardPendingRecordingStore.protectFromSweep(bridge: bridge) }),
            ("Afterword launches", expired, { _ = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: true, directory: temporary) }),
        ]
        for (name, recordedAt, sweep) in sweeps {
            let (record, wav) = try makeWarmRecording(in: temporary, recordedAt: recordedAt)
            #expect(KeyboardPendingRecordingStore.handOver(wav, as: record, bridge: bridge))
            let shared = bridge.pendingAudioDirectory.appendingPathComponent(record.fileName)
            #expect(FileManager.default.fileExists(atPath: shared.path))
            sweep()
            #expect(!FileManager.default.fileExists(atPath: shared.path), "\(name)")
            #expect(bridge.pendingRecordings.isEmpty, "\(name)")
        }
    }

    @Test("What an older build left in the temporary folder: the pending dictation is the keyboard's, the rest goes")
    func olderBuildLeftovers() throws {
        let app = directory.appendingPathComponent("app", isDirectory: true)
        let temporary = directory.appendingPathComponent("app-tmp", isDirectory: true)
        let (record, _) = try makeWarmRecording(in: temporary)
        _ = try makeWarmRecording(in: temporary, id: "never-saved")
        try Data([1]).write(to: temporary.appendingPathComponent("import.wav"))
        bridge.savePendingRecording(record)

        // A keyboard meanwhile neither offers it nor takes it for gone.
        #expect(KeyboardPendingRecordingStore.protectFromSweep(bridge: bridge, directory: directory))
        #expect(bridge.pendingRecordings == [record])
        #expect(KeyboardPendingRecordingStore.savedRecording(bridge: bridge, directory: directory) == nil)
        #expect(!KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: directory))

        let recovery = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: true, directory: app, temporary: temporary)
        #expect(recovery.kept.isEmpty)
        #expect(KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: directory))
        #expect(try FileManager.default.contentsOfDirectory(atPath: temporary.path) == ["import.wav"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: app.path).isEmpty)
        #expect(try app.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test("A dictation the App Group won't take is Afterword's to try again at once, and the keyboard's once Afterword comes forward: never both")
    func failedHandOver() async throws {
        let app = directory.appendingPathComponent("app", isDirectory: true)
        let recovery = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: true, directory: app)
        let (record, wav) = try makeWarmRecording(in: app)
        // The App Group refuses the audio (a file sits in the folder's place).
        try FileManager.default.createDirectory(at: bridge.directory, withIntermediateDirectories: true)
        try Data([1]).write(to: bridge.pendingAudioDirectory)
        recovery.begin(record)
        let ending = recovery.keep(record, problem: "Busy")
        recovery.finish(record, as: ending)
        #expect(ending == .keptHere)
        // As it ends, and as Afterword comes forward with the fault still there.
        for _ in 0..<2 {
            #expect(recovery.kept.map(\.record) == [record])
            #expect(recovery.kept.first?.isSaved == true && recovery.kept.first?.problem == "Busy")
            #expect(FileManager.default.fileExists(atPath: wav.path) && FileManager.default.fileExists(atPath: wav.path + ".json"))
            #expect(bridge.pendingRecordings.isEmpty)
            recovery.resume()
        }

        try FileManager.default.removeItem(at: bridge.pendingAudioDirectory)
        // Not while it's being tried here.
        await recovery.retry(record.id) { _, _ in
            recovery.resume()
            #expect(recovery.kept.count == 1 && bridge.pendingRecordings.isEmpty)
            return .failure("Still busy")
        }
        recovery.resume()
        #expect(recovery.kept.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: app.path).isEmpty)
        #expect(bridge.pendingRecordings == [record])
        #expect(KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: directory))
    }

    @Test("A private dictation finished after the Private section closed is kept without its text, and shown only while it's open")
    func privateWarmDictation() throws {
        let app = directory.appendingPathComponent("app", isDirectory: true)
        let recovery = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: false, directory: app)
        let (_, wav) = try makeWarmRecording(in: app)
        let record = KeyboardPendingRecording(
            fileName: wav.lastPathComponent, place: .appGroup, document: nil, style: .clean, isPrivate: true, seconds: 2
        )
        recovery.begin(record)
        let ending = recovery.deliver("Private words.", of: record) { false }
        recovery.finish(record, as: ending)
        #expect(ending == .keptHere && recovery.kept.isEmpty)
        #expect(FileManager.default.fileExists(atPath: wav.path))
        bridge.setPrivateField(until: Date(timeIntervalSinceNow: 30))
        #expect(recovery.kept.map(\.record) == [record] && recovery.kept.first?.text == nil)
    }

    @Test("When the keyboard's list can't forget it either, the keyboard has nothing to try, and the next launch leaves one owner", arguments: [false, true])
    func unforgottenHandOver(movesNextTime: Bool) throws {
        let app = directory.appendingPathComponent("app", isDirectory: true)
        let recovery = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: true, directory: app)
        let (record, _) = try makeWarmRecording(in: app)
        bridge.savePendingRecording(record)
        try Data([1]).write(to: bridge.pendingAudioDirectory)
        try refuseWrites(to: bridge)
        recovery.begin(record)
        #expect(recovery.keep(record, problem: "Busy") == .keptHere)
        #expect(recovery.kept.map(\.record) == [record])
        #expect(bridge.pendingRecordings == [record])
        #expect(!KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: directory, again: true))

        try refuseWrites(to: bridge, false)
        if movesNextTime { try FileManager.default.removeItem(at: bridge.pendingAudioDirectory) }
        let next = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: true, directory: app)
        #expect(next.kept.map(\.record) == (movesNextTime ? [] : [record]))
        #expect(bridge.pendingRecordings == (movesNextTime ? [record] : []))
        #expect(KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: directory) == movesNextTime)
    }

    @Test("While the keyboard's list can't be read, no launch deletes a dictation or writes over the list; once it can, the keyboard has them all")
    func unreadableList() throws {
        let app = directory.appendingPathComponent("app", isDirectory: true)
        let temporary = directory.appendingPathComponent("app-tmp", isDirectory: true)
        let now = Date().timeIntervalSince1970
        let (older, _) = try makeWarmRecording(in: temporary, id: "older", recordedAt: now - 60)
        bridge.savePendingRecording(older)
        let list = bridge.directory.appendingPathComponent("pending-recording.json").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: list)

        let recovery = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: true, directory: app, temporary: temporary)
        #expect(FileManager.default.fileExists(atPath: app.appendingPathComponent(older.fileName).path))
        #expect(!KeyboardPendingRecordingStore.protectFromSweep(bridge: bridge, directory: directory))
        let (newer, _) = try makeWarmRecording(in: app, id: "newer", recordedAt: now)
        recovery.begin(newer)
        // Looks again while it's still transcribing.
        recovery.resume()
        #expect(recovery.kept.isEmpty)
        #expect(recovery.keep(newer, problem: "Busy") == .keptHere)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: list)
        #expect(bridge.pendingRecordings == [older])
        recovery.resume()
        #expect(recovery.kept.isEmpty)
        #expect(bridge.pendingRecordings == [older, newer])
        #expect(try FileManager.default.contentsOfDirectory(atPath: bridge.pendingAudioDirectory.path).count == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: app.path).isEmpty)
    }

    @Test("Text the App Group refuses is shown in Afterword with its audio kept and nothing staged for training; a relaunch has one retry owner")
    func refusedPublish() throws {
        let app = directory.appendingPathComponent("app", isDirectory: true)
        let recovery = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: true, directory: app)
        let (record, wav) = try makeWarmRecording(in: app)
        let blocker = bridge.directory.appendingPathComponent("result.json/x", isDirectory: true)
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        let training = TrainingStore(root: directory.appendingPathComponent("Training", isDirectory: true))
        training.updateDevice(creating: TrainingDeviceInfo(platform: "ios", name: "iPhone", enrolled: true), { _ in })
        #expect(training.device()?.isCapturing == true)

        // What `PhoneDictationSessionService.finish` does.
        recovery.begin(record)
        let ending = recovery.deliver("Said to Afterword.", of: record) {
            var published = false
            let clip = TrainingDictationRecord(capturedAt: record.recordedAt, source: .iosWarmSession, rawText: "said to afterword")
            training.stageWarmDictation(clip, audio: wav, jobID: record.id) {
                published = bridge.publishResult(KeyboardResult(jobID: record.id, text: "Said to Afterword.", style: .verbatim))
                return published
            }
            return published
        }
        recovery.finish(record, as: ending)
        #expect(ending == .keptHere)
        // Afterword comes forward: the keyboard isn't offered what's shown here to copy.
        recovery.resume()
        #expect(recovery.kept.map(\.text) == ["Said to Afterword."] && recovery.kept.first?.isSaved == true)
        #expect(FileManager.default.fileExists(atPath: wav.path) && FileManager.default.fileExists(atPath: wav.path + ".json"))
        #expect(bridge.pendingRecordings.isEmpty)
        #expect(training.keepStagedWarm(jobID: record.id) { _ in } == nil)

        let next = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: true, directory: app)
        #expect(next.kept.isEmpty)
        #expect(bridge.pendingRecordings == [record])
        #expect(KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: directory))
    }

    @Test("A dictation iOS ended Afterword in the middle of is the keyboard's at the next launch, whole; a silent or too short one goes", arguments: [
        (frames: 48_000, loudness: 0.4, isKept: true), (frames: 48_000, loudness: 0, isKept: false), (frames: 9_600, loudness: 0.4, isKept: false),
    ])
    func endedMidRecording(_ dictation: (frames: Int, loudness: Double, isKept: Bool)) throws {
        let app = directory.appendingPathComponent("app", isDirectory: true)
        let recovery = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: true, directory: app)
        let (record, wav) = try makeWarmRecording(in: app, frames: dictation.frames, loudness: dictation.loudness, finished: false)
        #expect((try? AVAudioFile(forReading: wav).length) != AVAudioFramePosition(dictation.frames))
        recovery.begin(record)

        let next = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: true, directory: app)
        #expect(next.kept.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: app.path).isEmpty)
        #expect(bridge.pendingRecordings.map(\.seconds) == (dictation.isKept ? [1] : []))
        guard dictation.isKept else { return }
        #expect(try AVAudioFile(forReading: bridge.pendingAudioDirectory.appendingPathComponent(record.fileName)).length == 48_000)
    }

    // MARK: Records that can't be saved

    /// Where a WAV is once it's set apart.
    private func apart(_ wav: URL) -> URL { KeyboardCaptureFiles.setApartURL(wav) }

    @Test("A phrase the keyboard said it couldn't transcribe is kept when that can't be saved, and never types itself in", arguments: [5.0, 120])
    func unsavedReport(secondsAgo: TimeInterval) async throws {
        let audio = directory.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let wav = KeyboardCaptureFiles.makeURL(in: audio)
        try Data(repeating: 1, count: 4096).write(to: wav)
        let record = KeyboardPendingRecording(
            fileName: wav.lastPathComponent, document: UUID(), style: .clean, seconds: 4,
            recordedAt: Date().timeIntervalSince1970 - secondsAgo
        )
        KeyboardPendingRecordingStore.begin(record, bridge: bridge, directory: audio)
        try refuseWrites(to: bridge)
        let isKept = KeyboardPendingRecordingStore.end(record, bridge: bridge, keep: true, directory: audio)
        try refuseWrites(to: bridge, false)
        // The record still says it may type itself in for a minute. Until then the WAV is set apart: it waits for Retry.
        let isApart = secondsAgo <= KeyboardPendingRecording.insertsWithin
        #expect(isKept)
        #expect(FileManager.default.fileExists(atPath: isApart ? apart(wav).path : wav.path))
        #expect(bridge.pendingRecordings.map { $0.insertDocument() != nil } == [isApart])

        // This keyboard's next retry, or a new one's: neither starts by itself, nor types.
        KeyboardPendingRecordingStore.keyboardAppeared()
        #expect(KeyboardPendingRecordingStore.savedRecording(bridge: bridge, directory: audio)?.id == record.id)
        #expect(KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: audio) != isApart)
        #expect(try await retryNext(bridge: bridge, audio: audio, again: isApart, text: "Said again since.").1 == .held)
        #expect(bridge.heldDictation?.text == "Said again since." && bridge.heldDictation?.document == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: audio.path).isEmpty && bridge.pendingRecordings.isEmpty)
    }

    @Test("A last try whose text can't be held, nor its attempt given back, is kept from the next sweep for Retry")
    func unsavedAttempt() async throws {
        let (_, wav) = try makeRecording(in: directory, bridge: bridge, attempts: KeyboardPendingRecording.maxAttempts - 1)
        let audio = wav.deletingLastPathComponent()
        let started = KeyboardPendingRecordingStore.retry(bridge: bridge, directory: audio, transcribe: { _, _ in
            try? refuseWrites(to: bridge)
            return .init(text: "Words.", style: .clean, keep: false)
        })
        #expect(await (try #require(started)).value == .holdFailed)
        try refuseWrites(to: bridge, false)
        #expect(bridge.pendingRecordings.map(\.attempts) == [KeyboardPendingRecording.maxAttempts])
        #expect(KeyboardPendingRecordingStore.protectFromSweep(bridge: bridge, directory: audio))
        KeyboardCaptureFiles.sweepStale(in: audio)
        #expect(FileManager.default.fileExists(atPath: apart(wav).path))
        #expect(!KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: audio))
        #expect(try await retryNext(bridge: bridge, audio: audio, again: true, text: "Words.").1 == .held)
        #expect(!FileManager.default.fileExists(atPath: apart(wav).path) && bridge.pendingRecordings.isEmpty)
    }

    @Test("A set-apart WAV no record names is found by the next keyboard, for a day")
    func setApartWithoutARecord() async throws {
        let audio = directory.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let wavs = [KeyboardCaptureFiles.makeURL(in: audio), KeyboardCaptureFiles.makeURL(in: audio)]
        for wav in wavs { try Data(repeating: 1, count: 4096).write(to: apart(wav)) }
        let expired = Date(timeIntervalSinceNow: -KeyboardPendingRecording.keptFor - 60)
        try FileManager.default.setAttributes([.creationDate: expired], ofItemAtPath: apart(wavs[1]).path)

        #expect(KeyboardPendingRecordingStore.protectFromSweep(bridge: bridge, directory: audio))
        KeyboardCaptureFiles.sweepStale(in: audio)
        #expect(try FileManager.default.contentsOfDirectory(atPath: audio.path) == [apart(wavs[0]).lastPathComponent])
        #expect(!KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: audio))
        #expect(try await retryNext(bridge: bridge, audio: audio, again: true, text: "Words.").1 == .held)
        #expect(bridge.heldDictation?.document == nil && bridge.pendingRecordings.isEmpty)
    }

    /// The App Group can be read, but takes no writes (as with a full disk).
    private func refuseWrites(to bridge: KeyboardBridge, _ refused: Bool = true) throws {
        try FileManager.default.setAttributes([.posixPermissions: refused ? 0o500 : 0o700], ofItemAtPath: bridge.directory.path)
    }

    /// The App Group refuses every record from now on: a folder sits in its lock file's place.
    private func refuseRecords(_ bridge: KeyboardBridge) throws {
        let lock = bridge.directory.appendingPathComponent(".bridge.lock", isDirectory: true)
        try? FileManager.default.removeItem(at: lock)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true)
    }

    @Test("A dictation is kept with the record it had, or set apart when it never had one", arguments: [false, true])
    func keptWithoutARecord(heard: Bool) async throws {
        var logged: [String] = []
        KeyboardPendingRecordingStore.log = { action, _ in logged.append(action) }
        defer { KeyboardPendingRecordingStore.log = { _, _ in } }
        // Its text can't be held, or there was none.
        let delivery: KeyboardPendingRecordingStore.Delivery = heard
            ? .hold(KeyboardHeldDictation(text: "Words.", document: nil, style: .clean)) : .none(keep: true)

        let (saved, savedWAV) = try makeRecording(in: directory, bridge: bridge)
        let audio = savedWAV.deletingLastPathComponent()
        try refuseRecords(bridge)
        KeyboardPendingRecordingStore.begin(saved, bridge: bridge, directory: audio)
        #expect(KeyboardPendingRecordingStore.settle(saved, delivery: delivery, bridge: bridge, directory: audio) == (heard ? .holdFailed : .kept))
        #expect(FileManager.default.fileExists(atPath: savedWAV.path))
        #expect(logged == [heard ? "hold-failed" : "kept"])

        logged = []
        let wav = KeyboardCaptureFiles.makeURL(in: audio)
        try Data(repeating: 2, count: 512).write(to: wav)
        let unsaved = KeyboardPendingRecording(fileName: wav.lastPathComponent, document: nil, style: .clean, seconds: 2)
        KeyboardPendingRecordingStore.begin(unsaved, bridge: bridge, directory: audio)
        #expect(logged == ["unsaved"])
        #expect(KeyboardPendingRecordingStore.settle(unsaved, delivery: delivery, bridge: bridge, directory: audio) == (heard ? .holdFailed : .kept))
        #expect(FileManager.default.fileExists(atPath: apart(wav).path) && KeyboardCaptureFiles.isProtected(apart(wav)))
        #expect(bridge.pendingRecordings.map(\.id) == [saved.id])

        // Its turn comes, still without a record: what was said about it is remembered, and ✕ deletes it.
        KeyboardPendingRecordingStore.discardSaved(id: saved.id, bridge: bridge, directory: audio)
        #expect(!FileManager.default.fileExists(atPath: savedWAV.path))
        #expect(try await retryNext(bridge: bridge, audio: audio, again: true, text: nil).0 == unsaved.retried(reported: true))
        #expect(FileManager.default.fileExists(atPath: apart(wav).path))
        KeyboardPendingRecordingStore.discardSaved(id: unsaved.id, bridge: bridge, directory: audio)
        #expect(!FileManager.default.fileExists(atPath: apart(wav).path))
    }

    @Test("A failed tray-exclusion write sets the WAV apart instead of trusting a stale keepsForTraining checkpoint")
    func failedTrainingExclusionSetsAsideWAV() async throws {
        let audio = directory.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let wav = KeyboardCaptureFiles.makeURL(in: audio)
        try Data(repeating: 1, count: 4096).write(to: wav)
        var record = KeyboardPendingRecording(
            fileName: wav.lastPathComponent, document: nil, style: .clean, seconds: 4,
            recordedAt: Date().timeIntervalSince1970 - 120
        )
        record.keepsForTraining = true
        KeyboardPendingRecordingStore.begin(record, bridge: bridge, directory: audio)
        record.keepsForTraining = false
        try refuseWrites(to: bridge)
        let kept = KeyboardPendingRecordingStore.end(record, bridge: bridge, keep: true, directory: audio)
        try refuseWrites(to: bridge, false)
        #expect(kept)
        #expect(!FileManager.default.fileExists(atPath: wav.path))
        #expect(FileManager.default.fileExists(atPath: apart(wav).path))
    }

    // MARK: The warm session's failed dictations

    enum WarmFault: Sendable { case appGroup, recordHere, move, save }
    enum WarmLeftover: Sendable { case audioHere, recordHere, audioInGroup, recordInGroup }

    struct WarmCase: Sendable, CustomTestStringConvertible {
        let testDescription: String
        var faults: [WarmFault] = []
        var keyboardCanRetry = true
        /// nil when it couldn't be transcribed.
        var ended: WarmDictationRecovery.Ending?
        let ending: WarmDictationRecovery.Ending
        let left: Set<WarmLeftover>
        let nextLaunch: Set<WarmLeftover>
    }

    @Test("A warm-session dictation's audio goes only once it's delivered or cancelled; the next launch finds the others", arguments: [
        WarmCase(testDescription: "delivered", ended: .delivered, ending: .delivered, left: [], nextLaunch: []),
        WarmCase(testDescription: "cancelled", ended: .cancelled, ending: .cancelled, left: [], nextLaunch: []),
        WarmCase(testDescription: "failed", ending: .handedOver,
                 left: [.audioInGroup, .recordInGroup], nextLaunch: [.audioInGroup, .recordInGroup]),
        WarmCase(testDescription: "move fails", faults: [.move], ending: .keptHere,
                 left: [.audioHere, .recordHere], nextLaunch: [.audioInGroup, .recordInGroup]),
        WarmCase(testDescription: "move fails, and only the keyboard's list can name it", faults: [.move, .recordHere], ending: .keptHere,
                 left: [.audioHere, .recordInGroup], nextLaunch: [.audioInGroup, .recordInGroup]),
        // These records are still refused at the next launch.
        WarmCase(testDescription: "save fails", faults: [.save], ending: .keptHere,
                 left: [.audioHere, .recordHere], nextLaunch: [.audioHere, .recordHere]),
        WarmCase(testDescription: "move and save fail", faults: [.move, .save], ending: .keptHere,
                 left: [.audioHere, .recordHere], nextLaunch: [.audioHere, .recordHere]),
        WarmCase(testDescription: "App Group unwritable", faults: [.appGroup], ending: .keptHere,
                 left: [.audioHere, .recordHere], nextLaunch: [.audioInGroup, .recordInGroup]),
        WarmCase(testDescription: "keyboard can't retry", keyboardCanRetry: false, ending: .keptHere,
                 left: [.audioHere, .recordHere], nextLaunch: [.audioHere, .recordHere]),
        WarmCase(testDescription: "nothing can be saved", faults: [.appGroup, .recordHere], ending: .notSaved,
                 left: [.audioHere], nextLaunch: []),
    ])
    func warmEndings(_ warm: WarmCase) throws {
        let files = FileManager.default
        let temporary = directory.appendingPathComponent("app-tmp", isDirectory: true)
        let recovery = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: warm.keyboardCanRetry, directory: temporary)
        let (record, wav) = try makeWarmRecording(in: temporary)
        let recordHere = URL(fileURLWithPath: wav.path + ".json")
        func leftovers() -> Set<WarmLeftover> {
            var found: Set<WarmLeftover> = []
            if files.fileExists(atPath: wav.path) { found.insert(.audioHere) }
            if (try? Data(contentsOf: recordHere)) != nil { found.insert(.recordHere) }
            if files.fileExists(atPath: bridge.pendingAudioDirectory.appendingPathComponent(record.fileName).path) { found.insert(.audioInGroup) }
            if bridge.pendingRecordings.contains(where: { $0.id == record.id }) { found.insert(.recordInGroup) }
            return found
        }
        if warm.faults.contains(.appGroup) { try Data([1]).write(to: bridge.directory) }
        if warm.faults.contains(.recordHere) { try files.createDirectory(at: recordHere, withIntermediateDirectories: true) }

        // What `PhoneDictationSessionService.finish` does.
        recovery.begin(record)
        if warm.faults.contains(.move) {
            try files.createDirectory(at: bridge.directory, withIntermediateDirectories: true)
            try Data([1]).write(to: bridge.pendingAudioDirectory)
        }
        if warm.faults.contains(.save) { try refuseRecords(bridge) }
        let ending = warm.ended ?? recovery.keep(record, problem: "Couldn't transcribe")
        recovery.finish(record, as: ending)

        #expect(ending == warm.ending)
        #expect(leftovers() == warm.left)
        #expect(recovery.kept.map(\.isSaved) == (ending == .keptHere ? [true] : ending == .notSaved ? [false] : []))

        for blocker in [bridge.directory, bridge.pendingAudioDirectory] where (try? Data(contentsOf: blocker)) != nil {
            try files.removeItem(at: blocker)
        }
        if warm.faults.contains(.recordHere) { try files.removeItem(at: recordHere) }
        let next = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: warm.keyboardCanRetry, directory: temporary)
        #expect(leftovers() == warm.nextLaunch)
        #expect(next.kept.map(\.record) == (warm.nextLaunch.contains(.recordHere) ? [record] : []))
        #expect(KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: directory) == warm.nextLaunch.contains(.audioInGroup))
    }

    @Test("Try Again in Afterword shows the text and keeps the audio until it's copied; nothing reaches a keyboard")
    func warmTryAgain() async throws {
        let temporary = directory.appendingPathComponent("app-tmp", isDirectory: true)
        let recovery = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: false, directory: temporary)
        let (record, wav) = try makeWarmRecording(in: temporary)
        // Its record can't be saved at first; the next try saves it.
        let blocker = URL(fileURLWithPath: wav.path + ".json")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        #expect(recovery.keep(record, problem: "Busy") == .notSaved)
        try FileManager.default.removeItem(at: blocker)
        await recovery.retry(record.id) { url, retried in
            #expect(url.path == wav.path && retried == record)
            return .failure("Still busy")
        }
        #expect(recovery.kept.first?.problem == "Still busy" && recovery.kept.first?.isSaved == true)

        let next = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: false, directory: temporary)
        await next.retry(record.id) { _, _ in .success("Said to Afterword.") }
        #expect(next.kept.first?.text == "Said to Afterword.")
        #expect(FileManager.default.fileExists(atPath: wav.path))
        #expect(bridge.heldDictation == nil && bridge.pendingResult() == nil && bridge.pendingRecordings.isEmpty)
        next.finish(record, as: .delivered)
        #expect(next.kept.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: temporary.path).isEmpty)
    }

    @Test("A dictation kept in Afterword goes after a day, at launch or as it comes forward", arguments: [false, true])
    func warmKeptExpires(atLaunch: Bool) throws {
        let temporary = directory.appendingPathComponent("app-tmp", isDirectory: true)
        let recovery = WarmDictationRecovery(bridge: nil, keyboardCanRetry: true, directory: temporary)
        let (record, _) = try makeWarmRecording(in: temporary, recordedAt: Date().timeIntervalSince1970 - KeyboardPendingRecording.keptFor - 60)
        #expect(recovery.keep(record, problem: "Busy") == .keptHere)
        if atLaunch {
            #expect(WarmDictationRecovery(bridge: nil, keyboardCanRetry: true, directory: temporary).kept.isEmpty)
        } else {
            recovery.resume()
            #expect(recovery.kept.isEmpty)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: temporary.path).isEmpty)
    }

    @Test("A private recording is tried again only while the Private section is open; closed again by then, its text goes nowhere and its audio stays")
    func privateRecordingWaits() async throws {
        let audio = directory.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let wav = KeyboardCaptureFiles.makeURL(isPrivate: true, in: audio)
        try Data(repeating: 1, count: 4096).write(to: wav)
        bridge.savePendingRecording(KeyboardPendingRecording(
            fileName: wav.lastPathComponent, document: UUID(), style: .clean, isPrivate: true, seconds: 4, reported: true
        ))
        #expect(KeyboardPendingRecordingStore.protectFromSweep(bridge: bridge, directory: audio))
        #expect(KeyboardPendingRecordingStore.savedRecording(bridge: bridge, directory: audio) == nil)
        #expect(!KeyboardPendingRecordingStore.canRetry(bridge: bridge, directory: audio, again: true))

        bridge.setPrivateField(until: Date(timeIntervalSinceNow: 30))
        #expect(KeyboardPendingRecordingStore.savedRecording(bridge: bridge, directory: audio) != nil)
        let started = KeyboardPendingRecordingStore.retry(bridge: bridge, directory: audio, transcribe: { [bridge] _, record in
            #expect(record.isPrivate)
            bridge.setPrivateField(until: nil)
            return .init(text: "Private words.", style: .clean, keep: false)
        })
        #expect(await (try #require(started)).value == .holdFailed)
        #expect(bridge.heldDictation == nil)
        #expect(FileManager.default.fileExists(atPath: wav.path))

        bridge.setPrivateField(until: Date(timeIntervalSinceNow: 30))
        let (_, settlement) = try await retryNext(bridge: bridge, audio: audio, again: true, text: "Private words.")
        #expect(settlement == .held && bridge.heldDictation?.isPrivate == true)
        #expect(!FileManager.default.fileExists(atPath: wav.path))
    }

    @Test("A recording checkpointed as the keyboard hid survives the next keyboard's sweep")
    func checkpointSurvivesSweep() throws {
        let audio = directory.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let wav = KeyboardCaptureFiles.makeURL(in: audio)
        let orphan = KeyboardCaptureFiles.makeURL(in: audio)
        try Data(repeating: 2, count: 512).write(to: wav)
        try Data(repeating: 3, count: 512).write(to: orphan)
        // What the checkpoint saved before iOS ended the keyboard (a new process: nothing in flight).
        bridge.savePendingRecording(KeyboardPendingRecording(fileName: wav.lastPathComponent, document: UUID(), style: .clean, seconds: 6))

        #expect(KeyboardPendingRecordingStore.protectFromSweep(bridge: bridge, directory: audio))
        KeyboardCaptureFiles.sweepStale(in: audio)
        #expect(FileManager.default.fileExists(atPath: wav.path))
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        KeyboardCaptureFiles.discard(wav)
    }

    @Test("Interrupted Edit Mode pending recordings settle as discarded on retry, sweep, and warm recovery without holding plain text")
    func editModePendingRecordNeverOverwritesSelection() async throws {
        // 1. Direct retry settles cleanly with `.none(keep: false)` (`.discarded`) and never invokes transcribe or holds text.
        let audio = directory.appendingPathComponent("audio-edit", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        let wav = KeyboardCaptureFiles.makeURL(in: audio)
        try Data(repeating: 1, count: 4096).write(to: wav)
        let editRecord = KeyboardPendingRecording(
            fileName: wav.lastPathComponent, document: UUID(), style: .clean, isEdit: true,
            seconds: 2, recordedAt: Date().timeIntervalSince1970, attempts: 1, reported: false
        )
        bridge.savePendingRecording(editRecord)

        var transcribed = false
        let started = KeyboardPendingRecordingStore.retry(bridge: bridge, directory: audio, transcribe: { _, _ in
            transcribed = true
            return .init(text: "Make this friendlier.", style: .clean, keep: false)
        })
        let settlement = await (try #require(started)).value
        #expect(settlement == .discarded)
        #expect(!transcribed)
        #expect(bridge.heldDictation == nil)
        #expect(bridge.pendingRecordings.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: wav.path))

        // 2. Sweep on next keyboard load drops an interrupted Edit Mode checkpoint immediately.
        let sweepWAV = KeyboardCaptureFiles.makeURL(in: audio)
        try Data(repeating: 2, count: 512).write(to: sweepWAV)
        bridge.savePendingRecording(KeyboardPendingRecording(
            fileName: sweepWAV.lastPathComponent, document: UUID(), style: .clean, isEdit: true, seconds: 1
        ))
        #expect(KeyboardPendingRecordingStore.protectFromSweep(bridge: bridge, directory: audio))
        #expect(bridge.pendingRecordings.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: sweepWAV.path))

        // 3. Warm session recovery discards interrupted Edit Mode recordings on keep and relaunch.
        let warmDir = directory.appendingPathComponent("warm-edit", isDirectory: true)
        let (warmBase, warmWAV) = try makeWarmRecording(in: warmDir, id: "warm-edit-1", finished: false)
        let warmEdit = KeyboardPendingRecording(
            id: warmBase.id, fileName: warmBase.fileName, place: .appGroup, document: warmBase.document,
            style: warmBase.style, blocksCleanup: false, isEdit: true, seconds: 0,
            recordedAt: warmBase.recordedAt, attempts: 0, reported: true
        )
        let recovery = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: true, directory: warmDir)
        recovery.begin(warmEdit)
        #expect(recovery.keep(warmEdit, problem: "Offline") == .cancelled)
        let relaunched = WarmDictationRecovery(bridge: bridge, keyboardCanRetry: true, directory: warmDir)
        #expect(relaunched.kept.isEmpty)
        #expect(bridge.pendingRecordings.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: warmWAV.path))
    }
}

// MARK: - P2: a WAV the keyboard never closed

@Suite("Keyboard WAV Repair")
struct KeyboardWAVRepairTests {
    private let folder = TemporaryFolder()
    private var directory: URL { folder.url }

    private func writeWAV(to url: URL, frames: Int, close: Bool) throws -> AVAudioFile? {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let chunk = 1600
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk)))
        buffer.frameLength = AVAudioFrameCount(chunk)
        let samples = try #require(buffer.int16ChannelData?[0])
        for i in 0..<chunk { samples[i] = Int16(sin(Double(i) / 8) * 8000) }
        for _ in 0..<(frames / chunk) { try file.write(from: buffer) }
        return close ? nil : file
    }

    private func dataSizeOffset(_ url: URL) throws -> Int {
        let bytes = try Data(contentsOf: url)
        let range = try #require(bytes.range(of: Data("data".utf8)))
        return range.lowerBound + 4
    }

    @Test("A header with no sizes is mended to every sample on disk; a finished WAV is left alone")
    func mendsZeroedHeader() throws {
        let url = directory.appendingPathComponent("finished.wav")
        _ = try writeWAV(to: url, frames: 16_000, close: true)
        #expect(try AVAudioFile(forReading: url).length == 16_000)
        #expect(!KeyboardWAVRepair.repairIfNeeded(url))

        for unfilled in [UInt32(0), UInt32.max] {
            let broken = directory.appendingPathComponent("broken-\(unfilled).wav")
            try FileManager.default.copyItem(at: url, to: broken)
            var bytes = try Data(contentsOf: broken)
            let offset = try dataSizeOffset(broken)
            withUnsafeBytes(of: unfilled.littleEndian) { bytes.replaceSubrange(offset..<offset + 4, with: $0) }
            withUnsafeBytes(of: unfilled.littleEndian) { bytes.replaceSubrange(4..<8, with: $0) }
            try bytes.write(to: broken)
            #expect(KeyboardWAVRepair.repairIfNeeded(broken))
            #expect(try AVAudioFile(forReading: broken).length == 16_000)
            #expect(!KeyboardWAVRepair.repairIfNeeded(broken))
        }
    }

    @Test("A WAV still being written (as a killed keyboard leaves it) reads back after repair")
    func readsUnclosedSnapshot() throws {
        let url = directory.appendingPathComponent("live.wav")
        var open = try writeWAV(to: url, frames: 32_000, close: false)
        #expect(open != nil)
        // The file as it is on disk while still open: what iOS ending the keyboard leaves.
        let snapshot = directory.appendingPathComponent("snapshot.wav")
        try FileManager.default.copyItem(at: url, to: snapshot)
        open = nil
        KeyboardWAVRepair.repairIfNeeded(snapshot)
        let frames = try AVAudioFile(forReading: snapshot).length
        #expect(frames > 0)
        #expect(frames <= 32_000)
    }
}

// MARK: - P2: capture chunks with delayed acknowledgements

/// The page's real queue script in a JavaScript context: posts record their `seq`.
@MainActor
private final class PageQueue {
    let context: JSContext

    init(maxUnacked: Int = KeyboardCaptureChunkQueue.maxUnackedChunks, maxPending: Int = KeyboardCaptureChunkQueue.maxPendingChunks) throws {
        context = try #require(JSContext())
        context.evaluateScript(KeyboardCaptureChunkQueue.script)
        context.evaluateScript("""
        var posted = [];
        var drained = 0;
        var q = makeAfterwordChunkQueue((m) => posted.push(m.seq), \(maxUnacked), \(maxPending));
        """)
        #expect(context.exception == nil)
    }

    func push(_ sequence: Int) { context.evaluateScript("q.push({ type: 'pcm', seq: \(sequence) })") }
    func ack() { context.evaluateScript("q.ack()") }
    func drain() { context.evaluateScript("q.drain(() => { drained++; })") }
    func flushAll() { context.evaluateScript("q.flushAll()") }
    func number(_ script: String) -> Int { Int(context.evaluateScript(script).toInt32()) }
    var posted: [Int] { (context.objectForKeyedSubscript("posted").toArray() ?? []).compactMap { ($0 as? NSNumber)?.intValue } }
    var drained: Int { number("drained") }
    var dropped: Int { number("q.dropped()") }
    var pending: Int { number("q.pendingCount()") }
}

@MainActor
@Suite("Capture Chunk Queue")
struct CaptureChunkQueueTests {
    @Test("48 chunks with every acknowledgement held until Done: none lost, in order, capture complete")
    func delayedAcksLoseNothing() throws {
        let page = try PageQueue()
        for sequence in 1...48 { page.push(sequence) }
        // The keyboard is busy: only the window went out; 17–48 wait in the page.
        #expect(page.posted == Array(1...16))
        #expect(page.pending == 32)

        // Done: the page drains at the keyboard's pace as acknowledgements finally arrive.
        page.drain()
        #expect(page.drained == 0)
        var acks = 0
        while page.posted.count < 48, acks < 200 {
            page.ack()
            acks += 1
        }
        #expect(page.posted == Array(1...48))
        #expect(page.drained == 1)
        #expect(page.dropped == 0)
        #expect(page.context.exception == nil)

        var ledger = KeyboardCaptureChunkLedger()
        for sequence in page.posted {
            let accepted = ledger.accept(sequence: sequence)
            #expect(accepted)
        }
        ledger.stopped(lastSequence: 48, dropped: page.dropped)
        #expect(ledger.received == 48)
        #expect(ledger.droppedChunks == 0)
        #expect(ledger.isComplete)
    }

    @Test("Over the page's cap the drops are counted and the capture is marked incomplete")
    func overCapMarksIncomplete() throws {
        let page = try PageQueue(maxUnacked: 16, maxPending: 8)
        for sequence in 1...48 { page.push(sequence) }
        #expect(page.dropped == 24)
        page.drain()
        while page.pending > 0 { page.ack() }
        #expect(page.posted == Array(1...16) + Array(41...48))

        var ledger = KeyboardCaptureChunkLedger()
        for sequence in page.posted { _ = ledger.accept(sequence: sequence) }
        ledger.stopped(lastSequence: 48, dropped: page.dropped)
        #expect(ledger.skipped == 24)
        #expect(ledger.droppedChunks == 24)
        #expect(!ledger.isComplete)
    }

    @Test("A keyboard that stops acknowledging still gets every chunk; several stops all finish")
    func flushAllAndManyWaiters() throws {
        let page = try PageQueue()
        for sequence in 1...40 { page.push(sequence) }
        page.drain()
        page.drain()
        #expect(page.drained == 0)
        page.flushAll()
        #expect(page.posted == Array(1...40))
        #expect(page.drained == 2)
        #expect(page.dropped == 0)
    }

    @Test("The page's loss meter counts muted zeros across buffers and time with no buffer, never a late callback, the warm-up or the stop")
    func lossMeter() throws {
        let context = try #require(JSContext())
        context.evaluateScript(KeyboardCaptureLossMeter.script)
        // 16 kHz: a buffer is 256 ms, and a run of zeros counts from 1,600 samples (100 ms).
        context.evaluateScript("""
        var m = makeAfterwordLossMeter(16000, 4096);
        function buf(zeroFrom, zeroTo) {
          const a = new Int16Array(4096);
          for (let i = 0; i < 4096; i++) a[i] = (i >= zeroFrom && i < zeroTo) ? 0 : (i % 2 ? 90 : -90);
          return a;
        }
        var stall = makeAfterwordLossMeter(24000, 1024);
        var zeros = new Int16Array(7200);
        stall.buffer(zeros, 0);
        var startup = stall.stalled();
        stall.buffer(new Int16Array(4800).fill(1), 200);
        stall.buffer(zeros.subarray(0, 7199), 500);
        var beforeLimit = stall.stalled();
        stall.buffer(zeros.subarray(0, 1), 501);
        var duringGap = stall.stalled();
        stall.buffer(new Int16Array([1]), 502);
        var recovered = stall.stalled();
        stall.end(503);
        stall.buffer(zeros, 804);
        var afterStop = stall.stalled();
        m.buffer(buf(0, 4096), 0);        // the microphone opening: zeros before any sound
        m.buffer(buf(0, 0), 256);
        m.buffer(buf(2048, 4096), 512);   // muted mid-buffer...
        m.buffer(buf(0, 4096), 768);      // ...for a whole buffer...
        m.buffer(buf(0, 1024), 1024);     // ...and back: one run of 7,168 zeros
        m.buffer(buf(100, 900), 1280);    // 50 ms of zeros: too short to count
        m.buffer(buf(0, 0), 1836);        // a callback 300 ms late (the main thread busy)...
        m.buffer(buf(0, 0), 1840);        // ...and the one that caught up: nothing lost
        m.buffer(buf(0, 0), 4048);        // suspended 2 s: no buffer came
        m.buffer(buf(0, 0), 4768);        // a closed context rebuilt, with no processor for 464 ms
        m.buffer(buf(0, 0), 5024);
        m.end(5050);
        m.buffer(buf(1000, 4096), 9000);  // the stop's flush, late: neither a gap nor a run inside
        var r = m.result();
        var late = makeAfterwordLossMeter(16000, 4096);
        late.buffer(buf(0, 0), 0);
        late.buffer(buf(0, 0), 256);
        late.buffer(buf(0, 0), 700);      // the last callback 188 ms late: no loss
        late.end(720);
        var l = late.result();
        var brief = makeAfterwordLossMeter(16000, 4096);
        brief.buffer(buf(0, 0), 0);
        brief.buffer(buf(0, 0), 456);     // suspended 200 ms...
        brief.buffer(buf(0, 0), 712);     // ...and steady after it
        brief.buffer(buf(2048, 4096), 968);
        brief.end(1000);
        brief.buffer(buf(0, 2048), 1224); // the flush ends a muted run begun before Stop: it counts
        var s = brief.result();
        var caught = makeAfterwordLossMeter(16000, 4096);
        caught.buffer(buf(0, 0), 0);
        caught.buffer(buf(0, 0), 256);
        caught.buffer(buf(0, 0), 632);    // two callbacks 120 ms late at the end...
        caught.buffer(buf(0, 0), 888);
        caught.end(900);
        caught.buffer(buf(0, 0), 1024);   // ...and the flush on time: they caught up
        var c = caught.result();
        var last = makeAfterwordLossMeter(16000, 4096);
        for (let t = 0; t <= 768; t += 256) last.buffer(buf(0, 0), t);
        last.buffer(buf(0, 0), 3024);     // suspended 2 s, one buffer after it, then Stop
        last.end(3100);
        var g = last.result();
        """)
        #expect(context.evaluateScript("!startup && !beforeLimit && duringGap && !recovered && !afterStop").toBool())
        #expect(context.exception == nil)
        let zero = context.evaluateScript("r.zeroSeconds").toDouble()
        let missing = context.evaluateScript("r.missingSeconds").toDouble()
        #expect(abs(zero - 7168.0 / 16000) < 1e-9)
        // 2000 + 464 ms.
        #expect(abs(missing - 2.464) < 1e-9)
        #expect(context.evaluateScript("l.missingSeconds").toDouble() == 0)
        #expect(abs(context.evaluateScript("s.missingSeconds").toDouble() - 0.2) < 1e-9)
        #expect(abs(context.evaluateScript("s.zeroSeconds").toDouble() - 4096.0 / 16000) < 1e-9)
        #expect(context.evaluateScript("c.missingSeconds").toDouble() == 0)
        #expect(abs(context.evaluateScript("g.missingSeconds").toDouble() - 2.0) < 1e-9)
    }

    @Test("Audio an interruption took marks the capture incomplete; without \"stopped\", all-zero chunks between sounds count")
    func ledgerLostAudio() {
        var ledger = KeyboardCaptureChunkLedger()
        ledger.written(peak: 0, seconds: 0.256)
        ledger.written(peak: 0.2, seconds: 0.256)
        ledger.written(peak: 0, seconds: 0.256)
        ledger.written(peak: 0, seconds: 0.256)
        ledger.written(peak: 0.3, seconds: 0.256)
        ledger.written(peak: 0, seconds: 0.256)
        // The warm-up's zero chunk and the trailing one don't count; the two between sounds do.
        #expect(abs(ledger.zeroSeconds - 0.512) < 1e-9)
        #expect(ledger.missingSeconds == nil)
        #expect(ledger.lostAudio)

        // The page's own measure takes over once its "stopped" comes.
        ledger.stopped(lastSequence: nil, dropped: 0, zeroSeconds: 0.05, missingSeconds: 0.02)
        #expect(ledger.zeroSeconds == 0.05)
        #expect(!ledger.lostAudio)
        #expect(ledger.isComplete)

        var suspended = KeyboardCaptureChunkLedger()
        suspended.stopped(lastSequence: nil, dropped: 0, zeroSeconds: 0, missingSeconds: 2.1)
        #expect(suspended.droppedChunks == 0)
        #expect(suspended.lostAudio)
        #expect(!suspended.isComplete)
    }

    @Test("The ledger never writes a chunk twice, and counts a gap and a missing tail once")
    func ledgerGapsAndTail() {
        var ledger = KeyboardCaptureChunkLedger()
        let accepted = [1, 2, 2, 5].map { ledger.accept(sequence: $0) }
        #expect(accepted == [true, true, false, true])
        #expect(ledger.duplicates == 1)
        #expect(ledger.skipped == 2)
        #expect(!ledger.stopConfirmed)
        ledger.stopped(lastSequence: 7, dropped: 2)
        #expect(ledger.missingTail == 2)
        #expect(ledger.droppedChunks == 4)
        #expect(!ledger.isComplete)

        // A new "started" numbers from 1 again without losing what was counted.
        ledger.restart()
        let first = ledger.accept(sequence: 1)
        #expect(first)
        #expect(ledger.droppedChunks == 2)
        #expect(!ledger.stopConfirmed)
    }
}

// MARK: - P1: dictionary terms mid-sentence

@MainActor
@Suite("Dictation Protected Terms")
struct DictationProtectedTermsTests {
    @Test("Personal dictionary terms that are also words keep their capital mid-sentence; ordinary words don't")
    func dictionaryTermsKeepCapital() {
        let terms = ["Linear", "Slack", "Stripe", "Cursor", "Swift", "Apple"]
        for term in terms {
            let buffer = KeyboardTextBuffer(text: "Let's file it in ")
            let host = AfterwordKeyboardHost(buffer: buffer, model: KeyboardDictationModel())
            // Every lowercase form counts as a dictionary word ("linear", "slack"...).
            host.dictationWordCheck = { _ in true }
            host.dictationProtectedTerms = { terms }
            host.insertDictation(term)
            #expect(buffer.text == "Let's file it in \(term)")
        }

        let buffer = KeyboardTextBuffer(text: "We stayed in ")
        let host = AfterwordKeyboardHost(buffer: buffer, model: KeyboardDictationModel())
        host.dictationWordCheck = { _ in true }
        host.dictationProtectedTerms = { terms }
        host.insertDictation("Because it rained.")
        #expect(buffer.text == "We stayed in because it rained.")
    }

    @Test("By default the host reads the personal dictionary from the keyboard's preferences")
    func readsPersonalDictionary() {
        let saved = KeyboardKitPreferences.override
        defer { KeyboardKitPreferences.override = saved }
        var preferences = KeyboardPreferences.default
        preferences.vocabulary = DictationVocabulary(terms: ["Linear"])
        KeyboardKitPreferences.override = preferences

        let buffer = KeyboardTextBuffer(text: "Let's file it in ")
        let host = AfterwordKeyboardHost(buffer: buffer, model: KeyboardDictationModel())
        host.dictationWordCheck = { _ in true }
        host.insertDictation("Linear")
        #expect(buffer.text == "Let's file it in Linear")

        let plain = KeyboardTextBuffer(text: "Let's file it in ")
        let other = AfterwordKeyboardHost(buffer: plain, model: KeyboardDictationModel())
        other.dictationWordCheck = { _ in true }
        other.insertDictation("Because")
        #expect(plain.text == "Let's file it in because")
    }
}
@Suite("Automatic dictation microphone")
struct AutomaticMicrophoneTests {
    @Test("Start with the headset. Only repeated internal gaps allow one phone attempt, with automatic recovery")
    func headsetHistory() throws {
        let suite = "microphone-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = Date(timeIntervalSince1970: 1_000)
        func choice(_ seconds: Double = 0, _ name: String = "A") -> KeyboardMicrophoneSetting.Choice {
            KeyboardMicrophoneSetting.choose(headset: name, now: start.addingTimeInterval(seconds), defaults: defaults)
        }
        func record(_ seconds: Double, confirmed: Bool = true, interrupted: Bool = false,
                    gap: Bool = true, noisy: Bool = false) {
            choice(seconds).record(headsetConfirmed: confirmed, interrupted: interrupted, dropout: gap, noisy: noisy,
                                   now: start.addingTimeInterval(seconds), defaults: defaults)
        }
        defaults.set(999.0, forKey: "dictation.headsetDropout.A")
        #expect(choice().usesHeadset)
        #expect(KeyboardMicrophoneSetting.choose(headset: nil, defaults: defaults).preference == "default")
        record(1, confirmed: false)
        record(2, interrupted: true)
        record(3)
        #expect(choice(4).usesHeadset)
        record(5, gap: false, noisy: true)
        #expect(choice(6).usesHeadset && choice(6).voiceProcessing)
        #expect(!choice(306).voiceProcessing)
        let trial = choice(6)
        trial.didStart(defaults: defaults)
        trial.record(headsetConfirmed: true, interrupted: false, dropout: false, noisy: true,
                     now: start.addingTimeInterval(6), defaults: defaults)
        #expect(!choice(7).voiceProcessing)
        record(7)
        #expect(choice(8).usesHeadset)
        record(9)
        #expect(choice(10).preferIPhone)
        #expect(choice(10, "B").usesHeadset)
        #expect(choice(310).usesHeadset)
        let calibration = KeyboardMicrophoneSetting.choose(headset: "A", calibration: .airPods, now: start, defaults: defaults)
        calibration.record(headsetConfirmed: true, interrupted: false, dropout: false, noisy: false, defaults: defaults)
        #expect(calibration.usesHeadset)
        #expect(choice(10).preferIPhone)
        choice(10).didStart(defaults: defaults)
        #expect(choice(11).usesHeadset)
        record(12)
        record(13, gap: false)
        record(14)
        #expect(choice(15).usesHeadset)
    }

    @Test("Only a recent, complete comparison of distinct microphones can favor the iPhone")
    func calibration() throws {
        let suite = "microphone-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func choice(_ at: Double) -> KeyboardMicrophoneSetting.Choice {
            KeyboardMicrophoneSetting.choose(headset: "A", now: Date(timeIntervalSince1970: at), defaults: defaults)
        }
        let rounds = MicCalibration.rounds.enumerated().map { index, mode in
            var round = MicCalibrationRound(mode: mode)
            round.clips = MicCalibration.sentences.indices.map {
                let clip = MicCalibrationClipID(run: "test", round: index, sentence: $0)
                let result = MicCalibrationResult(clip: clip, text: "Speech", startDelayMs: mode == .airPods ? 510 : 60,
                                                  micBySound: mode == .airPods ? "airpods" : "iphone")
                return MicCalibrationClip(sentence: $0, text: "Speech", errors: 0, words: 10, broken: nil, result: result)
            }
            return round
        }
        var report = MicCalibrationReport(run: "test", place: .home, headset: "A", startedAt: 1, rounds: rounds)
        #expect(report.winner == .airPods)
        report.rounds[0].clips[0].errors = 1
        #expect(report.winner == .airPods)
        report.rounds[0].clips[0].errors = 3
        report.save(defaults: defaults)
        #expect(choice(100).usesHeadset)
        report.finishedAt = 99
        report.save(defaults: defaults)
        #expect(choice(100).preferIPhone)
        #expect(choice(400).usesHeadset)
        report.rounds[1].clips[0].result?.micBySound = "airpods"
        #expect(report.winner == nil)
        report.rounds[1].clips[0].result?.micBySound = "iphone"
        report.rounds[1].clips.removeLast()
        #expect(report.winner == nil)
    }

    @Test("A loud floor with speech 22 dB or less over it is noisy (CBT-103: was 20 dB), and the SNR is exposed")
    func noisySNR() throws {
        // 1 kHz tone in 20 ms frames: half at -40 dBFS (the floor), half `snr` dB louder.
        func clip(snr: Double) -> [Float] {
            (0..<80).flatMap { index -> [Float] in
                let rms = pow(10, (index < 40 ? -40 : -40 + snr) / 20)
                return (0..<320).map { Float(rms * 2.squareRoot() * sin(2 * .pi * 1_000 * Double($0) / 16_000)) }
            }
        }
        #expect(MicCalibrationSoundProfile.noisyMaxSNRDB == 22 && MicCalibrationSoundProfile.noisyFloorDBFS == -50)
        let low = try #require(MicCalibrationSoundProfile.measure(samples: clip(snr: 21), sampleRate: 16_000))
        #expect(low.noisy)
        #expect(abs((low.snrDB ?? 0) - 21) < 0.1)
        let clear = try #require(MicCalibrationSoundProfile.measure(samples: clip(snr: 23), sampleRate: 16_000))
        #expect(!clear.noisy)
        #expect(abs((clear.snrDB ?? 0) - 23) < 0.1)
    }

    @Test("Only a 40 ms gap between sounds counts, even with long startup padding and split buffers")
    func zeroRuns() {
        for rate in [16_000, 24_000, 48_000] {
            var detector = KeyboardHeadsetDropout()
            func feed(_ value: Int16, _ count: Int) {
                [Int16](repeating: value, count: count).withUnsafeBufferPointer {
                    detector.observe($0, sampleRate: Double(rate))
                }
            }
            feed(0, rate / 3)
            #expect(detector.firstSignalFrame == nil)
            feed(1, 1)
            feed(0, rate / 15)
            feed(1, rate / 4)
            #expect(detector.firstSignalFrame == rate / 3)
            #expect(!detector.detected)
            for _ in 0..<2 {
                feed(0, rate / 25 - 1)
                feed(1, 1)
                #expect(!detector.detected)
            }
            feed(0, rate / 50)
            feed(0, rate / 50)
            #expect(!detector.detected)
            feed(1, 1)
            #expect(detector.detected)
            var warm = KeyboardHeadsetDropout()
            let soft = [Float](repeating: 0.000_01, count: rate / 4)
            soft.withUnsafeBufferPointer { warm.observe($0, sampleRate: Double(rate)) }
            #expect(!warm.detected)
            [Float](repeating: 0, count: rate / 25).withUnsafeBufferPointer {
                warm.observe($0, sampleRate: Double(rate))
            }
            soft.withUnsafeBufferPointer { warm.observe($0, sampleRate: Double(rate)) }
            #expect(warm.detected)
        }
    }
}

// MARK: - UX: Cloud cleanup

@Suite("Cloud Cleanup Notice and Background")
struct CloudCleanupNoticeTests {
    private let folder = TemporaryFolder()

    private func notice(
        engine: String?, status: String?, _ failure: CloudFailure? = nil, http: Int? = nil,
        defaults: UserDefaults? = nil, now: Date = Date()
    ) -> KeyboardFallbackNotice? {
        KeyboardCleanupNotice.notice(engine: engine, status: status, failure: failure, httpStatus: http, defaults: defaults, now: now)
    }

    private func refused(_ keys: (DictationCloudProvider, Int)...) -> CloudFailure? {
        CloudFailure(label: "backed_off_\(keys[0].0.rawValue)", refusals: keys.map { CloudCleanupFailure(provider: $0.0, statusCode: $0.1) })
    }

    @Test("A refusal that leaves no key to ask says so; a cleanup that worked, or trouble that passes, says nothing")
    func refusals() {
        #expect(notice(engine: "claude-sonnet-5-5", status: "failed", refused((.anthropic, 402)), http: 402) == KeyboardFallbackNotice(
            title: "Anthropic key is out of credit", detail: "Not cleaned up · Add credit and Retry Now"
        ))
        #expect(notice(engine: "fast-local", status: "applied", refused((.google, 401)), http: 401) == KeyboardFallbackNotice(
            title: "Google rejected the API key", detail: "Used Fast Local · Replace the key"
        ))
        #expect(notice(engine: "claude-sonnet-5-5", status: "failed", refused((.anthropic, 402), (.anthropic, 401)), http: 401)
            == KeyboardFallbackNotice(
                title: "Both Anthropic keys failed · Not cleaned up", detail: "1 out of credit, 1 rejected · Fix one"
            ))
        // Gemini refused and GPT did the work.
        #expect(notice(engine: "gpt-6.1-terra", status: "applied", http: 402) == nil)
        // One key refused, the backup only timed out: it's asked next time.
        #expect(notice(engine: "fast-local", status: "applied", CloudFailure(label: "deadline", provider: .anthropic), http: 402) == nil)
        #expect(notice(engine: "fast-local", status: "applied", CloudFailure(label: "http_503", provider: .google), http: 503) == nil)
        #expect(notice(engine: "fast-local", status: "applied") == nil)
        #expect(notice(engine: nil, status: "skipped") == nil)
    }

    @Test("A pause that lasts all week is mentioned every ten minutes at most, with why")
    func pauses() throws {
        let suite = "afterword.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1_800_000_000), spent = refused((.anthropic, 402))
        #expect(notice(engine: "fast-local", status: "applied", spent, defaults: defaults, now: now)?.title == "Anthropic key is out of credit")
        #expect(notice(engine: "fast-local", status: "applied", spent, defaults: defaults, now: now.addingTimeInterval(599)) == nil)
        #expect(notice(engine: "claude-sonnet-5-5", status: "skipped", spent, defaults: defaults, now: now.addingTimeInterval(601))?.detail
            .hasPrefix("Not cleaned up") == true)
        // A fresh refusal isn't held back by it.
        #expect(notice(engine: "fast-local", status: "applied", refused((.openai, 403)), http: 403, defaults: defaults, now: now.addingTimeInterval(602)) != nil)
    }

    /// The strip's width beside the Dictate key, as the keyboard lays it out.
    @MainActor
    private func stripWidth(_ width: CGFloat, _ posture: KeyboardPosture = .phone, inset: CGFloat = 0) -> CGFloat {
        let model = KeyboardDictationModel()
        (model.hasFullAccess, model.canDictateInKeyboard) = (true, true)
        let keyboard = FullKeyboardView(model: model, target: KeyboardTextBuffer())
        keyboard.orientationOverride = .portrait
        keyboard.engine.performBatchUpdates {
            (keyboard.engine.posture, keyboard.engine.windowInset, keyboard.engine.width) = (posture, inset, width)
        }
        keyboard.frame = CGRect(x: 0, y: 0, width: width, height: keyboard.preferredHeight)
        keyboard.layoutIfNeeded()
        return keyboard.stripView.bounds.width
    }

    @Test("Every notice and failed edit fits the strip, from the narrowest iPhone to an unfolded Duo")
    @MainActor
    func fits() throws {
        func width(_ text: String, _ size: CGFloat, _ weight: UIFont.Weight) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: size, weight: weight)]).width
        }
        let statuses = [401, 402, 403]
        var failures = DictationCloudProvider.allCases.flatMap { provider in
            statuses.flatMap { first in [refused((provider, first)), refused((provider, first), (provider, first))]
                + statuses.map { refused((provider, first), (provider, $0)) } }
        }
        for status in statuses {
            failures.append(refused((.openai, status), (.anthropic, status)))
            failures.append(refused((.google, status), (.openai, status), (.anthropic, status)))
        }
        failures.append(refused((.google, 402), (.openai, 401), (.anthropic, 403)))
        failures.append(refused((.openai, 402), (.anthropic, 403)))
        // The hub's keys: Retry Now is on the hub.
        var hubs = refused((.anthropic, 402))
        hubs?.creditFix = "Add credit, Retry on hub"
        failures.append(hubs)
        let strips = [stripWidth(375), stripWidth(402), stripWidth(450, .cover, inset: 8),
                      stripWidth(801, .unfoldedWide, inset: 75), stripWidth(653, .unfoldedTall, inset: 8)]
        // What the labels get beside the strip's margins, and a notice's ✕ and gap, at the smallest they shrink to.
        let narrowest = try #require(strips.min())
        for failure in failures {
            for status in ["applied", "failed"] {
                let shown = try #require(notice(engine: "fast-local", status: status, failure, http: 402))
                #expect(width(shown.title, 13, .medium) * 0.7 <= narrowest - 24 - 34 - 10, "\(shown.title)")
                #expect(width(shown.detail, 11.5, .regular) * 0.8 <= narrowest - 24 - 34 - 10, "\(shown.detail)")
            }
            let edit = try #require(KeyboardCleanupNotice.editFailed(failure))
            #expect(width(edit, 13.5, .regular) * 0.8 <= narrowest - 32, "\(edit)")
        }
        for label in ["http_400", "http_404", "http_429", "http_529", "deadline", "offline", "network_-1004", "empty", "missing_key"] {
            let edit = try #require(KeyboardCleanupNotice.editFailed(CloudFailure(label: label, provider: .anthropic)))
            #expect(width(edit, 13.5, .regular) * 0.8 <= narrowest - 32, "\(edit)")
        }
        #expect(KeyboardCleanupNotice.editFailed(nil) == nil)
        #expect(KeyboardCleanupNotice.editFailed(CloudFailure(label: "deadline", provider: .google)) == "Google was too slow. Not edited")
    }

    @Test("A dictation's background comes from the App Group: the field's text, recent dictations, project names")
    func background() throws {
        let bridge = makeBridge(in: folder)
        RecentDictationContextStore(bridge: bridge).record("I built a shot clock parser.", isSecureTarget: false)
        var symbols = SharedProjectSymbols()
        symbols.apply(.init(symbols: ["ShotClockParser"], updatedAt: Date()), from: "hub")
        try symbols.save(bridge: bridge)

        let loaded = KeyboardCleanupBackground.load(textBefore: "Look at the", textAfter: nil, bridge: bridge)
        #expect(loaded.recentDictations == ["I built a shot clock parser."] && loaded.projectSymbols == ["ShotClockParser"])
        let request = loaded.request(text: "shockwalk", style: .clean, vocabulary: DictationVocabulary())
        #expect(request.textBefore == "Look at the" && request.projectSymbols == ["ShotClockParser"] && !request.isSecureTarget)
        let prompt = DictationCleanupPromptBuilder.build(request: request, includeSurroundingContext: true).userPrompt
        #expect(prompt.contains("I built a shot clock parser.") && prompt.contains("ShotClockParser") && prompt.contains("before: Look at the"))

        // Without an App Group (no Full Access) only the field's own text is left.
        let alone = KeyboardCleanupBackground.load(textBefore: "Look at the", textAfter: nil, bridge: nil)
        #expect(alone.textBefore == "Look at the" && alone.recentDictations.isEmpty && alone.projectSymbols.isEmpty)
    }
}

// MARK: - UX: Last dictation

@Suite("Last Dictation Telemetry")
struct LastDictationTelemetryTests {
    private let folder = TemporaryFolder()
    private let bridge: KeyboardBridge

    init() { bridge = makeBridge(in: folder) }

    @Test("Records engine, fallback and latency beside the bridge, owner-only, never text")
    func roundTrip() throws {
        let entry = KeyboardLastDictation(
            engineID: "cohere-nano", engineLabel: "Cohere Nano", stopToFieldMs: 280, audioSeconds: 4.2, result: .typed, droppedChunks: 0
        )
        #expect(KeyboardLastDictationTelemetry.record(entry, bridge: bridge))
        #expect(KeyboardLastDictationTelemetry.read(bridge: bridge) == entry)
        let url = KeyboardLastDictationTelemetry.url(in: bridge.directory)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(Set(json.keys).isSubset(of: [
            "engineID", "engineLabel", "selectedEngineLabel", "fallbackReason", "stopToFieldMs",
            "audioSeconds", "result", "retried", "droppedChunks", "microphoneName", "at",
            "captureIncomplete", "zeroSeconds", "missingSeconds",
            "cleanupEngine", "cleanupStatus", "cleanupReason", "cloudFailure",
        ]))
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        #expect(KeyboardLastDictationTelemetry.read(bridge: nil) == nil)
    }

    @Test("What became of cleanup, in one plain line", arguments: [
        ("gemini-3.5-flash-lite", "applied", nil, "Cleaned up with Gemini 3.5 Flash-Lite"),
        ("fast-local", "applied", nil, "Cleaned up with Fast Local"),
        ("claude-sonnet-5-5", "failed", "http_402", "Not cleaned up · Anthropic key is out of credit (HTTP 402)"),
        ("gemini-3.5-flash-lite", "skipped", "backed_off_google", "Not cleaned up · Google refused the API key"),
        ("gemini-3.5-flash-lite", "timedOut", "deadline", "Not cleaned up · Google was too slow"),
        ("gemini-3.5-flash-lite", "failed", "clause_dropped", "Not cleaned up · clause dropped"),
        ("gemini-3.5-flash-lite", "skipped", "short_clean", "Too short to need cleanup"),
        (nil, nil, nil, nil),
    ] as [(String?, String?, String?, String?)])
    func cleanupSummaries(engine: String?, status: String?, reason: String?, summary: String?) throws {
        let entry = KeyboardLastDictation(
            engineID: "cohere-nano", engineLabel: "Cohere Nano", cleanupEngine: engine, cleanupStatus: status, cleanupReason: reason
        )
        #expect(entry.cleanupSummary == summary)
        if engine == "fast-local" {
            var fellBack = entry
            fellBack.cloudFailure = CloudFailure(label: "backed_off_google", refusals: [.init(provider: .google, statusCode: 401)])
            #expect(fellBack.cleanupSummary == "Cleaned up with Fast Local · Google rejected the API key (HTTP 401)")
        }
        #expect(KeyboardLastDictationTelemetry.record(entry, bridge: bridge))
        #expect(KeyboardLastDictationTelemetry.read(bridge: bridge)?.cleanupSummary == summary)
        // One written before these fields still reads.
        let older = #"{"engineID":"cohere-nano","engineLabel":"Cohere Nano","at":1}"#
        #expect(try JSONDecoder().decode(KeyboardLastDictation.self, from: Data(older.utf8)).cleanupSummary == nil)
    }

    @Test("One plain line for Settings")
    func summaries() {
        #expect(KeyboardLastDictation(engineID: "cohere-nano", engineLabel: "Cohere Nano", stopToFieldMs: 280, result: .typed).summary
            == "Cohere Nano · 280 ms")
        #expect(KeyboardLastDictation(
            engineID: "apple-speech", engineLabel: "Apple Speech", selectedEngineLabel: "Cohere Nano",
            fallbackReason: "longer than 35 s", stopToFieldMs: 900, result: .typed
        ).summary == "Apple Speech · recording exceeded 35 s")
        #expect(KeyboardLastDictation(
            engineID: "apple-speech", engineLabel: "Apple Speech", selectedEngineLabel: "Parakeet V2",
            fallbackReason: "still loading", result: .held
        ).summary == "Apple Speech · Parakeet V2 still loading")
        #expect(KeyboardLastDictation(engineID: "none", engineLabel: "No engine", fallbackReason: "short of memory", result: .kept).summary
            == "No engine · short of memory · kept to try again")
        #expect(KeyboardLastDictation(engineID: "cohere-nano", engineLabel: "Cohere Nano", stopToFieldMs: 1340, result: .typed, droppedChunks: 3).summary
            == "Cohere Nano · 1.3 s · audio incomplete")
        #expect(KeyboardLastDictation(engineID: "cohere-nano", engineLabel: "Cohere Nano", result: .held, retried: true).summary
            == "Cohere Nano · retried")
        var interrupted = KeyboardLastDictation(engineID: "cohere-nano", engineLabel: "Cohere Nano", stopToFieldMs: 410, result: .typed, droppedChunks: 0)
        interrupted.captureIncomplete = true
        interrupted.zeroSeconds = 1.725
        #expect(interrupted.summary == "Cohere Nano · 410 ms · audio incomplete")
        #expect(KeyboardLastDictation(
            engineID: "cohere-nano", engineLabel: "Cohere Nano", stopToFieldMs: 340,
            result: .typed, microphoneName: "AirPods Pro"
        ).summary == "Cohere Nano · AirPods Pro · 340 ms")
    }
}

// MARK: - The speech model's queued load

@Suite("Keyboard Speech Model Load")
struct KeyboardSpeechModelLoadTests {
    @Test("A model queued behind the typing model's load reads as still loading, and a dictation may wait for it")
    func queuedReadsAsLoading() {
        #expect(KeyboardSpeechModelLoad.queued.unavailableReason == KeyboardSpeechModelLoad.stillLoading)
        #expect(KeyboardSpeechModelLoad.queued.isPending)
        #expect(KeyboardSpeechModelLoad.loading.unavailableReason == "still loading")
        #expect(KeyboardSpeechModelLoad.loading.isPending)
        #expect(KeyboardSpeechModelLoad.notLoaded.unavailableReason == "not loaded")
        #expect(!KeyboardSpeechModelLoad.notLoaded.isPending)
        #expect(KeyboardSpeechModelLoad.unavailable("memory warning").unavailableReason == "memory warning")
        #expect(KeyboardSpeechModelLoad.loaded.unavailableReason == nil)
        #expect(!KeyboardSpeechModelLoad.loaded.isPending)
    }
}

// MARK: - Wave 4: live preview

@MainActor
@Suite("Keyboard Live Preview")
struct KeyboardLivePreviewTests {
    @Test("Only with Apple Speech already installed, and room to spare")
    func policy() {
        let mb = KeyboardLivePreviewPolicy.megabyte
        #expect(KeyboardLivePreviewPolicy.decide(appleSpeechInstalled: false, available: 500 * mb)
            == .waveformOnly(reason: "apple speech not installed"))
        #expect(KeyboardLivePreviewPolicy.decide(appleSpeechInstalled: true, available: 88 * mb) == .preview)
        #expect(KeyboardLivePreviewPolicy.decide(appleSpeechInstalled: true, available: 88 * mb - 1) == .waveformOnly(reason: "short of memory"))
        #expect(KeyboardLivePreviewPolicy.decide(appleSpeechInstalled: true, available: 0) == .waveformOnly(reason: "short of memory"))
        #expect(KeyboardLivePreviewPolicy.decide(appleSpeechInstalled: true, available: 0, allowZeroAsUnlimited: true) == .preview)
        #expect(KeyboardLivePreviewPolicy.decide(appleSpeechInstalled: true, available: 200 * mb) == .preview)
        #expect(KeyboardLivePreviewPolicy.keepsRunning(available: 100 * mb))
        #expect(!KeyboardLivePreviewPolicy.keepsRunning(available: 40 * mb))
    }

    @Test("Listening, words, Done freezes at once, and the dictation's end clears it")
    func transitions() {
        var preview = KeyboardLivePreview()
        #expect(preview.phase == .idle && preview.displayText == nil)
        preview.begin()
        #expect(preview.phase == .checking && !preview.acceptsAudio)
        preview.receive("ignored", isFinal: false)
        #expect(preview.displayText == nil)
        preview.decided(.preview)
        #expect(preview.phase == .listening && preview.acceptsAudio)
        preview.receive("let's file", isFinal: false)
        #expect(preview.phase == .showing && preview.displayText == "let's file")
        preview.receive("Let's file it", isFinal: true)
        preview.receive("in linear", isFinal: false)
        #expect(preview.displayText == "Let's file it in linear")
        preview.receive("in Linear.", isFinal: false)
        #expect(preview.displayText == "Let's file it in Linear.")

        // Done: frozen right away; later results never change it.
        preview.stop()
        #expect(preview.phase == .frozen && !preview.acceptsAudio)
        preview.receive("late words", isFinal: true)
        #expect(preview.displayText == "Let's file it in Linear.")
        preview.fail("late failure")
        #expect(preview.phase == .frozen)
        preview.reset()
        #expect(preview.phase == .idle && preview.displayText == nil)
    }

    @Test("Not ready, a failure, or low memory fall back to the waveform alone")
    func fallbacks() {
        var preview = KeyboardLivePreview()
        preview.begin()
        preview.decided(.waveformOnly(reason: "apple speech not installed"))
        #expect(preview.phase == .waveformOnly(reason: "apple speech not installed"))
        #expect(!preview.acceptsAudio && preview.displayText == nil)
        // A late decision changes nothing.
        preview.decided(.preview)
        #expect(!preview.acceptsAudio)

        preview.begin()
        preview.decided(.preview)
        preview.receive("half a sent", isFinal: false)
        preview.fail("short of memory")
        #expect(preview.phase == .waveformOnly(reason: "short of memory") && preview.displayText == nil)

        // Done while still checking never waits for the check.
        preview.begin()
        preview.stop()
        #expect(preview.phase == .waveformOnly(reason: "stopped"))
        preview.decided(.preview)
        #expect(!preview.acceptsAudio)
    }

    @Test("Long previews show the newest words")
    func showsTail() throws {
        var preview = KeyboardLivePreview()
        preview.begin()
        preview.decided(.preview)
        let words = (1...60).map { "word\($0)" }.joined(separator: " ")
        preview.receive(words, isFinal: false)
        let shown = try #require(preview.displayText)
        #expect(shown.hasPrefix("…"))
        #expect(shown.hasSuffix("word60"))
        #expect(shown.count <= KeyboardLivePreview.maxDisplayCharacters + 1)
        #expect(!shown.dropFirst().hasPrefix(" "))
    }

    @Test("The recording panel shows the preview's words over a dimmed waveform, and the waveform alone without them")
    func panelShowsPreview() throws {
        let model = KeyboardDictationModel()
        model.hasFullAccess = true
        model.canDictateInKeyboard = true
        let keyboard = FullKeyboardView(model: model, target: KeyboardTextBuffer())
        keyboard.orientationOverride = .portrait
        keyboard.frame = CGRect(x: 0, y: 0, width: 440, height: keyboard.preferredHeight)
        keyboard.layoutIfNeeded()
        keyboard.setRecording(true)
        let panel = try #require(keyboard.recordingPanel)
        #expect(panel.previewLabel.isHidden)

        model.livePreviewText = "Let's file it in Linear"
        #expect(!panel.previewLabel.isHidden)
        #expect(panel.previewLabel.text == "Let's file it in Linear")
        #expect(panel.scope.alpha < 1)

        model.livePreviewText = nil
        #expect(panel.previewLabel.isHidden)
        #expect(panel.scope.alpha == 1)
    }
}
