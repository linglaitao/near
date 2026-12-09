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

    /// 登记（或就地更新）一条。失败只打日志，不弹窗、不挡启动
    static func sync(port: UInt16) async {
        guard port > 0 else {
            NSLog("[near-mcp] 端口还是 0，等下一轮再登记")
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
}
