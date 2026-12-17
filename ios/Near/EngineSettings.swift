import Foundation
import Combine

// MARK: - 设置这条线
//
// 主人原话：「按后端的来，前端做渲染事件和分发，相当于前端就是个遥控器控制后端，
// 现在感觉前端和后端根本不搭」。
//
// 所以这个文件干三件事，一件都不猜：
//   1. 把引擎 `settings/describe` 吐出来的 schema（引用表）展开成一棵能渲染的树
//   2. 把「改一个值」变成 `settings/update`，用**回包里的 view** 刷新本地，不再补一次 describe
//   3. 把 `llm-deepseek.value.models` 当模型清单 —— 那才是引擎真的支持的模型
//
// 协议是实测出来的（见 `引擎接口地图.md` 第 2 节，以及 `更新清单.md` 里那条）：
//
//   POST /api/settings/describe   args {}                     → {writable, hasDocument, namespaces:[…]}
//   POST /api/settings/update     args {ns, patch, expectedRevision} → 单个 namespaceView
//   失败也是 HTTP 200，错误在 result.error.{code,message}
//
// 两个坑，都是真踩出来的（接口地图里那两条说法跟实测不一致，以这里为准）：
//   · `expectedRevision` 传 `null` **不行** —— 实测被 `gateway/input-invalid` 拒掉
//     （"wire field expectedRevision failed boundary validation"）。必须传当前 revision
//   · `schema.uid` **不是稳定标识**：同一个 ns，每次回包的 uid 都不一样的
//     （ui-settings-general 第一次 8002、改完 14000）。只有「本次回包内」有效，
//     所以解析结果不能按 uid 跨请求缓存

// MARK: - schema 元信息

/// schema 节点的 `meta`。引擎里实际出现过的 key 只有这几种（22 个域全扫过一遍）：
/// `default / required / min / max / step / role / pattern / loose`
/// —— **没有 label、没有 description**，所以界面上的中文名只能这边自己兜
struct SettingsFieldMeta {
    var defaultValue: Any?
    var required: Bool = false
    var min: Double?
    var max: Double?
    var step: Double?
    /// 目前只见过 `credential-ref`（apiKeyEnv 那种），意思是「这个字段存的是凭据名不是凭据本体」
    var role: String?
    var patternSource: String?

    init(raw: Any?) {
        guard let dict = raw as? [String: Any] else { return }
        defaultValue = dict["default"]
        required = (dict["required"] as? Bool) ?? false
        min = SettingsJSON.number(dict["min"])
        max = SettingsJSON.number(dict["max"])
        step = SettingsJSON.number(dict["step"])
        role = dict["role"] as? String
        if let pattern = dict["pattern"] as? [String: Any] {
            patternSource = pattern["source"] as? String
        }
    }

    /// 有 min/max 且跨度不大，才值得上滑杆；不然一个 0…9e15 的滑杆等于没有
    var sliderRange: ClosedRange<Double>? {
        guard let lo = min, let hi = max, hi > lo, hi - lo <= 2_000 else { return nil }
        return lo...hi
    }
}

// MARK: - schema 节点

/// 展开后的 schema 节点。**用 class 而不是 struct**：
/// `dict.inner` / `array.inner` 这类字段是直接自引用，struct 会变成无限大小
final class SettingsSchemaNode {

    enum Kind: String {
        case object, dict, array, union, constant, boolean, string, number, unknown
    }

    let kind: Kind
    /// 引擎原始 `type` 字符串。认不出来的类型也要留个话，别悄悄当 unknown
    let rawType: String
    var meta: SettingsFieldMeta = SettingsFieldMeta(raw: nil)

    /// `.object` 用
    var fields: [SettingsSchemaField] = []
    /// `.dict` / `.array` 用
    var inner: SettingsSchemaNode?
    /// `.dict` 的键类型
    var sKey: SettingsSchemaNode?
    /// `.union` 的候选
    var options: [SettingsSchemaNode] = []
    /// `.constant` 的字面值
    var constValue: Any?

    init(kind: Kind, rawType: String) {
        self.kind = kind
        self.rawType = rawType
    }

    /// 枚举值：union 且每个候选都是常量时才有意义（`ui-theme.preference` 那种）
    var enumValues: [String]? {
        guard kind == .union, !options.isEmpty else { return nil }
        var out: [String] = []
        for option in options {
            guard option.kind == .constant, let text = option.constText else { return nil }
            out.append(text)
        }
        return out
    }

    var constText: String? {
        guard let value = constValue else { return nil }
        if let s = value as? String { return s }
        if let b = value as? Bool { return b ? "true" : "false" }
        if let n = SettingsJSON.number(value) { return SettingsJSON.shortNumber(n) }
        return nil
    }

    /// `[{id, name, …}]` 这种一维数组，勉强能当只读列表展示；再深就只能给原始 JSON
    var isSimpleArray: Bool {
        guard kind == .array, let inner = inner else { return false }
        return inner.kind == .constant || inner.kind == .string || inner.kind == .number
    }

    /// 太复杂别硬做编辑器（`llm-pi-ai.providers`、`mcp-manager.servers` 属于这一类）
    var isComplex: Bool {
        switch kind {
        case .dict, .array: return true
        case .object: return !fields.isEmpty && fields.contains { $0.node.isComplex }
        case .union: return options.contains { $0.isComplex }
        default: return false
        }
    }

    /// 界面上叫它什么。引擎不给 label，只能自己兜一层——兜不住就直接摆字段名，
    /// 至少比编一个「未配置」可信
    func title(for name: String) -> String {
        SettingsNaming.label(for: name)
    }
}

struct SettingsSchemaField: Identifiable {
    var id: String { name }
    let name: String
    let node: SettingsSchemaNode
    var title: String { SettingsNaming.label(for: name) }
}

// MARK: - schema 解析（纯函数）

enum SettingsSchemaParser {

    /// 递归深度上限。实测最深的是 `llm-pi-ai`（10 层），留宽到 32；
    /// 真有环也不至于把栈踩穿
    static let maxDepth = 32

    /// 单个 schema 最多展开这么多节点。实测最大 `llm-pi-ai` 是 328 个
    static let maxNodes = 5000

    /// 把一个 `{uid, refs:{…}}` 引用表展开成一棵树。
    ///
    /// **纯函数**：不碰任何全局状态，同样的输入永远同样的输出（字段顺序按名字排，
    /// 因为 `[String: Any]` 的遍历顺序本身是随机的，不排一下每次刷新界面都抖）
    static func parse(_ raw: Any?) -> SettingsSchemaNode? {
        guard let dict = raw as? [String: Any] else { return nil }
        let refs = dict["refs"] as? [String: Any] ?? [:]
        guard let uid = SettingsJSON.intValue(dict["uid"]) else { return nil }
        var path: Set<String> = []
        var budget = maxNodes
        return walk(id: "\(uid)", refs: refs, path: &path, depth: 0, budget: &budget)
    }

    private static func walk(id: String,
                             refs: [String: Any],
                             path: inout Set<String>,
                             depth: Int,
                             budget: inout Int) -> SettingsSchemaNode {
        // 环：引用表里 A→B→A。截断成 unknown，界面上显示"引用成环"，
        // 而不是让解析器转圈转到天荒地老
        if path.contains(id) {
            return SettingsSchemaNode(kind: .unknown, rawType: "cycle")
        }
        guard depth < maxDepth, budget > 0 else {
            return SettingsSchemaNode(kind: .unknown, rawType: "depth-limit")
        }
        guard let dict = refs[id] as? [String: Any] else {
            return SettingsSchemaNode(kind: .unknown, rawType: "missing-ref")
        }

        budget -= 1
        path.insert(id)
        defer { path.remove(id) }

        let rawType = dict["type"] as? String ?? "unknown"
        let node: SettingsSchemaNode
        switch rawType {
        case "object":
            node = SettingsSchemaNode(kind: .object, rawType: rawType)
            let dictFields = dict["dict"] as? [String: Any] ?? [:]
            // 这里不用 compactMap 的元组解构（Swift 4 之后闭包参数不支持解构），
            // 而且走 for 循环才能在闭包外安全地把 inout 的 path / budget 传下去
            var fields: [SettingsSchemaField] = []
            for (name, ref) in dictFields {
                guard let childId = SettingsJSON.intValue(ref) else { continue }
                let child = walk(id: "\(childId)", refs: refs, path: &path,
                                 depth: depth + 1, budget: &budget)
                fields.append(SettingsSchemaField(name: name, node: child))
            }
            // 字典遍历顺序本身是随机的，不排一下每次刷新界面字段顺序都会抖
            node.fields = fields.sorted { $0.name < $1.name }

        case "dict":
            node = SettingsSchemaNode(kind: .dict, rawType: rawType)
            if let innerId = SettingsJSON.intValue(dict["inner"]) {
                node.inner = walk(id: "\(innerId)", refs: refs, path: &path,
                                  depth: depth + 1, budget: &budget)
            }
            if let keyId = SettingsJSON.intValue(dict["sKey"]) {
                node.sKey = walk(id: "\(keyId)", refs: refs, path: &path,
                                 depth: depth + 1, budget: &budget)
            }

        case "array":
            node = SettingsSchemaNode(kind: .array, rawType: rawType)
            if let innerId = SettingsJSON.intValue(dict["inner"]) {
                node.inner = walk(id: "\(innerId)", refs: refs, path: &path,
                                  depth: depth + 1, budget: &budget)
            }

        case "union":
            node = SettingsSchemaNode(kind: .union, rawType: rawType)
            let list = dict["list"] as? [Any] ?? []
            var options: [SettingsSchemaNode] = []
            for item in list {
                guard let childId = SettingsJSON.intValue(item) else { continue }
                options.append(walk(id: "\(childId)", refs: refs, path: &path,
                                    depth: depth + 1, budget: &budget))
            }
            node.options = options

        case "const":
            node = SettingsSchemaNode(kind: .constant, rawType: rawType)
            node.constValue = dict["value"]

        case "boolean":
            node = SettingsSchemaNode(kind: .boolean, rawType: rawType)

        case "string":
            node = SettingsSchemaNode(kind: .string, rawType: rawType)

        case "number":
            node = SettingsSchemaNode(kind: .number, rawType: rawType)

        default:
            node = SettingsSchemaNode(kind: .unknown, rawType: rawType)
        }

        node.meta = SettingsFieldMeta(raw: dict["meta"])
        return node
    }
}

// MARK: - 一个配置域

struct SettingsNamespace: Identifiable {

    var id: String { ns }

    let ns: String
    let autoGenerate: Bool
    /// 合并后的生效值（base 打底 + user 覆盖）。界面显示就用它
    let value: [String: Any]
    /// 引擎默认值
    let base: [String: Any]
    /// 用户改过的部分
    let user: [String: Any]
    /// `live` = 改了立即生效
    let applies: String
    /// 乐观锁版本。写的时候必须带上
    let revision: Int
    /// 敏感字段**只有 set 布尔**，值永远读不回来（引擎侧 redactSecrets）。
    /// 键是路径拼起来的，例如 `apiKey`
    let secrets: [String: Bool]
    let schema: SettingsSchemaNode?
    /// 原始 schema 引用表，只给「原始 JSON」那个入口用
    let rawSchema: Any?
    let root: SettingsSchemaNode?

    var isLive: Bool { applies == "live" }

    /// 回包里的整个 namespace 对象转成能摆出来的 JSON 文本
    func rawJSON() -> String {
        var dict: [String: Any] = [
            "ns": ns,
            "applies": applies,
            "revision": revision
        ]
        dict["value"] = value
        dict["base"] = base
        dict["user"] = user
        return SettingsJSON.pretty(dict) ?? "{}"
    }

    func rawSchemaJSON() -> String {
        guard let raw = rawSchema else { return "{}" }
        return SettingsJSON.pretty(raw) ?? "{}"
    }

    /// 这个字段是不是凭据：是的话界面只许显示「已设置 / 未设置」
    func secretState(_ path: String) -> Bool? { secrets[path] }

    /// 字段有没有被用户改过（界面可以标「改过」）
    func isUserSet(_ field: String) -> Bool { user[field] != nil }
}

extension SettingsNamespace {

    static func parse(_ raw: Any) -> SettingsNamespace? {
        guard let dict = raw as? [String: Any],
              let ns = dict["ns"] as? String else { return nil }

        let value = dict["value"] as? [String: Any] ?? [:]
        let base = dict["base"] as? [String: Any] ?? [:]
        let user = dict["user"] as? [String: Any] ?? [:]

        var secrets: [String: Bool] = [:]
        if let list = dict["secrets"] as? [[String: Any]] {
            for item in list {
                let path = (item["path"] as? [Any] ?? []).compactMap { $0 as? String }
                guard !path.isEmpty else { continue }
                secrets[path.joined(separator: ".")] = (item["set"] as? Bool) ?? false
            }
        }

        let rawSchema = dict["schema"]
        let root = SettingsSchemaParser.parse(rawSchema)

        return SettingsNamespace(
            ns: ns,
            autoGenerate: (dict["autoGenerate"] as? Bool) ?? false,
            value: value,
            base: base,
            user: user,
            applies: (dict["applies"] as? String) ?? "",
            revision: SettingsJSON.intValue(dict["revision"]) ?? 0,
            secrets: secrets,
            schema: root,
            rawSchema: rawSchema,
            root: root
        )
    }
}

// MARK: - 模型清单（来自 llm-deepseek.value.models）

/// 引擎真的支持的模型。
/// `modelId` 就是写进 `agent-default-model.model` 的那个值
struct EngineModelEntry: Identifiable, Equatable {
    /// **`Identifiable.id` 用复合键 `provider/model`。**
    ///
    /// 以前 `id` 直接是模型 id，`ForEach(catalog)` 的 id 也就是它。
    /// 但不同 provider 可能都有同名模型（`deepseek-chat` 好几家都有）——
    /// `ForEach` 遇到重复 id 不报错，静默跳过那几行、或者复用错视图。
    /// 所以身份必须是复合的；真正发出去的那个值单独叫 `modelId`
    var id: String { uniqueId }
    /// 写进 `agent-default-model.model` 的那个值
    let modelId: String
    let name: String
    let contextWindow: Double?
    let description: String?
    let inputModalities: [String]

    /// **这个模型属于哪个 provider。**
    ///
    /// `agent-default-model` 有两个字段：`provider` + `model`，**必须配套写**。
    /// 只写 model 不写 provider，引擎会拿旧的 provider 去配新模型
    var provider: String = ""

    /// 引擎给的 provider 分组名（`session/modelCatalog` 的 `groups[].name`）。
    /// 只用于界面显示，判等不参与 —— 引擎改个显示名不该让列表重排
    var groupName: String = ""

    /// `provider/model`，唯一
    var uniqueId: String { provider.isEmpty ? modelId : provider + "/" + modelId }

    /// 卡片上第三行。引擎给了就照实说，没给就只说上下文长度
    var summary: String {
        var parts: [String] = []
        if let cw = contextWindow, cw > 0 {
            parts.append(SettingsJSON.shortCount(cw) + " 上下文")
        }
        if !inputModalities.isEmpty {
            parts.append(inputModalities.joined(separator: "+"))
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 引擎设置的数据层

@MainActor
final class EngineSettings: ObservableObject {

    static let shared = EngineSettings()

    // MARK: 对外状态

    /// 22 个配置域，按引擎给的顺序（describe 的顺序本身是稳定的，别自己排）
    @Published private(set) var namespaces: [SettingsNamespace] = []
    @Published private(set) var writable = false
    @Published private(set) var hasDocument = false
    @Published private(set) var loading = false

    /// 最近一次失败的原因。**不静默吞**：引擎没跑、cookie 过期、result.ok=false 都落这儿
    @Published private(set) var lastError: String?
    @Published private(set) var updatedAt: Date?

    /// 正在写哪个 ns（界面上给那一段压个进度）
    @Published private(set) var writingNamespace: String?

    /// 最近一次写的失败原因（按 ns 存），配合 toast 用
    @Published private(set) var lastWriteError: String?

    private let rpc = SettingsRPCClient()

    private init() {}

    // MARK: 读

    /// 正在跑的那一次 refresh。并发调用者**等同一个 Task**，而不是空跑返回。
    ///
    /// 原来这里是 `guard !loading else { return }` —— 并发调用方拿到的是
    /// 「什么都没发生」，而调用方（`NearMCPRegister.sync` 要判 mcp-manager
    /// 这个域在不在）会据此认为「namespaces 就是空的」。
    /// 引擎变 `.running` 那一刻 `AppStore` 和 `NearApp` 两条链都会 refresh，
    /// 撞上就是必现
    private var refreshInFlight: Task<Void, Never>?
    /// 正在跑的那一次 refresh 的票号。
    ///
    /// **`Task` 不能直接用 `==` 比**（它不 Equatable），所以用一张票：
    /// 只有「自己起的那一趟」才清 `refreshInFlight`，
    /// 否则会把别人刚起的那份清掉、下一轮又多起一次
    private var refreshTicket: UInt64 = 0

    /// 拉一次 `settings/describe`。
    ///
    /// 不抛错：失败落 `lastError`，界面只读 `namespaces` / `lastError` 两个状态
    func refresh() async {
        if let running = refreshInFlight {
            await running.value
            return
        }
        refreshTicket &+= 1
        let mine = refreshTicket
        let task = Task { @MainActor in await self.performRefresh() }
        refreshInFlight = task
        await task.value
        if refreshTicket == mine { refreshInFlight = nil }
    }

    private func performRefresh() async {
        // **不再需要 `guard !loading`。** 它原来是为了防重入，而现在
        // `refresh()` 已经把并发调用者并到同一个 Task 上了 —— 这层已经串行。
        // 留着它反而是个坑：一旦某条路径绕过 `refresh()` 直接进来，
        // 它又会「静默空跑」，而那正是要修的病
        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else {
            lastError = "引擎没跑（没有 baseUrl / token），设置读不到"
            return
        }

        loading = true
        defer { loading = false }

        do {
            let reply = try await rpc.call(base: base, token: token,
                                           endpoint: "settings/describe", args: [:])
            guard let dict = reply.value as? [String: Any] else {
                throw SettingsRPCFailure(code: "bad-envelope", message: "describe 回包不是对象")
            }
            writable = (dict["writable"] as? Bool) ?? false
            hasDocument = (dict["hasDocument"] as? Bool) ?? false
            let list = dict["namespaces"] as? [Any] ?? []
            namespaces = list.compactMap { SettingsNamespace.parse($0) }
            updatedAt = Date()
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }
    }

    func namespace(_ name: String) -> SettingsNamespace? {
        namespaces.first { $0.ns == name }
    }

    // MARK: 值

    func string(_ ns: String, _ field: String) -> String? {
        namespace(ns)?.value[field] as? String
    }

    func bool(_ ns: String, _ field: String) -> Bool? {
        namespace(ns)?.value[field] as? Bool
    }

    func number(_ ns: String, _ field: String) -> Double? {
        SettingsJSON.number(namespace(ns)?.value[field])
    }

    // MARK: 写

    /// 改一个值。**成功返回 nil，失败返回一句能直接摆给人看的话**。
    ///
    /// 成功后用回包里的 view 直接替换本地那一条（引擎就是这么设计的：
    /// update 回的是写后的整个 namespaceView，不用再 describe 一遍）
    @discardableResult
    func update(ns: String, patch: [String: Any]) async -> String? {
        guard writable else {
            let text = "引擎说设置是只读的（writable=false）"
            lastWriteError = text
            return text
        }
        guard let current = namespace(ns) else {
            let text = "本地没有 \(ns) 这个配置域，先刷新一次"
            lastWriteError = text
            return text
        }
        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else {
            let text = "引擎没跑，改不了"
            lastWriteError = text
            return text
        }

        writingNamespace = ns
        defer { writingNamespace = nil }

        do {
            let args: [String: Any] = [
                "ns": ns,
                "patch": patch,
                // 实测：传 null 会被 gateway/input-invalid 拒掉，必须带当前 revision
                "expectedRevision": current.revision
            ]
            let reply = try await rpc.call(base: base, token: token,
                                           endpoint: "settings/update", args: args)
            guard let updated = SettingsNamespace.parse(reply.value) else {
                throw SettingsRPCFailure(code: "bad-envelope", message: "update 回包认不出来")
            }
            apply(updated)
            lastWriteError = nil
            return nil
        } catch {
            let failure = error as? SettingsRPCFailure

            // 冲突：别人（网页端 / 另一个 App）先改了，revision 对不上。
            // 这时候重读一遍把最新值拿回来，界面就能显示"现在到底是什么"，再让人重试
            if failure?.code == "settings/conflict" {
                await refresh()
                let text = "这条设置刚被别处改过（版本冲突），已经重新读了一遍，再点一次"
                lastWriteError = text
                return text
            }

            let text = Self.describe(error)
            lastWriteError = text
            return text
        }
    }

    /// **写设置被引擎的锁挡住时，清锁再试一次。**
    ///
    /// 真机（2026-12-17）：`settings/update` 回
    /// `settings/rejected: atomic-write: timed out waiting for the writer lock at
    /// .../profiles/web/package.json.lock` —— 上一轮进程被 iOS 杀掉留下一把
    /// 永远接管不掉的锁（详见 NearEngineLocks 注释）。
    ///
    /// 这里在 `update` 失败且文案里带 "timed out waiting for the writer lock at " 时，
    /// 把报错里那个锁文件删掉，重建一次 namespace 快照，再 update 一次。
    /// 不是万能：如果引擎这边真有合法持有者，删了它下一次更新会自己重建锁。
    @discardableResult
    func updateRecoveringLock(ns: String, patch: [String: Any]) async -> String? {
        if let first = await update(ns: ns, patch: patch) {
            if let r = first.range(of: "timed out waiting for the writer lock at ") {
                let path = String(first[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if NearEngineLocks.clearLock(namedIn: "timed out waiting for the writer lock at " + path) {
                    NSLog("[near-settings] 删掉了卡死的锁 \(path)，重试一次 settings/update")
                    return await update(ns: ns, patch: patch)
                }
            }
            return first
        }
        return nil
    }

    /// 单字段便捷写
    @discardableResult
    func set(ns: String, field: String, value: Any) async -> String? {
        await update(ns: ns, patch: [field: value])
    }

    /// 回退成引擎默认值：把 base 里那个字段写回去
    @discardableResult
    func restore(ns: String, field: String) async -> String? {
        guard let current = namespace(ns) else { return "本地没有 \(ns) 这个配置域" }
        guard let fallback = current.base[field] else {
            return "\(ns).\(field) 在引擎默认值里没有这一项，没法回退"
        }
        return await update(ns: ns, patch: [field: fallback])
    }

    /// 用一条新的 namespaceView 替换本地缓存里的同一条
    private func apply(_ updated: SettingsNamespace) {
        if let index = namespaces.firstIndex(where: { $0.ns == updated.ns }) {
            namespaces[index] = updated
        } else {
            namespaces.append(updated)
        }
    }

    // MARK: 模型

    /// **引擎当前真的能路由的模型清单**（`session/modelCatalog`）。
    ///
    /// 这个接口的注释原话：
    ///   "Describe every currently routable model for Host-generation selectors."
    ///
    /// 回包（`dsh-api-session-controller/lib/typert.host.js:902` 的 schema 实证）：
    ///   · `default`            `{provider, model, reasoningEffort?}` —— 引擎当前的默认
    ///   · `routableProviders`  `[String]` —— **至少有一个当前可用模型的 provider**
    ///   · `groups[]`           `{id, name, models:[{id, name, description?, reasoning?}]}`
    ///   · `failures[]`         `{id, name, message}` —— 哪个 provider 起不来、为什么
    ///
    /// **为什么只能用它，不能自己从 settings 拼：**
    ///
    /// 以前这里是扫 `settings/describe` 里所有 `llm-*` 命名空间的 `models` /
    /// `providers` 字典，然后猜 provider 名（`llm-deepseek` 去掉 `llm-` →
    /// `deepseek`）。**猜错了，引擎直接回**：
    ///   `no adapter registered for provider "deepseek"`（NO_ADAPTER）
    ///
    /// 因为两套适配器的命名规则根本不同：`dsh-llm-deepseek-api-key` 里写死
    /// `const PROVIDER = "deepseek-official"`，而 `dsh-llm-pi-ai` 用的是
    /// `config.providers` 的字典键。**命名空间名 ≠ 适配器注册名。**
    ///
    /// 这个接口直接给「能路由的」，所以：
    ///   ① 不会写出 NO_ADAPTER
    ///   ② 不用写死任何 provider 或模型名
    ///   ③ 名字和说明都是引擎给的
    ///   ④ 起不来的 provider 出现在 `failures` 里，可以如实显示
    @Published private(set) var modelCatalog: [EngineModelEntry] = []
    /// **清单为什么是空的。**
    ///
    /// 界面上一句「引擎没给模型清单」把两件事混成了一件：
    ///   · 引擎真没模型（要去配 provider / key）
    ///   · 请求被拒 / 引擎没起（要去修别的地方）
    /// 这两件治的方向完全相反。所以失败原因单独存一份给界面读
    @Published private(set) var modelCatalogError: String?
    /// 引擎报的「这个 provider 起不来」的原因（`failures`）
    @Published private(set) var modelFailures: [String] = []
    /// 引擎当前的默认 provider + model（`default`）
    @Published private(set) var engineDefaultProvider: String = ""
    @Published private(set) var engineDefaultModel: String = ""

    /// 拉 `session/modelCatalog`（引擎起来后调一次，模型页打开时也可重拉）
    @MainActor
    func refreshModelCatalog() async {
        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else {
            lastWriteError = "引擎没跑，模型清单读不到"
            return
        }
        do {
            let reply = try await EngineState.shared.httpClient.call(
                base: base, token: token,
                endpoint: "session/modelCatalog",
                // **args 必须是空对象，不能包一层 `_request`。**
                //
                // 这个接口的 descriptor 是 `parameters: []`
                // （`dsh-api-session-controller/lib/typert.host.js:2200-2212`），
                // 严格字段匹配 —— 多一个字段就直接回：
                //   `gateway/arguments-invalid: unexpected "_request"`
                //
                // 我原来这里是照 `session/list` 抄的 `["_request": [:]]`。
                // 但那是**另一个接口**的要求（`session/list` 确实要 `_request`，
                // 少了会报 `missing "_request"`）。抄错一次的结果是：
                // 清单永远是空 → 面板只渲染一行「引擎没给模型清单」→ 主人点不到任何模型
                // （他的原话：「在前端换不了模型」「前端显示模型 引擎没报」）
                args: [:]
            )
            guard let value = reply.value as? [String: Any] else {
                // **不许静默 return。** 原来这里连 lastWriteError 都不写，
                // 界面上「引擎没给模型清单」和「RPC 被拒」长得一模一样，
                // 排查时只能靠猜
                lastWriteError = "modelCatalog 回包不是对象（引擎版本对不上？）"
                return
            }
            var out: [EngineModelEntry] = []
            for group in value["groups"] as? [[String: Any]] ?? [] {
                let gid = group["id"] as? String ?? ""
                let gname = group["name"] as? String ?? gid
                for item in group["models"] as? [[String: Any]] ?? [] {
                    guard let mid = item["id"] as? String, !mid.isEmpty else { continue }
                    var e = EngineModelEntry(
                        modelId: mid,
                        name: (item["name"] as? String) ?? mid,
                        contextWindow: nil,
                        description: item["description"] as? String,
                        inputModalities: []
                    )
                    // **provider 用 group.id** —— 那是引擎自己认的路由名，
                    // 不是我从命名空间拼的
                    e.provider = gid
                    e.groupName = gname
                    out.append(e)
                }
            }
            modelCatalog = out
            modelCatalogError = out.isEmpty ? "引擎回了清单，但里面一个模型都没有" : nil
            modelFailures = (value["failures"] as? [[String: Any]] ?? []).compactMap { f in
                guard let n = f["name"] as? String ?? (f["id"] as? String) else { return nil }
                let m = (f["message"] as? String) ?? ""
                return m.isEmpty ? n : n + "：" + m
            }
            if let d = value["default"] as? [String: Any] {
                engineDefaultProvider = d["provider"] as? String ?? ""
                engineDefaultModel = d["model"] as? String ?? ""
            }
        } catch {
            // **失败要说清是失败。** 界面上「引擎没模型」和「RPC 被拒」
            // 是两件完全不同的事（一个要换模型、一个要修请求），
            // 原来两种都显示成同一句「引擎没给模型清单」
            let why = Self.describe(error)
            modelCatalogError = "清单拉不到：\(why)"
            lastWriteError = why
        }
    }
    var currentProvider: String? { string("agent-default-model", "provider") }
    var currentModelId: String? { string("agent-default-model", "model") }
    var currentReasoningEffort: String? { string("agent-default-model", "reasoningEffort") }

    /// **当前模型在清单里的那一条。**
    ///
    /// 判据要跟 `EngineModelEntry` 的身份一致：**provider + modelId 两样都得上**。
    /// 只比 `modelId` 的话，两家 provider 有同名模型时会拿到别人家那一条，
    /// 界面上就显示成「用它」但其实 provider 不对
    var currentModelEntry: EngineModelEntry? {
        guard let id = currentModelId, !id.isEmpty else { return nil }
        let prov = currentProvider ?? ""
        if let hit = modelCatalog.first(where: { $0.modelId == id && $0.provider == prov }) {
            return hit
        }
        // provider 没配上（引擎给的 settings 里 provider 空）→ 退回只比 modelId，
        // 但只有唯一一条命中才算，有歧义就老实返回 nil 让界面显示原始 id
        let loose = modelCatalog.filter { $0.modelId == id }
        return loose.count == 1 ? loose[0] : nil
    }

    /// 切模型 = 一次 `settings/update("agent-default-model", {"provider":…, "model": id})`
    ///
    /// **provider 必须一起写。** 这两个字段是配套的，只改 model 会报
    /// `pi-ai provider "a" has no configured model "deepseek-flash"` ——
    /// 引擎拿旧 provider 去配新模型，找不到就整轮起不来（新会话直接砖）
    @discardableResult
    func selectModel(_ id: String, provider: String) async -> String? {
        guard !id.isEmpty else { return "模型 id 是空的，没发出去" }
        var patch: [String: Any] = ["model": id]
        if !provider.isEmpty { patch["provider"] = provider }
        return await update(ns: "agent-default-model", patch: patch)
    }

    /// 按唯一键（`provider/model`）切模型
    @discardableResult
    func selectModel(_ entry: EngineModelEntry) async -> String? {
        await selectModel(entry.modelId, provider: entry.provider)
    }

    /// **自愈：当前默认模型引擎路由不了时，换成引擎说能路由的那一条。**
    ///
    /// 报错演进（每一步都是真实回包）：
    ///   `pi-ai provider "a" has no configured model "deepseek-flash"`  (UNKNOWN_MODEL)
    ///   `no adapter registered for provider "deepseek"`                (NO_ADAPTER)
    ///
    /// 所以判据不能再靠「清单里有没有这个名字」—— 清单可能是我自己拼错的。
    /// 现在唯一依据是 **`session/modelCatalog` 的 `default`**：
    /// 引擎自己报「我现在默认用哪个 provider + model」。
    /// 那个值它自己算出来的，一定路由得通。本地记的跟它不一样就用它的。
    ///
    /// **只修一次，之后尊重用户。** 照鱼袋 `permission-default.mjs` 的
    /// 「once per install + marker」：修完在本地留个标记，以后哪怕又对不上也不自动改。
    /// 不这样的话，用户故意选一个当前不可用的模型（想等它上线），
    /// 每次重启都被我们改回去，等于他的选择永远不算数。
    ///
    /// - Parameter force: 忽略标记，强制核一遍
    /// - Returns: 修过的话返回换成了哪一条，没修返回 nil
    @discardableResult
    func healDefaultModelIfUnknown(force: Bool = false) async -> EngineModelEntry? {
        let runtimeVersion = NearEngine.shared.installedVersion
        if !force, Self.alreadyHealed(runtimeVersion: runtimeVersion) { return nil }
        let catalog = modelCatalog
        guard !catalog.isEmpty else { return nil }        // 引擎没给清单，什么都别动

        let curModel = currentModelId ?? ""
        let curProv = currentProvider ?? ""
        // **两项都空 = 引擎故意没配默认模型，别动它。**
        //
        // 跟 `healDefaultPresetIfUnknown` 一个规矩：空不是「配错了」，
        // 是「没配」。引擎会自己按 provider route 推一个，客户端不该擅自写
        guard !curModel.isEmpty || !curProv.isEmpty else { return nil }

        // 已配对：这两项在清单里存在同一行 → 没问题，记一笔别再核了
        if catalog.contains(where: { $0.modelId == curModel && $0.provider == curProv }) {
            Self.markHealed(runtimeVersion: runtimeVersion)
            return nil
        }

        // **挑哪个：优先引擎自己报的 `default`。**
        //
        // `engineDefaultProvider` / `engineDefaultModel` 是 `session/modelCatalog`
        // 回包里 `default` 那一段 —— 引擎说「我现在就用这个」，那它一定
        // 路由得通。本地记的那个跟它不一样，就是本地错了。
        //
        // 退路：`default` 没给（个别版本可能没这一段），才挑清单第一条
        var target: EngineModelEntry?
        if !engineDefaultProvider.isEmpty, !engineDefaultModel.isEmpty {
            target = catalog.first(where: {
                $0.provider == engineDefaultProvider && $0.modelId == engineDefaultModel
            })
        }
        if target == nil { target = catalog.first(where: { $0.modelId == curModel }) }
        if target == nil { target = catalog[0] }
        guard let target else { return nil }

        if await selectModel(target) != nil { return nil }
        Self.markHealed(runtimeVersion: runtimeVersion)
        return target
    }

    /// 「默认模型已经核过一次」的标记。见 `healDefaultModelIfUnknown`
    static let modelHealedKey = "near.engine.modelHealed"

    /// **标记跟着 runtime 版本走，不是一辈子一次。**
    ///
    /// `modelHealedKey` 原来是个裸 bool：修过一次就永真。可里面的 provider 清单
    /// 是**runtime 自带的** —— 换一次 runtime（重装 / 升级 / 重置运行环境），
    /// `deepseek-official`「a」那套 provider 全换了，引擎默认模型可以又被写成
    /// 一个不存在的东西。那时这个标记还立着，自愈连判都不判，
    /// 主人看到的就是「一开新会话就 UNKNOWN_MODEL」，而且怎么重启都好不了。
    ///
    /// 所以把「修过」和「在哪一版 runtime 上修过」绑一起：
    /// 版本一变，标记自动失效，重新核一遍（核对了不改值，只重新打标，不花钱）
    static func healedStamp(for runtimeVersion: String?) -> String {
        (runtimeVersion?.isEmpty == false) ? runtimeVersion! : "unknown"
    }

    /// 这一版 runtime 上核过了吗
    static func alreadyHealed(runtimeVersion: String?) -> Bool {
        guard UserDefaults.standard.bool(forKey: modelHealedKey) else { return false }
        let stamp = UserDefaults.standard.string(forKey: modelHealedStampKey) ?? ""
        let want = healedStamp(for: runtimeVersion)
        // 老版本只写了 bool、没写版本号 → 当成没核过，重核一次（代价是读一次清单）
        return !stamp.isEmpty && stamp == want
    }

    /// 打标记（带上当前 runtime 版本）
    static func markHealed(runtimeVersion: String?) {
        UserDefaults.standard.set(true, forKey: modelHealedKey)
        UserDefaults.standard.set(healedStamp(for: runtimeVersion), forKey: modelHealedStampKey)
    }

    static let modelHealedStampKey = "near.engine.modelHealedVersion"

    /// 正在跑的那一次核（防重入）。`session/create` 可能被并发调用，
    /// 两个同时进来不该各自写一遍 settings —— 那会撞 revision 冲突
    private var healInFlight: Task<Void, Never>?

    /// **建会话之前调一次：确保默认模型是引擎认得的。**
    ///
    /// 为什么单独抽一个出来：`healDefaultModelIfUnknown` 只做判定的那一刻，
    /// 而这里要保证「不管谁先来，都等它跑完」。
    ///
    /// 三件事：
    ///   1. 清单还没读 → 先读一次（不然没法判）
    ///   2. 已经核过（有标记）→ 立刻返回，几乎不花时间
    ///   3. 正在核 → 等同一个 Task，不重开一份
    @MainActor
    func prepareDefaultModelForNewSession() async {
        // **判据跟 `healDefaultModelIfUnknown` 同一把尺子**（runtime 版本）。
        // 原来这里读的是裸 bool，跟那边一改就分家了：那边认为「该重核」，
        // 这边提前 return，自愈永远不会被调到
        if Self.alreadyHealed(runtimeVersion: NearEngine.shared.installedVersion) { return }
        if let running = healInFlight {
            await running.value
            return
        }
        let task = Task { @MainActor in
            // 清单是判定依据，没读到就先读（`session/modelCatalog`，
            // 引擎自己说哪些能路由）
            if self.modelCatalog.isEmpty { await self.refreshModelCatalog() }
            _ = await self.healDefaultModelIfUnknown()
        }
        healInFlight = task
        await task.value
        healInFlight = nil
    }

    /// 思考深度（`reasoningEffort`）。空串就是不让引擎挑
    @discardableResult
    func setReasoningEffort(_ value: String) async -> String? {
        await update(ns: "agent-default-model", patch: ["reasoningEffort": value])
    }

    // MARK: 错误文案

    private static func describe(_ error: Error) -> String {
        if let failure = error as? SettingsRPCFailure { return failure.display }
        if let urlError = error as? URLError { return "连不上引擎：\(urlError.localizedDescription)" }
        return error.localizedDescription
    }
}

// MARK: - 名字映射

/// 引擎不给 label / description（22 个域全扫过，meta 里就没这两个 key），
/// 所以中文名只能这边兜。兜不到就原样摆字段名 —— 那也比编一句假话强
enum SettingsNaming {

    /// 覆盖不到的字段走这个：把 camelCase 拆成空格，至少能读
    static func label(for key: String) -> String {
        if let known = table[key] { return known }
        var out = ""
        for (index, ch) in key.enumerated() {
            if index > 0, ch.isUppercase { out.append(" ") }
            out.append(ch)
        }
        return out.prefix(1).uppercased() + out.dropFirst()
    }

    /// 只说"这个字段干什么用"的一句话提示。没有就不显示
    static func hint(for key: String) -> String? { hints[key] }

    static func sectionTitle(for ns: String) -> String {
        sectionTitles[ns] ?? ns
    }

    private static let table: [String: String] = [
        "enabled": "启用",
        "provider": "服务商",
        "model": "模型",
        "reasoningEffort": "思考深度",
        "thinking": "思考",
        "maxTokens": "最大输出 token",
        "defaultContextWindow": "默认上下文窗口",
        "models": "模型清单",
        "baseURL": "接口地址",
        "apiKeyEnv": "Key 环境变量名",
        "apiKey": "API Key",
        "maxDepth": "最大嵌套深度",
        "maxActiveSubagents": "同时最多分身",
        "maxParallelToolCalls": "同时最多工具调用",
        "timeoutMs": "超时（毫秒）",
        "maxTimeoutMs": "最长超时（毫秒）",
        "maxOutputBytes": "最大输出字节",
        "maxSpillBytes": "溢出落盘上限",
        "graceMs": "收尾宽限（毫秒）",
        "pwshPath": "pwsh 路径",
        "cwd": "工作目录",
        "fetchProvider": "抓网页用的通道",
        "preference": "偏好",
        "defaultPreset": "默认档位",
        "fontSize": "字号",
        "codeFontSize": "代码字号",
        "terminalFontSize": "终端字号",
        "textFontFamily": "正文字体",
        "codeFontFamily": "代码字体",
        "terminalFontFamily": "终端字体",
        "servers": "MCP 服务",
        "providers": "模型服务商",
        "count": "返回条数",
        "searchRequestsPerSecond": "每秒搜索次数",
        "maxUses": "最多用几次",
        "busyEnter": "忙的时候回车",
        "collapseTiming": "折叠时机",
        "step": "引导进度",
        "version": "版本",
        "usage": "用量显示",
        "developerTools": "开发者工具",
        "welcomeNoticeVersion": "欢迎页版本",
        "autoUpdate": "自动更新",
        "allowedModels": "允许的模型",
        "retryPolicy": "重试策略",
        "maxImagesPerRequest": "每请求最多图片",
        "inputModalities": "输入模态"
    ]

    private static let hints: [String: String] = [
        "reasoningEffort": "留空由引擎自己挑",
        "maxDepth": "分身再往下派活的层数",
        "apiKeyEnv": "存的是环境变量名，不是 Key 本体",
        "models": "引擎支持的全部模型，改这里会动到所有会话",
        "providers": "结构太深，只读；要改去网页端",
        "servers": "结构太深，只读；要改去网页端"
    ]

    private static let sectionTitles: [String: String] = [
        "session-log-deepseek": "会话日志",
        "agent-default-model": "默认模型",
        "llm-pi-ai": "第三方模型服务商",
        "pwsh-sandbox": "命令沙箱",
        "permission": "权限",
        "subagent": "分身",
        "web": "抓网页",
        "web-search-deepseek": "联网搜索",
        "web-deepseek-api": "搜索接口",
        "agent-loop": "Agent 主循环",
        "llm-deepseek": "DeepSeek 通道",
        "llm-deepseek-account": "DeepSeek 账号",
        "subagent-model-selection-settings": "分身可用模型",
        "ui-settings-account": "账号引导",
        "mcp-manager": "MCP / 插件",
        "ui-theme": "网页端主题",
        "locale": "语言",
        "ui-settings": "网页端设置总开关",
        "ui-settings-general": "网页端通用",
        "ui-conversation": "网页端对话",
        "ui-chat": "网页端聊天",
        "agent-preset-registry": "Agent 预设"
    ]
}

// MARK: - JSON 小工具

enum SettingsJSON {

    static func number(_ any: Any?) -> Double? {
        guard let any = any, !(any is Bool) else { return nil }
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s) }
        return nil
    }

    static func intValue(_ any: Any?) -> Int? {
        guard let d = number(any) else {
            if let i = any as? Int { return i }
            return nil
        }
        return Int(d)
    }

    static func stringValue(_ any: Any?) -> String? {
        if let s = any as? String { return s }
        if let d = number(any) { return shortNumber(d) }
        if let b = any as? Bool { return b ? "true" : "false" }
        return nil
    }

    /// 数字按人能读的样子摆：整数就不带小数点
    static func shortNumber(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e15 {
            return String(Int64(value))
        }
        return String(format: "%.3f", value)
    }

    /// 大数走 k / M：1048576 → "1.0M"
    static func shortCount(_ value: Double) -> String {
        if value >= 1_000_000 { return String(format: "%.1fM", value / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fk", value / 1_000) }
        return shortNumber(value)
    }

    static func pretty(_ any: Any, limit: Int = 0) -> String? {
        guard JSONSerialization.isValidJSONObject(any) else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: any,
                                                    options: [.prettyPrinted, .sortedKeys,
                                                              .withoutEscapingSlashes]) else {
            return nil
        }
        let text = String(decoding: data, as: UTF8.self)
        guard limit > 0, text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n…（还有 \(text.count - limit) 字，点「原始」看全部）"
    }

    /// 一行摘要，给 dict/array 那些"不硬做编辑器"的字段用
    static func summary(_ any: Any?, limit: Int = 120) -> String {
        guard let any = any else { return "—" }
        if let dict = any as? [String: Any] {
            if dict.isEmpty { return "{}（空）" }
            let keys = dict.keys.sorted()
            return "{\(keys.prefix(6).joined(separator: ", "))\(keys.count > 6 ? ", …" : "")} · \(dict.count) 项"
        }
        if let array = any as? [Any] {
            if array.isEmpty { return "[]（空）" }
            return "[\(array.count) 项] " + (pretty(array, limit: limit) ?? "")
        }
        if let s = any as? String { return s.isEmpty ? "（空）" : s }
        if let d = number(any) { return shortNumber(d) }
        if let b = any as? Bool { return b ? "开" : "关" }
        return "\(any)"
    }
}

// MARK: - 最小 RPC 客户端

/// 只干一件事：发一条一元 RPC、把信封拆开。
///
/// 为什么不是直接复用 `EngineState` 里那份：那个 `EngineHTTPClient` 是 `private`，
/// 出了 `EngineState.swift` 就看不见；而 `EngineState.swift` 这轮不让动。
/// 两边共用一个 `HTTPCookieStorage`，所以握手谁都行，不会互相踢掉
private final class SettingsRPCClient {

    struct Reply {
        let value: Any
        let text: String
    }

    private let session: URLSession
    private var authedBase: String?
    private var cachedCookie = ""

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        cfg.waitsForConnectivity = false
        cfg.httpCookieStorage = HTTPCookieStorage.shared
        cfg.httpShouldSetCookies = true
        cfg.httpCookieAcceptPolicy = .always
        session = URLSession(configuration: cfg)
    }

    func call(base: String, token: String, endpoint: String, args: [String: Any]) async throws -> Reply {
        try await authorize(base: base, token: token, force: false)
        do {
            return try await post(base: base, endpoint: endpoint, args: args)
        } catch let e as SettingsRPCFailure where e == .unauthorized {
            // 引擎重启过、端口却复用了：base 没变但 cookie 已经作废。
            // 不重握一次，就会一直 401
            try await authorize(base: base, token: token, force: true)
            return try await post(base: base, endpoint: endpoint, args: args)
        }
    }

    private func authorize(base: String, token: String, force: Bool) async throws {
        if !force, authedBase == base, !cookieHeader(base: base).isEmpty { return }

        guard var comps = URLComponents(string: base) else {
            throw SettingsRPCFailure(code: "bad-base", message: "引擎地址不是合法 URL：\(base)")
        }
        comps.path = "/connect"
        comps.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "interactions", value: "answer")
        ]
        guard let url = comps.url else {
            throw SettingsRPCFailure(code: "bad-base", message: "拼不出握手地址：\(base)")
        }

        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (_, resp) = try await session.data(for: req)

        if cookieHeader(base: base).isEmpty, let http = resp as? HTTPURLResponse {
            storeCookies(from: http, url: url)
        }

        let header = cookieHeader(base: base)
        guard !header.isEmpty else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            throw SettingsRPCFailure(code: "no-cookie",
                                     message: "握手没拿到会话 cookie（HTTP \(code)），token 可能是旧的")
        }
        authedBase = base
        cachedCookie = header
    }

    private func storeCookies(from http: HTTPURLResponse, url: URL) {
        for (field, value) in http.allHeaderFields {
            guard (field as? String)?.lowercased() == "set-cookie",
                  let text = value as? String else { continue }
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": text], for: url) {
                HTTPCookieStorage.shared.setCookie(cookie)
            }
        }
    }

    private func cookieHeader(base: String) -> String {
        if let url = URL(string: base) {
            let cookies = HTTPCookieStorage.shared.cookies(for: url) ?? []
            if !cookies.isEmpty {
                return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            }
        }
        return cachedCookie
    }

    private func post(base: String, endpoint: String, args: [String: Any]) async throws -> Reply {
        guard let url = URL(string: Self.join(base, "/api/\(endpoint)")) else {
            throw SettingsRPCFailure(code: "bad-base", message: "引擎地址不是合法 URL：\(base)")
        }

        let body: [String: Any] = [
            "type": "client-request",
            "rpcId": UUID().uuidString,
            "method": endpoint,
            "payload": ["args": args]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let cookie = cookieHeader(base: base)
        if !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw SettingsRPCFailure(code: "bad-response", message: "回包不是 HTTP 响应")
        }
        switch http.statusCode {
        case 200: break
        case 401: throw SettingsRPCFailure.unauthorized
        case 403: throw SettingsRPCFailure(code: "forbidden", message: "引擎拒了这个来源（Origin）")
        case 404: throw SettingsRPCFailure(code: "no-endpoint", message: "引擎没有 \(endpoint) 这个接口")
        default:
            throw SettingsRPCFailure(code: "http-\(http.statusCode)",
                                     message: "引擎回 HTTP \(http.statusCode)")
        }

        let text = String(decoding: data, as: UTF8.self)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SettingsRPCFailure(code: "bad-json", message: "HTTP 200 但回包不是 JSON")
        }
        guard let result = obj["result"] as? [String: Any] else {
            throw SettingsRPCFailure(code: "bad-envelope", message: "回包里没有 result")
        }
        if let ok = result["ok"] as? Bool, ok {
            return Reply(value: result["value"] ?? [String: Any](), text: text)
        }

        // 失败也走 HTTP 200 —— 必须显式抛，不然调用方会以为拿到了空值
        let err = result["error"] as? [String: Any]
        let code = err?["code"] as? String ?? "unknown"
        let message = err?["message"] as? String ?? "引擎没接受这个调用"
        throw SettingsRPCFailure(code: code, message: message)
    }

    private static func join(_ base: String, _ path: String) -> String {
        var trimmed = base
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed + path
    }
}

/// 引擎侧的失败。`Equatable` 是为了能用 `catch SettingsRPCFailure.unauthorized` 那种写法
struct SettingsRPCFailure: LocalizedError, Equatable {

    static let unauthorized = SettingsRPCFailure(
        code: "unauthorized",
        message: "引擎不认这张 cookie（401），握手可能已经过期"
    )

    let code: String
    let message: String

    var display: String {
        // 冲突和字段校验失败这两条最常见，单独说清楚，别让人对着一串英文猜
        switch code {
        case "settings/conflict":
            return "版本冲突：这条设置刚被别处改过（\(message)）"
        case "settings/rejected":
            return "引擎拒收：\(message)"
        case "gateway/input-invalid":
            return "参数不合引擎的校验：\(message)"
        default:
            return "\(message)（\(code)）"
        }
    }

    var errorDescription: String? { display }
}

// MARK: - 自检（DEBUG 才有）
//
// 解析器是纯函数，所以自检也是纯函数：喂真实 describe 的 JSON，断言形状。
// 全部围绕一件事——**别让界面对着一棵解析错的树渲染**：
//   · 环不能把递归卡死（合成一个 A→B→A 的引用表）
//   · `agent-default-model` 要刚好 3 个 string 字段
//   · `pwsh-sandbox` 的数字字段要带 default（min/max 在引擎数据里不全，
//     所以这里只断言"有就解析出来了"，不硬要求每条都有）
#if DEBUG
struct SettingsSelfCheckLine: Identifiable {
    let id = UUID()
    let title: String
    let ok: Bool
    let detail: String
}

extension EngineSettings {

    /// 跑一遍解析自检。传入的是 `settings/describe` 的**真实回包**（fixture）
    nonisolated static func selfCheck(json data: Data) -> [SettingsSelfCheckLine] {
        var lines: [SettingsSelfCheckLine] = []

        func check(_ title: String, _ body: () -> (Bool, String)) {
            let (ok, detail) = body()
            lines.append(SettingsSelfCheckLine(title: title, ok: ok, detail: detail))
        }

        var root: [String: Any] = [:]
        do {
            root = (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        } catch {
            lines.append(SettingsSelfCheckLine(title: "fixture 能解析成 JSON", ok: false,
                                               detail: "\(error)"))
            return lines
        }

        let list = root["namespaces"] as? [Any] ?? []
        let parsed = list.compactMap { SettingsNamespace.parse($0) }

        check("describe 里有 22 个配置域") {
            (parsed.count == 22, "实际 \(parsed.count) 个：\(parsed.map { $0.ns }.joined(separator: " "))")
        }

        check("每个域的 schema 都展开成功") {
            let bad = parsed.filter { $0.root == nil }.map { $0.ns }
            return (bad.isEmpty, bad.isEmpty ? "22/22 展开成功" : "失败的域：\(bad.joined(separator: " "))")
        }

        check("每个根节点都是 object") {
            let bad = parsed.filter { $0.root?.kind != .object }.map { $0.ns }
            return (bad.isEmpty, bad.isEmpty ? "22/22 都是 object" : "不是 object 的：\(bad.joined(separator: " "))")
        }

        check("agent-default-model 解析出 3 个 string 字段") {
            guard let ns = parsed.first(where: { $0.ns == "agent-default-model" }),
                  let root = ns.root else { return (false, "找不到这个域") }
            let names = root.fields.map { $0.name }.sorted()
            let want = ["model", "provider", "reasoningEffort"]
            let kinds = root.fields.map { $0.node.kind }
            let allString = kinds.allSatisfy { $0 == .string }
            let ok = names == want && allString
            return (ok, "字段 \(names.joined(separator: ",")) · 类型 \(kinds.map { $0.rawValue }.joined(separator: ","))")
        }

        check("agent-default-model 的 provider/model 是 required") {
            guard let ns = parsed.first(where: { $0.ns == "agent-default-model" }),
                  let root = ns.root else { return (false, "找不到这个域") }
            let required = root.fields.filter { $0.node.meta.required }.map { $0.name }.sorted()
            return (required == ["model", "provider"], "required 字段：\(required.joined(separator: ","))")
        }

        check("pwsh-sandbox 的数字字段带 default") {
            guard let ns = parsed.first(where: { $0.ns == "pwsh-sandbox" }),
                  let root = ns.root else { return (false, "找不到这个域") }
            let numbers = root.fields.filter { $0.node.kind == .number }
            let withDefault = numbers.filter { $0.node.meta.defaultValue != nil }
            let timeout = root.fields.first { $0.name == "timeoutMs" }
            let timeoutDefault = SettingsJSON.number(timeout?.node.meta.defaultValue)
            let ok = numbers.count >= 4 && withDefault.count == numbers.count && timeoutDefault == 120_000
            return (ok, "数字字段 \(numbers.count) 个，带 default \(withDefault.count) 个；timeoutMs default=\(timeoutDefault.map { SettingsJSON.shortNumber($0) } ?? "无")")
        }

        check("数字字段的 min/max/step 能读出来（以 subagent 为准）") {
            guard let ns = parsed.first(where: { $0.ns == "subagent" }),
                  let root = ns.root,
                  let field = root.fields.first(where: { $0.name == "maxDepth" }) else {
                return (false, "找不到 subagent.maxDepth")
            }
            let m = field.node.meta
            let ok = m.min == 0 && m.step == 1 && SettingsJSON.number(m.defaultValue) == 10
            return (ok, "min=\(m.min.map { SettingsJSON.shortNumber($0) } ?? "无") max=\(m.max.map { SettingsJSON.shortNumber($0) } ?? "无") step=\(m.step.map { SettingsJSON.shortNumber($0) } ?? "无") default=\(SettingsJSON.number(m.defaultValue).map { SettingsJSON.shortNumber($0) } ?? "无")")
        }

        check("union 里的 const 能读成枚举（ui-theme.preference）") {
            guard let ns = parsed.first(where: { $0.ns == "ui-theme" }),
                  let root = ns.root,
                  let field = root.fields.first(where: { $0.name == "preference" }) else {
                return (false, "找不到 ui-theme.preference")
            }
            let values = field.node.enumValues ?? []
            return (values == ["light", "dark", "system"], "枚举值：\(values.joined(separator: ","))")
        }

        // 环：自己合成一张 A→B→A 的引用表。真实数据里没有环（22 个域逐个 DFS 过，
        // 最大深度 10），但解析器不能指望数据永远干净
        check("引用表有环时不卡死") {
            let cycle: [String: Any] = [
                "uid": 1,
                "refs": [
                    "1": ["type": "object", "meta": [:], "dict": ["child": 2]],
                    "2": ["type": "object", "meta": [:], "dict": ["back": 1]]
                ]
            ]
            let start = Date()
            let node = SettingsSchemaParser.parse(cycle)
            let elapsed = Date().timeIntervalSince(start)
            let kindOk = node?.kind == .object
            let childKind = node?.fields.first?.node.kind == .object
            let cut = node?.fields.first?.node.fields.first?.node.rawType == "cycle"
            return (kindOk && childKind && cut && elapsed < 1.0,
                    "root=\(node?.kind.rawValue ?? "nil") 深两层后=\(node?.fields.first?.node.fields.first?.node.rawType ?? "nil") 耗时 \(String(format: "%.3f", elapsed))s")
        }

        check("最深的 llm-pi-ai 也展开完了") {
            guard let ns = parsed.first(where: { $0.ns == "llm-pi-ai" }),
                  let root = ns.root else { return (false, "找不到这个域") }
            var count = 0
            var depth = 0
            func walk(_ node: SettingsSchemaNode, _ d: Int) {
                count += 1
                depth = max(depth, d)
                if d > 64 { return }
                for field in node.fields { walk(field.node, d + 1) }
                if let inner = node.inner { walk(inner, d + 1) }
                if let key = node.sKey { walk(key, d + 1) }
                for option in node.options { walk(option, d + 1) }
            }
            walk(root, 0)
            return (count > 100 && depth >= 5,
                    "展开 \(count) 个节点，最深 \(depth) 层")
        }

        check("模型清单读得出来（llm-deepseek.value.models）") {
            guard let ns = parsed.first(where: { $0.ns == "llm-deepseek" }),
                  let models = ns.value["models"] as? [[String: Any]] else {
                return (false, "找不到 llm-deepseek.value.models")
            }
            let ids = models.compactMap { $0["id"] as? String }
            return (!ids.isEmpty, "\(ids.count) 个：\(ids.joined(separator: ", "))")
        }

        return lines
    }
}
#endif
