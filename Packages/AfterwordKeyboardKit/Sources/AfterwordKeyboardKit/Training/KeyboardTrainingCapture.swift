#if !AFTERWORD_DISTRIBUTION
import AfterwordCore
import UIKit

/// Seams a personal build's keyboard installs (`App/Keyboard/KeyboardTrainingCapture.swift`), so
/// the keys hand Training Capture what they see without knowing where it goes
/// (`docs/TRAINING_CAPTURE.md`). Unset, nothing is kept. Distribution builds don't compile any
/// of this (`AFTERWORD_DISTRIBUTION`).
@MainActor
public enum KeyboardTrainingHooks {
    /// Keeps one typing record. Called on the main thread; the receiver writes off it.
    public static var keepTyping: ((TrainingTypingRecord) -> Void)?
    /// Whether typing capture is on (enrolled, not paused, typing included).
    public static var isTypingCaptureOn: () -> Bool = { false }
    /// Whether a dictation in the current field would be kept: the recording panel shows it.
    public static var isDictationCaptureOn: () -> Bool = { false }
    /// The recording panel's tray was tapped: don't keep the dictation under way. Reset at
    /// each new dictation by whoever starts it.
    public static var skipsCurrentDictation = false
}

/// Turns the typing log's word decisions and corrections into training records: every
/// autocorrection, close call and near miss, and a 5 % sample of ordinary words, each with only
/// that word's own taps. Never the previous word, the text around it, or a keystroke stream;
/// nothing with digits or `@`, and nothing longer than a word or two.
@MainActor
final class TypingTrainingFilter {
    private let keep: (TrainingTypingRecord) -> Void
    var sampleRate = TrainingCapture.typingSampleRate
    var random: () -> Double = { Double.random(in: 0..<1) }
    var now: () -> Date = Date.init

    init(keep: @escaping (TrainingTypingRecord) -> Void) {
        self.keep = keep
    }

    /// One finished word (space, punctuation or a slash ended it).
    func wordDecision(
        typed: String,
        taps: [CGPoint]?,
        decision: TypingDecoder.Decision?,
        replacement: String?,
        source: String,
        typingLMState: String,
        layout: String?
    ) {
        guard Self.isKeepable(typed, words: 1) else { return }
        let reason: String
        if let replacement, replacement != typed {
            guard Self.isKeepable(replacement, words: 2) else { return }
            reason = "autocorrect"
        } else if decision.map({ !$0.readings.isEmpty }) == true {
            reason = "close"
        } else if decision.map({ !$0.nearMisses.isEmpty }) == true {
            reason = "nearMiss"
        } else if random() < sampleRate {
            reason = "sample"
        } else {
            return
        }
        var record = TrainingTypingRecord(capturedAt: now().timeIntervalSince1970, kind: "decision")
        record.reason = reason
        record.typed = typed
        record.replacement = replacement
        record.taps = taps.map { $0.map { [Self.round2($0.x), Self.round2($0.y)] } }
        record.source = source
        record.typingLM = typingLMState
        record.layout = layout
        if let decision {
            record.literalCost = Self.round2(decision.literalCost)
            let readings = decision.readings.prefix(3).filter { Self.isKeepable($0.text, words: 2) }
            record.readings = readings.isEmpty ? nil : readings.map { TrainingTypingReading(text: $0.text, cost: Self.round2($0.cost)) }
            let misses = decision.nearMisses.prefix(2).filter { Self.isKeepable($0.text, words: 1) }
            record.nearMisses = misses.isEmpty ? nil : misses.map { TrainingTypingReading(text: $0.text, cost: Self.round2($0.cost)) }
            record.neuralDelta = decision.neuralDiagnostic?.deltaLogProb.map(Self.round2)
        }
        keep(record)
    }

    /// One edit the keys made: autocorrections, their undos and suggestion picks are kept, with a
    /// whitelist of fields (never `deleted`/`inserted`/`revised`, which can hold the word before).
    func edit(_ op: String, _ fields: [TypingLogField], layout: String?) {
        let values = Dictionary(fields.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
        func string(_ key: String) -> String? {
            if case .string(let value) = values[key] { return value }
            return nil
        }
        func bool(_ key: String) -> Bool? {
            if case .bool(let value) = values[key] { return value }
            return nil
        }
        func number(_ key: String) -> Double? {
            switch values[key] {
            case .number(let value, _): return value.isFinite ? Self.round2(value) : nil
            case .int(let value): return Double(value)
            default: return nil
            }
        }
        let from: String?
        let to: String?
        switch op {
        case "autocorrect":
            from = string("from")
            to = string("to")
        case "autocorrect_undo":
            from = string("deleted")
            to = string("inserted")
        case "suggestion":
            from = string("deleted")
            to = string("text")
        default:
            return
        }
        guard let from, let to, Self.isKeepable(from, words: 2), Self.isKeepable(to, words: 2) else { return }
        var record = TrainingTypingRecord(capturedAt: now().timeIntervalSince1970, kind: "correction")
        record.op = op
        record.from = from
        record.to = to
        record.source = string("src")
        record.textReplacement = bool("textReplacement")
        record.split = bool("split")
        record.lenDiff = number("lenDiff").map { Int($0) }
        record.lmDelta = number("lmDelta") ?? number("lm_delta")
        record.posture = string("posture")
        record.isSplit = bool("isSplitLayout")
        record.layout = layout
        if case .int(let slot) = values["slot"] { record.slot = slot }
        if op == "suggestion", case .array(let items) = values["candidates"] {
            let texts: [String] = items.compactMap { item in
                guard case .object(let fields) = item,
                      case .string(let text)? = fields.first(where: { $0.key == "text" })?.value,
                      Self.isKeepable(text, words: 2) else { return nil }
                return text
            }
            record.candidates = texts.isEmpty ? nil : texts
        }
        keep(record)
    }

    /// A word (or, for a correction, at most `words` words) of plain letters: no digits, `@`,
    /// slashes or line breaks, and short.
    static func isKeepable(_ text: String, words: Int) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 24 * words else { return false }
        guard !trimmed.contains(where: { $0.isNumber || $0.isNewline || $0 == "@" || $0 == "/" || $0 == ":" }) else { return false }
        return trimmed.split(whereSeparator: \.isWhitespace).count <= words
    }

    private static func round2(_ value: CGFloat) -> Double { round2(Double(value)) }
    private static func round2(_ value: Double) -> Double { value.isFinite ? (value * 100).rounded() / 100 : 0 }
}

// MARK: - Dictation outcomes

/// What became of a dictation, read from the field's text: the text on either side of it when it
/// went in (kept in memory only, never written) brackets what it reads as now.
enum DictationOutcomeReading: Equatable {
    case unchanged
    /// Its span now reads differently, and the keys edited the field.
    case edited(String)
    /// Its span is gone.
    case deleted
    /// Can't tell: a selection, a bracket not found exactly once, or a span too unlike it.
    case ambiguous
}

enum DictationOutcomeClassifier {
    /// Characters of the field's text kept on each side of a dictation to find it again.
    static let anchorLength = 24

    struct Anchors: Equatable {
        var before: String
        var after: String

        init(before: String, after: String) {
            self.before = String(before.suffix(DictationOutcomeClassifier.anchorLength))
            self.after = String(after.prefix(DictationOutcomeClassifier.anchorLength))
        }
    }

    static func read(
        inserted: String,
        anchors: Anchors,
        before: String,
        after: String,
        selected: String?,
        sawKeyboardEdit: Bool
    ) -> DictationOutcomeReading {
        if let selected, !selected.isEmpty { return .ambiguous }
        let window = before + after
        guard let start = uniqueEnd(of: anchors.before, in: window, from: window.startIndex) else { return .ambiguous }
        let end: String.Index
        if anchors.after.isEmpty {
            end = window.endIndex
        } else {
            guard let range = uniqueRange(of: anchors.after, in: window, from: start) else { return .ambiguous }
            end = range.lowerBound
        }
        let span = String(window[start..<end])
        if span.isEmpty { return .deleted }
        // Still there, whole: more typed next to it isn't an edit of it.
        if span.contains(inserted) { return .unchanged }
        guard sawKeyboardEdit, span.count <= inserted.count * 3 / 2 + 20 else { return .ambiguous }
        return .edited(span)
    }

    /// The end of `anchor`'s only occurrence in `window` (an empty anchor is the window's start).
    private static func uniqueEnd(of anchor: String, in window: String, from: String.Index) -> String.Index? {
        guard !anchor.isEmpty else { return from }
        return uniqueRange(of: anchor, in: window, from: from)?.upperBound
    }

    private static func uniqueRange(of needle: String, in window: String, from: String.Index) -> Range<String.Index>? {
        guard let first = window.range(of: needle, range: from..<window.endIndex) else { return nil }
        let next = window.index(after: first.lowerBound)
        if next < window.endIndex, window.range(of: needle, range: next..<window.endIndex) != nil { return nil }
        return first
    }
}

/// Follows the dictation the keyboard just typed until the next dictation, Return, another
/// field, or the keyboard hiding, then reports what became of it. Only text the keys can see is
/// read; anything not read, or ambiguous, is `unknown`.
@MainActor
final class DictationOutcomeTracker {
    struct Tracked {
        var id: String
        var capturedAt: Double
        var inserted: String
        var anchors: DictationOutcomeClassifier.Anchors
        var document: UUID?
        var keyboardEdits = 0
        /// Nil until the field has been read with the dictation in it.
        var reading: DictationOutcomeReading?
        var undone = false
        /// Another dictation went in after it: the field is no longer read for this one, so
        /// nothing of the next (kept or not) can show up in its outcome.
        var frozen = false
    }

    /// A dictation undone or deleted this soon before the next one in the same field was re-dictated.
    static let redictationWindow: TimeInterval = 120

    private(set) var current: Tracked?
    private let report: (TrainingOutcomeRecord) -> Void
    var now: () -> Date = Date.init

    init(report: @escaping (TrainingOutcomeRecord) -> Void) {
        self.report = report
    }

    /// Starts following a dictation that just went in between `before` and `after`. The one
    /// followed until now is finished first (`next-dictation`), as `redictated` when it was
    /// undone or deleted just before, in the same field.
    func track(id: String, capturedAt: Double, inserted: String, before: String, after: String, document: UUID?) {
        if let previous = current {
            let outcome = outcome(for: previous, trigger: "next-dictation")
            if previous.document != nil, previous.document == document, outcome.outcome == .undone,
               outcome.observedAt - previous.capturedAt <= Self.redictationWindow {
                var redictated = outcome
                redictated.outcome = .redictated
                redictated.redictatedBy = id
                report(redictated)
            } else {
                report(outcome)
            }
            current = nil
        }
        current = Tracked(
            id: id,
            capturedAt: capturedAt,
            inserted: inserted,
            anchors: .init(before: before, after: after),
            document: document
        )
    }

    /// Another dictation is going in: what this one reads as now is final.
    func freeze() {
        current?.frozen = true
    }

    /// The field stopped qualifying for capture (its traits changed): reported as `unknown`,
    /// with nothing read from it.
    func abandon(trigger: String) {
        guard current != nil else { return }
        current?.reading = nil
        current?.undone = false
        finish(trigger: trigger)
    }

    /// Stops following a dictation (it isn't kept), reporting nothing.
    func stopTracking(id: String) {
        if current?.id == id { current = nil }
    }

    /// The keys typed, deleted or pasted something.
    func noteKeyboardEdit(before: String, after: String, selected: String?, document: UUID?) {
        guard current?.frozen == false else { return }
        current?.keyboardEdits += 1
        observe(before: before, after: after, selected: selected, document: document, byKeys: true)
    }

    /// The Undo dictation chip took it back.
    func noteUndo() {
        current?.undone = true
    }

    /// The field's text around the cursor, as it reads now. Another field's text is ignored. When
    /// the app (not the keys) empties the field, as sending a message does, what it read as last
    /// stands and it is reported (`cleared`).
    func observe(before: String, after: String, selected: String?, document: UUID?, byKeys: Bool = false) {
        guard var tracked = current, !tracked.undone, !tracked.frozen, document == tracked.document else { return }
        if !byKeys, before.isEmpty, after.isEmpty, selected?.isEmpty ?? true {
            finish(trigger: "cleared")
            return
        }
        tracked.reading = DictationOutcomeClassifier.read(
            inserted: tracked.inserted,
            anchors: tracked.anchors,
            before: before,
            after: after,
            selected: selected,
            sawKeyboardEdit: tracked.keyboardEdits > 0
        )
        current = tracked
    }

    /// Reports the dictation followed now (`return`, `document`, `hide`) and stops.
    func finish(trigger: String) {
        guard let tracked = current else { return }
        current = nil
        report(outcome(for: tracked, trigger: trigger))
    }

    private func outcome(for tracked: Tracked, trigger: String) -> TrainingOutcomeRecord {
        var record = TrainingOutcomeRecord(id: tracked.id, capturedAt: tracked.capturedAt, observedAt: now().timeIntervalSince1970, outcome: .unknown)
        record.trigger = trigger
        record.keyboardEdits = tracked.keyboardEdits
        if tracked.undone {
            record.outcome = .undone
            record.method = "undo"
            return record
        }
        switch tracked.reading {
        case .unchanged?:
            record.outcome = .unchanged
        case .edited(let text)?:
            record.outcome = .edited
            record.finalText = text
        case .deleted?:
            record.outcome = .undone
            record.method = "deleted"
        case .ambiguous?, nil:
            record.outcome = .unknown
        }
        return record
    }
}
#endif
