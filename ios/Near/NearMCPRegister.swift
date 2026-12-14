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

    /// 登记（或就地更新）一条。失败只打日志，不弹窗、不挡启动
    static func sync(port: UInt16) async {
        guard port > 0 else {
            NSLog("[near-mcp] 端口还是 0，等下一轮再登记")
            return
        }
        // 先握手，通了才登记
        if let why = await probe(port: port) {
            NSLog("[near-mcp] 自测没过（\(why)），这次不登记 —— 让引擎连一个不存在的端点，好过连一个半坏的")
            return
        }
        let settings = EngineSettings.shared

        guard let ns = settings.namespace("mcp-manager") else {
            NSLog("[near-mcp] 引擎没有 mcp-manager 这个域，跳过登记")
            return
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

        let failure = await settings.update(ns: "mcp-manager",
                                            patch: ["servers": servers])
        if let failure {
            NSLog("[near-mcp] 登记失败：\(failure)")
        } else {
            NSLog("[near-mcp] 已登记 near-local → http://127.0.0.1:\(port)/mcp")
        }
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

    /// **让引擎重拉一次工具表。**
    ///
    /// 场景：设置里打开了「读写别的 App 容器」开关 —— 那三条工具这时才进
    /// `NearAbilityRegistry.builtins`，但引擎手上是上一次 `tools/list` 的缓存，
    /// 不推它一下，模型要等下次自己刷新才知道多了三条。
    ///
    /// 做法：把同一个 url **再写一遍**。值没变，但 `settings/update` 会让引擎
    /// 重读 mcp-manager 这个域，顺带重拉清单。
    /// 这一下不重连、不重启引擎，代价就是一次设置写。
    static func reannounceTools() async {
        let port = await MainActor.run { NearMCPServer.shared.port }
        guard port > 0 else { return }
        await sync(port: port)
        NSLog("[near-mcp] 工具表变了，已推动引擎重拉（port \(port)）")
    }
}
