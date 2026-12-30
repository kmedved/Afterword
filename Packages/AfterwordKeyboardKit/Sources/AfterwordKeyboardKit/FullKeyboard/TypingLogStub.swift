import UIKit
import AfterwordCore

// Afterword local opt-in diagnostic logger implementing Hex's exact `TypingLogger` API so all
// upstream call sites compile unchanged. When opt-in `KeyboardDiagnosticCapture` is OFF — or
// inside any secure, credential, OTP, card, address, or literal field — `engine.typingLog` is
// `nil`, so Swift optional chaining skips building all arguments with zero CPU/RAM overhead.

indirect enum TypingLogValue: Equatable, Sendable {
    case int(Int)
    case number(Double, places: Int)
    case string(String)
    case bool(Bool)
    case null
    case array([TypingLogValue])
    case object([TypingLogField])

    static func ms(_ value: Double) -> TypingLogValue { .number(value, places: 3) }
    static func text(_ value: String?) -> TypingLogValue { value.map(TypingLogValue.string) ?? .null }
    static func strings(_ values: [String]) -> TypingLogValue { .array(values.map(TypingLogValue.string)) }

    var jsonObject: Any {
        switch self {
        case .int(let v): return v
        case .number(let v, let places):
            guard v.isFinite else { return NSNull() }
            let scale = pow(10.0, Double(places))
            return (v * scale).rounded() / scale
        case .string(let s): return s
        case .bool(let b): return b
        case .null: return NSNull()
        case .array(let arr): return arr.map(\.jsonObject)
        case .object(let fields):
            var dict: [String: Any] = [:]
            for f in fields { dict[f.key] = f.value.jsonObject }
            return dict
        }
    }
}

struct TypingLogField: Equatable, Sendable {
    let key: String
    let value: TypingLogValue

    init(_ key: String, _ value: TypingLogValue) {
        self.key = key
        self.value = value
    }
}

enum TypingLogTouchPhase: String, Sendable {
    case began, moved, ended, cancelled
}

@MainActor
final class TypingLogger {
    static let shared = TypingLogger(store: .shared)

    private let store: KeyboardDiagnosticCapture
    /// Whether events go to the opt-in diagnostics files (set per field by `syncDiagnosticLogging`).
    var writesDiagnostics = true
    #if !AFTERWORD_DISTRIBUTION
    /// Personal builds' Training Capture: every word decision and correction
    /// (`TypingTrainingFilter`) and every event in stretches of keystrokes
    /// (`TypingKeystrokeRecorder`), in every field (DEC-22). Set by `syncDiagnosticLogging`.
    var training: TypingTrainingFilter?
    var keystrokes: TypingKeystrokeRecorder?
    #endif
    private var lastGeometryKey: String?
    private var lastLayoutKey: String?
    private var pendingGeometry: (size: CGSize, safeArea: UIEdgeInsets)?
    /// What the strip showed last, for the word decision that follows.
    private var lastStrip: [String] = []

    /// Whether anything wants events: the diagnostics files or the keystroke recorder.
    private var isRecording: Bool {
        #if !AFTERWORD_DISTRIBUTION
        if keystrokes != nil { return true }
        #endif
        return writesDiagnostics
    }

    /// Hands one event to the keystroke recorder and the diagnostics files, as each wants it.
    private func emit(_ event: [String: Any], flushNow: Bool = false) {
        #if !AFTERWORD_DISTRIBUTION
        keystrokes?.record(event)
        #endif
        if writesDiagnostics { store.appendTypingEvent(event, flushNow: flushNow) }
    }

    init(store: KeyboardDiagnosticCapture) {
        self.store = store
    }

    func keyboardState(layout: KeyboardLayout, shift: ShiftStateMachine, cause: String) {
        let key = "\(layout.width)x\(layout.totalHeight)-\(layout.posture)-\(layout.isSplit)-\(layout.layer)-\(layout.orientation)"
        guard key != lastLayoutKey || cause == "field" else { return }
        lastLayoutKey = key
        guard isRecording else { return }
        let keyMap: [[String: Any]] = layout.keys.compactMap { k -> [String: Any]? in
            let id = Self.keyID(k.kind)
            guard !id.isEmpty else { return nil }
            var item: [String: Any] = [
                "k": id,
                "r": k.row,
                "f": Self.roundRect(k.frame),
                "h": Self.roundRect(k.hitFrame),
            ]
            if let gap = k.gapHitFrame { item["g"] = Self.roundRect(gap) }
            return item
        }
        emit([
            "kind": "layout",
            "cause": cause,
            "width": Self.round2(layout.width),
            "height": Self.round2(layout.totalHeight),
            "posture": "\(layout.posture)",
            "orientation": "\(layout.orientation)",
            "split": layout.isSplit,
            "layer": "\(layout.layer)",
            "rowGap": Self.round2(layout.metrics.rowGap),
            "keyHeight": Self.round2(layout.metrics.keyHeight),
            "shift": "\(shift.state)",
            "keys": keyMap,
        ])
    }

    func viewGeometry(size: CGSize, safeArea: UIEdgeInsets) {
        pendingGeometry = (size, safeArea)
    }

    func commitGeometry() {
        guard isRecording else { return }
        guard let g = pendingGeometry else { return }
        pendingGeometry = nil
        let key = "\(Self.round2(g.size.width))x\(Self.round2(g.size.height))-\(Self.round2(g.safeArea.bottom))"
        guard key != lastGeometryKey else { return }
        lastGeometryKey = key
        emit([
            "kind": "geometry",
            "w": Self.round2(g.size.width),
            "h": Self.round2(g.size.height),
            "safe": [Self.round2(g.safeArea.top), Self.round2(g.safeArea.left), Self.round2(g.safeArea.bottom), Self.round2(g.safeArea.right)],
        ])
    }

    func touch(_ phase: TypingLogTouchPhase, id: Int, sample: KeyTouchSample, key: KeyboardKey?, under: KeyboardKey? = nil) {
        guard isRecording else { return }
        var event: [String: Any] = [
            "kind": "touch",
            "phase": phase.rawValue,
            "id": id,
            "t": Self.round3(sample.timestamp),
            "x": Self.round2(sample.point.x),
            "y": Self.round2(sample.point.y),
        ]
        if sample.majorRadius > 0 { event["rad"] = Self.round2(sample.majorRadius) }
        if let key {
            event["key"] = Self.keyID(key.kind)
            event["row"] = key.row
            event["dx"] = Self.round2(sample.point.x - key.frame.midX)
            event["dy"] = Self.round2(sample.point.y - key.frame.midY)
        }
        if let under {
            let underID = Self.keyID(under.kind)
            if underID != key.map({ Self.keyID($0.kind) }) {
                event["under"] = underID
            }
        }
        emit(event)
    }

    func edit(_ op: String, _ fields: [TypingLogField] = []) {
        guard isRecording else { return }
        var event: [String: Any] = ["kind": "edit", "op": op]
        for f in fields { event[f.key] = f.value.jsonObject }
        // The recorder first: an event can start a new stretch, which the record then names.
        emit(event, flushNow: op == "autocorrect" || op == "autocorrect_undo")
        #if !AFTERWORD_DISTRIBUTION
        training?.edit(op, fields, layout: lastLayoutKey, segment: keystrokes?.segmentID)
        #endif
    }

    func ui(_ action: String, _ fields: [TypingLogField] = []) {
        guard isRecording else { return }
        var event: [String: Any] = ["kind": "ui", "action": action]
        for f in fields { event[f.key] = f.value.jsonObject }
        emit(event)
    }

    func suggestionsChanged(_ suggestions: [KeyboardSuggestion]) {
        lastStrip = suggestions.prefix(3).map(\.replacement)
        guard isRecording else { return }
        guard !suggestions.isEmpty else { return }
        emit([
            "kind": "suggestions",
            "items": Self.candidates(suggestions).jsonObject,
        ])
    }

    func context(_ why: String, force: Bool = false) {
        guard isRecording else { return }
        emit(["kind": "context", "why": why], flushNow: force)
    }

    func wordDecision(
        typed: String,
        previous: String?,
        taps: [CGPoint]?,
        decision: TypingDecoder.Decision?,
        replacement: String?,
        source: String,
        typingLMState: String
    ) {
        guard isRecording else { return }
        defer {
            // After the event is in its stretch (it can start one), so the record names it.
            #if !AFTERWORD_DISTRIBUTION
            training?.wordDecision(
                typed: typed, previous: previous, taps: taps, decision: decision, replacement: replacement,
                source: source, typingLMState: typingLMState, layout: lastLayoutKey,
                strip: lastStrip, segment: keystrokes?.segmentID
            )
            #endif
        }
        var event: [String: Any] = [
            "kind": "word_decision",
            "typed": typed,
            "src": source,
            "typingLM": typingLMState,
        ]
        if let previous { event["prev"] = previous }
        if let replacement { event["replacement"] = replacement }
        if !lastStrip.isEmpty { event["strip"] = lastStrip }
        if let taps {
            event["taps"] = taps.map { [Self.round2($0.x), Self.round2($0.y)] }
        }
        if let decision {
            event["literalCost"] = Self.round2(decision.literalCost)
            event["readings"] = decision.readings.prefix(3).map {
                ["text": $0.text, "cost": Self.round2($0.cost)] as [String: Any]
            }
            if !decision.nearMisses.isEmpty {
                event["nearMisses"] = decision.nearMisses.prefix(2).map {
                    ["text": $0.text, "cost": Self.round2($0.cost)] as [String: Any]
                }
            }
            #if !AFTERWORD_DISTRIBUTION
            // CBT-177: the decoder hands on three readings and two near misses, which can't show
            // whether a word it missed was further down its list. Emit even when empty so replay
            // distinguishes zero candidates from older builds that never logged the field.
            event["candidates"] = decision.candidates.map {
                ["text": $0.text, "cost": Self.round2($0.cost)] as [String: Any]
            }
            #endif
            if let diag = decision.neuralDiagnostic {
                event["neuralScored"] = diag.scored
                if let delta = diag.deltaLogProb { event["neuralDelta"] = Self.round2(delta) }
                if let bigram = diag.bigramPick { event["bigramPick"] = bigram }
            }
        }
        emit(event, flushNow: true)
    }

    static func candidates(_ suggestions: [KeyboardSuggestion]) -> TypingLogValue {
        .array(suggestions.prefix(3).map { s in
            .object([
                TypingLogField("text", .string(s.replacement)),
                TypingLogField("auto", .bool(s.willAutoReplace)),
            ])
        })
    }

    nonisolated static func keyID(_ kind: KeyKind) -> String {
        switch kind {
        case .character(let c): return c
        case .shift: return "shift"
        case .layerSwitch(let layer): return "layer:\(layer)"
        case .delete: return "delete"
        case .space: return "space"
        case .returnKey: return "return"
        case .dictate: return "dictate"
        case .globe: return "globe"
        case .emoji: return "emoji"
        }
    }

    private static func round2(_ v: CGFloat) -> Double { (Double(v) * 100).rounded() / 100 }
    private static func round2(_ v: Double) -> Double { v.isFinite ? (v * 100).rounded() / 100 : 0 }
    private static func round3(_ v: Double) -> Double { v.isFinite ? (v * 1_000).rounded() / 1_000 : 0 }
    private static func roundRect(_ r: CGRect) -> [Double] {
        [round2(r.minX), round2(r.minY), round2(r.width), round2(r.height)]
    }
}

#if !AFTERWORD_DISTRIBUTION
extension TypingLogger {
    /// An event for Training Capture only (the diagnostics files keep their own).
    func trainingEdit(_ op: String, _ fields: [TypingLogField]) {
        if keystrokes != nil {
            var event: [String: Any] = ["kind": "edit", "op": op]
            for f in fields { event[f.key] = f.value.jsonObject }
            keystrokes?.record(event)
        }
        training?.edit(op, fields, layout: lastLayoutKey, segment: keystrokes?.segmentID)
    }
}

extension FullKeyboardEngine {
    /// Afterword (personal builds): a word picked from the strip in place of the one being typed,
    /// for Training Capture. The engine's own pick path logs no edit, so it's read around it.
    func acceptSuggestionNotingTraining(_ suggestion: KeyboardSuggestion) {
        let picksWord = switch suggestion.kind {
        case .primary, .secondary, .keepLiteral: true
        default: false
        }
        guard picksWord, let log = typingLog, log.training != nil else { return acceptSuggestion(suggestion) }
        let before = textBefore
        let token = autocorrect.textReplacement(before: before)?.typed ?? AutocorrectEngine.currentToken(in: before)
        let slot = suggestions.firstIndex(of: suggestion)
        let candidates = TypingLogger.candidates(suggestions)
        let autoFix = suggestions.first(where: \.willAutoReplace)
        acceptSuggestion(suggestion)
        guard let token, !token.isEmpty, textBefore != before else { return }
        guard token != suggestion.replacement else {
            // What you typed, picked over the autocorrection space would have applied.
            guard let autoFix, autoFix.replacement != token else { return }
            log.trainingEdit("kept_typed", [
                TypingLogField("slot", slot.map { .int($0) } ?? .null),
                TypingLogField("text", .string(token)),
                TypingLogField("candidates", candidates),
                TypingLogField("src", .string("strip")),
            ])
            return
        }
        log.trainingEdit("suggestion", [
            TypingLogField("slot", slot.map { .int($0) } ?? .null),
            TypingLogField("text", .string(suggestion.replacement)),
            TypingLogField("deleted", .string(token)),
            TypingLogField("candidates", candidates),
            TypingLogField("src", .string("strip")),
        ])
    }
}
#endif

extension TypingLogger {
    /// Backspace is about to erase part of `word` (the word at the cursor). Training Capture only.
    func willErase(word: String?) {
        #if !AFTERWORD_DISTRIBUTION
        training?.willErase(word: word)
        #endif
    }

    /// A word was finished (nil: something other than a word ended it). Training Capture only.
    func didFinishWord(_ word: String?) {
        #if !AFTERWORD_DISTRIBUTION
        training?.didFinish(word: word, layout: lastLayoutKey, segment: keystrokes?.segmentID)
        #endif
    }

    /// The keys' own edit just went into the field (`FullKeyboardEngine.withOwnEdit`).
    func ownEditApplied() {
        #if !AFTERWORD_DISTRIBUTION
        keystrokes?.ownEditApplied()
        #endif
    }

    /// The keyboard is going away: the stretch of keystrokes under way ends (`hide`).
    func keyboardWillHide() {
        #if !AFTERWORD_DISTRIBUTION
        keystrokes?.end("hide")
        #endif
    }

    /// Points the logger at the field the keys type in now: the opt-in diagnostics files when
    /// they're on and the field passes `KeyboardCapturePolicy`, and in personal builds Training
    /// Capture's typing filter and keystroke recorder when typing capture is on, in every field
    /// (DEC-22) outside the Private section. `newField`: the keys moved to another field (or were just set up), so the
    /// stretch under way ends. Returns the logger when anything wants this field, else nil.
    func configured(forAllowedField allowed: Bool, target: KeyboardTextTarget? = nil, field: KeyboardFieldKind? = nil, newField: Bool = true) -> TypingLogger? {
        writesDiagnostics = allowed && KeyboardDiagnosticCapture.shared.isActive
        #if !AFTERWORD_DISTRIBUTION
        if KeyboardTrainingHooks.isTypingCaptureOn(), !KeyboardPrivateField.isOn, KeyboardTrainingHooks.keepTyping != nil,
           KeyboardTrainingHooks.keepKeystrokes != nil {
            // The hooks are read as each record is kept, so a keyboard set up again keeps these.
            let filter = training ?? TypingTrainingFilter { KeyboardTrainingHooks.keepTyping?($0) }
            let recorder = keystrokes ?? TypingKeystrokeRecorder { KeyboardTrainingHooks.keepKeystrokes?($0) }
            if training == nil || keystrokes == nil {
                recorder.onLeft = { [weak filter] text in filter?.fieldLeft(text: text) }
                training = filter
                keystrokes = recorder
            }
            if newField {
                recorder.end("field")
                filter.fieldWillChange()
            }
            if let target {
                let reader = { [weak target] in Self.fieldText(of: target) }
                filter.fieldText = reader
                recorder.fieldText = reader
                if newField { recorder.field = Self.fieldInfo(of: target, kind: field) }
            }
            if !newField { recorder.fieldTextDidChange() }
        } else {
            keystrokes?.end("field")
            training = nil
            keystrokes = nil
        }
        return writesDiagnostics || training != nil ? self : nil
        #else
        return writesDiagnostics ? self : nil
        #endif
    }

    #if !AFTERWORD_DISTRIBUTION
    static func fieldText(of target: KeyboardTextTarget?) -> TrainingFieldText {
        guard let target else { return TrainingFieldText() }
        return TrainingFieldText(before: target.documentContextBeforeInput, after: target.documentContextAfterInput, selected: target.selectedText)
    }

    /// The field's traits, for the stretches typed in it.
    static func fieldInfo(of target: KeyboardTextTarget, kind: KeyboardFieldKind?) -> TypingKeystrokeRecorder.Field {
        var traits: [String: TrainingJSONValue] = [:]
        if let kind { traits["kind"] = .string("\(kind)") }
        if let value = target.keyboardType { traits["keyboardType"] = .number(Double(value.rawValue)) }
        if let value = target.textContentType { traits["contentType"] = .string(value.rawValue) }
        if let value = target.returnKeyType { traits["returnKey"] = .number(Double(value.rawValue)) }
        if let value = target.autocorrectionType { traits["autocorrection"] = .number(Double(value.rawValue)) }
        if let value = target.autocapitalizationType { traits["autocapitalization"] = .number(Double(value.rawValue)) }
        if let value = target.isSecureTextEntry { traits["secure"] = .bool(value) }
        return TypingKeystrokeRecorder.Field(traits: traits, document: target.documentIdentifier?.uuidString)
    }
    #endif
}

extension FullKeyboardEngine {
    /// Basic diagnostic features for an applied autocorrection (active only when `typingLog != nil`).
    func correctionFeatures(from original: String, to corrected: String) -> [TypingLogField] {
        [
            TypingLogField("split", .bool(corrected.contains(" ") && !original.contains(" "))),
            TypingLogField("lenDiff", .int(corrected.count - original.count)),
            TypingLogField("isSplitLayout", .bool(layout.isSplit)),
            TypingLogField("posture", .string("\(layout.posture)")),
        ]
    }

    /// Neural LM diagnostic fields for a forward correction (active only when `typingLog != nil`).
    func forwardLMFields(before: String?, replacement: String, sureOnly: Bool) -> [TypingLogField] {
        guard !sureOnly, let diag = autocorrect.lastFixNeuralDiagnostic else { return [] }
        var fields: [TypingLogField] = [
            TypingLogField("lmScored", .bool(diag.scored)),
        ]
        if let delta = diag.deltaLogProb {
            fields.append(TypingLogField("lmDelta", .number(delta, places: 2)))
        }
        if let bigram = diag.bigramPick {
            fields.append(TypingLogField("bigramPick", .string(bigram)))
        }
        if let ms = diag.prefetchMS {
            fields.append(TypingLogField("lmPrefetchMs", .ms(ms)))
        }
        return fields
    }
}

extension FullKeyboardEngine {
    /// Neural LM diagnostic fields for a swipe pick (active only when `typingLog != nil`).
    func swipeLMFields(
        leftContext: String,
        chosen: String,
        bigramPick: String?,
        diagnostic: SwipeNeuralBlend.Diagnostic?
    ) -> [TypingLogField] {
        guard let diagnostic else { return [] }
        var fields: [TypingLogField] = [
            TypingLogField("lmScored", .bool(diagnostic.scored)),
        ]
        if let bigramPick {
            fields.append(TypingLogField("bigramPick", .string(bigramPick)))
        }
        return fields
    }
}

extension FullKeyboardView {
    /// Delegates to `engine.typingLog` (nil whenever opt-in capture is off or the field is blocked).
    var typingLog: TypingLogger? { engine.typingLog }
}

extension KeyboardKeyPlaneView {
    /// Delegates to `engine.typingLog` (nil whenever opt-in capture is off or the field is blocked).
    var typingLog: TypingLogger? { engine.typingLog }
}
