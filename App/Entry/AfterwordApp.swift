import AfterwordCore
import SwiftUI
#if os(macOS) && DEBUG
import AVFoundation
#endif
#if os(iOS)
import UIKit
#elseif os(watchOS)
import WatchKit
#else
import AppKit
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
            iPhoneRootView(store: store)
                .task { await store.performLaunchRecovery() }
                .onOpenURL { url in
                    Task { await store.handleIncomingURL(url) }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        Task { await store.handleSceneBecameActive() }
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
}

#if os(iOS)
final class AfterwordAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        AfterwordStore.shared.startServices()
        if !DemoSeedService.shouldSeedOnLaunch {
            application.registerForRemoteNotifications()
        }
        return true
    }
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        AfterwordStore.shared.startServices()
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
                guard let path = try argumentValue(for: check.rawValue, in: args) else { continue }
                let sourceURL = URL(fileURLWithPath: path)
                print("=== Afterword \(check.rawValue) \(sourceURL.path) ===")
                fflush(nil)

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
                }
            } catch {
                print("[FAIL] \(check.rawValue) \(error.localizedDescription)")
                status = 1
            }
            fflush(nil)
        }
        return status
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
        print("[OK] \(label) (\(elapsed) s, \(transcript.segments.count) segments): \(transcript.plainText)")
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
#endif
#endif
