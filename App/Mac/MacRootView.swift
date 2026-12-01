#if os(macOS)
import SwiftUI

struct MacRootView: View {
    @ObservedObject var store: AfterwordStore

    var body: some View {
        Text("Afterword Mac (\(store.liveRecordings.count) recordings)")
            .padding()
    }
}
#endif
