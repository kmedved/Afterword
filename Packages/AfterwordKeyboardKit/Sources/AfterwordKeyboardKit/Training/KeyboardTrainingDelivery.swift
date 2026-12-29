#if !AFTERWORD_DISTRIBUTION
import AfterwordCore
import Foundation

/// How a kept dictation's text left the keyboard, as its training record says it
/// (`TrainingDictationRecord.delivery`). Only `typed` is followed for an outcome: nothing the
/// keyboard sees in a field later says whether any other was right.
public enum KeyboardTrainingDelivery: Equatable, Sendable {
    /// Typed as it finished, into the field it was said in.
    case typed(String)
    /// Typed in English for a hold on 中, whose Mandarin then replaces it.
    case translated(String)
    /// Not typed as it finished: held for the next keyboard, or offered as Paste dictation.
    case held
    /// Transcribed again by a later keyboard, then held.
    case retried

    /// What to keep of a finished dictation, or nil for nothing. `inserted` is what was typed, nil when
    /// it was held. Typed text needs the very field it was said in, unchanged. Held text went into no
    /// field: the one it was said in must allow it, and so must the one showing as it finished.
    @MainActor
    public static func decide(
        started: KeyboardFieldTraits?, startedIn startDocument: UUID?,
        finished: KeyboardFieldTraits, finishedIn finishDocument: UUID?,
        inserted: String?, translates: Bool, isSkipped: Bool
    ) -> KeyboardTrainingDelivery? {
        guard !isSkipped else { return nil }
        guard let inserted else {
            return KeyboardCapturePolicy.allowsCapture(started) && KeyboardCapturePolicy.allowsCapture(finished) ? .held : nil
        }
        guard !inserted.isEmpty, KeyboardCapturePolicy.allowsFinishedCapture(
            started: started, startedIn: startDocument, finished: finished, finishedIn: finishDocument
        ) else { return nil }
        return translates ? .translated(inserted) : .typed(inserted)
    }

    public var followsOutcome: Bool {
        if case .typed = self { true } else { false }
    }

    public func write(to record: inout TrainingDictationRecord) {
        (record.delivery, record.insertedText) = switch self {
        case .typed(let text): ("typed", text)
        case .translated(let text): ("translated", text)
        case .held: ("held", nil)
        case .retried: ("retried", nil)
        }
    }
}
#endif
