import Foundation
import Combine

/// 总时限覆盖握手、401 后重握、回包和解析，不能等不响应取消的请求退出。
/// 写入超时只结束本地等待，调用方用原 requestId 查结果，绝不自动重发。
/// 只有消费结果的一方能写 UI，迟到的回包在已结束的流上直接丢弃。
enum PluginRead {
    // 每次刷新共用一个认证会话。两个只读 RPC 串行执行，避免同步扫描堵住另一份清单。
    struct Inventory {
        let client = EngineHTTPClient(requestTimeout: 22, resourceTimeout: 24)
        let deadline = ProcessInfo.processInfo.systemUptime + 60

        @MainActor
        func read<Value>(_ name: String, base: String, token: String, attemptSeconds: Int,
                         current: () -> Bool, progress: (String) -> Void,
                         action: @escaping @MainActor () async throws -> Value) async throws -> Value {
            for attempt in 1...2 {
                try Task.checkCancellation()
                guard current() else { throw CancellationError() }
                guard NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else {
                    throw EngineStateFailure("引擎已重启，请刷新插件")
                }
                let start = ProcessInfo.processInfo.systemUptime
                let remaining = Int(deadline - start)
                // 即使第一份清单用满两次时限，也给安装包的第二次读取留出时间。
                let limit = min(attemptSeconds, attempt == 1 ? remaining - 12 : remaining)
                guard limit > 0 else { break }
                progress(attempt == 1 ? "读取\(name)" : "重试\(name)")
                do {
                    let value = try await PluginRead.bounded(name, seconds: UInt64(limit),
                                                             timeout: URLError(.timedOut), action)
                    let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                    NearLog.log("plugin", "\(name) 第 \(attempt) 次成功 · \(ms) ms")
                    return value
                } catch let error as URLError {
                    try Task.checkCancellation()
                    guard current() else { throw CancellationError() }
                    let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                    NearLog.log("plugin", "\(name) 第 \(attempt) 次失败 · \(error.code.rawValue) · \(ms) ms")
                    NearEngine.shared.recheck()
                    guard attempt == 1, [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(error.code)
                    else { throw error }
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
            throw EngineStateFailure("两份清单读取已达 60 秒，请稍后刷新")
        }
    }

    @MainActor
    static func bounded<Value>(_ name: String, seconds: UInt64 = 6, timeout: Error? = nil,
                               _ action: @escaping @MainActor () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let stream = AsyncThrowingStream<Value, Error> { output in
            let request = Task { @MainActor in
                do {
                    try Task.checkCancellation()
                    let value = try await action()
                    try Task.checkCancellation()
                    output.yield(value)
                    output.finish()
                } catch { output.finish(throwing: error) }
            }
            let timer = Task {
                do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) }
                catch { return }
                output.finish(throwing: timeout ?? EngineStateFailure("\(name)读取超过 \(seconds) 秒，请检查引擎后重试"))
            }
            output.onTermination = { _ in request.cancel(); timer.cancel() }
        }
        for try await value in stream {
            try Task.checkCancellation()
            return value
        }
        throw CancellationError()
    }
}

// MARK: - 插件清单（引擎的 `pluginManager/listPlugins`）
//
// 安装包和其提供的插件分别列出。这里仅展示插件运行状态。
//
//   POST /api/pluginManager/listPlugins   args {}
//   → [ { entryId, moduleName,
//         meta?: { title: string|{en,…}, description?, icon?, error? },
//         enabled: Bool, fiberPhase: null|"failed"|"active"|"pending"|"loading"|"unloading",
//         diagnostic?: String,      // 启动失败原因
//         patchId: String }, … ]
//
// 三件事照引擎说的，一个字不编：
//   · `enabled` 是**有效**启停（含被祖先组关掉的情况），不是配置里那个值
//   · `fiberPhase` 是这一条此刻的加载状态 —— `failed` 就是挂了
//   · `diagnostic` 挂了的原话

/// 一条插件
struct NearPlugin: Identifiable, Equatable {
    var id: String { entryId }
    var entryId: String
    var moduleName: String
    /// 显示名（引擎 `meta.title`；可能是字符串，也可能是 `{en:…}` 字典）
    var title: String?
    var desc: String?
    var enabled: Bool
    /// null / failed / active / pending / loading / unloading
    var fiberPhase: String?
    /// 启动失败原因（引擎原话）
    var diagnostic: String?
    /// 能不能在 App 里启停（引擎给了 `patchId` 才谈得上改）
    var patchId: String
    var readOnlyReason: String?

    static func readOnlyMessage(_ reason: String?) -> String {
        switch reason {
        case "management-required": return "引擎管理所需，不能停用"
        case "unaddressable": return "引擎无法单独修改此项，请检查所属安装包或分组"
        default: return reason.map { "引擎只读 · " + $0 } ?? "引擎未提供可修改的配置项"
        }
    }

    /// 名字：引擎给的 title → 模块短名 → entryId。
    /// **不编中文**：认不出的模块就摆技术名，那比编一个对不上的名字强
    var displayName: String {
        if let title, !title.isEmpty { return title }
        // `@deepseek-ai/dsh-plugin-manager/tools` → `dsh-plugin-manager`
        var s = moduleName
        if s.hasPrefix("@") {
            let parts = s.split(separator: "/")
            if parts.count >= 2 { s = String(parts[1]) }
        } else if let first = s.split(separator: "/").first {
            s = String(first)
        }
        if s.hasPrefix("dsh-") { s = String(s.dropFirst(4)) }
        return s.isEmpty ? entryId : s
    }

    /// 状态一行：把 `fiberPhase` 翻成人话。**引擎没给就写「未知」，不猜**
    func stateLine(expanded: Bool) -> String {
        if fiberPhase == "failed" {
            let why = expanded ? (diagnostic ?? "") : String(diagnostic?.prefix(180) ?? "")
            return why.isEmpty ? "起不来（引擎没给原因）" : "起不来：\(why)"
        }
        switch fiberPhase {
        case "active": return "在跑"
        case "pending": return "等着起"
        case "loading": return "正在起"
        case "unloading": return "正在停"
        case nil: return enabled ? "已启用" : "已停用"
        default: return fiberPhase ?? "未知"
        }
    }

    /// 是不是坏的（界面要标红）
    var isBroken: Bool { fiberPhase == "failed" }
}

@MainActor
final class NearPluginList: ObservableObject {

    static let shared = NearPluginList()

    @Published private(set) var plugins: [NearPlugin] = []
    @Published private var loadID: UUID?
    var loading: Bool { loadID != nil }
    @Published private(set) var lastError: String?

    private init() {}
    @Published private(set) var readStep = ""

    func invalidateRead() { loadID = nil }

    /// 拉清单。
    ///
    /// **不给 `_request`**：这个接口参数是空数组，多发一个 `_request` 键
    /// 会被 typert 的 strict 校验挡掉（`session/modelCatalog` 上栽过同一个坑）
    func refresh(using inventory: PluginRead.Inventory = .init()) async {
        guard !Task.isCancelled else { return }
        let id = UUID()
        loadID = id
        lastError = nil
        defer { if loadID == id { loadID = nil } }

        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else {
            plugins = []
            lastError = "引擎没跑，插件清单读不到"
            return
        }
        do {
            let rows = try await inventory.read("插件清单", base: base, token: token, attemptSeconds: 16,
                                                current: { self.loadID == id },
                                                progress: { self.readStep = $0 }) {
                let reply = try await inventory.client.call(
                    base: base,
                    token: token,
                    endpoint: "pluginManager/listPlugins",
                    args: [:]
                )
                return try await Self.parse(reply.value)
            }
            guard !Task.isCancelled, loadID == id else { return }
            guard NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else {
                throw EngineStateFailure("引擎已重启，请刷新插件")
            }
            if plugins != rows { plugins = rows }
            let error = rows.isEmpty ? "引擎回了清单，但里面一条都没有" : nil
            if lastError != error { lastError = error }
        } catch {
            guard !Task.isCancelled, loadID == id else { return }
            if !plugins.isEmpty { plugins = [] }
            lastError = "清单拉不到：\(Self.describe(error))"
        }
    }

    // Swift 5.9 下非隔离的异步函数在通用执行器处理整份回包，主线程只接收显示模型。
    private nonisolated static func parse(_ value: Any) async throws -> [NearPlugin] {
        try Task.checkCancellation()
        guard let rows = value as? [[String: Any]] else {
            throw EngineStateFailure("引擎返回的插件清单无效")
        }
        return try rows.compactMap { row in
            try Task.checkCancellation()
            return parseOne(row)
        }
    }

    /// 一条 → `NearPlugin`。**纯函数**，好测
    nonisolated static func parseOne(_ row: [String: Any]) -> NearPlugin? {
        guard let entryId = row["entryId"] as? String, !entryId.isEmpty else { return nil }
        let moduleName = (row["moduleName"] as? String) ?? ""
        let meta = row["meta"] as? [String: Any]
        return NearPlugin(
            entryId: entryId,
            moduleName: moduleName,
            title: meta.flatMap { localized($0["title"]) },
            desc: meta.flatMap { localized($0["description"]) },
            // **`enabled` 缺省当 false。** 引擎 schema 里它是 required，
            // 真缺了说明版本对不上 —— 那时候「显示成已启用」比显示成停用更危险
            enabled: (row["enabled"] as? Bool) ?? false,
            fiberPhase: row["fiberPhase"] as? String,
            diagnostic: (row["diagnostic"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            patchId: (row["patchId"] as? String) ?? "",
            readOnlyReason: row["readOnlyReason"] as? String
        )
    }

    /// `title` / `description` 两种形状：纯字符串，或 `{en: "…", zh: "…"}`。
    ///
    /// 字典里优先 `zh` 再 `en` —— 主人要中文；都没有就取第一个有值的
    nonisolated static func localized(_ any: Any?) -> String? {
        if let s = any as? String, !s.isEmpty { return s }
        guard let d = any as? [String: Any], !d.isEmpty else { return nil }
        for key in ["zh", "zh-Hans", "zh-CN", "en"] {
            if let s = d[key] as? String, !s.isEmpty { return s }
        }
        for (_, v) in d {
            if let s = v as? String, !s.isEmpty { return s }
        }
        return nil
    }

    private static func describe(_ error: Error) -> String {
        if let failure = error as? SettingsRPCFailure { return failure.display }
        if error is URLError { return EngineConnectionIssue.describe(error, base: NearEngine.shared.baseUrl) }
        return error.localizedDescription
    }
}
