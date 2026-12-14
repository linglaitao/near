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

        // **定位探针和朗读器都要在主线程先碰一下。**
        //
        // `CLLocationManager` 的 delegate 回调投递到**创建它的那个线程的 runloop**。
        // `static let shared` 是 lazy 的 —— 第一次 `location_current` 从哪个线程来，
        // manager 就在哪个线程上生，delegate 从此永远收不到回调（现象：定位一直
        // 超时，删了重装也还是）。`AVSpeechSynthesizer` 同理，回调也得有 runloop。
        // App.init 本来在主线程，但不赌，显式挪过去
        DispatchQueue.main.async {
            _ = NearLocationProbe.shared
            _ = NearSpeaker.shared
        }

        // **沙盒读写那套，启动时先收拾上一轮的残留。**
        //
        // worse_query 的做法是把自己的 `Library/Caches` 换成指向目标路径的软链，
        // 拿完 token 再换回来。而 iOS 说杀就杀 —— 上一轮要是正好在「换出去」的
        // 状态被杀，下次启动 Caches 还是条指向别人容器的链，near 自己的缓存
        // 全写到别人那儿去。marker 文件在就说明「上次没换回来」。
        //
        // 放 init 里同步做：**必须在任何人开始写 Caches 之前**，
        // 引擎解包、WebView 缓存都会碰它
        if let fixed = NearWorseQuery.recoverIfNeeded() {
            NSLog("[near-wq] \(fixed)")
        }

        // 引擎在后台自己装、自己起，起不来也不拦着 App 用云端 API。
        // 但别在 init 里就动手：首帧还没出来就去解 46 MB 的运行时包，
        // 文件 IO 会跟首屏抢盘，冷启动肉眼可见地顿一下。挪到首帧之后
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            NearEngine.shared.install { _ in
                NearEngine.shared.start { _ in
                    // MCP 登记：**先自测，通了才登记**（`NearMCPRegister.sync` 里做）。
                    //
                    // 上一版我因为「一涉及工具就断」把登记默认关了 —— 后来查下来
                    // server 的握手、工具列表、405 全是照规范写的，当时的判断没有证据。
                    // 现在改成：端点能握手就登记，让 AI 真的能指挥角色；
                    // 握手不过就什么也不做，引擎那边顶多是「没这个工具」，
                    // 不会因为一个半坏的端点把整张工具列表带崩。
                    Task { @MainActor in
                        // 没 describe 过的话 `namespace("mcp-manager")` 是 nil，
                        // 登记会静默跳过 —— 先把设置拉一遍
                        await EngineSettings.shared.refresh()
                        // **等端口，更要等"登记真的写进去"。**
                        //
                        // 原来这个循环 break 出去就 `return` —— 它等的是**端口**
                        // 不是**登记成功**。而端口几十毫秒就有，于是第一轮就冲出去
                        // 调一次 sync 然后收工：那一刻引擎可能刚起、describe 还没
                        // 落地，登记失败就再也没人重试（`AppStore` 那条引擎 ready
                        // 链里也没有这一步），整个生命周期都不登记
                        for _ in 0..<12 {
                            let p = NearMCPServer.shared.port
                            if p > 0 {
                                if await NearMCPRegister.sync(port: p) { return }
                            }
                            try? await Task.sleep(nanoseconds: 250_000_000)
                        }
                        NSLog("[near-mcp] 3 秒内没登记成功，交给引擎 ready 那一轮再对账")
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
