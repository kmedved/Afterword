import AfterwordCore
import SwiftUI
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
