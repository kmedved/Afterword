#if os(watchOS)
import SwiftUI

struct WatchRootView: View {
    @ObservedObject var store: AfterwordStore

    var body: some View {
        VStack {
            Text("Afterword Watch")
        }
    }
}
#endif
