import Foundation

/// Counts-only summary of a plan, safe to print and to share: no titles, filenames, paths, transcript text, or
/// speaker names — only counts, durations, sizes, months, and booleans.
public struct ImportSummary: Codable, Sendable, Equatable {
    public var batchID: String
    public var itemsPerSource: [String: Int] = [:]
    public var actions: [String: Int] = [:]
    public var exactDuplicatesMerged = 0
    public var payloadDuplicatesMerged = 0
    public var fingerprintReviews = 0
    public var fingerprintReviewsBySourcePair: [String: Int] = [:]
    public var overlaps = 0
    public var pairedCaptures = 0
    public var skipped: [String: Int] = [:]
    public var newRecordingsPerMonth: [String: Int] = [:]
    public var newRecordingsByCaptureDevice: [String: Int] = [:]
    public var newRecordingsBySource: [String: Int] = [:]
    public var newRecordingsDateConfidence: [String: Int] = [:]
    public var transcriptsBySource: [String: Int] = [:]
    public var transcriptsWithSpeakers = 0
    public var newAudioBytes: Int64 = 0
    public var newAudioHours: Double = 0
    public var nearSilentItems = 0
    public var sourceProblems: [String] = []
    /// See `ImportPlan.unlistedAudioFiles`.
    public var unlistedAudioFiles: Int?

    public static func sourceLabel(_ candidate: ImportCandidate) -> String {
        if candidate.isExistingRecording { return "afterwordLibrary" }
        switch (candidate.sourceApp, candidate.via) {
        case (.voiceMemos, .macWhisper?): return "macWhisper.voiceMemos"
        case (.macWhisper, _): return "macWhisper.files"
        case (.justPressRecord, _): return "justPressRecord"
        case (.voiceMemos, _): return "voiceMemos"
        default: return candidate.sourceApp.token
        }
    }

    public static func make(_ plan: ImportPlan, calendar: Calendar = Calendar(identifier: .gregorian)) -> ImportSummary {
        var summary = ImportSummary(batchID: plan.batchID)
        summary.sourceProblems = plan.sourceProblems
        summary.unlistedAudioFiles = plan.unlistedAudioFiles
        for candidate in plan.candidates {
            summary.itemsPerSource[sourceLabel(candidate), default: 0] += 1
            if candidate.nearSilent == true { summary.nearSilentItems += 1 }
        }
        var utc = calendar
        utc.timeZone = TimeZone(identifier: "UTC")!
        for action in ImportReviewResolutionPreview.actions(plan) {
            summary.actions[action.kind.rawValue, default: 0] += 1
            for evidence in action.evidence {
                switch evidence.step {
                case .exactBytes: summary.exactDuplicatesMerged += 1
                case .audioPayload, .decodedAudio: summary.payloadDuplicatesMerged += 1
                default: break
                }
            }
            switch action.kind {
            case .skip:
                summary.skipped[action.skipReason?.rawValue ?? "unknown", default: 0] += 1
            case .createRecording:
                summary.newAudioBytes += action.newAudioBytes
                summary.newAudioHours += Double(action.durationMs ?? 0) / 3_600_000
                if let date = action.recordedAt?.date {
                    let c = utc.dateComponents([.year, .month], from: date)
                    summary.newRecordingsPerMonth[String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0), default: 0] += 1
                } else {
                    summary.newRecordingsPerMonth["unknown", default: 0] += 1
                }
                summary.newRecordingsByCaptureDevice[action.captureDevice.rawValue, default: 0] += 1
                summary.newRecordingsDateConfidence[action.recordedAt?.confidence.rawValue ?? "none", default: 0] += 1
                if let winner = action.members.first.flatMap(plan.candidate) {
                    summary.newRecordingsBySource[sourceLabel(winner), default: 0] += 1
                }
                fallthrough
            case .mergeIntoExisting:
                for member in action.members.compactMap(plan.candidate) where !member.isExistingRecording {
                    for transcript in member.transcripts {
                        summary.transcriptsBySource[sourceLabel(member), default: 0] += 1
                        if transcript.speakerCount > 0 { summary.transcriptsWithSpeakers += 1 }
                    }
                }
            default:
                break
            }
        }
        summary.newAudioHours = (summary.newAudioHours * 10).rounded() / 10
        summary.fingerprintReviews = plan.reviews.count
        for review in plan.reviews {
            let labels = [review.a, review.b].compactMap(plan.candidate).map(sourceLabel).sorted()
            summary.fingerprintReviewsBySourcePair[labels.joined(separator: "<->"), default: 0] += 1
        }
        summary.overlaps = plan.overlaps.count
        summary.pairedCaptures = plan.pairs.count
        return summary
    }

    /// Plain-text rendering (counts only).
    public func renderText() -> String {
        func block(_ title: String, _ dict: [String: Int]) -> [String] {
            guard !dict.isEmpty else { return ["\(title): none"] }
            return ["\(title):"] + dict.keys.sorted().map { "  \($0): \(dict[$0]!)" }
        }
        var lines = ["Import plan \(batchID)"]
        lines += block("Items per source", itemsPerSource)
        if let unlistedAudioFiles {
            lines.append("Just Press Record audio files not listed (not imported): \(unlistedAudioFiles)")
        }
        lines += block("Planned actions", actions)
        lines.append("Exact-byte duplicates merged: \(exactDuplicatesMerged)")
        lines.append("Same-audio (payload/decoded) duplicates merged: \(payloadDuplicatesMerged)")
        lines.append("Possible duplicates needing review: \(fingerprintReviews)")
        lines += block("  by source pair", fingerprintReviewsBySourcePair).dropFirst()
        lines.append("Trims/joins/partial overlaps (kept both): \(overlaps)")
        lines.append("Paired captures (kept both, linked): \(pairedCaptures)")
        lines.append("Near-silent items: \(nearSilentItems)")
        lines += block("Skipped", skipped)
        lines += block("New recordings by source", newRecordingsBySource)
        lines += block("New recordings by capture device", newRecordingsByCaptureDevice)
        lines += block("New recordings by date confidence", newRecordingsDateConfidence)
        lines += block("New recordings per month (recording date, UTC)", newRecordingsPerMonth)
        lines += block("Imported transcripts by source", transcriptsBySource)
        lines.append("Imported transcripts with speakers: \(transcriptsWithSpeakers)")
        lines.append(String(format: "New audio: %.1f h, %.2f GB (estimated new iCloud Audio-zone upload)", newAudioHours, Double(newAudioBytes) / 1e9))
        lines.append(sourceProblems.isEmpty ? "Source problems: none" : "Source problems: " + sourceProblems.joined(separator: "; "))
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Plan actions as they would commit, with review decisions applied (pending reviews stay separate).
enum ImportReviewResolutionPreview {
    static func actions(_ plan: ImportPlan) -> [ImportAction] {
        #if os(macOS)
        return ImportReviewResolution.apply(plan)
        #else
        return plan.actions
        #endif
    }
}
