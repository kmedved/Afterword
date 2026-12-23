import Foundation
import Synchronization
import Testing
@testable import AfterwordCore

private func makeBridge() throws -> (KeyboardBridge, URL) {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("KeyboardBridgeTests-\(UUID().uuidString)", isDirectory: true)
    return (KeyboardBridge(directory: directory), directory)
}

@Suite("Keyboard Bridge App Group Persistence")
struct KeyboardBridgeTests {
    @Test("A field that blocks cleanup is carried to the app's warm session, and older messages read as not blocked")
    func blocksCleanupTravelsWithTheJob() throws {
        let command = KeyboardCommand(kind: .start, jobID: "J", style: .clean, sentAt: 1, document: nil, blocksCleanup: true)
        let decoded = try JSONDecoder().decode(KeyboardCommand.self, from: JSONEncoder().encode(command))
        #expect(decoded == command)
        #expect(decoded.blocksCleanup)
        let older = #"{"id":"A","kind":"start","jobID":"J","style":"clean","sentAt":1}"#
        #expect(try JSONDecoder().decode(KeyboardCommand.self, from: Data(older.utf8)).blocksCleanup == false)

        let intent = KeyboardHandoffIntent(id: "J", kind: .startRecording, createdAt: 1, document: nil, blocksCleanup: true)
        let roundTripped = try JSONDecoder().decode(KeyboardHandoffIntent.self, from: JSONEncoder().encode(intent))
        #expect(roundTripped == intent)
        let olderIntent = #"{"id":"J","kind":"startRecording","createdAt":1}"#
        #expect(try JSONDecoder().decode(KeyboardHandoffIntent.self, from: Data(olderIntent.utf8)).blocksCleanup == false)
    }

    @Test("An empty bridge reads defaults: offline snapshot, default preferences, nothing pending")
    func defaults() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(bridge.snapshot() == .offline)
        #expect(bridge.preferences == .default)
        #expect(bridge.latestCommand() == nil)
        #expect(bridge.pendingResult() == nil)
        #expect(bridge.heldDictation == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test("Preferences, commands, snapshots, and held dictations round-trip between two bridge instances")
    func roundTrip() throws {
        let (writer, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reader = KeyboardBridge(directory: directory)

        var preferences = KeyboardPreferences.default
        preferences.style = .notes
        preferences.captureMode = .warmSessionOnly
        preferences.warmDuration = .oneHour
        preferences.warmEngine = .parakeet
        preferences.swipeTyping = false
        preferences.vocabulary = DictationVocabulary(terms: ["Afterword"], replacements: [DictationReplacement(from: "ai", to: "AI")])
        writer.setPreferences(preferences)
        #expect(reader.preferences == preferences)

        let command = writer.send(.start, jobID: "job-1", sentAt: 100)
        #expect(command.style == .notes)
        #expect(reader.latestCommand() == command)

        let snapshot = KeyboardSnapshot(state: .recording, heartbeat: 200, expiresAt: 900, recordingStartedAt: 199, audioLevel: 0.4, jobID: "job-1", engine: .parakeet)
        writer.writeSnapshot(snapshot)
        #expect(reader.snapshot() == snapshot)

        let held = KeyboardHeldDictation(text: "Hello.", document: UUID(), finishedAt: 300)
        writer.setHeldDictation(held)
        #expect(reader.heldDictation == held)
        writer.setHeldDictation(nil)
        #expect(reader.heldDictation == nil)

        writer.recordFullAccess(true, at: 50)
        #expect(reader.fullAccessReport == KeyboardBridge.FullAccessReport(isOn: true, at: 50))
    }

    @Test("A held dictation is cleared by its id only: a newer one written since stays")
    func heldClearByID() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let read = KeyboardHeldDictation(text: "Read before.", document: nil, style: .clean)
        let newer = KeyboardHeldDictation(text: "Written since.", document: nil, style: .clean)
        bridge.setHeldDictation(read)
        bridge.setHeldDictation(newer)
        #expect(!bridge.clearHeldDictation(id: read.id))
        #expect(bridge.heldDictation == newer)
        #expect(bridge.clearHeldDictation(id: newer.id))
        #expect(bridge.heldDictation == nil)
        #expect(!bridge.clearHeldDictation(id: newer.id))
    }

    @Test("Holding a dictation never replaces another's text still waiting to be pasted, only an expired one")
    func holdNeverReplaces() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let waiting = KeyboardHeldDictation(text: "Still waiting.", document: nil, finishedAt: 1_000, style: .clean)
        let next = KeyboardHeldDictation(text: "Next.", document: nil, finishedAt: 1_100, style: .clean)
        #expect(bridge.holdDictation(waiting, at: 1_000))
        #expect(!bridge.holdDictation(next, at: 1_100))
        #expect(bridge.heldDictation == waiting)
        #expect(bridge.holdDictation(next, at: 1_000 + KeyboardResult.offerWindow))
        #expect(bridge.heldDictation == next)
    }

    @Test("A result is pending until one keyboard claims it, and is never claimed twice")
    func resultClaim() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date().timeIntervalSince1970
        let result = KeyboardResult(jobID: "job", text: "Hi there.", style: .polished, source: .warmSession, finishedAt: now)
        bridge.publishResult(result)
        #expect(bridge.pendingResult(at: now) == result)
        #expect(bridge.claimResult(result.id))
        #expect(!bridge.claimResult(result.id))
        #expect(bridge.pendingResult(at: now) == nil)
        let old = KeyboardResult(jobID: "old", text: "Old.", style: .clean, source: .warmSession, finishedAt: now - KeyboardResult.offerWindow - 1)
        bridge.publishResult(old)
        #expect(bridge.pendingResult(at: now) == nil)
    }

    @Test("Writes are atomic: concurrent writers never leave a torn or undecodable file")
    func concurrentAtomicWrites() async throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = KeyboardBridge(directory: directory)
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<200 {
                group.addTask {
                    let target = index.isMultiple(of: 2) ? bridge : other
                    target.send(.start, jobID: "job-\(index)", style: .casual, sentAt: TimeInterval(index))
                    bridge.updatePreferences { $0.vocabulary.terms.append("t\(index)") }
                    _ = target.latestCommand()
                }
            }
        }
        let command = try #require(bridge.latestCommand())
        #expect(command.jobID.hasPrefix("job-"))
        #expect(command.style == .casual)
        // Read-modify-write updates through one instance are serialized: none is lost.
        #expect(bridge.preferences.vocabulary.terms.count == 200)
        #expect(other.preferences.vocabulary.terms.count == 200)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { !$0.hasSuffix(".json") && $0 != KeyboardBridge.lockFileName }
        #expect(leftovers.isEmpty)
    }

    @Test("A corrupt file reads as the default instead of crashing")
    func corruptFile() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: bridge.url(for: .preferences))
        try Data("garbage".utf8).write(to: bridge.url(for: .snapshot))
        #expect(bridge.preferences == .default)
        #expect(bridge.snapshot() == .offline)
    }

    @Test("Preferences decode tolerantly: missing keys keep their defaults")
    func tolerantPreferences() throws {
        let decoded = try JSONDecoder().decode(KeyboardPreferences.self, from: Data(#"{"style":"casual","haptics":false,"warmEngine":"unknown"}"#.utf8))
        #expect(decoded.style == .casual)
        #expect(decoded.haptics == false)
        #expect(decoded.warmEngine == CohereNanoKeyboardPolicy.recommendedEngine())
        #expect(decoded.captureMode == .automatic)
        #expect(decoded.autocorrect)
        #expect(decoded.parakeetVariant == ParakeetModelCatalog.keyboardDefault)
    }

    @Test("The keyboard's Parakeet model round-trips, and an unknown one falls back to the default")
    func parakeetVariantPreference() throws {
        var preferences = KeyboardPreferences.default
        preferences.parakeetVariant = ParakeetModelCatalog.fluidSpeechProID
        let decoded = try JSONDecoder().decode(KeyboardPreferences.self, from: JSONEncoder().encode(preferences))
        #expect(decoded.parakeetVariant == ParakeetModelCatalog.fluidSpeechProID)
        let unknown = try JSONDecoder().decode(KeyboardPreferences.self, from: Data(#"{"parakeetVariant":"whisper-tiny"}"#.utf8))
        #expect(unknown.parakeetVariant == ParakeetModelCatalog.keyboardDefault)
        #expect(ParakeetModelCatalog.preset(for: ParakeetModelCatalog.keyboardDefault) != nil)
    }

    @Test("The App Group identifier is read from Info.plist and unexpanded build settings are rejected")
    func appGroupIdentifier() {
        #expect(KeyboardBridge.appGroupIdentifier(bundle: Bundle(for: BundleToken.self)) == nil)
    }
}

private final class BundleToken {}

@Suite("Keyboard Snapshot, Held Dictation, and Command Freshness")
struct KeyboardSnapshotTests {
    @Test("A warm snapshot is available only while its heartbeat is fresh and it hasn't expired")
    func availability() {
        let ready = KeyboardSnapshot(state: .ready, heartbeat: 1_000, expiresAt: 1_300)
        #expect(ready.isAvailable(at: 1_001))
        #expect(!ready.isAvailable(at: 1_000 + KeyboardSnapshot.heartbeatWindow + 0.1))
        #expect(!KeyboardSnapshot(state: .ready, heartbeat: 1_000, expiresAt: 999).isAvailable(at: 1_001))
        #expect(KeyboardSnapshot(state: .recording, heartbeat: 1_000, expiresAt: 0).isAvailable(at: 1_001))
        #expect(!KeyboardSnapshot.offline.isAvailable(at: 1))
    }

    @Test("Orphaned jobs and stale failures normalize to offline")
    func normalization() {
        let orphan = KeyboardSnapshot(state: .recording, heartbeat: 1_000, expiresAt: 2_000, recordingStartedAt: 990, audioLevel: 0.5)
        #expect(orphan.normalized(at: 1_010).state == .offline)
        #expect(orphan.normalized(at: 1_001).state == .recording)
        let failed = KeyboardSnapshot(state: .failed, heartbeat: 1_000, expiresAt: 0, message: "Mic busy", messageAt: 1_000)
        #expect(failed.normalized(at: 1_001).message == "Mic busy")
        let stale = failed.normalized(at: 1_000 + KeyboardSnapshot.messageShownFor + 1)
        #expect(stale.state == .offline && stale.message == nil)
        #expect(orphan.recordingElapsed(at: 1_000) == 10)
    }

    @Test("A held dictation inserts into its own field while fresh, then is offered, then expires")
    func heldDelivery() {
        let field = UUID()
        let held = KeyboardHeldDictation(text: "Hi.", document: field, finishedAt: 1_000)
        #expect(held.delivery(in: field, at: 1_010) == .insert)
        #expect(held.delivery(in: nil, at: 1_010) == .offer)
        #expect(held.delivery(in: UUID(), at: 1_010) == .offer)
        #expect(held.delivery(in: field, at: 1_000 + KeyboardHeldDictation.insertWindow + 1) == .offer)
        #expect(held.delivery(in: field, at: 1_000 + KeyboardResult.offerWindow + 1) == .expired)
    }

    @Test("Commands go stale after their window")
    func commandStaleness() {
        let command = KeyboardCommand(kind: .start, jobID: "j", sentAt: 1_000)
        #expect(!command.isStale(at: 1_005))
        #expect(command.isStale(at: 1_000 + KeyboardCommand.staleAfter + 1))
    }
}

@Suite("Keyboard Launch Request URLs")
struct KeyboardLaunchRequestTests {
    @Test("Every request round-trips through its afterword://keyboard URL")
    func roundTrip() throws {
        let requests: [KeyboardLaunchRequest] = [
            .setup,
            .home,
            .startSession(handoffID: nil, requestedAt: nil),
            .startSession(handoffID: "H-1", requestedAt: 1_700_000_000.25),
            .startRecording(jobID: "ABC-123", requestedAt: 1_700_000_000.5, style: .notes),
            .startRecording(jobID: "XYZ", requestedAt: nil, style: nil),
        ]
        for request in requests {
            let url = request.url
            #expect(url.scheme == "afterword" && url.host == "keyboard")
            #expect(KeyboardLaunchRequest(url: url) == request)
        }
        #expect(KeyboardLaunchRequest.setup.url.absoluteString == "afterword://keyboard/setup")
        #expect(KeyboardLaunchRequest.setup.opensPage && !KeyboardLaunchRequest.startSession(handoffID: nil, requestedAt: nil).opensPage)
    }

    @Test("Foreign, malformed, and job-less URLs are rejected; the share-import URL is not a keyboard request")
    func rejects() throws {
        for string in [
            "afterword://import-shared",
            "https://keyboard/setup",
            "afterword://keyboard/unknown",
            "afterword://keyboard/record",
            "afterword://keyboard/record?job=",
        ] {
            #expect(KeyboardLaunchRequest(url: try #require(URL(string: string))) == nil)
        }
        let style = try #require(URL(string: "afterword://keyboard/record?job=J&style=bogus"))
        #expect(KeyboardLaunchRequest(url: style) == .startRecording(jobID: "J", requestedAt: nil, style: nil))
    }

    @Test("A handoff link expires after the window, and one without a timestamp always has; page links never do")
    func expiry() {
        let request = KeyboardLaunchRequest.startRecording(jobID: "J", requestedAt: 1_000, style: .polished)
        #expect(!request.isHandoffExpired(at: 1_000 + KeyboardLaunchRequest.handoffWindow))
        #expect(request.isHandoffExpired(at: 1_000 + KeyboardLaunchRequest.handoffWindow + 0.01))
        #expect(KeyboardLaunchRequest.startSession(handoffID: "H", requestedAt: nil).isHandoffExpired(at: 0))
        #expect(KeyboardLaunchRequest.startRecording(jobID: "J", requestedAt: .nan, style: nil).isHandoffExpired(at: 0))
        #expect(!KeyboardLaunchRequest.setup.isHandoffExpired(at: 1_000_000))
    }
}

@Suite("Keyboard Memory Guard and Dictation Route Policy")
struct KeyboardDictationPolicyTests {
    private let mb = KeyboardMemoryGuard.megabyte

    @Test("Headroom below each phase's threshold is refused; zero is insufficient unless the Simulator allows it")
    func memoryGuard() {
        // On a device zero means the extension is at its jetsam limit.
        #expect(KeyboardMemoryGuard.evaluate(available: 0, phase: .coldCapture) == .insufficient(available: 0, required: 32 * mb))
        #expect(KeyboardMemoryGuard.evaluate(available: 0, phase: .transcription) == .insufficient(available: 0, required: 22 * mb))
        #expect(KeyboardMemoryGuard.evaluate(available: 0, phase: .coldCapture, allowZeroAsUnlimited: true) == .allowed)
        #expect(KeyboardMemoryGuard.evaluate(available: 1, phase: .coldCapture, allowZeroAsUnlimited: true) == .insufficient(available: 1, required: 32 * mb))
        #expect(KeyboardMemoryGuard.evaluate(available: 40 * mb, phase: .coldCapture) == .allowed)
        #expect(KeyboardMemoryGuard.evaluate(available: 30 * mb, phase: .coldCapture) == .insufficient(available: 30 * mb, required: 32 * mb))
        #expect(KeyboardMemoryGuard.evaluate(available: 30 * mb, phase: .warmCapture) == .allowed)
        #expect(KeyboardMemoryGuard.evaluate(available: 21 * mb, phase: .transcription) == .insufficient(available: 21 * mb, required: 22 * mb))
        #expect(KeyboardMemoryGuard.evaluate(available: 22 * mb, phase: .transcription) == .allowed)
        #expect(KeyboardMemoryGuard.requiredHeadroom(for: .coldCapture) > KeyboardMemoryGuard.requiredHeadroom(for: .warmCapture))
    }

    @Test("Route precedence: Full Access, then a live warm session, then in-keyboard, then the app")
    func route() {
        func resolve(
            access: Bool = true,
            mode: KeyboardCaptureMode = .automatic,
            supports: Bool = true,
            unavailable: Bool = false,
            warm: Bool = false,
            memory: KeyboardMemoryGuard.Decision = .allowed
        ) -> KeyboardDictationRoute {
            KeyboardDictationRoute.resolve(
                hasFullAccess: access,
                captureMode: mode,
                supportsInKeyboardCapture: supports,
                inKeyboardUnavailable: unavailable,
                isWarmSessionAvailable: warm,
                memory: memory
            )
        }
        let low = KeyboardMemoryGuard.Decision.insufficient(available: mb, required: 32 * mb)
        #expect(resolve(access: false, warm: true) == .needsFullAccess)
        #expect(resolve(warm: true, memory: low) == .warmSession)
        #expect(resolve() == .inKeyboard)
        #expect(resolve(memory: low) == .insufficientMemory)
        #expect(resolve(mode: .warmSessionOnly) == .openAppForWarmSession)
        #expect(resolve(supports: false) == .openAppForWarmSession)
        #expect(resolve(unavailable: true) == .openAppForWarmSession)
        #expect(resolve(mode: .warmSessionOnly, warm: true) == .warmSession)
    }

    @Test("In-keyboard Parakeet loads and transcribes only within the keyboard's memory budget")
    func parakeetBudget() {
        let mb = KeyboardParakeetBudget.megabyte
        #expect(KeyboardParakeetBudget.requiredLimit == 131 * mb)
        // A 6 GB iPhone's 131 MB limit with room to load; a 120 MB limit never loads.
        #expect(KeyboardParakeetBudget.allowsLoad(footprint: 60 * mb, available: 71 * mb))
        #expect(!KeyboardParakeetBudget.allowsLoad(footprint: 60 * mb, available: 60 * mb))
        #expect(!KeyboardParakeetBudget.allowsLoad(footprint: 30 * mb, available: 57 * mb))
        // The Simulator reports no limit.
        #expect(KeyboardParakeetBudget.allowsLoad(footprint: 60 * mb, available: 0))
        // Each second of audio needs half a megabyte more room.
        #expect(KeyboardParakeetBudget.transcribeHeadroom(audioSeconds: 10) == 29 * mb)
        #expect(KeyboardParakeetBudget.allowsTranscription(footprint: 100 * mb, available: 77 * mb, audioSeconds: 10))
        #expect(!KeyboardParakeetBudget.allowsTranscription(footprint: 100 * mb, available: 28 * mb, audioSeconds: 10))
        // Past the longest recording it never transcribes, even without a limit.
        #expect(!KeyboardParakeetBudget.allowsTranscription(footprint: 0, available: 0, audioSeconds: 91))
        #expect(KeyboardParakeetBudget.allowsTranscription(footprint: 0, available: 0, audioSeconds: 90))
    }

    @Test("Warm session durations map to seconds and labels")
    func durations() {
        #expect(WarmSessionDuration.off.seconds == nil)
        #expect(WarmSessionDuration.fiveMinutes.seconds == 300)
        #expect(WarmSessionDuration.fifteenMinutes.seconds == 900)
        #expect(WarmSessionDuration.oneHour.seconds == 3_600)
        #expect(WarmSessionDuration.allCases.map(\.shortLabel) == ["Off", "5m", "15m", "1h"])
    }
}

@Suite("Keyboard Field Matching and Handoff Authentication")
struct KeyboardHandoffTests {
    @Test("Only two known, equal fields match; nil never matches nil")
    func fieldMatching() {
        let field = UUID()
        #expect(KeyboardDocument.isSameField(started: field, current: field))
        #expect(!KeyboardDocument.isSameField(started: nil, current: nil))
        #expect(!KeyboardDocument.isSameField(started: field, current: nil))
        #expect(!KeyboardDocument.isSameField(started: nil, current: field))
        #expect(!KeyboardDocument.isSameField(started: field, current: UUID()))
        #expect(KeyboardDocument.autoInserts(isShown: true, started: field, current: field))
        #expect(!KeyboardDocument.autoInserts(isShown: false, started: field, current: field))
        #expect(!KeyboardDocument.autoInserts(isShown: true, started: nil, current: nil))
        let unnamed = KeyboardHeldDictation(text: "secret", document: nil, finishedAt: 1_000)
        #expect(unnamed.delivery(in: nil, at: 1_001) == .offer)
        #expect(unnamed.delivery(in: field, at: 1_001) == .offer)
    }

    @Test("A registered handoff is accepted once; replays, mismatches, and missing intents are refused")
    func singleUse() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let field = UUID()
        #expect(bridge.consumeHandoff(id: "job-1", kind: .startRecording, requestedAt: 1_000, at: 1_000) == .missing)
        #expect(bridge.consumeHandoff(id: nil, kind: .startSession, requestedAt: 1_000, at: 1_000) == .missing)
        #expect(bridge.consumeHandoff(id: "../x", kind: .startSession, requestedAt: 1_000, at: 1_000) == .missing)

        let intent = KeyboardHandoffIntent(id: "job-1", kind: .startRecording, createdAt: 1_000, document: field)
        #expect(bridge.registerHandoff(intent))
        // A forged link for another job, or the wrong kind, neither matches nor consumes it.
        #expect(bridge.consumeHandoff(id: "forged", kind: .startRecording, requestedAt: 1_000, at: 1_001) == .missing)
        #expect(bridge.consumeHandoff(id: "job-1", kind: .startSession, requestedAt: 1_000, at: 1_001) == .mismatched)
        #expect(bridge.pendingHandoff(id: "job-1") == intent)

        #expect(bridge.consumeHandoff(id: "job-1", kind: .startRecording, requestedAt: 1_000, at: 1_001) == .accepted(intent))
        #expect(bridge.pendingHandoff(id: "job-1") == nil)
        #expect(bridge.consumeHandoff(id: "job-1", kind: .startRecording, requestedAt: 1_000, at: 1_002) == .replayed)
        // Re-registering a used id (a replayed file) is still refused.
        bridge.registerHandoff(intent)
        #expect(bridge.consumeHandoff(id: "job-1", kind: .startRecording, requestedAt: 1_000, at: 1_002) == .replayed)
    }

    @Test("Consuming one handoff never touches another registered at the same time")
    func perIDHandoffs() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date().timeIntervalSince1970
        let first = KeyboardHandoffIntent(id: "A", kind: .startRecording, createdAt: now, document: nil)
        let second = KeyboardHandoffIntent(id: "B", kind: .startRecording, createdAt: now, document: nil)
        #expect(bridge.registerHandoff(first) && bridge.registerHandoff(second))
        #expect(bridge.consumeHandoff(id: "A", kind: .startRecording, requestedAt: now, at: now) == .accepted(first))
        #expect(bridge.pendingHandoff(id: "B") == second)
        #expect(bridge.consumeHandoff(id: "B", kind: .startRecording, requestedAt: now, at: now) == .accepted(second))
    }

    @Test("The link's timestamp is always checked: missing, malformed, stale, and future-dated links are refused")
    func linkTimestamps() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let intent = KeyboardHandoffIntent(id: "T", kind: .startSession, createdAt: 1_000, document: nil)
        bridge.registerHandoff(intent, at: Date(timeIntervalSince1970: 1_000))
        #expect(bridge.consumeHandoff(id: "T", kind: .startSession, requestedAt: nil, at: 1_001) == .badTimestamp)
        #expect(bridge.consumeHandoff(id: "T", kind: .startSession, requestedAt: .nan, at: 1_001) == .badTimestamp)
        #expect(bridge.consumeHandoff(id: "T", kind: .startSession, requestedAt: 1_000, at: 1_000 + KeyboardLaunchRequest.handoffWindow + 1) == .expired)
        #expect(bridge.consumeHandoff(id: "T", kind: .startSession, requestedAt: 1_010, at: 1_000) == .futureDated)
        // None of those consumed the intent; a link whose time disagrees with it is refused.
        #expect(bridge.pendingHandoff(id: "T") == intent)
        #expect(bridge.consumeHandoff(id: "T", kind: .startSession, requestedAt: 1_007, at: 1_008) == .mismatched)
        let malformed = try #require(URL(string: "afterword://keyboard/start?id=Q&ts=yesterday"))
        #expect(KeyboardLaunchRequest(url: malformed)?.requestedAt == nil)
    }

    @Test("Expired and future-dated intents are refused")
    func freshness() throws {
        let stale = KeyboardHandoffIntent(id: "old", kind: .startSession, createdAt: 1_000, document: nil)
        #expect(stale.verify(id: "old", kind: .startSession, at: 1_000 + KeyboardHandoffIntent.maxAge + 0.5) == .expired)
        let future = KeyboardHandoffIntent(id: "future", kind: .startSession, createdAt: 2_000, document: nil)
        #expect(future.verify(id: "future", kind: .startSession, at: 2_000 - KeyboardHandoffIntent.maxFutureSkew - 0.5) == .futureDated)
        let fresh = KeyboardHandoffIntent(id: "skew", kind: .startSession, createdAt: 3_004, document: nil)
        #expect(fresh.verify(id: "skew", kind: .startSession, at: 3_000) == .accepted(fresh))
        #expect(fresh.verify(id: "skew", kind: .startSession, at: 3_004 + KeyboardHandoffIntent.maxAge) == .accepted(fresh))
    }

    @Test("Handoff files are owner-only and old ones are pruned")
    func privateFile() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        bridge.registerHandoff(KeyboardHandoffIntent(id: "p", kind: .startSession, createdAt: 1, document: nil))
        let path = try #require(bridge.handoffURL(for: "p")).path
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3_600)], ofItemAtPath: path)
        bridge.registerHandoff(KeyboardHandoffIntent(id: "q", kind: .startSession, createdAt: 2, document: nil))
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("Start links carry their handoff id; page links need none")
    func linkHandoff() throws {
        let start = KeyboardLaunchRequest.startSession(handoffID: "H", requestedAt: 5)
        let parsed = try #require(KeyboardLaunchRequest(url: start.url))
        #expect(parsed.handoff?.id == "H" && parsed.handoff?.kind == .startSession)
        let record = KeyboardLaunchRequest.startRecording(jobID: "J", requestedAt: nil, style: nil)
        #expect(record.handoff?.id == "J" && record.handoff?.kind == .startRecording)
        #expect(KeyboardLaunchRequest.setup.handoff == nil && KeyboardLaunchRequest.home.handoff == nil)
        let startURL = try #require(URL(string: "afterword://keyboard/start"))
        let unsigned = try #require(KeyboardLaunchRequest(url: startURL))
        #expect(unsigned.handoff?.id == nil)
    }
}

@Suite("Keyboard Bridge IPC Queue, Claims, and Observers")
struct KeyboardBridgeIPCTests {
    @Test("Commands queue up (newest eight kept) and are read after a cursor")
    func commandQueue() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let start = bridge.send(.start, jobID: "A", sentAt: 1)
        let stop = bridge.send(.stop, jobID: "A", sentAt: 2)
        #expect(bridge.commands(after: nil) == [start, stop])
        #expect(bridge.commands(after: start.id) == [stop])
        #expect(bridge.commands(after: stop.id).isEmpty)
        #expect(bridge.latestCommand() == stop)
        var sent: [KeyboardCommand] = []
        for index in 0..<12 { sent.append(bridge.send(.start, jobID: "J\(index)", sentAt: TimeInterval(10 + index))) }
        #expect(bridge.commandQueue() == Array(sent.suffix(KeyboardBridge.commandQueueLimit)))
        // A cursor that fell out of the queue reads everything still queued.
        #expect(bridge.commands(after: start.id).count == KeyboardBridge.commandQueueLimit)
    }

    @Test("A single command written by an older build still reads")
    func legacyCommand() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let legacy = KeyboardCommand(kind: .start, jobID: "old", sentAt: 3)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(legacy).write(to: bridge.url(for: .command))
        #expect(bridge.latestCommand() == legacy)
        let next = bridge.send(.stop, jobID: "old", sentAt: 4)
        #expect(bridge.commandQueue() == [legacy, next])
    }

    @Test("Result claims are exclusive across bridge instances (separate processes) and refuse path ids")
    func exclusiveClaims() throws {
        let (first, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let second = KeyboardBridge(directory: directory)
        let result = KeyboardResult(jobID: "j", text: "Hello.", style: .polished, source: .warmSession, finishedAt: Date().timeIntervalSince1970)
        first.publishResult(result)
        let winners = [first, second, first, second].filter { $0.claimResult(result.id) }
        #expect(winners.count == 1)
        #expect(first.isResultClaimed(result.id) && second.isResultClaimed(result.id))
        #expect(second.pendingResult() == nil)
        #expect(!first.claimResult("../escape"))
        #expect(!first.claimResult(""))
        #expect(first.claimURL(for: "a/b") == nil)
    }

    @Test("Concurrent claimers of one result produce exactly one winner")
    func concurrentClaims() async throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bridges = (0..<8).map { _ in KeyboardBridge(directory: directory) }
        let id = UUID().uuidString
        let wins = await withTaskGroup(of: Bool.self) { group in
            for target in bridges { group.addTask { target.claimResult(id) } }
            var count = 0
            for await won in group where won { count += 1 }
            return count
        }
        #expect(wins == 1)
        #expect(bridge.isResultClaimed(id))
    }

    @Test("Old claims are pruned when a new one is made")
    func pruning() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(bridge.claimResult("old"))
        let old = try #require(bridge.claimURL(for: "old"))
        let stale = Date().addingTimeInterval(-(KeyboardResult.offerWindow + 120))
        try FileManager.default.setAttributes([.modificationDate: stale], ofItemAtPath: old.path)
        #expect(bridge.claimResult("new"))
        #expect(!FileManager.default.fileExists(atPath: old.path))
    }

    #if os(iOS) || os(macOS)
    @Test("Signal observers register by token and unregister on deinit")
    func observerRegistry() {
        let before = SignalObserverRegistry.count
        var observer: KeyboardBridgeSignalObserver? = KeyboardBridgeSignalObserver(.preferences) {}
        #expect(SignalObserverRegistry.count == before + 1)
        #expect(observer?.signal == .preferences)
        observer = nil
        #expect(SignalObserverRegistry.count == before)
        // A notification arriving after deinit finds no handler and is ignored.
        KeyboardBridgeSignal.preferences.post()
    }
    #endif
}

@Suite("Warm Dictation Session Policy")
struct WarmDictationPolicyTests {
    @Test("Recordings stop at the 600 s cap: transcribed when speech was heard, discarded when silent")
    func recordingCap() {
        #expect(WarmDictationPolicy.maxRecordingDuration == 600)
        #expect(WarmDictationPolicy.capAction(elapsed: 599.9, loudestPeak: 0.5) == .keepRecording)
        #expect(WarmDictationPolicy.capAction(elapsed: 600, loudestPeak: 0.5) == .finish)
        #expect(WarmDictationPolicy.capAction(elapsed: 3_600, loudestPeak: 0.00099) == .cancelSilent)
        #expect(WarmDictationPolicy.capAction(elapsed: 3_600, loudestPeak: 0.001) == .finish)
        #expect(!WarmDictationPolicy.isSilent(loudestPeak: 0.003))
    }

    @Test("The chosen engine is checked before recording, with no silent substitution")
    func engineChecks() {
        #expect(WarmDictationPolicy.engineProblem(.appleSpeech, supportsAppleSpeech: false, parakeetVariant: "v3", installedParakeetVariants: ["v3"])
            == "Apple Speech dictation needs iOS 26; choose Parakeet in Keyboard Settings")
        #expect(WarmDictationPolicy.engineProblem(.appleSpeech, supportsAppleSpeech: true, parakeetVariant: "v3", installedParakeetVariants: []) == nil)
        #expect(WarmDictationPolicy.engineProblem(.parakeet, supportsAppleSpeech: true, parakeetVariant: "v3", installedParakeetVariants: ["v2"])
            == "Download a Parakeet model in Settings first")
        #expect(WarmDictationPolicy.engineProblem(.parakeet, supportsAppleSpeech: false, parakeetVariant: "v3", installedParakeetVariants: ["v3"]) == nil)
        // Cohere Nano is its own model: an installed Parakeet never stands in for it.
        #expect(WarmDictationPolicy.engineProblem(.cohereNano, supportsAppleSpeech: true, parakeetVariant: "v3", installedParakeetVariants: ["v3"], cohereNanoInstalled: false)
            == "Download Cohere Nano in Keyboard Settings first")
        #expect(WarmDictationPolicy.engineProblem(.cohereNano, supportsAppleSpeech: false, parakeetVariant: "v3", installedParakeetVariants: [], cohereNanoInstalled: true) == nil)
    }

    @Test("A second job never fails or replaces the one under way")
    func startRaces() {
        #expect(WarmDictationPolicy.startDecision(activeJobID: nil, requestedJobID: "A", isTranscribing: false) == .begin)
        #expect(WarmDictationPolicy.startDecision(activeJobID: "A", requestedJobID: "A", isTranscribing: false) == .alreadyRunning)
        #expect(WarmDictationPolicy.startDecision(activeJobID: "A", requestedJobID: "B", isTranscribing: false) == .busy)
        #expect(WarmDictationPolicy.startDecision(activeJobID: nil, requestedJobID: "B", isTranscribing: true) == .busy)
    }

    @Test("Interruptions transcribe a recording and let a transcription finish")
    func interruptions() {
        #expect(WarmDictationPolicy.interruptionAction(for: .recording) == .finishAndTranscribe)
        #expect(WarmDictationPolicy.interruptionAction(for: .transcribing) == .releaseMicrophone)
        #expect(WarmDictationPolicy.interruptionAction(for: .ready) == .stopSession)
        #expect(WarmDictationPolicy.interruptionAction(for: .starting) == .stopSession)
    }

    @Test("Route changes re-install the tap, or close the session when input disappears")
    func configurationChanges() {
        #expect(WarmDictationPolicy.configurationChangeAction(state: .ready, hasInput: true) == .reinstallTap)
        #expect(WarmDictationPolicy.configurationChangeAction(state: .recording, hasInput: true) == .finishThenReinstall)
        #expect(WarmDictationPolicy.configurationChangeAction(state: .ready, hasInput: false) == .stopSession)
        #expect(WarmDictationPolicy.configurationChangeAction(state: .recording, hasInput: false) == .finishThenStop)
        // Losing the input mid-transcription never cancels the audio already captured.
        #expect(WarmDictationPolicy.configurationChangeAction(state: .transcribing, hasInput: false) == .releaseMicrophone)
        #expect(WarmDictationPolicy.configurationChangeAction(state: .transcribing, hasInput: true) == .reinstallTap)
    }

    @Test("A second dictation's failure never shows while another is under way")
    func secondJobFailure() {
        #expect(WarmDictationPolicy.mayReportFailure(forJob: "B", activeJobID: nil))
        #expect(WarmDictationPolicy.mayReportFailure(forJob: "A", activeJobID: "A"))
        #expect(!WarmDictationPolicy.mayReportFailure(forJob: "B", activeJobID: "A"))
        #expect(!WarmDictationPolicy.mayReportFailure(forJob: nil, activeJobID: "A"))
    }

    @Test("Only the capture page's own https main frame gets the microphone")
    func capturePageOrigin() {
        let host = KeyboardCapturePagePolicy.host
        #expect(KeyboardCapturePagePolicy.grantsMicrophone(scheme: "https", host: host, port: 0, isMainFrame: true, isMicrophone: true))
        #expect(!KeyboardCapturePagePolicy.grantsMicrophone(scheme: "http", host: host, port: 0, isMainFrame: true, isMicrophone: true))
        #expect(!KeyboardCapturePagePolicy.grantsMicrophone(scheme: "https", host: host, port: 8443, isMainFrame: true, isMicrophone: true))
        #expect(!KeyboardCapturePagePolicy.grantsMicrophone(scheme: "https", host: "evil.example", port: 0, isMainFrame: true, isMicrophone: true))
        #expect(!KeyboardCapturePagePolicy.grantsMicrophone(scheme: "https", host: host, port: 0, isMainFrame: false, isMicrophone: true))
        #expect(!KeyboardCapturePagePolicy.grantsMicrophone(scheme: "https", host: host, port: 0, isMainFrame: true, isMicrophone: false))
    }

    @Test("The audio session is never deactivated under a recording or playback")
    func audioSessionOwnership() {
        #expect(WarmDictationPolicy.mayDeactivateAudioSession(isRecordingLibraryAudio: false, isPlayingLibraryAudio: false))
        #expect(!WarmDictationPolicy.mayDeactivateAudioSession(isRecordingLibraryAudio: true, isPlayingLibraryAudio: false))
        #expect(!WarmDictationPolicy.mayDeactivateAudioSession(isRecordingLibraryAudio: false, isPlayingLibraryAudio: true))
    }

    @Test("A sandbox job finishes only after it was seen under way")
    func sandboxProgress() {
        var progress = WarmJobProgress()
        #expect(progress.observe(.ready) == nil)
        #expect(progress.observe(.offline) == nil)
        #expect(progress.observe(.recording) == nil)
        #expect(progress.observe(.transcribing) == nil)
        #expect(progress.observe(.ready) == .finished)
        var failing = WarmJobProgress()
        #expect(failing.observe(.failed) == .failed)
    }

    @Test("Commands and results carry the originating field; older files without it still decode")
    func documentFields() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let field = UUID()
        let command = bridge.send(.start, jobID: "A", sentAt: 1, document: field)
        #expect(bridge.latestCommand()?.document == field && command.document == field)
        let result = KeyboardResult(jobID: "A", text: "Hi.", style: .polished, source: .warmSession, finishedAt: 2, document: field)
        bridge.publishResult(result)
        #expect(bridge.latestResult()?.document == field)
        let legacy = #"{"id":"r","jobID":"j","text":"t","style":"polished","source":"warmSession","finishedAt":1}"#
        let decoded = try JSONDecoder().decode(KeyboardResult.self, from: Data(legacy.utf8))
        #expect(decoded.document == nil)
    }
}

@Suite("Keyboard Preferences Edits and Replacement Limits")
struct KeyboardPreferencesEditTests {
    @Test("Targeted edits through the bridge never resurrect a word another side deleted")
    func targetedEdits() throws {
        let (app, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let keyboard = KeyboardBridge(directory: directory)
        app.setPreferences(KeyboardPreferences(vocabulary: DictationVocabulary(terms: ["Afterword", "kubectl"])))
        // Settings deletes a word while the keyboard adds one: both land.
        app.updatePreferences { $0.removeTerms(["KUBECTL"]) }
        keyboard.updatePreferences { $0.addTerm("iPhone") }
        let stored = app.updatePreferences { $0.style = .notes }
        #expect(stored.vocabulary.terms == ["Afterword", "iPhone"])
        #expect(stored.style == .notes)

        var preferences = KeyboardPreferences()
        let addedTerms = [preferences.addTerm("  Afterword "), preferences.addTerm("afterword"), preferences.addTerm("   ")]
        #expect(addedTerms == [true, false, false])
        #expect(preferences.vocabulary.terms == ["Afterword"])
        let rule = DictationReplacement(from: "ai", to: "AI")
        let long = DictationReplacement(from: "one two three four five six seven eight nine", to: "x")
        let addedRules = [preferences.addReplacement(rule), preferences.addReplacement(rule), preferences.addReplacement(long)]
        #expect(addedRules == [true, false, false])
        preferences.removeReplacements(ids: [rule.id])
        #expect(preferences.vocabulary.replacements.isEmpty)
    }

    @Test("Concurrent read-modify-writes from two processes' bridges lose nothing (file lock)")
    func crossProcessLock() async throws {
        let (app, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let keyboard = KeyboardBridge(directory: directory)
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<40 {
                let target = index.isMultiple(of: 2) ? app : keyboard
                group.addTask { target.updatePreferences { $0.addTerm("term\(index)") } }
                group.addTask { target.send(.start, jobID: "job\(index)") }
            }
        }
        #expect(Set(app.preferences.vocabulary.terms).count == 40)
        #expect(app.commandQueue().count == KeyboardBridge.commandQueueLimit)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent(KeyboardBridge.lockFileName).path))
    }

    @Test("A replacement longer than eight words is flagged and never used")
    func replacementLimit() {
        let long = DictationReplacement(from: "one two three four five six seven eight nine", to: "x")
        #expect(long.isTooLong)
        #expect(DictationVocabulary(replacements: [long]).usableReplacements.isEmpty)
        let eight = DictationReplacement(from: "one two three four five six seven eight", to: "x")
        #expect(!eight.isTooLong)
        #expect(DictationVocabulary.maxReplacementWords == 8)
    }

    @Test("When the cross-process lock file cannot be opened, exclusive bridge operations fail closed without unlocked writes")
    func lockFailureFailsClosed() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        bridge.setPreferences(KeyboardPreferences(vocabulary: DictationVocabulary(terms: ["KeepMe"])))

        // Replace `.bridge.lock` with a directory so `open(..., O_RDWR)` fails with EISDIR.
        let lockURL = directory.appendingPathComponent(KeyboardBridge.lockFileName)
        try? FileManager.default.removeItem(at: lockURL)
        try FileManager.default.createDirectory(at: lockURL, withIntermediateDirectories: true)

        let returned = bridge.updatePreferences { $0.addTerm("ShouldNotWrite") }
        #expect(returned.vocabulary.terms == ["KeepMe"])
        #expect(bridge.preferences.vocabulary.terms == ["KeepMe"])

        _ = bridge.send(.start, jobID: "blocked-job")
        #expect(bridge.commandQueue().isEmpty)

        let intent = KeyboardHandoffIntent(id: "blocked-handoff", kind: .startRecording, createdAt: 100, document: nil)
        #expect(!bridge.registerHandoff(intent, at: Date(timeIntervalSince1970: 100)))
        #expect(bridge.pendingHandoff(id: "blocked-handoff") == nil)
        #expect(bridge.consumeHandoff(id: "blocked-handoff", kind: .startRecording, requestedAt: 100, at: 100) == .missing)
    }
}

@Suite("Keyboard Pending Recording and Diagnostics Lines")
struct KeyboardPendingRecordingTests {
    @Test("Pending recordings are kept beside each other, oldest first, and only its own id clears one")
    func bridgeRoundTrip() throws {
        let (writer, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reader = KeyboardBridge(directory: directory)
        #expect(reader.pendingRecordings.isEmpty)

        let newer = KeyboardPendingRecording(
            id: "b", fileName: "afterword-dictation-b.wav", place: .appGroup, document: nil, style: .verbatim,
            blocksCleanup: true, seconds: 2, recordedAt: 200, attempts: 2, reported: true
        )
        #expect(writer.savePendingRecording(newer))
        #expect(reader.pendingRecordings == [newer])
        var older = KeyboardPendingRecording(id: "a", fileName: "afterword-keyboard-a.wav", document: UUID(), style: .clean, seconds: 4.2, recordedAt: 100)
        #expect(writer.savePendingRecording(older))
        #expect(reader.pendingRecordings == [older, newer])

        // Saved again, it's updated in place.
        older.attempts = 2
        #expect(reader.savePendingRecording(older))
        #expect(writer.pendingRecordings == [older, newer])

        #expect(!reader.clearPendingRecording(id: "c"))
        #expect(reader.clearPendingRecording(id: "a"))
        #expect(writer.pendingRecordings == [newer])
        #expect(reader.clearPendingRecording(id: "b"))
        #expect(writer.pendingRecordings.isEmpty)
        #expect(!reader.clearPendingRecording(id: "b"))
    }

    @Test("The single record an older build wrote still loads, in the keyboard's folder, and stays beside a new one")
    func olderSingleRecordLoads() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let field = UUID()
        let written = """
        {"attempts":1,"document":"\(field.uuidString)","fileName":"afterword-keyboard-a.wav","id":"a","recordedAt":100,"reported":true,"seconds":4.2,"style":"clean"}
        """
        try Data(written.utf8).write(to: directory.appendingPathComponent("pending-recording.json"))
        // Its field's rules weren't noted, so it's left as heard.
        let older = KeyboardPendingRecording(
            id: "a", fileName: "afterword-keyboard-a.wav", place: .keyboard, document: field, style: .clean,
            blocksCleanup: true, seconds: 4.2, recordedAt: 100, attempts: 1, reported: true
        )
        #expect(bridge.pendingRecordings == [older])
        let newer = KeyboardPendingRecording(id: "b", fileName: "afterword-keyboard-b.wav", document: nil, style: .clean, seconds: 1, recordedAt: 200)
        bridge.savePendingRecording(newer)
        #expect(bridge.pendingRecordings == [older, newer])
    }

    @Test("Retried until expired or tried too often; only a fresh, interrupted first attempt types itself in")
    func dispositionAndInsertion() {
        let field = UUID()
        var recording = KeyboardPendingRecording(fileName: "x.wav", document: field, style: .polished, seconds: 3, recordedAt: 1_000)
        #expect(recording.disposition(at: 1_000) == .retry)
        #expect(recording.disposition(at: 1_000 + KeyboardPendingRecording.keptFor + 1) == .discard)

        // iOS ended the keyboard mid-transcription moments ago: the next keyboard may type it in.
        #expect(recording.insertDocument(at: 1_030) == field)
        // Too old to type in unasked: offered instead.
        #expect(recording.insertDocument(at: 1_000 + KeyboardPendingRecording.insertsWithin + 1) == nil)

        // An attempt finished without text (the keyboard said so): offered, never typed in, since
        // the person may have said it again.
        recording.reported = true
        #expect(recording.insertDocument(at: 1_010) == nil)
        #expect(recording.disposition(at: 1_010) == .retry)
        // Each attempt counts as it starts (the first as the dictation stops): one that ends the
        // keyboard every time is tried three times, then deleted unheard.
        #expect(KeyboardPendingRecording(fileName: "y.wav", document: nil, style: .clean, seconds: 1).attempts == 1)
        recording.attempts = KeyboardPendingRecording.maxAttempts
        #expect(recording.disposition(at: 1_010) == .discard)
    }

    @Test("Diagnostics lines keep field order, skip nil values, and quote values with spaces")
    func diagnosticsLine() {
        let line = KeyboardDiagnosticsLine.render("dictation:", [
            "engine": "cohere-nano",
            "result": "text",
            "fallback": nil,
            "reason": "still loading",
            "audio": KeyboardDiagnosticsLine.seconds(2.345, places: 1),
            "footprintMB": KeyboardDiagnosticsLine.megabytes(83_361_792),
        ])
        #expect(line == "dictation: engine=cohere-nano result=text reason=\"still loading\" audio=2.3s footprintMB=79.5")
        #expect(KeyboardDiagnosticsLine.render("x", ["empty": "", "quote": "a\"b"]) == "x empty=\"\" quote=a'b")
    }
}

@Suite("Keyboard Bridge Pending-Recording Lock, Last Dictation Status, and Host Cleanup Tier")
struct KeyboardBridgeHardeningTests {
    /// A flag and counters shared by the two "processes" below.
    private final class RaceLog: Sendable {
        let state = Mutex((writerDone: false, lost: [String](), cleared: 0))
    }

    @Test("Saving and clearing pending recordings at the same moment never lose one across processes (file lock)")
    func pendingRecordingCrossProcessLock() throws {
        let (writer, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Two bridges on one folder, each with its own in-process lock: only `flock` serializes them.
        let clearer = KeyboardBridge(directory: directory)
        let log = RaceLog()
        @Sendable func recording(_ id: String) -> KeyboardPendingRecording {
            KeyboardPendingRecording(id: id, fileName: "afterword-keyboard-\(id).wav", document: nil, style: .clean, seconds: 1, recordedAt: 100)
        }
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            // A keyboard saves "new-i" right behind "old-i", which another keyboard clears meanwhile.
            for index in 0..<300 {
                writer.savePendingRecording(recording("old-\(index)"))
                writer.savePendingRecording(recording("new-\(index)"))
                if !writer.pendingRecordings.contains(where: { $0.id == "new-\(index)" }) {
                    log.state.withLock { $0.lost.append("new-\(index)") }
                }
                if index > 0 { writer.clearPendingRecording(id: "new-\(index - 1)") }
            }
            log.state.withLock { $0.writerDone = true }
        }
        DispatchQueue.global().async(group: group) {
            // Another keyboard keeps clearing the older recording it just transcribed.
            while !log.state.withLock({ $0.writerDone }) {
                for id in clearer.pendingRecordings.map(\.id) where id.hasPrefix("old-") && clearer.clearPendingRecording(id: id) {
                    log.state.withLock { $0.cleared += 1 }
                }
            }
        }
        group.wait()
        let lost = log.state.withLock { $0.lost }
        #expect(lost.isEmpty, "Clearing one recording lost another: \(lost.prefix(5))")
        #expect(writer.pendingRecordings.contains { $0.id == "new-299" })
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent(KeyboardBridge.lockFileName).path))
    }

    @Test("When the lock file cannot be opened, pending-recording writes and clears fail closed")
    func pendingRecordingLockFailure() throws {
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let kept = KeyboardPendingRecording(id: "kept", fileName: "k.wav", document: nil, style: .clean, seconds: 1, recordedAt: 100)
        bridge.savePendingRecording(kept)
        let lockURL = directory.appendingPathComponent(KeyboardBridge.lockFileName)
        try? FileManager.default.removeItem(at: lockURL)
        try FileManager.default.createDirectory(at: lockURL, withIntermediateDirectories: true)

        #expect(!bridge.savePendingRecording(KeyboardPendingRecording(id: "unlocked", fileName: "u.wav", document: nil, style: .clean, seconds: 1, recordedAt: 200)))
        #expect(bridge.pendingRecordings == [kept])
        #expect(!bridge.clearPendingRecording(id: "kept"))
        #expect(bridge.pendingRecordings == [kept])
    }

    @Test("The last dictation status round-trips through the bridge and never carries transcript text")
    func lastDictationStatusRoundTrip() throws {
        let (app, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        let keyboard = KeyboardBridge(directory: directory)
        #expect(app.lastDictationStatus == nil)

        let status = KeyboardLastDictationStatus(
            engineID: CohereModelCatalog.engineID,
            engineLabel: "Cohere Nano",
            fallbackReason: nil,
            stopToFieldMs: 280,
            at: 1_000
        )
        keyboard.recordLastDictationStatus(status)
        #expect(app.lastDictationStatus == status)
        let attributes = try FileManager.default.attributesOfItem(atPath: app.url(for: .lastDictation).path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(KeyboardBridge.File.lastDictation.rawValue == "last-dictation.json")

        let fallback = KeyboardLastDictationStatus(engineID: "apple-speech", engineLabel: "Apple Speech", fallbackReason: "model loading", at: 2_000)
        keyboard.recordLastDictationStatus(fallback)
        #expect(app.lastDictationStatus == fallback)
        #expect(app.lastDictationStatus?.stopToFieldMs == nil)

        // Exactly these keys, so no transcript field can ride along.
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(status)) as? [String: Any])
        #expect(Set(object.keys) == ["engineID", "engineLabel", "stopToFieldMs", "at"])
        let full = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(fallback)) as? [String: Any])
        #expect(Set(full.keys) == ["engineID", "engineLabel", "fallbackReason", "at"])
    }

    @Test("Last dictation status caps labels, clamps timings, and decodes tolerantly")
    func lastDictationStatusSanitizing() throws {
        let long = String(repeating: "x", count: 500)
        let status = KeyboardLastDictationStatus(
            engineID: "parakeet",
            engineLabel: "Parakeet\nV2",
            fallbackReason: "  line one\nline two  ",
            stopToFieldMs: -40,
            at: 5
        )
        #expect(status.engineLabel == "Parakeet V2")
        #expect(status.fallbackReason == "line one line two")
        #expect(status.stopToFieldMs == 0)
        let capped = KeyboardLastDictationStatus(engineID: long, engineLabel: long, fallbackReason: long)
        #expect(capped.engineID.count == KeyboardLastDictationStatus.maxLabelLength)
        #expect(capped.engineLabel.count == KeyboardLastDictationStatus.maxLabelLength)
        #expect(capped.fallbackReason?.count == KeyboardLastDictationStatus.maxLabelLength)
        #expect(KeyboardLastDictationStatus(engineID: "a", engineLabel: "A", fallbackReason: "   ").fallbackReason == nil)

        let decoded = try JSONDecoder().decode(
            KeyboardLastDictationStatus.self,
            from: Data(#"{"engineID":"apple-speech","stopToFieldMs":"fast","fallbackReason":7,"at":12.5}"#.utf8)
        )
        #expect(decoded == KeyboardLastDictationStatus(engineID: "apple-speech", engineLabel: "apple-speech", at: 12.5))
        let hostile = try JSONDecoder().decode(
            KeyboardLastDictationStatus.self,
            from: Data("{\"engineID\":\"x\",\"engineLabel\":\"\(long)\",\"fallbackReason\":\"\(long)\",\"at\":1}".utf8)
        )
        #expect(hostile.engineLabel.count == KeyboardLastDictationStatus.maxLabelLength)
        #expect(hostile.fallbackReason?.count == KeyboardLastDictationStatus.maxLabelLength)
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(KeyboardLastDictationStatus.self, from: Data(#"{"engineLabel":"No ID"}"#.utf8))
        }

        // A corrupt file reads as no status.
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: bridge.url(for: .lastDictation))
        #expect(bridge.lastDictationStatus == nil)
    }

    @Test("Keyboard defaults to Automatic and preserves saved cleanup settings")
    func hostCleanupTier() throws {
        #expect(KeyboardPreferences().style == .clean)
        #expect(KeyboardPreferences().hostCleanupTier == .automatic)
        #expect(KeyboardPreferences.default.hostCleanupTier == .automatic)
        #expect(KeyboardPreferences.default.hostCloudModel == .gemini35FlashLite)
        var preferences = KeyboardPreferences(style: .casual, hostCleanupTier: .foundationModels)
        #expect(preferences.hostCleanupTier == .foundationModels)
        preferences.hostCleanupTier = .anthropicCloud
        preferences.hostCloudModel = .sonnet55
        let decoded = try JSONDecoder().decode(KeyboardPreferences.self, from: JSONEncoder().encode(preferences))
        #expect(decoded == preferences)

        let missing = try JSONDecoder().decode(KeyboardPreferences.self, from: Data(#"{"style":"casual"}"#.utf8))
        #expect(missing.hostCleanupTier == .automatic)
        #expect(missing.hostCloudModel == .gemini35FlashLite)
        let unknown = try JSONDecoder().decode(KeyboardPreferences.self, from: Data(#"{"hostCleanupTier":"future_tier","haptics":false}"#.utf8))
        #expect(unknown.hostCleanupTier == .localTagger)
        #expect(unknown.haptics == false)

        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(KeyboardPreferences())) as? [String: Any])
        #expect(object["hostCleanupTier"] as? String == "automatic")
        #expect(object["style"] as? String == "clean")

        // Bridge updates keep it.
        let (bridge, directory) = try makeBridge()
        defer { try? FileManager.default.removeItem(at: directory) }
        bridge.updatePreferences { $0.hostCleanupTier = .localLLM }
        bridge.updatePreferences { $0.addTerm("Afterword") }
        #expect(bridge.preferences.hostCleanupTier == .localLLM)
        #expect(bridge.preferences.vocabulary.terms == ["Afterword"])
    }
}
