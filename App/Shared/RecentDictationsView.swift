#if AFTERWORD_OWNER_BUILD
import AfterwordCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct RecentDictationsView: View {
    let defaults: UserDefaults?
    @Environment(\.scenePhase) private var scenePhase
    @State private var entries: [RecentDictationDiagnostic] = []
    @State private var expanded = false

    var body: some View {
        DisclosureGroup("Recent Dictations", isExpanded: $expanded) {
            if entries.isEmpty {
                Text("No dictations recorded yet.")
                    .foregroundStyle(.secondary)
            } else {
                Button("Copy diagnostics summary", systemImage: "document.on.document", action: copySummary)
                ForEach(entries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent(entry.appName ?? fallbackApp) {
                            Text(entry.timestamp, format: .dateTime.month().day().hour().minute().second())
                                .foregroundStyle(.secondary)
                        }
                        Text("\(entry.winner.rawValue) · \(entry.audioSeconds.formatted(.number.precision(.fractionLength(1)))) s audio")
                        Text(timing(entry))
                        Text(cleanup(entry))
                        if let failure = entry.cleanup.cloudFailure { Text(failure.diagnostic) }
                        Text(context(entry.context))
                    }
                    .font(.caption.monospacedDigit())
                    .padding(.vertical, 3)
                }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: expanded) { _, shown in
            if shown { reload() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in reload() }
    }

    private var fallbackApp: String {
        #if os(macOS)
        "Unknown app"
        #else
        "iPhone keyboard"
        #endif
    }

    private func reload() {
        entries = RecentDictationDiagnostics.entries(in: defaults)
    }

    private func timing(_ entry: RecentDictationDiagnostic) -> String {
        var fields = ["ASR \(entry.asrMs) ms"]
        if let stop = entry.stopToInsertMs { fields.append("Stop to insert \(stop) ms") }
        if let tail = entry.stopTailBytes { fields.append("Stop tail \(tail) B") }
        return fields.joined(separator: " · ")
    }

    private func cleanup(_ entry: RecentDictationDiagnostic) -> String {
        let route = [entry.cleanup.provider, entry.cleanup.model].compactMap(\.self).joined(separator: "/")
        return ["Cleanup", route, entry.cleanup.status.rawValue, "\(entry.cleanup.milliseconds) ms"]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private func context(_ flags: RecentDictationDiagnostic.Context) -> String {
        let enabled = [
            (flags.surrounding, "surrounding"), (flags.recent, "recent"),
            (flags.symbols, "symbols"), (flags.hubT3, "hubT3")
        ].compactMap { $0.0 ? $0.1 : nil }
        return "Context · " + (enabled.isEmpty ? "none" : enabled.joined(separator: ", "))
    }

    private func copySummary() {
        let text = entries.map { entry in
            """
            \(entry.timestamp.ISO8601Format()) · \(entry.appName ?? fallbackApp) · \(entry.winner.rawValue) · \(entry.audioSeconds) s audio
            \(timing(entry))
            \([cleanup(entry), entry.cleanup.cloudFailure?.diagnostic].compactMap(\.self).joined(separator: "\n"))
            \(context(entry.context))
            """
        }.joined(separator: "\n\n")
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}
#endif
