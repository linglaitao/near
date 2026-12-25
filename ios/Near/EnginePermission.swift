import Foundation
import Combine

// MARK: - 权限档（引擎的，不是前端编的）
//
// 主人要的"访问模式"在引擎里**不是**一种模式枚举，而是两件事的组合：
//   · 沙箱模式  `SANDBOX_MODES = ['read-only', 'workspace-write', 'danger-full-access']`
//               （`@deepseek-ai/dsh-sandbox-policy/src/session-mode.ts`）
//   · 审批策略  `APPROVAL_POLICIES = ['ask', 'never']`
//               （`@deepseek-ai/dsh-user-approval/src/index.ts`）
// 组合起来叫 preset（`@deepseek-ai/dsh-permission-presets`）。
//
// 这个文件管两件真事：
//   ① 引擎有哪些档            → `permissionPresets/catalog`
//   ② 这一屏现在是哪一档      → 会话投影 `values.permissions.currentValue`
//
// ## 实测（隔离实例 3984，本轮真发过）
//
//   POST /api/permissionPresets/catalog   args {}
//   → {"options":[{"value":"read-only","name":"read-only"},
//                 {"value":"workspace-write","name":"workspace-write"},
//                 {"value":"danger-full-access","name":"danger-full-access"}],
//      "defaultOptions":[…同样三条…],
//      "defaultPreset":"workspace-write"}
//
//   **没有 `description` 字段** —— 引擎只给 value 和 name，人话得 App 自己补
//   （见 `AgentMode.describe`）。
//
//   POST /api/session/projections  args {"request":{"sessionId":"session-…"}}
//   → {"kind":"sequenced","asOfSeq":31,"values":{
//        "permissions":{"currentValue":"danger-full-access"},
//        "workingDirectory":"C:\\…","title":"改名探针 A", …}}
//
// ## 为什么切档只有"默认档"这一条路（重要）
//
//   `permission-presets` 这个包**只对外暴露了 `catalog` 一个 Remote 方法**
//   （`typert.remote-client.js` 里只有 `'permissionPresets/catalog'`）。
//   网页端那颗 selector 切的是**默认档**：
//     `settings.mutate("permission", [{op:'set',path:['defaultPreset'],value:…}], revision)`
//   已有会话通过 commands/execute 执行 /permission，然后回读投影。
//
//   **实测的反面证据**：`settings/update` 把 `defaultPreset` 写成 `"custom"` 会
//   **成功**（settings 层不校验值），但下次启动 `permission` 插件 resolve 失败、
//   整个 `permissionPresets` 服务变 unavailable（我这一轮先踩到了这个坑：
//   隔离实例的 `cordis.patch.yml` 里 `defaultPreset: default` 让插件起不来，
//   catalog 回 `gateway/service-unavailable`）。
//   所以**只能发 catalog 里给过的 value**，不许自己造 `custom`。
//
// 结论：App 上这颗 selector 改的是**引擎的默认档**（新会话会继承），
// 已有会话的当前值只读展示。界面上要把这层意思说出来，别让人以为切了立刻生效。
@MainActor
final class EnginePermission: ObservableObject {

    static let shared = EnginePermission()

    private init() {}

    // MARK: 对外状态

    /// 引擎给的全部档位（catalog.options）
    @Published private(set) var presets: [AgentMode] = []
    /// 引擎的默认档（catalog.defaultPreset）
    private var defaultValues = Set<String>()
    private var projectionID = UUID()
    @Published private(set) var defaultPreset: String = ""
    /// 这一屏那条会话现在是哪一档（会话投影 `permissions.currentValue`）。
    /// 空 = 还没开会话 / 读不到
    @Published private(set) var currentValue: String = ""
    /// 会话的工作目录（会话投影 `values.workingDirectory`）——真值，不是写死的
    @Published private(set) var workingDirectory: String?
    /// 用量（`tokenUsage` / `contextBreakdown` / `contextPressure` 三个投影）。
    /// **跟权限档同一次请求拿回来的** —— 不为了省一次往返而拆成两条
    @Published private(set) var usage = NearTokenUsage()
    /// 最近一次读失败的原因（catalog 拿不到时界面要说明白）
    @Published private(set) var lastError: String?
    /// 最近一次写失败的原因
    @Published private(set) var lastWriteError: String?
    @Published private(set) var loading = false
    @Published private(set) var saving = false

    /// 界面显示用的那一档。逻辑：
    ///   会话有当前值 → 用它（这是这条会话真的在用的）
    ///   没有 → 用引擎默认档
    ///   都没有 → 占位（不当成可选项）
    var mode: AgentMode {
        let value = currentValue.isEmpty ? defaultPreset : currentValue
        guard !value.isEmpty else { return .engineUnknown }
        let name = presets.first(where: { $0.value == value })?.name ?? value
        return AgentMode.describe(value, name: name)
    }

    /// 这一档在会话里是不是"立刻生效"。false 表示它只是引擎默认档，
    /// 已有会话要新开一条才继承 —— 界面上该标出来
    var currentIsSessionScoped: Bool { !currentValue.isEmpty }

    // MARK: 读

    /// 拉 catalog（引擎有哪些档）+ 让 `EngineSettings` 把 `permission` 域的
    /// revision 读进来（写的时候要用）
    func refreshCatalog() async {
        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else {
            lastError = "引擎没跑（没有 baseUrl / token），权限档读不到"
            return
        }
        guard !loading else { return }
        loading = true
        defer { loading = false }

        do {
            let reply = try await EngineState.shared.httpClient.call(
                base: base,
                token: token,
                endpoint: "permissionPresets/catalog",
                args: [:]
            )
            guard let value = reply.value as? [String: Any] else {
                lastError = "permissionPresets/catalog 回的不是对象"
                return
            }
            let options = value["options"] as? [[String: Any]] ?? []
            let defaults = value["defaultOptions"] as? [[String: Any]] ?? options
            defaultValues = Set(defaults.compactMap { $0["value"] as? String })
            presets = options.compactMap { option in
                guard let v = option["value"] as? String, !v.isEmpty else { return nil }
                let name = (option["name"] as? String) ?? v
                // **引擎真的会给 `description`**（`permission-presets` 的
                // `PresetOption` 有这三个字段：value / name / description?）。
                // 以前这儿只读了 value 和 name，把说明扔了 ——
                // 于是界面只能硬映射中文，也就看不出引擎到底怎么说的
                let desc = (option["description"] as? String)
                    .flatMap { $0.isEmpty ? nil : $0 }
                return AgentMode.describe(v, name: name, desc: desc)
            }
            defaultPreset = (value["defaultPreset"] as? String) ?? ""
            // 给 `AgentMode.all` 那个 nonisolated 入口留一份快照 ——
            // `ChatView` / `SessionsView` 里 `ForEach(AgentMode.all)` 读的是它
            AgentModeCatalog.shared.store(presets)
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }

        // 写权限档要 revision，那份数据在 `settings/describe` 里
        if EngineSettings.shared.namespace("permission") == nil {
            await EngineSettings.shared.refresh()
        }
    }

    /// 拉这一屏那条会话的投影：当前权限档 + 工作目录。
    ///
    /// 为什么单开一条而不是从 `session/list` 猜：`session/list` 的 projections
    /// 是**缓存**（`kind: "cached"`），实测刚改过的值可能还没进去。这里打的是
    /// `session/projections`，回的是 `kind: "sequenced"` + `asOfSeq`，是这条会话
    /// 日志推到现在的结果
    func refreshSession(_ sessionId: String) async {
        let requestID = UUID()
        projectionID = requestID
        guard !sessionId.isEmpty else {
            currentValue = ""
            workingDirectory = nil
            // 空会话没有投影 → 用量归零，别留着上一条会话的数字
            usage = NearTokenUsage()
            if let app = AppStore.shared {
                app.usagePercent = nil
                app.usageDetail = NearTokenUsage()
            }
            return
        }
        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else { return }

        do {
            let reply = try await EngineState.shared.httpClient.call(
                base: base,
                token: token,
                endpoint: "session/projections",
                args: ["request": ["sessionId": sessionId]]
            )
            guard !Task.isCancelled, projectionID == requestID, AppStore.shared?.sessionId == sessionId,
                  let value = reply.value as? [String: Any],
                  let values = value["values"] as? [String: Any] else { return }

            if let permissions = values["permissions"] as? [String: Any],
               let current = permissions["currentValue"] as? String {
                currentValue = current
            } else {
                currentValue = ""
            }
            workingDirectory = values["workingDirectory"] as? String
            // **用量在同一次回包里。** 引擎的 projections 一次回所有投影，
            // 分三次打就是三次往返（主人报过「ai 调用系统 api 好慢」）。
            // 这里顺手拆出来，`AppStore` 那边直接读，不再单独发请求
            usage = NearTokenUsageReader.parse(values)
            // **顺手把「上下文占了多少」抄一份给 AppStore。**
            //
            // 为什么不让 `AppStore` 直接读 `EnginePermission.shared.usage`：
            // 这个类是 `@MainActor`，而 `AppStore.usageFraction` 被
            // `ChatView.body` 读 —— `body` 算不算隔离上下文，编译器那边
            // 两种写法都会在某一侧报「跨 actor 读」。
            // 这里现算现写，界面那边只读一个普通 `@Published Double?`，
            // 两边都干净
            if let app = AppStore.shared {
                let f = usage.windowFraction
                if app.usagePercent != f { app.usagePercent = f }
                // 整份也抄过去：聊天页那个胶囊要显示输入/输出/缓存和窗口
                if app.usageDetail != usage { app.usageDetail = usage }
            }
            lastError = nil
        } catch {
            // 读不到就保持上一次的值，别把界面清空 —— 但要说一声
            guard !Task.isCancelled, projectionID == requestID, AppStore.shared?.sessionId == sessionId else { return }
            lastError = Self.describe(error)
        }
    }

    /// 一刀拉齐：catalog + 当前会话。
    ///
    /// 顺序发，不 `async let`：两个都跑在 `@MainActor` 上，并发启动只是让
    /// 编译器对 `self` 的跨任务捕获挑刺，省不下时间（都是一次 HTTP）
    func refresh(sessionId: String) async {
        await refreshCatalog()
        await refreshSession(sessionId)
    }

    // MARK: 写

    /// 换档。
    ///
    /// 真发的是 `settings/update("permission", {"defaultPreset": value})`
    /// —— 和网页端那颗 selector 走的是同一条（它是 `settings.mutate` 的
    /// `{op:'set', path:['defaultPreset']}`，效果一样，都用 revision 乐观锁）。
    ///
    /// **只接受 catalog 里出现过的 value**：实测写 `"custom"` 这种引擎会照收，
    /// 然后下次启动 `permission` 插件 resolve 失败、整个权限服务不可用
    @discardableResult
    func select(_ value: String) async -> String? {
        guard !value.isEmpty else { return "空的档位，没发出去" }
        guard defaultValues.contains(value), presets.contains(where: { $0.value == value }) else {
            let why = "「\(value)」不可设为默认档，请在已有会话中切换"
            lastWriteError = why
            return why
        }
        guard !saving else { return nil }
        saving = true
        defer { saving = false }

        lastWriteError = nil
        if let error = await EngineSettings.shared.update(ns: "permission",
                                                          patch: ["defaultPreset": value]) {
            lastWriteError = error
            return error
        }
        defaultPreset = value
        return nil
    }

    // MARK: 自愈

    /// **自愈：引擎记的默认档在 catalog 里不存在时，换成一个真实存在的。**
    ///
    /// `settings.yaml` 里可能留着一个已经被删掉的档位名（引擎升级、插件改配置
    /// 都会留下这种僵尸值）。它不报错，只是**每次新建会话都回落到引擎默认值**。
    ///
    /// **不写死任何档位名。** 判据只有一条：`defaultPreset` 在 `presets` 里吗？
    /// 不在就挑 `presets` 第一个（顺序是引擎给的）写回去。
    ///
    /// **只修一次，之后尊重用户。** 照鱼袋 `permission-default.mjs` 的
    /// 「once per install + marker」—— 用户手动选什么是他的事，
    /// 重启后不该被我们改回去
    ///
    /// - Parameter force: 忽略标记强制核一遍
    /// - Returns: 修过就返回换成了哪一档，没修返回 nil
    @discardableResult
    func healDefaultPresetIfUnknown(force: Bool = false) async -> AgentMode? {
        if !force, UserDefaults.standard.bool(forKey: Self.presetHealedKey) { return nil }
        guard !presets.isEmpty else { return nil }
        let cur = defaultPreset
        // 空 = 引擎没配过，它会按沙箱/审批的组合自己推一个，不用管
        guard !cur.isEmpty else { return nil }
        if presets.contains(where: { $0.value == cur }) {
            UserDefaults.standard.set(true, forKey: Self.presetHealedKey)
            return nil
        }
        // 僵尸值：挑引擎清单里的第一个
        guard let target = presets.first(where: { defaultValues.contains($0.value) }) else { return nil }
        if await select(target.value) != nil { return nil }
        UserDefaults.standard.set(true, forKey: Self.presetHealedKey)
        return target
    }

    /// 「默认权限档已经核过一次」的标记。见 `healDefaultPresetIfUnknown`
    static let presetHealedKey = "near.engine.presetHealed"

    // MARK: 错误文案

    private static func describe(_ error: Error) -> String {
        if let failure = error as? EngineStateFailure { return failure.message }
        if let urlError = error as? URLError {
            return "连不上引擎：\(urlError.localizedDescription)"
        }
        return error.localizedDescription
    }
}
