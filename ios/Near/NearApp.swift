import SwiftUI

@main
struct NearApp: App {
    var body: some Scene {
        WindowGroup {
            ShellView()
                .ignoresSafeArea()
                .preferredColorScheme(.light)
        }
    }
}
