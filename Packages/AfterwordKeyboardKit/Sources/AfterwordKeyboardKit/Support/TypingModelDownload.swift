import AfterwordCore
import Foundation
import Network
import Observation
import SwiftUI

// Smart context autocorrect's neural typing model (HexTypingLM-38M), got onto the iPhone by the
// Afterword app. Adapted from Hex's `TypingLMDownload` (MIT, anomalyco/hex; see
// THIRD_PARTY_NOTICES.md). This file is compiled into the keyboard extension too (it lives in
// the shared package), but only the app calls it, and every entry point is a no-op inside an
// app extension: the keyboard makes no network request and compiles nothing.

extension TypingLMModelStore {
    /// The release for `PinnedModelInstaller`. Its tokenizer is written again as the table the
    /// keyboard maps (`TypingLMTokenizer.compile`).
    static let pinned = {
        let name = "the typing model"
        return PinnedModel(
            name: name,
            downloadURL: release.downloadURL,
            asset: release.asset,
            bytes: release.bytes,
            sha256: release.sha256,
            folderName: folderName,
            // The zip (70 MB), what it unpacks to (79 MB) and the compiled copy (72 MB), with room to spare.
            freeSpaceNeeded: 300_000_000,
            maximumEntries: 128,
            maximumUnpackedBytes: 256 << 20,
            archiveEntries: archiveEntries,
            packages: [(packageName, release.compiledName)],
            requiredFiles: [tokenizerName, metadataName, licensesName],
            isInstalled: { installed(in: $0, requiresMarker: true) != nil },
            prepare: { folder in
                // One the keyboard would read differently than the model was trained with fails
                // here, not in the keyboard.
                let json = try Data(contentsOf: folder.appendingPathComponent(tokenizerName))
                guard let table = try? TypingLMTokenizer.compile(tokenizerJSON: json), TypingLMTokenizer(table: table) != nil else {
                    throw PinnedModelInstaller.InstallError(model: name, reason: .invalidBundle)
                }
                try table.write(to: folder.appendingPathComponent(tokenizerTableName), options: .atomic)
            }
        )
    }()
}

/// Whether the connection is one to download a large model on by itself: satisfied, not
/// cellular, not expensive (a personal hotspot) and not constrained (Low Data Mode).
@MainActor
final class TypingModelNetwork {
    static let shared = TypingModelNetwork()

    /// Nil until the monitor first reports.
    private(set) var isUnmetered: Bool?
    private var monitor: NWPathMonitor?
    private var observers: [@MainActor (Bool) -> Void] = []

    func observe(_ observer: @escaping @MainActor (Bool) -> Void) {
        observers.append(observer)
    }

    func watch() {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let unmetered = path.status == .satisfied && !path.isExpensive && !path.isConstrained
                && !path.usesInterfaceType(.cellular)
            Task { @MainActor in self?.report(unmetered: unmetered) }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        self.monitor = monitor
    }

    private func report(unmetered: Bool) {
        guard unmetered != isUnmetered else { return }
        isUnmetered = unmetered
        for observer in observers { observer(unmetered) }
    }
}

/// Smart context autocorrect's download as Settings shows it. Runs in the app only: starts by
/// itself on unmetered Wi-Fi with the room it needs (`PinnedModel.freeSpaceNeeded`) on iPhones that pass
/// `TypingLMHardwareGate.isEligible()`, pauses if the iPhone leaves Wi-Fi, and stops until asked
/// again when cancelled (for this session) or removed (`removedByUserKey`). Tapping Download is
/// the go-ahead for any connection.
@MainActor
@Observable
public final class TypingModelDownload {
    public static let shared = TypingModelDownload()
    /// Persisted when the user taps Remove so the model is not re-downloaded automatically until
    /// they tap Download, Try again, or switch Smart context autocorrect back on.
    static let removedByUserKey = "experiments.smartContextAutocorrect.removed"

    public enum State: Equatable, Sendable {
        case idle
        /// The share downloaded.
        case downloading(Double)
        /// Downloaded and checked: unpacking and compiling.
        case preparing
        case failed(String)
    }

    public private(set) var state = State.idle
    /// Bumped when what is on the iPhone changed, so views read it again.
    private(set) var revision = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The last run `stopTask` cancelled, until it has wound down: the next run waits for it, as
    /// both use the same `.partial` zip and unpacking folder.
    @ObservationIgnored private var stoppedTask: Task<Void, Never>?
    @ObservationIgnored private var runGeneration = 0
    @ObservationIgnored private var startedAutomatically = false
    /// Set when the user cancels or turns the switch off in this session.
    @ObservationIgnored private var suppressedForSession = false
    @ObservationIgnored private var watching = false
    @ObservationIgnored private let defaults: UserDefaults?

    init(defaults: UserDefaults? = KeyboardKitStorage.defaults) {
        self.defaults = defaults
    }

    /// App extensions (the keyboard) never download or compile the model.
    private static var runsInExtension: Bool { Bundle.main.bundleURL.pathExtension == "appex" }

    /// Snapshot fixtures and unit tests never start a download by themselves.
    private static var mayAutoDownloadInProcess: Bool {
        !runsInExtension && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    }

    /// Whether this iPhone runs the model at all (Afterword targets iPhone 17 and later, which all do).
    public var isEligible: Bool { TypingLMHardwareGate.isEligible() }

    public var isInstalled: Bool {
        _ = revision
        return TypingLMModelStore.installed() != nil
    }

    var isRemovedByUser: Bool {
        defaults?.bool(forKey: Self.removedByUserKey) ?? false
    }

    /// What the model takes on the iPhone now.
    public var installedBytes: Int64 {
        _ = revision
        return PinnedModelInstaller.bytesOnDisk(TypingLMModelStore.directory)
    }

    /// The release's download size.
    public var downloadBytes: Int64 { TypingLMModelStore.release.bytes }

    /// Starts the download by itself on launch and on foreground when the switch is on, the
    /// iPhone is eligible, the model is absent, the user has not cancelled or removed it, the
    /// connection is unmetered Wi-Fi, and there's room (`PinnedModel.freeSpaceNeeded`). Tight
    /// space and failures of an automatic try stay quietly at `.idle` ("Not downloaded").
    public func startAutomaticallyIfNeeded() {
        guard Self.mayAutoDownloadInProcess,
              FullKeyboardSettings(defaults: defaults).smartContextAutocorrect,
              isEligible,
              !isInstalled,
              task == nil,
              !suppressedForSession,
              !isRemovedByUser,
              case .idle = state else {
            return
        }
        watch()
        guard TypingModelNetwork.shared.isUnmetered == true else { return }
        beginDownload(automatic: true)
    }

    /// The switch was turned on: the keyboard may try a load it had set aside again, and the
    /// model downloads by itself on unmetered Wi-Fi.
    public func switchTurnedOn() {
        guard !Self.runsInExtension else { return }
        defaults?.removeObject(forKey: KeyboardNeuralLM.loadingKey)
        defaults?.removeObject(forKey: Self.removedByUserKey)
        suppressedForSession = false
        if case .failed = state { state = .idle }
        startAutomaticallyIfNeeded()
    }

    /// The switch was turned off: a download under way stops. What is on the iPhone stays
    /// until Remove.
    public func switchTurnedOff() {
        suppressedForSession = true
        stopTask()
        if case .failed = state { state = .idle }
    }

    /// Download, tapped: clears earlier cancel/remove guards and runs on any connection.
    public func start() {
        guard !Self.runsInExtension else { return }
        suppressedForSession = false
        defaults?.removeObject(forKey: Self.removedByUserKey)
        beginDownload(automatic: false)
    }

    private func beginDownload(automatic: Bool) {
        guard task == nil, !isInstalled, isEligible else { return }
        startedAutomatically = automatic
        runGeneration += 1
        let generation = runGeneration
        state = .downloading(0)
        let onProgress: @Sendable (Double) -> Void = { [weak self] share in
            Task { @MainActor [weak self] in self?.show(.downloading(share), generation: generation) }
        }
        let onPreparing: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.show(.preparing, generation: generation) }
        }
        let previous = stoppedTask
        stoppedTask = nil
        task = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            do {
                try Task.checkCancellation()
                try await PinnedModelInstaller.install(
                    TypingLMModelStore.pinned, root: TypingLMModelStore.modelsRoot, progress: onProgress, preparing: onPreparing
                )
                guard !Task.isCancelled else { return }
                await self?.finish(.idle, generation: generation)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                let next: State = automatic ? .idle : .failed(Self.message(for: error))
                await self?.finish(next, generation: generation)
            }
        }
    }

    private func watch() {
        TypingModelNetwork.shared.watch()
        guard !watching else { return }
        watching = true
        TypingModelNetwork.shared.observe { [weak self] unmetered in
            self?.networkChanged(unmetered)
        }
    }

    /// Off Wi-Fi, an automatic download stops (resuming from `.partial` back on Wi-Fi) without
    /// counting as a user cancellation.
    private func networkChanged(_ unmetered: Bool) {
        if unmetered {
            startAutomaticallyIfNeeded()
        } else if task != nil, startedAutomatically {
            if case .preparing = state { return }
            stopTask()
        }
    }

    private nonisolated static func message(for error: Error) -> String {
        if PinnedModelInstaller.isDownloadFailure(error) {
            return "The typing model didn't download. Check your connection and try again."
        }
        if let error = error as? PinnedModelInstaller.InstallError, case .notEnoughSpace = error.reason {
            return error.localizedDescription
        }
        return "The typing model couldn't be prepared. Try again."
    }

    private func show(_ next: State, generation: Int) {
        guard task != nil, generation == runGeneration else { return }
        switch (state, next) {
        case (.downloading(let shown), .downloading(let share)) where share <= shown: return
        case (.preparing, .downloading): return
        default: state = next
        }
    }

    private func finish(_ next: State, generation: Int) {
        guard generation == runGeneration else { return }
        task = nil
        startedAutomatically = false
        state = next
        revision += 1
        // A keyboard that set a load aside may try this copy.
        defaults?.removeObject(forKey: KeyboardNeuralLM.loadingKey)
    }

    private func stopTask() {
        runGeneration += 1
        guard let running = task else { return }
        task = nil
        startedAutomatically = false
        running.cancel()
        stoppedTask = running
        state = .idle
    }

    /// Stops a download for this session; what it has stays for the next one to go on from.
    public func cancel() {
        suppressedForSession = true
        stopTask()
    }

    public func retry() {
        if case .failed = state { state = .idle }
        start()
    }

    /// Remove: the download stops, the model goes, and automatic download stays off until the
    /// user taps Download or switches Smart context autocorrect back on. Returns the bytes freed.
    @discardableResult
    public func removeDownload() -> Int64 {
        defaults?.set(true, forKey: Self.removedByUserKey)
        suppressedForSession = true
        stopTask()
        let freed = PinnedModelInstaller.remove(TypingLMModelStore.pinned, root: TypingLMModelStore.modelsRoot)
        state = .idle
        revision += 1
        return freed
    }
}

/// Settings › Keyboard: Smart context autocorrect's switch, where its model stands in a few
/// words, and the one thing to do about it (Download, Cancel, Try again, Remove).
public struct SmartContextAutocorrectSection: View {
    @State private var isOn = FullKeyboardSettings().smartContextAutocorrect
    private let download: TypingModelDownload

    public init(download: TypingModelDownload = .shared) {
        self.download = download
    }

    public var body: some View {
        Section {
            Toggle("Smart context autocorrect", isOn: $isOn)
                .disabled(!download.isEligible)
                .onChange(of: isOn) { _, on in
                    FullKeyboardSettings().smartContextAutocorrect = on
                    if on { download.switchTurnedOn() } else { download.switchTurnedOff() }
                    KeyboardBridgeSignal.preferences.post()
                }
            if isOn || download.isInstalled {
                status
            }
        } footer: {
            Text("""
            An on-device language model (HexTypingLM, 38M parameters) reads the line you're typing, \
            catches real-word typos like "how can we fix thus", and fixes the word before once the \
            next one is in. Never used in password, one-time code, card or address fields. Downloads \
            once over Wi-Fi (\(Self.megabytes(download.downloadBytes))); nothing you type leaves the iPhone.
            """)
        }
    }

    @ViewBuilder
    private var status: some View {
        let installed = download.isEligible && download.isInstalled
        let bytes = installed ? download.installedBytes : 0
        let runtime = installed ? TypingModelRuntimeTelemetry.read() : nil
        VStack(alignment: .leading, spacing: 6) {
            Text(Self.line(eligible: download.isEligible, state: download.state, installed: installed, downloadBytes: download.downloadBytes, runtime: runtime))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("smart-context-status")
            if case .downloading(let share) = download.state {
                ProgressView(value: share)
            }
        }
        if download.isEligible {
            switch download.state {
            case .downloading:
                Button("Cancel Download") { download.cancel() }
            case .preparing:
                EmptyView()
            case .failed:
                Button("Try Again") { download.retry() }
            case .idle where installed:
                Button("Remove Model (\(Self.megabytes(bytes)))", role: .destructive) { download.removeDownload() }
            case .idle:
                Button("Download Model") { download.start() }
            }
        }
    }

    static func line(
        eligible: Bool,
        state: TypingModelDownload.State,
        installed: Bool,
        downloadBytes: Int64,
        runtime: TypingModelRuntimeSnapshot? = nil
    ) -> String {
        guard eligible else { return "Needs an iPhone with 6 GB of memory or more." }
        switch state {
        case .downloading: return "Downloading…"
        case .preparing: return "Preparing model…"
        case .failed(let message): return message
        case .idle:
            guard installed else { return "Not downloaded · \(megabytes(downloadBytes))" }
            if let runtime {
                return "Ready · \(runtime.displayDetail)"
            }
            return "Ready · Open keyboard to load"
        }
    }

    static func megabytes(_ bytes: Int64) -> String {
        "\(Int((Double(bytes) / 1_000_000).rounded())) MB"
    }
}
