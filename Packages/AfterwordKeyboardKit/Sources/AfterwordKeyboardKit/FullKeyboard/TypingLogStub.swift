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

    static func pt(_ value: CGFloat) -> TypingLogValue { .number(Double(value), places: 2) }
    static func ms(_ value: Double) -> TypingLogValue { .number(value, places: 3) }
    static func rect(_ rect: CGRect) -> TypingLogValue {
        .array([.pt(rect.minX), .pt(rect.minY), .pt(rect.width), .pt(rect.height)])
    }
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
    /// Personal builds' Training Capture: word decisions and corrections only, filtered
    /// (`TypingTrainingFilter`). Set per field by `syncDiagnosticLogging`.
    var training: TypingTrainingFilter?
    #endif
    private var lastGeometryKey: String?
    private var lastLayoutKey: String?
    private var pendingGeometry: (size: CGSize, safeArea: UIEdgeInsets)?

    init(store: KeyboardDiagnosticCapture) {
        self.store = store
    }

    func keyboardState(layout: KeyboardLayout, shift: ShiftStateMachine, cause: String) {
        let key = "\(layout.width)x\(layout.totalHeight)-\(layout.posture)-\(layout.isSplit)-\(layout.layer)-\(layout.orientation)"
        guard key != lastLayoutKey || cause == "field" else { return }
        lastLayoutKey = key
        guard writesDiagnostics else { return }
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
        store.appendTypingEvent([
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
        guard writesDiagnostics else { return }
        guard let g = pendingGeometry else { return }
        pendingGeometry = nil
        let key = "\(Self.round2(g.size.width))x\(Self.round2(g.size.height))-\(Self.round2(g.safeArea.bottom))"
        guard key != lastGeometryKey else { return }
        lastGeometryKey = key
        store.appendTypingEvent([
            "kind": "geometry",
            "w": Self.round2(g.size.width),
            "h": Self.round2(g.size.height),
            "safe": [Self.round2(g.safeArea.top), Self.round2(g.safeArea.left), Self.round2(g.safeArea.bottom), Self.round2(g.safeArea.right)],
        ])
    }

    func touch(_ phase: TypingLogTouchPhase, id: Int, sample: KeyTouchSample, key: KeyboardKey?, under: KeyboardKey? = nil) {
        guard writesDiagnostics else { return }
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
        store.appendTypingEvent(event)
    }

    func edit(_ op: String, _ fields: [TypingLogField] = []) {
        #if !AFTERWORD_DISTRIBUTION
        training?.edit(op, fields, layout: lastLayoutKey)
        #endif
        guard writesDiagnostics else { return }
        var event: [String: Any] = ["kind": "edit", "op": op]
        for f in fields { event[f.key] = f.value.jsonObject }
        store.appendTypingEvent(event, flushNow: op == "autocorrect" || op == "autocorrect_undo")
    }

    func ui(_ action: String, _ fields: [TypingLogField] = []) {
        guard writesDiagnostics else { return }
        var event: [String: Any] = ["kind": "ui", "action": action]
        for f in fields { event[f.key] = f.value.jsonObject }
        store.appendTypingEvent(event)
    }

    func suggestionsChanged(_ suggestions: [KeyboardSuggestion]) {
        guard writesDiagnostics else { return }
        guard !suggestions.isEmpty else { return }
        store.appendTypingEvent([
            "kind": "suggestions",
            "items": Self.candidates(suggestions).jsonObject,
        ])
    }

    func context(_ why: String, force: Bool = false) {
        guard writesDiagnostics else { return }
        store.appendTypingEvent(["kind": "context", "why": why], flushNow: force)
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
        #if !AFTERWORD_DISTRIBUTION
        training?.wordDecision(
            typed: typed, taps: taps, decision: decision, replacement: replacement,
            source: source, typingLMState: typingLMState, layout: lastLayoutKey
        )
        #endif
        guard writesDiagnostics else { return }
        var event: [String: Any] = [
            "kind": "word_decision",
            "typed": typed,
            "src": source,
            "typingLM": typingLMState,
        ]
        if let previous { event["prev"] = previous }
        if let replacement { event["replacement"] = replacement }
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
            if let diag = decision.neuralDiagnostic {
                event["neuralScored"] = diag.scored
                if let delta = diag.deltaLogProb { event["neuralDelta"] = Self.round2(delta) }
                if let bigram = diag.bigramPick { event["bigramPick"] = bigram }
            }
        }
        store.appendTypingEvent(event, flushNow: true)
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
        case .dismiss: return "dismiss"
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
        training?.edit(op, fields, layout: lastLayoutKey)
    }
}

extension FullKeyboardEngine {
    /// Afterword (personal builds): a word picked from the strip in place of the one being typed,
    /// for Training Capture. The engine's own pick path logs no edit, so it's read around it.
    func acceptSuggestionNotingTraining(_ suggestion: KeyboardSuggestion) {
        let picksWord = switch suggestion.kind {
        case .primary, .secondary: true
        default: false
        }
        guard picksWord, let log = typingLog, log.training != nil else { return acceptSuggestion(suggestion) }
        let before = textBefore
        let token = autocorrect.textReplacement(before: before)?.typed ?? AutocorrectEngine.currentToken(in: before)
        let slot = suggestions.firstIndex(of: suggestion)
        let candidates = TypingLogger.candidates(suggestions)
        acceptSuggestion(suggestion)
        guard let token, !token.isEmpty, token != suggestion.replacement, textBefore != before else { return }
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
    /// Points the logger at the field the keys type in now: the opt-in diagnostics files when
    /// they're on, and in personal builds Training Capture's typing filter when it's on. Returns
    /// the logger when either wants this field (`KeyboardCapturePolicy`), else nil.
    func configured(forAllowedField allowed: Bool) -> TypingLogger? {
        writesDiagnostics = allowed && KeyboardDiagnosticCapture.shared.isActive
        #if !AFTERWORD_DISTRIBUTION
        if allowed, KeyboardTrainingHooks.isTypingCaptureOn(), let keep = KeyboardTrainingHooks.keepTyping {
            training = TypingTrainingFilter(keep: keep)
        } else {
            training = nil
        }
        return writesDiagnostics || training != nil ? self : nil
        #else
        return writesDiagnostics ? self : nil
        #endif
    }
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
