#if os(macOS)
import AfterwordCore
import AppKit
import SwiftUI

// MARK: - The pill

/// Shows `MacCallRecorder.Prompt` under the menu bar, over any app, without taking the keyboard from the call.
@MainActor
final class MacCallPromptPanel {
    private static let size = NSSize(width: 480, height: 100)
    private static let fade: TimeInterval = 0.18

    private let calls: MacCallRecorder
    private let panel: NSPanel
    private let content: FirstClickHostingView<MacCallPromptView?>
    private var isShown = false

    init(calls: MacCallRecorder) {
        let frame = NSRect(origin: .zero, size: Self.size)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.isExcludedFromWindowsMenu = true
        panel.alphaValue = 0
        let content = FirstClickHostingView<MacCallPromptView?>(rootView: nil)
        content.sizingOptions = []
        content.frame = frame
        panel.contentView = content
        (self.calls, self.panel, self.content) = (calls, panel, content)
    }

    func show(_ prompt: MacCallRecorder.Prompt) {
        content.rootView = MacCallPromptView(prompt: prompt, calls: calls)
        isShown = true
        // On the screen being worked on.
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: visible.maxX - Self.size.width, y: visible.maxY - Self.size.height))
        }
        panel.orderFrontRegardless()
        fade(to: 1)
    }

    func hide() {
        guard isShown else { return }
        isShown = false
        fade(to: 0) { [weak self] in
            // Unless it was shown again meanwhile.
            guard let self, !isShown else { return }
            panel.orderOut(nil)
        }
    }

    private func fade(to alpha: CGFloat, then done: (@MainActor @Sendable () -> Void)? = nil) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.fade
            panel.animator().alphaValue = alpha
        }, completionHandler: {
            MainActor.assumeIsolated { done?() }
        })
    }
}

/// Its buttons work at the first click, although Afterword isn't the active app.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct MacCallPromptView: View {
    let prompt: MacCallRecorder.Prompt
    let calls: MacCallRecorder

    var body: some View {
        HStack(spacing: 10) {
            switch prompt {
            case .offer(let source):
                Image(systemName: "phone.badge.waveform")
                    .font(.title3)
                    .foregroundStyle(.tint)
                Text("Record this \(source.name) call?")
                    .font(.callout.weight(.medium))
                Spacer(minLength: 4)
                Button("Always") { Task { await calls.recordAlways(source) } }
                    .help("Record this call, and every \(source.app == .browser ? "call in a browser" : "\(source.name) call") from now on by itself")
                Button("Record") { Task { await calls.record(source) } }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
            case .started(let source):
                MacRecordingDot()
                Text("Recording \(source.name) call")
                    .font(.callout.weight(.medium))
                Spacer(minLength: 4)
                Button("Discard") { Task { await calls.discard() } }
                    .help("Stop, and move the recording to Trash")
            }
            Button("Dismiss", systemImage: "xmark", action: calls.dismissPrompt)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
        }
        .lineLimit(1)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - In the menu bar and the library window

/// Records the call going on, or without one whatever this Mac hears and plays.
struct MacRecordCallButton: View {
    let store: AfterwordStore
    let calls: MacCallRecorder

    var body: some View {
        let call = calls.available
        Button {
            Task { await calls.record(call) }
        } label: {
            Label(call.map { "Record \($0.name) Call" } ?? "Record a Call", systemImage: "phone.badge.waveform")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .tint(call == nil ? nil : Color.red)
        .disabled(store.capture.isTransitioning)
        .help("Records you and everyone else on the call, on a channel each")
    }
}

/// Each side of the call being recorded: one that stays flat isn't being heard.
struct MacCallLevels: View {
    let capture: AudioCaptureService

    @State private var levels = MacCallCapture.Levels()

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 5) {
            side(Transcript.meSpeakerLabel, levels.me)
            side(Transcript.othersSpeakerLabel, levels.others)
        }
        .task {
            while !Task.isCancelled {
                levels = capture.currentCallLevels() ?? MacCallCapture.Levels()
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    private func side(_ name: String, _ level: Float) -> some View {
        GridRow {
            Text(name).caption()
            MacLevelMeter(level: level).frame(height: 5)
        }
    }
}

// MARK: - Settings

struct MacCallSettings: View {
    let calls: MacCallRecorder

    var body: some View {
        Form {
            Section {
                ForEach(CallApp.allCases) { app in
                    Picker(app.displayName, selection: Binding(get: { calls.mode(for: app) }, set: { calls.setMode($0, for: app) })) {
                        ForEach(CallRecordingMode.allCases) { Text($0.displayName).tag($0) }
                    }
                }
            } header: {
                Text("When a call starts")
            } footer: {
                Text("Ask offers to record once the app has used the microphone for a few seconds. Auto starts by itself. Either way recording stops when the call is over. A call in any other app can be recorded with Record a Call in the menu bar.")
                    .caption()
            }

            Section {
                LabeledContent("System audio") {
                    Button("Open Privacy Settings…") { MacDictationPermissions.openSystemAudioSettings() }
                }
            } footer: {
                Text("Your microphone and everyone else are recorded on a channel each, so the transcript says who spoke. macOS asks for System Audio Recording the first time. Without it only you are heard.")
                    .caption()
            }
        }
        .formStyle(.grouped)
    }
}
#endif
