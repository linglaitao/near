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

    /// 上一次**成功**写进 mcp-manager 的端口。用来做幂等：值没变就不必再写一遍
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
    ///   ③ 成功后把端口记进 UserDefaults，重复调用是幂等空转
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
        let settings = EngineSettings.shared

        // **这一步是关键。** 引擎起来之前 namespaces 是空的，`namespace()` 必然 nil。
        // 以前那是「静默放弃」，现在先主动拉一次，还是空就再看几眼
        var ns = settings.namespace("mcp-manager")
        var tries = 0
        while ns == nil, tries < attempts {
            tries += 1
            await settings.refresh()
            ns = settings.namespace("mcp-manager")
            if ns == nil { try? await Task.sleep(nanoseconds: 400_000_000) }
        }
        guard let ns else {
            NSLog("[near-mcp] 拉 \(attempts) 次仍没有 mcp-manager 这个域，本次不登记（下次引擎 ready / 进前台会再试）")
            return false
        }

        // 先把用户现有的 servers 读出来。
        // 直接写一整份新的会把用户自己配的 MCP 全冲掉
        var servers = (ns.value["servers"] as? [String: Any]) ?? [:]

        // 只覆盖我们管的键；用户在这条里加过的东西（自定义 header 之类）留着
        var entry = (servers[serverName] as? [String: Any]) ?? [:]
        entry["transport"] = "streamable-http"
        entry["url"] = "http://127.0.0.1:\(port)/mcp"
        entry["enabled"] = true
        if entry["startupTimeoutMs"] == nil { entry["startupTimeoutMs"] = 8000 }
        servers[serverName] = entry

        // **端口和 url 都已经对齐过就别再写了。**
        // `mcp-manager` 用 `deepEqualJson` 比 entry 快照，同值重写既不 remount
        // 也不重拉 `tools/list`（`dsh-mcp-manager/lib/index.js:393-398`）——
        // 写了等于白发一次设置，还会顶一次 revision
        if UserDefaults.standard.integer(forKey: registeredPortKey) == Int(port),
           let existing = (ns.value["servers"] as? [String: Any])?[serverName] as? [String: Any],
           existing["url"] as? String == "http://127.0.0.1:\(port)/mcp" {
            return true
        }

        let failure = await settings.update(ns: "mcp-manager",
                                            patch: ["servers": servers])
        if let failure {
            NSLog("[near-mcp] 登记失败：\(failure)")
            return false
        }
        UserDefaults.standard.set(Int(port), forKey: registeredPortKey)
        NSLog("[near-mcp] 已登记 near-local → http://127.0.0.1:\(port)/mcp")
        return true
    }

    /// 撤掉登记（调试用：想知道「工具不在」是不是这条引起的，先关它）
    static func remove() async {
        let settings = EngineSettings.shared
        guard let ns = settings.namespace("mcp-manager") else { return }
        var servers = (ns.value["servers"] as? [String: Any]) ?? [:]
        guard servers.removeValue(forKey: serverName) != nil else { return }
        _ = await settings.update(ns: "mcp-manager", patch: ["servers": servers])
        NSLog("[near-mcp] 已撤销登记")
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

    /// **让引擎重拉一次工具表。**
    ///
    /// 场景：设置里打开了「读写别的 App 容器」开关 —— 那三条工具这时才进
    /// `NearAbilityRegistry.builtins`，但引擎手上是上一次 `tools/list` 的缓存。
    ///
    /// **注意：同值重写推不动。** 我上一版注释里说「把同一个 url 再写一遍就会
    /// 重读 mcp-manager 顺带重拉清单」—— 那是错的。`mcp-manager` 用
    /// `deepEqualJson` 比 entry 快照，值没变就既不 retire 也不 remount，
    /// 更不会去拉 `tools/list`（`dsh-mcp-manager/lib/index.js:393-398`）。
    /// 所以这里先把"已登记端口"的标记清掉，让幂等短路失效，才真的写出一次
    static func reannounceTools() async {
        UserDefaults.standard.removeObject(forKey: registeredPortKey)
        await ensureRegistered()
        NSLog("[near-mcp] 工具表变了，已重写登记推动引擎重拉")
    }
}
