import AfterwordCore
import Foundation
import SwiftUI

enum AfterwordFormatters {
    static func displayTitle(for manifest: RecordingManifest) -> String {
        if let title = manifest.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return defaultTitle(for: manifest)
    }

    /// "iPhone · Dec 12, 2026 at 3:40 PM", or for a call "Zoom call · …"
    static func defaultTitle(for manifest: RecordingManifest) -> String {
        "\(manifest.callLabel ?? deviceLabel(for: manifest) ?? "Imported") · \(manifest.createdAt.formatted(date: .abbreviated, time: .shortened))"
    }

    /// What it was recorded on, or nil for an import that doesn't say. Not `sourceDevice`, which says Mac for those.
    static func deviceLabel(for manifest: RecordingManifest) -> String? {
        manifest.captureDevice == .unknown ? nil : manifest.captureDevice.displayName
    }

    /// Where a recording came from: the device, or for an import also the app.
    static func origin(of manifest: RecordingManifest) -> (text: String, symbol: String) {
        guard manifest.origin == nil else {
            return (LibraryOriginDescription.line(for: manifest), LibrarySource.of(manifest).symbol)
        }
        let device = manifest.captureDevice.displayName
        return (manifest.callLabel.map { "\($0) · \(device)" } ?? device, sfSymbol(for: manifest))
    }

    static func duration(milliseconds: Int) -> String {
        TranscriptSegment.formatTimestamp(milliseconds: milliseconds)
    }

    static func duration(seconds: TimeInterval) -> String {
        // `Int(.infinity)` / `Int(.nan)` would trap (e.g. a player reporting an unknown duration).
        guard seconds.isFinite else { return TranscriptSegment.formatTimestamp(milliseconds: 0) }
        let clamped = min(max(0, seconds), 360_000_000)
        return TranscriptSegment.formatTimestamp(milliseconds: Int(clamped * 1_000))
    }

    static func byteSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    /// A call, or the device it was recorded on.
    static func sfSymbol(for manifest: RecordingManifest) -> String {
        manifest.isCall ? "phone" : sfSymbol(for: manifest.captureDevice)
    }

    private static func sfSymbol(for device: CaptureDevice) -> String {
        switch device {
        case .appleWatch: return "applewatch"
        case .iPhone: return "iphone"
        case .mac: return "desktopcomputer"
        case .unknown: return "square.and.arrow.down"
        }
    }

    static let appleSpeechEngineID = "apple-speech"

    static func engineDisplayName(for engineID: String) -> String {
        switch engineID {
        case appleSpeechEngineID: return "Apple Speech"
        case WhisperModelCatalog.engineID: return "Whisper"
        case ParakeetModelCatalog.engineID: return "Parakeet"
        case CohereModelCatalog.engineID: return "Cohere"
        case "macwhisper-cli": return "MacWhisper (Legacy)"
        default:
            // Imported transcripts: "MacWhisper · Parakeet v3 (imported)".
            if let imported = ImportedTranscriptEngine.displayName(engineID: engineID, provenance: nil) {
                return imported
            }
            return engineID
        }
    }

    static func speakerColor(forOrdinal ordinal: Int) -> Color {
        let palette: [Color] = [.blue, .purple, .teal, .orange, .pink, .indigo]
        return palette[Int(ordinal.magnitude % UInt(palette.count))]
    }

    static func sanitizedExportFilename(from title: String, ext: String) -> String {
        let illegal = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:*?\"<>|"))
        let padding = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))
        let basename = title.components(separatedBy: illegal).joined().trimmingCharacters(in: padding)
        let suffix = String(ext.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(16))
        var title = basename.isEmpty ? "Transcript" : basename
        // APFS limits a file name to 255 UTF-8 bytes; trim whole characters so the name stays valid.
        let maxBaseBytes = 255 - (suffix.isEmpty ? 0 : suffix.utf8.count + 1)
        while title.utf8.count > maxBaseBytes {
            title.removeLast()
        }
        title = title.trimmingCharacters(in: padding)
        if title.isEmpty { title = "Transcript" }
        return suffix.isEmpty ? title : "\(title).\(suffix)"
    }

    static func deliveryLabel(for state: WatchOutboxItem.DeliveryState) -> String {
        switch state {
        case .savedOnWatch: return "Saved on Watch"
        case .transferQueued: return "Sending to iPhone…"
        case .delivered: return "Confirming…"
        case .confirmedByPhone, .reclaimed: return "Sent to iPhone"
        }
    }

    static func deliverySymbol(for state: WatchOutboxItem.DeliveryState) -> String {
        switch state {
        case .savedOnWatch: return "clock"
        case .transferQueued: return "arrow.up.circle"
        case .delivered: return "arrow.up.circle.fill"
        case .confirmedByPhone, .reclaimed: return "checkmark.circle.fill"
        }
    }

    static func daysRemainingInTrash(trashedAt: Date, retentionDays: Int = 30, now: Date = Date()) -> Int {
        // A future `trashedAt` (clock skew between devices) must not show more than the retention period.
        let elapsed = max(0, now.timeIntervalSince(trashedAt))
        let elapsedDays = Int(elapsed / 86_400)
        return min(retentionDays, max(0, retentionDays - elapsedDays))
    }
}

/// The time recorded so far. Asks for it once a second while it is on screen, and not at all otherwise.
struct RecordingClock<Content: View>: View {
    let capture: AudioCaptureService
    @ViewBuilder let content: (String) -> Content

    var body: some View {
        let start = capture.startedAt ?? .now
        TimelineView(.periodic(from: start, by: 1)) { tick in
            // Ticks fall on whole seconds, give or take the clock's own rounding.
            content(AfterwordFormatters.duration(seconds: tick.date.timeIntervalSince(start).rounded()))
        }
    }
}

/// The microphone's level, asked for about twelve times a second while someone can see it.
struct RecordingLevel<Content: View>: View {
    let capture: AudioCaptureService
    @ViewBuilder let content: (Float) -> Content

    @State private var level: Float = 0
    #if !os(macOS)
    @Environment(\.scenePhase) private var scenePhase
    #endif

    private var isMeasuring: Bool {
        #if os(macOS)
        capture.isRecording
        #else
        // Not for the rest of the hour once the iPhone is locked or the wrist is down.
        capture.isRecording && scenePhase == .active
        #endif
    }

    var body: some View {
        // A `TimelineView` this fast costs several times as much, and on a Mac runs on behind other windows.
        content(level)
            .task(id: isMeasuring) {
                while isMeasuring, !Task.isCancelled {
                    level = capture.currentLevel()
                    try? await Task.sleep(for: .milliseconds(80))
                }
                level = 0
            }
    }
}
