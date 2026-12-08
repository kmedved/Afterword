import UIKit

// Afterword records no typing logs. Hex's keyboard, which this package is adapted from, records
// them for its own research when a tester turns on Settings › Privacy › Advanced › Record typing
// logs. These do-nothing stand-ins keep Hex's call sites compiling unchanged, so later syncs with
// Hex stay mechanical. `FullKeyboardEngine.typingLog` and `FullKeyboardView.typingLog` are always
// nil and `TypingLogger` cannot be created, so no call through them ever runs, and Swift's
// optional chaining skips building their arguments too.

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
    private init() {}

    func keyboardState(layout: KeyboardLayout, shift: ShiftStateMachine, cause: String) {}
    func viewGeometry(size: CGSize, safeArea: UIEdgeInsets) {}
    func commitGeometry() {}
    func touch(_ phase: TypingLogTouchPhase, id: Int, sample: KeyTouchSample, key: KeyboardKey?, under: KeyboardKey? = nil) {}
    func edit(_ op: String, _ fields: [TypingLogField] = []) {}
    func ui(_ action: String, _ fields: [TypingLogField] = []) {}
    func suggestionsChanged(_ suggestions: [KeyboardSuggestion]) {}
    func context(_ why: String, force: Bool = false) {}

    static func candidates(_ suggestions: [KeyboardSuggestion]) -> TypingLogValue { .null }
    nonisolated static func keyID(_ kind: KeyKind) -> String { "" }
}

extension FullKeyboardEngine {
    /// Hex's typing-log features for a correction (`FullKeyboardEngine+LogFeatures`, not ported).
    func correctionFeatures(from original: String, to corrected: String) -> [TypingLogField] { [] }

    /// Hex's typing-log record of the neural model's view of a forward correction (not ported).
    func forwardLMFields(before: String?, replacement: String, sureOnly: Bool) -> [TypingLogField] { [] }
}

extension FullKeyboardEngine {
    /// Hex's typing-log record of a sentence-aware swipe pick (not ported).
    func swipeLMFields(
        leftContext: String,
        chosen: String,
        bigramPick: String?,
        diagnostic: SwipeNeuralBlend.Diagnostic?
    ) -> [TypingLogField] { [] }
}

extension FullKeyboardView {
    /// Always nil: Afterword records no typing logs.
    var typingLog: TypingLogger? { nil }
}

extension KeyboardKeyPlaneView {
    /// Always nil: Afterword records no typing logs.
    var typingLog: TypingLogger? { nil }
}
