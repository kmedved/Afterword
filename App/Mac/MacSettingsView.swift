#if os(macOS)
import SwiftUI

struct MacSettingsView: View {
    @ObservedObject var store: AfterwordStore

    var body: some View {
        Form {
            Toggle("Auto-transcribe on this Mac", isOn: Binding(
                get: { store.settings.autoTranscribeOnThisMac },
                set: { store.setAutoTranscribeOnThisMac($0) }
            ))
        }
        .padding()
        .frame(width: 440, height: 320)
    }
}
#endif
