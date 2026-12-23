#if os(macOS)
import Foundation

/// Counts-only result of checking a committed plan against the library (docs/IMPORT.md checklist).
public struct ImportVerificationReport: Codable, Sendable, Equatable {
    public var sourceItems = 0
    public var recordings = 0
    public var mergedCopies = 0
    public var skipped: [String: Int] = [:]
    public var suppressed = 0
    public var trashedSinceImport = 0
    /// Imported (or merged), then permanently deleted: gone from the library, on purpose or not.
    public var deletedSinceImport = 0
    /// Items whose audio couldn't be decoded, so their transcript wasn't imported either.
    public var transcriptsWithoutAudio = 0
    /// `ImportPlan.sourceProblems`: sources the plan couldn't read, so nothing here speaks for them.
    public var sourcesNotRead: [String] = []
    public var audioVerified = 0
    public var transcriptsVerified = 0
    public var failures: [String: Int] = [:]
    /// Audio files in the Just Press Record archive that were never listed, so never imported; nil when the plan has
    /// no such archive or doesn't say.
    public var unlistedAudioFiles: Int?
    /// The plan reads a Just Press Record archive but was made before those files were counted.
    public var unlistedAudioNotCounted = false

    public var passed: Bool { failures.isEmpty }

    public init() {}

    public func renderText() -> String {
        var lines = [
            "Source items: \(sourceItems)",
            "  imported as recordings: \(recordings)",
            "  merged copies: \(mergedCopies)",
            "  suppressed (deleted earlier): \(suppressed)",
            "  skipped: \(skipped.values.reduce(0, +))" + (skipped.isEmpty ? "" : " (" + skipped.keys.sorted().map { "\($0) \(skipped[$0]!)" }.joined(separator: ", ") + ")"),
            "Recordings trashed since import: \(trashedSinceImport)",
            "Recordings permanently deleted since import: \(deletedSinceImport)",
            "Audio verified (SHA-256 on disk): \(audioVerified)",
            "Imported transcripts verified: \(transcriptsVerified)"
        ]
        if transcriptsWithoutAudio > 0 {
            lines.append("Not imported, with a transcript, because the audio couldn't be read: \(transcriptsWithoutAudio) (keep the source)")
        }
        if !sourcesNotRead.isEmpty {
            lines.append("Not read when planning: " + sourcesNotRead.joined(separator: "; ") + " (keep these sources)")
        }
        if let unlistedAudioFiles {
            lines.append("Just Press Record audio files not listed: \(unlistedAudioFiles)"
                + (unlistedAudioFiles > 0 ? " (named other than YYYY-MM-DD/HH-MM-SS.m4a, so never imported; keep the archive)" : ""))
        } else if unlistedAudioNotCounted {
            lines.append("Just Press Record audio files not listed: unknown, because this plan doesn't have the count. "
                + "Run `afterword-import plan` on the same archive again; its summary says how many there are.")
        }
        if failures.isEmpty {
            lines.append("PASSED: every source item \(sourcesNotRead.isEmpty ? "" : "that was read ")maps to exactly one recording or an explained skip.")
        } else {
            lines.append("FAILED: " + failures.keys.sorted().map { "\($0) \(failures[$0]!)" }.joined(separator: ", "))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Checks that a committed plan left the library in the promised state: each source item maps to exactly one
/// recording (or an explained skip or suppression), the recording's audio on disk hashes to the original, its
/// duration and date match the evidence, and the source's transcripts are attached.
public struct ImportVerifier {
    public let plan: ImportPlan
    public let repository: FileRecordingRepository
    public let ledger: ImportLedger
    /// Re-hash audio files on disk (slow for long archives, but the real proof).
    public var hashAudio = true

    public init(plan: ImportPlan, repository: FileRecordingRepository, ledger: ImportLedger) {
        self.plan = plan
        self.repository = repository
        self.ledger = ledger
    }

    public func verify() async throws -> ImportVerificationReport {
        var report = ImportVerificationReport()
        let index = ImportLedgerIndex(entries: try ledger.entries())
        let actions = ImportReviewResolution.apply(plan)
        var winners: [UUID: String] = [:]
        var audioChecked: [UUID: Bool] = [:]

        report.sourcesNotRead = plan.sourceProblems
        report.unlistedAudioFiles = plan.unlistedAudioFiles
        if let unlisted = plan.unlistedAudioFiles {
            // Audio nobody listed is not an explained skip, and the archive must not be deleted.
            if unlisted > 0 { report.failures["sourceAudioNotListed"] = unlisted }
        } else {
            report.unlistedAudioNotCounted = plan.sources.contains { $0.kind == .justPressRecord }
        }

        for candidate in plan.candidates where !candidate.isExistingRecording {
            report.sourceItems += 1
            guard let action = actions.first(where: { $0.members.contains(candidate.sourceKey) }) else {
                report.failures["notPlanned", default: 0] += 1
                continue
            }
            if action.kind == .skip {
                switch action.skipReason {
                case .missingAudio?:
                    // The source has audio this import never captured (e.g. a snapshot that didn't copy it): that is
                    // not an explained skip, and the source must not be retired.
                    report.failures["sourceAudioNotCopied", default: 0] += 1
                default:
                    report.skipped[action.skipReason?.rawValue ?? "unknown", default: 0] += 1
                    if action.skipReason == .unreadableAudio, !candidate.transcripts.isEmpty { report.transcriptsWithoutAudio += 1 }
                }
                continue
            }
            switch index.state(forSourceKey: candidate.sourceKey) {
            case .suppressed:
                report.suppressed += 1
            case .merged(let id):
                guard let stored = try await repository.loadRecording(id: id) else {
                    report.failures["mergedTargetMissing", default: 0] += 1
                    continue
                }
                if stored.manifest.isTombstoned {
                    report.deletedSinceImport += 1
                    continue
                }
                report.mergedCopies += 1
                checkAudio(stored, &audioChecked, &report)
                checkTranscripts(candidate, stored, &report)
            case .committed(let id):
                if let other = winners[id], other != candidate.sourceKey {
                    report.failures["recordingClaimedTwice", default: 0] += 1
                }
                winners[id] = candidate.sourceKey
                guard let stored = try await repository.loadRecording(id: id) else {
                    report.failures["recordingMissing", default: 0] += 1
                    continue
                }
                let manifest = stored.manifest
                if manifest.isTombstoned {
                    report.deletedSinceImport += 1
                    continue
                }
                report.recordings += 1
                if manifest.isTrashed { report.trashedSinceImport += 1 }
                if manifest.audioSHA256 != candidate.fileSHA256 || manifest.origin?.originalSHA256 != candidate.fileSHA256 {
                    report.failures["audioHashMismatch", default: 0] += 1
                }
                if let expected = candidate.durationMs, abs(manifest.durationMs - expected) > 1_000 {
                    report.failures["durationMismatch", default: 0] += 1
                }
                if let date = action.recordedAt?.date, abs(manifest.createdAt.timeIntervalSince(date)) > 1 {
                    report.failures["dateMismatch", default: 0] += 1
                }
                if let problem = Self.dateEvidenceProblem(candidate) {
                    report.failures[problem, default: 0] += 1
                }
                checkAudio(stored, &audioChecked, &report)
                checkTranscripts(candidate, stored, &report)
            case .reserved, .unknown:
                report.failures["unaccounted", default: 0] += 1
            }
        }
        return report
    }

    /// Every target recording — new or existing — must have its audio on this Mac, hashing to its manifest.
    private func checkAudio(_ stored: StoredRecording, _ checked: inout [UUID: Bool], _ report: inout ImportVerificationReport) {
        if checked[stored.id] != nil { return }
        guard let url = stored.audioURL else {
            checked[stored.id] = false
            report.failures["audioMissing", default: 0] += 1
            return
        }
        guard hashAudio else {
            checked[stored.id] = true
            return
        }
        let ok = (try? AudioDigest.sha256Hex(fileURL: url)) == stored.manifest.audioSHA256
        checked[stored.id] = ok
        if ok {
            report.audioVerified += 1
        } else {
            report.failures["audioOnDiskMismatch", default: 0] += 1
        }
    }

    /// Each planned transcript is attached under its engine ID (or a `-N` sibling) with the planned segment count,
    /// speaker labels, and named speakers.
    private func checkTranscripts(_ candidate: ImportCandidate, _ stored: StoredRecording, _ report: inout ImportVerificationReport) {
        let own = stored.transcriptsByEngine.values.filter { $0.provenance?.sourceKey == candidate.sourceKey }
        var used: Set<String> = []
        for ref in candidate.transcripts where ref.segmentCount > 0 {
            let matching = own.filter { ($0.engine == ref.engineID || $0.engine.hasPrefix(ref.engineID + "-")) && !used.contains($0.engine) }
            guard let transcript = matching.first(where: { $0.segments.count == ref.segmentCount }) ?? matching.first else {
                report.failures["transcriptMissing", default: 0] += 1
                continue
            }
            used.insert(transcript.engine)
            // Naming or renaming a speaker since the import is no loss.
            let lostNames = transcript.speakerNamesModifiedAt == nil && (transcript.speakerNames?.count ?? 0) < ref.namedSpeakerCount
            if transcript.segments.count != ref.segmentCount {
                report.failures["transcriptIncomplete", default: 0] += 1
            } else if transcript.orderedSpeakers.count != ref.speakerCount || lostNames {
                report.failures["transcriptSpeakersMismatch", default: 0] += 1
            } else {
                report.transcriptsVerified += 1
            }
        }
    }

    /// Cross-checks every piece of recording-time evidence, not just the chosen date. Returns a failure code when two
    /// sources disagree beyond what their known behavior explains.
    static func dateEvidenceProblem(_ candidate: ImportCandidate) -> String? {
        guard let chosen = candidate.dateCandidates.first else { return nil }
        let duration = Double(candidate.durationMs ?? 0) / 1_000
        for other in candidate.dateCandidates.dropFirst() {
            let delta = other.date.timeIntervalSince(chosen.date)
            switch other.source {
            case .jprFolder:
                // The folder is the device's wall clock: it must sit a whole UTC offset (inferred) from the start.
                if chosen.source == .mvhd && chosen.timeZoneIdentifier == nil { return "dateEvidenceDisagrees.jprOffset" }
                if abs(delta) > 14 * 3_600 + 60 { return "dateEvidenceDisagrees.jprFolder" }
            case .voiceMemos, .mvhd:
                // Start vs. start-or-end, up to a 6 h time-zone slip.
                if abs(delta) > 6 * 3_600 + duration + 60 { return "dateEvidenceDisagrees.voiceMemos" }
            case .macWhisperSession:
                // A transcription session can't start before the recording did (6 h of zone slack).
                if delta < -(6 * 3_600) { return "dateEvidenceDisagrees.macWhisperSession" }
            case .fileDate, .capture:
                break
            }
        }
        return nil
    }
}
#endif
