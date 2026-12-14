import SwiftUI

@main
struct TandemViewerApp: App {
    @StateObject private var store = HostStore()

    var body: some Scene {
        WindowGroup {
            HostListView(store: store).tint(.indigo)
        }
    }
}
