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
        _ = NearNetwork.label()  // 订阅切网通知，离线也照常启动本机引擎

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
            NearPairActivity.clearOrphans()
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
            // 仅进程启动触发一次。恢复索引与扫描文稿分开，回前台、重进设置不重复。
            if UserDefaults.standard.bool(forKey: "near.sandbox.scanOnLaunch") {
                Task { @MainActor in
                    if NearSandboxAbilities.isEnabled {
                        NearSandboxScan.shared.start()
                    } else {
                        NearBackupLibrary.shared.scan()
                    }
                }
            }

            // **先把端口等出来，写进 patch，再起引擎。**
            //
            // 引擎只在 boot 时读一次 `$DSH_HOME/cordis.patch.yml`；而 MCP 的端口
            // 是 `NearMCPServer` ready 之后才有的（异步）。原来是「先起引擎、
            // 后等端口、再写 patch」—— 写进去的时候引擎已经读过一遍了，
            // 得等下一次重启才生效，也就是主人装了新版第一次打开 AI 还是没工具。
            // 现在把「等端口 → 写 patch → 起引擎」按这个顺序排好。
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 200_000_000)
                for _ in 0..<12 {
                    let p = NearMCPServer.shared.port
                    if p > 0 {
                        // 先建目录（install 里还会做一次，这里是为了 ensure 能拿到
                        // realpath 过的 dshHome）
                        NearEngine.shared.prepareForMCPPatch()
                        _ = NearMCPPatch.ensure(port: p)
                        break
                    }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                NearEngine.shared.install { result in
                    guard case .success = result else { return }
                    NearEngine.shared.start { _ in
                        // 起完再对一次：端口若刚变了，把 patch 改成新端口
                        // （这时要等下一次引擎重启才被读到 —— ToolListPage 会提示）
                        Task { @MainActor in
                            let p = NearMCPServer.shared.port
                            guard p > 0 else { return }
                            if NearMCPPatch.ensure(port: p) {
                                NSLog("[near-mcp] 端口已变，patch 改到 \(p)（要重启引擎才生效）")
                            }
                        }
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
