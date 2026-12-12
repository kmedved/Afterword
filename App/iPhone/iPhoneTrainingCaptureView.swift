#if os(iOS) && AFTERWORD_OWNER_BUILD
import AfterwordCore
import AfterwordKeyboardKit
import SwiftUI
import UIKit

/// Settings › Keyboard › Training Capture (personal builds only, `docs/TRAINING_CAPTURE.md`):
/// keep the owner's keyboard dictations and typing corrections for the Mac Studio to collect.
struct iPhoneTrainingCaptureView: View {
    private let store: TrainingStore? = KeyboardKitStorage.containerURL.map {
        TrainingStore(root: $0.appendingPathComponent(TrainingCaptureBuild.appGroupRelativePath, isDirectory: true))
    }

    @State private var device: TrainingDeviceInfo?
    @State private var summary = TrainingStore.Summary()
    @State private var showsConsent = false
    @State private var confirmsDelete = false
    @State private var notice: String?

    private var enrolled: Bool { device?.enrolled ?? false }
    private var days: Int { device?.retentionDays ?? TrainingCapture.defaultRetentionDays }

    var body: some View {
        Form {
            if store == nil {
                Section {
                    Text("This build can't reach the keyboard's shared App Group folder, where kept dictations live.")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Toggle("Keep Dictations for Training", isOn: Binding(
                    get: { enrolled },
                    set: { on in
                        if on, device?.consentedAt == nil { showsConsent = true } else { update { $0.enrolled = on; if on { $0.paused = false } } }
                    }
                ))
                .disabled(store == nil)
                if enrolled {
                    Toggle("Pause", isOn: Binding(get: { device?.paused ?? false }, set: { paused in update { $0.paused = paused } }))
                    Toggle("Include Typing Corrections", isOn: Binding(
                        get: { device?.includeTyping ?? true },
                        set: { include in update { $0.includeTyping = include } }
                    ))
                }
                Picker("Keep For", selection: Binding(get: { days }, set: { value in update { $0.retentionDays = value } })) {
                    ForEach(TrainingCapture.retentionDayOptions, id: \.self) { Text("\($0) days").tag($0) }
                }
                .disabled(device == nil)
            } footer: {
                Text("This personal build keeps your own keyboard dictations (audio and text), whether you kept, edited or undid them, and a sample of typing corrections on this iPhone, for your Mac Studio to collect and tune Afterword. Everything is deleted \(days) days after it's captured, here and on the Mac. Never in password, code, email, phone, address, card, or search fields. Tap the tray while dictating to leave one out.")
            }

            if device != nil {
                Section("Kept on This iPhone") {
                    LabeledContent("Dictations", value: "\(summary.dictations) · \(summary.audioFiles) with audio")
                    LabeledContent("Typing Records", value: "\(summary.typing)")
                    LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: summary.totalBytes, countStyle: .file))
                    if let oldest = summary.oldestCapture {
                        LabeledContent("Oldest", value: oldest.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let next = summary.nextExpiry {
                        LabeledContent("Next Deletion", value: next.formatted(date: .abbreviated, time: .shortened))
                    }
                    LabeledContent("Collected by Mac", value: summary.lastCollectedAt?.formatted(.relative(presentation: .named)) ?? "Not yet")
                }
                Section {
                    Button("Forget Last Dictation") {
                        let forgot = store?.forgetLastDictation()
                        notice = forgot != nil ? "Forgot your last dictation."
                            : summary.dictations == 0 ? "No kept dictation to forget."
                            : "Couldn't forget it, so nothing was removed. Try again."
                        reload()
                    }
                    .disabled(summary.dictations == 0)
                    Button("Delete Everything", role: .destructive) { confirmsDelete = true }
                } footer: {
                    if let notice { Text(notice) }
                }
            }
        }
        .navigationTitle("Training Capture")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in reload() }
        .alert("Keep Your Dictations for Training?", isPresented: $showsConsent) {
            Button("Keep My Dictations") {
                update {
                    $0.enrolled = true
                    $0.paused = false
                    $0.consentedAt = Date().timeIntervalSince1970
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This personal build will keep the audio and text of what you dictate with the Afterword keyboard, and some typing corrections, for \(days) days. Your Mac Studio collects them over your network to tune Afterword; nothing goes anywhere else. You can pause, change how long, forget a dictation, or delete everything at any time.")
        }
        .confirmationDialog("Delete All Training Data?", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("Delete Everything", role: .destructive) {
                notice = store?.deleteEverything() == true
                    ? "Deleted. Your Mac deletes its copy at its next pull."
                    : "Couldn't delete, so nothing was removed. Try again."
                reload()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes every kept dictation and typing record on this iPhone. Your Mac Studio deletes its copy at its next pull.")
        }
    }

    private func update(_ change: (inout TrainingDeviceInfo) -> Void) {
        let initial = TrainingDeviceInfo(platform: "ios", name: UIDevice.current.name)
        store?.updateDevice(creating: initial, change)
        reload()
    }

    private func reload() {
        device = store?.device()
        summary = device == nil ? TrainingStore.Summary() : (store?.summary() ?? TrainingStore.Summary())
    }
}
#endif
