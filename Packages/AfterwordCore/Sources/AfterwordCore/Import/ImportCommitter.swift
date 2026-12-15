#if os(macOS)
import AVFoundation
import Foundation

public enum ImportCommitError: Error, Equatable, LocalizedError {
    case pendingReviews(Int)
    case planVersion(Int)
    /// Test hook: the committer stopped as if the process died here.
    case interrupted(String)

    public var errorDescription: String? {
        switch self {
        case .pendingReviews(let count):
            return "\(count) possible duplicate(s) need a decision (merge or keep both) before commit"
        case .planVersion(let version):
            return "plan version \(version) is not supported"
        case .interrupted(let point):
            return "interrupted at \(point)"
        }
    }
}

public struct ImportCommitReport: Codable, Sendable, Equatable {
    public var created = 0
    public var resumed = 0
    public var mergedIntoExisting = 0
    public var donorsMerged = 0
    public var alreadyImported = 0
    public var suppressed = 0
    public var skipped = 0
    public var transcriptsAdded = 0
    public var audioRepaired = 0
    public var failures: [String: Int] = [:]

    public var succeeded: Bool { failures.isEmpty }

    public init() {}

    public func renderText() -> String {
        var lines = [
            "Created: \(created) (resumed \(resumed))",
            "Merged into existing recordings: \(mergedIntoExisting) (copies merged \(donorsMerged), audio restored \(audioRepaired))",
            "Already imported: \(alreadyImported) · suppressed: \(suppressed) · skipped: \(skipped)",
            "Transcripts added: \(transcriptsAdded)"
        ]
        lines.append(failures.isEmpty
            ? "OK: commit finished without failures."
            : "FAILED: " + failures.keys.sorted().map { "\($0) \(failures[$0]!)" }.joined(separator: ", ")
                + " — re-run commit after fixing; finished items are not repeated.")
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Executes a plan against a library root: reserve identity → stage a copy → verify bytes (SHA-256 against the
/// analyzed, fully decoded original) and decodability → commit the recording (never replacing anything already at
/// that ID) → attach transcripts → append ledger entries. Every step is idempotent, so an interrupted batch resumes
/// by running commit again.
///
/// Commit never triggers uploads or transcription: committed imports carry `origin.importBatchID`, which keeps them
/// out of the automatic queue and holds their CloudKit upload until the batch is approved
/// (`ImportUploadApprovals`).
public struct ImportCommitter {
    public enum PendingReviewPolicy: Sendable {
        case refuse
        case keepBoth
    }

    /// Test hook: where to simulate a crash, counted over create actions (1-based).
    public enum CrashPoint: Sendable, Equatable {
        case afterReserve(Int)
        case afterSave(Int)
        case afterLedger(Int)
    }

    public let plan: ImportPlan
    public let repository: FileRecordingRepository
    public let ledger: ImportLedger
    public let readers: [any ImportSourceReader]
    public let stagingDirectory: URL
    public var pendingReviews: PendingReviewPolicy = .refuse
    public var now: Date = Date()
    public var crashPoint: CrashPoint?

    public init(
        plan: ImportPlan,
        repository: FileRecordingRepository,
        ledger: ImportLedger,
        readers: [any ImportSourceReader],
        stagingDirectory: URL
    ) {
        self.plan = plan
        self.repository = repository
        self.ledger = ledger
        self.readers = readers
        self.stagingDirectory = stagingDirectory
    }

    public func commit() async throws -> ImportCommitReport {
        guard plan.version == ImportPlan.currentVersion else { throw ImportCommitError.planVersion(plan.version) }
        let pending = plan.reviews.filter { $0.decision == .pending }.count
        if pending > 0 && pendingReviews == .refuse { throw ImportCommitError.pendingReviews(pending) }

        let actions = try ImportReviewResolution.resolve(plan)
        var report = ImportCommitReport()
        var index = ImportLedgerIndex(entries: try ledger.entries())
        var createOrdinal = 0

        for planned in actions {
            // The plan may be stale (another commit, a trash, a purge since it was made): re-check every member
            // against the ledger and the library now, whatever ID the plan proposed.
            let action = try await recheck(planned, index: index, report: &report)
            switch action.kind {
            case .skip:
                report.skipped += 1
            case .alreadyImported:
                // Only items the ledger already finalized (all attachments done) are "already imported".
                report.alreadyImported += 1
            case .suppressed:
                report.suppressed += 1
                var entries: [ImportLedgerEntry] = []
                for key in action.members {
                    if case .suppressed = index.state(forSourceKey: key) { continue }
                    if let candidate = plan.candidate(key) { entries.append(entry(.suppressed, candidate, action.recordingID)) }
                }
                try ledger.append(entries)
            case .createRecording:
                createOrdinal += 1
                do {
                    try await create(action, ordinal: createOrdinal, index: index, report: &report)
                } catch let error as ImportCommitError {
                    throw error
                } catch {
                    report.failures[Self.failureCode(error), default: 0] += 1
                }
            case .mergeIntoExisting:
                do {
                    try await mergeIntoExisting(action, report: &report)
                } catch {
                    report.failures[Self.failureCode(error), default: 0] += 1
                }
            }
            index = ImportLedgerIndex(entries: try ledger.entries())
        }
        return report
    }

    /// Commit-time ledger check (the plan's proposal is not trusted): a member that is suppressed, or finalized into
    /// a recording that is no longer live, or whose audio hashes belong to a deleted import, suppresses the whole
    /// action — every member shares the same audio. A winner already finalized into another live recording makes the
    /// action "already imported".
    private func recheck(_ action: ImportAction, index: ImportLedgerIndex, report: inout ImportCommitReport) async throws -> ImportAction {
        guard action.kind == .createRecording || action.kind == .mergeIntoExisting else { return action }
        func becoming(_ kind: ImportAction.Kind, _ id: UUID?) -> ImportAction {
            ImportAction(kind: kind, recordingID: id, members: action.members, evidence: action.evidence, skipReason: nil,
                         recordedAt: action.recordedAt, captureDevice: action.captureDevice, durationMs: action.durationMs,
                         newAudioBytes: 0)
        }
        func isLive(_ id: UUID) async throws -> Bool {
            try await repository.manifestState(id: id)?.isLive == true
        }
        for key in action.members {
            guard let candidate = plan.candidate(key), !candidate.isExistingRecording else { continue }
            switch index.state(forSourceKey: key) {
            case .suppressed(let id):
                return becoming(.suppressed, id)
            case .committed(let id), .merged(let id):
                guard try await isLive(id) else { return becoming(.suppressed, id) }
                if id != action.recordingID && key == action.members.first { return becoming(.alreadyImported, id) }
            case .reserved(let id):
                if id != action.recordingID, try await repository.manifestState(id: id) != nil {
                    report.failures["staleReservation", default: 0] += 1
                    return becoming(.skip, nil)
                }
            case .unknown:
                break
            }
            let silent = candidate.nearSilent != false
            let hashes = [candidate.fileSHA256, silent ? nil : candidate.payloadSHA256, silent ? nil : candidate.pcmSHA256]
            for id in index.recordings(forHashes: hashes).sorted(by: { $0.uuidString < $1.uuidString }) where !(try await isLive(id)) {
                return becoming(.suppressed, id)
            }
        }
        return action
    }

    /// Resumed creates: the manifest was saved with every donor's source and title; make sure nothing is missing.
    private func completeOriginDonations(id: UUID, winner: ImportCandidate, donors: [ImportCandidate]) async throws {
        guard !donors.isEmpty, let manifest = try await repository.manifestState(id: id) else { return }
        let titles = donors.compactMap { donor in
            donor.title.flatMap { $0 == manifest.title ? nil : AttributedTitle(source: donor.via ?? donor.sourceApp, title: $0) }
        }
        let apps = donors.flatMap { [$0.sourceApp, $0.via].compactMap { $0 } }.filter { $0 != winner.sourceApp && $0 != winner.via }
        _ = try await repository.addOriginDonations(id: id, alsoIn: apps, alternateTitles: titles)
    }

    static func failureCode(_ error: Error) -> String {
        switch error {
        case let error as RecordingRepositoryError: return "repository.\(String(describing: error).prefix(40))"
        case let error as ImportLedgerError: return "ledger.\(error)"
        case is AudioAnalyzerError: return "audio"
        default: return "other"
        }
    }

    private func entry(_ event: ImportLedgerEntry.Event, _ candidate: ImportCandidate, _ id: UUID?) -> ImportLedgerEntry {
        let silent = candidate.nearSilent != false
        return ImportLedgerEntry(
            event: event, at: now, batchID: plan.batchID, sourceKey: candidate.sourceKey, recordingID: id,
            originalSHA256: candidate.fileSHA256,
            payloadSHA256: silent ? nil : candidate.payloadSHA256,
            pcmSHA256: silent ? nil : candidate.pcmSHA256
        )
    }

    private func reader(for candidate: ImportCandidate) -> (any ImportSourceReader)? {
        readers.first { $0.descriptor == candidate.descriptor }
    }

    private func create(_ action: ImportAction, ordinal: Int, index: ImportLedgerIndex, report: inout ImportCommitReport) async throws {
        guard let id = action.recordingID, let winner = action.members.first.flatMap(plan.candidate),
              let sourcePath = winner.stagedAudioPath, let sha = winner.fileSHA256 else {
            report.failures["plan.incomplete", default: 0] += 1
            return
        }
        let donors = action.members.dropFirst().compactMap(plan.candidate)

        // Already at this ID: a resumed batch (same audio, live) or something the user since trashed/deleted.
        if let existing = try await repository.manifestState(id: id) {
            if existing.isLive && existing.audioSHA256 == sha {
                // Resume: complete every planned attachment before finalizing the ledger.
                report.resumed += 1
                report.transcriptsAdded += try await attachTranscripts(from: [winner] + donors, to: id)
                try await completeOriginDonations(id: id, winner: winner, donors: Array(donors))
                try ledger.append(ledgerEntries(winner: winner, donors: Array(donors), id: id, index: index))
            } else if existing.isLive {
                // A live recording with other audio at this ID: never overwrite it, never suppress the source.
                report.failures["identityConflict", default: 0] += 1
            } else {
                report.suppressed += 1
                try ledger.append(([winner] + donors).map { entry(.suppressed, $0, id) })
            }
            return
        }

        if case .unknown = index.state(forSourceKey: winner.sourceKey) {
            try ledger.append([entry(.reserved, winner, id)])
        }
        if crashPoint == .afterReserve(ordinal) { throw ImportCommitError.interrupted("afterReserve") }

        // Stage a private copy and verify it is byte-identical to the analyzed (fully decoded) original.
        let ext = Self.archiveExtension(for: winner)
        let commitDir = stagingDirectory.appendingPathComponent("commit", isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: commitDir, withIntermediateDirectories: true)
        let staged = commitDir.appendingPathComponent("audio.\(ext)")
        try? FileManager.default.removeItem(at: staged)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: sourcePath), to: staged)
        defer { try? FileManager.default.removeItem(at: commitDir) }
        let stagedSHA = try AudioDigest.sha256Hex(fileURL: staged)
        guard stagedSHA == sha else {
            report.failures["staging.hashMismatch", default: 0] += 1
            return
        }
        guard let audioFile = try? AVAudioFile(forReading: staged), audioFile.length > 0 else {
            report.failures["staging.undecodable", default: 0] += 1
            return
        }

        let manifest = makeManifest(action: action, id: id, winner: winner, donors: Array(donors), filename: "audio.\(ext)", sha: sha)
        _ = try await repository.saveNewImportedRecording(manifest: manifest, audioSourceURL: staged)
        if crashPoint == .afterSave(ordinal) { throw ImportCommitError.interrupted("afterSave") }

        report.created += 1
        report.donorsMerged += donors.count
        report.transcriptsAdded += try await attachTranscripts(from: [winner] + donors, to: id)
        try ledger.append(ledgerEntries(winner: winner, donors: Array(donors), id: id, index: index))
        if crashPoint == .afterLedger(ordinal) { throw ImportCommitError.interrupted("afterLedger") }
    }

    private func ledgerEntries(winner: ImportCandidate, donors: [ImportCandidate], id: UUID, index: ImportLedgerIndex) -> [ImportLedgerEntry] {
        var entries: [ImportLedgerEntry] = []
        if !Self.isFinal(index.state(forSourceKey: winner.sourceKey)) { entries.append(entry(.committed, winner, id)) }
        for donor in donors where !Self.isFinal(index.state(forSourceKey: donor.sourceKey)) {
            entries.append(entry(.merged, donor, id))
        }
        return entries
    }

    static func isFinal(_ state: ImportLedgerIndex.SourceState) -> Bool {
        switch state {
        case .committed, .merged, .suppressed: return true
        case .reserved, .unknown: return false
        }
    }

    private func mergeIntoExisting(_ action: ImportAction, report: inout ImportCommitReport) async throws {
        guard let id = action.recordingID else { return }
        let donors = action.members.compactMap(plan.candidate).filter { !$0.isExistingRecording }
        guard let state = try await repository.manifestState(id: id), state.isLive else {
            report.suppressed += 1
            try ledger.append(donors.map { entry(.suppressed, $0, id) })
            return
        }
        if let repairKey = action.repairAudioFrom {
            // The existing recording's own file is missing or damaged on this Mac: restore it from the
            // byte-identical copy first (the repository verifies the SHA-256 against the manifest).
            guard let source = plan.candidate(repairKey)?.stagedAudioPath else {
                report.failures["repair.sourceMissing", default: 0] += 1
                return
            }
            _ = try await repository.verifyOrRepairLocalAudio(id: id, candidateSourceURL: URL(fileURLWithPath: source))
            report.audioRepaired += 1
        }
        report.mergedIntoExisting += 1
        report.donorsMerged += donors.count
        report.transcriptsAdded += try await attachTranscripts(from: donors, to: id)
        let titles = donors.compactMap { donor in
            donor.title.flatMap { title -> AttributedTitle? in
                title == state.title ? nil : AttributedTitle(source: donor.via ?? donor.sourceApp, title: title)
            }
        }
        _ = try await repository.addOriginDonations(id: id, alsoIn: donors.map { $0.via ?? $0.sourceApp }, alternateTitles: titles)
        let index = ImportLedgerIndex(entries: try ledger.entries())
        try ledger.append(donors.filter { !Self.isFinal(index.state(forSourceKey: $0.sourceKey)) }.map { entry(.merged, $0, id) })
    }

    /// Saves each member's transcripts under unique `imported.*` engine IDs (a second transcript from the same
    /// engine gets `-2`, `-3`, …), tagging provenance with this batch. Existing transcripts are never replaced.
    private func attachTranscripts(from members: [ImportCandidate], to id: UUID) async throws -> Int {
        guard let stored = try await repository.loadRecording(id: id), stored.manifest.isLive else { return 0 }
        var taken = Set(stored.transcriptsByEngine.keys)
        // (source item, imported engine) pairs already attached by any run: resuming never adds them twice.
        var attached = Set(stored.transcriptsByEngine.values.compactMap { transcript -> String? in
            guard let key = transcript.provenance?.sourceKey else { return nil }
            return "\(key)|\(transcript.provenance?.originalModel ?? "")|\(transcript.segments.count)"
        })
        var added = 0
        for member in members {
            guard let reader = reader(for: member) else { continue }
            for transcript in try reader.transcripts(for: member, recordingID: id) where !transcript.segments.isEmpty {
                let tag = "\(member.sourceKey)|\(transcript.provenance?.originalModel ?? "")|\(transcript.segments.count)"
                if attached.contains(tag) { continue }
                var engine = transcript.engine
                var suffix = 2
                while taken.contains(engine) {
                    engine = "\(transcript.engine)-\(suffix)"
                    suffix += 1
                }
                let tagged = Transcript(
                    recordingId: id,
                    engine: engine,
                    model: transcript.model,
                    localeIdentifier: transcript.localeIdentifier,
                    completedAt: transcript.completedAt,
                    segments: transcript.segments,
                    speakerNames: transcript.speakerNames,
                    provenance: TranscriptProvenance(
                        importedFrom: transcript.provenance?.importedFrom ?? member.sourceApp,
                        originalEngine: transcript.provenance?.originalEngine,
                        originalModel: transcript.provenance?.originalModel,
                        quality: .silver,
                        importBatchID: plan.batchID,
                        importedAt: now,
                        sourceKey: member.sourceKey
                    )
                )
                do {
                    try await repository.saveTranscript(tagged)
                    taken.insert(engine)
                    attached.insert(tag)
                    added += 1
                } catch RecordingRepositoryError.recordingNotLive {
                    return added
                }
            }
        }
        return added
    }

    func makeManifest(action: ImportAction, id: UUID, winner: ImportCandidate, donors: [ImportCandidate], filename: String, sha: String) -> RecordingManifest {
        let title = winner.title ?? donors.lazy.compactMap(\.title).first
        let alternates = ([winner] + donors).compactMap { member -> AttributedTitle? in
            guard let t = member.title, t != title else { return nil }
            return AttributedTitle(source: member.via ?? member.sourceApp, title: t)
        }
        let device = winner.captureDevice != .unknown
            ? winner.captureDevice
            : (donors.first { $0.captureDevice != .unknown }?.captureDevice ?? .unknown)
        let sourceDevice: SourceDevice
        switch device {
        case .appleWatch: sourceDevice = .appleWatch
        case .iPhone: sourceDevice = .iPhone
        case .mac, .unknown: sourceDevice = .mac
        }
        let origin = RecordingOrigin(
            app: winner.sourceApp,
            via: winner.via,
            sourceID: winner.sourceID,
            originalFilename: winner.originalFilename,
            originalSHA256: sha,
            importBatchID: plan.batchID,
            importedAt: now,
            captureDevice: device,
            alsoIn: donors.flatMap { [$0.sourceApp, $0.via].compactMap { $0 } }.filter { $0 != winner.sourceApp && $0 != winner.via },
            alternateTitles: alternates
        )
        return RecordingManifest(
            id: id,
            createdAt: action.recordedAt?.date ?? winner.bestDate ?? now,
            sourceDevice: sourceDevice,
            audioFilename: filename,
            durationMs: winner.durationMs ?? action.durationMs ?? 0,
            audioByteCount: winner.byteCount ?? 0,
            audioSHA256: sha,
            localeIdentifier: winner.localeIdentifier,
            endReason: .userStopped,
            title: title,
            origin: origin,
            recordedAt: action.recordedAt,
            captureGroupID: action.captureGroupID
        )
    }

    /// Keeps the original container; only the extension is normalized to one the library accepts.
    static func archiveExtension(for candidate: ImportCandidate) -> String {
        switch candidate.audioExtension {
        case "aac", "caf", "m4a", "aiff", "mp3", "wav": return candidate.audioExtension
        case "aif": return "aiff"
        default: return "m4a"  // QuickTime audio (.qta) and other MP4-family containers
        }
    }
}

public struct ImportReviewError: Error, Equatable, LocalizedError {
    public let reviewID: String
    public let reason: String

    public var errorDescription: String? { "\(reviewID): cannot merge — \(reason)" }
}

/// Applies review decisions: a `merge` folds one side into the other — into an existing library recording when one
/// side is one (its audio must be verified on this Mac), otherwise the lower-precedence cluster becomes donors of
/// the other. `keepBoth` and `pending` (when allowed) change nothing. A merge that can't be carried out is an error,
/// never silently "kept both".
public enum ImportReviewResolution {
    public static func resolve(_ plan: ImportPlan) throws -> [ImportAction] {
        var actions = plan.actions
        func actionIndex(_ key: String) -> Int? {
            actions.firstIndex { $0.members.contains(key) && ($0.kind == .createRecording || $0.kind == .mergeIntoExisting) }
        }
        for review in plan.reviews where review.decision == .merge {
            let ia = actionIndex(review.a), ib = actionIndex(review.b)
            switch (ia, ib) {
            case let (ia?, ib?) where ia == ib:
                continue
            case let (ia?, ib?):
                let a = actions[ia], b = actions[ib]
                if a.kind == .mergeIntoExisting && b.kind == .mergeIntoExisting {
                    throw ImportReviewError(reviewID: review.id, reason: "both sides are already separate recordings in the library")
                }
                let aWins: Bool = {
                    if a.kind == .mergeIntoExisting { return true }
                    if b.kind == .mergeIntoExisting { return false }
                    guard let wa = a.members.first.flatMap(plan.candidate), let wb = b.members.first.flatMap(plan.candidate) else { return true }
                    return ImportPlanner.winnerOrder(wa, wb)
                }()
                let (keep, fold) = aWins ? (ia, ib) : (ib, ia)
                actions[keep] = folded(actions[fold], into: actions[keep], review: review)
                actions.remove(at: fold)
            case (let index?, nil), (nil, let index?):
                // The other side has no action of its own: it must be an existing library recording.
                let otherKey = ia == nil ? review.a : review.b
                guard let other = plan.candidate(otherKey), let existingID = other.existingRecordingID else {
                    throw ImportReviewError(reviewID: review.id, reason: "one side is not part of this import")
                }
                guard other.audioVerified == true else {
                    throw ImportReviewError(reviewID: review.id, reason: "the library recording's audio is not verified on this Mac")
                }
                let source = actions[index]
                guard source.kind == .createRecording else {
                    throw ImportReviewError(reviewID: review.id, reason: "both sides are already separate recordings in the library")
                }
                let target = ImportAction(
                    kind: .mergeIntoExisting, recordingID: existingID, members: [otherKey], evidence: [], skipReason: nil,
                    recordedAt: source.recordedAt, captureDevice: other.captureDevice, durationMs: other.durationMs,
                    newAudioBytes: 0
                )
                actions[index] = folded(source, into: target, review: review)
            case (nil, nil):
                throw ImportReviewError(reviewID: review.id, reason: "neither side is part of this import")
            }
        }
        return actions
    }

    /// Non-throwing view for summaries and verification: unresolvable merges stay as planned.
    public static func apply(_ plan: ImportPlan) -> [ImportAction] {
        (try? resolve(plan)) ?? plan.actions
    }

    private static func folded(_ folded: ImportAction, into kept: ImportAction, review: ImportReview) -> ImportAction {
        let evidence = kept.evidence + folded.evidence + folded.members.map {
            ImportMergeEvidence(sourceKey: $0, step: .reviewedFingerprint, matchedSourceKey: kept.members.first ?? "")
        }
        var action = ImportAction(
            kind: kept.kind, recordingID: kept.recordingID, members: kept.members + folded.members,
            evidence: evidence, skipReason: nil, recordedAt: kept.recordedAt, captureDevice: kept.captureDevice,
            durationMs: kept.durationMs, newAudioBytes: kept.newAudioBytes, captureGroupID: kept.captureGroupID
        )
        action.repairAudioFrom = kept.repairAudioFrom
        return action
    }
}
#endif
