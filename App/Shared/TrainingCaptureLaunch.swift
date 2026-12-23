import AfterwordCore
import Foundation
#if os(iOS)
import AfterwordKeyboardKit
import UIKit
#endif

/// Training Capture at launch (`docs/TRAINING_CAPTURE.md`). A personal build turns capture on
/// for a device that has never had it set (never over the owner's off or pause), deletes what
/// has expired and, on the Mac, starts the hourly sweep. Any other build (`Distribution.xcconfig`)
/// deletes everything a personal build left behind: it has no capture code and keeps nothing.
@MainActor
enum TrainingCaptureLaunch {
    static func run() {
        #if os(iOS)
        // Opt-in diagnostics past their 7 days go too.
        KeyboardDiagnosticCapture.shared.enforceExpiry()
        guard let container = KeyboardKitStorage.containerURL else { return }
        let root = container.appendingPathComponent(TrainingCaptureBuild.appGroupRelativePath, isDirectory: true)
        #if AFTERWORD_OWNER_BUILD
        let name = UIDevice.current.name
        #endif
        DispatchQueue.global(qos: .utility).async {
            #if AFTERWORD_OWNER_BUILD
            let store = TrainingStore(root: root)
            store.enrollByDefault(TrainingDeviceInfo(platform: "ios", name: name))
            store.sweep()
            #else
            TrainingCaptureBuild.removeLeftovers(at: root)
            // No capture here, so no inbox: other apps see no status and leave no clips.
            if let container = SharedSpeechModels.sharedSpeechContainer {
                try? FileManager.default.removeItem(at: SharedSpeechTrainingInbox.directory(in: container))
            }
            #endif
        }
        #elseif os(macOS)
        // Demo runs never touch the real vault.
        guard !ProcessInfo.processInfo.arguments.contains("--seed-demo") else { return }
        #if AFTERWORD_OWNER_BUILD
        MacTrainingCapture.shared.start()
        #else
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL.applicationSupportDirectory
        let vault = appSupport
            .appendingPathComponent("Afterword", isDirectory: true)
            .appendingPathComponent(TrainingCaptureBuild.vaultFolderName, isDirectory: true)
        DispatchQueue.global(qos: .utility).async {
            TrainingCaptureBuild.removeLeftovers(at: vault)
        }
        #endif
        #endif
    }
}

#if os(iOS) && AFTERWORD_OWNER_BUILD
/// The app's side of Training Capture off home Wi-Fi (DEC-44, `docs/TRAINING_CAPTURE.md`): it
/// sends what's kept to the hub over the tailnet (on open, after a Warm Session dictation, at
/// once after Forget or Delete Everything, and from Send to Hub Now), files the answers to the
/// keyboard's uploads when iOS wakes the app for them, and holds Warm Session clips until the
/// keyboard says where the text went.
@MainActor
enum PhoneTrainingCapture {
    nonisolated static let store: TrainingStore? = KeyboardKitStorage.containerURL.map {
        TrainingStore(root: $0.appendingPathComponent(TrainingCaptureBuild.appGroupRelativePath, isDirectory: true))
    }
    private static let queue = DispatchQueue(label: "afterword.training.upload", qos: .utility)
    private static var uploaders: [String: TrainingHubUploader] = [:]
    /// Called on the main actor when an upload is answered (Settings refreshes).
    static var onFinish: (() -> Void)?

    private static func uploader(_ identifier: String = TrainingHubUploader.appSessionID) -> TrainingHubUploader? {
        if let uploader = uploaders[identifier] { return uploader }
        guard let store else { return nil }
        let uploader = TrainingHubUploader(
            store: store,
            configuration: TrainingHubUploader.backgroundConfiguration(identifier: identifier, appGroup: KeyboardKitStorage.appGroup)
        )
        uploader.onFinish = { Task { @MainActor in PhoneTrainingCapture.onFinish?() } }
        // The keyboard's session is the keyboard's: the app only files the answers iOS woke it for.
        uploader.releasesAfterEvents = identifier == TrainingHubUploader.keyboardSessionID
        uploaders[identifier] = uploader
        return uploader
    }

    /// The app is up: answers to earlier uploads arrive, then what changed goes.
    static func appBecameActive() {
        uploader()?.connect()
        send()
    }

    /// Sends what changed (everything with `full`) and the latest diagnostics. `force` starts
    /// one even while another is under way (Forget, Delete Everything, Send to Hub Now).
    static func send(full: Bool = false, force: Bool = false, completion: (@MainActor @Sendable (TrainingHubUploader.Outcome) -> Void)? = nil) {
        guard let uploader = uploader() else {
            completion?(.notPaired)
            return
        }
        let diagnostics = diagnosticFiles
        let log = AfterwordStore.shared.log
        queue.async {
            importInbox(log: log)
            let outcome = uploader.sendStore(full: full, force: force)
            uploader.sendDiagnostics(diagnostics, force: force)
            if let completion {
                Task { @MainActor in completion(outcome) }
            }
        }
    }

    /// The shared-speech training inbox (DEC-72): says whether capture takes other apps' clips
    /// now (`status.json`), then files T3 Tabs' waiting clips into the store (source `ios-t3`), so
    /// the upload that follows carries them. Runs on `queue`.
    nonisolated private static func importInbox(log: AppLog) {
        guard let store, let container = SharedSpeechModels.sharedSpeechContainer else { return }
        let inbox = SharedSpeechTrainingInbox.directory(in: container)
        SharedSpeechTrainingInbox.publishStatus(of: store, to: inbox)
        let result = SharedSpeechTrainingInbox.importClips(from: inbox, into: store)
        if result != SharedSpeechTrainingInbox.ImportResult() {
            log.info("Training inbox: \(result.imported) imported, \(result.expired) expired, \(result.notCapturing) while not capturing, \(result.unreadable) unreadable, \(result.failed) not kept, \(result.orphans) orphaned audio")
        }
    }

    /// Capture was turned on or off, paused or resumed, or its window changed: tell other apps now.
    static func publishInboxStatus() {
        guard let store, let container = SharedSpeechModels.sharedSpeechContainer else { return }
        let inbox = SharedSpeechTrainingInbox.directory(in: container)
        queue.async { SharedSpeechTrainingInbox.publishStatus(of: store, to: inbox) }
    }

    /// iOS woke the app for the answers to the app's or the keyboard's uploads.
    static func handleBackgroundEvents(identifier: String, completion: @escaping () -> Void) -> Bool {
        guard identifier == TrainingHubUploader.appSessionID || identifier == TrainingHubUploader.keyboardSessionID,
              let uploader = uploader(identifier) else { return false }
        uploader.handleBackgroundEvents(completion: completion)
        return true
    }

    /// Runs `publish`, which gives the keyboard the dictation's text, and if that worked holds its
    /// clip (moved) for the keyboard's verdict. Returns what `publish` did.
    static func stageWarm(_ record: TrainingDictationRecord, audio: URL, jobID: String, once publish: () -> Bool) -> Bool {
        var published: Bool?
        store?.stageWarmDictation(record, audio: audio, jobID: jobID) {
            let worked = publish()
            published = worked
            return worked
        }
        return published ?? publish()
    }

    /// The app's and the keyboard's logs and the last dictation's timings (never text).
    private static var diagnosticFiles: [URL] {
        let log = AfterwordStore.shared.log.logFileURL
        var files = [log, log.deletingPathExtension().appendingPathExtension("prev.log")]
        if let container = KeyboardKitStorage.containerURL {
            let diagnostics = container.appendingPathComponent("Library/Application Support/diagnostics", isDirectory: true)
            files.append(diagnostics.appendingPathComponent("keyboard.log"))
            files.append(diagnostics.appendingPathComponent("keyboard.prev.log"))
            files.append(container.appendingPathComponent(KeyboardBridge.folderName, isDirectory: true).appendingPathComponent("last-dictation.json"))
        }
        return files
    }
}
#endif
