import AfterwordCore
import SwiftUI
#if os(macOS) && DEBUG
import AVFoundation
#endif
#if os(iOS)
import AfterwordKeyboardKit
import UIKit
#elseif os(watchOS)
import WatchKit
#else
import AppKit
import ServiceManagement
#endif

@main
struct AfterwordApp: App {
    @StateObject private var store = AfterwordStore.shared
    @Environment(\.scenePhase) private var scenePhase

    #if os(iOS)
    @UIApplicationDelegateAdaptor(AfterwordAppDelegate.self) private var delegate
    #elseif os(watchOS)
    @WKApplicationDelegateAdaptor(AfterwordAppDelegate.self) private var delegate
    #else
    @NSApplicationDelegateAdaptor(AfterwordAppDelegate.self) private var delegate
    #endif

    #if os(macOS) && AFTERWORD_OWNER_BUILD
    init() {
        // `--training-nightly` runs headless and exits before any scene, service or hotkey starts.
        MacTrainingNightly.runIfRequested()
    }
    #endif

    var body: some Scene {
        #if os(macOS)
        // A single library window: "Open Afterword" brings it forward instead of opening duplicates.
        Window("Afterword", id: "library") {
            MacRootView(store: store)
                .task { await store.performLaunchRecovery() }
        }
        .defaultSize(width: 1080, height: 700)

        MenuBarExtra {
            MacMenuBarView(store: store)
        } label: {
            Label(
                store.capture.isRecording ? "Recording" : "Afterword",
                systemImage: store.capture.isRecording ? "record.circle.fill" : "waveform"
            )
        }
        .menuBarExtraStyle(.window)

        Settings {
            MacSettingsView(store: store)
        }
        // Lets the Settings window grow beyond its minimum content size when dragged.
        .windowResizability(.contentMinSize)
        #elseif os(iOS)
        WindowGroup("Afterword") {
            iPhoneRoot
                .task { await store.performLaunchRecovery() }
                .onOpenURL { url in
                    Task { await store.handleIncomingURL(url) }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        Task { await store.handleSceneBecameActive() }
                        #if AFTERWORD_OWNER_BUILD
                        PhoneTrainingCapture.appBecameActive()
                        #endif
                    } else if phase == .background {
                        // Release idle ML models (hundreds of MB) so a suspended app isn't the first jetsam victim.
                        Task { await store.transcription?.unloadAllCachedModels() }
                    }
                }
        }
        #elseif os(watchOS)
        WindowGroup("Afterword") {
            WatchRootView(store: store)
                .task { await store.performLaunchRecovery() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        Task { await store.handleSceneBecameActive() }
                    }
                }
        }
        .backgroundTask(.watchConnectivity) {
            await AfterwordStore.shared.handleWatchBackgroundDelivery()
        }
        #endif
    }

    #if os(iOS)
    @ViewBuilder
    private var iPhoneRoot: some View {
        #if AFTERWORD_BENCH
        if KeyboardBenchHost.isRequested {
            KeyboardBenchHostView(store: store)
        } else {
            iPhoneRootView(store: store)
        }
        #else
        iPhoneRootView(store: store)
        #endif
    }
    #endif
}

#if os(iOS)
final class AfterwordAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        AfterwordStore.shared.startServices()
        TrainingCaptureLaunch.run()
        #if AFTERWORD_OWNER_BUILD
        SharedSpeechCheck.start(log: AfterwordStore.shared.log)
        #endif
        if !DemoSeedService.shouldSeedOnLaunch {
            application.registerForRemoteNotifications()
        }
        return true
    }

    #if AFTERWORD_OWNER_BUILD
    /// Answers to Training Capture's tailnet uploads, the app's or the keyboard's (DEC-44).
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        if !PhoneTrainingCapture.handleBackgroundEvents(identifier: identifier, completion: completionHandler) {
            completionHandler()
        }
    }
    #endif
}
#elseif os(watchOS)
final class AfterwordAppDelegate: NSObject, WKApplicationDelegate {
    func applicationDidFinishLaunching() {
        AfterwordStore.shared.startServices()
    }
}
#else
@MainActor
final class AfterwordAppDelegate: NSObject, NSApplicationDelegate {
    private var lastActivationRefresh: Date?
    /// The LaunchAgent's supervisor watches this copy (CBT-90).
    private var isSupervised = false

    func applicationWillTerminate(_ notification: Notification) {
        // A normal Quit: the supervisor leaves the app closed (a crash or a kill never gets here).
        if isSupervised { LoginItemService.markCleanQuit() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.arguments.contains("--register-login-item") {
            let loginItem = LoginItemService()
            loginItem.setEnabled(true)
            if let error = loginItem.lastError {
                fputs("[FAIL] Could not register Launch at Login: \(error)\n", stderr)
                exit(1)
            }
            print("[OK] Launch at Login on (LaunchAgent \(LoginItemService.label), restarts after a crash)")
            exit(0)
        }
        #if !DEBUG
        // Restart after a crash (CBT-90): the LaunchAgent's supervisor watches this copy and opens it
        // again unless it quits normally. Never for a run with `--` options (the nightly, verifiers).
        let plainLaunch = !ProcessInfo.processInfo.arguments.dropFirst().contains { $0.hasPrefix("--") }
        if plainLaunch, !DemoSeedService.shouldSeedOnLaunch {
            LoginItemService().adoptLaunch()
            isSupervised = true
        }
        #endif
        AfterwordStore.shared.startServices()
        TrainingCaptureLaunch.run()
        if !DemoSeedService.shouldSeedOnLaunch {
            NSApplication.shared.registerForRemoteNotifications()
        }
        // macOS has no scene-activation callback for a menu-bar/hub app: refresh and sync when the user
        // returns to the app (throttled) and always after the Mac wakes from sleep.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let last = self.lastActivationRefresh, Date().timeIntervalSince(last) < 30 { return }
                self.lastActivationRefresh = Date()
                Task { await AfterwordStore.shared.handleSceneBecameActive() }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.lastActivationRefresh = Date()
                Task { await AfterwordStore.shared.handleSceneBecameActive() }
            }
        }
        Task { @MainActor in
            #if DEBUG
            if let status = await MacEngineVerifier.runIfRequested() {
                exit(status)
            }
            #endif
            await AfterwordStore.shared.performLaunchRecovery()
            #if DEBUG
            await MacSnapshotExporter.exportIfRequested(store: AfterwordStore.shared)
            #endif
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let store = AfterwordStore.shared
        let isRecording = store.capture.isRecording || store.capture.isTransitioning
        let coordinator = store.transcription
        let hasTranscriptionWork = coordinator?.hasActiveWorkForTermination ?? false
        guard isRecording || hasTranscriptionWork else {
            return .terminateNow
        }
        Task { @MainActor in
            if store.capture.isRecording {
                // Save the recording properly instead of leaving it to crash recovery on next launch.
                await store.stopRecording()
            }
            await coordinator?.prepareForGracefulTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

#if DEBUG
/// Optional CLI-only snapshot exporter (`--snapshot-dir <path>`) used for automated visual UI verification.
@MainActor
private enum MacSnapshotExporter {
    static func exportIfRequested(store: AfterwordStore) async {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "--snapshot-dir"), args.indices.contains(index + 1) else {
            return
        }
        let dirURL = URL(fileURLWithPath: args[index + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        // Allow SwiftUI state and split-view layout to settle
        try? await Task.sleep(for: .milliseconds(500))

        // 1. Main Library Window (MacRootView)
        if let mainWindow = NSApplication.shared.windows.first(where: { $0.isVisible && $0.contentView != nil }),
           let contentView = mainWindow.contentView,
           contentView.bounds.width >= 600 {
            saveViewPNG(contentView, to: dirURL.appendingPathComponent("mac-main.png"))
        } else {
            renderOffscreen(
                MacRootView(store: store),
                size: NSSize(width: 1120, height: 720),
                to: dirURL.appendingPathComponent("mac-main.png")
            )
        }

        // 2. Menu Bar popover (MacMenuBarView)
        renderOffscreen(
            MacMenuBarView(store: store),
            size: NSSize(width: 320, height: 420),
            to: dirURL.appendingPathComponent("mac-menubar.png")
        )

        // 3. Settings window (Transcription tab with built-in Whisper model manager)
        renderOffscreen(
            MacSettingsView(store: store, initialTab: .transcription),
            size: NSSize(width: 580, height: 560),
            to: dirURL.appendingPathComponent("mac-settings.png")
        )
        renderOffscreen(
            MacSettingsView(store: store, initialTab: .general),
            size: NSSize(width: 580, height: 560),
            to: dirURL.appendingPathComponent("mac-settings-general.png")
        )
        renderOffscreen(
            ThirdPartyNoticesView().background(Color(nsColor: .windowBackgroundColor)),
            size: NSSize(width: 640, height: 620),
            to: dirURL.appendingPathComponent("mac-notices.png")
        )

        // 4. Push-to-talk: Settings → Dictation and the HUD pill in each state. Demo runs (the only
        // way an unsigned build gets past CloudKit) have no live controller: use a throwaway one
        // that is never started (no hotkey, no microphone, temporary folder, own defaults suite).
        let snapshotDictation = store.dictation ?? MacDictationController(
            rootURL: dirURL.appendingPathComponent(".dictation-snapshot", isDirectory: true),
            parakeetModelsRootURL: store.rootURL
                .appendingPathComponent("Models", isDirectory: true)
                .appendingPathComponent("Parakeet", isDirectory: true),
            defaults: UserDefaults(suiteName: "com.kmedved.afterword.snapshot") ?? .standard,
            log: store.log
        )
        do {
            let dictation = snapshotDictation
            renderOffscreen(
                MacDictationSettingsView(controller: dictation, settings: store.settings),
                size: NSSize(width: 620, height: 900),
                to: dirURL.appendingPathComponent("mac-settings-dictation.png")
            )
            let hudStates: [(String, MacDictationController.Phase, Bool, String?)] = [
                ("listening", .listening, false, nil),
                ("listening-partial", .listening, false, "Refactor the transcription queue so"),
                ("muted", .listening, true, nil),
                ("transcribing", .transcribing, false, nil),
                ("inserted", .inserted(.paste), false, nil),
                ("not-inserted", .notInserted("Focus changed"), false, nil),
                ("failed", .failed("Download the Fluid Speech Pro model in Settings → Transcription"), false, nil),
            ]
            for (name, phase, muted, partial) in hudStates {
                dictation.debugSetPreviewState(phase: phase, isMuted: muted, partialText: partial)
                renderOffscreen(
                    MacDictationHUDView(controller: dictation).padding(24),
                    size: NSSize(width: 520, height: 140),
                    to: dirURL.appendingPathComponent("mac-hud-\(name).png")
                )
            }
        }

        exit(0)
    }

    private static func renderOffscreen<V: View>(_ view: V, size: NSSize, to url: URL) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        hosting.layoutSubtreeIfNeeded()
        saveViewPNG(hosting, to: url)
        window.close()
    }

    private static func saveViewPNG(_ view: NSView, to url: URL) {
        let bounds = view.bounds
        guard bounds.width > 1, bounds.height > 1,
              let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        view.cacheDisplay(in: bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url, options: .atomic)
        }
    }
}

/// Runs the requested debug checks against real media without adding recordings to the library.
@MainActor
private enum MacEngineVerifier {
    private enum Check: String, CaseIterable {
        case engines = "--verify-engines"
        case denoise = "--verify-denoise"
        case diarize = "--verify-diarize"
        case video = "--verify-video"
        case dictation = "--verify-dictation"
        case dictationG2 = "--verify-dictation-g2"
        case cohere = "--verify-cohere"
        case cleanup = "--verify-cleanup"
        case aacCrash = "--verify-aac-crash"
        case asrBench = "--verify-asr-bench"
    }

    private struct VerificationError: LocalizedError {
        let message: String

        init(_ message: String) {
            self.message = message
        }

        var errorDescription: String? { message }
    }

    static func runIfRequested() async -> Int32? {
        let args = ProcessInfo.processInfo.arguments
        let checks = Check.allCases.filter { args.contains($0.rawValue) }
        guard !checks.isEmpty else { return nil }
        let modelsRoot = URL.applicationSupportDirectory.appendingPathComponent("Afterword/Models", isDirectory: true)
        let log = AppLog(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("AfterwordVerify", isDirectory: true))
        let modelsDir: URL
        let variant: String
        let parakeetVariant: String
        do {
            modelsDir = try argumentValue(for: "--models-dir", in: args)
                .map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? modelsRoot.appendingPathComponent("WhisperKit", isDirectory: true)
            variant = try argumentValue(for: "--variant", in: args) ?? WhisperModelCatalog.recommendedMacDefault
            parakeetVariant = try argumentValue(for: "--parakeet-variant", in: args) ?? ParakeetModelCatalog.recommendedMacDefault
        } catch {
            print("[FAIL] \(error.localizedDescription)")
            return 1
        }

        let whisperStore = WhisperKitModelStore(modelsRootURL: modelsDir, log: log)
        let parakeet = ParakeetTranscriptionEngine(
            modelVariant: parakeetVariant,
            modelStore: ParakeetModelStore(
                modelsRootURL: modelsRoot.appendingPathComponent("Parakeet", isDirectory: true),
                log: log
            ),
            downloadProgressHandler: { [bucket = LockBox()] _, fraction in
                reportDownloadProgress(fraction, model: "Parakeet", bucket: bucket)
            }
        )

        var status: Int32 = 0
        for check in checks {
            do {
                if check == .cleanup {
                    print("=== Afterword --verify-cleanup ===")
                    fflush(nil)
                    try await verifyCleanup()
                    fflush(nil)
                    continue
                }
                guard let path = try argumentValue(for: check.rawValue, in: args) else { continue }
                let sourceURL = URL(fileURLWithPath: path)
                print("=== Afterword \(check.rawValue) \(sourceURL.path) ===")
                fflush(nil)

                if check == .dictation {
                    // Replays the file through a live dictation session; nothing is imported.
                    try await verifyDictation(
                        sourceURL, args: args, modelsRoot: modelsRoot, parakeetVariant: parakeetVariant, log: log
                    )
                    fflush(nil)
                    continue
                }
                if check == .dictationG2 {
                    try await verifyDictationG2(
                        sourceURL, args: args, modelsRoot: modelsRoot, parakeetVariant: parakeetVariant, log: log
                    )
                    fflush(nil)
                    continue
                }
                if check == .aacCrash {
                    try await verifyAACCrash(sourceURL, args: args)
                    fflush(nil)
                    continue
                }
                if check == .asrBench {
                    try await verifyASRBench(sourceURL, args: args, modelsRoot: modelsRoot, log: log)
                    fflush(nil)
                    continue
                }

                let prepared = try await AudioImportService.prepareImport(from: sourceURL, device: .mac)
                defer { try? FileManager.default.removeItem(at: prepared.tempDirectoryURL) }
                let manifest = prepared.manifest
                print("[OK] Import \(manifest.audioFilename), \(manifest.durationMs) ms, \(manifest.audioByteCount) bytes")

                switch check {
                case .engines:
                    try await verifyEngines(prepared, parakeet: parakeet, whisperStore: whisperStore, variant: variant)
                case .denoise:
                    let rawQuality = try argumentValue(for: "--denoise-quality", in: args) ?? DenoiseQuality.best.rawValue
                    guard let quality = DenoiseQuality(rawValue: rawQuality) else {
                        throw VerificationError("--denoise-quality must be v1.3 or v1.2.")
                    }
                    try await verifyDenoise(
                        prepared, quality: quality, parakeet: parakeet, whisperStore: whisperStore, variant: variant,
                        service: AudioDenoiseService(
                            modelsRootURL: modelsRoot.appendingPathComponent("Denoiser", isDirectory: true), log: log
                        )
                    )
                case .diarize:
                    try await verifyDiarization(
                        prepared, parakeet: parakeet,
                        service: SpeakerDiarizationService(
                            modelsRootURL: modelsRoot.appendingPathComponent("Diarizer", isDirectory: true), log: log
                        )
                    )
                case .video:
                    try await verifyVideo(prepared, sourceURL: sourceURL, parakeet: parakeet)
                case .cohere:
                    try await verifyCohere(prepared, args: args, modelsRoot: modelsRoot, log: log)
                case .dictation, .dictationG2, .cleanup, .aacCrash, .asrBench:
                    break
                }
            } catch {
                print("[FAIL] \(check.rawValue) \(error.localizedDescription)")
                status = 1
            }
            fflush(nil)
        }
        return status
    }

    /// Push-to-talk latency bench: replays `sourceURL` through a real dictation session in 100 ms
    /// chunks paced in real time (so phrase decoding behaves as with a live microphone), then
    /// times `finish()`. No microphone, no insertion, nothing added to the library.
    ///
    /// `--runs N` (5), `--dictation-engine parakeet|apple-speech`, `--parakeet-variant ID`,
    /// `--locale ID`, `--trailing-silence-ms N` (silence after the file, like the release tail),
    /// `--release-before-end-ms N` (with `--dictation-via-capture`: release while still speaking),
    /// `--no-warmup` (first run pays the model load), and `--dictation-contend <file>` with
    /// `--contend-variant ID` (a library-style Parakeet transcription looping on its own store
    /// for the whole bench, as the hub Mac's queue would).
    private static func verifyDictation(
        _ sourceURL: URL,
        args: [String],
        modelsRoot: URL,
        parakeetVariant: String,
        log: AppLog
    ) async throws {
        let runs = try argumentValue(for: "--runs", in: args).map { Int($0) ?? 0 } ?? 5
        guard runs > 0 else { throw VerificationError("--runs must be a positive integer.") }
        let engine: MacDictationEngineChoice
        switch try argumentValue(for: "--dictation-engine", in: args) ?? "parakeet" {
        case "parakeet": engine = .parakeet
        case "cohere-2b", "cohere2B", "cohere-2.0": engine = .cohere2B
        case "cohere", "cohere-nano", "cohereNano": engine = .cohereNano
        case "apple-speech", "appleSpeech": engine = .appleSpeech
        case let other: throw VerificationError("Unknown --dictation-engine '\(other)' (parakeet, cohere-2b, cohere-nano, or apple-speech).")
        }
        let trailingSilenceMs = try argumentValue(for: "--trailing-silence-ms", in: args).flatMap { Int($0) } ?? 0
        // Release this long before the file ends (still speaking), so the adaptive tail runs.
        let releaseBeforeEndMs = try argumentValue(for: "--release-before-end-ms", in: args).flatMap { Int($0) } ?? 0
        let locale = try argumentValue(for: "--locale", in: args).map { Locale(identifier: $0) }
        let samples = try MacDictationAudioFile.read16kMono(sourceURL)
        let audioMs = samples.count / 16
        print("[OK] Loaded \(audioMs) ms of 16 kHz mono audio")

        let parakeetRoot = modelsRoot.appendingPathComponent("Parakeet", isDirectory: true)
        let transcriber = MacDictationTranscriber(
            parakeetModelsRootURL: parakeetRoot,
            cohereQuantizedUpgrade: args.contains("--quantize-cohere-metal") ? .synchronous : .off,
            log: log
        )
        let installed = await transcriber.installedParakeetVariants()
        print("[Dictation] Installed Parakeet models: \(installed.sorted().joined(separator: ", "))")
        let computeLabel = ProcessInfo.processInfo.environment["AFTERWORD_DICTATION_COMPUTE"] ?? MacDictationTranscriber.defaultCompute.rawValue
        let label: String
        switch engine {
        case .automatic: label = "automatic"
        case .parakeet: label = "parakeet \(parakeetVariant) [\(computeLabel)]"
        case .cohere2B:
            let backend = await transcriber.installedCohereBackends()[CohereModelCatalog.cohere2BID]?.displayName ?? "unknown"
            label = "cohere-2.0 [\(backend)] (live)"
        case .cohereNano:
            let backend = await transcriber.installedCohereBackends()[CohereModelCatalog.cohereNanoID]?.displayName ?? "unknown"
            label = "cohere-2.0-nano [\(backend)] (live)"
        case .appleSpeech: label = "apple-speech"
        }

        var contention: Task<Void, Never>?
        defer { contention?.cancel() }
        if let contendPath = try argumentValue(for: "--dictation-contend", in: args) {
            let contendVariant = try argumentValue(for: "--contend-variant", in: args) ?? ParakeetModelCatalog.recommendedMacDefault
            guard installed.contains(contendVariant) else {
                throw VerificationError("Contention model '\(contendVariant)' isn't installed (the bench never downloads).")
            }
            let library = ParakeetTranscriptionEngine(
                modelVariant: contendVariant,
                modelStore: ParakeetModelStore(modelsRootURL: parakeetRoot, log: log)
            )
            let contendURL = URL(fileURLWithPath: contendPath)
            contention = Task.detached(priority: .utility) {
                var passes = 0
                while !Task.isCancelled {
                    let start = ContinuousClock.now
                    do {
                        _ = try await library.transcribe(recordingId: UUID(), audioURL: contendURL, locale: nil)
                    } catch {
                        if !Task.isCancelled { print("[WARN] Contention pass failed: \(error.localizedDescription)") }
                        break
                    }
                    passes += 1
                    print("[Contend] library pass \(passes) (\(MacDictationTranscriber.milliseconds(ContinuousClock.now - start)) ms)")
                    fflush(nil)
                }
            }
            print("[Dictation] Contention: library Parakeet '\(contendVariant)' looping on \(contendURL.lastPathComponent)")
            try await Task.sleep(for: .seconds(4))
        }

        if args.contains("--dictation-sweep"), engine == .parakeet {
            // One decode per clip length (the release-time cost of a tail that long).
            let store = ParakeetModelStore(modelsRootURL: parakeetRoot, log: log)
            let compute = ProcessInfo.processInfo.environment["AFTERWORD_DICTATION_COMPUTE"]
                .flatMap(ParakeetDictationCompute.init(rawValue:)) ?? MacDictationTranscriber.defaultCompute
            try await store.loadInstalledForDictation(variant: parakeetVariant, compute: compute)
            for seconds in [0.5, 1, 2, 4, 6, 8, 10, 12, 14.9] {
                let count = min(samples.count, Int(seconds * 16_000))
                let clip = Array(samples.prefix(count))
                var times: [Int] = []
                for _ in 0..<5 {
                    let start = ContinuousClock.now
                    _ = try await store.transcribeDictationSamples(clip, locale: locale, variant: parakeetVariant, compute: compute)
                    times.append(MacDictationTranscriber.milliseconds(ContinuousClock.now - start))
                }
                times.sort()
                print("[Sweep \(parakeetVariant)] \(count / 16) ms clip: median \(times[2]) ms, min \(times[0]) ms, max \(times[4]) ms")
                fflush(nil)
            }
            await store.unloadDictationModel()
        }

        if !args.contains("--no-warmup") {
            let start = ContinuousClock.now
            try await transcriber.warmUp(engine: engine, parakeetVariant: parakeetVariant, locale: locale)
            let elapsed = MacDictationTranscriber.milliseconds(ContinuousClock.now - start)
            print("[Dictation] warmUp \(elapsed) ms → \(await transcriber.status())")
        }

        // `--dictation-via-capture`: feed through `MacDictationAudioCapture`'s DEBUG fixture path
        // (requires AFTERWORD_DICTATION_FIXTURE set to the same file) instead of direct appends.
        var capture: MacDictationAudioCapture?
        if args.contains("--dictation-via-capture") {
            guard let fixture = ProcessInfo.processInfo.environment["AFTERWORD_DICTATION_FIXTURE"],
                  URL(fileURLWithPath: fixture).standardizedFileURL == sourceURL.standardizedFileURL else {
                throw VerificationError("--dictation-via-capture needs AFTERWORD_DICTATION_FIXTURE=\(sourceURL.path).")
            }
            capture = MacDictationAudioCapture(log: log)
        }
        defer { capture?.shutdown() }

        let chunkSamples = 1_600
        var finishTimes: [Int] = []
        // G1: key-up → paste posted (tail + finish + pipeline + paste) and capture end → paste posted.
        var keyUpToPasteTimes: [Int] = []
        var captureEndToPasteTimes: [Int] = []
        var emptyRuns = 0
        var pipelinePreferences = MacDictationPreferences()
        pipelinePreferences.engine = engine
        pipelinePreferences.parakeetVariant = parakeetVariant
        let benchPasteboard = NSPasteboard(name: NSPasteboard.Name("com.kmedved.afterword.dictation-bench"))
        defer { benchPasteboard.releaseGlobally() }
        for run in 1...runs {
            let beginStart = ContinuousClock.now
            let session = try await transcriber.beginSession(
                engine: engine,
                parakeetVariant: parakeetVariant,
                context: MacDictationRecognitionContext(locale: locale, contextualStrings: [])
            )
            let beginMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - beginStart)
            let partialCount = Task.detached { () -> Int in
                var count = 0
                if let partials = session.partials {
                    for await _ in partials { count += 1 }
                }
                return count
            }

            var captureDetail = ""
            var keyUp = ContinuousClock.now
            var captureEnd = keyUp
            if let capture {
                // The capture's DEBUG fixture feeds the file (then silence) in real time; release
                // when the file has played, then the adaptive tail runs as on a real release.
                let levels = LevelCount()
                capture.onLevel = { _ in levels.count += 1 }
                try await capture.begin(sink: session)
                try await Task.sleep(for: .milliseconds(max(0, audioMs + trailingSilenceMs - releaseBeforeEndMs)))
                let release = ContinuousClock.now
                keyUp = release
                let summary = await capture.finish(tailMs: 250)
                captureEnd = ContinuousClock.now
                let tailMs = MacDictationTranscriber.milliseconds(captureEnd - release)
                captureDetail = ", adaptive tail \(tailMs) ms, captured \(summary.durationMs) ms, peak \(String(format: "%.2f", summary.peakLevel)), "
                    + "levels \(levels.count), device \(summary.deviceName ?? "-")"
            } else {
                var stream = samples
                stream.append(contentsOf: repeatElement(0, count: trailingSilenceMs * 16))
                let start = ContinuousClock.now
                var index = 0
                var chunk = 0
                while index < stream.count {
                    chunk += 1
                    // A live tap delivers each chunk once its audio has been captured.
                    try await Task.sleep(until: start.advanced(by: .milliseconds(100 * chunk)), clock: .continuous)
                    let end = min(stream.count, index + chunkSamples)
                    session.append(Array(stream[index..<end]))
                    index = end
                }
                // Direct appends: the release is the last chunk (its trailing silence is the tail).
                keyUp = ContinuousClock.now
                captureEnd = keyUp
            }
            let finishStart = ContinuousClock.now
            let result = try await session.finish()
            let finishMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - finishStart)
            finishTimes.append(finishMs)

            // The rest of the release path, as the controller runs it for a prompt box (T3 Code):
            // pipeline, then the paste's pasteboard write and ⌘V events (on a private pasteboard,
            // events built but not posted, so nothing reaches the focused app).
            let output = await DictationPipeline.process(DictationPipeline.Input(
                rawText: result.rawText, appBundleID: "com.t3tools.t3code",
                textBefore: nil, textAfter: nil, preferences: pipelinePreferences
            ))
            let item = NSPasteboardItem()
            item.setString(output.insertionText, forType: .string)
            benchPasteboard.clearContents()
            _ = benchPasteboard.writeObjects([item])
            let source = CGEventSource(stateID: .privateState)
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: down)
                event?.flags = .maskCommand
            }
            let pastePosted = ContinuousClock.now
            let keyUpToPaste = MacDictationTranscriber.milliseconds(pastePosted - keyUp)
            let captureEndToPaste = MacDictationTranscriber.milliseconds(pastePosted - captureEnd)
            if output.insertionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                emptyRuns += 1
            } else {
                keyUpToPasteTimes.append(keyUpToPaste)
                captureEndToPasteTimes.append(captureEndToPaste)
            }
            let partials = await partialCount.value

            var detail = "partials \(partials)"
            if let stats = (session as? MacParakeetDictationSession)?.stats {
                let phraseAverage = stats.phraseDecodeMs.isEmpty
                    ? 0 : stats.phraseDecodeMs.reduce(0, +) / stats.phraseDecodeMs.count
                let tail = stats.tailDecodeMs.map { "tail \($0) ms on \(stats.tailSamples / 16) ms" } ?? "no tail"
                detail = "phrases \(stats.closedPhrases)+\(stats.tailDecodeMs == nil ? 0 : 1), backlog \(stats.backlogWaitMs) ms, \(tail), "
                    + "phrase decode avg \(phraseAverage) ms max \(stats.phraseDecodeMs.max() ?? 0) ms, \(detail)"
            }
            print("[Run \(run)/\(runs)] key-up→paste \(keyUpToPaste) ms, capture-end→paste \(captureEndToPaste) ms, finish \(finishMs) ms (session \(result.finishMs) ms), pipeline \(output.formatMs) ms, begin \(beginMs) ms, audio \(result.audioDurationMs) ms, \(detail)\(captureDetail)")
            // Never the transcript itself: bench logs end up on disk.
            print("    text \(result.rawText.count) chars\(result.rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? " (EMPTY — counts as a failed run)" : "")")
            fflush(nil)
        }

        func percentile(_ values: [Int], _ p: Double) -> Int {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return Int.max }
            return sorted[max(0, min(sorted.count - 1, Int((p * Double(sorted.count)).rounded(.up)) - 1))]
        }
        func summary(_ values: [Int]) -> String {
            "p50 \(percentile(values, 0.5)) ms, p95 \(percentile(values, 0.95)) ms, max \(values.max() ?? 0) ms"
        }
        let mode = capture == nil ? "direct" : "via-capture"
        print("[Dictation \(label)] \(audioMs) ms audio × \(runs) runs (\(mode)): finish \(summary(finishTimes))")
        // Component latency: release → adaptive tail → recognition → pipeline → paste payload
        // written and ⌘V built. The production focus check and event post add a few ms and are
        // measured live by the app's own stage timings (Settings → Dictation → Performance).
        let gatePass = emptyRuns == 0 && !keyUpToPasteTimes.isEmpty && percentile(keyUpToPasteTimes, 0.95) < 300
        print("[G1 \(label)] \(sourceURL.lastPathComponent) \(audioMs) ms × \(runs) (\(mode), component): key-up→paste \(summary(keyUpToPasteTimes)); capture-end→paste \(summary(captureEndToPasteTimes)); empty runs \(emptyRuns); gate p95 < 300 ms: \(gatePass ? "PASS" : "FAIL")")
        await transcriber.unload()
    }

    private struct G2FixtureManifest: Decodable {
        struct Clip: Decodable {
            let id: String
            let file: String
            let kind: String // "code" | "prose"
            let expectedTokens: [String]
            let forbiddenTokens: [String]?
            let referenceText: String?
            let appBundleID: String?
            let voice: String?
            let category: String?
        }
        let terms: [String]
        let replacements: [[String]]
        let projectFolders: [String]
        let clips: [Clip]
    }

    private struct G2ClipReport: Encodable {
        let id: String
        let kind: String
        let voice: String?
        let category: String?
        let audioMs: Int
        let rawText: String
        let baselineText: String
        let phase2Text: String
        let expectedTokens: [String]
        let baselineTokenHits: Int
        let phase2TokenHits: Int
        let missedPhase2Tokens: [String]
        let proseBadTokens: [String]
        let proseMissingTokens: [String]
        let baselineWEREdits: Int?
        let phase2WEREdits: Int?
        let referenceWords: Int?
        let asrMs: Int
        let boostMs: Int
        let fmtMs: Int
        let totalMs: Int
    }

    private struct G2EngineReport: Encodable {
        let engine: String
        let variant: String
        let backend: String
        let ctcInstalled: Bool
        let clipCount: Int
        let totalCodeTokens: Int
        let baselineCodeHits: Int
        let phase2CodeHits: Int
        let baselineCodeHitRate: Double
        let phase2CodeHitRate: Double
        let baselineWER: Double?
        let phase2WER: Double?
        let proseRegressions: Int
        let proseClipCount: Int
        let proseFalseRewrites: Int
        let proseFalseRewriteRate: Double?
        let categories: [G2CategoryReport]
        let asrP50Ms: Int
        let asrP95Ms: Int
        let totalP50Ms: Int
        let totalP95Ms: Int
        let totalMaxMs: Int
        let gatePass: Bool
        let clips: [G2ClipReport]
    }

    /// Per-category totals (names, code symbols, CLI flags, amounts, prose): exact expected-token
    /// hits, word error rate against the reference text, and prose false rewrites.
    private struct G2CategoryReport: Encodable {
        let category: String
        let clipCount: Int
        let expectedTokens: Int
        let phase2TokenHits: Int
        let tokenHitRate: Double?
        let referenceWords: Int
        let phase2WEREdits: Int
        let phase2WER: Double?
        let proseFalseRewrites: Int
        let failingClips: [String]
    }

    private static func g2CategoryReports(_ clips: [G2ClipReport]) -> [G2CategoryReport] {
        var order: [String] = []
        var grouped: [String: [G2ClipReport]] = [:]
        for clip in clips {
            let key = clip.category ?? clip.kind
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(clip)
        }
        return order.map { key in
            let group = grouped[key] ?? []
            var expected = 0
            var hits = 0
            var refWords = 0
            var edits = 0
            var falseRewrites = 0
            var failing: [String] = []
            for clip in group {
                expected += clip.expectedTokens.count
                let clipHits = clip.kind == "prose"
                    ? clip.expectedTokens.count - clip.proseMissingTokens.count
                    : clip.phase2TokenHits
                hits += clipHits
                refWords += clip.referenceWords ?? 0
                edits += clip.phase2WEREdits ?? 0
                if !clip.proseBadTokens.isEmpty { falseRewrites += 1 }
                if clipHits < clip.expectedTokens.count || !clip.proseBadTokens.isEmpty {
                    failing.append(clip.id)
                }
            }
            return G2CategoryReport(
                category: key,
                clipCount: group.count,
                expectedTokens: expected,
                phase2TokenHits: hits,
                tokenHitRate: expected > 0 ? Double(hits) / Double(expected) : nil,
                referenceWords: refWords,
                phase2WEREdits: edits,
                phase2WER: refWords > 0 ? Double(edits) / Double(refWords) : nil,
                proseFalseRewrites: falseRewrites,
                failingClips: failing
            )
        }
    }

    private static func g2NormalizedWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        let lower = text.lowercased()
        for scalar in lower.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "'" {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                let trimmed = current.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                if !trimmed.isEmpty { words.append(trimmed) }
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            let trimmed = current.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            if !trimmed.isEmpty { words.append(trimmed) }
        }
        return words
    }

    private static func g2WordErrorStats(reference: String, hypothesis: String) -> (edits: Int, refWords: Int) {
        let r = g2NormalizedWords(reference)
        let h = g2NormalizedWords(hypothesis)
        if r.isEmpty { return (h.count, 0) }
        if h.isEmpty { return (r.count, r.count) }
        var prev = Array(0...h.count)
        var curr = [Int](repeating: 0, count: h.count + 1)
        for i in 1...r.count {
            curr[0] = i
            for j in 1...h.count {
                let cost = r[i - 1] == h[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return (prev[h.count], r.count)
    }

    private static func g2Percentile(_ values: [Int], _ p: Double) -> Int {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let idx = max(0, min(sorted.count - 1, Int((p * Double(sorted.count)).rounded(.up)) - 1))
        return sorted[idx]
    }

    /// Gate G2 coding-accuracy & prose-control benchmark on real speech fixtures (headless).
    /// Supports `--dictation-engine parakeet|cohere-2b|cohere-nano|all`, `--json-out <path>`,
    /// and `--no-gate-fail`.
    private static func verifyDictationG2(
        _ manifestURL: URL,
        args: [String],
        modelsRoot: URL,
        parakeetVariant: String,
        log: AppLog
    ) async throws {
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(G2FixtureManifest.self, from: data)
        let baseDir = manifestURL.deletingLastPathComponent()
        let engineArg = try argumentValue(for: "--dictation-engine", in: args) ?? "parakeet"
        let jsonOutPath = try argumentValue(for: "--json-out", in: args)
        let noGateFail = args.contains("--no-gate-fail") || engineArg == "all"
        let quiet = args.contains("--quiet")

        // `--g2-raw-jsonl <file>` scores another engine's raw transcripts ({"id", "hyp"} per line) with the
        // same dictionary pipeline and metrics instead of running an Afterword engine.
        let rawOverride: [String: String]? = try (try argumentValue(for: "--g2-raw-jsonl", in: args)).map { path in
            var map: [String: String] = [:]
            for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") {
                guard let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = object["id"] as? String else { continue }
                map[id] = object["hyp"] as? String ?? ""
            }
            return map
        }
        let rawLabel = try argumentValue(for: "--g2-raw-label", in: args) ?? "external"
        var engineSpecs: [MacDictationEngineChoice] = switch engineArg {
        case "parakeet": [.parakeet]
        case "cohere-2b", "cohere2B", "cohere-2.0": [.cohere2B]
        case "cohere", "cohere-nano", "cohereNano": [.cohereNano]
        case "all": [.parakeet, .cohereNano, .cohere2B]
        default:
            throw VerificationError("Unknown --dictation-engine '\(engineArg)' (parakeet, cohere-2b, cohere-nano, or all).")
        }
        if rawOverride != nil { engineSpecs = [.cohereNano] }

        let scan = ProjectVocabularyScanner.scan(folderPaths: manifest.projectFolders)
        print("[G2] Scanned \(scan.foldersScanned) project folder(s): \(scan.symbols.count) multi-part symbols from \(scan.scannedFiles) files")

        let vocab = DictationVocabulary(
            terms: manifest.terms,
            replacements: manifest.replacements.compactMap { pair in
                pair.count == 2 ? DictationReplacement(from: pair[0], to: pair[1]) : nil
            }
        )
        let boosterRoot = modelsRoot.appendingPathComponent("VocabularyBoost", isDirectory: true)
        let booster = MacVocabularyBooster(modelsRootURL: boosterRoot, log: log)
        if args.contains("--download-ctc") && !booster.isInstalled() {
            print("[G2] Downloading Parakeet CTC 110M vocabulary boosting model…")
            fflush(nil)
            try await booster.downloadModel { _ in }
        }
        let ctcInstalled = booster.isInstalled()
        let boostingTerms = vocab.boostingTerms(projectSymbols: scan.symbols)
        if ctcInstalled && engineSpecs.contains(.parakeet) {
            await booster.warmUp(terms: boostingTerms)
        }
        print("[G2] CTC boosting installed=\(ctcInstalled), personal terms=\(vocab.cleanedTerms.count), boosting terms=\(boostingTerms.count)")

        // Preload audio samples once so all engines decode identical float buffers without disk noise.
        var loadedClips: [(clip: G2FixtureManifest.Clip, samples: [Float])] = []
        loadedClips.reserveCapacity(manifest.clips.count)
        for clip in manifest.clips {
            let wavURL = baseDir.appendingPathComponent(clip.file)
            let samples = try MacDictationAudioFile.read16kMono(wavURL)
            loadedClips.append((clip, samples))
        }

        var baselinePrefs = MacDictationPreferences()
        baselinePrefs.perAppProfiles = false
        baselinePrefs.style = .clean

        var reports: [G2EngineReport] = []

        for engineChoice in engineSpecs {
            var phase2Prefs = MacDictationPreferences()
            phase2Prefs.perAppProfiles = true
            phase2Prefs.vocabulary = vocab
            phase2Prefs.vocabularyBoostingEnabled = (engineChoice == .parakeet && ctcInstalled)

            let variantLabel: String
            let backendLabel: String
            let parakeetStore: ParakeetModelStore?
            let cohereStore: CohereModelStore?
            let compute = MacDictationTranscriber.defaultCompute
            let engineLabel = rawOverride != nil ? "external:\(rawLabel)" : engineChoice.rawValue

            if rawOverride != nil {
                parakeetStore = nil
                cohereStore = nil
                variantLabel = rawLabel
                backendLabel = "external"
            } else {
            switch engineChoice {
            case .parakeet:
                let store = ParakeetModelStore(modelsRootURL: modelsRoot.appendingPathComponent("Parakeet", isDirectory: true), log: log)
                try await store.loadInstalledForDictation(variant: parakeetVariant, compute: compute)
                // Warm up once before timing clips.
                _ = try? await store.transcribeDictationSamples([Float](repeating: 0, count: 16_000), locale: nil, variant: parakeetVariant, compute: compute)
                parakeetStore = store
                cohereStore = nil
                variantLabel = parakeetVariant
                backendLabel = compute.rawValue
            case .cohere2B, .cohereNano:
                let variant = engineChoice.cohereVariantID ?? CohereModelCatalog.cohereNanoID
                let store = CohereModelStore(
                    modelsRootURL: modelsRoot.appendingPathComponent("Cohere", isDirectory: true),
                    metalModelsRootURL: modelsRoot.appendingPathComponent("CohereMetal", isDirectory: true),
                    quantizedUpgrade: args.contains("--quantize-cohere-metal") ? .synchronous : .off,
                    log: log
                )
                let backend = try await store.loadInstalledForDictation(variant: variant)
                // Warm up once on real speech before timing clips. Silence would not warm anything: the silence
                // gate (`CohereLoopGuard.isSilent`) returns before the model runs.
                if let warmup = loadedClips.first?.samples {
                    _ = try? await store.transcribeDictationWindow(samples: warmup, locale: nil, variant: variant, includeTiming: false)
                }
                parakeetStore = nil
                cohereStore = store
                variantLabel = variant
                backendLabel = backend.displayName
            case .automatic, .appleSpeech:
                continue
            }
            }

            print("[G2] Running engine=\(engineLabel) variant=\(variantLabel) backend=\(backendLabel) across \(loadedClips.count) clips…")
            fflush(nil)

            var baselineCodeHits = 0
            var phase2CodeHits = 0
            var totalCodeTokens = 0
            var proseRegressions = 0
            var proseClipCount = 0
            var proseFalseRewrites = 0
            var totalBaseEdits = 0
            var totalP2Edits = 0
            var totalRefWords = 0
            var asrLatenciesMs: [Int] = []
            var phase2LatenciesMs: [Int] = []
            var clipReports: [G2ClipReport] = []
            clipReports.reserveCapacity(loadedClips.count)

            for (clip, samples) in loadedClips {
                let targetBundleID = clip.appBundleID ?? "com.t3tools.t3code"
                if let cohereStore {
                    await cohereStore.wakeDictationGPU(variant: variantLabel)
                }
                let t0 = ContinuousClock.now
                let rawText: String
                let asrMs: Int
                let rescored: String
                let boostMs: Int
                if let rawOverride {
                    rawText = rawOverride[clip.id] ?? ""
                    asrMs = 0
                    rescored = rawText
                    boostMs = 0
                } else if let parakeetStore {
                    let decoded = try await parakeetStore.transcribeDictationSamplesWithTimings(
                        samples,
                        locale: nil,
                        variant: parakeetVariant,
                        compute: compute
                    )
                    rawText = decoded.text
                    asrMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - t0)
                    let boostStart = ContinuousClock.now
                    if ctcInstalled {
                        rescored = await booster.rescoreIfApplicable(
                            text: rawText,
                            tokenTimings: decoded.tokenTimings,
                            audioSamples: samples,
                            terms: boostingTerms
                        )
                    } else {
                        rescored = rawText
                    }
                    boostMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - boostStart)
                } else if let cohereStore {
                    let maxWindow = 20 * 16_000
                    if samples.count <= maxWindow {
                        let out = try await cohereStore.transcribeDictationWindow(
                            samples: samples,
                            locale: nil,
                            variant: variantLabel,
                            includeTiming: false
                        )
                        rawText = out.text
                    } else {
                        var parts: [String] = []
                        var cursor = 0
                        while cursor < samples.count {
                            let end = min(samples.count, cursor + maxWindow)
                            let slice = Array(samples[cursor..<end])
                            let out = try await cohereStore.transcribeDictationWindow(
                                samples: slice,
                                locale: nil,
                                variant: variantLabel,
                                includeTiming: false
                            )
                            let t = out.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !t.isEmpty { parts.append(t) }
                            cursor = end
                        }
                        rawText = parts.joined(separator: " ")
                    }
                    asrMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - t0)
                    rescored = rawText
                    boostMs = 0
                } else {
                    rawText = ""
                    asrMs = 0
                    rescored = ""
                    boostMs = 0
                }
                asrLatenciesMs.append(asrMs)

                let baselineOut = await DictationPipeline.process(DictationPipeline.Input(
                    rawText: rawText,
                    appBundleID: "com.example.plain",
                    textBefore: nil,
                    textAfter: nil,
                    preferences: baselinePrefs
                ))

                let fmtStart = ContinuousClock.now
                let phase2Out = await DictationPipeline.process(DictationPipeline.Input(
                    rawText: rescored,
                    appBundleID: targetBundleID,
                    textBefore: nil,
                    textAfter: nil,
                    preferences: phase2Prefs,
                    projectSymbols: scan.symbols
                ))
                let fmtMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - fmtStart)
                let totalMs = asrMs + boostMs + fmtMs
                phase2LatenciesMs.append(totalMs)

                var bHits = 0
                var pHits = 0
                var missed: [String] = []
                var badTokens: [String] = []
                var missingProse: [String] = []

                if clip.kind == "code" {
                    totalCodeTokens += clip.expectedTokens.count
                    bHits = clip.expectedTokens.filter { baselineOut.insertionText.contains($0) }.count
                    for tok in clip.expectedTokens {
                        if phase2Out.insertionText.contains(tok) {
                            pHits += 1
                        } else {
                            missed.append(tok)
                        }
                    }
                    baselineCodeHits += bHits
                    phase2CodeHits += pHits
                    if !quiet {
                        print("[G2 \(engineLabel) code \(clip.id)] baseline \(bHits)/\(clip.expectedTokens.count) → phase2 \(pHits)/\(clip.expectedTokens.count) (\(totalMs) ms, asr \(asrMs) ms, boost \(boostMs) ms, fmt \(fmtMs) ms)")
                        print("    base: \(baselineOut.insertionText)")
                        print("    p2:   \(phase2Out.insertionText)")
                    }
                } else {
                    let forbidden = clip.forbiddenTokens ?? []
                    badTokens = forbidden.filter { phase2Out.insertionText.contains($0) }
                    missingProse = clip.expectedTokens.filter { !phase2Out.insertionText.localizedCaseInsensitiveContains($0) }
                    proseClipCount += 1
                    if !badTokens.isEmpty {
                        proseFalseRewrites += 1
                    }
                    if !badTokens.isEmpty || !missingProse.isEmpty {
                        proseRegressions += 1
                    }
                    if !quiet {
                        print("[G2 \(engineLabel) prose \(clip.id)] bad=\(badTokens) missing=\(missingProse) (\(totalMs) ms, asr \(asrMs) ms, boost \(boostMs) ms, fmt \(fmtMs) ms)")
                        print("    p2:   \(phase2Out.insertionText)")
                    }
                }

                var baseEditsOpt: Int?
                var p2EditsOpt: Int?
                var refWordsOpt: Int?
                if let ref = clip.referenceText, !ref.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let bStat = g2WordErrorStats(reference: ref, hypothesis: baselineOut.insertionText)
                    let pStat = g2WordErrorStats(reference: ref, hypothesis: phase2Out.insertionText)
                    baseEditsOpt = bStat.edits
                    p2EditsOpt = pStat.edits
                    refWordsOpt = bStat.refWords
                    totalBaseEdits += bStat.edits
                    totalP2Edits += pStat.edits
                    totalRefWords += bStat.refWords
                }

                clipReports.append(G2ClipReport(
                    id: clip.id,
                    kind: clip.kind,
                    voice: clip.voice,
                    category: clip.category,
                    audioMs: samples.count / 16,
                    rawText: rawText,
                    baselineText: baselineOut.insertionText,
                    phase2Text: phase2Out.insertionText,
                    expectedTokens: clip.expectedTokens,
                    baselineTokenHits: bHits,
                    phase2TokenHits: pHits,
                    missedPhase2Tokens: missed,
                    proseBadTokens: badTokens,
                    proseMissingTokens: missingProse,
                    baselineWEREdits: baseEditsOpt,
                    phase2WEREdits: p2EditsOpt,
                    referenceWords: refWordsOpt,
                    asrMs: asrMs,
                    boostMs: boostMs,
                    fmtMs: fmtMs,
                    totalMs: totalMs
                ))
                fflush(nil)
            }

            if let parakeetStore { await parakeetStore.unloadDictationModel() }
            if let cohereStore { await cohereStore.unloadDictationModel() }

            let asrP50 = g2Percentile(asrLatenciesMs, 0.50)
            let asrP95 = g2Percentile(asrLatenciesMs, 0.95)
            let p50 = g2Percentile(phase2LatenciesMs, 0.50)
            let p95 = g2Percentile(phase2LatenciesMs, 0.95)
            let maxMs = phase2LatenciesMs.max() ?? 0
            let basePct = totalCodeTokens > 0 ? Double(baselineCodeHits) * 100.0 / Double(totalCodeTokens) : 0
            let p2Pct = totalCodeTokens > 0 ? Double(phase2CodeHits) * 100.0 / Double(totalCodeTokens) : 0
            let baseWER: Double? = totalRefWords > 0 ? Double(totalBaseEdits) / Double(totalRefWords) : nil
            let p2WER: Double? = totalRefWords > 0 ? Double(totalP2Edits) / Double(totalRefWords) : nil
            let pass = phase2CodeHits >= baselineCodeHits
                && (totalCodeTokens == 0 || phase2CodeHits > baselineCodeHits || p2Pct >= 95.0)
                && proseRegressions == 0
                && p95 < 300
            let werNote: String = if let baseWER, let p2WER {
                String(format: "; WER: base %.2f%% → dict %.2f%%", baseWER * 100.0, p2WER * 100.0)
            } else {
                ""
            }
            let falseRewriteRate: Double? = proseClipCount > 0 ? Double(proseFalseRewrites) / Double(proseClipCount) : nil
            let categoryReports = g2CategoryReports(clipReports)
            for category in categoryReports {
                let tokens = category.tokenHitRate.map { String(format: "%d/%d (%.1f%%)", category.phase2TokenHits, category.expectedTokens, $0 * 100.0) } ?? "–"
                let wer = category.phase2WER.map { String(format: "%.2f%% (%d/%d words)", $0 * 100.0, category.phase2WEREdits, category.referenceWords) } ?? "–"
                let failing = category.failingClips.isEmpty ? "" : "; failing: " + category.failingClips.joined(separator: ", ")
                print("[G2 CATEGORY \(engineLabel)] \(category.category): clips \(category.clipCount); exact tokens \(tokens); WER \(wer); prose false rewrites \(category.proseFalseRewrites)\(failing)")
            }
            print(String(
                format: "[G2 SUMMARY %@ (%@)] code exact tokens: baseline %d/%d (%.1f%%) → phase2 %d/%d (%.1f%%)%@; prose regressions: %d; prose false rewrites: %d/%d (%.1f%%); decode+boost+fmt p50 %d ms, p95 %d ms (asr p95 %d ms); gate: %@",
                engineLabel, variantLabel,
                baselineCodeHits, totalCodeTokens, basePct, phase2CodeHits, totalCodeTokens, p2Pct,
                werNote, proseRegressions, proseFalseRewrites, proseClipCount, (falseRewriteRate ?? 0) * 100.0,
                p50, p95, asrP95, pass ? "PASS" : "FAIL"
            ))
            fflush(nil)

            reports.append(G2EngineReport(
                engine: engineLabel,
                variant: variantLabel,
                backend: backendLabel,
                ctcInstalled: engineChoice == .parakeet && ctcInstalled,
                clipCount: loadedClips.count,
                totalCodeTokens: totalCodeTokens,
                baselineCodeHits: baselineCodeHits,
                phase2CodeHits: phase2CodeHits,
                baselineCodeHitRate: totalCodeTokens > 0 ? Double(baselineCodeHits) / Double(totalCodeTokens) : 0,
                phase2CodeHitRate: totalCodeTokens > 0 ? Double(phase2CodeHits) / Double(totalCodeTokens) : 0,
                baselineWER: baseWER,
                phase2WER: p2WER,
                proseRegressions: proseRegressions,
                proseClipCount: proseClipCount,
                proseFalseRewrites: proseFalseRewrites,
                proseFalseRewriteRate: falseRewriteRate,
                categories: categoryReports,
                asrP50Ms: asrP50,
                asrP95Ms: asrP95,
                totalP50Ms: p50,
                totalP95Ms: p95,
                totalMaxMs: maxMs,
                gatePass: pass,
                clips: clipReports
            ))
        }

        if let jsonOutPath {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let outData = try encoder.encode(reports)
            try outData.write(to: URL(fileURLWithPath: jsonOutPath), options: .atomic)
            print("[G2] Wrote JSON report to \(jsonOutPath)")
        }

        if !noGateFail, let first = reports.first, !first.gatePass {
            throw VerificationError("Gate G2 did not pass for \(first.engine) (phase2 \(first.phase2CodeHits)/\(first.totalCodeTokens) vs baseline \(first.baselineCodeHits)/\(first.totalCodeTokens), proseRegressions=\(first.proseRegressions), p95=\(first.totalP95Ms) ms).")
        }
    }

    private static func verifyCohere(
        _ prepared: AudioImportService.PreparedImport,
        args: [String],
        modelsRoot: URL,
        log: AppLog
    ) async throws {
        let effectiveModelsRoot = (try argumentValue(for: "--cohere-models-root", in: args))
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? modelsRoot
        let cohereRoot = effectiveModelsRoot.appendingPathComponent("Cohere", isDirectory: true)
        let cohereMetalRoot = effectiveModelsRoot.appendingPathComponent("CohereMetal", isDirectory: true)
        let store = CohereModelStore(
            modelsRootURL: cohereRoot,
            metalModelsRootURL: cohereMetalRoot,
            quantizedUpgrade: args.contains("--quantize-cohere-metal") ? .synchronous : .off,
            log: log
        )
        let requested = try argumentValue(for: "--cohere-variant", in: args) ?? "both"
        let variants: [String] = requested == "both"
            ? [CohereModelCatalog.cohereNanoID, CohereModelCatalog.cohere2BID]
            : [requested]

        if args.contains("--download-cohere-metal") {
            guard variants.count == 1, let variant = variants.first else {
                throw VerificationError("--download-cohere-metal requires a single --cohere-variant.")
            }
            let d0 = ContinuousClock.now
            let dest = try await store.downloadModel(variant: variant, forceMetal4: true) { fraction in
                let pct = Int((fraction * 100).rounded())
                if pct % 20 == 0 || pct == 100 {
                    print("[Download] Cohere '\(variant)' Metal 4: \(pct)%")
                    fflush(nil)
                }
            }
            let dMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - d0)
            print("[OK] Downloaded & converted Cohere Metal 4 '\(variant)' at \(dest.path) in \(dMs) ms")
            fflush(nil)
        }

        if let snapshotPath = try argumentValue(for: "--convert-cohere-snapshot", in: args) {
            guard variants.count == 1, let variant = variants.first else {
                throw VerificationError("--convert-cohere-snapshot requires a single --cohere-variant.")
            }
            let c0 = ContinuousClock.now
            let dest = try await store.installMetalModel(
                fromLocalSnapshot: URL(fileURLWithPath: snapshotPath, isDirectory: true),
                variant: variant
            )
            let cMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - c0)
            print("[OK] Converted HuggingFace snapshot → Metal 4 '\(variant)' at \(dest.path) in \(cMs) ms")
            fflush(nil)
        }

        var turns: [DiarizedTurn]?
        if args.contains("--with-diarize") {
            let diarizer = SpeakerDiarizationService(
                modelsRootURL: modelsRoot.appendingPathComponent("Diarizer", isDirectory: true),
                log: log
            )
            let d0 = ContinuousClock.now
            turns = try await diarizer.diarize(audioURL: prepared.audioURL)
            let dMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - d0)
            print("[OK] Diarized \(turns?.count ?? 0) turn(s) in \(dMs) ms")
        }

        for variant in variants {
            guard let backend = store.installedBackend(for: variant) else {
                throw VerificationError("Cohere model '\(variant)' is not installed at \(store.metalModelDirectory(for: variant).path) or \(store.modelDirectory(for: variant).path)")
            }
            let v0 = ContinuousClock.now
            switch backend {
            case .metal4:
                let tensorCount = try store.verifyInstalledMetal(variant: variant)
                let vMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - v0)
                print("[OK] Cohere '\(variant)' Metal 4 verified (\(tensorCount) tensors in \(vMs) ms)")
            case .coreML:
                let verifiedCount = try store.verifyInstalledSHA256(variant: variant)
                let vMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - v0)
                print("[OK] Cohere '\(variant)' Core ML SHA256SUMS verified (\(verifiedCount) files in \(vMs) ms)")
            }

            let engine = CohereTranscriptionEngine(modelVariant: variant, modelStore: store)
            let t0 = ContinuousClock.now
            let transcript = try await engine.transcribe(
                recordingId: prepared.manifest.id,
                audioURL: prepared.audioURL,
                locale: nil,
                diarizedTurns: turns
            )
            let elapsedMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - t0)
            guard !transcript.plainText.isEmpty else {
                throw VerificationError("Cohere '\(variant)' produced an empty transcript.")
            }
            let actualBackend = await store.batchRunnerBackend(for: variant) ?? backend
            if actualBackend != backend {
                print("[WARN] Cohere '\(variant)' expected [\(backend.displayName)] on disk but ran on [\(actualBackend.displayName)] (fallback)")
            }
            let speakers = Set(transcript.segments.compactMap(\.speaker)).sorted()
            let rtf = prepared.manifest.durationMs > 0
                ? Double(elapsedMs) / Double(prepared.manifest.durationMs)
                : 0
            print(String(
                format: "[OK] Cohere '%@' [%@]: %d segment(s), speakers=%@, %d ms (RTF %.3f / %.1fx RT)",
                variant, actualBackend.displayName, transcript.segments.count, speakers.joined(separator: ","), elapsedMs, rtf, rtf > 0 ? 1.0 / rtf : 0
            ))
            print("    text: \(transcript.plainText.prefix(240))")
            fflush(nil)
        }
        await store.unloadCachedRunner()
    }

    /// This process's physical footprint in MB (what memory limits count).
    private static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    private static func verifyFastLocalCleanup() async throws {
        var prefs = MacDictationPreferences()
        prefs.cleanupTier = .localTagger
        for (bundleID, expectsStage) in [
            ("com.apple.Notes", true), ("net.whatsapp.WhatsApp", true), ("com.apple.Terminal", false),
            ("com.t3tools.t3code", false), ("com.kmedved.darko-display.viewer", false), ("com.google.Chrome", false),
        ] {
            let resolution = MacDictationCleanupFactory.resolve(
                preferences: prefs, targetBundleID: bundleID, isSecure: false, hasSelectionForEdit: false
            )
            guard (resolution.stage is CleanupTaggerStage) == expectsStage, !resolution.usesCloud else {
                throw VerificationError("Fast Local routing wrong for \(bundleID)")
            }
        }
        let secure = MacDictationCleanupFactory.resolve(
            preferences: prefs, targetBundleID: "com.apple.Notes", isSecure: true, hasSelectionForEdit: false
        )
        guard secure.stage == nil else { throw VerificationError("Fast Local ran in a secure field") }
        print("[OK] Fast Local routing: chat/mail/notes only; Terminal, T3 Code, Darko Viewer, Chrome and secure fields stay Rules Only")

        let root = MacCleanupTaggerService.modelRoot
        let installStart = ContinuousClock.now
        try await CleanupTaggerModel.install(root: root)
        print("[OK] Fast Local model installed at \(CleanupTaggerModel.directory(in: root).path) (\(MacDictationTranscriber.milliseconds(ContinuousClock.now - installStart)) ms)")
        let tagger = MacCleanupTaggerService.sharedTagger
        tagger.unload()
        try await Task.sleep(for: .milliseconds(50))
        let before = footprintMB()
        let loadStart = ContinuousClock.now
        guard await tagger.warm() else { throw VerificationError("Fast Local model did not load") }
        let loadMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - loadStart)
        print(String(format: "[OK] Fast Local loaded in %d ms; footprint %.1f -> %.1f MB (+%.1f MB)", loadMs, before, footprintMB(), footprintMB() - before))

        let notes = MacDictationCleanupFactory.resolve(
            preferences: prefs, targetBundleID: "com.apple.Notes", isSecure: false, hasSelectionForEdit: false
        )
        for (raw, expected) in [
            ("um so we can uh ship today", "So we can ship today."),
            ("send the report on Tuesday, no wait, Wednesday", "Send the report on Wednesday."),
            ("turn off the feature flag, wait, no, leave it on but lower the rollout to ten percent", nil),
        ] as [(String, String?)] {
            let start = ContinuousClock.now
            let output = await DictationPipeline.process(
                DictationPipeline.Input(
                    rawText: raw, appBundleID: "com.apple.Notes", textBefore: nil, textAfter: nil,
                    preferences: prefs, applyCleanupGuards: true
                ),
                cleanup: notes.stage,
                cleanupDeadline: notes.deadline
            )
            let ms = MacDictationTranscriber.milliseconds(ContinuousClock.now - start)
            print("[Fast Local] \(ms) ms total, cleanup \(output.cleanupMs) ms, \(output.cleanup.rawValue): \"\(output.insertionText)\"")
            if let expected, output.insertionText != expected {
                throw VerificationError("Fast Local produced \"\(output.insertionText)\", expected \"\(expected)\"")
            }
            if expected == nil, output.insertionText.localizedCaseInsensitiveContains("feature Leave") {
                throw VerificationError("Fast Local cut a self-correction short: \(output.insertionText)")
            }
        }
        print("[OK] Fast Local cleaned fillers and a self-correction, and kept a misbounded correction as spoken")
    }

    private static func verifyCleanup() async throws {
        let availability = FoundationModelsCleanupStage.availabilityDescription()
        print("[Cleanup] Apple Foundation Models availability: available=\(availability.available) (\(availability.label))")

        // 1. Offline / refusal cloud fallback invariant: must always fall back cleanly to on-device formatter.
        let offlineClient = CloudCleanupClient { _ in
            throw URLError(.notConnectedToInternet)
        }
        let offlineStage = CloudCleanupStage(
            config: DictationCloudCleanupConfig(model: .gemini35FlashLite),
            extraDeniedBundleIDs: [],
            apiKeyProvider: { _ in "AIza-offline-test" },
            client: offlineClient
        )
        let fallbackOut = await DictationPipeline.process(
            DictationPipeline.Input(
                rawText: "ship the release tomorrow",
                appBundleID: "com.apple.TextEdit",
                textBefore: nil,
                textAfter: nil,
                preferences: MacDictationPreferences()
            ),
            cleanup: offlineStage,
            cleanupDeadline: .milliseconds(1_000)
        )
        guard fallbackOut.cleanup == .failed, fallbackOut.insertionText == "Ship the release tomorrow." else {
            throw VerificationError("Offline cloud fallback failed: outcome=\(fallbackOut.cleanup), text=\(fallbackOut.insertionText)")
        }
        print("[OK] Offline cloud cleanup fell back cleanly to on-device rules: \"\(fallbackOut.insertionText)\"")

        // 2. Password manager deny-list check: must never allow cloud stage.
        var cloudPrefs = MacDictationPreferences()
        cloudPrefs.cleanupTier = .anthropicCloud
        let deniedRes = MacDictationCleanupFactory.resolve(
            preferences: cloudPrefs,
            targetBundleID: "com.1password.1password",
            isSecure: false,
            hasSelectionForEdit: false
        )
        guard deniedRes.stage == nil, !deniedRes.usesCloud else {
            throw VerificationError("Password manager deny-list did not block cloud cleanup!")
        }
        let nilBundleRes = MacDictationCleanupFactory.resolve(
            preferences: cloudPrefs,
            targetBundleID: nil,
            isSecure: false,
            hasSelectionForEdit: false
        )
        guard nilBundleRes.stage == nil, !nilBundleRes.usesCloud else {
            throw VerificationError("Unknown (nil) bundle ID did not fail closed for cloud cleanup!")
        }
        print("[OK] Password manager deny-list blocked cloud cleanup for com.1password.1password and nil bundle ID")

        // 2b. Fast Local (Hex's CleanupTaggerV3.1): routing, then the real model end to end.
        try await verifyFastLocalCleanup()

        // 2c. Automatic + opt-in BYOK Cloud allowlist & legacy model reconciliation.
        var autoCloudPrefs = MacDictationPreferences()
        autoCloudPrefs.cleanupTier = .automatic
        autoCloudPrefs.cloudCleanup.useCloudInAutomatic = true
        for (bundleID, title, expected) in [
            ("net.whatsapp.WhatsApp", nil, DictationCleanupTier.anthropicCloud),
            ("com.apple.Notes", nil, DictationCleanupTier.anthropicCloud),
            ("com.apple.Terminal", nil, DictationCleanupTier.rulesOnly),
            ("com.t3tools.t3code", nil, DictationCleanupTier.rulesOnly),
            ("com.kmedved.darko-display.viewer", nil, DictationCleanupTier.rulesOnly),
            ("com.google.Chrome", "M5 - Chrome Remote Desktop", DictationCleanupTier.rulesOnly),
        ] as [(String, String?, DictationCleanupTier)] {
            let resolved = autoCloudPrefs.resolvedCleanupTier(
                forBundleID: bundleID,
                windowTitle: title,
                hasConfiguredCloudKey: true
            )
            guard resolved == expected else {
                throw VerificationError("Automatic+BYOK routing wrong for \(bundleID): got \(resolved), expected \(expected)")
            }
        }
        guard DictationCloudCleanupConfig.reconciledModel(current: .opus55, configuredProviders: [.google]) == .gemini35FlashLite else {
            throw VerificationError("Legacy opus55 -> gemini35FlashLite reconciliation failed")
        }
        print("[OK] Automatic+BYOK routing (chat/notes -> Cloud; Terminal/T3 Code/Darko Viewer/CRD -> Rules Only) and legacy model reconciliation verified")

        // 3. On-device Apple Foundation Models real inference (when Apple Intelligence is available on this Mac).
        if availability.available {
            let fmStage = FoundationModelsCleanupStage()
            var fmPrefs = MacDictationPreferences()
            fmPrefs.cleanupTier = .foundationModels
            fmPrefs.vocabulary = DictationVocabulary(terms: ["Afterword", "CloudKit"])

            let t0 = ContinuousClock.now
            let selfCorrectionOut = await DictationPipeline.process(
                DictationPipeline.Input(
                    rawText: "let's ship Afterword on Tuesday, actually make that Wednesday at three",
                    appBundleID: "com.apple.mail",
                    textBefore: nil,
                    textAfter: nil,
                    preferences: fmPrefs
                ),
                cleanup: fmStage,
                cleanupDeadline: .seconds(8)
            )
            let scMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - t0)
            print("[OK] Foundation Models self-correction (\(scMs) ms, outcome=\(selfCorrectionOut.cleanup.rawValue)): \"\(selfCorrectionOut.insertionText)\"")

            let t1 = ContinuousClock.now
            var editPrefs = fmPrefs
            editPrefs.editModeEnabled = true
            let editOut = await DictationPipeline.process(
                DictationPipeline.Input(
                    rawText: "make this shorter and more direct",
                    appBundleID: "com.apple.TextEdit",
                    textBefore: nil,
                    textAfter: nil,
                    selectedText: "I was just writing to let you know that I think we might possibly want to consider moving the meeting to Thursday afternoon if everyone is okay with that.",
                    isSecureTarget: false,
                    preferences: editPrefs
                ),
                cleanup: fmStage,
                cleanupDeadline: .seconds(8)
            )
            let editMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - t1)
            print("[OK] Foundation Models Select-to-Rewrite (\(editMs) ms, outcome=\(editOut.cleanup.rawValue)): \"\(editOut.insertionText)\"")
            guard selfCorrectionOut.cleanup == .applied, editOut.cleanup == .applied else {
                throw VerificationError("Foundation Models cleanup did not apply (sc=\(selfCorrectionOut.cleanup), edit=\(editOut.cleanup))")
            }
        } else {
            print("[INFO] Skipping live Foundation Models inference on this Mac (\(availability.label))")
        }

        // 4. Optional live BYOK Gemini 3.5 Flash-Lite cleanup check when AFTERWORD_VERIFY_GEMINI_KEY is supplied.
        if let rawKey = ProcessInfo.processInfo.environment["AFTERWORD_VERIFY_GEMINI_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawKey.isEmpty {
            let liveStage = CloudCleanupStage(
                config: DictationCloudCleanupConfig(model: .gemini35FlashLite, useCloudInAutomatic: true),
                extraDeniedBundleIDs: [],
                apiKeyProvider: { provider in provider == .google ? rawKey : nil }
            )
            var livePrefs = MacDictationPreferences()
            livePrefs.cleanupTier = .automatic
            livePrefs.cloudCleanup = DictationCloudCleanupConfig(model: .gemini35FlashLite, useCloudInAutomatic: true)
            livePrefs.vocabulary = DictationVocabulary(terms: ["Afterword", "CloudKit"])

            let tCloud = ContinuousClock.now
            let cloudOut = await DictationPipeline.process(
                DictationPipeline.Input(
                    rawText: "um let's ship Afterword on Tuesday, actually make that Wednesday and double check their coming too",
                    appBundleID: "com.apple.Notes",
                    textBefore: nil,
                    textAfter: nil,
                    preferences: livePrefs
                ),
                cleanup: liveStage,
                cleanupDeadline: .seconds(6)
            )
            let cloudMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - tCloud)
            print("[OK] Live BYOK Gemini 3.5 Flash-Lite (\(cloudMs) ms, outcome=\(cloudOut.cleanup.rawValue)): \"\(cloudOut.insertionText)\"")
            guard cloudOut.cleanup == .applied else {
                throw VerificationError("Live BYOK Gemini 3.5 Flash-Lite cleanup did not apply (outcome=\(cloudOut.cleanup))")
            }
            guard cloudOut.insertionText.contains("Wednesday"), cloudOut.insertionText.contains("Afterword") else {
                throw VerificationError("Live BYOK Gemini output missed expected content: \"\(cloudOut.insertionText)\"")
            }
        } else {
            print("[INFO] Skipping live BYOK Gemini check (set AFTERWORD_VERIFY_GEMINI_KEY to run)")
        }
    }

    @MainActor
    private final class LevelCount {
        var count = 0
    }

    private static func argumentValue(for flag: String, in args: [String]) throws -> String? {
        guard let index = args.firstIndex(of: flag) else { return nil }
        guard args.indices.contains(index + 1), !args[index + 1].isEmpty, !args[index + 1].hasPrefix("--") else {
            throw VerificationError("Missing value for \(flag).")
        }
        return args[index + 1]
    }

    private static func verifyEngines(
        _ prepared: AudioImportService.PreparedImport,
        parakeet: ParakeetTranscriptionEngine,
        whisperStore: WhisperKitModelStore,
        variant: String
    ) async throws {
        let locale = Locale(identifier: "en_US")
        if #available(macOS 26.0, *) {
            let apple = AppleSpeechTranscriptionEngine(automaticallyDownloadsModel: true)
            do {
                _ = try await transcribe(prepared, using: apple, label: "Apple Speech", locale: locale)
            } catch {
                print("[WARN] Apple Speech failed: \(error.localizedDescription)")
            }
        }
        let whisper = WhisperKitTranscriptionEngine(
            modelVariant: variant,
            modelStore: whisperStore,
            downloadProgressHandler: { [bucket = LockBox()] _, fraction in
                reportDownloadProgress(fraction, model: "WhisperKit", bucket: bucket)
            }
        )
        _ = try await transcribe(prepared, using: whisper, label: "WhisperKit '\(variant)'", locale: locale)
        _ = try await transcribe(prepared, using: parakeet, label: "Parakeet", locale: locale)
    }

    private static func verifyDenoise(
        _ prepared: AudioImportService.PreparedImport,
        quality: DenoiseQuality,
        parakeet: ParakeetTranscriptionEngine,
        whisperStore: WhisperKitModelStore,
        variant: String,
        service: AudioDenoiseService
    ) async throws {
        let before = try await transcribe(prepared, using: parakeet, label: "Before Denoising (Parakeet)")
        let result = try await service.denoiseToTemporaryWAV(
            from: prepared.audioURL, quality: quality,
            downloadProgressHandler: { [bucket = LockBox()] fraction in
                reportDownloadProgress(fraction, model: "Denoiser", bucket: bucket)
            }
        )
        defer { try? FileManager.default.removeItem(at: result.tempDirectoryURL) }

        let rtf = result.processingSeconds / result.durationSeconds
        print(String(
            format: "[Denoise %@] duration %.3f s, processing %.3f s, RTF %.3f, RMS %.1f → %.1f dBFS",
            result.quality.rawValue, result.durationSeconds, result.processingSeconds, rtf,
            result.inputRMSdB, result.outputRMSdB
        ))
        print("[Denoise] usedFallbackOriginalPCM=\(result.usedFallbackOriginalPCM)")

        if !result.usedFallbackOriginalPCM {
            let cleaned = try AVAudioFile(forReading: result.audioURL)
            let rate = AudioDenoiseService.targetSampleRate
            let expectedFrames = AVAudioFramePosition((result.durationSeconds * rate).rounded())
            guard result.audioURL.pathExtension.lowercased() == "wav",
                  cleaned.fileFormat.sampleRate == rate,
                  cleaned.fileFormat.channelCount == 1,
                  cleaned.fileFormat.commonFormat == .pcmFormatInt16,
                  cleaned.length > 0, cleaned.length == expectedFrames else {
                throw VerificationError("Cleaned WAV has \(cleaned.length) frames at \(cleaned.fileFormat.sampleRate) Hz. Expected \(expectedFrames) frames of 16-bit mono PCM at \(rate) Hz.")
            }
            print("[OK] Cleaned WAV has exactly \(cleaned.length) samples at \(Int(rate)) Hz (\(result.durationSeconds) s)")
        }

        let after = try await transcribe(prepared, using: parakeet, label: "After Denoising (Parakeet)", audioURL: result.audioURL)
        printComparison(before: before.plainText, after: after.plainText)

        let installed = await whisperStore.installedVariants()
        let installedVariant = installed.contains(variant)
            ? variant : WhisperModelCatalog.presets.map(\.id).first(where: installed.contains)
        if let installedVariant {
            let whisper = WhisperKitTranscriptionEngine(modelVariant: installedVariant, modelStore: whisperStore)
            _ = try await transcribe(
                prepared, using: whisper, label: "After Denoising (WhisperKit '\(installedVariant)')", audioURL: result.audioURL
            )
        } else {
            print("[SKIP] WhisperKit comparison requires an installed model.")
        }
        if result.usedFallbackOriginalPCM {
            throw VerificationError("The safety check retained the original audio, so the cleaned WAV could not be verified.")
        }
    }

    private static func verifyDiarization(
        _ prepared: AudioImportService.PreparedImport,
        parakeet: ParakeetTranscriptionEngine,
        service: SpeakerDiarizationService
    ) async throws {
        let start = Date()
        let turns = try await service.diarize(
            audioURL: prepared.audioURL,
            downloadProgressHandler: { [bucket = LockBox()] fraction in
                reportDownloadProgress(fraction, model: "Diarizer", bucket: bucket)
            }
        )
        let count = Set(turns.map(\.speakerId)).count
        let elapsed = String(format: "%.3f", Date().timeIntervalSince(start))
        print("[Diarize] \(count) speakers, \(turns.count) turns, \(elapsed) s")
        for turn in turns {
            print(String(format: "%@ [%.3f–%.3f s]", turn.speakerId, Double(turn.startMs) / 1_000, Double(turn.endMs) / 1_000))
        }

        let txStart = Date()
        let labeled = try await parakeet.transcribe(
            recordingId: prepared.manifest.id,
            audioURL: prepared.audioURL,
            locale: nil,
            diarizedTurns: turns
        )
        let txElapsed = String(format: "%.3f", Date().timeIntervalSince(txStart))
        print("[OK] Parakeet word-aligned (\(txElapsed) s, \(labeled.segments.count) segments)")
        guard labeled.segments.contains(where: { $0.speaker != nil }) else {
            throw VerificationError("Diarization yielded no speaker-aligned transcript segments.")
        }
        print(labeled.markdownText(
            title: AfterwordFormatters.displayTitle(for: prepared.manifest),
            createdAt: prepared.manifest.createdAt,
            deviceName: prepared.manifest.sourceDevice.displayName,
            engineDisplayName: "Parakeet"
        ))
    }

    private static func verifyVideo(
        _ prepared: AudioImportService.PreparedImport,
        sourceURL: URL,
        parakeet: ParakeetTranscriptionEngine
    ) async throws {
        let tracks = try await AVURLAsset(url: sourceURL).loadTracks(withMediaType: .video)
        guard !tracks.isEmpty else { throw VerificationError("The source has no video track.") }

        let manifest = prepared.manifest
        let archive = try AVAudioFile(forReading: prepared.audioURL)
        let durationMs = Int((Double(archive.length) / archive.fileFormat.sampleRate * 1_000).rounded())
        let bytes = Int64((try prepared.audioURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let digest = try AudioDigest.sha256Hex(fileURL: prepared.audioURL)
        guard manifest.audioFilename == AudioCaptureConfiguration.adtsAACFilename,
              archive.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC,
              durationMs > 0, durationMs == manifest.durationMs,
              bytes > 0, bytes == manifest.audioByteCount, digest == manifest.audioSHA256 else {
            throw VerificationError("Extracted audio does not match the manifest's ADTS format, duration, byte count, or SHA-256.")
        }
        print("[OK] Extracted ADTS AAC, \(durationMs) ms, \(bytes) bytes, SHA-256 \(digest)")
        _ = try await transcribe(prepared, using: parakeet, label: "Video audio (Parakeet)")
    }

    private static func transcribe(
        _ prepared: AudioImportService.PreparedImport,
        using engine: any TranscriptionEngine,
        label: String,
        audioURL: URL? = nil,
        locale: Locale? = nil
    ) async throws -> Transcript {
        let start = Date()
        let transcript = try await engine.transcribe(
            recordingId: prepared.manifest.id, audioURL: audioURL ?? prepared.audioURL, locale: locale
        )
        let elapsed = String(format: "%.3f", Date().timeIntervalSince(start))
        let validRanges = transcript.segments.allSatisfy { $0.endMs > $0.startMs }
        let monotonic = zip(transcript.segments, transcript.segments.dropFirst()).allSatisfy { $0.startMs <= $1.startMs }
        let span = transcript.segments.first.flatMap { first in
            transcript.segments.last.map { "\(first.startMs)..\($0.endMs)ms" }
        } ?? "empty"
        print("[OK] \(label) (\(elapsed) s, \(transcript.segments.count) segments, span \(span), validRanges=\(validRanges), monotonic=\(monotonic)): \(transcript.plainText)")
        fflush(nil)
        return transcript
    }

    private static func printComparison(before: String, after: String) {
        let width = 56
        func rows(_ text: String) -> [String] {
            text.split(separator: "\n").flatMap { line in
                var remaining = line
                var rows: [String] = []
                while !remaining.isEmpty {
                    let chunk = remaining.prefix(width)
                    rows.append(String(chunk))
                    remaining = remaining.dropFirst(chunk.count)
                }
                return rows
            }
        }

        let left = ["Before Denoising (Parakeet)"] + rows(before)
        let right = ["After Denoising (Parakeet)"] + rows(after)
        for index in 0..<max(left.count, right.count) {
            let row = index < left.count ? left[index] : ""
            let padding = String(repeating: " ", count: width - row.count)
            print("\(row)\(padding) | \(index < right.count ? right[index] : "")")
        }
    }

    private nonisolated static func reportDownloadProgress(_ fraction: Double, model: String, bucket: LockBox) {
        guard fraction.isFinite else { return }
        let percent = Int((min(max(0, fraction), 1) * 100).rounded())
        if bucket.shouldEmit(percent) {
            print("[\(model) download] \(percent)%")
            fflush(nil)
        }
    }

    private final class LockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var lastPrinted: Int = -10
        func shouldEmit(_ pct: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if pct > lastPrinted && (pct == 100 || pct >= lastPrinted + 10) {
                lastPrinted = pct
                return true
            }
            return false
        }
    }
}

// MARK: - Crash-safe ADTS capture (`--verify-aac-crash`)

/// Invariant 1 (never capture only into a close-written-index format) and invariant 4 (deleted
/// recordings can't resurrect), checked end to end against a real `SIGKILL`.
/// `scripts/verify-mac-aac-crash.sh` runs both phases:
///
/// - `--verify-aac-crash <path> --aac-crash-phase record [--aac-source tone|mic]
///   [--aac-record-seconds N]` writes ADTS AAC with `AudioCaptureConfiguration`'s capture
///   settings, through `AVAudioFile` from a synthetic tone (the `AVAudioEngine` backend's writer, no
///   microphone needed) or through `AVAudioRecorder` from the microphone (the Mac's primary
///   backend), never closing the file, and prints `[AAC] PROGRESS` lines until it's killed.
/// - `--verify-aac-crash <path> [--aac-crash-phase verify] [--aac-min-duration-ms N]
///   [--aac-expect-signal]` treats the killed file as launch recovery does (empty-draft policy,
///   `AVAudioFile` length, SHA-256), decodes every frame, opens it with `AVURLAsset`, then commits it
///   to a scratch `FileRecordingRepository` and checks that soft delete → tombstone fences off stale
///   transcripts, late audio retries, stale manifests, and restore.
extension MacEngineVerifier {
    private static func verifyAACCrash(_ url: URL, args: [String]) async throws {
        switch try argumentValue(for: "--aac-crash-phase", in: args) ?? "verify" {
        case "record":
            try await recordAACUntilKilled(url, args: args)
        case "verify":
            try await verifyRecoveredAAC(url, args: args)
        case let other:
            throw VerificationError("Unknown --aac-crash-phase '\(other)' (record or verify).")
        }
    }

    private static func recordAACUntilKilled(_ url: URL, args: [String]) async throws {
        let source = try argumentValue(for: "--aac-source", in: args) ?? "tone"
        let maxSeconds = try argumentValue(for: "--aac-record-seconds", in: args).flatMap(Double.init) ?? 30
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fileManager.removeItem(at: url)

        let settings = AudioCaptureConfiguration.voiceDefault.avAudioRecorderAACSettings()
        var toneFile: AVAudioFile?
        var recorder: AVAudioRecorder?
        switch source {
        case "tone":
            toneFile = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        case "mic":
            let micRecorder = try AVAudioRecorder(url: url, settings: settings)
            guard micRecorder.prepareToRecord(), micRecorder.record() else {
                throw VerificationError("AVAudioRecorder ADTS did not start (microphone permission?).")
            }
            recorder = micRecorder
        default:
            throw VerificationError("Unknown --aac-source '\(source)' (tone or mic).")
        }
        print("[AAC] RECORDING pid=\(getpid()) source=\(source) \(url.path)")
        fflush(nil)

        let start = ContinuousClock.now
        var writtenFrames: Int64 = 0
        while ContinuousClock.now - start < .seconds(maxSeconds) {
            if let toneFile {
                // 100 ms of a two-tone signal per tick, written in real time like a live tap.
                let format = toneFile.processingFormat
                let frames = AVAudioFrameCount(format.sampleRate / 10)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
                      let channel = buffer.floatChannelData?[0] else {
                    throw VerificationError("Could not allocate a tone buffer.")
                }
                buffer.frameLength = frames
                for index in 0..<Int(frames) {
                    let t = Double(writtenFrames + Int64(index)) / format.sampleRate
                    channel[index] = Float(0.25 * sin(2 * .pi * 440 * t) + 0.1 * sin(2 * .pi * 660 * t))
                }
                try toneFile.write(from: buffer)
                writtenFrames += Int64(frames)
            }
            try await Task.sleep(for: .milliseconds(100))
            let bytes = ((try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
            let elapsedMs = MacDictationTranscriber.milliseconds(ContinuousClock.now - start)
            print("[AAC] PROGRESS bytes=\(bytes) ms=\(elapsedMs)")
            fflush(nil)
        }
        recorder?.stop()
        throw VerificationError(
            "Recorded \(Int(maxSeconds)) s without being killed; scripts/verify-mac-aac-crash.sh sends SIGKILL mid-recording."
        )
    }

    private static func verifyRecoveredAAC(_ url: URL, args: [String]) async throws {
        let minDurationMs = try argumentValue(for: "--aac-min-duration-ms", in: args).flatMap(Int.init) ?? 500
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else {
            throw VerificationError("No recording at \(url.path).")
        }
        let byteCount = ((try fileManager.attributesOfItem(atPath: url.path))[.size] as? NSNumber)?.int64Value ?? 0

        // The ADTS stream itself: frame-by-frame sync words, so a killed writer leaves at most one
        // partial frame at the end and nothing unreadable before it.
        let scan = scanADTS(try Data(contentsOf: url, options: .mappedIfSafe))
        guard scan.frames > 0 else {
            throw VerificationError("No complete ADTS frames in \(byteCount) bytes (sync lost at byte \(scan.validBytes)).")
        }
        let streamMs = scan.sampleRate.map { scan.frames * 1_024 * 1_000 / $0 } ?? 0
        print("[OK] ADTS stream: \(scan.frames) complete frames (~\(streamMs) ms at \(scan.sampleRate ?? 0) Hz), \(byteCount - Int64(scan.validBytes)) trailing bytes after the last complete frame")

        // Exactly what launch recovery does with a killed draft.
        guard !CaptureHealthPolicy.isEmptyDraft(isADTS: true, byteCount: byteCount, knownWrittenFrames: nil) else {
            throw VerificationError("Recovery would discard this draft as empty (\(byteCount) bytes).")
        }
        let audioFile = try AVAudioFile(forReading: url)
        let sampleRate = audioFile.processingFormat.sampleRate
        guard audioFile.length > 0, sampleRate > 0 else {
            throw VerificationError("AVAudioFile reports no audio frames.")
        }
        let durationMs = Int((Double(audioFile.length) / sampleRate * 1_000.0).rounded())
        guard durationMs >= minDurationMs else {
            throw VerificationError("Recovered only \(durationMs) ms (expected at least \(minDurationMs) ms).")
        }
        print("[OK] AVAudioFile: \(audioFile.length) frames at \(Int(sampleRate)) Hz = \(durationMs) ms (\(byteCount) bytes)")

        // Decode every frame, as playback and transcription read it.
        guard let chunk = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: 4_096) else {
            throw VerificationError("Could not allocate a decode buffer.")
        }
        var decodedFrames: Int64 = 0
        var sumSquares = 0.0
        while audioFile.framePosition < audioFile.length {
            try audioFile.read(into: chunk)
            guard chunk.frameLength > 0 else { break }
            if let samples = chunk.floatChannelData?[0] {
                for index in 0..<Int(chunk.frameLength) {
                    sumSquares += Double(samples[index]) * Double(samples[index])
                }
            }
            decodedFrames += Int64(chunk.frameLength)
        }
        let rms = decodedFrames > 0 ? (sumSquares / Double(decodedFrames)).squareRoot() : 0
        guard decodedFrames == audioFile.length else {
            throw VerificationError("Decoded \(decodedFrames) of \(audioFile.length) frames.")
        }
        print(String(format: "[OK] Decoded all %lld frames (RMS %.3f)", decodedFrames, rms))
        if args.contains("--aac-expect-signal"), rms < 0.02 {
            throw VerificationError(String(format: "Decoded audio is near-silent (RMS %.4f); the tone did not survive.", rms))
        }

        let asset = AVURLAsset(url: url)
        let assetDuration = try await asset.load(.duration)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let assetMs = Int((assetDuration.seconds * 1_000).rounded())
        guard assetDuration.seconds.isFinite, assetMs > 0, !tracks.isEmpty else {
            throw VerificationError("AVURLAsset reports \(assetMs) ms and \(tracks.count) audio track(s).")
        }
        print("[OK] AVURLAsset: \(assetMs) ms, \(tracks.count) audio track(s)")

        try await verifyTombstoneFencing(audioURL: url, durationMs: durationMs, byteCount: byteCount)
        print("[AAC-CRASH] PASS: SIGKILL-truncated ADTS .aac recovered (\(durationMs) ms) and tombstone fencing held")
    }

    private static func verifyTombstoneFencing(audioURL: URL, durationMs: Int, byteCount: Int64) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AfterwordAACCrash-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = FileRecordingRepository(rootURL: root)
        let id = UUID()
        let start = Date()
        let manifest = RecordingManifest(
            id: id,
            createdAt: start,
            sourceDevice: .mac,
            audioFilename: AudioCaptureConfiguration.adtsAACFilename,
            durationMs: durationMs,
            audioByteCount: byteCount,
            audioSHA256: try AudioDigest.sha256Hex(fileURL: audioURL),
            localeIdentifier: "en_US",
            endReason: .recovered
        )
        func transcript(_ text: String) -> Transcript {
            Transcript(
                recordingId: id,
                engine: ParakeetModelCatalog.engineID,
                model: "parakeet-tdt-v3",
                localeIdentifier: "en_US",
                completedAt: Date(),
                segments: [TranscriptSegment(startMs: 0, endMs: durationMs, text: text)]
            )
        }

        let stored = try await repository.saveRecording(manifest: manifest, audioSourceURL: audioURL)
        guard stored.audioURL != nil else { throw VerificationError("The repository did not keep the recovered audio.") }
        try await repository.saveTranscript(transcript("Recovered after SIGKILL."))
        print("[OK] Committed the recovered recording and a transcript to a scratch repository")

        _ = try await repository.trashRecording(id: id, at: start.addingTimeInterval(1))
        try await expectFenced("a stale transcript while in Trash", id: id) {
            try await repository.saveTranscript(transcript("Stale while trashed."))
        }
        let tombstone = try await repository.purgeToTombstone(id: id, at: start.addingTimeInterval(2))
        guard tombstone.isTombstoned else { throw VerificationError("Purge did not leave a tombstone.") }
        try await expectFenced("a late transcript after purge (sync payload)", id: id) {
            try await repository.saveTranscript(transcript("Late transcript."), allowTrashed: true)
        }
        try await expectFenced("a late audio retry of the same recording", id: id) {
            _ = try await repository.saveRecording(manifest: manifest, audioSourceURL: audioURL)
        }
        try await expectFenced("a stale live manifest from sync", id: id) {
            try await repository.saveManifestOnly(manifest)
        }
        try await expectFenced("restore from Trash", id: id) {
            _ = try await repository.restoreRecording(id: id)
        }
        let merged = try await repository.mergeRemoteManifest(manifest)
        guard merged.merged.isTombstoned else {
            throw VerificationError("Merging a stale live server manifest resurrected the recording.")
        }
        print("[OK] Fenced: a stale live server manifest merges back to the tombstone")

        guard let final = try await repository.loadRecording(id: id),
              final.manifest.isTombstoned, final.audioURL == nil, final.transcriptsByEngine.isEmpty else {
            throw VerificationError("The tombstone kept audio or transcripts.")
        }
        let listed = try await repository.listRecordings(includeTrashed: true)
        guard !listed.contains(where: { $0.id == id }) else {
            throw VerificationError("The purged recording is still listed.")
        }
        print("[OK] Tombstone holds no audio or transcripts and is hidden from the library")
    }

    private static func expectFenced(_ label: String, id: UUID, _ body: () async throws -> Void) async throws {
        do {
            try await body()
        } catch RecordingRepositoryError.recordingNotLive(let rejected) where rejected == id {
            print("[OK] Fenced: \(label)")
            return
        } catch {
            throw VerificationError("Tombstone fencing: \(label) failed with an unexpected error: \(error)")
        }
        throw VerificationError("Tombstone fencing: \(label) was accepted.")
    }

    /// Walks ADTS frame headers from the start: complete frames, the sample rate of the first, and
    /// how many bytes they cover (the rest is a partial frame cut off by the kill, or lost sync).
    private static func scanADTS(_ data: Data) -> (frames: Int, validBytes: Int, sampleRate: Int?) {
        let rates = [96_000, 88_200, 64_000, 48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 12_000, 11_025, 8_000, 7_350]
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var offset = 0
            var frames = 0
            var sampleRate: Int?
            while offset + 7 <= bytes.count {
                // 12-bit sync word, layer 00.
                guard bytes[offset] == 0xFF, bytes[offset + 1] & 0xF6 == 0xF0 else { break }
                let length = (Int(bytes[offset + 3] & 0x03) << 11) | (Int(bytes[offset + 4]) << 3) | (Int(bytes[offset + 5]) >> 5)
                guard length >= 7, offset + length <= bytes.count else { break }
                if sampleRate == nil {
                    let index = Int((bytes[offset + 2] >> 2) & 0x0F)
                    sampleRate = index < rates.count ? rates[index] : nil
                }
                frames += 1
                offset += length
            }
            return (frames, offset, sampleRate)
        }
    }
}

/// `--verify-asr-bench <manifest.jsonl> --bench-engine cohere-nano|cohere-2b|whisperkit --json-out <rows.jsonl>
///   [--bench-repeats N] [--bench-wake] [--cohere-models-root DIR] [--whisperkit-model-folder DIR] [--whisperkit-prompt-file FILE]`
///
/// Transcribes each `{"id", "wav"}` clip from 16 kHz samples already in memory, English, after one warm-up,
/// and writes `{"id", "hyp", "dur", "proc_s", "times_s", "distinct_hyps", "path"}` per clip plus
/// `<rows.jsonl>.meta.json` (load time, footprint). `proc_s` is wall clock around one transcription, the same
/// measure as upstream cohere-metal's `eval`. With `--bench-repeats N`, each clip runs N times back to back and
/// `distinct_hyps` counts how many different texts came out (1 = deterministic). `--bench-wake` fires Cohere's
/// push-to-talk GPU clock wake before each (untimed), as key-down does in real dictation. Cohere clips up to 30 s take the
/// dictation path (one window, no word timing); longer clips take the recording path (pause-aware windows + timing).
/// `--cohere-models-root` reads `Cohere/` and `CohereMetal/` from another folder (default: the app's Models folder).
extension MacEngineVerifier {
    private struct ASRBenchClip: Decodable {
        let id: String
        let wav: String
    }

    private struct ASRBenchRow: Encodable {
        let id: String
        let hyp: String
        let dur: Double
        let proc_s: Double
        let times_s: [Double]
        let distinct_hyps: Int
        let path: String
        /// Word timings from the 10 ms alignment heads (`--bench-timing`, Cohere only): [text, startMs, endMs].
        let words: [ASRBenchWord]?
    }

    private struct ASRBenchWord: Encodable {
        let w: String
        let s: Int
        let e: Int
    }

    private enum ASRBenchEngine {
        case cohere(CohereModelStore, variant: String)
        case whisperKit(WhisperKitBenchRunner)
        case parakeet(ParakeetTranscriptionEngine)
        case appleSpeech(any TranscriptionEngine)
        /// `--bench-path dictation`: Parakeet's warm push-to-talk decoder on 16 kHz samples.
        case parakeetDictation(ParakeetModelStore, variant: String)
        /// `--bench-path recording` with a WhisperKit catalog preset.
        case whisperKitEngine(WhisperKitTranscriptionEngine)
    }

    private static func benchSeconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private static func benchFootprintMB() -> (current: Double, peak: Double) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, 0) }
        return (Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576)
    }

    private static func benchTranscribe(
        _ engine: ASRBenchEngine,
        samples: [Float],
        url: URL,
        timing: Bool = false
    ) async throws -> (text: String, path: String, words: [ASRBenchWord]?) {
        func benchWords(_ pieces: [TimedTextPiece]) -> [ASRBenchWord] {
            pieces.map { ASRBenchWord(w: $0.text, s: $0.startMs, e: $0.endMs) }
        }
        switch engine {
        case .cohere(let store, let variant):
            let english = Locale(identifier: "en_US")
            if samples.count <= 30 * 16_000 {
                let out = try await store.transcribeDictationWindow(
                    samples: samples, locale: english, variant: variant, includeTiming: timing
                )
                return (out.text.trimmingCharacters(in: .whitespacesAndNewlines), "dictation", timing ? benchWords(out.words) : nil)
            }
            if timing {
                let pieces = try await store.transcribeWords(audioURL: url, locale: english, variant: variant)
                let text = pieces.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                return (text, "recording", benchWords(pieces))
            }
            let transcript = try await store.transcribe(
                recordingId: UUID(), audioURL: url, locale: english, variant: variant
            )
            return (transcript.plainText.trimmingCharacters(in: .whitespacesAndNewlines), "recording", nil)
        case .whisperKit(let runner):
            return (try await runner.transcribe(samples), "whisperkit", nil)
        case .parakeet(let engine):
            let transcript = try await engine.transcribe(
                recordingId: UUID(), audioURL: url, locale: Locale(identifier: "en_US")
            )
            return (transcript.plainText.trimmingCharacters(in: .whitespacesAndNewlines), "parakeet", nil)
        case .appleSpeech(let engine):
            let transcript = try await engine.transcribe(
                recordingId: UUID(), audioURL: url, locale: Locale(identifier: "en_US")
            )
            return (transcript.plainText.trimmingCharacters(in: .whitespacesAndNewlines), "apple-speech", nil)
        case .parakeetDictation(let store, let variant):
            // Push-to-talk pads clips shorter than FluidAudio's minimum the same way.
            let minimum = ParakeetModelStore.dictationMinimumSamples
            let clip = samples.count >= minimum ? samples : samples + [Float](repeating: 0, count: minimum - samples.count)
            let text = try await store.transcribeDictationSamples(
                clip, locale: Locale(identifier: "en_US"), variant: variant, compute: MacDictationTranscriber.defaultCompute
            )
            return (text, "dictation", nil)
        case .whisperKitEngine(let engine):
            let transcript = try await engine.transcribe(
                recordingId: UUID(), audioURL: url, locale: Locale(identifier: "en_US")
            )
            return (transcript.plainText.trimmingCharacters(in: .whitespacesAndNewlines), "recording", nil)
        }
    }

    private static func verifyASRBench(_ manifestURL: URL, args: [String], modelsRoot: URL, log: AppLog) async throws {
        let engineArg = try argumentValue(for: "--bench-engine", in: args) ?? "cohere-nano"
        guard let outPath = try argumentValue(for: "--json-out", in: args) else {
            throw VerificationError("--verify-asr-bench needs --json-out <rows.jsonl>.")
        }
        let repeats = max(1, Int(try argumentValue(for: "--bench-repeats", in: args) ?? "1") ?? 1)
        let wake = args.contains("--bench-wake")
        // Word timings change what is measured (alignment heads run), so they are opt-in and recorded in meta.
        let timing = args.contains("--bench-timing")
        if args.contains("--bench-encode") {
            try await benchEncode(manifestURL, outPath: outPath)
            return
        }
        let benchPath = try benchPathArgument(args)
        if benchPath != .recording, args.contains("--bench-denoise") || args.contains("--bench-diarize") {
            throw VerificationError("--bench-denoise and --bench-diarize need --bench-path recording; the dictation path has no such stages.")
        }
        let catalogEngine = ASRBenchEngineID.resolve(engineArg)
        var described = try await benchDescribe(
            engineArg: engineArg, catalogEngine: catalogEngine, args: args, modelsRoot: modelsRoot, log: log
        )
        described.merge(try benchStageDescription(args: args, modelsRoot: modelsRoot)) { _, new in new }
        // `--bench-scratch-dir`: every file the verifier writes from the clips' audio (denoised audio) goes under
        // this folder, and the recording path warms up on synthetic audio, so private clips never reach the
        // system temp folder. Echoed back so callers can refuse builds without it.
        let scratchDirectory = try (try argumentValue(for: "--bench-scratch-dir", in: args)).map { path -> URL in
            let url = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            return url
        }
        if let scratchDirectory {
            described["scratch_dir"] = scratchDirectory.path
        }
        if args.contains("--bench-describe") {
            let data = try JSONSerialization.data(withJSONObject: described, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: URL(fileURLWithPath: outPath))
            return
        }
        guard described["installed"] as? Bool != false else {
            throw VerificationError("'\(engineArg)' is not installed; the bench never downloads models.")
        }
        let clips = try String(contentsOf: manifestURL, encoding: .utf8)
            .split(separator: "\n")
            .map { try JSONDecoder().decode(ASRBenchClip.self, from: Data($0.utf8)) }
        var loaded: [(clip: ASRBenchClip, samples: [Float])] = []
        var clipErrors: [String: Error] = [:]
        loaded.reserveCapacity(clips.count)
        for clip in clips {
            // The recording path hands each file to the engine whole, so nothing is decoded ahead.
            guard benchPath != .recording else {
                loaded.append((clip, []))
                continue
            }
            do {
                loaded.append((clip, try MacDictationAudioFile.read16kMono(URL(fileURLWithPath: clip.wav))))
            } catch {
                clipErrors[clip.id] = error
                loaded.append((clip, []))
            }
        }

        let footprintBefore = benchFootprintMB().current
        let thermalBefore = benchThermalState()
        let loadStart = ContinuousClock.now
        let engine: ASRBenchEngine
        var meta: [String: Any] = ["engine": engineArg]
        meta.merge(described) { _, new in new }
        meta.merge(benchBuildMeta()) { _, new in new }
        meta["bench_path"] = benchPath.rawValue
        if let scratchDirectory {
            meta["scratch_dir"] = scratchDirectory.path
        }
        switch engineArg {
        case _ where catalogEngine?.family == .cohere:
            let variant = catalogEngine?.variant ?? CohereModelCatalog.cohereNanoID
            let explicitRoot = try argumentValue(for: "--cohere-models-root", in: args)
            let root = explicitRoot.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? modelsRoot
            // Verifiers never modify an installed model unless asked: a newer verifier upgrading the shared
            // folder under an older running app would break that app's next load.
            let store = CohereModelStore(
                modelsRootURL: root.appendingPathComponent("Cohere", isDirectory: true),
                metalModelsRootURL: root.appendingPathComponent("CohereMetal", isDirectory: true),
                quantizedUpgrade: args.contains("--quantize-cohere-metal")
                    ? .synchronous
                    : args.contains("--cohere-background-upgrade") ? .background : .off,
                log: log
            )
            let backend: CohereRuntimeBackend
            if benchPath == .recording {
                // The library queue's batch runner loads on first use; the dictation runner stays unloaded.
                guard let preferred = await store.preferredBackend(for: variant) else {
                    throw VerificationError("Cohere '\(variant)' is not installed.")
                }
                backend = preferred
            } else {
                backend = try await store.loadInstalledForDictation(variant: variant)
            }
            meta["models_root"] = root.path
            let indexURL = store.metalModelDirectory(for: variant).appendingPathComponent("index.json")
            if let index = try? JSONDecoder().decode(CohereMetalIndex.self, from: Data(contentsOf: indexURL)) {
                meta["metal_weight_layout"] = CohereMetalModelConverter.weightLayout(index).rawValue
            }
            guard backend == .metal4 else {
                throw VerificationError("Cohere '\(variant)' loaded on \(backend.displayName), not Metal 4.")
            }
            meta["variant"] = variant
            meta["backend"] = backend.displayName
            engine = .cohere(store, variant: variant)
        case "whisperkit":
            guard let folder = try argumentValue(for: "--whisperkit-model-folder", in: args) else {
                throw VerificationError("--bench-engine whisperkit needs --whisperkit-model-folder <dir>.")
            }
            let prompt = try (try argumentValue(for: "--whisperkit-prompt-file", in: args))
                .map { try String(contentsOfFile: $0, encoding: .utf8) }
            let runner = try await WhisperKitBenchRunner(modelFolder: URL(fileURLWithPath: folder, isDirectory: true), prompt: prompt)
            meta["model_folder"] = folder
            meta["prompt_tokens"] = runner.promptTokenCount
            engine = .whisperKit(runner)
        case _ where catalogEngine?.family == .parakeet:
            // `described` applied --parakeet-variant to bare `parakeet`.
            let variant = described["variant"] as? String ?? ParakeetModelCatalog.recommendedMacDefault
            let parakeetStore = ParakeetModelStore(
                modelsRootURL: modelsRoot.appendingPathComponent("Parakeet", isDirectory: true),
                log: log
            )
            meta["variant"] = variant
            if benchPath == .dictation {
                try await parakeetStore.loadInstalledForDictation(variant: variant, compute: MacDictationTranscriber.defaultCompute)
                meta["backend"] = "Core ML (\(MacDictationTranscriber.defaultCompute.rawValue))"
                engine = .parakeetDictation(parakeetStore, variant: variant)
            } else {
                engine = .parakeet(ParakeetTranscriptionEngine(modelVariant: variant, modelStore: parakeetStore))
            }
        case _ where catalogEngine?.family == .whisperkit:
            let variant = catalogEngine?.variant ?? WhisperModelCatalog.recommendedMacDefault
            let whisperStore = WhisperKitModelStore(modelsRootURL: benchWhisperRoot(args: args, modelsRoot: modelsRoot), log: log)
            guard let folder = await whisperStore.modelFolderURL(for: variant) else {
                throw VerificationError("WhisperKit '\(variant)' is not installed.")
            }
            meta["variant"] = variant
            if benchPath == .recording {
                engine = .whisperKitEngine(WhisperKitTranscriptionEngine(modelVariant: variant, modelStore: whisperStore))
            } else {
                engine = .whisperKit(try await WhisperKitBenchRunner(modelFolder: folder, prompt: nil))
            }
        case "apple-speech":
            guard #available(macOS 26.0, *) else {
                throw VerificationError("--bench-engine apple-speech requires macOS 26+.")
            }
            // The bench never downloads: the en_US model must already be on this Mac.
            let readiness = await AppleSpeechTranscriptionEngine.modelReadiness(locale: Locale(identifier: "en_US"), installIfNeeded: false)
            guard readiness == .installed else {
                throw VerificationError("Apple Speech's en_US model is not installed (\(readiness)); the bench never downloads it.")
            }
            engine = .appleSpeech(AppleSpeechTranscriptionEngine(automaticallyDownloadsModel: false))
        default:
            throw VerificationError("Unknown --bench-engine '\(engineArg)' (whisperkit with a folder, or one of \(ASRBenchEngineID.allCanonicalIDs.joined(separator: ", "))).")
        }
        var recordingPipeline: ASRBenchRecordingPipeline?
        if benchPath == .recording {
            let recordingEngine: any TranscriptionEngine
            switch engine {
            case .cohere(let store, let variant): recordingEngine = CohereTranscriptionEngine(modelVariant: variant, modelStore: store)
            case .parakeet(let parakeet): recordingEngine = parakeet
            case .appleSpeech(let apple): recordingEngine = apple
            case .whisperKitEngine(let whisper): recordingEngine = whisper
            case .whisperKit, .parakeetDictation:
                throw VerificationError("--bench-path recording needs a catalog engine, not a WhisperKit folder.")
            }
            recordingPipeline = try await benchRecordingPipeline(
                engine: recordingEngine, args: args, modelsRoot: modelsRoot, log: log, meta: &meta
            )
            recordingPipeline?.scratchDirectory = scratchDirectory
        }
        let loadSeconds = benchSeconds(ContinuousClock.now - loadStart)
        let footprintLoaded = benchFootprintMB().current

        // One warm-up so shader compilation and first-use allocation stay out of every clip's time.
        let warmupStart = ContinuousClock.now
        if let recordingPipeline, !loaded.isEmpty {
            // A missing or unreadable clip gets its own error row below; it must not stop the warm-up. With a
            // scratch folder (private clips) the warm-up never copies a clip: synthetic audio, in that folder.
            // A plain loop: `lazy.compactMap { ... }.first` ran the closure twice and leaked one copy per run.
            var clipWarmURL: URL?
            if scratchDirectory == nil {
                for item in loaded {
                    if let url = try? benchWarmupFile(from: URL(fileURLWithPath: item.clip.wav), seconds: 4) {
                        clipWarmURL = url
                        break
                    }
                }
            }
            let warmURL = try scratchDirectory.map { try benchSyntheticWarmupFile(seconds: 4, in: $0) }
                ?? clipWarmURL
                ?? benchSyntheticWarmupFile(seconds: 4)
            meta["warmup_source"] = scratchDirectory == nil ? "first readable clip" : "synthetic"
            defer { try? FileManager.default.removeItem(at: warmURL) }
            _ = try await benchRecordingRow(id: "warmup", url: warmURL, pipeline: recordingPipeline, repeats: 1)
            if case .cohere(let store, let variant) = engine {
                let batchBackend = await store.batchRunnerBackend(for: variant)
                guard batchBackend == .metal4 else {
                    throw VerificationError("Cohere '\(variant)' batch runner is on \(batchBackend?.displayName ?? "nothing"), not Metal 4.")
                }
            }
        } else if let first = loaded.first(where: { !$0.samples.isEmpty }) {
            let warm = Array(first.samples.prefix(4 * 16_000))
            _ = try await benchTranscribe(engine, samples: warm, url: URL(fileURLWithPath: first.clip.wav))
        }
        // The recording path's models load lazily, so their load lands here rather than in load_s.
        meta["warmup_s"] = benchSeconds(ContinuousClock.now - warmupStart)

        FileManager.default.createFile(atPath: outPath, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        defer { try? handle.close() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var audioSeconds = 0.0
        var processSeconds = 0.0
        var nondeterministic = 0
        var failedClips = 0
        func emit(_ data: Data, _ index: Int) {
            handle.write(data)
            handle.write(Data("\n".utf8))
            if (index + 1) % 50 == 0 || index + 1 == loaded.count {
                print("[ASR bench \(engineArg)] \(index + 1)/\(loaded.count) clips")
                fflush(nil)
            }
        }
        clipLoop: for (index, item) in loaded.enumerated() {
            let url = URL(fileURLWithPath: item.clip.wav)
            if let recordingPipeline {
                do {
                    let row = try await benchRecordingRow(id: item.clip.id, url: url, pipeline: recordingPipeline, repeats: repeats)
                    if row.distinct_hyps > 1 { nondeterministic += 1 }
                    audioSeconds += row.dur
                    processSeconds += row.proc_s
                    emit(try encoder.encode(row), index)
                } catch {
                    failedClips += 1
                    emit(try benchErrorRow(id: item.clip.id, error: error, path: benchPath, encoder: encoder), index)
                }
                continue
            }
            var times: [Double] = []
            var texts: [String] = []
            var path = ""
            var words: [ASRBenchWord]?
            for _ in 0..<repeats {
                if wake, case .cohere(let store, let variant) = engine {
                    await store.wakeDictationGPU(variant: variant)
                }
                let start = ContinuousClock.now
                let out: (text: String, path: String, words: [ASRBenchWord]?)
                do {
                    if let decodeError = clipErrors[item.clip.id] { throw decodeError }
                    if benchPath == .dictation, case .cohere = engine, item.samples.count > 30 * 16_000 {
                        throw VerificationError("\(item.samples.count / 16_000) s is longer than Cohere's 30 s dictation window.")
                    }
                    out = try await benchTranscribe(engine, samples: item.samples, url: url, timing: timing)
                } catch {
                    failedClips += 1
                    emit(try benchErrorRow(id: item.clip.id, error: error, path: benchPath, encoder: encoder), index)
                    continue clipLoop
                }
                times.append(benchSeconds(ContinuousClock.now - start))
                texts.append(out.text)
                path = out.path
                if words == nil { words = out.words }
            }
            let distinct = Set(texts).count
            if distinct > 1 { nondeterministic += 1 }
            let duration = Double(item.samples.count) / 16_000
            audioSeconds += duration
            processSeconds += times[0]
            let row = ASRBenchRow(
                id: item.clip.id, hyp: texts[0], dur: duration, proc_s: times[0],
                times_s: times, distinct_hyps: distinct, path: path, words: words
            )
            emit(try encoder.encode(row), index)
        }

        let footprint = benchFootprintMB()
        meta["thermal_pre"] = thermalBefore
        meta["thermal_post"] = benchThermalState()
        meta["failed_clips"] = failedClips
        meta["clips"] = loaded.count
        meta["repeats"] = repeats
        meta["wake"] = wake
        meta["word_timing"] = timing
        meta["nondeterministic_clips"] = nondeterministic
        meta["load_s"] = loadSeconds
        meta["audio_s"] = audioSeconds
        meta["proc_s"] = processSeconds
        meta["footprint_before_load_mb"] = footprintBefore
        meta["footprint_after_load_mb"] = footprintLoaded
        meta["footprint_end_mb"] = footprint.current
        meta["footprint_peak_mb"] = footprint.peak
        meta["timing"] = benchPath == .recording
            ? "wall clock around the recording pipeline on the whole file (stages_s per stage)"
            : "wall clock around one transcription of 16 kHz samples in memory"
        let metaData = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
        try metaData.write(to: URL(fileURLWithPath: outPath + ".meta.json"))
        print(String(
            format: "[ASR bench %@] %d clips, %.0f s of audio in %.2f s (%.0fx real time); load %.2f s; footprint peak %.0f MB; nondeterministic clips %d",
            engineArg, loaded.count, audioSeconds, processSeconds, audioSeconds / max(processSeconds, 1e-9),
            loadSeconds, footprint.peak, nondeterministic
        ))
    }
}

/// Additions for `scripts/asr-bench` (docs/ASR_BENCH.md), all opt-in flags on `--verify-asr-bench`:
///
/// - `--bench-engine` also takes any catalog preset (`ASRBenchEngineID`: `fluid-speech-pro`, `cohere-2.0`,
///   `large-v3-v20240930_turbo`, `parakeet:parakeet-tdt-v3`, ...). Installed models only: the bench never downloads.
/// - `--bench-path dictation|recording`. Without it, today's behavior (Cohere ≤30 s on the dictation window,
///   longer on the recording path). `dictation`: 16 kHz samples in memory on the warm dictation path (Cohere's
///   dictation window, Parakeet's warm dictation decoder). `recording`: each file is handed whole to the engine's
///   `TranscriptionEngine.transcribe(audioURL:)`, which reads it the way the library queue reads a recording.
/// - `--bench-denoise [--denoise-quality v1.3|v1.2]` and `--bench-diarize` (recording path): the library queue's
///   LocalVQE and speaker stages before/around recognition; rows then carry `segments` and `turns` with speakers.
/// - `--bench-describe`: writes the resolved engine and its model folder to `--json-out` and exits (no load).
/// - `--bench-scratch-dir DIR`: denoised audio goes under DIR instead of the system temp folder and the recording
///   path warms up on synthetic audio written there (never a copy of a clip); echoed as `scratch_dir` by
///   `--bench-describe` and in the meta. The private gold set (`scripts/asr-bench/vault.py`) always passes it.
/// - `--bench-encode`: the manifest's `{"id", "wav", "out"}` rows are imported through `AudioImportService`
///   (24 kHz mono 48 kbps ADTS AAC, the capture format) and moved to `out`; one result row per clip.
///
/// A clip that fails writes `{"id", "error", "path"}` and the bench goes on; the scorer counts it as all deletions.
extension MacEngineVerifier {
    enum ASRBenchPath: String {
        case auto
        case dictation
        case recording
    }

    private struct ASRBenchErrorRow: Encodable {
        let id: String
        let error: String
        let path: String
    }

    private struct ASRBenchSegment: Encodable {
        let s: Int
        let e: Int
        let text: String
        let spk: String?
    }

    private struct ASRBenchTurn: Encodable {
        let spk: String
        let s: Int
        let e: Int
    }

    private struct ASRBenchRecordingRow: Encodable {
        let id: String
        let hyp: String
        let dur: Double
        let proc_s: Double
        let times_s: [Double]
        let distinct_hyps: Int
        let path: String
        /// Wall clock per stage: `denoise`, `diarize`, `asr`. `proc_s` is the whole pipeline.
        let stages_s: [String: Double]
        let segments: [ASRBenchSegment]
        let turns: [ASRBenchTurn]?
        /// LocalVQE's safety check kept the original audio.
        let denoise_fallback: Bool?
    }

    private struct ASRBenchEncodeClip: Decodable {
        let id: String
        let wav: String
        let out: String
    }

    private struct ASRBenchEncodeRow: Encodable {
        let id: String
        let out: String?
        let bytes: Int64?
        let duration_ms: Int?
        let sha256: String?
        let error: String?
    }

    /// The library queue's stages, as `TranscriptionCoordinator` runs them, minus its UI and memory juggling.
    private struct ASRBenchRecordingPipeline {
        let engine: any TranscriptionEngine
        let denoiser: (service: AudioDenoiseService, quality: DenoiseQuality)?
        let diarizer: SpeakerDiarizationService?
        /// `--bench-scratch-dir`: where denoised audio goes instead of the system temp folder.
        var scratchDirectory: URL? = nil
    }

    static func benchPathArgument(_ args: [String]) throws -> ASRBenchPath {
        guard let raw = try argumentValue(for: "--bench-path", in: args) else { return .auto }
        guard let path = ASRBenchPath(rawValue: raw), path != .auto else {
            throw VerificationError("--bench-path must be dictation or recording.")
        }
        return path
    }

    private static func benchThermalState() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    /// What the run was built and measured with, for `run.json`'s timing gate.
    private static func benchBuildMeta() -> [String: Any] {
        let info = Bundle.main.infoDictionary ?? [:]
        return [
            "build_configuration": "Debug",
            // `-Onone` keeps the debug assert configuration; any optimized build drops it.
            "swift_optimization": _isDebugAssertConfiguration() ? "-Onone" : "optimized",
            "app_version": "\(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?"))",
            "app_executable": Bundle.main.executablePath ?? "",
        ]
    }

    /// The engine `engineArg` names and its model folder, without loading anything.
    private static func benchDescribe(
        engineArg: String,
        catalogEngine: ASRBenchEngineID?,
        args: [String],
        modelsRoot: URL,
        log: AppLog
    ) async throws -> [String: Any] {
        guard let catalogEngine else {
            if engineArg == "whisperkit" {
                // A model folder outside the catalog (the switch below asks for it if it's missing).
                guard let folder = try argumentValue(for: "--whisperkit-model-folder", in: args) else {
                    return ["engine_id": "whisperkit"]
                }
                return ["engine_id": "whisperkit", "variant": "folder:\(URL(fileURLWithPath: folder).lastPathComponent)",
                        "backend": "Core ML", "model_dir": folder, "installed": FileManager.default.fileExists(atPath: folder)]
            }
            throw VerificationError("Unknown --bench-engine '\(engineArg)'. Known: \(ASRBenchEngineID.allCanonicalIDs.joined(separator: ", ")).")
        }
        var out: [String: Any] = ["engine_id": catalogEngine.family.rawValue, "canonical": catalogEngine.canonical]
        let variant = catalogEngine.variant ?? ""
        switch catalogEngine.family {
        case .cohere:
            let root = (try argumentValue(for: "--cohere-models-root", in: args))
                .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? modelsRoot
            let store = CohereModelStore(
                modelsRootURL: root.appendingPathComponent("Cohere", isDirectory: true),
                metalModelsRootURL: root.appendingPathComponent("CohereMetal", isDirectory: true),
                quantizedUpgrade: .off,
                log: log
            )
            let backend = store.installedBackend(for: variant)
            out["variant"] = variant
            out["installed"] = backend != nil
            out["backend"] = backend?.displayName ?? NSNull()
            out["model_dir"] = (backend == .coreML ? store.modelDirectory(for: variant) : store.metalModelDirectory(for: variant)).path
        case .parakeet:
            let variant = (engineArg == "parakeet" ? try argumentValue(for: "--parakeet-variant", in: args) : nil) ?? variant
            let root = modelsRoot.appendingPathComponent("Parakeet", isDirectory: true)
            let store = ParakeetModelStore(modelsRootURL: root, log: log)
            out["variant"] = variant
            out["installed"] = store.isInstalledForDictation(variant: variant)
            out["backend"] = "Core ML"
            out["model_dir"] = try ParakeetModelStore.directory(for: variant, in: root).path
        case .whisperkit:
            let store = WhisperKitModelStore(modelsRootURL: benchWhisperRoot(args: args, modelsRoot: modelsRoot), log: log)
            let folder = await store.modelFolderURL(for: variant)
            out["variant"] = variant
            out["installed"] = folder != nil
            out["backend"] = "Core ML"
            out["model_dir"] = folder?.path ?? NSNull()
        case .appleSpeech:
            out["variant"] = "system"
            if #available(macOS 26.0, *) {
                // Checked without starting an install.
                let readiness = await AppleSpeechTranscriptionEngine.modelReadiness(locale: Locale(identifier: "en_US"), installIfNeeded: false)
                out["installed"] = readiness == .installed
            } else {
                out["installed"] = false
            }
            out["backend"] = "SpeechAnalyzer"
            out["model_dir"] = NSNull()
        }
        return out
    }

    private static func benchWhisperRoot(args: [String], modelsRoot: URL) -> URL {
        ((try? argumentValue(for: "--models-dir", in: args)) ?? nil)
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? modelsRoot.appendingPathComponent("WhisperKit", isDirectory: true)
    }

    /// `--bench-denoise` / `--bench-diarize`, from installed models only.
    private static func benchRecordingPipeline(
        engine: any TranscriptionEngine,
        args: [String],
        modelsRoot: URL,
        log: AppLog,
        meta: inout [String: Any]
    ) async throws -> ASRBenchRecordingPipeline {
        var denoiser: (service: AudioDenoiseService, quality: DenoiseQuality)?
        if args.contains("--bench-denoise") {
            let raw = try argumentValue(for: "--denoise-quality", in: args) ?? DenoiseQuality.best.rawValue
            guard let quality = DenoiseQuality(rawValue: raw) else {
                throw VerificationError("--denoise-quality must be v1.3 or v1.2.")
            }
            let root = modelsRoot.appendingPathComponent("Denoiser", isDirectory: true)
            let service = AudioDenoiseService(modelsRootURL: root, log: log)
            guard await service.isModelInstalled(quality: quality) else {
                throw VerificationError("--bench-denoise needs the \(quality.rawValue) noise cleaner installed (the bench never downloads).")
            }
            denoiser = (service, quality)
            meta["denoise"] = ["quality": quality.rawValue, "model_dir": root.path]
        }
        var diarizer: SpeakerDiarizationService?
        if args.contains("--bench-diarize") {
            let root = modelsRoot.appendingPathComponent("Diarizer", isDirectory: true)
            let service = SpeakerDiarizationService(modelsRootURL: root, log: log)
            guard await service.isModelInstalled() else {
                throw VerificationError("--bench-diarize needs speaker identification installed (the bench never downloads).")
            }
            diarizer = service
            meta["diarize"] = ["model_dir": root.path]
        }
        return ASRBenchRecordingPipeline(engine: engine, denoiser: denoiser, diarizer: diarizer)
    }

    /// One recording through the library queue's stages. The engine reads the file itself.
    private static func benchRecordingRow(
        id: String,
        url: URL,
        pipeline: ASRBenchRecordingPipeline,
        repeats: Int
    ) async throws -> ASRBenchRecordingRow {
        let file = try AVAudioFile(forReading: url)
        let duration = Double(file.length) / max(1, file.fileFormat.sampleRate)
        let english = Locale(identifier: "en_US")
        var times: [Double] = []
        var texts: [String] = []
        var stages: [String: Double] = [:]
        var segments: [ASRBenchSegment] = []
        var turnsOut: [ASRBenchTurn]?
        var fallback: Bool?
        for run in 0..<repeats {
            let start = ContinuousClock.now
            var workingURL = url
            var tempDirectory: URL?
            defer { tempDirectory.map { try? FileManager.default.removeItem(at: $0) } }
            if let denoiser = pipeline.denoiser {
                let stage = ContinuousClock.now
                let cleaned = try await denoiser.service.denoiseToTemporaryWAV(
                    from: url, quality: denoiser.quality, temporaryRoot: pipeline.scratchDirectory
                )
                tempDirectory = cleaned.tempDirectoryURL
                workingURL = cleaned.audioURL
                if run == 0 {
                    fallback = cleaned.usedFallbackOriginalPCM
                    stages["denoise"] = benchSeconds(ContinuousClock.now - stage)
                }
            }
            var turns: [DiarizedTurn] = []
            if let diarizer = pipeline.diarizer {
                let stage = ContinuousClock.now
                turns = try await diarizer.diarize(audioURL: workingURL)
                if run == 0 { stages["diarize"] = benchSeconds(ContinuousClock.now - stage) }
            }
            let stage = ContinuousClock.now
            var transcript: Transcript
            if !turns.isEmpty, let parakeet = pipeline.engine as? ParakeetTranscriptionEngine {
                transcript = try await parakeet.transcribe(
                    recordingId: UUID(), audioURL: workingURL, locale: english, diarizedTurns: turns
                )
            } else if !turns.isEmpty, let cohere = pipeline.engine as? CohereTranscriptionEngine {
                transcript = try await cohere.transcribe(
                    recordingId: UUID(), audioURL: workingURL, locale: english, diarizedTurns: turns
                )
            } else {
                transcript = try await pipeline.engine.transcribe(recordingId: UUID(), audioURL: workingURL, locale: english)
                if !turns.isEmpty {
                    transcript = transcript.withSegments(SpeakerAlignment.assignSpeakers(to: transcript.segments, turns: turns))
                }
            }
            let end = ContinuousClock.now
            times.append(benchSeconds(end - start))
            texts.append(transcript.plainText.trimmingCharacters(in: .whitespacesAndNewlines))
            if run == 0 {
                stages["asr"] = benchSeconds(end - stage)
                segments = transcript.segments.map {
                    ASRBenchSegment(s: $0.startMs, e: $0.endMs, text: $0.text, spk: $0.speaker)
                }
                if pipeline.diarizer != nil {
                    turnsOut = turns.map { ASRBenchTurn(spk: $0.speakerId, s: $0.startMs, e: $0.endMs) }
                }
            }
        }
        return ASRBenchRecordingRow(
            id: id, hyp: texts[0], dur: duration, proc_s: times[0], times_s: times,
            distinct_hyps: Set(texts).count, path: "recording", stages_s: stages, segments: segments,
            turns: turnsOut, denoise_fallback: fallback
        )
    }

    /// A short temporary copy of `url`'s first seconds, to warm the recording path without paying for a whole meeting.
    private static func benchWarmupFile(from url: URL, seconds: Double) throws -> URL {
        let source = try AVAudioFile(forReading: url)
        let frames = AVAudioFrameCount(min(Double(source.length), seconds * source.processingFormat.sampleRate))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: frames) else {
            throw VerificationError("Could not read \(url.lastPathComponent) for warm-up.")
        }
        try source.read(into: buffer, frameCount: frames)
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("afterword-bench-warmup-\(UUID().uuidString).caf")
        let writer = try AVAudioFile(
            forWriting: out, settings: source.processingFormat.settings,
            commonFormat: source.processingFormat.commonFormat, interleaved: source.processingFormat.isInterleaved
        )
        try writer.write(from: buffer)
        return out
    }

    /// Four seconds of quiet deterministic noise, for warming the recording path when no clip is readable.
    private static func benchSyntheticWarmupFile(seconds: Double, in directory: URL? = nil) throws -> URL {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * 16_000)),
              let channel = buffer.floatChannelData?[0] else {
            throw VerificationError("Could not make synthetic warm-up audio.")
        }
        buffer.frameLength = buffer.frameCapacity
        var state: UInt32 = 0x2545_F491
        for index in 0..<Int(buffer.frameLength) {
            state = state &* 1_664_525 &+ 1_013_904_223
            channel[index] = (Float(state >> 8) / Float(1 << 24) - 0.5) * 0.002
        }
        let out = (directory ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("afterword-bench-warmup-\(UUID().uuidString).caf")
        let writer = try AVAudioFile(forWriting: out, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try writer.write(from: buffer)
        return out
    }

    /// The optional recording stages' model folders, so the bench's cache key can include their identity.
    private static func benchStageDescription(args: [String], modelsRoot: URL) throws -> [String: Any] {
        var out: [String: Any] = [:]
        if args.contains("--bench-denoise") {
            let quality = try argumentValue(for: "--denoise-quality", in: args) ?? DenoiseQuality.best.rawValue
            out["denoise"] = ["quality": quality, "model_dir": modelsRoot.appendingPathComponent("Denoiser", isDirectory: true).path]
        }
        if args.contains("--bench-diarize") {
            out["diarize"] = ["model_dir": modelsRoot.appendingPathComponent("Diarizer", isDirectory: true).path]
        }
        return out
    }

    /// `--bench-encode`: each input through the importer's real transcoder, so bench clips match imported audio.
    private static func benchEncode(_ manifestURL: URL, outPath: String) async throws {
        let clips = try String(contentsOf: manifestURL, encoding: .utf8)
            .split(separator: "\n")
            .map { try JSONDecoder().decode(ASRBenchEncodeClip.self, from: Data($0.utf8)) }
        FileManager.default.createFile(atPath: outPath, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        defer { try? handle.close() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var failed = 0
        for (index, clip) in clips.enumerated() {
            let row: ASRBenchEncodeRow
            do {
                let destination = URL(fileURLWithPath: clip.out)
                guard !FileManager.default.fileExists(atPath: destination.path) else {
                    throw VerificationError("\(destination.path) already exists.")
                }
                let prepared = try await AudioImportService.prepareImport(from: URL(fileURLWithPath: clip.wav), device: .mac)
                defer { try? FileManager.default.removeItem(at: prepared.tempDirectoryURL) }
                guard prepared.manifest.audioFilename == AudioCaptureConfiguration.adtsAACFilename else {
                    throw VerificationError("\(clip.wav) was archived as \(prepared.manifest.audioFilename), not re-encoded; pass WAV/FLAC input.")
                }
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try FileManager.default.moveItem(at: prepared.audioURL, to: destination)
                row = ASRBenchEncodeRow(
                    id: clip.id, out: destination.path, bytes: prepared.manifest.audioByteCount,
                    duration_ms: prepared.manifest.durationMs, sha256: prepared.manifest.audioSHA256, error: nil
                )
            } catch {
                failed += 1
                row = ASRBenchEncodeRow(id: clip.id, out: nil, bytes: nil, duration_ms: nil, sha256: nil, error: error.localizedDescription)
            }
            handle.write(try encoder.encode(row))
            handle.write(Data("\n".utf8))
            if (index + 1) % 25 == 0 || index + 1 == clips.count {
                print("[ASR bench encode] \(index + 1)/\(clips.count) clips, \(failed) failed")
                fflush(nil)
            }
        }
        let config = AudioCaptureConfiguration.voiceDefault
        print("[ASR bench encode] ADTS AAC \(Int(config.sampleRateHz)) Hz, \(config.channelCount) ch, \(config.bitRateBps) bps via AudioImportService")
        if failed > 0 { throw VerificationError("\(failed) of \(clips.count) clips failed to encode.") }
    }

    private static func benchErrorRow(id: String, error: Error, path: ASRBenchPath, encoder: JSONEncoder) throws -> Data {
        let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        return try encoder.encode(ASRBenchErrorRow(id: id, error: message, path: path.rawValue))
    }
}
#endif
#endif

// MARK: - Third-party notices

#if os(iOS) || os(macOS)
/// `THIRD_PARTY_NOTICES.md` split into the blocks SwiftUI lays out: headings, paragraphs and list
/// items (inline Markdown), and license texts shown verbatim. Indented blocks belong to the list
/// item above them.
struct ThirdPartyNoticesDocument: Equatable, Sendable {
    enum Block: Equatable, Sendable {
        case heading(level: Int, text: String)
        case paragraph(String, indented: Bool)
        case listItem(String)
        case verbatim(String, indented: Bool)
    }

    let blocks: [Block]

    init(markdown: String) {
        var blocks: [Block] = []
        // Prose being joined across wrapped lines, and an open code fence with its indentation.
        var prose: (isListItem: Bool, indented: Bool, text: String)?
        var fence: (indent: Int, lines: [String])?

        func flushProse() {
            guard let current = prose else { return }
            blocks.append(current.isListItem ? .listItem(current.text) : .paragraph(current.text, indented: current.indented))
            prose = nil
        }

        for rawLine in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let indent = line.prefix { $0 == " " }.count
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if var open = fence {
                if trimmed == "```" {
                    blocks.append(.verbatim(open.lines.joined(separator: "\n"), indented: open.indent > 0))
                    fence = nil
                } else {
                    open.lines.append(String(line.dropFirst(min(open.indent, indent))))
                    fence = open
                }
                continue
            }
            if trimmed.hasPrefix("```") {
                flushProse()
                fence = (indent, [])
            } else if trimmed.isEmpty {
                flushProse()
            } else if let level = Self.headingLevel(of: trimmed) {
                flushProse()
                blocks.append(.heading(level: level, text: String(trimmed.dropFirst(level + 1))))
            } else if line.hasPrefix("- ") {
                flushProse()
                prose = (true, false, String(line.dropFirst(2)))
            } else if let current = prose {
                prose = (current.isListItem, current.indented, current.text + " " + trimmed)
            } else {
                prose = (false, indent > 0, trimmed)
            }
        }
        if let open = fence {
            blocks.append(.verbatim(open.lines.joined(separator: "\n"), indented: open.indent > 0))
        }
        flushProse()
        self.blocks = blocks
    }

    private static func headingLevel(of line: String) -> Int? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
        return hashes
    }

    /// The copy bundled with this app: the Mac app's resources, or AfterwordKeyboardKit's copy on iPhone.
    static func bundled() -> ThirdPartyNoticesDocument? {
        var url = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md")
        #if os(iOS)
        url = url ?? KeyboardKitResources.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md")
        #endif
        guard let url, let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return ThirdPartyNoticesDocument(markdown: text)
    }
}

/// Scrollable, selectable rendering of the bundled third-party notices. The container supplies the
/// title, so the document's own top-level heading is skipped.
struct ThirdPartyNoticesView: View {
    @State private var document: ThirdPartyNoticesDocument?
    @State private var didLoad = false

    private static let listIndent: CGFloat = 14

    var body: some View {
        ScrollView {
            if let document {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(document.blocks.enumerated()), id: \.offset) { _, block in
                        blockView(block)
                    }
                }
                .padding()
                .textSelection(.enabled)
            } else if didLoad {
                ContentUnavailableView(
                    "Notices Unavailable",
                    systemImage: "doc.questionmark",
                    description: Text("This build doesn’t include THIRD_PARTY_NOTICES.md.")
                )
                .padding(.top, 40)
            }
        }
        .navigationTitle("Third-Party Notices")
        .task {
            guard !didLoad else { return }
            document = ThirdPartyNoticesDocument.bundled()
            didLoad = true
        }
    }

    @ViewBuilder
    private func blockView(_ block: ThirdPartyNoticesDocument.Block) -> some View {
        switch block {
        case .heading(let level, _) where level == 1:
            EmptyView()
        case .heading(let level, let text):
            Text(Self.inline(text))
                .font(level == 2 ? .headline : .subheadline.weight(.semibold))
                .padding(.top, level == 2 ? 10 : 4)
        case .paragraph(let text, let indented):
            Text(Self.inline(text))
                .font(.callout)
                .padding(.leading, indented ? Self.listIndent : 0)
        case .listItem(let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: "•")
                Text(Self.inline(text))
            }
            .font(.callout)
        case .verbatim(let text, let indented):
            Text(verbatim: text)
                .font(.caption.monospaced())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.leading, indented ? Self.listIndent : 0)
        }
    }

    private static func inline(_ markdown: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown)
    }
}
#endif
