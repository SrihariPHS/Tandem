import SwiftUI

@main
struct TandemApp: App {
    var body: some Scene {
        WindowGroup { WebScreen().ignoresSafeArea().background(Color(white: 0.07)) }
    }
}
