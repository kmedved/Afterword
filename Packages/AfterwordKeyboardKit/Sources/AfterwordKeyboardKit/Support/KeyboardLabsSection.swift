import AfterwordCore
import SwiftUI

/// Settings › Keyboard › Labs: keyboard experiments, each off by default and stored in the App
/// Group beside the keys' own settings (`FullKeyboardSettings`). A Darwin signal tells a keyboard
/// on screen to read them again (`AfterwordKeyboardHost.syncSettings`).
public struct KeyboardLabsSection: View {
    @State private var holdSpaceDictates = FullKeyboardSettings().holdSpaceDictates
    @State private var commaPeriodKeys = FullKeyboardSettings().commaPeriodKeys
    @State private var periodPunctuation = FullKeyboardSettings().periodPunctuation
    @State private var pullDownToUndo = FullKeyboardSettings().pullDownToUndoAutocorrect

    public init() {}

    public var body: some View {
        Section {
            Toggle("Hold Space to Dictate", isOn: $holdSpaceDictates)
                .onChange(of: holdSpaceDictates) { _, on in
                    Self.save { $0.holdSpaceDictates = on }
                }
            Toggle("Comma and Period Keys", isOn: $commaPeriodKeys)
                .onChange(of: commaPeriodKeys) { _, on in
                    Self.save { $0.commaPeriodKeys = on }
                }
            Toggle("? and ! on the Period Key", isOn: $periodPunctuation)
                .onChange(of: periodPunctuation) { _, on in
                    Self.save { $0.periodPunctuation = on }
                }
            Toggle("Pull Down to Undo Autocorrect", isOn: $pullDownToUndo)
                .onChange(of: pullDownToUndo) { _, on in
                    Self.save { $0.pullDownToUndoAutocorrect = on }
                }
        } header: {
            Text("Labs")
        } footer: {
            Text("""
            Hold Space to Dictate: a still hold on the space bar starts a dictation instead of \
            moving the cursor; a tap still types a space. Comma and Period Keys: a comma and a \
            period beside the space bar. ? and ! on the Period Key: hold a period on the letters \
            page to pick them. Pull Down to Undo Autocorrect: right after a correction, drag down \
            from the suggestion bar to put your word back and keep the space.
            """)
        }
    }

    private static func save(_ change: (FullKeyboardSettings) -> Void) {
        change(FullKeyboardSettings())
        KeyboardBridgeSignal.preferences.post()
    }
}
