#if os(macOS) && AFTERWORD_OWNER_BUILD
import AfterwordCore
import AppKit
import SwiftUI

/// Personal builds only (`docs/TRAINING_CAPTURE.md`): the Mac's Training Capture vault
/// (`~/Library/Application Support/Afterword/TrainingVault/`). It keeps this Mac's own
/// push-to-talk dictations (enrolled, not paused, and only where the privacy checks pass),
/// holds what `scripts/training-pull.py` collects from the iPhones, and deletes everything past
/// its window every hour. Distribution builds don't compile this file.
@MainActor
final class MacTrainingCapture: ObservableObject {
    static let shared = MacTrainingCapture(root: MacTrainingCapture.defaultVaultURL)

    static var defaultVaultURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL.applicationSupportDirectory
        return appSupport
            .appendingPathComponent("Afterword", isDirectory: true)
            .appendingPathComponent(TrainingCaptureBuild.vaultFolderName, isDirectory: true)
    }

    static let sweepInterval: TimeInterval = 60 * 60

    let vault: TrainingVault
    @Published private(set) var settings: TrainingVaultSettings
    @Published private(set) var device: TrainingDeviceInfo?
    @Published private(set) var devices: [TrainingVault.DeviceSummary] = []
    @Published private(set) var fixtures: [TrainingFixture] = []
    /// The newest nightly report (`scripts/training-pull.py nightly`), if one is still kept.
    @Published private(set) var latestReport: TrainingReport?
    private var sweepTimer: Timer?
    private let queue = DispatchQueue(label: "com.kmedved.afterword.mac.training", qos: .utility)

    init(root: URL) {
        vault = TrainingVault(root: root)
        settings = vault.settings()
        device = settings.localDeviceID.flatMap { vault.store(deviceID: $0).device() }
    }

    var isCapturing: Bool { device?.isCapturing == true }

    /// At launch: expires the vault now, then every hour.
    func start() {
        guard sweepTimer == nil else { return }
        sweep()
        let timer = Timer(timeInterval: Self.sweepInterval, repeats: true) { _ in
            MainActor.assumeIsolated { MacTrainingCapture.shared.sweep() }
        }
        timer.tolerance = 5 * 60
        RunLoop.main.add(timer, forMode: .common)
        sweepTimer = timer
    }

    func sweep() {
        let vault = vault
        queue.async {
            vault.sweep()
            Task { @MainActor in MacTrainingCapture.shared.refresh() }
        }
    }

    func refresh() {
        settings = vault.settings()
        device = settings.localDeviceID.flatMap { vault.store(deviceID: $0).device() }
        devices = vault.deviceSummaries()
        fixtures = vault.fixtures()
        latestReport = vault.reports().first
    }

    func openLatestReport() {
        guard let report = latestReport else { return }
        let url = vault.root.appendingPathComponent(TrainingVault.reportsFolderName, isDirectory: true)
            .appendingPathComponent("\(report.fileStem).md")
        if FileManager.default.fileExists(atPath: url.path) { NSWorkspace.shared.open(url) }
    }

    // MARK: Settings

    func setEnrolled(_ enrolled: Bool) {
        updateLocalDevice {
            $0.enrolled = enrolled
            if enrolled {
                $0.paused = false
                $0.consentedAt = $0.consentedAt ?? Date().timeIntervalSince1970
            }
        }
    }

    func setPaused(_ paused: Bool) {
        updateLocalDevice { $0.paused = paused }
    }

    /// A shorter window is final for what it deletes: everything captured before the new
    /// cutoff is purged everywhere (`purgeBefore`), so widening the window again later brings
    /// nothing back from a phone that hadn't swept yet.
    func setRetentionDays(_ days: Int) {
        let now = Date()
        vault.updateSettings(now: now) {
            if days < $0.retentionDays {
                let cutoff = TrainingCapture.cutoff(now: now, retentionDays: days).timeIntervalSince1970
                $0.purgeBefore = max($0.purgeBefore ?? 0, cutoff)
            }
            $0.retentionDays = days
        }
        if device != nil { updateLocalDevice { $0.retentionDays = days } }
        sweep()
    }

    func setFixtureCap(_ cap: Int) {
        vault.updateSettings { $0.fixtureCap = cap }
        refresh()
    }

    func removeFixture(_ id: String) {
        vault.removeFixture(id: id)
        refresh()
    }

    /// Waits for a pull under way (it holds the vault's lock), so it runs off the main thread.
    func deleteEverything() {
        let vault = vault
        queue.async {
            vault.deleteEverything()
            Task { @MainActor in MacTrainingCapture.shared.refresh() }
        }
    }

    func revealInFinder() {
        try? FileManager.default.createDirectory(at: vault.root, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([vault.root])
    }

    private func updateLocalDevice(_ change: (inout TrainingDeviceInfo) -> Void) {
        let store = vault.localStore()
        let initial = TrainingDeviceInfo(
            platform: "macos",
            name: Host.current().localizedName ?? "Mac",
            retentionDays: vault.settings().retentionDays
        )
        store.updateDevice(creating: initial, change)
        refresh()
    }

    // MARK: Capture

    /// Keeps one push-to-talk dictation (16 kHz mono samples as Int16 WAV) when capturing. The
    /// controller calls this only after its privacy checks passed.
    func keep(_ record: TrainingDictationRecord, samples: [Float]) {
        guard isCapturing else { return }
        let store = vault.localStore()
        queue.async {
            var audio: URL?
            if !samples.isEmpty {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("afterword-training-\(record.id).wav")
                if MacDictationDiagnosticCapture.writeInt16WAV(samples: samples, sampleRate: 16_000, to: url) {
                    audio = url
                }
            }
            store.appendDictation(record, audio: audio)
            // Moved into the vault when kept; otherwise the temporary WAV goes.
            if let audio { try? FileManager.default.removeItem(at: audio) }
        }
    }
}

/// Settings › Dictation › Training (personal builds).
struct MacTrainingSettingsSection: View {
    @ObservedObject private var training = MacTrainingCapture.shared
    @State private var showsConsent = false
    @State private var confirmsDelete = false
    @State private var showsFixtures = false
    @State private var showsProposals = false

    var body: some View {
        Section {
            Toggle("Keep Push-to-Talk Dictations for Training", isOn: Binding(
                get: { training.device?.enrolled ?? false },
                set: { on in
                    if on, training.device?.consentedAt == nil { showsConsent = true } else { training.setEnrolled(on) }
                }
            ))
            if training.device?.enrolled == true {
                Toggle("Pause", isOn: Binding(get: { training.device?.paused ?? false }, set: { training.setPaused($0) }))
            }
            Picker("Keep For", selection: Binding(get: { training.settings.retentionDays }, set: { training.setRetentionDays($0) })) {
                ForEach(TrainingCapture.retentionDayOptions, id: \.self) { Text("\($0) days").tag($0) }
            }
            Picker("Approved Test Cases", selection: Binding(get: { training.settings.fixtureCap }, set: { training.setFixtureCap($0) })) {
                ForEach(TrainingCapture.fixtureCapOptions, id: \.self) { Text($0 == 0 ? "Keep None" : "Up to \($0)").tag($0) }
            }
            ForEach(training.devices) { summary in
                LabeledContent(summary.isLocal ? "This Mac" : (summary.device?.name ?? "iPhone")) {
                    Text(Self.describe(summary))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if !training.fixtures.isEmpty {
                DisclosureGroup("Approved Test Cases (\(training.fixtures.count))", isExpanded: $showsFixtures) {
                    ForEach(training.fixtures) { fixture in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(fixture.expectedText).font(.callout).lineLimit(2)
                                Text(fixture.producedText ?? fixture.rawText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Button(role: .destructive) { training.removeFixture(fixture.id) } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .help("Delete this test case")
                        }
                    }
                }
            }
            if let report = training.latestReport {
                LabeledContent("Latest Report") {
                    HStack {
                        Text("\(report.kind.capitalized), \(Date(timeIntervalSince1970: report.generatedAt).formatted(.relative(presentation: .named)))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Open") { training.openLatestReport() }
                            .controlSize(.small)
                    }
                }
                if !report.candidates.isEmpty {
                    DisclosureGroup("Proposals (\(report.candidates.count), nothing applied)", isExpanded: $showsProposals) {
                        ForEach(report.candidates) { candidate in
                            LabeledContent(candidate.title) {
                                Text("fixes \(candidate.fixes) / breaks \(candidate.breaks)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(candidate.breaks > 0 ? .orange : .secondary)
                            }
                            .font(.callout)
                        }
                    }
                }
            }
            HStack {
                Button("Reveal in Finder") { training.revealInFinder() }
                Spacer()
                Button("Delete Everything…", role: .destructive) { confirmsDelete = true }
            }
            .controlSize(.small)
        } header: {
            Text("Training (Personal Build)")
        } footer: {
            Text("Keeps your own dictations (audio and text) and what your iPhones collect for tuning Afterword on this Mac. Everything is deleted \(training.settings.retentionDays) days after it's captured, checked every hour; approved text-only test cases are kept until you delete them, up to the cap. Never from password fields, a target that changed, or apps on the privacy deny list. Excluded from Time Machine.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear { training.refresh() }
        .alert("Keep Your Dictations for Training?", isPresented: $showsConsent) {
            Button("Keep My Dictations") { training.setEnrolled(true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This personal build will keep the audio and text of your push-to-talk dictations on this Mac for \(training.settings.retentionDays) days, to measure and tune Afterword. Nothing leaves this Mac. You can pause, change how long, or delete everything at any time.")
        }
        .confirmationDialog("Delete All Training Data?", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("Delete Everything", role: .destructive) { training.deleteEverything() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes every kept dictation, collected iPhone data and approved test case on this Mac. Anything captured before now is refused by later pulls, and your iPhones delete their copies at the next one.")
        }
    }

    private static func describe(_ summary: TrainingVault.DeviceSummary) -> String {
        let size = ByteCountFormatter.string(fromByteCount: summary.summary.totalBytes, countStyle: .file)
        var parts = ["\(summary.summary.dictations) dictations", "\(summary.summary.audioFiles) clips", size]
        if let pull = summary.lastPull {
            parts.append("pulled " + Date(timeIntervalSince1970: pull.at).formatted(.relative(presentation: .named)))
        } else if !summary.isLocal {
            parts.append("never pulled")
        }
        return parts.joined(separator: " · ")
    }
}
#endif
