import Foundation
import Combine

// MARK: - 插件清单（引擎的 `pluginManager/listPlugins`）
//
// 路线图第②段最后一件：**插件清单**。以前这页写「引擎不支持」——
// 那半对：**安装 / 卸载在 iOS 上真不行**（引擎自己给的错是
// `ERR_OHOS_PLUGIN_INSTALL_UNAVAILABLE`：装插件要 fork pnpm，iOS 起不了子进程）。
// 但**列清单和启停是可以的**，接口一直在（`dsh-plugin-manager` 的
// `typert.remote-client.js` 里 `pluginManager/listPlugins`）：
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
    var stateLine: String {
        if fiberPhase == "failed" {
            let why = diagnostic?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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
    @Published private(set) var loading = false
    @Published private(set) var lastError: String?
    /// 装 / 卸在 iOS 上行不行 —— 照引擎原话，不是我们的判断
    @Published private(set) var installAvailable = true

    private init() {}

    /// 拉清单。
    ///
    /// **不给 `_request`**：这个接口参数是空数组，多发一个 `_request` 键
    /// 会被 typert 的 strict 校验挡掉（`session/modelCatalog` 上栽过同一个坑）
    func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }

        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else {
            lastError = "引擎没跑，插件清单读不到"
            return
        }
        do {
            let reply = try await EngineState.shared.httpClient.call(
                base: base,
                token: token,
                endpoint: "pluginManager/listPlugins",
                args: [:]
            )
            let rows = (reply.value as? [[String: Any]]) ?? []
            plugins = rows.compactMap(Self.parseOne)
            lastError = plugins.isEmpty ? "引擎回了清单，但里面一条都没有" : nil
        } catch {
            lastError = "清单拉不到：\(Self.describe(error))"
            // **`ERR_OHOS_PLUGIN_INSTALL_UNAVAILABLE` 要单独认**：
            // 那说明这个 runtime 连列表都不让读（不是我们请求写错了），
            // 界面上该说「这版引擎不支持」，而不是摆一堆空行让人以为坏了
            if Self.describe(error).contains("OHOS_PLUGIN_INSTALL_UNAVAILABLE") {
                installAvailable = false
            }
        }
    }

    /// 一条 → `NearPlugin`。**纯函数**，好测
    static func parseOne(_ row: [String: Any]) -> NearPlugin? {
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
            diagnostic: (row["diagnostic"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            patchId: (row["patchId"] as? String) ?? ""
        )
    }

    /// `title` / `description` 两种形状：纯字符串，或 `{en: "…", zh: "…"}`。
    ///
    /// 字典里优先 `zh` 再 `en` —— 主人要中文；都没有就取第一个有值的
    static func localized(_ any: Any?) -> String? {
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
        if let urlError = error as? URLError { return "连不上引擎：\(urlError.localizedDescription)" }
        return error.localizedDescription
    }
}
