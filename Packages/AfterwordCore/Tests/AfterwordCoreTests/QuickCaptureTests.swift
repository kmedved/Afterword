import AfterwordCore
import Foundation
import Testing

struct QuickCaptureTests {
    @Test func urlParsingRecognizesSupportedActionsAndRejectsUnknowns() {
        #expect(WatchQuickCaptureURL.parse(WatchQuickCaptureURL.recordURL) == .startRecording)
        #expect(WatchQuickCaptureURL.parse(URL(string: "afterword-watch://start")!) == .startRecording)
        #expect(WatchQuickCaptureURL.parse(URL(string: "AFTERWORD-WATCH://RECORD?source=complication")!) == .startRecording)
        #expect(WatchQuickCaptureURL.parse(WatchQuickCaptureURL.stopURL) == .stopRecording)
        #expect(WatchQuickCaptureURL.parse(WatchQuickCaptureURL.toggleURL) == .toggleRecording)
        #expect(WatchQuickCaptureURL.parse(WatchQuickCaptureURL.outboxURL) == .openOutbox)

        #expect(WatchQuickCaptureURL.parse(URL(string: "afterword://record")!) == nil)
        #expect(WatchQuickCaptureURL.parse(URL(string: "https://example.com/record")!) == nil)
        #expect(WatchQuickCaptureURL.parse(URL(string: "afterword-watch://unknown")!) == nil)
        #expect(WatchQuickCaptureURL.parse(URL(string: "afterword-watch://")!) == nil)
    }

    @Test func phoneLinksRecordAndLeaveTheAppsOtherLinksAlone() throws {
        #expect(PhoneQuickCaptureURL.parse(PhoneQuickCaptureURL.recordURL) == .startRecording)
        #expect(PhoneQuickCaptureURL.parse(try #require(URL(string: "AFTERWORD://Record?from=lock-screen"))) == .startRecording)
        #expect(PhoneQuickCaptureURL.parse(try #require(URL(string: "afterword://toggle"))) == .toggleRecording)
        #expect(PhoneQuickCaptureURL.parse(try #require(URL(string: "afterword://stop"))) == .stopRecording)

        // The keyboard's own `/record` link needs its single-use handoff, so it must never start a recording here.
        let keyboard = KeyboardLaunchRequest.startRecording(jobID: "J", requestedAt: 1, style: nil).url
        #expect(PhoneQuickCaptureURL.parse(keyboard) == nil)
        #expect(KeyboardLaunchRequest(url: PhoneQuickCaptureURL.recordURL) == nil)
        for other in ["afterword://import-shared", "afterword://outbox", "afterword://", "afterword-watch://record", "https://record"] {
            #expect(PhoneQuickCaptureURL.parse(try #require(URL(string: other))) == nil, "\(other)")
        }
    }

    @Test func plannerEnforcesIdempotencyAndTransitionGuards() {
        #expect(QuickCapturePlanner.resolve(action: .startRecording, isRecording: false, isTransitioning: false) == .start)
        #expect(QuickCapturePlanner.resolve(action: .startRecording, isRecording: true, isTransitioning: false) == .alreadyRecording)
        #expect(QuickCapturePlanner.resolve(action: .startRecording, isRecording: true, isTransitioning: true) == .alreadyRecording)
        #expect(QuickCapturePlanner.resolve(action: .startRecording, isRecording: false, isTransitioning: true) == .busy)

        #expect(QuickCapturePlanner.resolve(action: .stopRecording, isRecording: true, isTransitioning: false) == .stop)
        #expect(QuickCapturePlanner.resolve(action: .stopRecording, isRecording: false, isTransitioning: false) == .alreadyStopped)
        #expect(QuickCapturePlanner.resolve(action: .stopRecording, isRecording: true, isTransitioning: true) == .busy)

        #expect(QuickCapturePlanner.resolve(action: .toggleRecording, isRecording: false, isTransitioning: false) == .start)
        #expect(QuickCapturePlanner.resolve(action: .toggleRecording, isRecording: true, isTransitioning: false) == .stop)
        #expect(QuickCapturePlanner.resolve(action: .toggleRecording, isRecording: false, isTransitioning: true) == .busy)

        // A toggle that lands just after a tap started the recording joins it; an explicit stop still stops.
        #expect(QuickCapturePlanner.resolve(action: .toggleRecording, isRecording: true, isTransitioning: false, justStarted: true) == .alreadyRecording)
        #expect(QuickCapturePlanner.resolve(action: .stopRecording, isRecording: true, isTransitioning: false, justStarted: true) == .stop)

        #expect(QuickCapturePlanner.resolve(action: .openOutbox, isRecording: true, isTransitioning: true) == .openOutbox)
    }

    @Test @MainActor func dispatcherStartsIdempotentlyAndNeverDoubleStarts() async {
        let dispatcher = QuickCaptureDispatcher()
        var isRecording = false
        var selectedPage: WatchQuickCapturePage = .outbox
        var startCount = 0
        var stopCount = 0

        // First trigger starts recording and brings Record page forward.
        let first = await dispatcher.handle(
            .startRecording,
            isRecording: { isRecording },
            isTransitioning: { false },
            selectPage: { selectedPage = $0 },
            startRecording: {
                startCount += 1
                isRecording = true
                return true
            },
            stopRecording: {
                stopCount += 1
                isRecording = false
                return true
            }
        )
        #expect(first == .started)
        #expect(startCount == 1)
        #expect(selectedPage == .record)

        // User swipes to Outbox while recording, then taps complication / Action Button again.
        selectedPage = .outbox
        let second = await dispatcher.handle(
            .startRecording,
            isRecording: { isRecording },
            isTransitioning: { false },
            selectPage: { selectedPage = $0 },
            startRecording: {
                startCount += 1
                return true
            },
            stopRecording: {
                stopCount += 1
                isRecording = false
                return true
            }
        )
        #expect(second == .alreadyRecording)
        #expect(startCount == 1)
        #expect(stopCount == 0)
        #expect(selectedPage == .record)

        // Toggle stops the active recording cleanly.
        let toggled = await dispatcher.handle(
            .toggleRecording,
            isRecording: { isRecording },
            isTransitioning: { false },
            selectPage: { selectedPage = $0 },
            startRecording: {
                startCount += 1
                return true
            },
            stopRecording: {
                stopCount += 1
                isRecording = false
                return true
            }
        )
        #expect(toggled == .stopped)
        #expect(stopCount == 1)
        #expect(!isRecording)

        // Stopping again is a clean no-op.
        let stoppedAgain = await dispatcher.handle(
            .stopRecording,
            isRecording: { isRecording },
            isTransitioning: { false },
            selectPage: { selectedPage = $0 },
            startRecording: { true },
            stopRecording: {
                stopCount += 1
                return true
            }
        )
        #expect(stoppedAgain == .alreadyStopped)
        #expect(stopCount == 1)
    }

    @Test @MainActor func dispatcherBlocksOverlappingStartWhileInFlight() async {
        let dispatcher = QuickCaptureDispatcher()
        var isRecording = false
        var startCount = 0
        var resumeStart: CheckedContinuation<Void, Never>?

        let firstTask = Task { @MainActor in
            await dispatcher.handle(
                .startRecording,
                isRecording: { isRecording },
                isTransitioning: { false },
                selectPage: { _ in },
                startRecording: {
                    startCount += 1
                    await withCheckedContinuation { continuation in
                        resumeStart = continuation
                    }
                    isRecording = true
                    return true
                },
                stopRecording: { true }
            )
        }

        // Let the first call suspend inside startRecording.
        while resumeStart == nil {
            await Task.yield()
        }

        let overlapping = await dispatcher.handle(
            .startRecording,
            isRecording: { isRecording },
            isTransitioning: { false },
            selectPage: { _ in },
            startRecording: {
                startCount += 1
                return true
            },
            stopRecording: { true }
        )
        #expect(overlapping == .busy)
        #expect(startCount == 1)

        resumeStart?.resume()
        let firstOutcome = await firstTask.value
        #expect(firstOutcome == .started)
        #expect(startCount == 1)
    }

    @Test @MainActor func dispatcherReportsFailedStartStopAndAllowsOutboxNavigation() async {
        let dispatcher = QuickCaptureDispatcher()
        var page: WatchQuickCapturePage = .record

        let failed = await dispatcher.handle(
            .startRecording,
            isRecording: { false },
            isTransitioning: { false },
            selectPage: { page = $0 },
            startRecording: { false },
            stopRecording: { true }
        )
        #expect(failed == .failed)
        #expect(page == .record)

        // Stopping capture without a saved recording (e.g. zero frames or failed write) reports .failed.
        var isRecording = true
        let failedStop = await dispatcher.handle(
            .stopRecording,
            isRecording: { isRecording },
            isTransitioning: { false },
            selectPage: { page = $0 },
            startRecording: { true },
            stopRecording: {
                isRecording = false
                return false
            }
        )
        #expect(failedStop == .failed)
        #expect(!isRecording)

        let outbox = await dispatcher.handle(
            .openOutbox,
            isRecording: { true },
            isTransitioning: { true },
            selectPage: { page = $0 },
            startRecording: { true },
            stopRecording: { true }
        )
        #expect(outbox == .openedOutbox)
        #expect(page == .outbox)
    }

    @Test func complicationSnapshotStoreDeduplicatesAndSanitizesState() {
        let suiteName = "com.kmedved.afterword.tests.watch-complication.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = WatchComplicationSnapshotStore(defaults: defaults)
        #expect(store.load() == .idle)
        #expect(!store.saveIfChanged(.idle))

        // Non-recording snapshots always drop stale start dates and clamp negative counts.
        let sanitizedIdle = WatchComplicationSnapshot(
            isRecording: false,
            recordingStartedAt: Date(timeIntervalSince1970: 1_700_000_000),
            waitingOutboxCount: -3
        )
        #expect(sanitizedIdle == .idle)

        let startedAt = Date(timeIntervalSince1970: 1_700_000_123)
        let recording = WatchComplicationSnapshot(
            isRecording: true,
            recordingStartedAt: startedAt,
            waitingOutboxCount: 2
        )
        #expect(store.saveIfChanged(recording))
        #expect(!store.saveIfChanged(recording))
        #expect(store.load() == recording)

        let stoppedWithWaiting = WatchComplicationSnapshot(
            isRecording: false,
            recordingStartedAt: nil,
            waitingOutboxCount: 3
        )
        #expect(store.saveIfChanged(stoppedWithWaiting))
        #expect(store.load() == stoppedWithWaiting)
    }
}
