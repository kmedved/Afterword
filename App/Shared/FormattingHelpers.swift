import AfterwordCore
import Foundation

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

    static func engineDisplayName(for engineID: String) -> String {
        switch engineID {
        case "apple-speech": return "Apple Speech"
        case CommandLineTranscriptionEngine.macWhisperEngineID: return "MacWhisper"
        default: return engineID
        }
    }

    static func deliveryLabel(for state: WatchOutboxItem.DeliveryState) -> String {
        switch state {
        case .savedOnWatch: return "Saved on Watch"
        case .transferQueued: return "Syncing to iPhone…"
        case .delivered: return "Delivered · Awaiting Receipt"
        case .confirmedByPhone: return "Confirmed by iPhone"
        case .reclaimed: return "Synced to iPhone"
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
