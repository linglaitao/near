import SwiftUI

@main
struct NearApp: App {

    init() {
        // 老版本把 Key 明文写在 UserDefaults，升上来先搬进钥匙串
        Keychain.shared.migrateFromDefaultsIfNeeded()

        // 给引擎那边的 AI 用的本地 MCP 服务。只绑 127.0.0.1 的随机端口，
        // 端口就绪后从 `NearMCPServer.shared.endpoint` 取地址去 mcp-manager 登记。
        // 放在引擎装/起之前：引擎一起来就会读那份 MCP 配置
        NearMCPServer.shared.start()

        // 本地通知的权限先问下来。系统一辈子只弹一次，所以要早问
        Notifier.shared.requestAuthorization()

        // 引擎在后台自己装、自己起，起不来也不拦着 App 用云端 API。
        // 但别在 init 里就动手：首帧还没出来就去解 46 MB 的运行时包，
        // 文件 IO 会跟首屏抢盘，冷启动肉眼可见地顿一下。挪到首帧之后
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            NearEngine.shared.install { _ in
                NearEngine.shared.start { _ in
                    // 引擎一起来就把 MCP 端点登记进去。
                    // 顺序不能反：引擎启动时才读 mcp-manager 那份配置，
                    // 早登记的它看不见，晚于这一轮又得等下次启动
                    Task { @MainActor in
                        // 没 describe 过的话 `namespace("mcp-manager")` 是 nil，
                        // 登记会静默跳过 —— 先把设置拉一遍
                        await EngineSettings.shared.refresh()
                        // MCP 的端口是 .ready 回调里才有的，通常几十毫秒，
                        // 但别赌，等一小会儿
                        for _ in 0..<12 {
                            let p = NearMCPServer.shared.port
                            if p > 0 {
                                await NearMCPRegister.sync(port: p)
                                return
                            }
                            try? await Task.sleep(nanoseconds: 250_000_000)
                        }
                        NSLog("[near-mcp] 3 秒内没拿到端口，这次不登记了")
                    }
                }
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
