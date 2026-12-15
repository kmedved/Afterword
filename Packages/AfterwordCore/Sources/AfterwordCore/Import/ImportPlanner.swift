#if os(macOS)
import Foundation

/// Reads the library's current state for one recording ID (live, trashed, tombstoned, or absent).
public typealias ImportLibraryStateLookup = @Sendable (UUID) -> RecordingManifest?

/// Builds a dry-run `ImportPlan`: enumerates sources, analyzes audio (full decode, cached by SHA-256), and dedupes.
///
/// Dedupe, in order:
/// 1. **Ledger** — a source item the permanent ledger already maps to a recording is `alreadyImported` (live) or
///    `suppressed` (trashed, deleted, or gone), and any item whose audio hash belongs to a deleted import is
///    suppressed too. Deleted imports never come back.
/// 2. **Exact bytes** (SHA-256) and 3. **same audio payload** (`mdat` hash) or **same decoded audio** (PCM hash) →
///    merged automatically. The winner is the copy closest to the microphone (existing Afterword recording >
///    Just Press Record / Voice Memos original > MacWhisper copy > other file); the others donate titles and
///    transcripts. Payload/PCM matches are never used for near-silent audio.
/// 4. **Acoustic fingerprint** — similar duration (≤ max(3 s, 2 %)) and date (≤ 26 h) and the same audio →
///    "possible duplicate" review (Merge / Keep both). Never merged automatically.
/// 5. **Trims, joins, partial overlaps** — the same audio covering only part of either → both kept, overlap recorded.
/// 6. **Simultaneous captures** — originals from different devices, overlapping in time, hearing the same event →
///    both kept and linked as a paired capture.
/// 7. **Silence** — near-silent recordings never take part in steps 3–6.
public struct ImportPlanner {
    public let batchID: String
    public let options: ImportPlanOptions
    public let readers: [any ImportSourceReader]
    public let ledger: ImportLedgerIndex
    public let libraryState: ImportLibraryStateLookup
    public let analysisCache: URL?
    public var now: Date = Date()
    public var progress: (@Sendable (String) -> Void)?

    public static let maxDateDeltaForFingerprint: TimeInterval = 26 * 3_600

    public init(
        batchID: String,
        options: ImportPlanOptions = ImportPlanOptions(),
        readers: [any ImportSourceReader],
        ledger: ImportLedgerIndex,
        libraryState: @escaping ImportLibraryStateLookup,
        analysisCache: URL?
    ) {
        self.batchID = batchID
        self.options = options
        self.readers = readers
        self.ledger = ledger
        self.libraryState = libraryState
        self.analysisCache = analysisCache
    }

    public func makePlan() -> ImportPlan {
        var problems: [String] = []
        var candidates: [ImportCandidate] = []
        for reader in readers {
            do {
                candidates += try reader.candidates()
            } catch let error as ImportSourceError {
                problems.append(error.code)
            } catch {
                problems.append("\(reader.descriptor.kind.rawValue): unreadable")
            }
        }
        progress?("found \(candidates.count) items in \(readers.count) sources")

        // Podcasts are skipped unless explicitly included.
        for index in candidates.indices where candidates[index].skipReason == nil && candidates[index].podcastLike {
            if !options.includePodcasts { candidates[index].skipReason = .podcastEpisode }
        }

        // Analyze everything still in play (full decode doubles as the integrity check), several files at a time.
        var analyses: [String: AudioAnalysis] = [:]
        let toAnalyze = candidates.indices.filter { candidates[$0].skipReason == nil && candidates[$0].stagedAudioPath != nil }
        let results = AnalysisResults(count: toAnalyze.count)
        let snapshot = candidates
        let cache = analysisCache
        let progress = self.progress
        DispatchQueue.concurrentPerform(iterations: toAnalyze.count) { n in
            let url = URL(fileURLWithPath: snapshot[toAnalyze[n]].stagedAudioPath!)
            let result = Result { () throws -> AudioAnalysis in
                let sha = try AudioDigest.sha256Hex(fileURL: url)
                return try AudioAnalyzer.analyze(url, sha256: sha, cacheDirectory: cache)
            }
            let done = results.set(n, result)
            if done % 10 == 0 || done == toAnalyze.count {
                progress?("analyzed \(done)/\(toAnalyze.count)")
            }
        }
        for (n, index) in toAnalyze.enumerated() {
            switch results.get(n) {
            case .success(let analysis)?:
                analyses[candidates[index].sourceKey] = analysis
                candidates[index].fileSHA256 = analysis.fileSHA256
                candidates[index].byteCount = analysis.byteCount
                candidates[index].durationMs = analysis.durationMs
                candidates[index].payloadSHA256 = analysis.payloadSHA256
                candidates[index].pcmSHA256 = analysis.pcmSHA256
                candidates[index].nearSilent = analysis.isNearSilent
            case .failure(let error)?:
                // Existing recordings still take part by their manifest hash; they just can't be fingerprinted.
                if candidates[index].isExistingRecording { continue }
                candidates[index].skipReason = .unreadableAudio
                candidates[index].unreadableDetail = (error as? AudioAnalyzerError)?.errorDescription ?? "unreadable"
            case nil:
                break
            }
        }
        for index in candidates.indices where candidates[index].skipReason == nil
            && candidates[index].stagedAudioPath == nil && !candidates[index].isExistingRecording {
            candidates[index].skipReason = .missingAudio
        }

        var actions: [ImportAction] = []
        for candidate in candidates where candidate.skipReason != nil {
            actions.append(ImportAction(
                kind: .skip, recordingID: nil, members: [candidate.sourceKey], evidence: [],
                skipReason: candidate.skipReason, recordedAt: candidate.recordedAt,
                captureDevice: candidate.captureDevice, durationMs: candidate.durationMs, newAudioBytes: 0
            ))
        }

        // 1. Ledger.
        var active: [ImportCandidate] = []
        for candidate in candidates where candidate.skipReason == nil {
            if candidate.isExistingRecording {
                active.append(candidate)
                continue
            }
            if let resolved = ledgerDecision(for: candidate) {
                actions.append(resolved)
            } else {
                active.append(candidate)
            }
        }

        // 2–3. Automatic merges by exact bytes, coded payload, decoded audio.
        var unionFind = UnionFind(active.map(\.sourceKey))
        var evidence: [ImportMergeEvidence] = []
        func link(by step: ImportMergeStep, key: (ImportCandidate) -> String?) {
            var firstByHash: [String: String] = [:]
            for candidate in active {
                guard let hash = key(candidate), !hash.isEmpty else { continue }
                if let first = firstByHash[hash] {
                    if unionFind.union(first, candidate.sourceKey) {
                        evidence.append(ImportMergeEvidence(sourceKey: candidate.sourceKey, step: step, matchedSourceKey: first))
                    }
                } else {
                    firstByHash[hash] = candidate.sourceKey
                }
            }
        }
        link(by: .exactBytes) { $0.fileSHA256 }
        link(by: .audioPayload) { $0.nearSilent == false ? $0.payloadSHA256 : nil }
        link(by: .decodedAudio) { $0.nearSilent == false ? $0.pcmSHA256 : nil }

        let byKey = Dictionary(uniqueKeysWithValues: active.map { ($0.sourceKey, $0) })
        var clusters: [[ImportCandidate]] = []
        for group in unionFind.groups() {
            clusters.append(group.compactMap { byKey[$0] })
        }
        clusters.sort { ($0.first?.sourceKey ?? "") < ($1.first?.sourceKey ?? "") }

        var representatives: [(key: String, action: Int?)] = []
        for cluster in clusters {
            let ordered = cluster.sorted(by: Self.winnerOrder)
            let winner = ordered[0]
            let members = ordered.map(\.sourceKey)
            let clusterEvidence = evidence.filter { members.contains($0.sourceKey) }
            let date = winner.recordedAt ?? ordered.lazy.compactMap(\.recordedAt).first
            if let existing = winner.existingRecordingID {
                let donors = ordered.filter { !$0.isExistingRecording }
                if donors.isEmpty {
                    representatives.append((winner.sourceKey, nil))
                    continue
                }
                actions.append(ImportAction(
                    kind: .mergeIntoExisting, recordingID: existing, members: members, evidence: clusterEvidence,
                    skipReason: nil, recordedAt: date, captureDevice: winner.captureDevice,
                    durationMs: winner.durationMs, newAudioBytes: 0
                ))
            } else {
                let reserved: UUID? = {
                    if case .reserved(let id) = ledger.state(forSourceKey: winner.sourceKey) { return id }
                    return nil
                }()
                actions.append(ImportAction(
                    kind: .createRecording,
                    recordingID: reserved ?? ImportIdentity.recordingID(forSourceKey: winner.sourceKey),
                    members: members, evidence: clusterEvidence, skipReason: nil,
                    recordedAt: date, captureDevice: winner.captureDevice,
                    durationMs: winner.durationMs, newAudioBytes: winner.byteCount ?? 0
                ))
            }
            representatives.append((winner.sourceKey, actions.count - 1))
        }

        // 4–6. Fingerprint reviews, overlaps, and paired captures between cluster representatives.
        var reviews: [ImportReview] = []
        var overlaps: [ImportOverlap] = []
        var pairs: [ImportPair] = []
        let reps = representatives.compactMap { rep -> (ImportCandidate, AudioAnalysis, Int?)? in
            guard let candidate = byKey[rep.key], let analysis = analyses[rep.key], !analysis.isNearSilent,
                  candidate.bestDate != nil else { return nil }
            return (candidate, analysis, rep.action)
        }.sorted { $0.0.bestDate! < $1.0.bestDate! }
        var comparisons = 0
        for i in reps.indices {
            for j in (i + 1)..<reps.count {
                let (a, fa, actionA) = reps[i]
                let (b, fb, actionB) = reps[j]
                let dateDelta = b.bestDate!.timeIntervalSince(a.bestDate!)
                if dateDelta > Self.maxDateDeltaForFingerprint { break }
                if a.isExistingRecording && b.isExistingRecording { continue }
                let durA = Double(fa.durationMs) / 1_000, durB = Double(fb.durationMs) / 1_000
                let durationDelta = abs(durA - durB)
                let similarDuration = durationDelta <= max(3, 0.02 * max(durA, durB))
                let isPairCandidate = Self.isSimultaneousCapture(a, durA, b, durB)
                comparisons += 1
                // Copies: aligned near the start. Simultaneous captures: aligned where their clocks say they overlap
                // (± 2 min of clock and start-button difference). Trims and joins: anywhere.
                let comparison: AcousticComparison?
                var clockAligned = false
                if isPairCandidate {
                    let expected = b.bestDate!.timeIntervalSince(a.bestDate!)
                    comparison = AcousticMatcher.compare(fa.features, fb.features, maxOffsetSeconds: max(120, 0.02 * max(durA, durB)),
                                                         centerOffsetSeconds: expected)
                    clockAligned = comparison != nil
                } else if similarDuration {
                    comparison = AcousticMatcher.compare(fa.features, fb.features, maxOffsetSeconds: max(30, durationDelta + 10))
                } else {
                    comparison = AcousticMatcher.compare(fa.features, fb.features)
                }
                guard let comparison else { continue }

                if !comparison.isSameAudio && isPairCandidate && comparison.isSameEvent(clockAligned: clockAligned) {
                    // 6. Simultaneous captures of one event: keep both, link them.
                    let group = ImportIdentity.captureGroupID(for: [a.sourceKey, b.sourceKey])
                    pairs.append(ImportPair(members: [a.sourceKey, b.sourceKey], captureGroupID: group, comparison: comparison))
                    for index in [actionA, actionB].compactMap({ $0 }) where actions[index].kind == .createRecording {
                        actions[index].captureGroupID = group
                    }
                } else if comparison.isSameAudio || comparison.isSameEvent {
                    if similarDuration && min(comparison.coverageA, comparison.coverageB) >= 0.9 {
                        // 4. Possible duplicate (same audio, or the same event from a non-original copy): review only.
                        reviews.append(ImportReview(
                            id: "review-\(reviews.count + 1)", a: a.sourceKey, b: b.sourceKey, comparison: comparison,
                            durationDeltaSeconds: durationDelta, dateDeltaHours: dateDelta / 3_600, decision: .pending
                        ))
                    } else {
                        // 5. Trim, join, or partial overlap (of the same audio or the same event): keep both, record it.
                        overlaps.append(ImportOverlap(a: a.sourceKey, b: b.sourceKey, comparison: comparison))
                    }
                }
            }
        }
        progress?("compared \(comparisons) fingerprint pairs")

        return ImportPlan(
            version: ImportPlan.currentVersion,
            batchID: batchID,
            createdAt: now,
            options: options,
            sources: readers.map(\.descriptor),
            candidates: candidates,
            actions: actions,
            reviews: reviews,
            overlaps: overlaps,
            pairs: pairs,
            sourceProblems: problems
        )
    }

    /// Original captures (Afterword, Just Press Record, Voice Memos — including a Voice Memo that reached us through
    /// MacWhisper) that can't be from the same device (devices differ, or one is unknown), whose recorded time ranges
    /// overlap by at least half of the shorter one.
    static func isSimultaneousCapture(_ a: ImportCandidate, _ durA: Double, _ b: ImportCandidate, _ durB: Double) -> Bool {
        func isOriginal(_ c: ImportCandidate) -> Bool {
            c.isExistingRecording || [.afterword, .justPressRecord, .voiceMemos].contains(c.sourceApp)
        }
        guard isOriginal(a), isOriginal(b),
              a.captureDevice == .unknown || b.captureDevice == .unknown || a.captureDevice != b.captureDevice,
              let startA = a.bestDate, let startB = b.bestDate else { return false }
        let overlap = min(startA.addingTimeInterval(durA), startB.addingTimeInterval(durB)).timeIntervalSince(max(startA, startB))
        return overlap >= 0.5 * min(durA, durB)
    }

    /// Winner first: highest precedence, then the more confident date, then the larger original, then source key.
    static func winnerOrder(_ lhs: ImportCandidate, _ rhs: ImportCandidate) -> Bool {
        if lhs.precedence != rhs.precedence { return lhs.precedence > rhs.precedence }
        let lc = lhs.recordedAt?.confidence ?? .low, rc = rhs.recordedAt?.confidence ?? .low
        if lc != rc { return lc > rc }
        if (lhs.byteCount ?? 0) != (rhs.byteCount ?? 0) { return (lhs.byteCount ?? 0) > (rhs.byteCount ?? 0) }
        return lhs.sourceKey < rhs.sourceKey
    }

    /// Step 1: what the permanent ledger says about this item, if anything.
    func ledgerDecision(for candidate: ImportCandidate) -> ImportAction? {
        func action(_ kind: ImportAction.Kind, _ id: UUID?, _ step: ImportMergeStep = .ledger) -> ImportAction {
            ImportAction(
                kind: kind, recordingID: id, members: [candidate.sourceKey],
                evidence: [ImportMergeEvidence(sourceKey: candidate.sourceKey, step: step, matchedSourceKey: candidate.sourceKey)],
                skipReason: nil, recordedAt: candidate.recordedAt, captureDevice: candidate.captureDevice,
                durationMs: candidate.durationMs, newAudioBytes: 0
            )
        }
        switch ledger.state(forSourceKey: candidate.sourceKey) {
        case .committed(let id), .merged(let id):
            return libraryState(id)?.isLive == true ? action(.alreadyImported, id) : action(.suppressed, id)
        case .reserved(let id):
            if let state = libraryState(id) {
                return state.isLive ? action(.alreadyImported, id) : action(.suppressed, id)
            }
            return nil // interrupted before commit: plan it again with the reserved ID
        case .suppressed(let id):
            return action(.suppressed, id)
        case .unknown:
            break
        }
        // Same audio as an import that was later trashed or deleted: never bring it back.
        let silent = candidate.nearSilent != false
        let hashes = [candidate.fileSHA256, silent ? nil : candidate.payloadSHA256, silent ? nil : candidate.pcmSHA256]
        for id in ledger.recordings(forHashes: hashes).sorted(by: { $0.uuidString < $1.uuidString }) {
            if libraryState(id)?.isLive != true {
                return action(.suppressed, id)
            }
        }
        return nil
    }
}

final class AnalysisResults: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Result<AudioAnalysis, Error>?]
    private var finished = 0

    init(count: Int) {
        values = Array(repeating: nil, count: count)
    }

    /// Stores a result and returns how many have finished.
    func set(_ index: Int, _ value: Result<AudioAnalysis, Error>) -> Int {
        lock.lock()
        defer { lock.unlock() }
        values[index] = value
        finished += 1
        return finished
    }

    func get(_ index: Int) -> Result<AudioAnalysis, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return values[index]
    }
}

struct UnionFind {
    private var parent: [String: String] = [:]
    private var order: [String] = []

    init(_ keys: [String]) {
        for key in keys where parent[key] == nil {
            parent[key] = key
            order.append(key)
        }
    }

    mutating func find(_ key: String) -> String {
        var root = key
        while let p = parent[root], p != root { root = p }
        var node = key
        while let p = parent[node], p != root {
            parent[node] = root
            node = p
        }
        return root
    }

    /// Returns true when two different groups were joined.
    @discardableResult
    mutating func union(_ a: String, _ b: String) -> Bool {
        let ra = find(a), rb = find(b)
        guard ra != rb else { return false }
        if ra < rb { parent[rb] = ra } else { parent[ra] = rb }
        return true
    }

    mutating func groups() -> [[String]] {
        var result: [String: [String]] = [:]
        var roots: [String] = []
        for key in order {
            let root = find(key)
            if result[root] == nil { roots.append(root) }
            result[root, default: []].append(key)
        }
        return roots.map { result[$0]! }
    }
}
#endif
