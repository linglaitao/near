import Foundation

/// 把 App 里起的那个 MCP 端点登记进引擎的 `mcp-manager.servers`。
///
/// 少了这一步，`NearMCPServer` 那八个工具 AI 一个都看不见 ——
/// 它只是在本机 127.0.0.1 上开了个 streamable-http 的端点，
/// 引擎并不知道它存在。这也是为什么之前那 300 多行写完了也没人能用上。
///
/// 结构照 `Resources/fixtures/settings-describe.json` 里 mcp-manager 那个域来：
/// `servers` 是 dict，每个条目有 transport / url / enabled / startupTimeoutMs …
@MainActor
enum NearMCPRegister {

    /// 登记用的名字。换名字等于新开一条，旧条目会留在用户的配置里
    static let serverName = "near-local"

    /// **登记之前先自测一遍**：自己连自己的 `/mcp`，走一次真实的
    /// `initialize` 握手。
    ///
    /// 为什么要这一道：上一版是「不管三七二十一先登记」，结果装上之后
    /// 一涉及工具的对话就报「服务器发出错误的响应」。那次我怀疑是 MCP，
    /// 但后来查下来 server 的 initialize / tools-list / 405 全是照规范写的 ——
    /// 也就是说当时的判断没有证据，关掉它只是求个心安。
    ///
    /// 与其猜，不如让它自己证明：握手不通就不登记。
    /// 引擎那边连一个不存在的 server 顶多是「没这个工具」，
    /// 好过一个半坏的端点把整张工具列表带崩。
    static func probe(port: UInt16) async -> String? {
        guard port > 0 else { return "端口还没拿到" }
        guard let url = URL(string: "http://127.0.0.1:\(port)/mcp") else { return "地址不合法" }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": "2025-06-18",
                "capabilities": [String: Any](),
                "clientInfo": ["name": "near-selfcheck", "version": "1"]
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else {
            return "请求体序列化失败"
        }
        req.httpBody = data
        guard let (respData, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else {
            return "连不上自己的 /mcp"
        }
        guard http.statusCode == 200 else { return "initialize 回了 HTTP \(http.statusCode)" }
        guard let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              obj["result"] != nil else {
            return "initialize 的响应里没有 result"
        }
        return nil   // nil = 通
    }

    /// 真去连一次自己的 `/mcp`，把 `tools/list` 里**引擎会看到**的名字拿回来。
    ///
    /// 为什么单独一个函数而不是直接读 `NearAbilityRegistry.all`：那个只能证明
    /// 「App 自己有这么一张表」，证明不了「引擎真的收到了」。设置页要区分这两件
    /// 事 —— 模型抱怨「没有音频通道」时，得能看出是表里没有，还是没送到引擎
    static func listToolNames(port: UInt16) async -> [String] {
        guard port > 0, let url = URL(string: "http://127.0.0.1:\(port)/mcp") else { return [] }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/list",
            "params": [String: Any]()
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return [] }
        req.httpBody = data
        guard let (respData, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let result = obj["result"] as? [String: Any],
              let tools = result["tools"] as? [[String: Any]] else { return [] }
        return tools.compactMap { $0["name"] as? String }
    }

    /// 上一次**成功**写进 patch 的端口。
    ///
    /// **不是幂等短路**（WorkBuddy 审查 ② 点过：`sync` 从来没读过它，以前注释说它做短路是假的）。
    /// 现在它只当**留痕**：给诊断包/工具清单页看「上次登记的是哪个端口」；
    /// 幂等本身交给 `NearMCPPatch.ensure` 的「内容相同就不写」
    static let registeredPortKey = "near.mcp.registeredPort"

    /// 登记（或就地更新）一条。
    ///
    /// 跟以前三点不同：
    ///   ① `namespace` 为 nil **不再当成"引擎没有这个域"** —— 先主动 refresh 再判，
    ///      因为引擎刚起来那几十毫秒里它一定是 nil，那是**时序**不是**事实**。
    ///      以前这里只 NSLog 一句就 return，而全仓只有 4 个调用点，
    ///      跳过一次就等于整个生命周期都不登记 —— 模型从此看不见任何工具
    ///      （主人说的「模型自己都不知道自己能调用」）
    ///   ② 返回值改成 Bool，调用方知道成没成
    ///   ③ 成功后把端口记进 UserDefaults（留痕，不是幂等短路 —— 幂等交给
    ///      `NearMCPPatch.ensure` 的「内容相同就不写」）
    @discardableResult
    static func sync(port: UInt16, attempts: Int = 3) async -> Bool {
        guard port > 0 else {
            NSLog("[near-mcp] 端口还是 0，等下一轮再登记")
            return false
        }
        // 先握手，通了才登记
        if let why = await probe(port: port) {
            NSLog("[near-mcp] 自测没过（\(why)），这次不登记 —— 让引擎连一个不存在的端点，好过连一个半坏的")
            return false
        }
        // **0.2.2-rc.1 没有 `mcp-manager` 这个 settings 域。**
        // 原来这里 `settings.namespace("mcp-manager")` 永远 nil，
        // 重试三次后放弃 —— near-local 从没登记过，模型手上一条工具都没有。
        // 现在写引擎真正认的登记处：`$DSH_HOME/cordis.patch.yml`（home 级，
        // 见 NearMCPPatch 的注释：profile 级会被 --from-default-profile 重建掉）。
        //
        // **不是热加载**：patch 只在 boot 时读一次。这里写出去了就要有人重启引擎，
        // 所以把「这次改动了文件」的结论带回去给调用方。
        let changed = NearMCPPatch.ensure(port: port)
        if NearMCPPatch.registeredPort() != port {
            NSLog("[near-mcp] patch 写入后端口仍对不上，登记没落地")
            return false
        }
        UserDefaults.standard.set(Int(port), forKey: registeredPortKey)
        NSLog("[near-mcp] near-local → http://127.0.0.1:\(port)/mcp 已写入 profile patch"
            + (changed ? "（需重启引擎生效）" : "（已经是这个端口，没动文件）"))
        if changed, NearEngine.shared.phase == .running {
            NSLog("[near-mcp] 引擎在跑：这次改动要重启引擎才生效")
        }
        return true
    }

    /// 撤掉登记（调试用：想知道「工具不在」是不是这条引起的，先关它）
    static func remove() async {
        _ = NearMCPPatch.remove()
        NSLog("[near-mcp] 已撤销登记（重启引擎后生效）")
    }

    /// **每个"引擎可能刚就绪"的时机都可以无脑调它。** 幂等、便宜、失败只 NSLog。
    ///
    /// 跟 `sync` 的区别只有一点：它自己去看端口，调用方不用知道 MCP 起来没
    static func ensureRegistered() async {
        let port = await MainActor.run { NearMCPServer.shared.port }
        guard port > 0 else {
            NSLog("[near-mcp] 对账时端口还是 0：MCP listener 没起来")
            return
        }
        _ = await sync(port: port)
    }

    /// **工具表变了 —— 说清楚它要重启引擎才生效。**
    ///
    /// 场景：设置里打开了「读写别的 App 容器」开关 —— 那三条工具这时才进
    /// `NearAbilityRegistry.builtins`，但引擎手上是上一次 `tools/list` 的结果。
    ///
    /// **以前这里是假动作**（WorkBuddy 审查 ②）：
    ///   · `registeredPortKey` 写着「幂等短路」，可 `sync` 从不读它 —— 删了也不起作用
    ///   · 就算文件真重写了一遍，patch 只在 boot 时读一次，引擎也不会重拉 `tools/list`
    ///   · 日志却写着「已重写登记推动引擎重拉」，骗了所有看日志的人
    ///
    /// 现在：把 patch 对齐到当前端口（内容通常不变），并把「引擎得重启」这件事
    /// 如实写进日志与返回值。真正能让工具表立刻生效的只有重启引擎
    /// （`NearEngine.resetRuntime` 会重装运行时，太重；下次冷启动起引擎时自然读到）
    ///
    /// - Returns: true = patch 文件确实改了或端口对不上，引擎重启后才生效
    @discardableResult
    static func reannounceTools() async -> Bool {
        let port = await MainActor.run { NearMCPServer.shared.port }
        guard port > 0 else {
            NSLog("[near-mcp] 工具表变了，但 MCP 端口还是 0 —— 没法登记")
            return false
        }
        let changed = NearMCPPatch.ensure(port: port)
        let matched = NearMCPPatch.registeredPort() == port
        NSLog("[near-mcp] 工具表变了：patch \(changed ? "已重写" : "内容没变")、端口\(matched ? "对得上" : "对不上")"
            + " —— 引擎只在 boot 时读一次 patch，**重启引擎后**新工具才会出现在 tools/list 里")
        return changed || !matched
    }
}
