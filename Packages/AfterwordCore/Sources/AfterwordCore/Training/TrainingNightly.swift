#if !AFTERWORD_DISTRIBUTION
import Foundation

/// Thrown by a transcriber when an engine can't run at all (not installed, wrong backend): the
/// run stops asking it and says so in the report, instead of marking every clip failed.
public struct TrainingEngineUnavailable: Error, CustomStringConvertible, Sendable {
    public var description: String

    public init(_ description: String) {
        self.description = description
    }
}

/// The Mac Studio's nightly pass over the vault (`docs/TRAINING_CAPTURE.md`, Phase 2):
/// re-transcribe new clips with the Studio's engines, attribute every mistake, optionally score
/// proposals (off by default, DEC-139), update the trend lines, and write the daily (and weekly)
/// report. Nothing it finds is applied.
public enum TrainingNightly {
    public static let defaultEngines = ["cohere-2b", "parakeet"]

    public struct Options: Sendable {
        /// Engines to re-transcribe with, in order (`cohere-2b`, `parakeet`).
        public var engines: [String]
        public var retranscribe: Bool
        public var daily: Bool
        public var weekly: Bool
        /// Whether to generate and score rule/dictionary proposals (disabled by default, DEC-139).
        public var propose: Bool
        /// Sentences that must come through a proposal unchanged (the G2 bench's references).
        public var benchReferences: [String]
        /// Most clips to re-transcribe in one run (newest first); nil for all.
        public var maxClips: Int?
        public var isCommonWord: (@Sendable (String) -> Bool)?

        public init(
            engines: [String] = TrainingNightly.defaultEngines,
            retranscribe: Bool = true,
            daily: Bool = true,
            weekly: Bool = false,
            propose: Bool = false,
            benchReferences: [String] = [],
            maxClips: Int? = nil,
            isCommonWord: (@Sendable (String) -> Bool)? = nil
        ) {
            self.engines = engines
            self.retranscribe = retranscribe
            self.daily = daily
            self.weekly = weekly
            self.propose = propose
            self.benchReferences = benchReferences
            self.maxClips = maxClips
            self.isCommonWord = isCommonWord
        }
    }

    public struct Result: Codable, Equatable, Sendable {
        public var dictations = 0
        public var typing = 0
        /// Engine transcripts made this run, and ones that failed.
        public var transcribed = 0
        public var failed = 0
        /// Clips left alone because they expired or were forgotten during the run.
        public var skipped = 0
        /// Clips still waiting for a transcript (over `maxClips`).
        public var waiting = 0
        public var attributed = 0
        public var candidates = 0
        public var reports: [String] = []
        /// The daily report's one-line clip health summary (`TrainingClipHealth.summary`), which
        /// `scripts/training-pull.py nightly` posts as a notification. Counts only.
        public var summary: String?
        public var notes: [String] = []
        /// What went wrong badly enough that the run didn't do its job (a report it couldn't write).
        public var errors: [String] = []
    }

    /// Transcribes one clip with one engine (`cohere-2b`, `parakeet`) and returns its text.
    public typealias Transcriber = @Sendable (_ engine: String, _ audio: URL) async throws -> String

    public static func run(
        vault: TrainingVault,
        options: Options,
        clock: @Sendable () -> Date = { Date() },
        transcribe: Transcriber?,
        log: @Sendable (String) -> Void = { _ in }
    ) async -> Result {
        var result = Result()
        vault.sweep(now: clock())
        if options.retranscribe, let transcribe, !options.engines.isEmpty {
            await retranscribe(vault: vault, options: options, clock: clock, transcribe: transcribe, result: &result, log: log)
        }
        // A source forgotten between analysis and writing fails the write; analyse again once.
        for attempt in 0..<2 {
            var pass = result
            pass.reports = []
            let failed = analyze(vault: vault, options: options, clock: clock, result: &pass, log: log)
            if failed.isEmpty || attempt == 1 {
                result = pass
                result.errors += failed.map { "Couldn't write the \($0) report." }
                break
            }
        }
        return result
    }

    // MARK: Re-transcription

    private static func retranscribe(
        vault: TrainingVault,
        options: Options,
        clock: @Sendable () -> Date,
        transcribe: Transcriber,
        result: inout Result,
        log: @Sendable (String) -> Void
    ) async {
        let settings = vault.settings()
        var unavailable: [String: String] = [:]
        var processed = 0
        // Newest first across every device, so a backlog never starves today's clips.
        for entry in vault.liveDictations(now: clock()).sorted(by: { $0.item.record.capturedAt > $1.item.record.capturedAt }) {
            guard let audio = entry.item.audioURL else { continue }
            let record = entry.item.record
            var refs = entry.store.readDerived(
                TrainingReferenceTranscripts.self, id: record.id, capturedAt: record.capturedAt, suffix: TrainingReferenceTranscripts.fileSuffix
            ) ?? TrainingReferenceTranscripts(id: record.id, capturedAt: record.capturedAt, generation: record.generation, at: 0, transcripts: [])
            let missing = options.engines.filter { engine in
                unavailable[engine] == nil && !refs.transcripts.contains { $0.engine == engine && $0.text != nil }
            }
            guard !missing.isEmpty else { continue }
            if let max = options.maxClips, processed >= max {
                result.waiting += 1
                continue
            }
            processed += 1
            var changed = false
            for engine in missing where unavailable[engine] == nil {
                // Never process a clip that expired or was forgotten since the run began.
                guard entry.store.isKept(
                    id: record.id, capturedAt: record.capturedAt, generation: record.generation,
                    now: clock(), retentionDays: settings.retentionDays, purgeBefore: settings.purgeBefore
                ) else {
                    result.skipped += 1
                    changed = false
                    break
                }
                let start = clock()
                do {
                    let text = try await transcribe(engine, audio)
                    let ms = Int((clock().timeIntervalSince(start) * 1_000).rounded())
                    refs.transcripts.removeAll { $0.engine == engine }
                    refs.transcripts.append(.init(engine: engine, text: text, ms: ms))
                    result.transcribed += 1
                    changed = true
                } catch let error as TrainingEngineUnavailable {
                    unavailable[engine] = error.description
                    log("[training] \(engine) unavailable: \(error.description)")
                } catch {
                    refs.transcripts.removeAll { $0.engine == engine }
                    refs.transcripts.append(.init(engine: engine, text: nil, error: String(describing: error)))
                    result.failed += 1
                    changed = true
                }
            }
            guard changed else { continue }
            refs.at = clock().timeIntervalSince1970
            // Under the vault's lock, so Delete Everything can't run between the check and the write.
            let written = vault.withVaultLock {
                entry.store.writeDerived(
                    refs, id: record.id, capturedAt: record.capturedAt, generation: record.generation,
                    suffix: TrainingReferenceTranscripts.fileSuffix, now: clock(),
                    retentionDays: settings.retentionDays, purgeBefore: settings.purgeBefore
                )
            }
            if !written {
                result.skipped += 1
            }
        }
        for (engine, reason) in unavailable.sorted(by: { $0.key < $1.key }) {
            result.notes.append("No \(engine) transcripts this run: \(reason)")
        }
        if result.waiting > 0 {
            result.notes.append("\(result.waiting) clips still wait for a transcript (limit \(options.maxClips ?? 0) per run).")
        }
    }

    // MARK: Analysis

    /// Returns the kinds of report that couldn't be written (something they quote went away, or
    /// the folder can't be written).
    private static func analyze(
        vault: TrainingVault,
        options: Options,
        clock: @Sendable () -> Date,
        result: inout Result,
        log: @Sendable (String) -> Void
    ) -> [String] {
        let now = clock()
        let settings = vault.settings()
        var analyzed: [TrainingAnalyzedDictation] = []
        for entry in vault.liveDictations(now: now) {
            let record = entry.item.record
            // Mic Calibration clips are read sentences, some from setups tested to fail: they're
            // scored against the sentence (`training-pull.py calibration`), never in the daily
            // analysis, its trends or its proposals (CBT-75).
            guard record.calibration == nil else { continue }
            let refs = entry.store.readDerived(
                TrainingReferenceTranscripts.self, id: record.id, capturedAt: record.capturedAt, suffix: TrainingReferenceTranscripts.fileSuffix
            )
            let attribution = TrainingAttributor.attribute(
                record, deviceID: entry.deviceID, outcome: entry.item.outcome, references: refs, isCommonWord: options.isCommonWord
            )
            // Written beside the dictation, so it expires and is forgotten with it; checked at the
            // moment of writing, under the vault's lock (Delete Everything holds it).
            let written = vault.withVaultLock {
                entry.store.writeDerived(
                    attribution, id: record.id, capturedAt: record.capturedAt, generation: record.generation,
                    suffix: TrainingAttribution.fileSuffix, now: clock(),
                    retentionDays: settings.retentionDays, purgeBefore: settings.purgeBefore
                )
            }
            guard written else { continue }
            // One spectrum per clip: the microphone it sounds like, and its cliff where the capture didn't record one.
            let cliff = entry.item.audioURL.flatMap { TrainingClipHealth.callBandDropDB(wav: $0) }
            analyzed.append(TrainingAnalyzedDictation(
                deviceID: entry.deviceID, record: record, outcome: entry.item.outcome, references: refs, attribution: attribution,
                gapSeconds: entry.item.audioURL.flatMap { TrainingClipHealth.internalSilence(wav: $0) },
                listening: entry.store.readDerived(
                    TrainingListening.self, id: record.id, capturedAt: record.capturedAt, suffix: TrainingListening.fileSuffix
                ).flatMap { $0.generation == record.generation ? $0 : nil },
                microphone: TrainingClipHealth.microphone(callBandDropDB: cliff),
                callBandDropDB: record.callBandDropDB ?? cliff
            ))
        }
        let typing = vault.liveTyping(now: now)
        result.dictations = analyzed.count
        result.typing = typing.count
        result.attributed = analyzed.count

        let candidates: [TrainingCandidate]
        if options.propose {
            let corpus = TrainingCandidates.corpus(dictations: analyzed, fixtures: vault.fixtures(), benchReferences: options.benchReferences)
            candidates = TrainingCandidates.propose(
                dictations: analyzed, typing: typing, corpus: corpus, isCommonWord: options.isCommonWord
            )
        } else {
            candidates = []
        }
        result.candidates = candidates.count

        // Trend counts are rewritten only for days wholly inside the window.
        let cutoff = TrainingCapture.cutoff(now: now, retentionDays: settings.retentionDays)
        let firstFullDay = TrainingCapture.dayFolderName(for: cutoff.addingTimeInterval(86_400))
        vault.updateTrends(TrainingReportBuilder.trendPoints(dictations: analyzed, typing: typing, now: now), fromDay: firstFullDay, now: now)
        let trend = vault.trends()

        var failed: [String] = []
        let devices = vault.reportDevices(now: now)
        for (kind, days, enabled) in [("daily", 1.0, options.daily), ("weekly", 7.0, options.weekly)] where enabled {
            let report = TrainingReportBuilder.build(
                kind: kind,
                now: now,
                period: (now.timeIntervalSince1970 - days * 86_400)...now.timeIntervalSince1970,
                dictations: analyzed,
                typing: typing,
                candidates: candidates,
                trend: Array(trend.suffix(kind == "weekly" ? 56 : 28)),
                expiry: { vault.expiry(of: $0) },
                notes: result.notes,
                devices: devices
            )
            if let url = vault.writeReport(report, markdown: TrainingReportBuilder.markdown(report), now: clock()) {
                result.reports.append(url.path)
                if kind == "daily" { result.summary = report.summary }
                log("[training] wrote \(url.path)")
            } else {
                failed.append(kind)
            }
        }
        return failed
    }
}

/// Ordinary English words, for telling names and terms apart from them.
public enum TrainingCommonWords {
    /// The lowercase entries of a word list (`/usr/share/dict/words` on macOS), or nil if it
    /// can't be read.
    public static func load(path: String = "/usr/share/dict/words") -> (@Sendable (String) -> Bool)? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let words = Set(text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let word = String(line)
            return word == word.lowercased() ? word : nil
        })
        guard !words.isEmpty else { return nil }
        return { words.contains($0.lowercased()) }
    }
}

/// The G2 bench's corpus (`scripts/dictation-g2-corpus.tsv`): its reference sentences.
public enum TrainingBenchCorpus {
    /// Column 6 (the reference text) of every row with at least 6 tab-separated columns.
    public static func g2References(tsv: String) -> [String] {
        tsv.split(whereSeparator: \.isNewline).compactMap { line in
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard columns.count >= 6, !line.hasPrefix("#") else { return nil }
            let reference = columns[5].trimmingCharacters(in: .whitespaces)
            return reference.isEmpty ? nil : reference
        }
    }
}
#endif
