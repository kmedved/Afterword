import AfterwordCore
import Foundation
import SwiftUI

enum AfterwordFormatters {
    static func displayTitle(for manifest: RecordingManifest) -> String {
        if let title = manifest.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return defaultTitle(for: manifest.createdAt, device: manifest.sourceDevice)
    }

    static func defaultTitle(for date: Date, device: SourceDevice) -> String {
        let timeString = date.formatted(date: .abbreviated, time: .shortened)
        return "\(device.displayName) · \(timeString)"
    }

    static func duration(milliseconds: Int) -> String {
        TranscriptSegment.formatTimestamp(milliseconds: milliseconds)
    }

    static func duration(seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        return TranscriptSegment.formatTimestamp(milliseconds: Int(clamped * 1_000))
    }

    static func byteSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    static func sfSymbol(for device: SourceDevice) -> String {
        switch device {
        case .appleWatch: return "applewatch"
        case .iPhone: return "iphone"
        case .mac: return "desktopcomputer"
        }
    }

    static let appleSpeechEngineID = "apple-speech"

    static func engineDisplayName(for engineID: String) -> String {
        switch engineID {
        case appleSpeechEngineID: return "Apple Speech"
        case WhisperModelCatalog.engineID: return "Whisper"
        case ParakeetModelCatalog.engineID: return "Parakeet"
        case "macwhisper-cli": return "MacWhisper (Legacy)"
        default: return engineID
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
        let suffix = ext.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let title = basename.isEmpty ? "Transcript" : basename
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
        let elapsedDays = Int(now.timeIntervalSince(trashedAt) / 86_400)
        return max(0, retentionDays - elapsedDays)
    }
}
