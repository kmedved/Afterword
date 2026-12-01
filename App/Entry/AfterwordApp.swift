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
#endif
#endif
