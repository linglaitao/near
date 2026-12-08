import SwiftUI

@main
struct NearApp: App {

    init() {
        // 引擎在后台自己装、自己起，起不来也不拦着 App 用云端 API
        NearEngine.shared.install { _ in
            NearEngine.shared.start { _ in }
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .ignoresSafeArea()
        }
    }
}
