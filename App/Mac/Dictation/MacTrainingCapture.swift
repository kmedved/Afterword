#if os(macOS) && AFTERWORD_OWNER_BUILD
import AfterwordCore
import AppKit
import Network
import SwiftUI

/// Personal builds only (`docs/TRAINING_CAPTURE.md`): the Mac's Training Capture vault
/// (`~/Library/Application Support/Afterword/TrainingVault/`). It keeps this Mac's own
/// push-to-talk dictations (enrolled, not paused, and only where the privacy checks pass) and
/// deletes everything past its window every hour. On the hub it also holds what
/// `scripts/training-pull.py` collects from the iPhones and the other Macs; any other Mac hands
/// its own dictations off to the hub (`MacTrainingHub`). Distribution builds don't compile this file.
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
    /// The hub's receipt for this Mac's own dictations (only on a Mac that hands off).
    @Published private(set) var localReceipt: TrainingCollectionReceipt?
    /// This Mac's own kept dictations.
    @Published private(set) var localDictations = 0
    /// Why the last Forget or Delete didn't happen (nothing was deleted or handed off).
    @Published private(set) var deletionError: String?
    private var sweepTimer: Timer?
    private let queue = DispatchQueue(label: "com.kmedved.afterword.mac.training", qos: .utility)

    init(root: URL) {
        vault = TrainingVault(root: root)
        settings = vault.settings()
        device = settings.localDeviceID.flatMap { vault.store(deviceID: $0).device() }
    }

    var isCapturing: Bool { device?.isCapturing == true }

    /// At launch: names this Mac's folder for its device id, expires the vault now, then every
    /// hour, and starts handing off to the hub when one is set.
    func start() {
        guard sweepTimer == nil else { return }
        vault.alignLocalStore()
        enrollByDefault()
        sweep()
        MacTrainingHub.shared.start()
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
        let local = settings.localDeviceID.map { vault.store(deviceID: $0) }
        device = local?.device()
        localReceipt = local?.receipt()
        devices = vault.deviceSummaries()
        localDictations = devices.first { $0.isLocal }?.summary.dictations ?? 0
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

    /// On by default in personal builds, for a Mac that has never had it set; never over the
    /// owner's off or pause (`docs/DECISIONS.md` §18).
    private func enrollByDefault() {
        let vault = vault
        let store = vault.localStore()
        store.enrollByDefault(TrainingDeviceInfo(
            deviceID: store.root.lastPathComponent,
            platform: "macos",
            name: Host.current().localizedName ?? "Mac",
            retentionDays: vault.settings().retentionDays
        ))
        refresh()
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

    /// Everything in this vault: on the hub, every device's collected data, the reports and the
    /// test cases; anything captured until now is refused by later pulls and handoffs. Waits for
    /// a pull under way (it holds the vault's lock), so it runs off the main thread.
    func deleteEverything() {
        let vault = vault
        queue.async {
            vault.deleteEverything()
            Task { @MainActor in MacTrainingCapture.shared.refresh() }
        }
    }

    /// This Mac's own dictations only (a new generation, so the hub drops its copies at the next
    /// handoff, which starts shortly).
    func deleteLocal() {
        let vault = vault
        queue.async {
            let deleted = vault.localStore().deleteEverything()
            Task { @MainActor in
                MacTrainingCapture.shared.finishDeletion(deleted, failure: "Couldn't delete this Mac's dictations (nothing was deleted).")
            }
        }
    }

    /// Forgets this Mac's newest kept dictation, here and (at the next handoff) on the hub.
    func forgetLastDictation() {
        let vault = vault
        queue.async {
            let forgotten = vault.localStore().forgetLastDictation() != nil
            Task { @MainActor in
                MacTrainingCapture.shared.finishDeletion(forgotten, failure: "Couldn't forget the last dictation (nothing was deleted).")
            }
        }
    }

    /// Hands a deletion to the hub shortly, or, when it couldn't be done here (its tombstone
    /// couldn't be written), says so and sends nothing.
    private func finishDeletion(_ done: Bool, failure: String) {
        deletionError = done ? nil : failure
        refresh()
        if done { MacTrainingHub.shared.schedule(after: MacTrainingHub.afterDeletion) }
    }

    func setHubHost(_ host: String?) {
        vault.updateSettings { $0.hubHost = host }
        if host == nil {
            // The hub's window and purge stop applying here once it no longer collects.
            vault.localStore().removeReceipt()
        }
        refresh()
    }

    func revealInFinder() {
        try? FileManager.default.createDirectory(at: vault.root, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([vault.root])
    }

    private func updateLocalDevice(_ change: (inout TrainingDeviceInfo) -> Void) {
        let store = vault.localStore()
        let initial = TrainingDeviceInfo(
            deviceID: store.root.lastPathComponent,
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
            let kept = store.appendDictation(record, audio: audio) != nil
            // Moved into the vault when kept; otherwise the temporary WAV goes.
            if let audio { try? FileManager.default.removeItem(at: audio) }
            if kept {
                Task { @MainActor in MacTrainingHub.shared.schedule(after: MacTrainingHub.afterCapture) }
            }
        }
    }
}

/// Settings › Dictation › Training (personal builds).
struct MacTrainingSettingsSection: View {
    @ObservedObject private var training = MacTrainingCapture.shared
    @ObservedObject private var hub = MacTrainingHub.shared
    @State private var confirmsDeleteLocal = false
    @State private var confirmsDeleteHub = false
    @State private var showsFixtures = false
    @State private var showsProposals = false
    @State private var showsHubReport = false
    @State private var hubDraft = ""

    private var hubHost: String? { training.settings.hubHost }

    var body: some View {
        Section {
            Toggle("Keep Push-to-Talk Dictations for Training", isOn: Binding(
                get: { training.device?.enrolled ?? false },
                set: { training.setEnrolled($0) }
            ))
            if training.device?.enrolled == true {
                Toggle("Pause", isOn: Binding(get: { training.device?.paused ?? false }, set: { training.setPaused($0) }))
            }
            Picker("Keep For", selection: Binding(get: { training.settings.retentionDays }, set: { training.setRetentionDays($0) })) {
                ForEach(TrainingCapture.retentionDayOptions, id: \.self) { Text("\($0) days").tag($0) }
            }
            hubRows
            if hubHost == nil {
                Picker("Approved Test Cases", selection: Binding(get: { training.settings.fixtureCap }, set: { training.setFixtureCap($0) })) {
                    ForEach(TrainingCapture.fixtureCapOptions, id: \.self) { Text($0 == 0 ? "Keep None" : "Up to \($0)").tag($0) }
                }
            }
            ForEach(training.devices) { summary in
                LabeledContent(summary.isLocal ? "This Mac" : (summary.device?.name ?? "iPhone")) {
                    Text(Self.describe(summary, now: Date()))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(summary.isLocal || !Self.isStale(summary.summary.lastCollectedAt) ? .secondary : Color.orange)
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
                            MacTrainingCandidateRow(candidate: candidate)
                        }
                    }
                }
            }
            HStack {
                Button("Reveal in Finder") { training.revealInFinder() }
                if training.localDictations > 0 {
                    Button("Forget Last Dictation") { training.forgetLastDictation() }
                        .help("Deletes this Mac's newest kept dictation here and, at the next handoff, on the hub")
                }
                Spacer()
                Menu("Delete…") {
                    Button("Delete This Mac's Dictations…", role: .destructive) { confirmsDeleteLocal = true }
                    Button(hubHost == nil ? "Delete Everything on This Mac…" : "Delete Everything on the Hub…", role: .destructive) {
                        confirmsDeleteHub = true
                    }
                }
                .fixedSize()
            }
            .controlSize(.small)
            if let error = training.deletionError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("Training (Personal Build)")
        } footer: {
            Text(footer)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear {
            training.refresh()
            hubDraft = hubHost ?? ""
        }
        .sheet(isPresented: $showsHubReport) {
            MacTrainingHubReportView(host: hubHost ?? "")
        }
        .confirmationDialog("Delete This Mac's Dictations?", isPresented: $confirmsDeleteLocal, titleVisibility: .visible) {
            Button("Delete This Mac's Dictations", role: .destructive) { training.deleteLocal() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(hubHost == nil
                 ? "Deletes every push-to-talk dictation this Mac kept. Anything it collected from other devices stays."
                 : "Deletes every push-to-talk dictation this Mac kept, here now and on the hub at the next handoff (in a few seconds when the hub can be reached).")
        }
        .confirmationDialog(hubHost == nil ? "Delete All Training Data on This Mac?" : "Delete All Training Data on the Hub?",
                            isPresented: $confirmsDeleteHub, titleVisibility: .visible) {
            Button("Delete Everything", role: .destructive) {
                if hubHost == nil { training.deleteEverything() } else { hub.deleteEverythingOnHub() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(hubHost == nil
                 ? "Deletes every kept dictation, everything collected from your iPhones and other Macs, the reports and the approved test cases on this Mac. Anything captured before now is refused by later pulls and handoffs, and each device deletes its copies the next time it is collected."
                 : "Deletes everything the hub collected from every device, its reports and its approved test cases. Anything captured before now is refused from then on, and each device, this Mac included, deletes its copies the next time it is collected.")
        }
    }

    @ViewBuilder private var hubRows: some View {
        if let host = hubHost {
            LabeledContent("Hub") {
                HStack {
                    Text(collectedText(host: host))
                        .font(.caption)
                        .foregroundStyle(Self.isStale((training.localReceipt?.collectedAt).map { Date(timeIntervalSince1970: $0) }) ? Color.orange : .secondary)
                    if hub.isHandingOff { ProgressView().controlSize(.small) }
                }
            }
            if let error = hub.lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Button("Hand Off Now") { hub.handOffNow() }
                    .disabled(hub.isHandingOff)
                Button("Hub Report…") { showsHubReport = true }
                Spacer()
                Button("Disconnect") { hub.disconnect() }
                    .help("This Mac keeps its own dictations again (the hub keeps what it collected until it expires)")
            }
            .controlSize(.small)
        } else {
            LabeledContent("Hand Off To Hub") {
                HStack {
                    TextField("Hub", text: $hubDraft, prompt: Text("ssh host, e.g. m5max"))
                        .labelsHidden()
                        .frame(maxWidth: 180)
                        .onSubmit { hub.connect(host: hubDraft) }
                    Button(hub.isConnecting ? "Connecting…" : "Connect") { hub.connect(host: hubDraft) }
                        .disabled(hub.isConnecting || !MacTrainingHubClient.isValidHost(hubDraft))
                }
            }
            if let message = hub.connectMessage {
                Text(message).font(.caption).foregroundStyle(hub.connectFailed ? .red : .secondary)
            }
        }
    }

    private func collectedText(host: String) -> String {
        let name = training.localReceipt?.collectorName ?? host
        guard let at = training.localReceipt?.collectedAt else { return "Not collected by \(name) yet" }
        return "Collected by \(name) · \(Date(timeIntervalSince1970: at).formatted(.relative(presentation: .named)))"
    }

    private var footer: String {
        let days = training.settings.retentionDays
        if let host = hubHost {
            return "On by default in this personal build: keeps your own dictations (audio and text) on this Mac and hands them to the hub (\(host)) over SSH, at launch, on wake, when the network changes, a minute after each dictation and every hour. Its audio is deleted here once the hub has it. Everything is deleted \(days) days after it's captured (or sooner if the hub keeps less), here and on the hub. The hub's reports are fetched when you open them and never saved here. Turning it off or pausing it stays that way. Never from password fields, a target that changed, or apps on the privacy deny list. Excluded from Time Machine."
        }
        return "On by default in this personal build: keeps your own dictations (audio and text) and, on the hub, what your iPhones and other Macs hand it, for tuning Afterword on this Mac. Turning it off or pausing it stays that way. Everything is deleted \(days) days after it's captured, checked every hour; approved text-only test cases are kept until you delete them, up to the cap. Never from password fields, a target that changed, or apps on the privacy deny list. Excluded from Time Machine."
    }

    static func isStale(_ collectedAt: Date?) -> Bool {
        collectedAt.map { Date().timeIntervalSince($0) > TrainingCapture.staleCollectionSeconds } ?? true
    }

    private static func describe(_ summary: TrainingVault.DeviceSummary, now: Date) -> String {
        let size = ByteCountFormatter.string(fromByteCount: summary.summary.totalBytes, countStyle: .file)
        var parts = ["\(summary.summary.dictations) dictations", "\(summary.summary.audioFiles) clips", size]
        if !summary.isLocal {
            if let at = summary.summary.lastCollectedAt {
                parts.append("collected " + at.formatted(.relative(presentation: .named)))
            } else {
                parts.append("never collected")
            }
        }
        return parts.joined(separator: " · ")
    }
}

/// One scored proposal (nothing is applied).
struct MacTrainingCandidateRow: View {
    let candidate: TrainingCandidate

    var body: some View {
        LabeledContent(candidate.title) {
            Text("fixes \(candidate.fixes) / breaks \(candidate.breaks)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(candidate.breaks > 0 ? .orange : .secondary)
        }
        .font(.callout)
    }
}

// MARK: - Hub handoff

/// Hands this Mac's own Training Capture to the hub (`docs/TRAINING_CAPTURE.md`, "Macs hand off to
/// the hub"): over SSH with this Mac's restricted key (`TrainingVault/hub/id_ed25519`, which the
/// hub only lets run `training-pull.py serve`), at launch, on wake, when the network comes back, a
/// minute after a dictation, shortly after a forget or delete, and every hour. One handoff at a
/// time; each sends a snapshot of this Mac's folder and saves the hub's receipt, after which the
/// hourly sweep (run right away) deletes the audio the hub now has.
@MainActor
final class MacTrainingHub: ObservableObject {
    static let shared = MacTrainingHub()

    static let afterLaunch: TimeInterval = 20
    static let afterWake: TimeInterval = 30
    static let afterNetwork: TimeInterval = 15
    static let afterCapture: TimeInterval = 60
    static let afterDeletion: TimeInterval = 5
    static let interval: TimeInterval = 60 * 60

    @Published private(set) var isHandingOff = false
    @Published private(set) var lastError: String?
    @Published private(set) var isConnecting = false
    @Published private(set) var connectMessage: String?
    @Published private(set) var connectFailed = false

    private var pending: DispatchWorkItem?
    private var pendingAt: Date?
    private var again = false
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var pathMonitor: NWPathMonitor?
    private var lastPathSatisfied: Bool?

    private var training: MacTrainingCapture { .shared }
    private var vault: TrainingVault { training.vault }

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.interval, repeats: true) { _ in
            MainActor.assumeIsolated { MacTrainingHub.shared.schedule(after: 0) }
        }
        timer.tolerance = 5 * 60
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { MacTrainingHub.shared.schedule(after: MacTrainingHub.afterWake) }
        }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in MacTrainingHub.shared.networkChanged(satisfied: satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "com.kmedved.afterword.mac.training-hub.path", qos: .utility))
        pathMonitor = monitor
        schedule(after: Self.afterLaunch)
    }

    private func networkChanged(satisfied: Bool) {
        defer { lastPathSatisfied = satisfied }
        if satisfied, lastPathSatisfied == false { schedule(after: Self.afterNetwork) }
    }

    /// Hands off within `seconds` (an earlier one already scheduled stands). Nothing without a hub.
    func schedule(after seconds: TimeInterval) {
        guard training.settings.hubHost != nil else { return }
        let due = Date().addingTimeInterval(seconds)
        if let pendingAt, pendingAt <= due { return }
        pending?.cancel()
        let item = DispatchWorkItem { MainActor.assumeIsolated { MacTrainingHub.shared.handOffNow() } }
        pending = item
        pendingAt = due
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func handOffNow() {
        pending?.cancel()
        pending = nil
        pendingAt = nil
        guard let host = training.settings.hubHost else { return }
        guard !isHandingOff else {
            again = true  // something changed during this handoff: one more right after
            return
        }
        isHandingOff = true
        let vault = vault
        Task.detached(priority: .utility) {
            let error = MacTrainingHubClient.handOff(vault: vault, host: host)
            await MainActor.run {
                let hub = MacTrainingHub.shared
                hub.isHandingOff = false
                hub.lastError = error
                MacTrainingCapture.shared.refresh()
                if hub.again {
                    hub.again = false
                    hub.schedule(after: 1)
                }
            }
        }
    }

    /// Makes this Mac's restricted key (once), has the hub authorize it (over your own SSH
    /// access to it), checks it works, then hands off.
    func connect(host rawHost: String) {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MacTrainingHubClient.isValidHost(host), !isConnecting else { return }
        guard let deviceID = vault.localStore().device()?.deviceID else {
            connectFailed = true
            connectMessage = "Turn on Keep Push-to-Talk Dictations for Training first."
            return
        }
        isConnecting = true
        connectFailed = false
        connectMessage = "Connecting to \(host)…"
        let vault = vault
        Task.detached(priority: .userInitiated) {
            let result = MacTrainingHubClient.connect(vault: vault, host: host, deviceID: deviceID)
            await MainActor.run {
                let hub = MacTrainingHub.shared
                hub.isConnecting = false
                switch result {
                case .success:
                    hub.connectFailed = false
                    hub.connectMessage = nil
                    hub.lastError = nil
                    MacTrainingCapture.shared.setHubHost(host)
                    hub.schedule(after: 0)
                case .failure(let failure):
                    hub.connectFailed = true
                    hub.connectMessage = failure.message
                }
            }
        }
    }

    /// This Mac keeps its own dictations again. The key is deleted; the hub's copy of what it
    /// collected expires there as usual (or goes with Delete Everything on the Hub first).
    func disconnect() {
        pending?.cancel()
        pending = nil
        pendingAt = nil
        lastError = nil
        MacTrainingCapture.shared.setHubHost(nil)
        _ = vault.localStore().removeHubEndpoint()
        let folder = vault.root.appendingPathComponent(TrainingVault.hubFolderName, isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
    }

    func deleteEverythingOnHub() {
        guard let host = training.settings.hubHost else { return }
        let vault = vault
        Task.detached(priority: .userInitiated) {
            let result = MacTrainingHubClient.request(vault: vault, host: host, ["delete-hub"], timeout: 120).map { _ in () }
            await MainActor.run {
                let hub = MacTrainingHub.shared
                switch result {
                case .success:
                    hub.lastError = nil
                    hub.schedule(after: 1)  // its receipt brings the purge here
                case .failure(let failure):
                    hub.lastError = "Couldn't delete on the hub: \(failure.message)"
                }
            }
        }
    }
}

/// The SSH side of the handoff (`training-pull.py serve` on the hub). Blocking: call it off the
/// main thread. Never sends anything but this Mac's own folder; never saves what the hub returns
/// except the receipt for this Mac.
enum MacTrainingHubClient {
    struct Failure: Error {
        var message: String
    }

    static let ssh = "/usr/bin/ssh"
    static let sshKeygen = "/usr/bin/ssh-keygen"
    static let tar = "/usr/bin/tar"
    static let handoffTimeout: TimeInterval = 30 * 60
    /// The hub's copy of the pull tool, installed by `training-pull.py install-agent`.
    static let remoteScript = "\"$HOME/Library/Application Support/Afterword/TrainingVault/bin/training-pull.py\""

    /// An `~/.ssh/config` alias or host name, optionally `user@`: letters, digits, `.`, `_`, `-`.
    static func isValidHost(_ host: String) -> Bool {
        let parts = host.split(separator: "@", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), host.count <= 253 else { return false }
        return parts.allSatisfy { part in
            guard let first = part.first, first.isASCII, first.isLetter || first.isNumber else { return false }
            return part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-") }
        }
    }

    static func keyURL(_ vault: TrainingVault) -> URL {
        vault.root.appendingPathComponent(TrainingVault.hubFolderName, isDirectory: true).appendingPathComponent("id_ed25519")
    }

    /// One handoff. Returns nil when the hub filed it and its receipt was saved, else what went wrong.
    static func handOff(vault: TrainingVault, host: String) -> String? {
        guard isValidHost(host) else { return "The hub's name isn't valid." }
        let key = keyURL(vault)
        guard FileManager.default.fileExists(atPath: key.path) else { return "This Mac's hub key is missing: disconnect and connect again." }
        let store = vault.localStore()
        guard let device = store.device() else { return nil }  // never enrolled: nothing to hand off
        // Applies the last receipt's window and purge first, so nothing already expired here
        // (say, after days asleep) is sent.
        vault.sweep()
        // In the vault's `.handoff` folder, which the hourly sweep empties of anything older than
        // an hour, so a copy left by a crash can't outlive its window.
        let outbox = vault.root.appendingPathComponent(TrainingVault.handoffFolderName, isDirectory: true)
        let work = outbox.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let snapshot = work.appendingPathComponent("Training", isDirectory: true)
        let archive = work.appendingPathComponent("handoff.tar")
        guard (try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil,
              store.exportSnapshot(to: snapshot) else { return "Couldn't copy this Mac's dictations for the hub." }
        let tarred = MacProcess.run(tar, ["-c", "-f", archive.path, "--no-mac-metadata", "-C", snapshot.path, "."],
                                    environment: ["COPYFILE_DISABLE": "1"], timeout: 300)
        try? FileManager.default.removeItem(at: snapshot)
        guard tarred.status == 0 else { return "Couldn't package this Mac's dictations for the hub." }
        switch call(host: host, key: key, ["handoff"], input: .file(archive), timeout: handoffTimeout) {
        case .failure(let failure):
            return failure.message
        case .success(let reply):
            guard let object = reply["receipt"],
                  let data = try? JSONSerialization.data(withJSONObject: object),
                  let receipt = try? JSONDecoder().decode(TrainingCollectionReceipt.self, from: data),
                  receipt.deviceID.caseInsensitiveCompare(device.deviceID) == .orderedSame else {
                return "The hub's receipt was missing or for another device."
            }
            guard store.saveReceipt(receipt) else { return "Couldn't save the hub's receipt." }
            vault.sweep()  // deletes the audio the hub now has, and applies its window and purge
            if store.hubEndpoint() == nil {
                provisionHTTPEndpoint(vault: vault, store: store, host: host, key: key)
            }
            return nil
        }
    }

    /// Requests a per-Mac bearer token for the hub's tailnet HTTPS listener (`serve http-endpoint`)
    /// over this Mac's existing restricted SSH key and saves `Training/hub.json` (`0600`). Best-effort:
    /// a hub without `install-listener` simply leaves live `/v1/transcribe` off. Re-checks `hubHost`
    /// right before saving so a Disconnect during the SSH call cannot be undone.
    static func provisionHTTPEndpoint(vault: TrainingVault, store: TrainingStore, host: String, key: URL) {
        guard case .success(let reply) = call(host: host, key: key, ["http-endpoint"], timeout: 30),
              let object = reply["endpoint"],
              let data = try? JSONSerialization.data(withJSONObject: object),
              let endpoint = try? JSONDecoder().decode(TrainingHubEndpoint.self, from: data),
              vault.settings().hubHost == host else {
            return
        }
        _ = store.saveHubEndpoint(endpoint)
    }

    /// Creates the key if needed (`afterword-training:<device id>`), has the hub authorize it with
    /// the owner's own SSH access, then checks it. Returns the hub's name.
    static func connect(vault: TrainingVault, host: String, deviceID: String) -> Result<String, Failure> {
        let key = keyURL(vault)
        let comment = "afterword-training:\(deviceID)"
        let publicKey = key.appendingPathExtension("pub")
        let existing = (try? String(contentsOf: publicKey, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        if existing?.hasSuffix(" " + comment) != true || !FileManager.default.fileExists(atPath: key.path) {
            try? FileManager.default.removeItem(at: key)
            try? FileManager.default.removeItem(at: publicKey)
            let folder = key.deletingLastPathComponent()
            guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil else {
                return .failure(Failure(message: "Couldn't create this Mac's hub key folder."))
            }
            let made = MacProcess.run(sshKeygen, ["-q", "-t", "ed25519", "-N", "", "-C", comment, "-f", key.path], timeout: 30)
            guard made.status == 0 else { return .failure(Failure(message: "Couldn't create this Mac's hub key.")) }
        }
        guard let line = try? String(contentsOf: publicKey, encoding: .utf8) else {
            return .failure(Failure(message: "Couldn't read this Mac's hub key."))
        }
        // Your own access to the hub (keys or agent, no prompts) installs the restricted key there.
        let authorize = MacProcess.run(ssh, baseOptions + ["--", host, "/usr/bin/python3 -I \(remoteScript) authorize-mac"],
                                       input: .data(Data(line.utf8)), timeout: 60)
        if let failure = failure(of: authorize, host: host, during: "authorize this Mac") { return .failure(failure) }
        switch call(host: host, key: key, ["status"], timeout: 60) {
        case .failure(let failure):
            return .failure(failure)
        case .success(let reply):
            return .success(((reply["hub"] as? [String: Any])?["name"] as? String) ?? host)
        }
    }

    /// Any other request with this Mac's key (`status`, `promote <id>`, `delete-hub`).
    static func request(vault: TrainingVault, host: String, _ arguments: [String], timeout: TimeInterval = 60) -> Result<[String: Any], Failure> {
        guard isValidHost(host) else { return .failure(Failure(message: "The hub's name isn't valid.")) }
        return call(host: host, key: keyURL(vault), arguments, timeout: timeout)
    }

    /// The hub's live status: devices, reports, test cases. Decoded in memory, never saved.
    static func status(vault: TrainingVault, host: String) -> Result<MacTrainingHubStatus, Failure> {
        guard isValidHost(host) else { return .failure(Failure(message: "The hub's name isn't valid.")) }
        let result = MacProcess.run(ssh, keyOptions(keyURL(vault)) + ["--", host, "status"], timeout: 60)
        if let failure = failure(of: result, host: host, during: "read the hub's report") { return .failure(failure) }
        guard let line = lastJSONLine(result.stdout),
              let status = try? JSONDecoder().decode(MacTrainingHubStatus.self, from: line), status.ok else {
            return .failure(Failure(message: "The hub's reply couldn't be read."))
        }
        return .success(status)
    }

    // MARK: Internals

    private static let baseOptions = [
        "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=4",
        "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "RequestTTY=no",
    ]

    /// The restricted key, on a connection of its own: a shared `ControlMaster` connection left
    /// by your own login (Connect's authorize step) would run the request as an ordinary shell
    /// command, outside the hub's forced command.
    private static func keyOptions(_ key: URL) -> [String] {
        baseOptions + ["-i", key.path, "-o", "IdentitiesOnly=yes", "-o", "ControlMaster=no", "-o", "ControlPath=none"]
    }

    private static func call(host: String, key: URL, _ arguments: [String], input: MacProcess.Input = .none, timeout: TimeInterval) -> Result<[String: Any], Failure> {
        let result = MacProcess.run(ssh, keyOptions(key) + ["--", host] + arguments, input: input, timeout: timeout)
        if let failure = failure(of: result, host: host, during: "reach the hub") { return .failure(failure) }
        guard let line = lastJSONLine(result.stdout),
              let reply = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return .failure(Failure(message: "The hub's reply couldn't be read."))
        }
        guard reply["ok"] as? Bool == true else {
            return .failure(Failure(message: (reply["error"] as? String).map { "The hub refused it: \($0)" } ?? "The hub refused it."))
        }
        return .success(reply)
    }

    /// nil when ssh ran and the hub's command answered (its JSON says whether it worked).
    private static func failure(of result: MacProcess.Output, host: String, during action: String) -> Failure? {
        if result.timedOut { return Failure(message: "Timed out trying to \(action) on \(host).") }
        if result.status == 255 {
            let detail = String(decoding: result.stderr, as: UTF8.self)
                .split(whereSeparator: \.isNewline).last.map { String($0.prefix(200)) } ?? ""
            return Failure(message: "Couldn't \(action) on \(host)" + (detail.isEmpty ? "." : ": \(detail)"))
        }
        if lastJSONLine(result.stdout) == nil {
            return Failure(message: "Couldn't \(action) on \(host) (exit \(result.status)). Is the hub's training-pull.py installed and up to date?")
        }
        return nil
    }

    private static func lastJSONLine(_ data: Data) -> Data? {
        for line in data.split(separator: 0x0A).reversed() where line.first == UInt8(ascii: "{") {
            return Data(line)
        }
        return nil
    }
}

/// `training-pull.py serve status`: what the hub collected and concluded, read live.
struct MacTrainingHubStatus: Decodable, Sendable {
    struct Hub: Decodable, Sendable {
        var name: String?
        var retentionDays: Int?
        var fixtureCap: Int?
        var purgeBefore: Double?
        var fixtures: Int?
    }

    struct Device: Decodable, Sendable, Identifiable {
        var id: String { deviceID }
        var deviceID: String
        var name: String?
        var platform: String?
        var generation: Int?
        var isLocal: Bool?
        var lastCollectedAt: Double?
        var dictations: Int?
        var typing: Int?
        var audio: Int?
    }

    struct Report: Decodable, Sendable {
        var report: TrainingReport?
        var markdown: String

        enum CodingKeys: String, CodingKey { case report, markdown }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            report = try? container.decode(TrainingReport.self, forKey: .report)
            markdown = (try? container.decode(String.self, forKey: .markdown)) ?? ""
        }
    }

    struct Case: Decodable, Sendable, Identifiable {
        var id: String
        var deviceID: String?
        var capturedAt: Double
        var source: String?
        var outcome: String?
        var produced: String
        var expected: String
    }

    struct Fixture: Decodable, Sendable, Identifiable {
        var id: String
        var approvedAt: Double?
        var source: String?
        var producedText: String?
        var expectedText: String?
        var note: String?
    }

    var ok: Bool
    var hub: Hub?
    var devices: [Device]
    var daily: Report?
    var weekly: Report?
    var cases: [Case]
    var fixtures: [Fixture]

    enum CodingKeys: String, CodingKey { case ok, hub, devices, daily, weekly, cases, fixtures }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? container.decode(Bool.self, forKey: .ok)) ?? false
        hub = try? container.decode(Hub.self, forKey: .hub)
        devices = (try? container.decode([Device].self, forKey: .devices)) ?? []
        daily = try? container.decode(Report.self, forKey: .daily)
        weekly = try? container.decode(Report.self, forKey: .weekly)
        cases = (try? container.decode([Case].self, forKey: .cases)) ?? []
        fixtures = (try? container.decode([Fixture].self, forKey: .fixtures)) ?? []
    }
}

/// The hub's report, proposals and test cases, fetched when opened and kept only in memory.
struct MacTrainingHubReportView: View {
    let host: String
    @Environment(\.dismiss) private var dismiss
    @State private var status: MacTrainingHubStatus?
    @State private var error: String?
    @State private var loading = false
    @State private var showsWeekly = false
    @State private var approving: Set<String> = []
    @State private var approved: Set<String> = []
    @State private var approveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(status?.hub?.name.map { "Training on \($0)" } ?? "Training on the Hub").font(.headline)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button("Reload") { load() }.disabled(loading)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            if let status {
                content(status)
            } else if error == nil {
                Text("Reading the hub…").foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(minWidth: 620, idealWidth: 720, minHeight: 520, idealHeight: 640)
        .onAppear { load() }
    }

    @ViewBuilder private func content(_ status: MacTrainingHubStatus) -> some View {
        Form {
            Section("Devices") {
                ForEach(status.devices) { device in
                    LabeledContent(device.name ?? device.platform ?? "Device") {
                        Text(describe(device))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(device.isLocal != true && MacTrainingSettingsSection.isStale(device.lastCollectedAt.map { Date(timeIntervalSince1970: $0) }) ? Color.orange : .secondary)
                    }
                }
                if let hub = status.hub {
                    Text("The hub keeps everything \(hub.retentionDays ?? TrainingCapture.defaultRetentionDays) days from capture; \(hub.fixtures ?? 0) approved test cases (up to \(hub.fixtureCap ?? TrainingCapture.defaultFixtureCap)).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            let shown = showsWeekly ? status.weekly : status.daily
            Section {
                Picker("Report", selection: $showsWeekly) {
                    Text("Daily").tag(false)
                    Text("Weekly").tag(true)
                }
                .pickerStyle(.segmented)
                if let shown {
                    if let candidates = shown.report?.candidates, !candidates.isEmpty {
                        DisclosureGroup("Proposals (\(candidates.count), nothing applied)") {
                            ForEach(candidates) { MacTrainingCandidateRow(candidate: $0) }
                        }
                    }
                    ScrollView {
                        Text(shown.markdown)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 180, maxHeight: 280)
                } else {
                    Text("No \(showsWeekly ? "weekly" : "daily") report yet (the hub writes them nightly).")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Report")
            }
            if !status.cases.isEmpty {
                Section {
                    if let approveError {
                        Text(approveError).font(.caption).foregroundStyle(.red)
                    }
                    ForEach(status.cases) { item in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.expected).font(.callout).lineLimit(2)
                                if item.produced != item.expected {
                                    Text(item.produced).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Text("\(item.source ?? "?") · \(item.outcome ?? "?") · \(Date(timeIntervalSince1970: item.capturedAt).formatted(.relative(presentation: .named)))")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            if approved.contains(item.id) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            } else {
                                Button("Approve") { approve(item.id) }
                                    .controlSize(.small)
                                    .disabled(approving.contains(item.id))
                            }
                        }
                    }
                } header: {
                    Text("Test Cases to Approve")
                } footer: {
                    Text("Approving keeps the text only (what went in and what it should have been) on the hub, past the window, up to its cap. Never the audio.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func describe(_ device: MacTrainingHubStatus.Device) -> String {
        var parts = ["\(device.dictations ?? 0) dictations", "\(device.audio ?? 0) clips"]
        if device.isLocal == true {
            parts.append("the hub's own")
        } else if let at = device.lastCollectedAt {
            parts.append("collected " + Date(timeIntervalSince1970: at).formatted(.relative(presentation: .named)))
        } else {
            parts.append("never collected")
        }
        return parts.joined(separator: " · ")
    }

    private func load() {
        guard !loading else { return }
        loading = true
        error = nil
        let vault = MacTrainingCapture.shared.vault
        let host = host
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                MacTrainingHubClient.status(vault: vault, host: host)
            }.value
            loading = false
            switch result {
            case .success(let value): status = value
            case .failure(let failure): error = failure.message
            }
        }
    }

    private func approve(_ id: String) {
        guard TrainingCapture.isValidID(id) else { return }
        approving.insert(id)
        approveError = nil
        let vault = MacTrainingCapture.shared.vault
        let host = host
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                MacTrainingHubClient.request(vault: vault, host: host, ["promote", id]).map { _ in () }
            }.value
            approving.remove(id)
            switch result {
            case .success: approved.insert(id)
            case .failure(let failure): approveError = failure.message
            }
        }
    }
}

/// Runs a command with a time limit, collecting its output (both pipes drained while it runs).
enum MacProcess {
    enum Input: Sendable {
        case none
        case file(URL)
        case data(Data)
    }

    struct Output: Sendable {
        var status: Int32
        var stdout: Data
        var stderr: Data
        var timedOut: Bool
    }

    /// The process and its pipes, shared with the reader and watchdog threads (each touches only
    /// what it owns; the results are read under `lock` after both readers finish).
    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        let process = Process()
        let out = Pipe()
        let err = Pipe()
        let input = Pipe()
        var stdout = Data()
        var stderr = Data()
        var timedOut = false
    }

    static func run(_ path: String, _ arguments: [String], input: Input = .none, environment: [String: String] = [:], timeout: TimeInterval) -> Output {
        let box = Box()
        let process = box.process
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        process.standardOutput = box.out
        process.standardError = box.err
        var inputFile: FileHandle?
        switch input {
        case .none:
            process.standardInput = FileHandle.nullDevice
        case .file(let url):
            guard let handle = try? FileHandle(forReadingFrom: url) else { return Output(status: -1, stdout: Data(), stderr: Data(), timedOut: false) }
            inputFile = handle
            process.standardInput = handle
        case .data:
            process.standardInput = box.input
        }
        defer { try? inputFile?.close() }
        do {
            try process.run()
        } catch {
            return Output(status: -1, stdout: Data(), stderr: Data(), timedOut: false)
        }
        if case .data(let data) = input {
            DispatchQueue.global(qos: .utility).async {
                try? box.input.fileHandleForWriting.write(contentsOf: data)
                try? box.input.fileHandleForWriting.close()
            }
        }
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = box.out.fileHandleForReading.readDataToEndOfFile()
            box.lock.lock(); box.stdout = data; box.lock.unlock()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = box.err.fileHandleForReading.readDataToEndOfFile()
            box.lock.lock(); box.stderr = data; box.lock.unlock()
            group.leave()
        }
        let watchdog = DispatchWorkItem {
            guard box.process.isRunning else { return }
            box.lock.lock(); box.timedOut = true; box.lock.unlock()
            box.process.terminate()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
        process.waitUntilExit()
        watchdog.cancel()
        group.wait()
        box.lock.lock()
        defer { box.lock.unlock() }
        return Output(status: process.terminationStatus, stdout: box.stdout, stderr: box.stderr, timedOut: box.timedOut)
    }
}
#endif
