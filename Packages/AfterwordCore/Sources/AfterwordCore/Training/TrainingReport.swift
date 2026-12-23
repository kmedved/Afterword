#if !AFTERWORD_DISTRIBUTION
import Foundation

/// Counts for one source (`ios-keyboard`, `mac-ptt`): no text, so trends may outlive the window.
public struct TrainingReportGroup: Codable, Equatable, Sendable {
    public var dictations = 0
    public var outcomes: [String: Int] = [:]
    /// Words in dictations the owner reviewed (edited or kept as typed).
    public var reviewedWords = 0
    /// Words in mistakes found in reviewed dictations (rewording excluded).
    public var errorWords = 0
    /// Mistake words by bucket (`TrainingErrorBucket`), rewording included.
    public var bucketWords: [String: Int] = [:]
    public var bucketSpans: [String: Int] = [:]
    /// Dictations with no outcome to go by (every Mac dictation; keyboard dictations nobody saw
    /// settle), and those the Studio's engines say were probably misheard.
    public var unknown = 0
    public var probableMisses = 0
    /// Undone or re-dictated dictations the Studio's engines say were probably misheard.
    public var rejectedProbableMisses = 0
    public var engines: [String: Int] = [:]
    public var referenceErrorSum: [String: Double] = [:]
    public var referenceCount: [String: Int] = [:]
    /// Clip health (`TrainingClipHealth`; nil in older trend lines). Dictations the chosen engine
    /// didn't take, by the reason recorded; captured with a loud noise floor; captured short
    /// (dropped chunks or not complete); kept as typed though the Studio's engines agree it was
    /// misheard.
    public var fellBack: Int?
    public var fallbackReasons: [String: Int]?
    public var noisy: Int?
    public var incomplete: Int?
    public var keptProbableMisses: Int?
    /// Clips with digital silence inside them (`TrainingClipHealth.internalSilence`).
    public var gaps: Int?
    /// Clips by the microphone they sound like (`TrainingClipHealth.microphone`).
    public var microphones: [String: Int]?
    /// Passive HFP telemetry (CBT-103; nil in older trend lines): call-link clips with no audio
    /// lost (`TrainingClipHealth.isNonZeroHFP`), those of them at low SNR (suspected garble,
    /// `isSuspectedHFPGarble`), and how many of those were undone or re-dictated.
    public var hfpClips: Int?
    public var hfpLowSNR: Int?
    public var hfpLowSNRRejected: Int?
    /// PR #39's processed/unprocessed alternation on non-zero HFP clips, keyed `on` / `off` by
    /// whether voice processing was requested, and those undone or re-dictated. Counted on every
    /// such clip, not only low-SNR ones: a processed clip's own audio can lift its SNR over the line.
    public var voiceProcessing: [String: Int]?
    public var voiceProcessingRejected: [String: Int]?

    public init() {}

    public var errorRate: Double? { reviewedWords > 0 ? Double(errorWords) / Double(reviewedWords) : nil }

    /// Mean word error rate of the engine's text against each Studio engine.
    public var referenceErrorRate: [String: Double] {
        referenceErrorSum.reduce(into: [:]) { out, entry in
            if let count = referenceCount[entry.key], count > 0 { out[entry.key] = entry.value / Double(count) }
        }
    }

    mutating func add(_ item: TrainingAnalyzedDictation) {
        let attribution = item.attribution
        dictations += 1
        outcomes[attribution.outcome.rawValue, default: 0] += 1
        if let engine = attribution.engine { engines[engine, default: 0] += 1 }
        let record = item.record
        if let reason = TrainingClipHealth.fallbackReason(record) {
            fellBack = (fellBack ?? 0) + 1
            fallbackReasons = (fallbackReasons ?? [:]).merging([reason: 1], uniquingKeysWith: +)
        }
        if TrainingClipHealth.isNoisy(record) { noisy = (noisy ?? 0) + 1 }
        if TrainingClipHealth.isIncomplete(record) { incomplete = (incomplete ?? 0) + 1 }
        if item.gapSeconds != nil || TrainingClipHealth.measuredLoss(record) != nil { gaps = (gaps ?? 0) + 1 }
        if let microphone = item.microphone { microphones = (microphones ?? [:]).merging([microphone: 1], uniquingKeysWith: +) }
        if TrainingClipHealth.isNonZeroHFP(item) {
            let rejected = attribution.outcome == .undone || attribution.outcome == .redictated
            hfpClips = (hfpClips ?? 0) + 1
            if TrainingClipHealth.isLowSNR(record) {
                hfpLowSNR = (hfpLowSNR ?? 0) + 1
                if rejected { hfpLowSNRRejected = (hfpLowSNRRejected ?? 0) + 1 }
            }
            if let requested = record.voiceProcessingRequested {
                let key = requested ? "on" : "off"
                voiceProcessing = (voiceProcessing ?? [:]).merging([key: 1], uniquingKeysWith: +)
                if rejected { voiceProcessingRejected = (voiceProcessingRejected ?? [:]).merging([key: 1], uniquingKeysWith: +) }
            }
        }
        if attribution.outcome == .unchanged, attribution.inferred { keptProbableMisses = (keptProbableMisses ?? 0) + 1 }
        for (engine, rate) in attribution.referenceErrorRates {
            referenceErrorSum[engine, default: 0] += rate
            referenceCount[engine, default: 0] += 1
        }
        switch attribution.outcome {
        case .edited, .unchanged:
            // Reworded words count neither as mistakes nor toward the words reviewed.
            let reworded = attribution.spans.filter { $0.bucket == .rewording }.reduce(0) { $0 + $1.words }
            reviewedWords += max(attribution.words - reworded, 0)
            errorWords += attribution.errorWords
            for span in attribution.spans {
                bucketWords[span.bucket.rawValue, default: 0] += span.words
                bucketSpans[span.bucket.rawValue, default: 0] += 1
            }
        case .unknown:
            unknown += 1
            if attribution.inferred { probableMisses += 1 }
        case .undone, .redictated:
            if attribution.inferred { rejectedProbableMisses += 1 }
        }
    }
}

/// What a dictation's own record says went wrong before anyone looks at the words: the chosen
/// engine didn't take it, the street was loud, or the capture came up short. Read at every hub
/// ingest by `scripts/training-pull.py` (urgent alerts) and nightly here (the report's summary).
public enum TrainingClipHealth {
    /// A noise floor louder than this (dBFS) counts as noisy. Quiet rooms measure −60 to −120;
    /// street and elevator clips −27 to −52.
    public static let noisyFloorDBFS = -50.0

    /// Why the chosen engine didn't take it (recorded by the capture), or nil if it did.
    public static func fallbackReason(_ record: TrainingDictationRecord) -> String? {
        guard let reason = record.fallbackReason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty else { return nil }
        return reason
    }

    public static func isNoisy(_ record: TrainingDictationRecord) -> Bool {
        guard let floor = record.levels?.noiseFloorDBFS else { return false }
        return floor > noisyFloorDBFS
    }

    /// Captured short: chunks lost, or the capture said it was incomplete for a reason other than
    /// an interruption it measured (that counts as audio lost mid-clip instead).
    public static func isIncomplete(_ record: TrainingDictationRecord) -> Bool {
        (record.captureComplete == false && measuredLoss(record) == nil) || (record.droppedChunks ?? 0) > 0
    }

    /// The audio the capture itself measured as lost mid-clip to an interruption (`zeroSeconds` +
    /// `missingSeconds`, less `missingAtStopSeconds`: time still missing at Stop is the clip's end,
    /// and counts as captured short), when at least `gapSeconds`; nil otherwise or when it didn't
    /// measure.
    public static func measuredLoss(_ record: TrainingDictationRecord) -> Double? {
        let missing = max(0, (record.missingSeconds ?? 0) - max(0, record.missingAtStopSeconds ?? 0))
        let lost = max(0, record.zeroSeconds ?? 0) + missing
        return lost >= gapSeconds ? lost : nil
    }

    /// One line for a notification: "7 dictations · 4 fell back (set aside …) · 4 undone or
    /// re-dictated · 4 noisy · 1 kept but probably misheard". Counts and the capture's own
    /// reasons only, never the words.
    public static func summary(_ groups: [String: TrainingReportGroup]) -> String {
        let all = groups.values
        let dictations = all.reduce(0) { $0 + $1.dictations }
        guard dictations > 0 else { return "No dictations collected." }
        var parts = ["\(dictations) dictation\(dictations == 1 ? "" : "s")"]
        let fellBack = all.reduce(0) { $0 + ($1.fellBack ?? 0) }
        if fellBack > 0 {
            let reasons = all.reduce(into: [String: Int]()) { out, group in
                for (reason, count) in group.fallbackReasons ?? [:] { out[reason, default: 0] += count }
            }
            let top = reasons.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.first?.key
            parts.append("\(fellBack) fell back to another engine" + (top.map { " (\($0))" } ?? ""))
        }
        let rejected = all.reduce(0) { $0 + $1.outcomes["undone", default: 0] + $1.outcomes["redictated", default: 0] }
        if rejected > 0 { parts.append("\(rejected) undone or re-dictated") }
        let misheard = all.reduce(0) { $0 + ($1.keptProbableMisses ?? 0) + $1.probableMisses + $1.rejectedProbableMisses }
        if misheard > 0 { parts.append("\(misheard) probably misheard") }
        let noisy = all.reduce(0) { $0 + ($1.noisy ?? 0) }
        if noisy > 0 { parts.append("\(noisy) noisy") }
        let incomplete = all.reduce(0) { $0 + ($1.incomplete ?? 0) }
        if incomplete > 0 { parts.append("\(incomplete) captured short") }
        let gaps = all.reduce(0) { $0 + ($1.gaps ?? 0) }
        if gaps > 0 { parts.append("\(gaps) with audio lost mid-clip") }
        let bluetooth = all.reduce(0) { $0 + ($1.microphones?["bluetooth"] ?? 0) }
        if bluetooth > 0 { parts.append("\(bluetooth) on a Bluetooth headset mic") }
        return parts.joined(separator: " · ")
    }
}

/// Typing counts: no words.
public struct TrainingTypingSummary: Codable, Equatable, Sendable {
    public var decisions: [String: Int] = [:]
    public var corrections: [String: Int] = [:]

    public init() {}

    /// Autocorrections undone, per autocorrection.
    public var undoRate: Double? {
        let made = corrections["autocorrect", default: 0]
        return made > 0 ? Double(corrections["autocorrect_undo", default: 0]) / Double(made) : nil
    }

    mutating func add(_ record: TrainingTypingRecord) {
        if record.kind == "decision" { decisions[record.reason ?? "other", default: 0] += 1 }
        if record.kind == "correction" { corrections[record.op ?? "other", default: 0] += 1 }
    }
}

/// One line of `reports/trends.jsonl`: one UTC capture day's counts. No text.
public struct TrainingTrendPoint: Codable, Equatable, Sendable {
    public var schema = "afterword.training.trend"
    public var v = 1
    public var day: String
    public var updatedAt: Double
    public var sources: [String: TrainingReportGroup]
    public var typing: TrainingTypingSummary

    public init(day: String, updatedAt: Double, sources: [String: TrainingReportGroup], typing: TrainingTypingSummary) {
        self.day = day
        self.updatedAt = updatedAt
        self.sources = sources
        self.typing = typing
    }

    /// Dictations and typing records counted.
    public var recordCount: Int {
        sources.values.reduce(0) { $0 + $1.dictations }
            + typing.decisions.values.reduce(0, +) + typing.corrections.values.reduce(0, +)
    }
}

/// A quoted mistake. Quotes expire with their dictation.
public struct TrainingReportMiss: Codable, Equatable, Sendable {
    public var ref: TrainingSourceRef
    public var source: String
    public var outcome: String
    public var engine: String?
    public var cleanupEngine: String?
    public var bucket: String
    public var produced: String
    public var expected: String
    public var evidence: String?
    public var words: Int
}

/// A device in a report's Devices section: no content, only when it was last collected.
public struct TrainingReportDevice: Codable, Equatable, Sendable {
    public var deviceID: String
    public var name: String
    public var platform: String
    /// The vault's own Mac (its captures are never collected; they are already here).
    public var isLocal: Bool
    public var lastCollectedAt: Double?

    public init(deviceID: String, name: String, platform: String, isLocal: Bool, lastCollectedAt: Double?) {
        self.deviceID = deviceID
        self.name = name
        self.platform = platform
        self.isLocal = isLocal
        self.lastCollectedAt = lastCollectedAt
    }

    /// Not collected for longer than `TrainingCapture.staleCollectionSeconds` before `now`.
    public func isStale(now: Double) -> Bool {
        !isLocal && (lastCollectedAt.map { now - $0 > TrainingCapture.staleCollectionSeconds } ?? true)
    }
}

/// `reports/<daily|weekly>-<UTC day>.json`, rendered beside it as `.md`. Deleted at `expiresAt`
/// (the earliest expiry of anything it quotes), as soon as anything it quotes is forgotten or
/// expires, and once older than the window.
public struct TrainingReport: Codable, Equatable, Sendable {
    public static let schemaName = "afterword.training.report"

    public var schema = TrainingReport.schemaName
    public var v = 1
    public var kind: String
    public var generatedAt: Double
    public var periodStart: Double
    public var periodEnd: Double
    public var expiresAt: Double?
    public var sources: [TrainingSourceRef]
    public var groups: [String: TrainingReportGroup]
    public var typing: TrainingTypingSummary
    public var trend: [TrainingTrendPoint]
    public var misses: [TrainingReportMiss]
    public var probableMisses: [TrainingReportMiss]
    public var candidates: [TrainingCandidate]
    public var notes: [String]
    /// Every device the vault holds and when the hub last collected it (nil in older reports).
    public var devices: [TrainingReportDevice]? = nil
    /// `TrainingClipHealth.summary` for the period (nil in older reports): the nightly's one-line
    /// notification.
    public var summary: String? = nil
    /// Clips a listener heard blind, scored on what was audible (nil in older reports).
    public var listened: [TrainingListenedClip]? = nil

    public var fileStem: String {
        "\(kind)-\(TrainingCapture.dayFolderName(for: Date(timeIntervalSince1970: generatedAt)))"
    }
}

public enum TrainingReportBuilder {
    public static let maxMisses = 12
    public static let maxProbableMisses = 8
    public static let maxQuote = 240

    /// Counts per UTC capture day, for `trends.jsonl`.
    public static func trendPoints(
        dictations: [TrainingAnalyzedDictation],
        typing: [TrainingAnalyzedTyping],
        now: Date
    ) -> [TrainingTrendPoint] {
        var sources: [String: [String: TrainingReportGroup]] = [:]
        var typingByDay: [String: TrainingTypingSummary] = [:]
        for item in dictations {
            let day = TrainingCapture.dayFolderName(for: Date(timeIntervalSince1970: item.record.capturedAt))
            sources[day, default: [:]][item.record.source.rawValue, default: TrainingReportGroup()].add(item)
        }
        for item in typing {
            let day = TrainingCapture.dayFolderName(for: Date(timeIntervalSince1970: item.record.capturedAt))
            typingByDay[day, default: TrainingTypingSummary()].add(item.record)
        }
        return Set(sources.keys).union(typingByDay.keys).sorted().map { day in
            TrainingTrendPoint(
                day: day,
                updatedAt: now.timeIntervalSince1970,
                sources: sources[day] ?? [:],
                typing: typingByDay[day] ?? TrainingTypingSummary()
            )
        }
    }

    /// A report on what was captured in `period`. Proposals cover the whole window.
    public static func build(
        kind: String,
        now: Date,
        period: ClosedRange<Double>,
        dictations: [TrainingAnalyzedDictation],
        typing: [TrainingAnalyzedTyping],
        candidates: [TrainingCandidate],
        trend: [TrainingTrendPoint],
        expiry: (TrainingSourceRef) -> Double?,
        notes: [String],
        devices: [TrainingReportDevice] = []
    ) -> TrainingReport {
        let inPeriod = dictations.filter { period.contains($0.record.capturedAt) }
        var groups: [String: TrainingReportGroup] = [:]
        for item in inPeriod { groups[item.record.source.rawValue, default: TrainingReportGroup()].add(item) }
        var typingSummary = TrainingTypingSummary()
        for item in typing where period.contains(item.record.capturedAt) { typingSummary.add(item.record) }

        func quote(_ text: String) -> String {
            text.count > maxQuote ? String(text.prefix(maxQuote)) + "…" : text
        }
        func miss(_ item: TrainingAnalyzedDictation, _ span: TrainingAttributedSpan) -> TrainingReportMiss {
            TrainingReportMiss(
                ref: item.ref,
                source: item.record.source.rawValue,
                outcome: item.attribution.outcome.rawValue,
                engine: item.record.actualEngine,
                cleanupEngine: item.record.cleanupEngine,
                bucket: span.bucket.rawValue,
                produced: quote(span.produced),
                expected: quote(span.expected),
                evidence: span.evidence,
                words: span.words
            )
        }
        let misses = inPeriod
            .flatMap { item in item.attribution.inferred ? [] : item.attribution.spans.filter(\.bucket.isError).map { miss(item, $0) } }
            .sorted { ($0.words, $0.ref.capturedAt) > ($1.words, $1.ref.capturedAt) }
        let probable = inPeriod
            .flatMap { item in item.attribution.inferred ? item.attribution.spans.map { miss(item, $0) } : [] }
            .sorted { ($0.words, $0.ref.capturedAt) > ($1.words, $1.ref.capturedAt) }

        let listened = inPeriod.compactMap { item in item.listening.map { TrainingListenedClip.make(item, listening: $0) } }
            .sorted { ($0.ref.capturedAt, $0.ref.id) < ($1.ref.capturedAt, $1.ref.id) }

        let shownMisses = Array(misses.prefix(maxMisses))
        let shownProbable = Array(probable.prefix(maxProbableMisses))
        let sources = Set(shownMisses.map(\.ref) + shownProbable.map(\.ref) + candidates.flatMap(\.sources) + listened.map(\.ref))
            .sorted { ($0.capturedAt, $0.id) < ($1.capturedAt, $1.id) }
        let expiresAt = sources.compactMap(expiry).min()

        return TrainingReport(
            kind: kind,
            generatedAt: now.timeIntervalSince1970,
            periodStart: period.lowerBound,
            periodEnd: period.upperBound,
            expiresAt: expiresAt,
            sources: sources,
            groups: groups,
            typing: typingSummary,
            trend: trend,
            misses: shownMisses,
            probableMisses: shownProbable,
            candidates: candidates,
            notes: notes,
            devices: devices.isEmpty ? nil : devices,
            summary: TrainingClipHealth.summary(groups),
            listened: listened.isEmpty ? nil : listened
        )
    }

    // MARK: Markdown

    public static func markdown(_ report: TrainingReport) -> String {
        var lines: [String] = []
        let title = report.kind == "weekly" ? "Weekly" : "Daily"
        lines.append("# Afterword Training \(title) Report, \(stamp(report.generatedAt))")
        lines.append("")
        lines.append("Captured \(stamp(report.periodStart)) to \(stamp(report.periodEnd)) (UTC).")
        if let expiresAt = report.expiresAt {
            lines.append("This report quotes your dictations, so it will be deleted by \(stamp(expiresAt)), or sooner if any of them is forgotten.")
        }
        lines.append("Nothing here is applied automatically.")
        for note in report.notes { lines.append("- \(note)") }
        lines.append("")
        if let summary = report.summary {
            lines.append("**\(summary)**")
            lines.append("")
        }

        if let devices = report.devices, !devices.isEmpty {
            lines.append("## Devices")
            lines.append("")
            for device in devices.sorted(by: { ($0.isLocal ? 0 : 1, $0.name) < ($1.isLocal ? 0 : 1, $1.name) }) {
                let collected: String
                if device.isLocal {
                    collected = "this hub's own dictations"
                } else if let at = device.lastCollectedAt {
                    let hours = Int(((report.generatedAt - at) / 3_600).rounded(.down))
                    collected = "last collected \(stamp(at))" + (device.isStale(now: report.generatedAt) ? " (**not collected for \(hours) hours**)" : "")
                } else {
                    collected = "**never collected**"
                }
                lines.append("- \(device.name) (\(device.platform)): \(collected)")
            }
            lines.append("")
        }

        lines.append("## Summary")
        lines.append("")
        lines.append("| Source | Dictations | Edited | Kept | Undone | Re-dictated | No outcome | Error rate (reviewed) | ASR | Formatting / sound-alike | Cleanup | Reworded (excluded) |")
        lines.append("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
        for (source, group) in report.groups.sorted(by: { $0.key < $1.key }) {
            func words(_ buckets: [TrainingErrorBucket]) -> Int { buckets.reduce(0) { $0 + group.bucketWords[$1.rawValue, default: 0] } }
            lines.append("| \(sourceName(source)) | \(group.dictations) | \(group.outcomes["edited", default: 0]) | \(group.outcomes["unchanged", default: 0]) | \(group.outcomes["undone", default: 0]) | \(group.outcomes["redictated", default: 0]) | \(group.unknown) | \(percent(group.errorRate)) | \(words([.asrMiss])) | \(words([.formatting, .soundAlike])) | \(words([.cleanupOverEdit, .cleanupUnderEdit])) | \(words([.rewording])) |")
        }
        if report.groups.isEmpty { lines.append("| (no dictations) | 0 | | | | | | | | | | |") }
        lines.append("")
        lines.append("Mistake columns count words. The error rate covers only dictations whose outcome is known (edited or kept as typed); a dictation kept as typed that the Studio's engines agree was misheard counts its misheard words. Mac dictations have no outcome.")
        lines.append("")

        let health = report.groups.filter { group in
            [group.value.fellBack, group.value.noisy, group.value.incomplete, group.value.keptProbableMisses, group.value.gaps,
             group.value.microphones?["bluetooth"], group.value.hfpClips].contains { ($0 ?? 0) > 0 }
        }
        if !health.isEmpty {
            lines.append("## Clip Health")
            lines.append("")
            for (source, group) in health.sorted(by: { $0.key < $1.key }) {
                var parts: [String] = []
                if let fellBack = group.fellBack, fellBack > 0 {
                    let reasons = (group.fallbackReasons ?? [:]).sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map { "\($0.key) ×\($0.value)" }
                    let used = group.engines.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map { "\($0.key) ×\($0.value)" }
                    parts.append("\(fellBack) of \(group.dictations) didn't run on the chosen engine (\(reasons.joined(separator: ", "))); engines used: \(used.joined(separator: ", "))")
                }
                if let kept = group.keptProbableMisses, kept > 0 { parts.append("\(kept) kept as typed but probably misheard") }
                if let noisy = group.noisy, noisy > 0 { parts.append("\(noisy) noisy (noise floor above \(Int(TrainingClipHealth.noisyFloorDBFS)) dBFS)") }
                if let incomplete = group.incomplete, incomplete > 0 { parts.append("\(incomplete) captured short (dropped chunks or incomplete)") }
                if let gaps = group.gaps, gaps > 0 { parts.append("\(gaps) with audio lost mid-clip (digital silence inside the clip, or time the capture never recorded, whatever the chunk count says)") }
                if let microphones = group.microphones, !microphones.isEmpty {
                    let names = microphones.sorted { $0.key < $1.key }.map { "\($0.key == "bluetooth" ? "Bluetooth headset" : "built-in") ×\($0.value)" }
                    parts.append("microphone by its sound: \(names.joined(separator: ", "))")
                }
                if let hfp = group.hfpClips, hfp > 0 {
                    let low = group.hfpLowSNR ?? 0
                    var part = "\(hfp) on a headset call link (10.7 kHz cliff) with no audio lost; \(low) of them at low SNR "
                        + "(noise floor above \(Int(TrainingClipHealth.noisyFloorDBFS)) dBFS, speech \(Int(TrainingClipHealth.noisyMaxSNRDB)) dB or less over it), "
                        + "\(group.hfpLowSNRRejected ?? 0) of those undone or re-dictated"
                    let trial = ["on", "off"].compactMap { key in
                        group.voiceProcessing?[key].map { "\(key) ×\($0) (\(group.voiceProcessingRejected?[key] ?? 0) undone or re-dictated)" }
                    }
                    if !trial.isEmpty { part += "; voice processing requested on those call-link clips: \(trial.joined(separator: ", "))" }
                    parts.append(part)
                }
                lines.append("- \(sourceName(source)): \(parts.joined(separator: "; ")).")
            }
            lines.append("")
        }

        if let listened = report.listened, !listened.isEmpty {
            lines.append("## Listened (Blind)")
            lines.append("")
            lines.append("An agent listened to these clips before seeing any engine's text, your edits or what you remember. Engines are scored only on the words it heard for certain; uncertain words and inaudible stretches count for nothing.")
            lines.append("")
            var pooled: [String: TrainingAudibleScore] = [:]
            for clip in listened {
                for (engine, score) in clip.scores {
                    pooled[engine, default: TrainingAudibleScore(errors: 0, words: 0)].errors += score.errors
                    pooled[engine, default: TrainingAudibleScore(errors: 0, words: 0)].words += score.words
                }
            }
            let order = ["used", "inserted"] + pooled.keys.filter { $0 != "used" && $0 != "inserted" }.sorted()
            lines.append("| Engine | Errors / audible words | Word error rate (audible) |")
            lines.append("| --- | ---: | ---: |")
            for engine in order {
                guard let score = pooled[engine] else { continue }
                let name = engine == "used" ? "What ran (before cleanup)" : engine == "inserted" ? "What went in (after cleanup)" : engine
                lines.append("| \(name) | \(score.errors) / \(score.words) | \(percent(score.rate)) |")
            }
            let uncertain = listened.reduce(0) { $0 + $1.uncertainWords }
            let inaudible = listened.reduce(0) { $0 + $1.inaudibleStretches }
            let audible = listened.reduce(0) { $0 + $1.audibleWords }
            lines.append("")
            lines.append("Unscorable: \(uncertain) uncertain word\(uncertain == 1 ? "" : "s") and \(inaudible) inaudible stretch\(inaudible == 1 ? "" : "es"), against \(audible) words heard for certain.")
            lines.append("")
            for clip in listened {
                let scores = clip.scores.sorted { $0.key < $1.key }.map { "\($0.key) \(percent($0.value.rate))" }
                var line = "- \(sourceName(clip.source)) · \(clip.engine ?? "?") · \(stamp(clip.ref.capturedAt)) · \(clip.kinds.isEmpty ? "no trouble heard" : clip.kinds.joined(separator: ", "))"
                line += " · \(clip.audibleWords) audible words, \(clip.uncertainWords) uncertain, \(clip.inaudibleStretches) inaudible: \(scores.joined(separator: ", "))"
                if let gap = clip.gapSeconds { line += String(format: " · %.1f s of digital silence inside", gap) }
                if let cliff = clip.callBandDropDB { line += String(format: " · cliff %.1f dB", cliff) }
                if let snr = clip.snrDB { line += String(format: " · SNR %.1f dB", snr) }
                if let requested = clip.voiceProcessingRequested { line += " · voiceProcessing \(requested ? "on" : "off")" }
                if !clip.defects.isEmpty { line += " · heard: \(clip.defects.joined(separator: "; "))" }
                if let reason = clip.fallbackReason { line += " · fell back: \(reason)" }
                lines.append(line)
            }
            lines.append("")
        }

        let unknown = report.groups.filter { $0.value.unknown > 0 || $0.value.rejectedProbableMisses > 0 }
        if !unknown.isEmpty {
            lines.append("## No Outcome")
            lines.append("")
            for (source, group) in unknown.sorted(by: { $0.key < $1.key }) {
                lines.append("- \(sourceName(source)): \(group.unknown) without an outcome, \(group.probableMisses) of them probably misheard; \(group.rejectedProbableMisses) undone or re-dictated and probably misheard.")
            }
            lines.append("")
        }

        let rates = report.groups.filter { !$0.value.referenceErrorRate.isEmpty }
        if !rates.isEmpty {
            lines.append("## Engine Disagreement")
            lines.append("")
            lines.append("Word error rate of what was used against the Studio's own transcripts (not ground truth).")
            lines.append("")
            for (source, group) in rates.sorted(by: { $0.key < $1.key }) {
                let parts = group.referenceErrorRate.sorted { $0.key < $1.key }.map { "\($0.key) \(percent($0.value))" }
                let engines = group.engines.sorted { $0.value > $1.value }.map { "\($0.key) ×\($0.value)" }
                lines.append("- \(sourceName(source)) (used: \(engines.joined(separator: ", "))): \(parts.joined(separator: ", "))")
            }
            lines.append("")
        }

        if !report.typing.decisions.isEmpty || !report.typing.corrections.isEmpty {
            lines.append("## Typing")
            lines.append("")
            let corrections = report.typing.corrections.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
            let decisions = report.typing.decisions.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
            lines.append("- Corrections: \(corrections.isEmpty ? "none" : corrections.joined(separator: ", ")); autocorrect undo rate \(percent(report.typing.undoRate)).")
            lines.append("- Word decisions: \(decisions.isEmpty ? "none" : decisions.joined(separator: ", ")) (\"plain\" is every other word; \"sample\" was a 5% sample in older builds).")
            lines.append("")
        }

        if !report.trend.isEmpty {
            lines.append("## Trend")
            lines.append("")
            lines.append("| Day (UTC) | Keyboard dictations | Keyboard error rate | Warm Session dictations | Warm Session error rate | Mac dictations | Mac probably misheard | Autocorrections | Undone |")
            lines.append("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
            for point in report.trend.suffix(28) {
                let keyboard = point.sources[TrainingSource.iosKeyboard.rawValue] ?? TrainingReportGroup()
                let warm = point.sources[TrainingSource.iosWarmSession.rawValue] ?? TrainingReportGroup()
                let mac = point.sources[TrainingSource.macPushToTalk.rawValue] ?? TrainingReportGroup()
                lines.append("| \(point.day) | \(keyboard.dictations) | \(percent(keyboard.errorRate)) | \(warm.dictations) | \(percent(warm.errorRate)) | \(mac.dictations) | \(mac.probableMisses) | \(point.typing.corrections["autocorrect", default: 0]) | \(point.typing.corrections["autocorrect_undo", default: 0]) |")
            }
            lines.append("")
        }

        if !report.misses.isEmpty {
            lines.append("## Worst Misses")
            lines.append("")
            for miss in report.misses {
                lines.append("- **\(bucketName(miss.bucket))** · \(sourceName(miss.source)) · \(miss.engine ?? "?")\(miss.cleanupEngine.map { " + \($0)" } ?? "") · \(stamp(miss.ref.capturedAt))")
                lines.append("  went in “\(miss.produced)”, should have been “\(miss.expected)”\(miss.evidence.map { " (\($0))" } ?? "")")
                lines.append("  promote: `training-pull.py promote --id \(miss.ref.id)`")
            }
            lines.append("")
        }

        if !report.probableMisses.isEmpty {
            lines.append("## Probably Misheard (No Edit to Go By)")
            lines.append("")
            for miss in report.probableMisses {
                lines.append("- \(sourceName(miss.source)) · \(miss.engine ?? "?") · \(miss.outcome) · \(stamp(miss.ref.capturedAt))")
                lines.append("  heard “\(miss.produced)”; the Studio heard “\(miss.expected)” (\(miss.evidence ?? "reference"))")
            }
            lines.append("")
        }

        lines.append("## Proposals")
        lines.append("")
        if report.candidates.isEmpty {
            lines.append("None yet: proposals need edited dictations or undone autocorrections.")
        } else {
            lines.append("Scored against your edits, the dictations you kept as typed (must not change, unless probably misheard), the approved test cases, and the G2 bench's reference sentences (must not change). Nothing is applied.")
            lines.append("")
            lines.append("| Proposal | Seen | Fixes | Breaks | By suite |")
            lines.append("| --- | ---: | ---: | ---: | --- |")
            for candidate in report.candidates {
                let suites = candidate.suites.sorted { $0.key < $1.key }
                    .filter { $0.value.fixes > 0 || $0.value.breaks > 0 }
                    .map { "\($0.key) +\($0.value.fixes)/−\($0.value.breaks) of \($0.value.cases)" }
                let warning = candidate.commonWords ? " ⚠ ordinary words" : ""
                lines.append("| \(candidate.title.replacingOccurrences(of: "|", with: "\\|"))\(warning) | \(candidate.seen) | \(candidate.fixes) | \(candidate.breaks) | \(suites.isEmpty ? "no change" : suites.joined(separator: "; ")) |")
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private static func stamp(_ seconds: Double) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: seconds))
    }

    private static func percent(_ value: Double?) -> String {
        value.map { String(format: "%.1f%%", $0 * 100) } ?? "–"
    }

    private static func sourceName(_ source: String) -> String {
        switch source {
        case TrainingSource.iosKeyboard.rawValue: "iPhone keyboard"
        case TrainingSource.iosWarmSession.rawValue: "iPhone Warm Session"
        case TrainingSource.macPushToTalk.rawValue: "Mac push-to-talk"
        case TrainingSource.iosT3.rawValue: "T3 on iPhone"
        default: source
        }
    }

    private static func bucketName(_ bucket: String) -> String {
        switch TrainingErrorBucket(rawValue: bucket) {
        case .asrMiss: "ASR miss"
        case .formatting: "Formatting"
        case .soundAlike: "Sound-alike"
        case .cleanupOverEdit: "Cleanup over-edit"
        case .cleanupUnderEdit: "Cleanup under-edit"
        case .rewording: "Reworded"
        case nil: bucket
        }
    }
}

// MARK: - Vault

extension TrainingVault {
    public static let trendsFileName = "trends.jsonl"
    /// Days of trend lines kept (counts only).
    public static let trendRetentionDays = 730

    /// Every device's kept dictations inside the window (the vault's and the device's, whichever
    /// is shorter, and any purge).
    public func liveDictations(now: Date = Date()) -> [(deviceID: String, store: TrainingStore, item: TrainingStore.LiveDictation)] {
        let settings = settings()
        return deviceIDs().flatMap { id in
            let store = store(deviceID: id)
            return store.liveDictations(now: now, retentionDays: settings.retentionDays, purgeBefore: settings.purgeBefore)
                .map { (id, store, $0) }
        }
    }

    public func liveTyping(now: Date = Date()) -> [TrainingAnalyzedTyping] {
        let settings = settings()
        return deviceIDs().flatMap { id in
            store(deviceID: id).liveTyping(now: now, retentionDays: settings.retentionDays, purgeBefore: settings.purgeBefore)
                .map { TrainingAnalyzedTyping(deviceID: id, record: $0) }
        }
    }

    /// When a source expires (its device's window), or nil if it is no longer kept.
    public func expiry(of ref: TrainingSourceRef) -> Double? {
        let settings = settings()
        let days = store(deviceID: ref.deviceID).retentionDays(override: settings.retentionDays)
        return ref.capturedAt + Double(days) * 86_400
    }

    /// Writes a report and its Markdown, only if it hasn't expired and everything it quotes is
    /// still kept (checked again after writing). Returns the Markdown file, or nil when a source
    /// went away or the files couldn't be written.
    @discardableResult
    public func writeReport(_ report: TrainingReport, markdown: String, now: Date = Date()) -> URL? {
        var written: URL?
        withVaultLock {
            guard report.expiresAt.map({ $0 > now.timeIntervalSince1970 }) ?? true,
                  sourcesLive(report.sources, now: now) else { return }
            let folder = root.appendingPathComponent(Self.reportsFolderName, isDirectory: true)
            guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil,
                  let json = try? TrainingStore.encoder.encode(report) else { return }
            let jsonURL = folder.appendingPathComponent("\(report.fileStem).json")
            let mdURL = folder.appendingPathComponent("\(report.fileStem).md")
            // An earlier run's Markdown goes before the new manifest (cut short in between, the
            // old quotes would sit under a manifest that doesn't list them); then the manifest
            // first: a Markdown file without one is deleted by the next sweep.
            if FileManager.default.fileExists(atPath: mdURL.path) {
                guard (try? FileManager.default.removeItem(at: mdURL)) != nil else { return }
            }
            guard (try? json.write(to: jsonURL, options: .atomic)) != nil,
                  (try? Data(markdown.utf8).write(to: mdURL, options: .atomic)) != nil else {
                try? FileManager.default.removeItem(at: jsonURL)
                return
            }
            if sourcesLive(report.sources, now: now) {
                written = mdURL
            } else {
                try? FileManager.default.removeItem(at: jsonURL)
                try? FileManager.default.removeItem(at: mdURL)
            }
        }
        return written
    }

    /// Reports that may still be read, newest first: not expired, inside the window, and quoting
    /// only what is still kept (whether or not a sweep has run since).
    public func reports(now: Date = Date()) -> [TrainingReport] {
        let folder = root.appendingPathComponent(Self.reportsFolderName, isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let reports = names.filter { $0.hasSuffix(".json") }.compactMap { name in
            (try? Data(contentsOf: folder.appendingPathComponent(name))).flatMap { try? JSONDecoder().decode(TrainingReport.self, from: $0) }
        }
        guard !reports.isEmpty else { return [] }
        let settings = settings()
        let cutoff = TrainingCapture.cutoff(now: now, retentionDays: settings.retentionDays).timeIntervalSince1970
        let live = liveSourceKeys(now: now)
        return reports.filter { report in
            report.schema == TrainingReport.schemaName
                && report.expiresAt.map { $0 > now.timeIntervalSince1970 } ?? true
                && report.generatedAt > cutoff
                && report.generatedAt > (settings.purgeBefore ?? -.infinity)
                && report.sources.allSatisfy { live.contains(Self.sourceKey($0)) }
        }.sorted { $0.generatedAt > $1.generatedAt }
    }

    /// Every device folder, for a report's Devices section (names and collection times only).
    public func reportDevices(now: Date = Date()) -> [TrainingReportDevice] {
        deviceSummaries(now: now).map { summary in
            TrainingReportDevice(
                deviceID: summary.deviceID,
                name: summary.device?.name ?? "Device",
                platform: summary.device?.platform ?? "?",
                isLocal: summary.isLocal,
                lastCollectedAt: summary.summary.lastCollectedAt?.timeIntervalSince1970
            )
        }
    }

    public func trends() -> [TrainingTrendPoint] {
        let url = root.appendingPathComponent(Self.reportsFolderName, isDirectory: true).appendingPathComponent(Self.trendsFileName)
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(TrainingTrendPoint.self, from: Data($0)) }
            .sorted { $0.day < $1.day }
    }

    /// Updates the trend line of each day from `firstDay` on (days still fully inside the vault's
    /// window) with `points`, but only where a point counts at least as much as the day's line
    /// already does: counts outlive their sources, so a device's shorter window or a forgotten
    /// dictation never erases a day. Drops days past `trendRetentionDays`.
    public func updateTrends(_ points: [TrainingTrendPoint], fromDay firstDay: String, now: Date = Date()) {
        withVaultLock {
            let folder = root.appendingPathComponent(Self.reportsFolderName, isDirectory: true)
            guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return }
            let oldest = TrainingCapture.dayFolderName(for: now.addingTimeInterval(-Double(Self.trendRetentionDays) * 86_400))
            var byDay = Dictionary(trends().map { ($0.day, $0) }, uniquingKeysWith: { _, last in last })
            for point in points where point.day >= firstDay {
                if byDay[point.day].map({ point.recordCount >= $0.recordCount }) ?? true { byDay[point.day] = point }
            }
            let lines = byDay.values.filter { $0.day >= oldest }.sorted { $0.day < $1.day }
                .compactMap { try? TrainingStore.encoder.encode($0) }
            var data = Data()
            for line in lines { data.append(line); data.append(0x0A) }
            try? data.write(to: folder.appendingPathComponent(Self.trendsFileName), options: .atomic)
        }
    }

    /// Run with the vault locked, after the device folders are swept: deletes every report that
    /// has expired, quotes anything no longer kept, is older than the window, or has no readable
    /// manifest; anything else in `reports/` (but `trends.jsonl`) once older than the window.
    func sweepReports(now: Date, settings: TrainingVaultSettings) {
        let folder = root.appendingPathComponent(Self.reportsFolderName, isDirectory: true)
        let cutoff = TrainingCapture.cutoff(now: now, retentionDays: settings.retentionDays)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        guard !names.isEmpty else { return }
        let live = liveSourceKeys(now: now)
        for name in names where name != Self.trendsFileName {
            let url = folder.appendingPathComponent(name)
            let ext = (name as NSString).pathExtension
            guard ext == "json" || ext == "md" else {
                let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
                if modified.map({ $0 < cutoff }) ?? true { try? FileManager.default.removeItem(at: url) }
                continue
            }
            let stem = (name as NSString).deletingPathExtension
            let manifest = (try? Data(contentsOf: folder.appendingPathComponent("\(stem).json")))
                .flatMap { try? JSONDecoder().decode(ReportManifest.self, from: $0) }
            let keep = manifest.map { manifest in
                manifest.schema == TrainingReport.schemaName
                    && manifest.expiresAt.map { $0 > now.timeIntervalSince1970 } ?? true
                    && manifest.generatedAt > cutoff.timeIntervalSince1970
                    && manifest.generatedAt > (settings.purgeBefore ?? -.infinity)
                    && manifest.sources.allSatisfy { live.contains(Self.sourceKey($0)) }
            } ?? false
            if !keep { try? FileManager.default.removeItem(at: url) }
        }
    }

    private struct ReportManifest: Decodable {
        var schema: String
        var generatedAt: Double
        var expiresAt: Double?
        var sources: [TrainingSourceRef]
    }

    static func sourceKey(_ ref: TrainingSourceRef) -> String {
        "\(ref.kind.rawValue)/\(ref.deviceID)/\(ref.id)"
    }

    private func liveSourceKeys(now: Date) -> Set<String> {
        var keys = Set(liveDictations(now: now).map {
            Self.sourceKey(TrainingSourceRef(kind: .dictation, deviceID: $0.deviceID, id: $0.item.record.id, capturedAt: $0.item.record.capturedAt))
        })
        for item in liveTyping(now: now) {
            keys.insert(Self.sourceKey(TrainingSourceRef(kind: .typing, deviceID: item.deviceID, id: item.record.id, capturedAt: item.record.capturedAt)))
        }
        return keys
    }

    private func sourcesLive(_ sources: [TrainingSourceRef], now: Date) -> Bool {
        guard !sources.isEmpty else { return true }
        let live = liveSourceKeys(now: now)
        return sources.allSatisfy { live.contains(Self.sourceKey($0)) }
    }
}
#endif
