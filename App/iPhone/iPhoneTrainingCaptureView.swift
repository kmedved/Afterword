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
    @State private var confirmsDelete = false
    @State private var notice: String?
    @State private var endpoint: TrainingHubEndpoint?
    @State private var upload = TrainingHubUploadStatus()
    @State private var sendNotice: String?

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
                        update {
                            $0.enrolled = on
                            if on {
                                $0.paused = false
                                $0.consentedAt = $0.consentedAt ?? Date().timeIntervalSince1970
                            }
                        }
                    }
                ))
                .disabled(store == nil)
                if enrolled {
                    Toggle("Pause", isOn: Binding(get: { device?.paused ?? false }, set: { paused in update { $0.paused = paused } }))
                    Toggle("Include Everything I Type", isOn: Binding(
                        get: { device?.includeTyping ?? true },
                        set: { include in update { $0.includeTyping = include } }
                    ))
                }
                Picker("Keep For", selection: Binding(get: { days }, set: { value in update { $0.retentionDays = value } })) {
                    ForEach(TrainingCapture.retentionDayOptions, id: \.self) { Text("\($0) days").tag($0) }
                }
                .disabled(device == nil)
            } footer: {
                Text("On by default in this personal build: it keeps your own keyboard dictations (audio and text), whether you kept, edited or undid them, and everything you type with these keys on this iPhone (every tap, every word and correction, and the text in the field), for your Mac Studio to collect over your network and tune Afterword. That includes passwords, codes and keys typed in any field the keys type in. The Mac sends the clips it flags as troubled to OpenAI to be listened to, unless you uninstall its listening agent; nothing else goes anywhere. Everything is deleted \(days) days after it's captured, here and on the Mac. Dictations are never kept from password, code, email, phone, address, card, or search fields. Tap the tray while dictating to leave one out; turning this off or pausing it stays that way.")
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
                    LabeledContent("Hub", value: endpoint.map { $0.hubName ?? "Paired" } ?? "Not paired yet")
                    if let sent = upload.lastSuccessAt {
                        LabeledContent("Last Sent", value: Date(timeIntervalSince1970: sent).formatted(.relative(presentation: .named)))
                    }
                    if let error = upload.lastError {
                        Text(error).font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("Send to Hub Now") {
                        sendNotice = "Sending…"
                        PhoneTrainingCapture.send(full: true, force: true) { outcome in
                            sendNotice = switch outcome {
                            case .started: "Sending. It finishes in the background, even if you leave."
                            case .notPaired: "Not paired yet: this iPhone pairs at its next pull at home."
                            case .busy, .nothingToSend: nil
                            case .failed(let message): message
                            }
                            reload()
                        }
                    }
                    .disabled(endpoint == nil)
                } header: {
                    Text("Away From Home")
                } footer: {
                    Text(sendNotice ?? "Over Tailscale, kept dictations go to your hub Mac a minute after you dictate, and typing goes at most hourly. Uploads use Wi-Fi or cellular, including in Low Data Mode. At home the hub's hourly pull still collects everything. This iPhone deletes each clip after the hub confirms receipt.")
                }
                Section {
                    Button("Forget Last Dictation") {
                        let forgot = store?.forgetLastDictation()
                        notice = forgot != nil ? "Forgot your last dictation."
                            : summary.dictations == 0 ? "No kept dictation to forget."
                            : "Couldn't forget it, so nothing was removed. Try again."
                        if forgot != nil { PhoneTrainingCapture.send(force: true) }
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
        .onAppear {
            reload()
            PhoneTrainingCapture.onFinish = { reload() }
        }
        .onDisappear { PhoneTrainingCapture.onFinish = nil }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in reload() }
        .confirmationDialog("Delete All Training Data?", isPresented: $confirmsDelete, titleVisibility: .visible) {
            Button("Delete Everything", role: .destructive) {
                let deleted = store?.deleteEverything() == true
                notice = deleted
                    ? "Deleted. Your hub deletes its copy as soon as it hears from this iPhone."
                    : "Couldn't delete, so nothing was removed. Try again."
                if deleted { PhoneTrainingCapture.send(force: true) }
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
        PhoneTrainingCapture.publishInboxStatus()
        reload()
    }

    private func reload() {
        device = store?.device()
        summary = device == nil ? TrainingStore.Summary() : (store?.summary() ?? TrainingStore.Summary())
        endpoint = store?.hubEndpoint()
        upload = store?.uploadStatus() ?? TrainingHubUploadStatus()
    }
}
#endif
