#if os(iOS)
import SwiftUI

struct iPhoneRootView: View {
    @ObservedObject var store: AfterwordStore

    var body: some View {
        NavigationStack {
            Text("Afterword iPhone (\(store.liveRecordings.count) recordings)")
                .navigationTitle("Afterword")
        }
    }
}
#endif
