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
    /// Keeps one finished stretch of keystrokes. Called on the main thread.
    public static var keepKeystrokes: ((TrainingKeystrokeRecord) -> Void)?
    /// Whether typing capture is on (enrolled, not paused, typing included).
    public static var isTypingCaptureOn: () -> Bool = { false }
    /// Whether a dictation in the current field would be kept: the recording panel shows it.
    public static var isDictationCaptureOn: () -> Bool = { false }
    /// The recording panel's tray was tapped: don't keep the dictation under way. Reset at
    /// each new dictation by whoever starts it.
    public static var skipsCurrentDictation = false

    /// The keyboard is going away: the stretch of keystrokes under way is finished and handed
    /// to `keepKeystrokes` (with what its autocorrections became) before the caller writes.
    public static func keyboardWillHide() {
        TypingLogger.shared.keyboardWillHide()
    }

    /// `CFBundleShortVersionString (CFBundleVersion)` of the running keyboard.
    static let build: String? = {
        let info = Bundle.main.infoDictionary
        guard let version = info?["CFBundleShortVersionString"] as? String else { return nil }
        return (info?["CFBundleVersion"] as? String).map { "\(version) (\($0))" } ?? version
    }()
}

/// Turns the typing log's word decisions and corrections into training records (owner builds,
/// DEC-22): every word's decision with the word before it, the text the typing model read and
/// what the strip showed; every autocorrection, undo, strip pick and retype; and, when the field
/// is sent, left or hidden, which autocorrections were still there (`autocorrect_kept`).
/// Nothing is filtered.
@MainActor
final class TypingTrainingFilter {
    private let keep: (TrainingTypingRecord) -> Void
    var sampleRate = TrainingCapture.typingSampleRate
    var random: () -> Double = { Double.random(in: 0..<1) }
    var now: () -> Date = Date.init
    /// The field's text around the cursor now.
    var fieldText: () -> TrainingFieldText = { TrainingFieldText() }
    var build: String? = KeyboardTrainingHooks.build

    /// An autocorrection made in this field, not yet undone, and how often its word was in the
    /// field just before it went in.
    private struct Pending {
        var from: String
        var to: String
        var countBefore: Int
        var layout: String?
        var segment: String?
    }
    private var pending: [Pending] = []
    /// Autocorrections made lately (`to` → `from`), to tell a retype of one.
    private var recent: [(from: String, to: String)] = []
    /// The word Backspace began erasing, until the next word is finished.
    private var erased: String?

    init(keep: @escaping (TrainingTypingRecord) -> Void) {
        self.keep = keep
    }

    /// One finished word (space, punctuation or a slash ended it).
    func wordDecision(
        typed: String,
        previous: String? = nil,
        taps: [CGPoint]?,
        decision: TypingDecoder.Decision?,
        replacement: String?,
        source: String,
        typingLMState: String,
        layout: String?,
        strip: [String] = [],
        segment: String? = nil
    ) {
        guard !typed.isEmpty else { return }
        let reason: String
        if let replacement, replacement != typed {
            reason = "autocorrect"
        } else if decision.map({ !$0.readings.isEmpty }) == true {
            reason = "close"
        } else if decision.map({ !$0.nearMisses.isEmpty }) == true {
            reason = "nearMiss"
        } else if random() < sampleRate {
            reason = "plain"
        } else {
            return
        }
        var record = makeRecord(kind: "decision", layout: layout, segment: segment)
        record.reason = reason
        record.typed = typed
        record.replacement = replacement
        record.previous = previous
        record.context = fieldText().before.map { String($0.suffix(TrainingCapture.typingContextLimit)) }
        record.strip = strip.isEmpty ? nil : strip
        record.taps = taps.map { $0.map { [Self.round2($0.x), Self.round2($0.y)] } }
        record.source = source
        record.typingLM = typingLMState
        if let decision {
            record.literalCost = Self.round2(decision.literalCost)
            let readings = decision.readings.prefix(5)
            record.readings = readings.isEmpty ? nil : readings.map { TrainingTypingReading(text: $0.text, cost: Self.round2($0.cost)) }
            let misses = decision.nearMisses.prefix(5)
            record.nearMisses = misses.isEmpty ? nil : misses.map { TrainingTypingReading(text: $0.text, cost: Self.round2($0.cost)) }
            record.neuralDelta = decision.neuralDiagnostic?.deltaLogProb.map(Self.round2)
        }
        keep(record)
    }

    /// One edit the keys made: autocorrections, their undos, hand fixes, strip picks and kept
    /// typed words, with the words on both sides.
    func edit(_ op: String, _ fields: [TypingLogField], layout: String?, segment: String? = nil) {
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
        if op == "autocorrect" {
            // A retroactive repair names the word before in `revised` ([from, to]); the word just
            // finished is `from` → `to`, often unchanged. Each word that changed is one record.
            var pairs: [(String, String, String?)] = []
            if case .array(let revised) = values["revised"], revised.count == 2,
               case .string(let wrong) = revised[0], case .string(let right) = revised[1], wrong != right {
                pairs.append((wrong, right, "retroactive"))
            }
            if let from = string("from"), let to = string("to"), from != to,
               !pairs.contains(where: { $0.0 == from && $0.1 == to }) {
                pairs.append((from, to, nil))
            }
            for (from, to, source) in pairs {
                keepCorrection(op, from: from, to: to, source: source, values: values, layout: layout, segment: segment)
            }
            return
        }
        let from: String?
        let to: String?
        switch op {
        case "autocorrect_undo", "autocorrect_handfix":
            from = string("deleted")
            to = string("inserted")
        case "suggestion":
            from = string("deleted")
            to = string("text")
        case "kept_typed":
            from = string("text")
            to = string("text")
        default:
            return
        }
        guard let from, let to else { return }
        keepCorrection(op, from: from, to: to, source: nil, values: values, layout: layout, segment: segment)
    }

    private func keepCorrection(
        _ op: String, from: String, to: String, source: String?,
        values: [String: TypingLogValue], layout: String?, segment: String?
    ) {
        guard !from.isEmpty, !to.isEmpty else { return }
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
        var record = makeRecord(kind: "correction", layout: layout, segment: segment)
        record.op = op
        record.from = from
        record.to = to
        record.original = string("original")
        record.source = source ?? string("src") ?? string("revertedVia")
        record.textReplacement = bool("textReplacement")
        record.split = bool("split")
        record.lenDiff = number("lenDiff").map { Int($0) }
        record.lmDelta = number("lmDelta") ?? number("lm_delta")
        record.posture = string("posture")
        record.isSplit = bool("isSplitLayout")
        if case .int(let slot) = values["slot"] { record.slot = slot }
        if case .array(let items) = values["candidates"] {
            let texts: [String] = items.compactMap { item in
                guard case .object(let fields) = item,
                      case .string(let text)? = fields.first(where: { $0.key == "text" })?.value else { return nil }
                return text
            }
            record.candidates = texts.isEmpty ? nil : texts
        }
        keep(record)
        switch op {
        case "autocorrect":
            let text = fieldText()
            pending.append(Pending(from: from, to: to, countBefore: Self.occurrences(of: to, in: text), layout: layout, segment: segment))
            recent.append((from, to))
            if recent.count > 16 { recent.removeFirst(recent.count - 16) }
        case "autocorrect_undo", "autocorrect_handfix":
            // Undone or erased: no longer one to confirm.
            if let index = pending.lastIndex(where: { Self.normalized($0.to) == Self.normalized(from) }) { pending.remove(at: index) }
        default:
            break
        }
    }

    /// Backspace is about to erase part of `word`.
    func willErase(word: String?) {
        guard erased == nil, let word, !word.isEmpty else { return }
        erased = word
    }

    /// A word was finished: one erased since the last word and now typed differently is kept as
    /// `retyped` (with what was typed before, when the erased word was an autocorrection).
    func didFinish(word: String?, layout: String?, segment: String?) {
        defer { erased = nil }
        guard let erased, let word, !word.isEmpty, erased.lowercased() != word.lowercased() else { return }
        var record = makeRecord(kind: "correction", layout: layout, segment: segment)
        record.op = "retyped"
        record.from = erased
        record.to = word
        // Whether the erased autocorrection still stands is read from the field when it's left
        // (its undo or hand fix, logged next, takes it off `pending`).
        if let index = recent.lastIndex(where: { Self.normalized($0.to) == Self.normalized(erased) }) {
            record.original = recent[index].from
        }
        keep(record)
    }

    /// The keys moved to another field: a word being erased here isn't retyped there.
    func fieldWillChange() {
        erased = nil
    }

    /// The field was sent, left or hidden, last reading `text`: each autocorrection made in it
    /// whose word is there once more than just before it went in is kept as `autocorrect_kept`.
    func fieldLeft(text: TrainingFieldText?) {
        defer { pending.removeAll() }
        guard let text, !pending.isEmpty else { return }
        var counts: [String: Int] = [:]
        for item in pending {
            // A later autocorrection to the same word counted the earlier one in `countBefore`.
            let count = counts[item.to] ?? Self.occurrences(of: item.to, in: text)
            counts[item.to] = count
            guard count > item.countBefore else { continue }
            var record = makeRecord(kind: "correction", layout: item.layout, segment: item.segment)
            record.op = "autocorrect_kept"
            record.from = item.from
            record.to = item.to
            keep(record)
        }
    }

    private func makeRecord(kind: String, layout: String?, segment: String?) -> TrainingTypingRecord {
        var record = TrainingTypingRecord(capturedAt: now().timeIntervalSince1970, kind: kind)
        record.layout = layout
        record.build = build
        record.segment = segment
        return record
    }

    /// How often `word` appears in the field as a whole word (no letter or digit on either
    /// side), ignoring case.
    static func occurrences(of word: String, in text: TrainingFieldText) -> Int {
        let haystack = normalized((text.before ?? "") + (text.selected ?? "") + (text.after ?? ""))
        let needle = normalized(word)
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var searchStart = haystack.startIndex
        while let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            let beforeOK = range.lowerBound == haystack.startIndex
                || !Self.isWordCharacter(haystack[haystack.index(before: range.lowerBound)])
            let afterOK = range.upperBound == haystack.endIndex || !Self.isWordCharacter(haystack[range.upperBound])
            if beforeOK && afterOK { count += 1 }
            searchStart = haystack.index(after: range.lowerBound)
        }
        return count
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    /// Lowercased, with smart quotes and apostrophes made plain: the keys write "don’t" for an
    /// autocorrection logged as "don't".
    static func normalized(_ text: String) -> String {
        String(text.lowercased().map { character -> Character in
            switch character {
            case "\u{2018}", "\u{2019}", "\u{02BC}": "'"
            case "\u{201C}", "\u{201D}": "\""
            default: character
            }
        })
    }

    private static func round2(_ value: CGFloat) -> Double { round2(Double(value)) }
    private static func round2(_ value: Double) -> Double { value.isFinite ? (value * 100).rounded() / 100 : 0 }
}

/// Keeps every event the typing log sees, in stretches of one field's typing (owner builds,
/// DEC-22): the key map, each touch, every edit, what the strip showed, each word's decision
/// (with the text before the cursor), and the field's text when the stretch began, whenever it
/// changed, and as it was last seen. A stretch ends at Return, another field, the keyboard
/// hiding, `idleSeconds` without an event, or `maxEvents` / `maxSeconds`.
@MainActor
final class TypingKeystrokeRecorder {
    struct Field: Equatable {
        var traits: [String: TrainingJSONValue]
        var document: String?
    }

    /// Events that start a stretch when none is under way.
    static let startingKinds: Set<String> = ["touch", "edit", "word_decision", "ui"]
    static let idleSeconds: TimeInterval = 30
    static let maxEvents = 1_500
    static let maxSeconds: TimeInterval = 180
    /// Characters of the field's text kept before / after the cursor at a stretch's start and end.
    static let textLimit = 4_000
    /// … and with each change seen within it, and each word decision.
    static let snapshotLimit = 600

    private struct Segment {
        var id: String
        var capturedAt: Double
        var uptime: TimeInterval
        var lastUptime: TimeInterval
        var field: Field?
        var start: TrainingFieldText
        var events: [TrainingJSONValue]
    }

    private let keep: (TrainingKeystrokeRecord) -> Void
    var now: () -> Date = Date.init
    var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var fieldText: () -> TrainingFieldText = { TrainingFieldText() }
    var build: String? = KeyboardTrainingHooks.build
    /// The field the keys type in now.
    var field: Field?
    /// The field was sent, left or hidden, last reading this (`TypingTrainingFilter.fieldLeft`).
    var onLeft: ((TrainingFieldText?) -> Void)?

    let session = UUID().uuidString
    private var nextSegment = 0
    private var current: Segment?
    private var layoutEvent: [String: TrainingJSONValue]?
    private var geometryEvent: [String: TrainingJSONValue]?
    /// The field's text as last seen.
    private var lastSeen: TrainingFieldText?

    init(keep: @escaping (TrainingKeystrokeRecord) -> Void) {
        self.keep = keep
    }

    /// The stretch under way, if any.
    var segmentID: String? { current?.id }

    /// One event from the typing log.
    func record(_ event: [String: Any]) {
        let time = uptime()
        if let segment = current {
            if time - segment.lastUptime >= Self.idleSeconds {
                finish("idle", refresh: true)
            } else if segment.events.count >= Self.maxEvents || time - segment.uptime >= Self.maxSeconds {
                finish("length", refresh: true)
            }
        }
        guard case .object(var fields) = TrainingJSONValue(any: event) else { return }
        let kind = fields["kind"]?.string
        if kind == "layout" { layoutEvent = fields }
        if kind == "geometry" { geometryEvent = fields }
        if current == nil {
            // Only typing starts a stretch: a field shown, or its strip filling in, doesn't.
            guard let kind, Self.startingKinds.contains(kind) else { return }
            begin(at: time, with: kind)
        }
        fields["dt"] = .number(((time - (current?.uptime ?? time)) * 1_000).rounded())
        if kind == "word_decision", let before = fieldText().before {
            fields["ctx"] = .string(String(before.suffix(Self.snapshotLimit)))
        }
        current?.events.append(.object(fields))
        current?.lastUptime = time
        guard kind == "edit" || kind == "word_decision" else { return }
        if kind == "edit", fields["op"]?.string == "return" {
            // Logged as Return goes in: the field now is what was sent (the app may clear it next).
            finish("return", refresh: true)
            onLeft?(lastSeen)
            return
        }
        lastSeen = fieldText()
    }

    /// The keys' own edit just went into the field: what it reads now is what they left (some
    /// edits are logged before they're made). Nothing is added to the stretch.
    func ownEditApplied() {
        lastSeen = fieldText()
    }

    /// The field's text may have changed (the app, or the keys' own edit): a stretch under way
    /// notes it when it differs from what was last seen.
    func fieldTextDidChange() {
        let text = fieldText()
        guard text != lastSeen else { return }
        lastSeen = text
        guard current != nil else { return }
        let time = uptime()
        var fields: [String: TrainingJSONValue] = [
            "kind": .string("text"),
            "dt": .number(((time - (current?.uptime ?? time)) * 1_000).rounded()),
        ]
        fields["before"] = text.before.map { .string(String($0.suffix(Self.snapshotLimit))) }
        fields["after"] = text.after.map { .string(String($0.prefix(Self.snapshotLimit))) }
        fields["selected"] = text.selected.map { .string(String($0.prefix(Self.snapshotLimit))) }
        current?.events.append(.object(fields))
    }

    /// Ends the stretch under way: `field` (another field, or capture turned off) and `hide`
    /// also finish the field for the autocorrections made in it.
    func end(_ reason: String) {
        finish(reason, refresh: reason == "hide")
        if reason == "field" || reason == "hide" {
            onLeft?(lastSeen)
        }
        if reason == "field" { lastSeen = nil }
    }

    private func begin(at time: TimeInterval, with kind: String?) {
        var events: [TrainingJSONValue] = []
        // Each stretch replays on its own: the latest key map and geometry go first.
        if kind != "layout", var layout = layoutEvent {
            layout["dt"] = .number(0)
            layout["repeated"] = .bool(true)
            events.append(.object(layout))
        }
        if kind != "geometry", var geometry = geometryEvent {
            geometry["dt"] = .number(0)
            geometry["repeated"] = .bool(true)
            events.append(.object(geometry))
        }
        let start = fieldText()
        lastSeen = start
        current = Segment(
            id: UUID().uuidString, capturedAt: now().timeIntervalSince1970, uptime: time, lastUptime: time,
            field: field, start: Self.clipped(start, limit: Self.textLimit), events: events
        )
    }

    private func finish(_ reason: String, refresh: Bool) {
        guard let segment = current else { return }
        current = nil
        if refresh { lastSeen = fieldText() }
        var record = TrainingKeystrokeRecord(
            id: segment.id,
            capturedAt: segment.capturedAt,
            endedAt: segment.capturedAt + max(0, segment.lastUptime - segment.uptime),
            session: session,
            segment: nextSegment,
            endedBy: reason,
            events: segment.events
        )
        nextSegment += 1
        record.build = build
        record.field = segment.field?.traits
        record.document = segment.field?.document
        record.start = segment.start
        record.end = lastSeen.map { Self.clipped($0, limit: Self.textLimit) }
        record.uptime = (segment.uptime * 1_000).rounded() / 1_000
        keep(record)
    }

    private static func clipped(_ text: TrainingFieldText, limit: Int) -> TrainingFieldText {
        TrainingFieldText(
            before: text.before.map { String($0.suffix(limit)) },
            after: text.after.map { String($0.prefix(limit)) },
            selected: text.selected.map { String($0.prefix(limit)) }
        )
    }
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

    /// The Undo dictation chip took it back (or, once this one is frozen, the one after it).
    func noteUndo() {
        guard current?.frozen == false else { return }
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
