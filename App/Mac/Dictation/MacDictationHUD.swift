#if os(macOS)
import AfterwordCore
import AppKit
import Combine
import SwiftUI

/// The floating push-to-talk pill: a non-activating, click-through panel near the bottom of the
/// active screen, shown while listening/transcribing and briefly after a result. It observes
/// `MacDictationController` itself; the controller only creates it.
@MainActor
final class MacDictationHUD {
    /// How long a result stays up before fading out.
    private static let insertedLinger: Duration = .milliseconds(950)
    private static let editedLinger: Duration = .milliseconds(2_200)
    private static let problemLinger: Duration = .seconds(3)
    private static let fadeInDuration: TimeInterval = 0.12
    private static let fadeOutDuration: TimeInterval = 0.22
    /// Gap between the pill and the top of the Dock (or the bottom of the screen).
    private static let bottomMargin: CGFloat = 18

    private weak var controller: MacDictationController?
    private var panel: MacDictationHUDPanel?
    private var cancellables = Set<AnyCancellable>()
    private var hideTask: Task<Void, Never>?
    private var lastPhase: MacDictationController.Phase = .off
    /// Whether the panel is (or is fading) in. A fade-out that a new show overtakes must not order
    /// the panel out, so each transition bumps the generation.
    private var isShowing = false
    private var generation = 0

    init(controller: MacDictationController) {
        self.controller = controller
        controller.$phase
            .removeDuplicates()
            .combineLatest(controller.$preferences.map(\.showsHUD).removeDuplicates())
            .sink { [weak self] phase, showsHUD in
                MainActor.assumeIsolated {
                    self?.update(phase: phase, showsHUD: showsHUD)
                }
            }
            .store(in: &cancellables)
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.hideTask != nil else { return }
                    // Dismiss a lingering result pill when switching Spaces so it doesn't follow.
                    self.hide(duration: 0)
                }
            }
            .store(in: &cancellables)
        // Built and put on screen once, invisibly, so the first press doesn't spend about 30 ms on
        // it inside the key event.
        if controller.preferences.showsHUD, let panel = panelIfAvailable() {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            panel.orderOut(nil)
        }
    }

    /// Removes the panel and stops observing.
    func invalidate() {
        cancellables.removeAll()
        hideTask?.cancel()
        hideTask = nil
        isShowing = false
        generation &+= 1
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
    }

    // MARK: State

    private func update(phase: MacDictationController.Phase, showsHUD: Bool) {
        let previous = lastPhase
        lastPhase = phase
        guard showsHUD else {
            hide(duration: 0)
            return
        }
        switch phase {
        case .listening:
            cancelPendingHide()
            // Always re-home to the active monitor when a new dictation starts, even if a prior
            // result pill is still lingering/fading on another display.
            show(reposition: true)
        case .transcribing:
            cancelPendingHide()
            show(reposition: false)
        case .inserted:
            show()
            scheduleHide(after: controller?.cleanupNotice == nil ? Self.insertedLinger : Self.problemLinger)
        case .edited:
            show()
            scheduleHide(after: controller?.cleanupNotice == nil ? Self.editedLinger : Self.problemLinger)
        case .notInserted, .failed:
            show()
            scheduleHide(after: Self.problemLinger)
        case .idle:
            switch previous {
            case .listening, .transcribing:
                // Cancelled (Escape, a chord, too short): nothing to report.
                hide(duration: 0)
            default:
                // A result that's still lingering finishes on its own timer.
                if hideTask == nil { hide(duration: Self.fadeOutDuration) }
            }
        case .off, .unavailable:
            hide(duration: 0)
        }
    }

    private func scheduleHide(after delay: Duration) {
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.hideTask = nil
            self.hide(duration: Self.fadeOutDuration)
        }
    }

    private func cancelPendingHide() {
        hideTask?.cancel()
        hideTask = nil
    }

    // MARK: Panel

    private func show(reposition: Bool = false) {
        guard let panel = panelIfAvailable() else { return }
        if isShowing {
            if reposition {
                position(panel)
                panel.orderFrontRegardless()
            }
            return
        }
        isShowing = true
        generation &+= 1
        // Reposition when hidden or starting a fresh dictation, so cross-monitor transitions never
        // leave the pill stranded on the previous display.
        if !panel.isVisible || reposition {
            position(panel)
        }
        if !panel.isVisible {
            panel.alphaValue = 0
        }
        // Never `makeKey`: the panel must not take focus from the app being dictated into.
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeInDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    private func hide(duration: TimeInterval) {
        cancelPendingHide()
        guard isShowing, let panel else { return }
        isShowing = false
        generation &+= 1
        let expected = generation
        guard duration > 0 else {
            panel.alphaValue = 0
            panel.orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == expected, !self.isShowing else { return }
                self.panel?.orderOut(nil)
            }
        })
    }

    private func panelIfAvailable() -> MacDictationHUDPanel? {
        if let panel { return panel }
        guard let controller else { return nil }
        let size = MacDictationHUDPanel.contentSize
        let panel = MacDictationHUDPanel(contentRect: NSRect(origin: .zero, size: size))
        let hosting = NSHostingView(rootView: MacDictationHUDPanelContent(controller: controller))
        // The panel's size is fixed; never let SwiftUI resize it as the pill's content changes.
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        self.panel = panel
        return panel
    }

    /// Bottom-center of the screen with the mouse (the one the user is working on), above the Dock.
    private func position(_ panel: NSPanel) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }
        let size = panel.frame.size
        let origin = NSPoint(
            x: (visible.midX - size.width / 2).rounded(),
            y: (visible.minY + Self.bottomMargin - MacDictationHUDPanel.shadowInset).rounded()
        )
        panel.setFrameOrigin(origin)
    }
}

/// Borderless, transparent, click-through, and never key or main.
private final class MacDictationHUDPanel: NSPanel {
    /// Room around the pill for its shadow.
    static let shadowInset: CGFloat = 22
    static let contentSize = NSSize(
        width: MacDictationHUDView.pillWidth + shadowInset * 2,
        height: 150
    )

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .statusBar
        // The receiver can launch hidden or run while the library is hidden. Only
        // this non-activating listening panel should appear on a microphone press.
        canHide = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        becomesKeyOnlyIfNeeded = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        isExcludedFromWindowsMenu = true
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The pill anchored to the bottom of the fixed-size panel, so it grows upward.
private struct MacDictationHUDPanelContent: View {
    let controller: MacDictationController

    var body: some View {
        MacDictationHUDView(controller: controller)
            .padding(MacDictationHUDPanel.shadowInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}

// MARK: - Pill

/// The pill's content (hosted by the panel; also rendered by the DEBUG snapshot exporter).
struct MacDictationHUDView: View {
    typealias Phase = MacDictationController.Phase

    static let pillWidth: CGFloat = 440

    @ObservedObject var controller: MacDictationController

    /// Recent mic levels, oldest first.
    @State private var levelHistory = Array(repeating: CGFloat(0), count: MacDictationHUDLevelBars.barCount)
    /// The last phase worth showing, kept while the panel fades out after the controller goes idle.
    @State private var lingeringPhase: Phase?

    private var phase: Phase {
        Self.isDisplayable(controller.phase) ? controller.phase : (lingeringPhase ?? controller.phase)
    }

    private var isListening: Bool { phase == .listening }

    private var trimmedPartial: String? {
        guard isListening,
              let partial = controller.partialText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !partial.isEmpty else { return nil }
        return partial
    }

    private var activePillWidth: CGFloat {
        trimmedPartial == nil ? 380 : Self.pillWidth
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 12) {
                badge
                VStack(alignment: .leading, spacing: 2) {
                    titleRow
                    detailRow
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                trailing
            }
            if let partial = trimmedPartial {
                Text(partial)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(1)
                    .truncationMode(.head)
                    .padding(.leading, MacDictationHUDBadge.diameter + 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
                    .accessibilityLabel("Live preview")
                    .accessibilityValue(partial)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 15)
        .padding(.vertical, 9)
        .frame(width: activePillWidth)
        .background(pillBackground)
        .shadow(color: .black.opacity(0.28), radius: 14, y: 5)
        .environment(\.colorScheme, .dark)
        .animation(.snappy(duration: 0.2), value: phase)
        .animation(.snappy(duration: 0.2), value: controller.isMuted)
        .animation(.easeOut(duration: 0.15), value: trimmedPartial == nil)
        .onChange(of: controller.level) { _, newValue in
            guard isListening, !controller.isMuted else { return }
            var history = levelHistory
            history.removeFirst()
            history.append(CGFloat(min(max(newValue, 0), 1)))
            levelHistory = history
        }
        .onChange(of: controller.phase) { oldValue, newValue in
            if newValue == .listening, oldValue != .listening {
                levelHistory = Array(repeating: 0, count: MacDictationHUDLevelBars.barCount)
            }
            if Self.isDisplayable(newValue) { lingeringPhase = newValue }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Dictation")
    }

    // MARK: Pieces

    private var pillShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 23, style: .continuous)
    }

    private var pillBackground: some View {
        ZStack {
            pillShape.fill(.ultraThinMaterial)
            pillShape.fill(Color(white: 0.08).opacity(0.72))
            pillShape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
        }
    }

    @ViewBuilder
    private var badge: some View {
        switch phase {
        case .listening:
            if controller.isMuted {
                MacDictationHUDBadge(symbol: "mic.slash.fill", tint: .orange)
            } else {
                MacDictationHUDBadge(symbol: "mic.fill", tint: Self.recordingRed, pulses: true)
            }
        case .transcribing:
            MacDictationHUDBadge(symbol: nil, tint: .white)
        case .inserted:
            MacDictationHUDBadge(symbol: "checkmark", tint: .green)
        case .edited:
            MacDictationHUDBadge(symbol: "wand.and.stars", tint: .purple)
        case .notInserted:
            MacDictationHUDBadge(symbol: "doc.on.clipboard", tint: .orange)
        case .failed:
            MacDictationHUDBadge(symbol: "exclamationmark.triangle.fill", tint: .yellow)
        case .idle, .off, .unavailable:
            MacDictationHUDBadge(symbol: "mic", tint: .secondary)
        }
    }

    @ViewBuilder
    private var titleRow: some View {
        HStack(spacing: 7) {
            switch phase {
            case .listening:
                if controller.isMuted {
                    title("Muted")
                    secondary("Release Space to resume")
                } else {
                    title("Listening")
                    if controller.isEditModeActive {
                        Label("Edit", systemImage: "wand.and.stars")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.purple)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.purple.opacity(0.18)))
                    }
                    if let hint = controller.djiListeningHint {
                        secondary(hint)
                    } else if controller.isLatched {
                        MacDictationHUDKeyHint(prefix: "Tap", key: hotkeySymbol, suffix: "to stop")
                    }
                }
            case .transcribing:
                title(controller.isEditModeActive ? "Rewriting…" : "Transcribing…")
                if controller.isCloudCleanupActive {
                    Label("Cloud", systemImage: "icloud.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.blue.opacity(0.18)))
                }
                if controller.isEditModeActive {
                    Label("Edit", systemImage: "wand.and.stars")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.purple)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.purple.opacity(0.18)))
                }
            case .inserted:
                title("Inserted")
                if let app = controller.targetAppName, !app.isEmpty {
                    secondary("into \(app)")
                }
            case .edited:
                title("Edited — ⌘Z to undo")
            case .notInserted(let reason):
                title("Not inserted")
                if !reason.isEmpty { secondary(reason) }
            case .failed:
                title("Dictation failed")
            case .idle, .off:
                title("Dictation ready")
            case .unavailable(let reason):
                title("Dictation unavailable")
                if !reason.isEmpty { secondary(reason) }
            }
        }
        .lineLimit(1)
    }

    @ViewBuilder
    private var detailRow: some View {
        switch phase {
        case .notInserted:
            HStack(spacing: 5) {
                if controller.preferences.pasteLastShortcutEnabled {
                    MacDictationHUDKeyHint(prefix: "Press", key: controller.pasteLastShortcutDisplay, suffix: "to paste it")
                } else {
                    caption("Use Paste Last Dictation in the menu bar")
                }
            }
        case .failed(let message):
            caption(message.isEmpty ? "Something went wrong" : message, lines: 2)
        case .inserted where controller.cleanupNotice != nil, .edited where controller.cleanupNotice != nil:
            caption(controller.cleanupNotice ?? "", lines: 2)
        case .inserted(let outcome):
            caption(contextLine(prefix: outcome == .accessibility ? "Typed" : "Pasted", includesApp: false))
        case .edited(let outcome):
            caption(contextLine(prefix: outcome == .accessibility ? "Replaced" : "Pasted", includesApp: true))
        default:
            caption(contextLine(prefix: nil, includesApp: true))
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if isListening {
            HStack(spacing: 10) {
                MacDictationHUDLevelBars(
                    values: displayedLevels,
                    isActive: !controller.isMuted
                )
                if let since = controller.listeningSince {
                    TimelineView(.periodic(from: since, by: 1)) { context in
                        Text(Self.elapsed(from: since, to: context.date))
                            .font(.system(size: 13, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 34, alignment: .trailing)
                    }
                }
            }
            .transition(.opacity)
        }
    }

    private func title(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.primary)
            .layoutPriority(1)
    }

    private func secondary(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .truncationMode(.tail)
    }

    private func caption(_ text: String, lines: Int = 1) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .lineLimit(lines)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Values

    /// Include the style only when it differs from the default.
    private func contextLine(prefix: String?, includesApp: Bool) -> String {
        var parts: [String] = []
        if let prefix { parts.append(prefix) }
        if includesApp, let app = controller.targetAppName, !app.isEmpty { parts.append(app) }
        if controller.activeStyle != controller.preferences.style || controller.activeStyle != .clean {
            parts.append(controller.activeStyle.displayName)
        }
        parts.append(Self.compactEngineName(controller.engineDisplayName))
        return parts.joined(separator: " · ")
    }

    private var displayedLevels: [CGFloat] {
        if controller.isMuted {
            return Array(repeating: 0, count: MacDictationHUDLevelBars.barCount)
        }
        // Nothing recorded yet (the first frames, or a static render): a resting shape at the current level.
        if levelHistory.allSatisfy({ $0 == 0 }) {
            let level = CGFloat(min(max(controller.level, 0), 1))
            return MacDictationHUDLevelBars.restingProfile.map { $0 * level }
        }
        return levelHistory
    }

    /// The hotkey's modifier symbol for "Tap ⌥ to stop".
    private var hotkeySymbol: String {
        switch controller.preferences.hotkey {
        case .rightOption: "right ⌥"
        case .rightCommand: "right ⌘"
        case .rightControl: "right ⌃"
        }
    }

    private static let recordingRed = Color(red: 1, green: 0.27, blue: 0.23)

    private static func isDisplayable(_ phase: Phase) -> Bool {
        switch phase {
        case .listening, .transcribing, .inserted, .edited, .notInserted, .failed: true
        case .idle, .off, .unavailable: false
        }
    }

    /// "Fluid Speech Pro (Multilingual)" → "Fluid Speech Pro".
    private static func compactEngineName(_ name: String) -> String {
        guard name.hasSuffix(")"), let open = name.range(of: " (", options: .backwards) else { return name }
        return String(name[..<open.lowerBound])
    }

    private static func elapsed(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// The round state badge at the pill's leading edge.
private struct MacDictationHUDBadge: View {
    static let diameter: CGFloat = 30

    /// nil shows a spinner.
    let symbol: String?
    let tint: Color
    var pulses = false

    var body: some View {
        ZStack {
            Circle()
                .fill(tint.opacity(0.2))
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                    .symbolEffect(.pulse, options: .repeating, isActive: pulses)
                    .contentTransition(.symbolEffect(.replace))
            } else {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
            }
        }
        .frame(width: Self.diameter, height: Self.diameter)
        .accessibilityHidden(true)
    }
}

/// "Press [⌃⌥⌘V] to paste it" with the key drawn as a keycap.
private struct MacDictationHUDKeyHint: View {
    let prefix: String
    let key: String
    let suffix: String

    var body: some View {
        HStack(spacing: 4) {
            Text(prefix)
            Text(key)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary.opacity(0.9))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.white.opacity(0.1))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                )
            Text(suffix)
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .fixedSize()
    }
}

/// A short scrolling level history drawn as centered bars.
private struct MacDictationHUDLevelBars: View {
    static let barCount = 18
    /// A natural-looking speech shape for when there's no history yet.
    static let restingProfile: [CGFloat] = [
        0.30, 0.52, 0.78, 0.58, 0.92, 0.70, 0.44, 0.74, 1.0,
        0.66, 0.48, 0.84, 0.60, 0.38, 0.68, 0.52, 0.34, 0.24,
    ]

    let values: [CGFloat]
    let isActive: Bool

    private let barWidth: CGFloat = 2.5
    private let spacing: CGFloat = 2
    private let maxHeight: CGFloat = 22
    private let minHeight: CGFloat = 3

    var body: some View {
        HStack(alignment: .center, spacing: spacing) {
            ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                Capsule()
                    .fill(Color.white.opacity(isActive ? 0.92 : 0.28))
                    .frame(width: barWidth, height: height(for: value, at: index))
            }
        }
        .frame(height: maxHeight)
        .animation(.easeOut(duration: 0.09), value: values)
        .accessibilityHidden(true)
    }

    /// Edge bars taper slightly so the strip reads as one shape.
    private func height(for value: CGFloat, at index: Int) -> CGFloat {
        let position = (CGFloat(index) + 0.5) / CGFloat(max(values.count, 1))
        let taper = 0.6 + 0.4 * sin(.pi * position)
        // A gentle curve so ordinary speech fills the strip instead of hugging the baseline.
        let shaped = pow(min(max(value, 0), 1), 0.75)
        return minHeight + (maxHeight - minHeight) * shaped * taper
    }
}
#endif
