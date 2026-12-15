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
    public var audioVerified = 0
    public var transcriptsVerified = 0
    public var failures: [String: Int] = [:]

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
            "Audio verified (SHA-256 on disk): \(audioVerified)",
            "Imported transcripts verified: \(transcriptsVerified)"
        ]
        if failures.isEmpty {
            lines.append("PASSED: every source item maps to exactly one recording or an explained skip.")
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

        for candidate in plan.candidates where !candidate.isExistingRecording {
            report.sourceItems += 1
            guard let action = actions.first(where: { $0.members.contains(candidate.sourceKey) }) else {
                report.failures["notPlanned", default: 0] += 1
                continue
            }
            if action.kind == .skip {
                report.skipped[action.skipReason?.rawValue ?? "unknown", default: 0] += 1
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
                report.mergedCopies += 1
                if stored.manifest.isTombstoned { continue }
                try await checkTranscripts(candidate, stored, &report)
            case .committed(let id):
                if let other = winners[id], other != candidate.sourceKey {
                    report.failures["recordingClaimedTwice", default: 0] += 1
                }
                winners[id] = candidate.sourceKey
                guard let stored = try await repository.loadRecording(id: id) else {
                    report.failures["recordingMissing", default: 0] += 1
                    continue
                }
                report.recordings += 1
                let manifest = stored.manifest
                if manifest.isTombstoned { continue }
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
                if let audioURL = stored.audioURL {
                    if hashAudio {
                        if (try? AudioDigest.sha256Hex(fileURL: audioURL)) == candidate.fileSHA256 {
                            report.audioVerified += 1
                        } else {
                            report.failures["audioOnDiskMismatch", default: 0] += 1
                        }
                    }
                } else {
                    report.failures["audioMissing", default: 0] += 1
                }
                try await checkTranscripts(candidate, stored, &report)
            case .reserved, .unknown:
                report.failures["unaccounted", default: 0] += 1
            }
        }
        return report
    }

    private func checkTranscripts(_ candidate: ImportCandidate, _ stored: StoredRecording, _ report: inout ImportVerificationReport) async throws {
        for ref in candidate.transcripts {
            let attached = stored.transcriptsByEngine.values.contains {
                $0.provenance?.sourceKey == candidate.sourceKey && $0.segments.count > 0
            }
            if attached {
                report.transcriptsVerified += 1
            } else if ref.segmentCount > 0 {
                report.failures["transcriptMissing", default: 0] += 1
            }
        }
    }
}
#endif
