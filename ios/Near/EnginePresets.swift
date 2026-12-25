import Foundation
import Combine

// MARK: - 新会话的「模式」= 引擎的 agent preset（不是前端编的）
//
// 主人要的原话：「新会话的模式应该是预设的，后端有什么预设就显示什么」。
//
// 引擎里这个东西叫 **agent preset**（`@deepseek-ai/dsh-agent-preset-registry`），
// 是 YAML 声明的一套插件组合 —— 换一个 preset，整个 Agent 的组成就变了。
// 它对外就三个 Remote 方法（`lib/index.js` 的 `@Remote(...)` 实证）：
//
//   agentPresets/list    → { presets: [{ id, name?, description?, isDefault, broken? }] }
//                          name 缺省时用 id 顶；broken 有值表示这个 preset 组不起来
//   agentPresets/read    → 一个 preset 的 YAML 全文（只给人看）
//   agentPresets/select  → 换默认 preset
//
// `session/create` 也认 `agentPreset` 参数（`session-controller` 的 schema 实证），
// 会话投影里同样有 `agentPreset` 字段。
//
// ## 跟「访问模式」不是一回事，别再混
//
//   访问模式  = 沙箱模式 × 审批策略（`permissionPresets/catalog`，只有三档）
//   模式      = agent preset（引擎声明几套就有几套，名字都是引擎给的）
//
// 以前这两样在界面上挤在同一个「访问模式」里，于是要么只剩三档硬编码的
// read-only / workspace-write / danger-full-access，要么摆出四个前端编的假选项。
// 现在分开：这颗 selector 只显示 preset，档位全是引擎给的。
@MainActor
final class EnginePresets: ObservableObject {

    static let shared = EnginePresets()

    private init() {}

    // MARK: 对外状态

    /// 引擎声明的全部 preset（顺序照引擎给的 `order`）
    @Published private(set) var presets: [AgentPreset] = []
    /// 引擎当前的默认 preset（新会话不指定就用它）
    @Published private(set) var defaultId: String = ""
    /// 这一屏那条会话实际在跑哪个 preset（会话投影 `agentPreset`）
    @Published private(set) var sessionId: String = ""
    /// 最近一次读失败的原因
    @Published private(set) var lastError: String?
    @Published private(set) var lastWriteError: String?
    @Published private(set) var loading = false

    /// 用户在界面上选的、**下一个新会话**要用哪个 preset。
    ///
    /// 空串 = 没选过，交给引擎用它自己的默认档。
    ///
    /// 为什么要单独存一份而不是直接改引擎默认：引擎的
    /// `agentPresets/select` 是按会话切的，会话开过第一轮就 `agent-preset/locked`
    /// （registry 里 `turnBoundaryOf` 那段实证）。而主人要的是「新会话按我选的模式开」
    /// —— 那只能在 `session/create` 那一下把 `agentPreset` 带进去（见
    /// `EngineChatService.ensureSession`）。所以选择在这儿记着，等真建会话时用
    ///
    /// **存两份**：这一份给 UI（`@Published`），`PresetChoice` 那个加锁盒子给
    /// `EngineChatService`（它不在主线程上下文，直接读 @MainActor 属性编不过）
    @Published var wantedForNewSession: String = "" {
        didSet { PresetChoice.shared.store(wantedForNewSession) }
    }

    /// 界面上该显示哪一个：
    ///   用户选过 → 用它（那是**下一个新会话**要用的）
    ///   会话有值 → 用它（这条会话真的在跑的）
    ///   都没有   → 用引擎默认
    ///   还都没有 → 占位
    var current: AgentPreset {
        let id = !wantedForNewSession.isEmpty ? wantedForNewSession
               : (!sessionId.isEmpty ? sessionId : defaultId)
        guard !id.isEmpty else { return .unknown }
        if let hit = presets.first(where: { $0.id == id }) { return hit }
        // 引擎认这个 id 但清单里没有（刚被删掉 / list 还没刷新）：
        // 照 id 显示，不编名字
        return AgentPreset(id: id, name: id, desc: nil, isDefault: false, broken: nil)
    }

    /// 这颗 selector 改的是不是「只对新会话生效」。
    /// true = 这条会话已经有自己的 preset，换它要新开一条
    var isSessionScoped: Bool { !sessionId.isEmpty }

    /// 引擎回填：这条会话实际在跑哪个 preset
    func noteSessionPreset(_ id: String) {
        if sessionId != id { sessionId = id }
    }

    // MARK: 读

    /// 拉 preset 清单
    func refreshList() async {
        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else {
            lastError = "引擎没跑（没有 baseUrl / token），预设读不到"
            return
        }
        guard !loading else { return }
        loading = true
        defer { loading = false }

        do {
            let reply = try await EngineState.shared.httpClient.call(
                base: base,
                token: token,
                endpoint: "agentPresets/list",
                args: [:]
            )
            guard let value = reply.value as? [String: Any],
                  let rows = value["presets"] as? [[String: Any]] else {
                lastError = "agentPresets/list 回的形状不对"
                return
            }
            // 空串当没有 —— 引擎有时候给 `name: ""`（YAML 里写了没填），
            // 那种情况该退回 id，不该在界面上显示一片空白
            let list: [AgentPreset] = rows.compactMap { row -> AgentPreset? in
                func text(_ key: String) -> String? {
                    guard let s = row[key] as? String else { return nil }
                    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    return t.isEmpty ? nil : t
                }
                guard let id = text("id") else { return nil }
                return AgentPreset(id: id,
                                   name: text("name") ?? id,
                                   desc: text("description"),
                                   isDefault: row["isDefault"] as? Bool == true,
                                   broken: text("broken"))
            }
            presets = list
        defaultId = list.first(where: { $0.isDefault })?.id ?? ""
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }
    }

    /// 读这一屏那条会话在跑哪个 preset（会话投影）
    func refreshSession(_ id: String) async {
        guard !id.isEmpty else { sessionId = ""; return }
        guard let app = AppStore.shared, app.sessionId == id else { return }
        let generation = app.sessionGeneration
        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else { return }
        do {
            let reply = try await EngineState.shared.httpClient.call(
                base: base,
                token: token,
                endpoint: "session/projections",
                args: ["request": ["sessionId": id]]
            )
            guard !Task.isCancelled, generation == app.sessionGeneration, app.sessionId == id,
                  let value = reply.value as? [String: Any],
                  let values = value["values"] as? [String: Any] else { return }
            sessionId = (values["agentPreset"] as? String) ?? ""
        } catch {
            guard !Task.isCancelled, generation == app.sessionGeneration, app.sessionId == id else { return }
            lastError = Self.describe(error)
        }
    }

    /// 一刀拉齐
    func refresh(sessionId id: String) async {
        await refreshList()
        await refreshSession(id)
    }

    // MARK: 写

    /// 换「下一个新会话用哪个 preset」。
    ///
    /// **不调引擎。** 引擎的 `agentPresets/select` 是按会话切的，而且
    /// 会话开过第一轮就 `agent-preset/locked`（registry 里 `turnBoundaryOf`
    /// 那段实证）。主人要的是「新会话按我选的模式开」—— 那只能在
    /// `session/create` 那一下把 `agentPreset` 带进去（见 `EngineChatService.ensureSession`）。
    ///
    /// 所以这里只记一个「下一轮用哪个」，建会话时读它。
    /// 界面要把这层意思说出来，别让人以为当场生效。
    @discardableResult
    func choose(_ id: String) -> String? {
        guard !id.isEmpty else { return "空的预设，没记" }
        guard presets.contains(where: { $0.id == id }) else {
            let why = "引擎的清单里没有「\(id)」这个预设，没记"
            lastWriteError = why
            return why
        }
        lastWriteError = nil
        if wantedForNewSession != id { wantedForNewSession = id }
        return nil
    }

    private static func describe(_ error: Error) -> String {
        if let failure = error as? EngineStateFailure { return failure.message }
        if let urlError = error as? URLError {
            return "连不上引擎：\(urlError.localizedDescription)"
        }
        return error.localizedDescription
    }
}

// MARK: - 一个 preset

/// 一个 agent preset。**字段全是引擎给的**，这里一个中文名都不编。
struct AgentPreset: Identifiable, Equatable {
    /// 稳定标识，也是 name 缺省时的兜底显示名
    var id: String
    var name: String
    /// 引擎给的一句话说明（可能没有）
    var desc: String?
    /// 新会话不指定 preset 时是不是用它
    var isDefault: Bool
    /// 有值 = 这个 preset 组不起来，值是原因
    var broken: String?

    var isUsable: Bool { broken == nil }

    /// 引擎还没给出清单时的占位。**不是一套预设**
    static let unknown = AgentPreset(id: "", name: "预设未读到",
                                     desc: nil, isDefault: false, broken: nil)
}

/// 「下一个新会话用哪个 preset」的加锁盒子。
///
/// 为什么要单独一个：`EngineChatService.ensureSession` 不在 `@MainActor`
/// 上下文里（它是并发 Task 里跑的），直接读 `EnginePresets` 那个
/// `@MainActor` 属性编不过。加锁的引用类型是两边都能安全碰的一个点
final class PresetChoice: @unchecked Sendable {

    static let shared = PresetChoice()

    private let lock = NSLock()
    private var stored = ""

    private init() {}

    var value: String {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func store(_ id: String) {
        lock.lock()
        stored = id
        lock.unlock()
    }
}
