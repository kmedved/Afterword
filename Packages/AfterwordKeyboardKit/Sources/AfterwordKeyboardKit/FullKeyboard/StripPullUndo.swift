import CoreGraphics

/// Settings › Labs › Pull down to undo autocorrect (from Jex, github.com/joelhooks/jex, MIT):
/// when a finger that started on the strip counts as a deliberate downward pull. The engine
/// checks the correction anchor when the finger lifts (`FullKeyboardEngine.undoCorrectionFromPull`).
///
/// Only touches that start on the strip see this. Letter swipes and the space bar's cursor
/// start on the keys, so they keep their gestures, and the check runs once per pull, never per
/// key. A pull has to be clearly downward and long, so a tap that wobbles, a hold on a word
/// (Add to vocabulary) or a sideways slide stays what it was.
enum StripPullUndo {
    /// How far down the finger must travel before lifting, in points: past the strip's own
    /// height (about 44 pt), into row 1, so brushing the strip doesn't count.
    static let distance: CGFloat = 40
    /// How much more down than sideways a pull must be, through the whole pull.
    static let steepness: CGFloat = 2

    /// Whether a pan that just started may become a pull: moving down, and steeply.
    static func mayBegin(translation t: CGPoint) -> Bool {
        t.y > 0 && t.y >= steepness * abs(t.x)
    }

    /// Whether a pan that ended at `translation` from where it started was a deliberate pull.
    static func isPull(translation t: CGPoint) -> Bool {
        t.y >= distance && t.y >= steepness * abs(t.x)
    }

    /// Whether the strip may take a pull at all: the Lab is on and the strip shows only words.
    /// Afterword's strip also hosts dictation, so a pull never begins over Undo dictation, a
    /// status line, Paste or the clipboard chips, the Full Access hint, a notice (dictation's
    /// Retry and Paste dictation, and why a dictation can't start), or while the recording panel
    /// (with its Live Word Preview) covers the strip or hands it back.
    static func allows(
        enabled: Bool,
        showsUndoDictation: Bool,
        showsStatus: Bool,
        showsClipboardChips: Bool,
        showsFullAccessHint: Bool,
        showsNotice: Bool,
        coveredByRecording: Bool
    ) -> Bool {
        enabled && !showsUndoDictation && !showsStatus && !showsClipboardChips
            && !showsFullAccessHint && !showsNotice && !coveredByRecording
    }
}
