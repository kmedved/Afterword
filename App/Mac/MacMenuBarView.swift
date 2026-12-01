#if os(macOS)
import SwiftUI

struct MacMenuBarView: View {
    @ObservedObject var store: AfterwordStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Afterword").font(.headline)
            Button("Quit") { NSApplication.shared.terminate(nil) }
        }
        .padding()
    }
}
#endif
