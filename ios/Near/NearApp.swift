import SwiftUI

@main
struct NearApp: App {

    init() {
        // 老版本把 Key 明文写在 UserDefaults，升上来先搬进钥匙串
        Keychain.shared.migrateFromDefaultsIfNeeded()

        // 本地通知的权限先问下来。系统一辈子只弹一次，所以要早问
        Notifier.shared.requestAuthorization()

        // 引擎在后台自己装、自己起，起不来也不拦着 App 用云端 API。
        // 但别在 init 里就动手：首帧还没出来就去解 46 MB 的运行时包，
        // 文件 IO 会跟首屏抢盘，冷启动肉眼可见地顿一下。挪到首帧之后
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            NearEngine.shared.install { _ in
                NearEngine.shared.start { _ in }
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            // 不要在这里 ignoresSafeArea：RootView 里 TabView 得自己算安全区，
            // 外层一压，浮动底栏会掉到 Home 指示条底下
            RootView()
        }
    }
}
