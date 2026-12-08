import SwiftUI

@main
struct NearApp: App {

    init() {
        // 老版本把 Key 明文写在 UserDefaults，升上来先搬进钥匙串
        Keychain.shared.migrateFromDefaultsIfNeeded()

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
