import AfterwordCore
import SwiftUI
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
        WindowGroup("Afterword", id: "library") {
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
        #elseif os(iOS)
        WindowGroup("Afterword") {
            iPhoneRootView(store: store)
                .task { await store.performLaunchRecovery() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        Task { await store.handleSceneBecameActive() }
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
final class AfterwordAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        AfterwordStore.shared.startServices()
        if !DemoSeedService.shouldSeedOnLaunch {
            NSApplication.shared.registerForRemoteNotifications()
        }
        Task { @MainActor in
            #if DEBUG
            if await MacEngineVerifier.runIfRequested() {
                exit(0)
            }
            #endif
            await AfterwordStore.shared.performLaunchRecovery()
            #if DEBUG
            await MacSnapshotExporter.exportIfRequested(store: AfterwordStore.shared)
            #endif
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let coordinator = AfterwordStore.shared.transcription,
              coordinator.hasActiveWorkForTermination else {
            return .terminateNow
        }
        Task { @MainActor in
            await coordinator.prepareForGracefulTermination()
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

/// Optional CLI-only end-to-end verification (`--seed-demo --verify-engines <audioPath> [--models-dir <dir>] [--variant <id>]`)
/// that exercises `AudioImportService`, `AppleSpeechTranscriptionEngine`, and `WhisperKitTranscriptionEngine` on real audio.
@MainActor
private enum MacEngineVerifier {
    static func runIfRequested() async -> Bool {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "--verify-engines"), args.indices.contains(idx + 1) else {
            return false
        }
        let sourceURL = URL(fileURLWithPath: args[idx + 1])
        let modelsDir: URL
        if let mIdx = args.firstIndex(of: "--models-dir"), args.indices.contains(mIdx + 1) {
            modelsDir = URL(fileURLWithPath: args[mIdx + 1], isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL.applicationSupportDirectory
            modelsDir = appSupport.appendingPathComponent("Afterword/Models/WhisperKit", isDirectory: true)
        }
        let variant: String
        if let vIdx = args.firstIndex(of: "--variant"), args.indices.contains(vIdx + 1) {
            variant = args[vIdx + 1]
        } else {
            variant = WhisperModelCatalog.recommendedMacDefault
        }

        let log = AppLog(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("AfterwordVerify", isDirectory: true))
        print("=== Afterword Engine Verification ===")
        print("Source: \(sourceURL.path)")
        print("Models dir: \(modelsDir.path)")
        print("Whisper variant: \(variant)")
        fflush(stdout)

        do {
            let prepared = try AudioImportService.prepareImport(from: sourceURL, device: .mac)
            defer { try? FileManager.default.removeItem(at: prepared.tempDirectoryURL) }
            print("[OK] AudioImportService -> \(prepared.manifest.audioFilename) (\(prepared.manifest.durationMs) ms, \(prepared.manifest.audioByteCount) bytes, sha256=\(prepared.manifest.audioSHA256.prefix(12))...)")
            fflush(stdout)

            // 1. Apple Speech
            if #available(macOS 26.0, *) {
                let start = Date()
                let appleEngine = AppleSpeechTranscriptionEngine(automaticallyDownloadsModel: true)
                do {
                    let tx = try await appleEngine.transcribe(
                        recordingId: prepared.manifest.id,
                        audioURL: prepared.audioURL,
                        locale: Locale(identifier: "en_US")
                    )
                    let elapsed = String(format: "%.2f", Date().timeIntervalSince(start))
                    print("[OK] Apple Speech (\(elapsed)s, \(tx.segments.count) segments): \(tx.plainText)")
                } catch {
                    print("[WARN] Apple Speech failed: \(error)")
                }
                fflush(stdout)
            }

            // 2. Built-in WhisperKit CoreML
            let store = WhisperKitModelStore(modelsRootURL: modelsDir, log: log)
            let start = Date()
            let lastBucket = LockBox()
            let whisperEngine = WhisperKitTranscriptionEngine(
                modelVariant: variant,
                modelStore: store,
                downloadProgressHandler: { _, fraction in
                    let pct = Int((fraction * 100).rounded())
                    if lastBucket.shouldEmit(pct) {
                        print("[WhisperKit download] \(pct)%")
                        fflush(stdout)
                    }
                }
            )
            let tx = try await whisperEngine.transcribe(
                recordingId: prepared.manifest.id,
                audioURL: prepared.audioURL,
                locale: Locale(identifier: "en_US")
            )
            let elapsed = String(format: "%.2f", Date().timeIntervalSince(start))
            let installed = await store.installedVariants()
            print("[OK] WhisperKit '\(variant)' (\(elapsed)s, \(tx.segments.count) segments, installed=\(installed.sorted())): \(tx.plainText)")
            fflush(stdout)

            // 3. Built-in Parakeet TDT CoreML (FluidAudio)
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL.applicationSupportDirectory
            let parakeetDir = appSupport.appendingPathComponent("Afterword/Models/Parakeet", isDirectory: true)
            let parakeetVariant = ParakeetModelCatalog.recommendedMacDefault
            let parakeetStore = ParakeetModelStore(modelsRootURL: parakeetDir, log: log)
            let parakeetStart = Date()
            let parakeetBucket = LockBox()
            let parakeetEngine = ParakeetTranscriptionEngine(
                modelVariant: parakeetVariant,
                modelStore: parakeetStore,
                downloadProgressHandler: { _, fraction in
                    let pct = Int((fraction * 100).rounded())
                    if parakeetBucket.shouldEmit(pct) {
                        print("[Parakeet download] \(pct)%")
                        fflush(stdout)
                    }
                }
            )
            let parakeetTx = try await parakeetEngine.transcribe(
                recordingId: prepared.manifest.id,
                audioURL: prepared.audioURL,
                locale: Locale(identifier: "en_US")
            )
            let parakeetElapsed = String(format: "%.2f", Date().timeIntervalSince(parakeetStart))
            let installedParakeet = await parakeetStore.installedVariants()
            print("[OK] Parakeet '\(parakeetVariant)' (\(parakeetElapsed)s, \(parakeetTx.segments.count) segments, installed=\(installedParakeet.sorted())): \(parakeetTx.plainText)")
            fflush(stdout)
        } catch {
            print("[FAIL] Engine verification failed: \(error)")
            fflush(stdout)
            exit(1)
        }
        return true
    }

    private final class LockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var lastPrinted: Int = -10
        func shouldEmit(_ pct: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if pct == 100 || pct >= lastPrinted + 10 {
                lastPrinted = pct
                return true
            }
            return false
        }
    }
}
#endif
#endif
