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
