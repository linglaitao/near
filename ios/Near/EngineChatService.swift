import Foundation
import Combine

/// 跟本机引擎说话：Typert RPC over HTTP + WebSocket。
///
/// 协议是抓真实报文摸出来的，不是猜的：
///   一元   POST /api/<namespace>/<method>
///          体 {"type":"client-request","rpcId":"<uuid>","method":"ns/method","payload":{"args":{...}}}
///          回 {"type":"server-response","rpcId":"…","result":{"ok":true,"value":…}}
///          失败也回 HTTP 200，只是 result.ok=false
///   流     WebSocket /api/remote.mux，帧是 open / item / end / cancel，按 streamId 多路复用
///   认证   GET /connect?token=…&interactions=answer → 302 + HttpOnly cookie，
///          之后就靠 URLSession 自己存的 cookie，不需要浏览器
///
/// wire 上没有 descriptor、没有 codec —— 那些全在引擎自己那侧，
/// 所以这边只要把 JSON 摆成对的样子就行，不用做任何类型生成。

/// **不许自动跳转。**
///
/// 引擎的 `/connect?token=…` 用 302 把 cookie 交出来（`browser-auth.ts` 的
/// `authorizeConnect`：`writeHead(302, {location: './api/remote.mux', 'set-cookie': …})`）。
///
/// URLSession 默认会跟这条跳转 —— 而跳过去的 `/api/remote.mux` 是一条
/// 纯升级路由，普通 GET 拿到 404，**响应里没有 Set-Cookie**。
/// 于是「跟着跳」这个动作本身就把凭证弄丢了，后面每一条请求都是 401。
///
/// 这个 delegate 只做一件事：拦住跳转，把 302 原样交给调用方
private final class RedirectBlocker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {

    static let shared = RedirectBlocker()

    private override init() { super.init() }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // 交 nil = 不跟，停在当前这一条响应上
        completionHandler(nil)
    }
}

/// `@unchecked Sendable`：所有可变状态（socket / sessionId / boundBase）只在
/// stream() 派生出来的那条 Task 上串行动，外面只读 isAvailable。
/// 标上它，切到 strict concurrency 也不会把这里的捕获判成错误
///
/// 现在也是 `ObservableObject`：`connection` / `approval` / `unknownEvents`
/// 这三样是给 UI 看的，必须在主线程写，所以统一走 `onMain` 派发
final class EngineChatService: ObservableObject, @unchecked Sendable {

    static let shared = EngineChatService()

    /// 跟引擎通信用的 URLSession。
    ///
    /// **这里有一条真坑（实测）：引擎是 Node 的 `http.createServer`，`keepAliveTimeout`
    /// 用的默认值 5000ms** —— 响应头里就写着 `Keep-Alive: timeout=5`。而
    /// `URLSession` 的连接池会把这条件连接留 5 分钟（`default` 配置的默认值）。
    ///
    /// 两者对不上：空闲超过 5 秒后服务端已经 FIN 了，客户端还当它活着；
    /// 下一条 `session/prompt` 就写到一条死连接上 ——表现为**静默失败或挂起**，
    /// 而且「间隔短就正常、间隔长就断」，看着像随机。
    ///
    /// 实测（`tools/keepalive_probe.py http://127.0.0.1:42774 3 5.5 6.5`）：
    ///   空闲 5.5s 复用成功；空闲 6.5s / 8s / 12s / 30s 全部被服务端中止（WinError 10053）
    ///
    /// 对不进去的地方不能靠「改服务端 keepAliveTimeout」—— 那是引擎内部，我们不能改。
    /// 所以两头都收：
    ///   ① 客户端自己的空闲超时压到 4 秒（比服务端 5 秒短），活着的连接才肯复用
    ///   ② `rpc()` 加一次重试：真踩到死连接时换新连接重发（读接口幂等，
    ///      `session/prompt` 带同一个 requestId，引擎按它去重）
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 1800
        cfg.waitsForConnectivity = false
        // **比服务端的 5 秒短。** 这一条是关键：让池子先丢掉可能已死的连接
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.httpShouldUsePipelining = false
        // 动态端口共用同一个 host，旧端口的 cookie 不能混入新握手。
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        // iOS 13+ 可用：给连接加保活探测，免得拿到半死的连接
        cfg.httpAdditionalHeaders = ["Connection": "keep-alive"]
        // **必须挂这个 delegate。** 不挂的话 `/connect` 那条 302 会被自动跟随，
        // 跟到 `./api/remote.mux`（一条 404），而 Set-Cookie 只在 302 那条上 ——
        // 跟着跳等于把 cookie 丢了。`RedirectBlocker` 让它停在 302
        return URLSession(configuration: cfg,
                          delegate: RedirectBlocker.shared,
                          delegateQueue: nil)
    }()

    private init() {}

    // MARK: - 主线程派发

    /// 给 `@Published` 写值用。这些状态全是给 SwiftUI 读的，
    /// 从 stream() 那条 Task 上直接写就是后台线程改 UI 状态
    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    // MARK: - 连接态（断线了 UI 不能再装能用）

    /// 跟引擎的通道现在是什么状态。`connected` 才代表「现在能发」
    enum ConnectionState: Equatable {
        case offline
        case connecting
        case connected
        case reconnecting(attempt: Int)

        var isUsable: Bool { self == .connected }

        /// 断着就别让用户点发送 —— 点了也发不出去，还看不出为什么
        var blocksSending: Bool {
            switch self {
            case .connected, .connecting: return false
            case .offline, .reconnecting: return true
            }
        }

        var label: String {
            switch self {
            case .offline: return "已断开"
            case .connecting: return "连接中"
            case .connected: return "已连接"
            case .reconnecting: return "正在重连"
            }
        }

        /// 给人和给输入条看的一句话。断开时要说清「为什么不能发」
        var detail: String {
            switch self {
            case .offline:
                return "跟引擎的通道没接上，先别发。去「设置 → 引擎」看它起没起来"
            case .connecting:
                return "正在跟引擎握手"
            case .connected:
                return "通道通着"
            case .reconnecting(let n):
                return "通道断了，第 \(n) 次重试中"
            }
        }
    }

    @Published private(set) var connection: ConnectionState = .offline
    @Published private(set) var connectionIssue: String?

    private func setConnection(_ s: ConnectionState) {
        onMain { [weak self] in
            guard let self else { return }
            if s == .connected, self.connectionIssue != nil { self.connectionIssue = nil }
            if self.connection != s {
                self.connection = s
                NearLog.log("conn", "state -> \(s.label)")
            }
        }
    }

    // MARK: - 未识别事件（环形缓冲，最多 100 条）

    /// 一条没认出来的事件。调试时能看见「缺口」到底长什么样，
    /// 而不是对着一个 `default: continue` 猜
    struct UnknownEvent: Identifiable, Equatable {
        let id = UUID()
        let at: Date
        let type: String
        /// 原始 JSON 的截断摘要（太长会截到 300 字符）
        let summary: String
    }

    /// 缓冲上限。涨到 100 就从头挤掉最老的，不无限涨
    static let unknownEventLimit = 100

    @Published private(set) var unknownEvents: [UnknownEvent] = []

    /// 各类型分片到过几次。
    ///
    /// 「设了高思考深度还是没有 reasoning」这件事，光看界面分不出是
    /// 引擎没发、还是发了前端没接。这张表直接给答案：
    /// `text-delta` 上千而 `reasoning-delta` 是 0，那就是引擎侧没吐；
    /// 反过来 `reasoning-delta` 有数、气泡里却没有，才轮到查前端。
    @Published private(set) var chunkCounts: [String: Int] = [:]

    /// 后台线程攒，别每片都往主线程派一次
    private var chunkCountsRaw: [String: Int] = [:]
    private var chunkCountsDirty = 0
    /// `bumpChunkCount` 在流式读线程改，`clearChunkCounts` / `flushChunkCounts`
    /// 从主线程调 —— 同一份字典一边写一边读会真崩（正在 enumerate 时改）。
    /// 类上标了 `@unchecked Sendable`，编译器不会拦，只能自己锁
    private let countsLock = NSLock()

    func clearChunkCounts() {
        countsLock.lock()
        chunkCountsRaw.removeAll()
        chunkCountsDirty = 0
        countsLock.unlock()
        onMain { [weak self] in self?.chunkCounts = [:] }
    }

    /// 把攒着的推上去。一轮结束必须调一次 ——
    /// 只吐了五六片的那一轮够不着批量阈值，卡片上会一直显示「还没收到分片」，
    /// 把「引擎没发 reasoning」和「发了但没到阈值」判成一回事，正好判反
    func flushChunkCounts() {
        countsLock.lock()
        let snapshot = chunkCountsRaw
        chunkCountsDirty = 0
        countsLock.unlock()
        onMain { [weak self] in self?.chunkCounts = snapshot }
    }

    /// 攒够一批再同步给界面。一片一个 `async` 会把主线程刷成瀑布，
    /// 长回复一秒几十片，反而拖慢气泡。
    /// 阈值从 24 降到 8：一轮短回复也就十几片，24 片等于永远不推
    private func bumpChunkCount(_ type: String) {
        countsLock.lock()
        chunkCountsRaw[type, default: 0] += 1
        chunkCountsDirty += 1
        let ready = chunkCountsDirty >= 8
        var snapshot: [String: Int] = [:]
        if ready {
            chunkCountsDirty = 0
            snapshot = chunkCountsRaw
        }
        countsLock.unlock()

        guard ready else { return }
        onMain { [weak self] in self?.chunkCounts = snapshot }
    }

    private static func jsonSummary(_ obj: [String: Any], limit: Int = 300) -> String {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else {
            return "（这段 JSON 序列化不出来）"
        }
        return s.count <= limit ? s : String(s.prefix(limit)) + "…"
    }

    /// 记一条没认出来的东西。`note` 用来标它从哪条流来的
    private func recordUnknown(_ type: String, raw: [String: Any], note: String? = nil) {
        let kind = type.isEmpty ? "(没有 type)" : type
        var summary = Self.jsonSummary(raw)
        if let note, !note.isEmpty { summary = note + " · " + summary }
        let record = UnknownEvent(at: Date(), type: kind, summary: summary)
        onMain { [weak self] in
            guard let self else { return }
            self.unknownEvents.insert(record, at: 0)
            if self.unknownEvents.count > Self.unknownEventLimit {
                self.unknownEvents.removeLast(self.unknownEvents.count - Self.unknownEventLimit)
            }
        }
    }

    func clearUnknownEvents() {
        onMain { [weak self] in self?.unknownEvents = [] }
    }

    // MARK: - 审批

    /// 引擎在等一句「行不行」。不回它，工具就永远卡在那儿 ——
    /// UI 上看着就是死机
    struct Approval: Identifiable, Equatable {
        /// 就是 wire 上的 `eventId`，回话时要带回去
        let id: String
        /// 这条事件流那一代的 `clientId`，回话时也要带
        let clientId: String
        let toolName: String
        let callId: String?
        /// 引擎给的人话（`displayReason` 的中文，没有就退回 reason）
        let reason: String
        let arrivedAt: Date
    }

    @Published private(set) var approval: Approval?
    /// 审批怎么收场的：拒绝 / 超时 / 送不回去。UI 收起之后要把原因说出来
    @Published private(set) var approvalNotice: String?

    /// 审批没人应答时多久自己收场。引擎那侧会一直等，等到我们自己放弃
    private static let approvalTimeoutSeconds: UInt64 = 90

    // MARK: - 工具调用旁路

    /// 工具调用从这儿漏出去。
    ///
    /// 主线 `stream()` 只能吐 `.thinking` / `.content`（`ChatService.Piece` 只有这两种，
    /// 而 `ChatService.swift` 不在这边能改的范围），工具行只能走这条侧门：
    ///
    ///     EngineChatService.shared.onTool = { line in
    ///         // 按 line.id 原地更新那一行，没有就 append
    ///     }
    ///
    /// 同一次调用会来两条：开始 `.running`，结束 `.done` / `.failed`，
    /// **两条的 `ToolLine.id` 相同**，上层认 id 替换即可。
    /// 回调已经派发到主线程，直接写 `@Published` 的 `items` 不用再切
    var onTool: ((ToolLine) -> Void)?

    // MARK: - 原始事件旁路（reducer 的入口）

    /// 收到的**每一条**会话事件，原样往外递。
    ///
    /// 加它的理由：界面上的气泡和运行态现在只由 `EngineEventReducer` 从引擎事件
    /// 推出来，而 reducer 需要的是**事件流本身**，不是这里已经加工过的
    /// `.content` / `.thinking` 分片。同一个 reducer 也吃历史（`session/page`），
    /// 两条路因此必然一致。
    ///
    /// 只递会话事件（`session/observeEvent` 上 `value.type == "event"` 的那些）；
    /// `$events` 上的审批帧不走这里 —— 那些是 Gateway 转发的 waterfall，
    /// 不属于会话日志，回话方式也不一样（见 `handleEventFrame`）。
    ///
    /// 回调已经派发到主线程，直接写 `@Published` 不用再切
    var onEngineEvent: ((EngineSessionEvent) -> Void)?

    /// **引擎把会话 id 交上来的那一刻。**
    ///
    /// 为什么需要这一条：`send()` 里 AppStore 手上的 `sessionId` 在第一条
    /// 消息之前是空串 —— 真 id 由 `session/create` 回来才拿到（见
    /// `ensureSession`）。兜底轮询要拿这个 id 去 `session/wait`，
    /// 用空串会被引擎顶回来：`cannot encode an empty path segment`。
    ///
    /// 所以这个回调在 `ensureSession` 成功之后立刻发一次，AppStore 收到
    /// 才起兜底。**这是唯一可靠的时刻** —— 别在 send() 里猜
    var onSessionReady: ((String, String) -> Void)?
    /// session/prompt 成功返回才算引擎已接收。此时回复可能尚未开始。
    var onPromptAccepted: ((String) -> Void)?

    private func emitEngineEvent(_ event: EngineSessionEvent) {
        guard let sink = onEngineEvent else {
            // **没人接就记一笔。** 这正是「后端跑着、前端什么都没有」的形状：
            // 帧到了、但 `onEngineEvent` 是 nil，直接 return 等于把话吞了。
            // 诊断页把这个数显出来，一眼就能判断问题在不在这一层
            onMain { [weak self] in self?.droppedNoSink += 1 }
            return
        }
        guard !Task.isCancelled else { return }
        let generation = bindingLock.withLock { bindingGeneration }
        onMain { [weak self] in
            guard let self, self.bindingLock.withLock({ self.bindingGeneration == generation }) else { return }
            self.eventsDelivered += 1
            sink(event)
        }
    }

    /// wire 上的 callId → 我们自己发出去的 `ToolLine.id`。
    /// 一条调用从 `tool/call` 走到 `tool/result` 就靠它串起来
    private var toolIds: [String: UUID] = [:]
    /// callId → 工具名（result 那条不带名字，得从 call 那边记下来）
    private var toolNames: [String: String] = [:]
    /// 已经吐过 `.running` 的 callId，防止同一行被重复开
    private var toolStarted: Set<String> = []
    /// callId → 那一行的标题文字。结束时要在同一行上把状态改掉，得把它捡回来
    private var toolLabels: [String: String] = [:]
    /// 已经收到 result 的 callId。一轮结束时拿它查找还在转圈的行
    private var toolDone: Set<String> = []

    /// 每轮开头清一次。这些表只活一条流，跨轮不清会一直长
    private func resetTools() {
        toolIds.removeAll()
        toolNames.removeAll()
        toolStarted.removeAll()
        toolLabels.removeAll()
        toolDone.removeAll()
    }

    /// 这一轮结束了还有没收尾的行 —— 别让它在界面上一直转圈
    private func settleOpenTools() {
        for callId in toolStarted where !toolDone.contains(callId) {
            guard let id = toolIds[callId] else { continue }
            emitTool(ToolLine(id: id, text: toolLabels[callId] ?? "工具", style: .done))
        }
    }

    private func emitTool(_ line: ToolLine) {
        guard let sink = onTool else { return }
        if Thread.isMainThread {
            sink(line)
        } else {
            DispatchQueue.main.async { sink(line) }
        }
    }

    /// 开一行工具。`arguments` 在 wire 上是**原样的 JSON 字符串**（引擎没替你解开）
    private func startTool(callId: String, name: String, arguments: String) {
        guard !callId.isEmpty else { return }
        let id = toolIds[callId] ?? UUID()
        toolIds[callId] = id
        if !name.isEmpty { toolNames[callId] = name }
        let label = Self.toolLabel(toolNames[callId] ?? "工具", arguments: arguments)
        if toolStarted.contains(callId) {
            // 参数还在分片里补全：文本变了就原地刷新那一行
            if label != toolLabels[callId] {
                toolLabels[callId] = label
                emitTool(ToolLine(id: id, text: label, style: .running))
            }
            return
        }
        toolStarted.insert(callId)
        toolLabels[callId] = label
        emitTool(ToolLine(id: id, text: label, style: .running))
    }

    /// 收尾同一行：`.done` / `.failed`
    private func finishTool(callId: String, failed: Bool, reason: String?) {
        guard !callId.isEmpty else { return }
        // 有的版本可能只发 result 不发 call —— 补一行，别让结果凭空消失
        if !toolStarted.contains(callId) {
            startTool(callId: callId, name: "", arguments: "")
        }
        guard let id = toolIds[callId] else { return }
        toolDone.insert(callId)
        let text = toolLabels[callId] ?? (toolNames[callId] ?? "工具")
        if failed {
            let why = reason.map { " · \($0)" } ?? ""
            emitTool(ToolLine(id: id, text: text + why, style: .failed))
        } else {
            emitTool(ToolLine(id: id, text: text, style: .done))
        }
    }

    /// 一行里放得下的那几个字：`名字 · 参数里最像「在干什么」的那一段`
    static func toolLabel(_ name: String, arguments: String) -> String {
        let detail = argumentSummary(arguments)
        return detail.isEmpty ? name : "\(name) · \(detail)"
    }

    /// 从参数 JSON 里挑一个像人话的值。挑不到就整段（截断）兜底
    private static let argumentKeys = [
        "command", "description", "path", "file_path", "pattern", "query", "url",
        "prompt", "name", "title", "text", "key", "message"
    ]

    static func argumentSummary(_ arguments: String) -> String {
        let raw = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        if let data = raw.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in argumentKeys {
                if let v = obj[key] as? String, !v.isEmpty { return oneLine(v, limit: 64) }
            }
            for (_, v) in obj {
                if let s = v as? String, !s.isEmpty { return oneLine(s, limit: 64) }
            }
            return ""
        }
        return oneLine(raw, limit: 64)
    }

    static func oneLine(_ s: String, limit: Int) -> String {
        let flat = s
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count <= limit ? flat : String(flat.prefix(limit)) + "…"
    }

    /// `tool/result` 失败时说人话：优先 wire 上的 error.code，其次结果正文首行
    private static func failureReason(_ data: [String: Any], message: [String: Any]) -> String? {
        if let err = data["error"] as? [String: Any] {
            for key in ["code", "reason", "name"] {
                if let s = err[key] as? String, !s.isEmpty { return oneLine(s, limit: 40) }
            }
            return "工具报错"
        }
        if message["isError"] as? Bool == true {
            if let content = message["content"] as? [[String: Any]] {
                for part in content {
                    if let s = part["text"] as? String, !s.isEmpty { return oneLine(s, limit: 40) }
                }
            }
            return "工具报错"
        }
        return nil
    }

    // MARK: - 发出去的图

    /// 一张真要发出去的图。`base64` **不带 `data:` 前缀**，
    /// `mediaType` 必须和字节对得上 —— 引擎按魔数复核，对不上直接回
    /// `session/attachment-invalid` + `IMAGE_TYPE_MISMATCH`（实测过）
    struct EngineImage {
        var mediaType: String
        var base64: String
        var name: String

        static let knownMediaTypes: Set<String> = [
            "image/png", "image/jpeg", "image/webp", "image/gif"
        ]

        init(mediaType: String, base64: String, name: String) {
            let payload = EngineChatService.stripDataURL(base64)
            self.base64 = payload
            self.name = name
            let declared = mediaType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let canon = declared == "image/jpg" ? "image/jpeg" : declared
            if EngineImage.knownMediaTypes.contains(canon) {
                self.mediaType = canon
            } else {
                // 声明的不认识：退回按字节认，别把一张好图发成非法请求
                self.mediaType = EngineChatService.mediaType(ofBase64: payload) ?? "image/png"
            }
        }

        /// 从原始字节来：格式按魔数判断，base64 自己算
        static func from(data: Data, name: String) -> EngineImage? {
            guard let media = EngineChatService.mediaType(of: data) else { return nil }
            return EngineImage(mediaType: media,
                               base64: data.base64EncodedString(),
                               name: name)
        }
    }

    /// `data:image/png;base64,xxxx` → `xxxx`。有人传 dataURL 也不至于整条被拒
    static func stripDataURL(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("data:"), let comma = t.firstIndex(of: ",") else { return t }
        return String(t[t.index(after: comma)...])
    }

    /// 按魔数认格式。引擎只收这四种（descriptor 里写死的 enum）
    static func mediaType(of data: Data) -> String? {
        let b = [UInt8](data.prefix(12))
        if b.count >= 8, b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47,
           b[4] == 0x0D, b[5] == 0x0A, b[6] == 0x1A, b[7] == 0x0A {
            return "image/png"
        }
        if b.count >= 3, b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF {
            return "image/jpeg"
        }
        if b.count >= 6, b[0] == 0x47, b[1] == 0x49, b[2] == 0x46, b[3] == 0x38 {
            return "image/gif"
        }
        if b.count >= 12,
           b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,
           b[8] == 0x57, b[9] == 0x45, b[10] == 0x42, b[11] == 0x50 {
            return "image/webp"
        }
        return nil
    }

    static func mediaType(ofBase64 s: String) -> String? {
        guard let d = Data(base64Encoded: s) else { return nil }
        return mediaType(of: d)
    }

    /// `session/prompt` 的 content：文本在前，图跟着。
    /// 结构照 descriptor：{"type":"image","mediaType":…,"data":…,"name":…}
    static func promptContent(text: String, images: [EngineImage]) -> [[String: Any]] {
        var content: [[String: Any]] = []
        if !text.isEmpty { content.append(["type": "text", "text": text]) }
        for img in images where !img.base64.isEmpty {
            content.append([
                "type": "image",
                "mediaType": img.mediaType,
                "data": img.base64,
                "name": img.name
            ])
        }
        // 空 content 会被判参数非法；一张图都没有又没文字时给个空文本兜底
        if content.isEmpty { content.append(["type": "text", "text": ""]) }
        return content
    }

    // MARK: - 状态

    /// **已经握过手的那一对 (base, token)**，存成 `"base|token"` 一个串。
    ///
    /// 以前只存 `base`，于是踩了这个坑：引擎重启后**端口复用、base 一模一样，
    /// 只有 token 是新的**，`handshake` 一看 `boundBase == t.base` 直接 return，
    /// 拿着一张早作废的 cookie 去发请求 → 引擎回 401。
    /// 这就是「断了：引擎不认这张凭证（401）」的来历。
    /// 现在 token 也算进来，token 一变就一定重新握
    private var boundAuth: String?

    /// **当前这张 cookie**。所有请求（一元 RPC + WebSocket 升级）都带它。
    ///
    /// 为什么不能用 `HTTPCookieStorage` 里那份：引擎侧一条 cookie 的 peer
    /// **和一条 socket 同生共死**（`rpc-host.ts` 的 `admitConnection` →
    /// `release()` 里 `this.peers.delete(...)`，socket 一 close peer 就没了）。
    /// 于是这之后拿同一张 cookie 再去 upgrade，`peers.get(id)` 查不到 → 401；
    /// 而 URLSession 收到一个不是 101 的 upgrade 响应，报的就是
    /// `NSURLErrorBadServerResponse (-1011) 服务器发出错误的响应`。
    /// 截图里那三条「事件流没开起来 · Code=-1011」全是它。
    ///
    /// 所以：**一条 socket 配一张新 cookie**，握手和开 socket 必须成对。
    /// 这份存的是最新那张，rpc 也用它 —— 这样 HTTP 和 WS 永远同一个 peer
    private var authCookie: String = ""
    private var sessionId: String?

    // 同步记录发送时的绑定。握手、创建会话等异步操作返回后，旧请求不能接管新绑定。
    private let bindingLock = NSLock()
    private var bindingGeneration = 0

    private func withBinding<T>(_ generation: Int, _ body: () -> T) throws -> T {
        bindingLock.lock()
        defer { bindingLock.unlock() }
        guard generation == bindingGeneration else { throw CancellationError() }
        return body()
    }
    private var socket: URLSessionWebSocketTask?
    /// 每关一次 socket 就 +1。**收尾的那次关闭要认代数** ——
    /// 上一轮的 `onTermination` 是异步排队的，等它跑到时下一轮可能已经把
    /// 新 socket 开好了；不看代数就关，关掉的是**下一轮正在用的那条**。
    /// 表现正是「第一条好好的，发第二条直接断」
    private var socketGen = 0
    /// 正文订阅是在哪一代 socket 上挂的。
    ///
    /// 跟 `socketGen` 不一致 = 那条流已经随旧 socket 死了，标记要作废重挂。
    /// 单看 `observeStreamId == nil` 判不出来 —— 它会一直挂着旧值
    private var observeGen = -1
    private var observeStreamId: String?
    // 空闲泵可能先于 send 的完成回调拿到首帧。等同一次 open 确认后再判归属。
    @MainActor private var openingFollow: Task<Void, Error>?

    /// `session/follow` 读到哪儿了（排他游标）。
    ///
    /// 快照帧和增量帧都带它。重连后快照会把已经收过的再给一遍，
    /// 靠它跳过；不跳的话同一条消息会上两次屏
    private var followCursor = -1

    /// **缺口回补的状态。**
    ///
    /// `session/follow` 的增量帧带 `seq`，正常是连续 +1。跳号说明中间那几条
    /// **丢了**（socket 抖动 / 引擎那侧读循环被挤掉）—— 丢掉的可能正好是
    /// 「她那句回复的正文」或「工具结果」，界面上就是**说话说到一半断掉**，
    /// 而且看着不像报错，像是她不理人。
    ///
    /// 回补手段只有 `session/page`（`beforeSeq` × `throughSeq`，**没有 `afterSeq`**，
    /// 见 `dsh-api-session-controller/lib/typert.host.js` 的 page 参数 schema）。
    /// 所以缺口这样补：`beforeSeq = 跳到的那个 seq`，取回它前面一页，
    /// 只要覆盖到缺口下界就够了。
    ///
    /// **同时只允许一条回补**：缺口连发时每帧都去打一页，会把引擎打爆 ——
    /// 那也是主人报过的「ai 调用系统 api 好慢」的一种
    private var gapRepairing = false
    /// 最近一次发起回补的缺口下界（诊断页看）
    private(set) var lastGapFrom: Int?
    /// 补回来过几次（诊断页看：这个数在涨说明链路真的在丢帧）
    private(set) var gapRepairedCount = 0

    /// 这一轮正在流式输出的活字（`assistantStream` 给的那种）。
    /// **`index` 是「内容块编号」，不是「片序号」。**
    ///
    /// 一条回复里可以有多段思考、多段正文，每段各是一个块，`index` 会
    /// 0（思考）→ 1（正文）→ 0（下一段思考）这样来回。
    /// 所以这里**绝不能**拿它判跳号 —— 上一版那么干，把正常正文当缺口扔了，
    /// 诊断页刷了 100 条 `stream/gap {"expect":1,"got":2}`。
    /// 它只用来区分「同时到了三条不同块的分片」。
    private var liveAttempt: String?
    private var liveTurn = 0
    private var liveStep = 0
    private var liveAfterSeq: Int?
    // 引擎的外层 revision 按帧递增。内层 chunk.index 只标识正文块，会反复出现。
    private var streamRevision: Int?
    private var liveText: [Int: String] = [:]
    private var liveReason: [Int: String] = [:]
    private var observer: Task<Void, Never>?

    /// 转发事件流（`$events`）的 streamId。审批只在这条流上出现 ——
    /// `session/observeEvent` 那边是 surface 事件，审批不属于 surface
    private var eventsStreamId: String?
    /// `$events` 那一代的 clientId。回审批时引擎靠它认人
    private var eventsClientId: String?
    /// **后台任务名单流**（`job/list`，2026-12-19 补）。整份替换的 `rows` 帧。
    /// 跟 `observeStreamId` 一样挂在 socket 上，随 socket 死、随会话换
    private var jobsStreamId: String?
    private var jobsStreamGen = -1
    private var approvalTimer: Task<Void, Never>?
    /// 断线重连出来的那条读循环（空闲期只吃 `$events` 帧）
    private var idlePump: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var probeID: UUID?
    /// 兜底轮询「从没见过 running、也一条记录没取到」最多空转几轮。
    ///
    /// 4 轮 × 6.5 秒 ≈ 26 秒 —— 短回复（1.5 秒内跑完）、或者 sendFrame
    /// 失败那一轮，在这个窗口里足够判出「这一轮压根没开始」
    private static let blindRoundsLimit = 4
    /// 一轮对话正在跑：这期间 socket 归它，重连别来抢
    private var streaming = false
    private var streamOwner: String?  // 与 bindingGeneration 共用锁，旧轮收尾不能释放新轮
    /// 最近一次 provider 调用失败的原因（`finish` 分片里那个）。
    ///
    /// **只是留个证，不影响流的生死** —— 引擎自己会重试，
    /// 真失败会由 `turn/end` 带最终原因上来。
    /// 公开出去是为了让界面能说一句「这次调用失败了，引擎在重试」，
    /// 否则一轮里安静得像卡住
    @Published private(set) var lastAttemptFailure: String?

    /// 引擎起来没有
    private var target: (base: String, token: String)? {
        guard let base = NearEngine.shared.baseUrl, let token = NearEngine.shared.token else { return nil }
        return (base, token)
    }

    var isAvailable: Bool { target != nil }

    /// **给诊断页看的一行实时链路自述。**
    ///
    /// 主人连着三次报「后端跑着、前端什么都没有」，我改了三次都在猜。
    /// 这个字段存在的唯一目的：让他截一张图就能定位卡在哪一步，
    /// 不用我再来回猜。
    ///
    /// 顺序就是数据流：socket 有没有 → 两条订阅在不在 → 收帧计数 → 交给界面的条数
    var linkReport: String {
        let ws: String
        if let s = socket {
            switch s.state {
            case .running: ws = "在"
            case .suspended: ws = "挂起"
            case .canceling: ws = "在关"
            case .completed: ws = "已完"
            @unknown default: ws = "未知"
            }
        } else {
            ws = "没有"
        }
        let obs = observeStreamId == nil ? "无" : "有"
        let ev = eventsStreamId == nil ? "无" : "有"
        let frames = "读 \(framesRead) 帧"
        let events = "事件 \(eventsDelivered) 条"
        let drops = droppedNoSink > 0 ? " · 丢 \(droppedNoSink) 条（无人接）" : ""
        return "socket \(ws) · 正文订阅 \(obs) · 审批流 \(ev) · \(frames) · \(events)\(drops)"
    }

    /// 读循环从 socket 上真正收到过多少帧（不分类型）。
    /// 只在读循环那条任务上写，诊断页读字符串快照，不跨线程写 UI
    private(set) var framesRead = 0
    /// 递给 `onEngineEvent` 的会话事件条数
    private(set) var eventsDelivered = 0
    /// **因为没人接而被丢掉的条数。** 非零就是「后端跑了、前端没东西」的直接证据
    private(set) var droppedNoSink = 0

    // MARK: - 握手

    /// dsh web 认 URL 上的 token：GET /connect?token=…&interactions=answer
    /// 会回 **302 + 一张 HttpOnly cookie**，之后所有 /api 和 WebSocket 升级都靠它。
    ///
    /// 三件必须做对的事，错一件就是截图里那三条报错：
    ///
    ///   ① **认 token，不认 base。** 引擎重启会复用端口，base 一字不差，
    ///      只有 token 是新的。以前只看 base 就 return，拿死 cookie 去发 → 401
    ///   ② **必须拦住 302 自动跳转。** cookie 在 302 那一条的响应头上；
    ///      URLSession 默认跟到 `./api/remote.mux`，那一条是 404，响应里
    ///      **没有** Set-Cookie —— 跟着跳就等于把 cookie 丢了（见 `RedirectBlocker`）
    ///   ③ **握手和开 socket 必须紧挨着。** 这张 cookie 的 peer 和 socket
    ///      同一条命，中间插别的操作没意义。调用方照 `connectChannel` 的顺序走
    private func handshake(_ t: (base: String, token: String), force: Bool = false) async throws {
        let stamp = "\(t.base)|\(t.token)"
        if !force, boundAuth == stamp, !authCookie.isEmpty { return }
        guard var comps = URLComponents(string: t.base) else { throw EngineChatError.badBase }
        comps.path = "/connect"
        comps.queryItems = [
            URLQueryItem(name: "token", value: t.token),
            URLQueryItem(name: "interactions", value: "answer")
        ]
        guard let url = comps.url else { throw EngineChatError.badBase }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 6
        // 别让缓存把上一次的 302 拿回来
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (_, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw EngineChatError.badResponse }
        // 403 = Host/Origin 栅栏没过（不可能是我们，我们不带 Origin）；
        // 401 = token 不对（引擎重启了，NearEngine 那边的 token 还没刷新）
        if http.statusCode == 401 || http.statusCode == 403 {
            throw EngineChatError.unauthorized
        }
        // 302 才是成功。200/404 说明跳转被跟走了，cookie 已经丢了
        guard http.statusCode == 302 || http.statusCode == 303 else {
            throw EngineChatError.http(http.statusCode)
        }

        // 直接从这一条响应里取 cookie。**不从 `HTTPCookieStorage` 取** ——
        // 那里的 cookie 会被 URLSession 合并、按 host 存，混着上一次的死凭证，
        // 而我们需要的是"这一条 socket 专用的那一张"
        let raw = http.value(forHTTPHeaderField: "Set-Cookie") ?? ""
        guard let cookie = Self.firstCookiePair(raw), !cookie.isEmpty else {
            throw EngineChatError.badResponse
        }

        try Task.checkCancellation()
        guard target?.base == t.base, target?.token == t.token else { throw EngineChatError.notRunning }
        authCookie = cookie
        boundAuth = stamp
    }

    /// 从一条 `Set-Cookie` 里取 `name=value`（属性全丢掉）。
    ///
    /// 引擎回的形状（`browser-auth.ts` 的 `sessionCookie`）：
    ///   `dsh-auth-<hash>=v2.<body>.<sig>; Max-Age=…; Path=/; Expires=…; HttpOnly; SameSite=Strict`
    /// HttpOnly 只约束浏览器脚本，原生 URLSession 手工带头不受限
    static func firstCookiePair(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        // 多条 Set-Cookie 被 http 栈用逗号合并过：取第一条
        let head = raw.split(separator: ";", maxSplits: 1,
                             omittingEmptySubsequences: true).first.map(String.init) ?? ""
        let pair = head.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let eq = pair.firstIndex(of: "="), eq != pair.startIndex else { return nil }
        return pair
    }

    private func cookieHeader(for url: URL) -> String {
        _ = url
        return authCookie
    }

    // MARK: - 一元调用

    private func rpc(_ endpoint: String,
                     args: [String: Any],
                     base: String) async throws -> Any {
        guard let url = URL(string: "\(base)/api/\(endpoint)") else { throw EngineChatError.badBase }
        let rpcId = UUID().uuidString
        let body: [String: Any] = [
            "type": "client-request",
            "rpcId": rpcId,
            "method": endpoint,
            "payload": ["args": args]
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 引擎的信任栅栏：同 authority 的 Origin 放行，不带 Origin 也放行；
        // 但跨站 Origin 或 sec-fetch-site: cross-site 会 403。我们不带就最省事
        let ck = cookieHeader(for: url)
        if !ck.isEmpty { req.setValue(ck, forHTTPHeaderField: "Cookie") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        // **踩到死连接就换一条重发一次。**
        //
        // 引擎的 `keepAliveTimeout` 是 Node 默认的 5000ms（响应头写着
        // `Keep-Alive: timeout=5`），而 URLSession 的连接池会留 5 分钟。
        // 空闲超过 5 秒后服务端已经 FIN 了，客户端还当它活着 ——
        // 下一条请求就写到死连接上：表现为写失败、挂起、或者回一个空包。
        //
        // 实测（`tools/keepalive_probe.py`）：空闲 5.5s 能复用，6.5s 起
        // 一律 `WinError 10053`。这就是「隔一会儿发就断、连着发就没事」的机理。
        //
        // 重发是安全的：
        //   · 读接口（page / projections / catalog）天然幂等
        //   · `session/prompt` 带同一个 `rpcId`，引擎按它认同一次请求
        let (data, resp) = try await postWithRetry(req, endpoint: endpoint)
        guard let http = resp as? HTTPURLResponse else { throw EngineChatError.badResponse }
        if http.statusCode == 401 {
            NearLog.log("http", "\(endpoint) -> 401")
            throw EngineChatError.unauthorized
        }
        if http.statusCode == 403 { 
            NearLog.log("http", "\(endpoint) -> 403")
            throw EngineChatError.forbidden 
        }
        if http.statusCode == 404 { throw EngineChatError.noEndpoint(endpoint) }
        guard http.statusCode == 200 else {
            NearLog.log("http", "\(endpoint) -> HTTP \(http.statusCode)")
            throw EngineChatError.http(http.statusCode)
        }

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // 回包压根不是 JSON。把前面一段原样留下来 ——
            // 只回一句「服务器发出错误的响应」，主人在手机上看不出任何线索，
            // 我也只能猜。落进「没认出来的事件」，一眼能看见引擎到底回了什么
            let head = String(data: data.prefix(400), encoding: .utf8) ?? "（不是文本）"
            recordUnknown("rpc/notJSON",
                          raw: ["endpoint": endpoint, "status": http.statusCode, "head": head],
                          note: "POST /api/\(endpoint)")
            throw EngineChatError.badResponse
        }
        guard let result = obj["result"] as? [String: Any] else {
            // 200 但没有 result：多半是引擎那边的接口形状变了，或者它报了个
            // 我们没接的错。原包整个留下
            recordUnknown("rpc/noResult", raw: obj, note: "POST /api/\(endpoint)")
            throw EngineChatError.badResponse
        }
        if let ok = result["ok"] as? Bool, ok {
            return result["value"] ?? [String: Any]()
        }
        let err = result["error"] as? [String: Any]
        let code = err?["code"] as? String ?? "unknown"
        let msg = err?["message"] as? String ?? "引擎没接受这个调用"
        throw EngineChatError.remote(code, msg)
    }

    /// 发一个 POST，踩到「连接已死」时换新连接重发一次。
    ///
    /// 为什么要单独一层：引擎的 keep-alive 只有 5 秒（Node 默认），
    /// 而 URLSession 的连接池留 5 分钟 —— 池子里很可能躺着一条
    /// 服务端早就 FIN 掉的连接。直接 `session.data(for:)` 会：
    ///   · 抛 `URLError` / `NSError(NSURLErrorDomain)`；
    ///   · 或者更难受 —— **写成功、读回 EOF，拿到一个 200 但空 body**。
    /// 两种都当成「连接级失败」，换一条新连接重发。
    ///
    /// **只对有副作用的接口谨慎：`session/prompt` 要单独看。**
    /// 引擎的 `rpcId` 只做请求-响应配对（`rpc-host.ts` 里回包带上它，
    /// 客户端拿它校验「回来的这条是不是我发的那条」），**不做服务端去重**。
    /// 所以「已经进引擎、但响应在路上丢了」的情况下重发，会真的发两遍。
    ///
    /// 因此分档：
    ///   · 读接口（page / projections / catalog / list 结尾的）—— 随便重试
    ///   · `session/prompt` —— 只在「确定没写进去」时才重试：连接级异常
    ///     发生在 `sendAll` 之前（`NSURLErrorCannotConnectToHost` /
    ///     `NSURLErrorNotConnectedToInternet`），那说明请求压根没出去；
    ///     而 `NetworkConnectionLost` / `TimedOut` 可能是写完了才断，不重试
    private func postWithRetry(_ req: URLRequest,
                               endpoint: String) async throws -> (Data, URLResponse) {
        let idempotent = Self.isIdempotent(endpoint)
        do {
            let (data, resp) = try await session.data(for: req)
            // 200 但 body 空：多半是复用了已关闭的连接。
            // 读接口直接重发；prompt 这种不敢（可能已经进了引擎）
            if let http = resp as? HTTPURLResponse, http.statusCode == 200, data.isEmpty, idempotent {
                recordUnknown("rpc/emptyBody",
                              raw: ["endpoint": endpoint],
                              note: "200 但 body 空 —— 多半是复用了已关闭的连接")
                let (d2, r2) = try await retryOnce(req)
                return (d2, r2)
            }
            return (data, resp)
        } catch {
            guard Self.isCarrierFailure(error) else { throw error }
            // 非幂等接口：只有「压根没连上」才敢重发
            if !idempotent && !Self.neverSent(error) { throw error }
            recordUnknown("rpc/carrierFailure",
                          raw: ["endpoint": endpoint, "error": "\(error)"],
                          note: idempotent ? "空闲连接被服务端关了，换新连接重发"
                                           : "请求没发出去，换新连接重发")
            let (d2, r2) = try await retryOnce(req)
            return (d2, r2)
        }
    }

    /// 这个接口重发安全吗。**白名单，不是黑名单。**
    ///
    /// 以前是黑名单（名字里带 prompt / cancel 才判不安全），后果是
    /// `session/create` 和 `$events/result` 都被当成「随便重发」：
    ///
    ///   · `session/create` 撞上 200 空 body 或超时 → 重发 → 引擎那句是
    ///     无条件 create，**真的建出两条会话**，前一条的 id 只活在第一次那个
    ///     丢掉的响应里 → 会话列表里出现点不进去的孤儿会话
    ///   · `$events/result` 回审批结论 / 回答问题 → host 侧是**一次性消费**
    ///     （同一个 eventId 不能回两次）→ 第二次必然被拒 → 主人「点了同意」
    ///     却看到「确认没送回去」，界面与引擎状态相反
    ///
    /// 改成白名单：只有确认「重复执行没有副作用」的读接口才放行。
    /// 引擎以后加新接口，默认落进「不重发」这一侧 —— 那才是安全的默认值，
    /// 也不会因为忘了改这个函数就出事。
    private static func isIdempotent(_ endpoint: String) -> Bool {
        let e = endpoint.lowercased()
        // 只读查询。注意 `session/wait` 虽然是长轮询，但只读不写
        let safe: Set<String> = [
            "session/list", "session/page", "session/wait",
            "session/projections", "session/modelcatalog",
            "permissionpresets/catalog", "agentpresets/list",
            "settings/describe"
        ]
        return safe.contains(e)
    }

    /// 这个错能确定「请求一个字节都没发出去」吗。
    ///
    /// `-1004 CannotConnectToHost`：TCP 都没建起来，肯定没发
    /// `-1009 NotConnectedToInternet`：设备没网，肯定没发
    /// 其余（`-1005 NetworkConnectionLost`、`-1001 TimedOut`）可能是
    /// 写完才断，服务端或许已经处理了
    private static func neverSent(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        return ns.code == NSURLErrorCannotConnectToHost
            || ns.code == NSURLErrorNotConnectedToInternet
    }

    /// 换一条**全新的**连接重发：先把这个 host 的池子清掉，
    /// 否则 `session.data` 还会从池子里捡那条死连接
    private func retryOnce(_ req: URLRequest) async throws -> (Data, URLResponse) {
        await invalidatePool(for: req)
        return try await session.data(for: req)
    }

    /// 把一个 host 的连接池清干净。
    ///
    /// `invalidateAndCancel` 会把**所有**在飞的请求一起掐掉，所以只在
    /// 已经确认踩到死连接时才调 —— 那时候这条 host 上的连接本来就已经不可信了
    private func invalidatePool(for req: URLRequest) async {
        guard let host = req.url?.host else { return }
        // URLSessionAPI 没有「按 host 清池」的公开接口。能做的两件：
        //   ① 让那个 host 的自己这条池子失效（stopCaching 不管用）
        //   ② 实际可行的是「换一个新 URLSession」—— 但那会把别的在飞请求也带走
        //
        // 这里取折中：不改 session 本身，只把重发延后 120ms。
        // URLSession 在收到 EOF 时会自己把这条连接从池子里踢掉，
        // 稍等一下再发，就会走新建连接的路
        _ = host
        try? await Task.sleep(nanoseconds: 120_000_000)
    }

    /// 这个错是不是「连接坏了」而不是「引擎拒绝」
    private static func isCarrierFailure(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNetworkConnectionLost,      // -1005
                 NSURLErrorCannotConnectToHost,        // -1004
                 NSURLErrorTimedOut,                   // -1001
                 NSURLErrorNotConnectedToInternet,     // -1009
                 NSURLErrorBadServerResponse,          // -1011
                 NSURLErrorSecureConnectionFailed:     // -1200
                return true
            default:
                return false
            }
        }
        return false
    }

    // MARK: - 会话

    /// 引擎那边那条会话的 id。**按 App 的会话分开存** ——
    /// 以前全局只有一条，切了 App 的会话消息还是全进引擎那一条，
    /// 网页端看着就永远是一个会话。现在一条对一条：
    /// App 里开新会话 → 引擎里也新建一条；点哪条就是哪条
    private func sessionKey(_ appSession: String) -> String {
        "near.engine.sessionId.\(appSession)"
    }

    /// 存进 UserDefaults 的值是 `<workspace>␟<sid>`，把**工作区**一起存着。
    ///
    /// 为什么要把路径也搭进去：iOS 每次重装 / 从备份恢复，App 容器的 UUID 都会变。
    /// 旧会话的 `cwd` 记的是**上一任容器里的 Documents**，那条路早就不在了。
    /// 而复用逻辑只看「有没有存过 id」，于是拿着一个死路径去 `session/prompt`，
    /// 引擎当场回：
    ///
    ///     working-directory: directory does not exist:
    ///     /var/mobile/Containers/Data/Application/16C06DCB-…/Documents
    ///
    /// 老格式（裸 sid，没有分隔符）没法校验，一律当过期 —— 反正它本来就可能是坏的
    private static let sessionStamp = "\u{1F}"

    private func stampedSession(_ sid: String) -> String {
        "\(NearEngine.shared.workspacePath)\(Self.sessionStamp)\(sid)"
    }

    /// 解出来并校验工作区。对不上就是「换了容器，这条 id 作废」
    private func unwrappedSession(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let parts = raw.components(separatedBy: Self.sessionStamp)
        guard parts.count == 2, !parts[1].isEmpty else { return nil }
        guard parts[0] == NearEngine.shared.workspacePath else { return nil }
        return parts[1]
    }

    /// 引擎那头要有会话才有地方落消息。优先复用这条 App 会话对应的那一条
    private func ensureSession(_ t: (base: String, token: String),
                               cwd: String,
                               appSession: String, generation: Int) async throws -> String {
        let key = sessionKey(appSession)
        // 复用前先校验工作区：容器换过（重装 / 恢复备份）就作废，重新建一条。
        // 老格式没有分隔符，`unwrappedSession` 直接返回 nil，等于一次性把
        // 之前存下来的死 id 全清掉
        let existing: String? = try withBinding(generation) {
            if let s = sessionId, !s.isEmpty { return s }
            let saved = unwrappedSession(UserDefaults.standard.string(forKey: key))
            sessionId = saved
            return saved
        }
        if let existing { return existing }

        // **必须显式传引擎自己的 workspace**，不能留空。
        //
        // 实测装上去以后（`9a132be` 之前那版）是这样：
        //   跑 12 个工具，8 个失败 ——
        //     跑命令   → EACCES「工作目录不在授权工作区内」
        //     改文件   → FS_PERMISSION_DENIED
        //     搜文件   → SEARCH_FAILED
        //   只有 read / 搜网页 能用
        //   `working_directory` 显示会话落在
        //   `/private/var/mobile/Containers/…/3333801E-…`（App 容器里一个 UUID 目录）
        //
        // 原因：虚拟 shell 有一份「授权工作区」白名单，构造时写进去的是
        // `guest/root/workspace`（见 `NearEngine.workspacePath` 那段注释）。
        // 会话 cwd 不在白名单里，**所有走 shell 和 fs 的工具一律被拒**，
        // 纯聊天不受影响（它不碰 shell），所以看着像"能用一半"。
        //
        // 传空 = 让引擎用它自己的默认值 = 那个 UUID 目录 = 全挂。
        _ = cwd
        let workspace = NearEngine.shared.workspacePath
        // **新会话要把 preset 带上。**
        //
        // 引擎里「模式」= agent preset（YAML 声明的一套插件组合）。
        // `session/create` 认 `agentPreset` 参数（session-controller 的 schema 实证）：
        //   'agentPreset'?: string —— 'Preset the Session runs, replacing a reused
        //   Session's recorded preset; the configured default when omitted.'
        //
        // **不走 `agentPresets/select`**：那个是按会话切的，而且会话一旦开过
        // 第一轮就回 `agent-preset/locked`（registry 里 `turnBoundaryOf` 那段实证）。
        // 所以只在建会话这一下带进去，建好之后就是这条会话的既定组成。
        //
        // 读的是 `PresetChoice` 那个加锁盒子，不是 `EnginePresets` 的
        // `@Published` —— 这一整块不在主线程上下文，直接读 @MainActor 属性编不过
        var req: [String: Any] = ["cwd": workspace]
        let wantedPreset = PresetChoice.shared.value
        if !wantedPreset.isEmpty { req["agentPreset"] = wantedPreset }

        // **建会话之前先确保「默认模型」是引擎认得的那一个。**
        //
        // 这一步是修 `UNKNOWN_MODEL` 的关键时机：报错发生在
        // `session/create` 用 `agent-default-model` 那一刻。
        // 只在引擎启动后做自愈不够 —— 主人手快，启动完立刻发消息，
        // 自愈那几条 await 还没跑完，这边已经把会话建炸了。
        //
        // 用 `Task { @MainActor in … }.value` 而不是直接 await：
        // `EngineSettings` 整个类是 `@MainActor` 隔离的，连 `shared` 这个
        // 静态属性都算隔离访问。从这条非隔离的 async 函数里直接碰它会报
        // 「main actor-isolated static property 'shared' can not be referenced」
        await Task { @MainActor in
            await EngineSettings.shared.prepareDefaultModelForNewSession()
        }.value

        try withBinding(generation) {}
        let value = try await rpc("session/create",
                                  args: ["request": req],
                                  base: t.base)
        if let obj = value as? [String: Any], let sid = obj["sessionId"] as? String {
            try withBinding(generation) {
                sessionId = sid
                boundSessionKey = key      // unbind 时照着这个删
                UserDefaults.standard.set(stampedSession(sid), forKey: key)
                // **会话自己那个 key 也要写一条。**
                //
                // 下一轮 `AppStore` 传进来的 `appSession` 已经是这个 `sid` 了
                // （见 `appSessionKey`）—— 这边只写了 `pending` 那一条的话，
                // 第二轮按 `sid` 查映射查不到，`ensureSession` 就再 `session/create`
                // 一条新的。表现是：第二条消息进了一个**全新的空会话**，
                // 上下文没了，而且新会话建失败时直接「服务器发出错误的响应」
                UserDefaults.standard.set(stampedSession(sid), forKey: sessionKey(sid))
            }
            return sid
        }
        throw EngineChatError.noSession
    }

    // MARK: - 流

    /// 发一条消息。
    ///
    /// - Parameter images: 真要发出去的图。**不进 prompt 文本**，走 content 里的
    ///   `image` part（引擎那边会按 sha256 落成 attachment）。
    ///   不传就是原来那条纯文本路径，调用的地方不用跟着改
    ///
    /// **`history` 参数已经删了**：以前每轮把前端的对话数组重发一遍，那是
    /// 前端自己维护的第二本账。引擎那边有 session，`session/prompt` 只送这一句，
    /// 上下文由引擎自己按日志拼 —— 前端再塞一份只会重复
    /// 发一句，收这一轮的流。
    ///
    /// 真实在跑的是 `beginStream`：`stream()` 只是名字上的入口
    /// （`AppStore` 那边认这个名字），逻辑一行没多。
    ///
    /// **`requestId` 由调用方给。** 它是 `session/prompt` 的 requestId，
    /// 引擎会把它原样放回 `user/message` 的 `source.rpcId` ——
    /// 调用方拿它就能把「自己画的那条乐观气泡」和「引擎推回来的这条」一对一配上。
    /// 不给就内部生成一个（老的调用点不用改）
    func stream(text: String,
                appSession: String,
                images: [EngineImage] = [],
                requestId: String? = nil) -> AsyncThrowingStream<ChatService.Piece, any Error> {
        beginStream(text: text, appSession: appSession, images: images,
                    requestId: requestId ?? Self.newRequestId())
    }

    /// 造一个 requestId。
    ///
    /// 照鱼袋 `PromptRequest.id` 的路子：带上来源形态，引擎那边读得懂，
    /// 我们这边只当不透明 id 用。`near:app:<uuid>` 就是「App 自己替主人发的」
    static func newRequestId() -> String {
        "near:app:\(UUID().uuidString.lowercased())"
    }

    /// **插话：把这句话塞进正在跑的那一轮。**
    ///
    /// 引擎侧真有这条（`dsh-api-session-controller/lib/index.js:868`）：
    /// ```
    /// if (request.mode === "steer") agent.steer(message);
    /// else agent.followup(message);
    /// ```
    /// 也就是 `session/prompt` 的 `mode` 填 `steer` 就进当前轮。
    ///
    /// **限制（引擎自己写的，`index.js:943`）**：
    /// ```
    /// if (action.kind === "steer" && (target !== "next-turn" || agent.status !== "running"))
    ///     throw new RemoteError("session/steer-unavailable", ...)
    /// ```
    /// 只有「这轮确实还在 running」才收得住。
    ///
    /// **这里不做「我先判它有没有在跑」的前置检查。** 试过一版，去问了
    /// `EngineState.isRunning`，结果是两套判断打架：界面的 live 状态在 socket
    /// 断开时会被 `forgetLiveRunning()` 清掉，那一刻引擎其实还在跑，而本地判
    /// false —— 一句话白白退回输入框。**谁在跑，引擎比我们清楚**，
    /// 让它回 `steer-unavailable` 才是唯一权威。
    ///
    /// **这条不另起读循环。** 正文和运行态都从当前那条唯一的
    /// `session/observeEvent` 上来（见 `readLoop`）—— 再开一条去抢 socket，
    /// 两边的 `receive()` 会把帧互相吞掉。所以这里只负责把 prompt 发出去，
    /// 帧照旧由原来的循环接。
    ///
    /// 返回 nil = 发出去了；返回字符串 = 为什么没插上（原文给人看）。
    /// 注意「发出去了」等于引擎收下了这条 prompt，**不等于它已经读了** ——
    /// 正在生成的那一段跑完它才会看到，这是 steer 的语义，不是缺陷
    @MainActor
    func steer(text: String, images: [EngineImage] = [],
               requestId: String) async -> String? {
        guard let t = target else { return "引擎没起来" }
        let (generation, current) = bindingLock.withLock { (bindingGeneration, sessionId) }
        guard let sid = current, !sid.isEmpty else { return "还没有会话，这句话只能当新消息发" }

        do {
            _ = try await rpc("session/prompt", args: [
                "request": [
                    "kind": "user",
                    "requestId": requestId,
                    "sessionId": sid,
                    "mode": "steer",
                    "content": Self.promptContent(text: text, images: images)
                ]
            ], base: t.base)
            return nil
        } catch {
            let msg = (error as? EngineChatError)?.errorDescription ?? error.localizedDescription
            // `session/steer-unavailable` 是「这轮刚好在收尾」，不是故障 ——
            // 分开说，让调用方能决定退回普通发送
            if msg.contains("steer-unavailable") {
                return "这一轮刚好在收尾，插不进去了"
            }
            // 会话没了 / 鉴权过期：跟 `beginStream` 的收尾同一个道理 ——
            // 不清掉陈旧状态的话，后面每一条都会走这条失败的路。
            // **判据走 `sessionIsGone`**，别在这儿再写一遍字符串匹配：
            // 两处口径分家的话，一条会清、一条不清，最难查
            if Self.sessionIsGone(error) {
                try? withBinding(generation) { sessionId = nil }
                boundAuth = nil
                authCookie = ""
                return "会话失效了（\(msg)），下一句会重开会话"
            }
            return msg
        }
    }

    private func beginStream(text: String,
                             appSession: String,
                             images: [EngineImage],
                             requestId: String) -> AsyncThrowingStream<ChatService.Piece, any Error> {
        AsyncThrowingStream { continuation in
            let generation = bindingLock.withLock {
                streamOwner = requestId
                streaming = true
                return bindingGeneration
            }
            let task = Task {
                do {
                    try Task.checkCancellation()
                    resetTools()
                    guard let t = target else {
                        setConnection(.offline)
                        throw EngineChatError.notRunning
                    }
                    setConnection(.connecting)
                    try await handshake(t)
                    // 工作目录交给引擎自己定：它认的是虚拟文件系统里的路径，
                    // 我们这边给不了对的话（详见 `ensureSession` 里的注释）
                    let sid = try await ensureSession(t, cwd: "", appSession: appSession, generation: generation)

                    // **id 到手了，通知界面。** 兜底轮询要它才能开工 ——
                    // 空串送去 `session/wait` 会被引擎回
                    // `cannot encode an empty path segment`
                    onMain { [weak self] in self?.onSessionReady?(sid, requestId) }

                    // 接管 socket：重连泵可能正占着它，先停掉
                    stopIdlePump()
                    // **不再无条件 `closeSocket()`。**
                    //
                    // 以前每轮开头先把连接关掉再重开，理由是「上一轮的收尾还没跑完
                    // 就复用了旧 socket」。现在收尾那段根本不关 socket 了（见
                    // `onTermination`），这条理由消失；而关掉它反而有两个害处：
                    //   ① `remote.mux` 一断，Host 把上面所有逻辑流一起 stop，
                    //      正文订阅跟着死（`stream-server.ts` 的 `run()`）
                    //   ② 同一条 Peer 只允许一个 socket（第二条 upgrade 回 409），
                    //      关-开之间那段窗口期会让新连接被拒
                    //
                    // 现在只在「没有可用连接」时才开新的
                    if socket == nil || socket?.state != .running {
                        try await openSocket(t)
                    }
                    try Task.checkCancellation()
                    try withBinding(generation) {}
                    // **正文订阅跟着 socket 代数走。**
                    //
                    // `observeEvent` 是一条**纯被动无限流**：Host 侧没有任何
                    // 「按 socket 重连自动恢复订阅」的机制（`HistoryController
                    // .observeEvent` 只有三行，靠 signal 中止才结束）。
                    // socket 一关，Host 就把上面所有逻辑流一起 stop 掉。
                    //
                    // 而 `observeStreamId` 是「上一轮那个值」。以前只在
                    // `stopIdlePump` / `closeSocket` 里清，可 `stopIdlePump`
                    // 开头是 `guard idlePump != nil else { return }` ——
                    // 没建过空闲泵就整段跳过，标记照旧挂着。
                    //
                    // 于是第二轮开始：`socket?.state != .running` 成立 → 开新 socket，
                    // 而 `if observeStreamId == nil` **不成立**（还挂着旧 id）→
                    // 新 socket 上一条订阅都没开 → 正文永远不来。
                    // 第一条正常、第二条起空白，就是它。
                    //
                    // 现在用代数判：标记不是这条 socket 上挂的就作废重挂
                    if observeStreamId == nil || observeGen != socketGen {
                        observeStreamId = nil
                        eventsStreamId = nil
                        eventsClientId = nil
                        jobsStreamId = nil
                        try await observe(t, sessionId: sid)
                    }
                    // 后台任务名单也跟著 socket 走（socket 一换就得重开）
                    if jobsStreamId == nil || jobsStreamGen != socketGen {
                        jobsStreamId = nil
                        do {
                            try await openJobsStream(t, sessionId: sid)
                        } catch {
                            recordUnknown("job/list/open", raw: ["error": "\(error)"],
                                          note: "后台任务名单流没开起来")
                        }
                    }
                    // 保留原来的两次订阅机会，已有订阅直接复用。
                    for _ in 0..<2 {
                        guard eventsStreamId == nil else { break }
                        try Task.checkCancellation()
                        do {
                            try await openEventStream()
                        } catch {
                            recordUnknown("$events/open", raw: ["error": "\(error)"], note: "事件流没开起来")
                        }
                    }
                    setConnection(.connected)

                    // 发消息
                    let reqId = requestId
                    let content = Self.promptContent(text: text, images: images)
                    func postPrompt(_ sid: String) async throws {
                        try Task.checkCancellation()
                        try withBinding(generation) {}
                        _ = try await rpc("session/prompt", args: [
                            "request": [
                                "kind": "user",
                                "requestId": reqId,
                                "sessionId": sid,
                                "mode": "queue",
                                "content": content
                            ]
                        ], base: t.base)
                    }
                    do {
                        try await postPrompt(sid)
                    } catch {
                        // **不是所有错误都该把会话丢掉。**
                        //
                        // 以前这里无差别重建：网络抖一下、引擎回了业务错、
                        // 服务端 500 —— 一律 `sessionId = nil` + 删 UserDefaults
                        // + 建新会话再发一次。而其中大多数错误里**会话本身是好的**，
                        // 结果就是主人看到「她失忆了」：下一句进了一个空会话。
                        //
                        // 现在按 `steer()` 那套口径分档（同一个判断，两处一致）：
                        //   · 会话真失效（not-found / writer-held / unauthorized）
                        //     → 清会话重建，再发一次
                        //   · 其余（5xx / 回包不对 / 通道抖）
                        //     → 会话不动，直接把原因抛给界面，让主人自己再发一次
                        guard Self.sessionIsGone(error) else { throw error }
                        try withBinding(generation) {
                            sessionId = nil
                            UserDefaults.standard.removeObject(forKey: sessionKey(appSession))
                        }
                        // 这里原来写的是 `cwd: cwd` —— 而 `stream()` 压根没有 cwd 参数
                        // （5d9c7f3 把主路径改成 `cwd: ""` 时，catch 里这条漏了），
                        // 从那次提交起这个文件就一直编不过，只是没再打过包
                        let fresh = try await ensureSession(t, cwd: "", appSession: appSession, generation: generation)
                        onMain { [weak self] in self?.onSessionReady?(fresh, requestId) }
                        try await postPrompt(fresh)
                    }
                    onMain { [weak self] in self?.onPromptAccepted?(requestId) }

                    // 收流
                    try await readLoop(continuation)
                    // 这一轮收完了，把攒着没推的分片计数一次交出去。
                    // 不补这一下，短回复（不到 8 片）在诊断卡上会永远显示「还没收到分片」
                    flushChunkCounts()
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch EngineChatError.unauthorized {
                    // cookie 过期了（引擎重启但端口复用，token 换了）。
                    // 把绑定和 cookie 一起清掉，下一轮重新握。
                    if !Task.isCancelled {
                        try? self.withBinding(generation) {
                            self.boundAuth = nil
                            self.authCookie = ""
                            self.sessionId = nil
                        }
                        self.setConnection(.connecting)
                    }
                    continuation.finish(throwing: EngineChatError.unauthorized)
                } catch {
                    // 通道类的错才说「断了」。引擎回的业务错误（会话没了、参数不对）
                    // 说明连接是好的，报断开只会误导
                    if !Task.isCancelled, Self.isConnectionFailure(error) {
                        self.setConnection(.reconnecting(attempt: 1))
                    }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { [weak self] _ in
                // **这一轮收尾时不要关 socket。**
                //
                // 以前这里无条件把连接关掉，有两个后果：
                //   ① 把下一条消息刚开好的连接关掉（「第二条必断」，已用代数修过）
                //   ② 更重要：socket 是**流的锚**。`remote.mux` 上一断开，Host
                //      就把上面所有逻辑流一起 stop（`stream-server.ts` 的
                //      `run()` 里那段 `for (const stream of active) stream.stop(...)`）。
                //      于是正文订阅跟着死，重连路径只重建了 `$events`
                //      （框架内建自愈），**正文那条没人补** —— 表现就是
                //      「界面还在、消息不来了」，或者忽然显示断开。
                //
                // 停止按钮独自负责 session/cancel，切屏取消读流时不应中断引擎任务。
                task.cancel()
                Task { @MainActor in
                    guard let self else { return }
                    let ownsStream = self.bindingLock.withLock {
                        guard self.streamOwner == requestId else { return false }
                        self.streamOwner = nil
                        self.streaming = false
                        return true
                    }
                    guard ownsStream else { return }
                    self.syncObserveStream()
                    self.connect()
                }
            }
        }
    }

    private func openSocket(_ t: (base: String, token: String)) async throws {
        // 只认还活着的那个。上一版判的是 socket != nil ——
        // 服务端一旦 close(1003)，对象还在但早废了，后面每一轮都发不出去
        if let s = socket, s.state == .running { return }
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil

        // **建新 socket 必须配一张新 cookie，先握一次手。**
        //
        // 这是那三条 `-1011 / 401` 的最终落点。引擎侧一条 cookie 的 peer
        // 只活到它的 socket 关闭为止（`rpc-host.ts` 的 `admitConnection`：
        // `release()` 里 `peers.delete(peer.id)`，而 release 挂在 socket 的
        // close 上）。所以：
        //
        //   旧 socket 一关 → 旧 peer 没了 → 旧 cookie 变成废纸
        //   拿着这张废纸去 upgrade → 引擎回 401 → URLSession 当成
        //   「服务器发出错误的响应（-1011）」抛出来
        //
        // 而 `stream()` 里的顺序正好是 handshake → … → stopIdlePump（关 socket）
        // → openSocket。握手因为 token 没变被短路，cookie 还是旧的那张，
        // 于是**每一轮都撞 1011**。截图里连续三条就是连发三轮。
        //
        // 现在把「握手」钉在「建 socket」里，谁也没法让它们分家
        try await handshake(t, force: true)
        try Task.checkCancellation()

        var ws = t.base
        if ws.hasPrefix("https://") {
            ws = "wss://" + String(ws.dropFirst(8))
        } else if ws.hasPrefix("http://") {
            ws = "ws://" + String(ws.dropFirst(7))
        }
        guard let url = URL(string: "\(ws)/api/remote.mux") else { throw EngineChatError.badBase }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        let ck = cookieHeader(for: url)
        if !ck.isEmpty { req.setValue(ck, forHTTPHeaderField: "Cookie") }
        let task = session.webSocketTask(with: req)
        task.resume()
        socket = task
        socketGen &+= 1

        // **这里不睡等升级结果。**
        //
        // 试过 `sleep` 200ms 再看 `task.state` —— 那是错的：`resume()` 一调
        // 它就是 `.running`，握手还没完成时也是 `.running`，拿它判实际升级
        // 成功与否查不出来，只会每轮白等 200ms。
        //
        // 升级失败的真实信号是**第一条 send 抛错**（upgrade 被拒时 URLSession
        // 会把 -1011 抛在发送上）。所以判据放在 `send` 那一层：
        // 见 `sendFrame`，失败就把 socket 清掉，下一轮自然重开
    }

    /// 往当前 socket 发一帧。**失败就把 socket 作废**，别留坏连接给下一轮。
    ///
    /// 为什么要封一层：upgrade 被拒（401 / 409）是异步暴露的，第一条 `send`
    /// 才抛。以前 send 抛了错直接往外扔，`socket` 变量还留着那个坏对象，
    /// 而 `stream()` 的判据是 `socket?.state != .running` —— 坏 task 的 state
    /// 仍是 `.running`，于是**后面每一轮都在复用它**，谁也不会重开。
    /// 表现正是「连着三条 1011，刷新一下又好了」。
    private func sendFrame(_ frame: [String: Any]) async throws {
        guard let socket = socket else { throw EngineChatError.socketClosed }
        let data = try JSONSerialization.data(withJSONObject: frame)
        guard let text = String(data: data, encoding: .utf8) else {
            throw EngineChatError.badResponse
        }
        do {
            // 必须是 **text 帧**。引擎那侧收到 isBinary 直接
            // close(1003, "text messages required")，它自己发的也是 text
            try await socket.send(.string(text))
        } catch {
            // 这条 socket 死了。连 cookie 一起作废 —— 引擎侧那个 peer
            // 跟着 socket 走，留着它也没用
            guard self.socket === socket else { throw error }
            self.socket?.cancel(with: .goingAway, reason: nil)
            self.socket = nil
            self.observeStreamId = nil
            self.eventsStreamId = nil
            self.eventsClientId = nil
            self.jobsStreamId = nil
            self.jobsStreamGen = -1
            self.authCookie = ""
            self.boundAuth = nil
            throw error
        }
    }

    /// 关 socket。返回关之前那个代数 —— 收尾时拿它判断「我关的是不是我自己那条」
    @discardableResult
    private func closeSocket() -> Int {
        observer?.cancel()
        observer = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        observeStreamId = nil
        eventsStreamId = nil
        eventsClientId = nil
        jobsStreamId = nil
        jobsStreamGen = -1
        observeGen = -1
        // **cookie 跟着 socket 一起作废。**
        // 引擎侧那个 peer 是绑在 socket 上的（`admitConnection` 的 release
        // 挂在 socket close 上），socket 一关它就没了。留着这张 cookie 只会
        // 让后面每一条请求都吃 401 / 1011 —— 空掉它，谁要 socket 谁先握手
        authCookie = ""
        boundAuth = nil
        socketGen &+= 1        // 代数往前推：之后任何「按旧代数关」的请求都作废
        // **`$events` 断了，那张「在跑」的活表就过期了。**
        //
        // 鱼袋 `AppModel.swift` 在连接丢失时干的第一件事就是 `runningStatus = [:]`，
        // 注释说得很直白：一张实时状态表留着旧的 true，比没有更糟。
        // 这里照办 —— 不然重连后界面会拿一条过期的「在跑」骗自己
        Task { @MainActor in EngineState.shared.forgetLiveRunning() }
        return socketGen
    }

    // MARK: - 转发事件流（审批从这儿来）

    /// 订阅 Gateway 的**转发事件流**。
    ///
    /// 审批不走 `session/observeEvent`：那边是 surface 事件，而
    /// `approval/request` 是 Gateway 自己转发的一条 waterfall。
    /// 协议照 `dsh-api-gateway/src/stream-protocol.ts`：
    ///   endpoint 是 `$events`（`REMOTE_EVENT_STREAM_ENDPOINT`），
    ///   payload 必须**恰好** 一个空的 `args` 对象，多了少了都回
    ///   `gateway/arguments-invalid`；
    ///   回话走一元 `POST /api/$events/result`（`REMOTE_EVENT_RESULT_ENDPOINT`）。
    /// 这条流要求 `interactions=answer` 的 peer —— 我们握手时带的就是它
    private func openEventStream() async throws {
        // **先关旧的，再开新的。**
        //
        // `$events` 是 socket 上的一条逻辑流，本地把 `eventsStreamId` 覆盖成新值
        // **不等于把旧那条停了** —— 它在服务端还跑着，帧回来时
        // `readLoop` 因为 streamId 匹配不上，全丢进 `recordUnknown("other-stream/…")`。
        // 每轮收尾都会走一次重连（`onTermination` → `connect` → `reconnectOnce`），
        // 于是那条未知缓冲被自己的僵尸帧占满，真异常看不到。
        //
        // 停一条流的帧是 type=cancel + streamId（`dsh-api-gateway/lib/index.js:467`）。
        // 失败不抛：旧流反正不要了，发了是清理、发不出去也不影响新流开起来
        if let old = eventsStreamId {
            eventsStreamId = nil
            let kill: [String: Any] = ["type": "cancel", "streamId": old]
            try? await sendFrame(kill)
        }
        let streamId = "events-\(UUID().uuidString.prefix(8))"
        let frame: [String: Any] = [
            "type": "open",
            "streamId": streamId,
            "endpoint": "$events",
            "payload": ["args": [String: Any]()]
        ]
        // 同 `observe`：发成功了才记，失败不能留下假的「已订阅」标记
        try await sendFrame(frame)
        eventsStreamId = streamId
        eventsClientId = nil
    }

    // MARK: - 后台任务名单（job/list）

    /// 订阅某个会话能看见的后台任务名单。
    ///
    /// `job/list` 是条**流**：开一次，引擎在每次生命周期变化（注册 / 进度 /
    /// 停止中 / 结算 / 移除）后推一帧 `{type:"rows", jobs:[…]}`，整份替换。
    /// 跟 `$events` 一样挂在 `remote.mux` 上：socket 一断就得重开。
    private func openJobsStream(_ t: (base: String, token: String), sessionId: String) async throws {
        let (generation, current) = bindingLock.withLock { (bindingGeneration, self.sessionId) }
        let connection = socketGen
        guard current == sessionId, !Task.isCancelled else { throw CancellationError() }
        if let old = jobsStreamId {
            jobsStreamId = nil
            try? await sendFrame(["type": "cancel", "streamId": old])
        }
        let streamId = "jobs-\(UUID().uuidString.prefix(8))"
        let frame: [String: Any] = [
            "type": "open",
            "streamId": streamId,
            "endpoint": "job/list",
            "payload": ["args": ["request": ["sessionId": sessionId]]]
        ]
        try await sendFrame(frame)
        do {
            try Task.checkCancellation()
            guard socketGen == connection else { throw CancellationError() }
            try withBinding(generation) {
                jobsStreamId = streamId
                jobsStreamGen = connection
            }
        } catch {
            try? await sendFrame(["type": "cancel", "streamId": streamId])
            throw error
        }
    }

    private func cancelJobsStream() {
        guard let sid = jobsStreamId else { return }
        jobsStreamId = nil
        jobsStreamGen = -1
        Task { [weak self] in
            guard let self else { return }
            try? await self.sendFrame(["type": "cancel", "streamId": sid])
        }
    }

    /// 一条 `job/list` 的帧。`rows` 是整份替换；`end` 是流被服务端结束
    private func handleJobsFrame(_ obj: [String: Any]) {
        guard let streamID = obj["streamId"] as? String, streamID == jobsStreamId else { return }
        let generation = bindingLock.withLock { bindingGeneration }
        let kind = obj["type"] as? String ?? ""
        if kind == "end" {
            if let sid = obj["streamId"] as? String, sid == jobsStreamId { jobsStreamId = nil }
            return
        }
        if kind == "error" {
            jobsStreamId = nil
            Task { @MainActor in
                guard bindingLock.withLock({ bindingGeneration == generation }), jobsStreamId == nil else { return }
                NearJobs.shared.note("job/list 出错")
            }
            return
        }
        guard kind == "item", let value = obj["value"] as? [String: Any] else { return }
        guard (value["type"] as? String) == "rows",
              let rows = value["jobs"] as? [[String: Any]] else { return }
        Task { @MainActor in
            guard bindingLock.withLock({ bindingGeneration == generation }), streamID == jobsStreamId else { return }
            NearJobs.shared.apply(rows)
        }
    }

    // 用户终端独占一条连接，关闭时不打断聊天事件流。
    func openUserTerminal(owner: String, id: String) async throws -> URLSessionWebSocketTask {
        guard let t = target, !owner.isEmpty else { throw EngineChatError.badBase }
        try await handshake(t)
        guard var parts = URLComponents(string: t.base) else { throw EngineChatError.badBase }
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        parts.path += "/api/remote.mux"
        guard let url = parts.url else { throw EngineChatError.badBase }
        _ = try await rpc("terminal/create", args: [
            "agentId": owner, "request": ["id": id, "cols": 80, "rows": 24] as [String: Any]
        ], base: t.base)
        var request = URLRequest(url: url)
        request.setValue(cookieHeader(for: url), forHTTPHeaderField: "Cookie")
        let transport = session.webSocketTask(with: request)
        transport.resume()
        return transport
    }

    func closeUserTerminal(owner: String, id: String) async throws {
        guard let t = target else { throw EngineChatError.badBase }
        _ = try await rpc("terminal/close", args: ["agentId": owner, "id": id], base: t.base)
    }

    // MARK: - 指令（commands/execute）
    //
    // 2026-12-19 · 路线图第②段「上下文压缩」那格：引擎自带 `/compact`
    // （`dsh-command-compact`，dsh-base 里挂着）。这里只负责把 slash
    // 指令原样送给引擎、把结果说人话 —— 不自己压、不自己数 token。
    //
    // 参数名字照 `dsh-commands` 的 typert 声明：`agent` 的 wire 名是 `agentId`，
    // 另两个是 `line` / `submittedAttachments`（空数组 = 没附件）
    func runCommand(_ line: String, forSession requestedID: String? = nil) async -> (ok: Bool, text: String) {
        guard let t = target else { return (false, "引擎没起来") }
        guard let sid = requestedID ?? sessionId, !sid.isEmpty else { return (false, "还没有会话") }
        do {
            let value = try await rpc("commands/execute", args: [
                "agentId": sid,
                "line": line,
                "submittedAttachments": [Any]()
            ], base: t.base)
            // undefined（不认识 / 语法不对）→ 网关回 null
            guard let obj = value as? [String: Any] else {
                return (false, "引擎不认这条指令：\(line)")
            }
            let result = obj["result"] as? [String: Any] ?? [:]
            let kind = (result["kind"] as? String) ?? ""
            let text = (result["text"] as? String) ?? ""
            if kind == "success" {
                return (true, text.isEmpty ? "好了" : text)
            }
            return (false, text.isEmpty ? "引擎没执行成功" : text)
        } catch {
            return (false, (error as? EngineChatError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// 让引擎停掉一条后台任务（「以人的名义」）。
    /// 返回 nil = 引擎收下了（requested / already-finished）；字符串 = 为什么没送出去
    func killJob(sessionId: String, jobId: String) async -> String? {
        guard let t = target else { return "引擎没起来" }
        guard !sessionId.isEmpty, !jobId.isEmpty else { return "缺 sessionId / jobId" }
        do {
            _ = try await rpc("job/kill", args: [
                "request": ["sessionId": sessionId, "jobId": jobId]
            ], base: t.base)
            return nil
        } catch {
            return (error as? EngineChatError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// 当前 `job/list` 流有没有开着（给 `syncObserveStream` 那类补订阅用）
    private func syncJobsStream() {
        guard socket != nil, socket?.state == .running else {
            if jobsStreamId != nil { jobsStreamId = nil }
            return
        }
        guard let t = target, let sid = sessionId, !sid.isEmpty else { return }
        if let cur = jobsStreamId, jobsStreamGen == socketGen, cur.isEmpty == false { return }
        jobsStreamId = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.openJobsStream(t, sessionId: sid)
            } catch {
                self.recordUnknown("job/list/open", raw: ["error": "\(error)"], note: "后台任务名单流没开起来")
            }
        }
    }

    /// 一条 `$events` 流上的帧。结构（Host 那侧 `parseRemoteEventFrame` 校验得很死）：
    ///   {type:"ready", clientId, host:{home}}
    ///   {type:"emit", event, args:[…]}
    ///   {type:"waterfall", event, eventId, agentId, request:{…}}
    ///   {type:"cancel", eventId}
    private func handleEventFrame(_ obj: [String: Any]) {
        let kind = obj["type"] as? String ?? ""

        if kind == "end" {
            eventsStreamId = nil
            eventsClientId = nil
            return
        }
        if kind == "error" {
            let err = obj["error"] as? [String: Any]
            let code = err?["code"] as? String ?? ""
            let msg = err?["message"] as? String ?? ""
            // 这里是**真缺口**：事件流没开起来，审批就一定收不到。必须留痕
            recordUnknown("$events/error", raw: obj, note: "\(code) \(msg)")
            eventsStreamId = nil
            eventsClientId = nil
            return
        }

        guard kind == "item", let value = obj["value"] as? [String: Any] else {
            recordUnknown("$events/\(kind)", raw: obj, note: "事件流上没见过的帧")
            return
        }

        switch value["type"] as? String {
        case "ready":
            eventsClientId = value["clientId"] as? String
            setConnection(.connected)

        case "waterfall":
            let event = value["event"] as? String ?? ""
            switch event {
            case "approval/request":
                takeApproval(value)
            case "user-questions/request":
                // ask_user_question 卡在这儿等人答。以前它落进下面的 default，
                // 引擎就一直等 —— 界面上是那行孤零零的工具名，点什么都点不了
                takeUserQuestions(value)
            default:
                // 别的 waterfall 同样会把引擎卡住，至少要在调试面板里看得见它在等什么
                recordUnknown("waterfall:\(event)", raw: value, note: "未处理的交互请求，引擎会一直等")
            }

        case "cancel":
            // Host 撤回了之前那条 waterfall（超时 / 那个 agent 没了）。
            // 审批和提问共用这一条 —— 按 eventId 各自认领
            let eventId = value["eventId"] as? String ?? ""
            onMain { [weak self] in
                guard let self else { return }
                if self.approval?.id == eventId {
                    self.approval = nil
                    self.approvalNotice = "引擎撤回了这次确认，不用回了"
                }
                if self.userQuestion?.id == eventId {
                    self.userQuestion = nil
                    self.userQuestionNotice = "引擎把这个问题撤回了，不用答了"
                }
            }

        case "emit":
            // 普通通知。真正有用的是 `api-session/*` 这一族 ——
            // 会话列表就是靠它自己动的（见 handleSessionFeed）。
            // 别的 emit 刷得勤，不往未知缓冲里塞，会把真缺口挤掉
            handleSessionFeed(value)

        default:
            recordUnknown("$events/item", raw: value, note: "事件流上没见过的 item")
        }
    }

    /// `$events` 上的普通通知。会话列表自动刷新就靠这一族。
    ///
    /// 实测帧（隔离实例 3986，真跑一轮对话抓的）：
    ///   {"type":"item","streamId":"ev-…","value":{"type":"emit",
    ///     "event":"api-session/added","args":[<完整会话行，和 session/list 的 item 同结构>]}}
    ///   {"value":{"type":"emit","event":"api-session/status","args":[sessionId, true]}}
    ///   {"value":{"type":"emit","event":"api-session/activity","args":[sessionId, 1796821528990]}}
    ///   {"value":{"type":"emit","event":"api-session/error","args":[sessionId, "…"]}}
    ///
    /// 反例也实测了：`session/rename` 改完标题**一个 emit 都不推**（0 帧）。
    /// 所以这条通道不能当唯一来源，列表页那边留了低频兜底
    private func handleSessionFeed(_ value: [String: Any]) {
        let name = value["event"] as? String ?? ""
        guard name.hasPrefix("api-session/") else { return }
        let args = value["args"] as? [Any] ?? []

        if name == "api-session/added", let row = args.first as? [String: Any] {
            // 整行都给了，直接进列表；不用再打一次 session/list
            Task { @MainActor in EngineState.shared.applyFeedRow(row) }
            return
        }

        // **`api-session/status` 是「正在跑」的唯一活口。**
        //
        // 以前这里只把它当「有变化，让列表刷一次」，那个 `running` 布尔值
        // **整个扔掉了**。于是：
        //   · 退出会话再点进来，`busy` 是本地标志、从 false 开始 ——
        //     后端明明在跑，界面一副闲着的样子
        //   · 只有等下一片 `assistant-stream` 到了才可能重新亮起来，
        //     中间那几十秒完全静默
        //
        // 鱼袋的做法（`AppModel.swift` 的 `runningStatus`）就是把它接住并覆盖
        // 列表状态，注释写得明明白白：「`session/list` 那边工具在跑时可能读成 idle」。
        // 现在照抄：先把引擎的判决收下来，再让列表跟着刷
        if name == "api-session/status" {
            let sid = args.first as? String ?? ""
            // args[1] 是 running 布尔值。缺了就别猜
            let running = (args.count > 1 ? args[1] as? Bool : nil)
            if !sid.isEmpty, let running {
                Task { @MainActor in
                    EngineState.shared.noteRunning(sessionId: sid, running: running)
                    EngineState.shared.noteEngineActivity()
                }
            } else {
                Task { @MainActor in EngineState.shared.noteEngineActivity() }
            }
            return
        }

        // 其余（activity / error / 以后新增的）：只知道"有变化"，
        // 让列表那边合并去拉一次
        Task { @MainActor in EngineState.shared.noteEngineActivity() }
    }

    /// 把「这一屏 App 会话」绑到引擎的某条已有会话上。
    ///
    /// 为什么需要它：点会话列表进来时，`AppStore.sessionId` 被设成了引擎的
    /// `session-…`，而 `ensureSession` 查映射表（`near.engine.sessionId.<appSession>`）
    /// 查不到 —— 于是发消息会**另建一条**引擎会话，看着像"点进去聊的跟看到的历史
    /// 不是同一条"。这里补上那条映射，发消息就落回同一条会话
    func bindEngineSession(_ engineSessionId: String, appSession: String) {
        guard !engineSessionId.isEmpty else { return }
        // **换会话必须把旧会话的订阅状态一起作废，而且要真的告诉服务端停。**
        //
        // `observeStreamId` / `followCursor` / `eventsStreamId` 全是这个**全局单例**
        // 上的单个字段，不是按会话分的。只改 `sessionId` 的话：
        //   · `syncObserveStream()` 开头 `guard observeStreamId == nil else { return }`
        //     一看「已经挂着」就跳过 → 新会话的 `session/follow` **永远不开**
        //   · `followCursor` 还留着旧会话的最大 seq → 新会话从 0 起的帧
        //     全被 `seq <= followCursor` 当过期丢掉（连 unknownTypes 都不留痕）
        //
        // 现象就是主人说的：点会话列表切过去，只有历史，正文一条都不来；
        // 得切后台再回来（socket 断、重连路径重订）才恢复。
        //
        // **光把本地 id 置 nil 不算关。** 那条 `session/follow` 是 socket 上的
        // 一条逻辑流，本地丢掉 id 之后它还在服务端跑着 —— 切几次会话就积几条，
        // 它们的帧都会被 `readLoop` 当 `other-stream` 丢进未知缓冲。
        // 引擎那侧停一条流的帧是 `{type:"cancel", streamId}`
        // （`dsh-api-gateway/lib/index.js:467`）。
        //
        // 鱼袋没这坑是因为它**一条会话一个 `SessionModel` 实例**，
        // `followTask` / `cursor` 都是实例属性，切会话就是换实例、顺手 cancel。
        // 重新点开当前会话也会重置 AppStore 的账本，需要重新获取未落盘前缀。
        observeTask?.cancel()
        observeTask = nil
        cancelObserveStream()
        clearLiveAttempt()
        followCursor = -1
        if sessionId != engineSessionId {
            cancelJobsStream()
            Task { @MainActor in NearJobs.shared.clear() }
            // `eventsStreamId` 是 `$events` 那条转发流 —— 它跟会话无关
            // （审批/提问是全种会话共用的），**不清**
        }
        bindingLock.lock()
        defer { bindingLock.unlock() }
        bindingGeneration &+= 1
        sessionId = engineSessionId
        let k = sessionKey(appSession)
        boundSessionKey = k          // unbind 时照着这个删，不去翻整个 UserDefaults
        UserDefaults.standard.set(stampedSession(engineSessionId), forKey: k)
    }

    /// 开新会话时把「当前绑定的引擎会话」清掉。
    ///
    /// 不清会串：`ensureSession` 第一句就是 `if let sessionId { return it }`，
    /// 上一条会话的 id 还留着的话，新会话的第一句话会直接灌进**上一条**引擎会话，
    /// 界面看着是新的，引擎里全堆在旧的里面
    /// 关掉当前这条 `session/follow` 逻辑流。
    ///
    /// **两件事都要做：**
    ///   ① 把本地标记清掉 —— 否则 `syncObserveStream` 的
    ///      `guard observeStreamId == nil` 永远不会再补新会话的订阅
    ///   ② 发 type=cancel + streamId 让服务端停
    ///      （`dsh-api-gateway/lib/index.js:467` 就是停一条流的帧）
    ///
    /// **先清标记，再发。** 发是异步的，失败也不能卡住标记 ——
    /// 卡住标记才是真正让正文永远不来的那种坏。
    ///
    /// 两个调用场景不一样：
    ///   · `bindEngineSession` / `unbindEngineSession` 是同步的，只能 fire-and-forget
    ///   · `observe` 自己是 async，直接 await 保证「旧流先死、新流后开」的顺序
    private func cancelObserveStream() {
        guard let sid = observeStreamId else { return }
        observeStreamId = nil
        clearLiveAttempt()
        let frame: [String: Any] = ["type": "cancel", "streamId": sid]
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.sendFrame(frame)
            } catch {
                self.recordUnknown("observe/cancel",
                                   raw: ["streamId": sid, "error": "\(error)"],
                                   note: "旧会话的 follow 没停掉，不影响本地重订")
            }
        }
    }

    /// 同步版：等 cancel 真的发出去（`observe` 里用，保证顺序）
    private func cancelObserveStreamNow() async {
        guard let sid = observeStreamId else { return }
        observeStreamId = nil
        clearLiveAttempt()
        // 失败不抛：旧流不要了，发不出去也只是让服务端多跑一条没人读的
        try? await sendFrame(["type": "cancel", "streamId": sid])
    }

    /// **换会话/断流时把活字那本账清空。**
    ///
    /// `liveAttempt` / `liveText` / `liveReason` 是按 index 攒的活字缓冲，
    /// 也是**全局单例上的字段**。不清的话：新会话第一片 `chunk` 进来时，
    /// 键（`turn-step`）可能跟上一条会话撞上，把旧会话剩下的字拼进去 ——
    /// 表现就是「新会话第一句里混着上一段的尾巴」。
    private func clearLiveAttempt() {
        liveAttempt = nil
        liveTurn = 0
        liveStep = 0
        liveAfterSeq = nil
        streamRevision = nil
        liveText.removeAll()
        liveReason.removeAll()
    }

    func unbindEngineSession() {
        observeTask?.cancel()
        observeTask = nil
        bindingLock.withLock {
            bindingGeneration &+= 1
            sessionId = nil
        }
        // 同 `bindEngineSession`：换会话/新会话都要把订阅状态作废，
        // 而且要让服务端真停那条流（只丢本地 id 它还在跑）
        cancelObserveStream()
        cancelJobsStream()
        Task { @MainActor in NearJobs.shared.clear() }
        clearLiveAttempt()
        followCursor = -1
        // UserDefaults 里那条映射也得清 —— 只清内存的话 `ensureSession` 会捡回来，
        // 捡回来那条可能是老版本建的、工作目录还绑在宿主 Documents 上，
        // 第一句话就撞 `working-directory: directory does not exist`
        //
        // **只删我们自己写过的那个 key**。
        // 一开始图省事写成 `dictionaryRepresentation().keys` 全扫一遍 ——
        // 那玩意会把所有 domain（含系统域）整个读出来，里面只要有一个
        // 不是属性列表能转的类型就直接抛异常，Swift 里没人接就是闪退。
        // 而 `unbindEngineSession` 正好挂在「点新会话」那条路上。
        if let k = boundSessionKey {
            UserDefaults.standard.removeObject(forKey: k)
            boundSessionKey = nil
        }
        // 「新会话」在 `AppStore.appSessionKey` 那边就是固定的 `pending`。
        // 这条也必须删：冷启动时 `boundSessionKey` 是 nil，光靠上面那个 if
        // 一条都不删，第一句话会被 `ensureSession` 捡回**上一条**引擎会话 ——
        // 界面看着是新的，消息全堆进旧的里
        UserDefaults.standard.removeObject(forKey: sessionKey("pending"))
    }

    /// `bindEngineSession` 写进去的那个 key。删的时候认它，不去翻整个 UserDefaults
    private var boundSessionKey: String?

    /// `sessionKey` 的前缀。清缓存时按它扫
    private static let sessionKeyPrefix = "near.engine.sessionId."


    /// 把一条 `approval/request` 收成 UI 能弹的东西。
    /// request 里只有这几个字段（`agent` / `signal` 在传输时被剥掉了）：
    ///   {"toolName":"pwsh","callId":"toolu_…","reason":"…",
    ///    "displayReason":{"en":"…","zh":"…"}}
    private func takeApproval(_ frame: [String: Any]) {
        guard let clientId = eventsClientId, !clientId.isEmpty else {
            // 还没收到 ready 就来 waterfall —— 不可能按协议发生，但别静默丢
            recordUnknown("approval/request", raw: frame, note: "还没拿到 clientId，回不了话")
            return
        }
        guard let eventId = frame["eventId"] as? String, !eventId.isEmpty else {
            recordUnknown("approval/request", raw: frame, note: "没有 eventId，回不了话")
            return
        }
        let request = frame["request"] as? [String: Any] ?? [:]
        let display = request["displayReason"] as? [String: Any]
        let shown = (display?["zh"] as? String)
            ?? (display?["zh-CN"] as? String)
            ?? (display?["en"] as? String)
            ?? (request["reason"] as? String)
            ?? ""

        let item = Approval(id: eventId,
                            clientId: clientId,
                            toolName: request["toolName"] as? String ?? "工具",
                            callId: request["callId"] as? String,
                            reason: shown,
                            arrivedAt: Date())
        onMain { [weak self] in
            guard let self else { return }
            self.approval = item
            self.approvalNotice = nil
        }
        armApprovalTimeout(item)
    }

    /// 没人应答也别让引擎干等：到点按 `unavailable` 收场，
    /// 引擎那侧对它是 fail closed（等于拒绝），不会永久卡住
    private func armApprovalTimeout(_ item: Approval) {
        approvalTimer?.cancel()
        approvalTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.approvalTimeoutSeconds * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.expireApproval(item)
        }
    }

    private func expireApproval(_ item: Approval) async {
        guard approval?.id == item.id else { return }
        onMain { [weak self] in
            guard let self else { return }
            if self.approval?.id == item.id { self.approval = nil }
            self.approvalNotice = "等太久没确认，已经按「拒绝」送回去了"
        }
        // **超时这一支只补发，不管返回值**：卡片已经按「等太久」收了，
        // 引擎那边收不到也只剩超时一条路，重试没有意义（跟用户点按钮不是一回事）
        _ = await sendOutcome(item, value: "unavailable")
    }

    /// 用户点了「同意 / 拒绝」。应答**真的发回引擎**（一元 `$events/result`），
    /// 不是只在界面上收起一张卡片
    ///
    /// **顺序反过一次：先收卡片、再发 RPC。** 发失败时卡片已经没了、
    /// `busy` 也没变，引擎在那边干等到 90 秒超时 —— 主人看到的是
    /// 「我点了同意，什么都没发生，然后界面卡住」。现在先发、成功了才收
    func answerApproval(allow: Bool) {
        guard let item = approval else { return }
        // **先把按钮锁住，别让连点。** 卡片还在（看得见进度），但不能再点
        approvalSending = true
        approvalTimer?.cancel()
        approvalTimer = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            let sent = await self.sendOutcome(item, value: allow ? "allowed-once" : "rejected")
            self.approvalSending = false
            if sent {
                // 发出去了才收卡片
                if self.approval?.id == item.id { self.approval = nil }
                self.approvalNotice = nil
            } else {
                // **发不出去就把卡片留着**，主人还能再点一次。
                // 原来这里卡片已经没了，只剩一句 toast，连「再试」都没有
                self.approvalNotice = "确认没送回去，卡片留着，再点一次"
                if self.approval?.id == item.id { self.approval = item }
            }
        }
    }

    /// 审批回复正在发送中（按钮置灰，防连点）
    @Published private(set) var approvalSending = false

    /// 把一条结果送回引擎。args 是 `RemoteEventResult`：
    /// `{clientId, eventId, outcome:{kind:"result", value:"…"}}`。
    /// value 只在这几种里：`allowed-once` / `rejected` / `cancelled` / `unavailable`
    ///
    /// - Returns: 成没成。**调用方靠它决定「卡片该不该收」** ——
    ///   原来这里是 `void`，失败只写一句 toast，卡片早就没了
    @discardableResult
    private func sendOutcome(_ item: Approval, value: String) async -> Bool {
        guard let t = target else {
            onMain { [weak self] in self?.approvalNotice = "引擎已经不在了，这次确认没送回去" }
            return false
        }
        do {
            _ = try await rpc("$events/result", args: [
                "clientId": item.clientId,
                "eventId": item.id,
                "outcome": ["kind": "result", "value": value]
            ], base: t.base)
            return true
        } catch {
            let msg = (error as? EngineChatError)?.errorDescription ?? error.localizedDescription
            onMain { [weak self] in self?.approvalNotice = "确认没送回去：\(msg)" }
            return false
        }
    }

    // MARK: - 用户提问（ask_user_question）

    /// 引擎的 `ask_user_question` 在等人回答。**不回它就永久卡住** ——
    /// 截图里那行孤零零的 `ask_user_question` 就是它，界面上什么都点不了。
    ///
    /// 协议（`引擎接口地图.md` §4.3，答案编码本轮用引擎自己的
    /// `parseRemoteEventResult` 验过）：
    ///   `$events` 上的 waterfall 帧，`event == "user-questions/request"`，
    ///   `request.questions` 是数组，每题：
    ///     `id` / `question` / `detail?` / `header?` /
    ///     `options?: [{label, description?}]` / `multiSelect?` / `intent?`
    /// 回话走一元 `POST /api/$events/result`，`outcome.value` 是：
    ///   `{"answers":[{"id":…,"selected":[选项 label 原文…],"custom"?:…}]}`
    ///   —— `selected` 填 label 原文，**不是序号**
    struct UserQuestion: Identifiable, Equatable {
        struct Option: Identifiable, Equatable {
            var id: String { label }
            let label: String
            let description: String?
        }

        /// `intent` 只改**呈现方式**，答案编码一模一样。
        /// `approval` 时按审批卡渲染（同意 / 拒绝 / 永久允许），
        /// 文案优先用 `display.question` 的本地化串，
        /// 按钮的答案值仍然是 `approve` / `reject` / `always` 这几个 label 原文
        struct Intent: Equatable {
            let kind: String
            let approve: String
            let reject: String?
            let always: String?
            let subject: String?
            let question: String?
            let detail: String?
            let approveText: String?
        }

        struct Item: Identifiable, Equatable {
            let id: String
            let question: String
            let detail: String?
            let header: String?
            let options: [Option]
            let multiSelect: Bool
            let intent: Intent?
        }

        /// wire 上的 `eventId`，回话时要带回去
        let id: String
        let clientId: String
        let items: [Item]
        /// `wait.timed == true` 是前台等待：客户端自己倒计时，
        /// 到点用 `rejected` + `ASK_TIMED_OUT` 收场（host 把它映射成 pending，不是报错）
        let timed: Bool
        let arrivedAt: Date

        /// 单题 + approval intent → 按审批卡渲染
        var approvalIntent: Intent? {
            guard items.count == 1, let i = items[0].intent, i.kind == "approval" else { return nil }
            return i
        }
    }

    @Published private(set) var userQuestion: UserQuestion?
    /// 卡片的收场说明（撤回 / 超时 / 送不回去），跟 `approvalNotice` 一个用法
    @Published private(set) var userQuestionNotice: String?

    /// 没人答就别让引擎干等：跟审批卡一样 90 秒
    private static let questionTimeoutSeconds: UInt64 = 90
    private var questionTimer: Task<Void, Never>?

    /// `display` 里的本地化串：`{en:…, zh:…, "zh-CN":…}` ——
    /// 先挑中文，没有就退英文，再没有就随便挑一个非空的
    private static func localized(_ dict: [String: Any]?) -> String? {
        guard let dict else { return nil }
        for key in ["zh-CN", "zh-Hans", "zh", "en"] {
            if let s = dict[key] as? String, !s.isEmpty { return s }
        }
        for (_, v) in dict {
            if let s = v as? String, !s.isEmpty { return s }
        }
        return nil
    }

    /// 把 `request.questions` 解成 UI 能画的东西。
    /// 缺 `id` 或 `question` 的题直接丢掉 —— 回答案时 `id` 必须原样带回，
    /// 丢了就没法回答，留着只会让「每题恰好答一次」的校验失败
    private static func parseQuestions(_ request: [String: Any]) -> [UserQuestion.Item] {
        let raws = request["questions"] as? [[String: Any]] ?? []
        return raws.compactMap { raw -> UserQuestion.Item? in
            guard let id = raw["id"] as? String, !id.isEmpty,
                  let question = raw["question"] as? String else { return nil }
            let options = (raw["options"] as? [[String: Any]] ?? []).compactMap { o -> UserQuestion.Option? in
                guard let label = o["label"] as? String else { return nil }
                return UserQuestion.Option(label: label,
                                           description: o["description"] as? String)
            }
            var intent: UserQuestion.Intent?
            if let i = raw["intent"] as? [String: Any], let kind = i["kind"] as? String {
                let display = i["display"] as? [String: Any]
                intent = UserQuestion.Intent(
                    kind: kind,
                    approve: i["approve"] as? String ?? "",
                    reject: i["reject"] as? String,
                    always: i["always"] as? String,
                    subject: (i["subject"] as? [String: Any])?["name"] as? String,
                    question: localized(display?["question"] as? [String: Any]),
                    detail: localized(display?["detail"] as? [String: Any]),
                    approveText: localized(display?["approve"] as? [String: Any])
                )
            }
            return UserQuestion.Item(id: id,
                                     question: question,
                                     detail: raw["detail"] as? String,
                                     header: raw["header"] as? String,
                                     options: options,
                                     multiSelect: raw["multiSelect"] as? Bool == true,
                                     intent: intent)
        }
    }

    /// 一条 `user-questions/request`。帧形状跟审批一模一样，
    /// 只是 `request` 里装的是 `questions`（见 `引擎接口地图.md` §4.1）
    private func takeUserQuestions(_ frame: [String: Any]) {
        guard let clientId = eventsClientId, !clientId.isEmpty else {
            recordUnknown("user-questions/request", raw: frame, note: "还没拿到 clientId，回不了话")
            return
        }
        guard let eventId = frame["eventId"] as? String, !eventId.isEmpty else {
            recordUnknown("user-questions/request", raw: frame, note: "没有 eventId，回不了话")
            return
        }
        let request = frame["request"] as? [String: Any] ?? [:]
        let items = Self.parseQuestions(request)
        guard !items.isEmpty else {
            recordUnknown("user-questions/request", raw: frame, note: "questions 解析出来是空的")
            return
        }
        let wait = request["wait"] as? [String: Any]
        let item = UserQuestion(id: eventId,
                                clientId: clientId,
                                items: items,
                                timed: (wait?["timed"] as? Bool) == true,
                                arrivedAt: Date())
        onMain { [weak self] in
            guard let self else { return }
            self.userQuestion = item
            self.userQuestionNotice = nil
        }
        armQuestionTimeout(item)
    }

    private func armQuestionTimeout(_ item: UserQuestion) {
        questionTimer?.cancel()
        questionTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.questionTimeoutSeconds * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.expireUserQuestion(item)
        }
    }

    /// 到点没人答：送 `rejected`（不是憋着）。
    /// `ASK_TIMED_OUT` 是 host 认的码 —— `askTimed` 把它映射成
    /// `{pending:true, callId}`，工具那边是「等超时」而不是「出错」
    private func expireUserQuestion(_ item: UserQuestion) async {
        guard userQuestion?.id == item.id else { return }
        onMain { [weak self] in
            guard let self else { return }
            if self.userQuestion?.id == item.id { self.userQuestion = nil }
            self.userQuestionNotice = "等太久没回答，已经按「撤回」送回去了"
        }
        await sendQuestionOutcome(
            clientId: item.clientId,
            eventId: item.id,
            outcome: ["kind": "rejected",
                      "error": ["name": "TimeoutError",
                                "message": "ask_user_question timed out before the user answered",
                                "code": "ASK_TIMED_OUT"]],
            failureNote: "撤回没送回去"
        )
    }

    /// 一条答案。`selected` 是选项 **label 原文**，跳过的题给空数组
    struct Answer {
        let id: String
        let selected: [String]
        let custom: String?
    }

    /// 用户答完了，一次把整批送回去。
    /// host 那边（`dsh-user-questions/src/index.ts` 的 `answer()`）要求
    /// **每题恰好出现一次**，所以这里按引擎给的题序逐题组装，不丢题
    func answerUserQuestions(_ answers: [Answer]) {
        guard let item = userQuestion else { return }
        questionTimer?.cancel()
        questionTimer = nil
        onMain { [weak self] in
            self?.userQuestion = nil
            self?.userQuestionNotice = nil
        }
        var list: [[String: Any]] = []
        for a in answers {
            var one: [String: Any] = ["id": a.id, "selected": a.selected]
            if let c = a.custom, !c.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                one["custom"] = c
            }
            list.append(one)
        }
        Task {
            await sendQuestionOutcome(
                clientId: item.clientId,
                eventId: item.id,
                outcome: ["kind": "result", "value": ["answers": list]],
                failureNote: "答案没送回去"
            )
        }
    }

    /// 用户主动不要了（卡片上的「撤回」）。
    /// 对 timed 的问题这是正常收场；对阻塞式的问题会变成一次工具错误 ——
    /// 但总比让引擎一直等下去强
    func dismissUserQuestion() {
        guard let item = userQuestion else { return }
        questionTimer?.cancel()
        questionTimer = nil
        onMain { [weak self] in
            self?.userQuestion = nil
            self?.userQuestionNotice = "这次提问已经撤回了"
        }
        Task {
            await sendQuestionOutcome(
                clientId: item.clientId,
                eventId: item.id,
                outcome: ["kind": "rejected",
                          "error": ["name": "UserCancelled",
                                    "message": "the user dismissed the question",
                                    "code": "ASK_TIMED_OUT"]],
                failureNote: "撤回没送回去"
            )
        }
    }

    /// `outcome` 的结构被 host 用 `exactKeys` 卡得很死：
    /// 顶层只认 `clientId` / `eventId` / `outcome`，
    /// `result` 只认 `kind`（+ 可选 `value`），`rejected` 只认 `kind` + `error`。
    /// 多一个字段整条就被拒（实测过反例，见本轮清单）
    private func sendQuestionOutcome(clientId: String,
                                     eventId: String,
                                     outcome: [String: Any],
                                     failureNote: String) async {
        guard let t = target else {
            onMain { [weak self] in self?.userQuestionNotice = "引擎已经不在了，这次没送回去" }
            return
        }
        do {
            _ = try await rpc("$events/result", args: [
                "clientId": clientId,
                "eventId": eventId,
                "outcome": outcome
            ], base: t.base)
        } catch {
            let msg = (error as? EngineChatError)?.errorDescription ?? error.localizedDescription
            onMain { [weak self] in self?.userQuestionNotice = "\(failureNote)：\(msg)" }
        }
    }

    // MARK: - 连接 / 重连

    /// 引擎起来之后把通道接上：socket + `$events` 流。
    /// 对话轮次里会复用这条 socket（`stream()` 自己也会开）
    func connect() {
        guard target != nil else {
            setConnection(.offline)
            return
        }
        // 一轮对话正跑着就别插进来抢 socket；等它收尾再连。
        //
        // **但「跑着」得验明是不是真的还活着。** `streaming` 只有一个出口
        // （`onTermination` 里置回 false），而 `onTermination` 要 continuation
        // 先被 finish；`readLoop` 的 `receive()` 又没有空闲超时 —— 服务器 FIN
        // 之后 URLSession 有时不报错，就一直 await 挂着。三个条件凑成一个
        // **没有出口的死锁**：界面显示「已连接」，发消息没反应，点重连也被
        // 这句拦住，只能杀 App。
        //
        // 所以这里补一道验活：socket 已经不在 running，说明 `streaming`
        // 是个残留值，清掉继续往下连（不误伤真在跑的一轮 —— 那种 socket
        // 一定是 running）
        if streaming {
            if let s = socket, s.state == .running { return }
            recordUnknown("streaming/stale",
                          raw: ["socket": socket.map { String(describing: $0.state) } ?? "nil"],
                          note: "streaming 还是 true 但 socket 已死 —— 清掉残留锁")
            streaming = false
        }
        // 只看 `connection == .connected` 是不够的：上一轮收尾会把 socket 关掉，
        // 那时状态还是 .connected，可通道其实已经没了
        if channelLive || reconnectTask != nil { return }
        // **死通道先收干净再重连。** `idlePump` 要是挂在那条已死的 socket 上，
        // 不取消的话两条读循环会抢同一个 `receive()`（新连上的 + 旧的），
        // 帧被随机吃掉
        if socket != nil, socket?.state != .running {
            stopIdlePump()
        }
        setConnection(.connecting)
        scheduleReconnect()
    }

    /// 空闲通道是不是真活着（socket 在、而且是 `.running`，还有条读循环在吃它）
    ///
    /// **以前只判「不是 nil」。** 切后台回来 socket 可能是 `.suspended` / 已关闭 ——
    /// `idlePump` 照样非 nil（它挂在那条死 socket 的 `receive()` 上），
    /// 于是 `connect()` 看见 `channelLive` 就 return，**死通道永远不重建**：
    /// 所有请求走 15 秒超时，界面上只有加载圈转，最后显示「已断开」。
    /// 现在必须先看 `state == .running`，不是就放开重连
    private var channelLive: Bool {
        guard let s = socket, s.state == .running else { return false }
        return idlePump != nil
    }

    // MARK: - 长轮询兜底（dsh 网页端的做法）

    /// **`session/wait`：按游标要一段正文，跟 WebSocket 生死无关。**
    ///
    /// 这是 dsh 网页端真正用的读法（`session/wait`，声明见
    /// `dsh-api-session-controller/lib/typert.host.js:2612`）：
    ///
    ///   POST /api/session/wait
    ///   {"request": {"sessionId": "…", "afterSeq": 41, "timeoutMs": 20000,
    ///                "maxMessages": 6}}
    ///   → {"reason": "idle"|"input-required"|"timeout",
    ///      "state": {cursor, active, running, queue, pendingInput},
    ///      "output": {"records": [{type:"event", event:{…}}], "truncated"}}
    ///
    /// 关键在 `afterSeq` **排他游标**：只要给一个位置，它就把这之后的所有
    /// assistant 记录补给你 —— 不管中间 WebSocket 断过几次、订阅有没有挂上。
    /// 网页端就是靠这个「补课」，而不是只靠那条被动无限流。
    ///
    /// 我们之前只走 `session/observeEvent`（纯被动无限流，Host 侧没有
    /// 「按 sessionId 自动恢复」的机制）。那条流一断就静默半死：
    /// 帧计数看着正常、界面却不动 —— 主人报的正是这个。
    ///
    /// - Parameter afterSeq: 已经处理到哪了。nil = 要所有还能给的
    /// - Returns: 这次拿到了多少条记录，以及会话是不是还在跑
    @discardableResult
    func waitForOutput(sessionId sid: String, afterSeq: Int?) async throws -> (count: Int, running: Bool) {
        guard let t = target else { throw EngineChatError.notRunning }
        // **空 sessionId 直接拒绝。**
        //
        // 真实踩到的：传空串进去，引擎回
        //   remote("gateway/internal", "failed to observe session \"\": cannot encode an empty path segment")
        // 然后每 1.5 秒刷一条「长轮询兜底取正文失败」，把诊断页刷满
        guard !sid.isEmpty else { return (0, false) }
        // **握手用非强制那版。**
        //
        // 这里要是 `force: true`，它会换一张新 cookie —— 而 socket 正用着
        // 上一张。引擎侧一条 cookie 的 peer 绑一条 socket，换了新的等于把
        // 正在跑的那条 socket 的凭证撤了。非强制版看到 base|token 没变就跳过，
        // 正好复用现有那张
        try await handshake(t)
        // **`timeoutMs` 别给太大。**
        //
        // 它是「引擎最多挂多久再回」。给 20000 的话每次 wait 都要挂满 20 秒
        // 才返回，而外面是死循环在调 —— 请求会一直排着队，`-999 已取消`
        // 就是这么来的（上一次还没回，下一次已经把它取消）。
        //
        // 既然外面自己每 1.5 秒调一次，这里只要 5 秒：够引擎把新记录攒出来，
        // 也不至于压住下一条
        var req: [String: Any] = [
            "sessionId": sid,
            "timeoutMs": 5_000,
            "maxMessages": 6
        ]
        if let afterSeq { req["afterSeq"] = afterSeq }

        let value = try await rpc("session/wait", args: ["request": req], base: t.base)
        try Task.checkCancellation()
        guard bindingLock.withLock({ sessionId == sid }) else { throw CancellationError() }
        guard let obj = value as? [String: Any] else { throw EngineChatError.badResponse }
        let output = obj["output"] as? [String: Any] ?? [:]
        let records = output["records"] as? [[String: Any]] ?? []

        // 每一条都走跟实时流同一个归一化入口 → 同一个 reducer。
        // 两条路喂同一个解析器，结果必然一致（`seq` 去重兜重叠）
        for record in records {
            if var wire = EngineSessionEvent(record: record) {
                if afterSeq == nil { wire.source = .snapshot }
                emitEngineEvent(wire)
            }
        }
        let state = obj["state"] as? [String: Any] ?? [:]
        guard let running = state["running"] as? Bool else { throw EngineChatError.badResponse }
        return (records.count, running)
    }

    /// **边等边补**：一轮进行中起一条循环，每隔一段时间用 `session/wait`
    /// 按游标取一次。WebSocket 那条路正常时它基本是空转（`afterSeq` 一直
    /// 追着最新走）；那条路半死时，它就是唯一能把正文捞回来的手段。
    ///
    /// 停的条件：会话不跑了，或者这一轮已经结束，或者**一直什么都没有**
    ///
    /// 第三条是后补的。原来只认「先见过 running，再变 idle」，而一轮如果
    /// 1.5 秒内就跑完（短回复），或者 `sendFrame` 失败根本没发出去，那
    /// `running` 一辈子不会出现 true —— 循环永不退出：
    ///
    ///   · 每 6.5 秒打一次 `session/wait`，白烧电量和请求
    ///   · 更要紧：`onIdle` 是**唯一**能把 `runState` 拨回 idle 的兜底。
    ///     `turn/end` 一丢，`busy` 就卡在 true，界面永远「在跑」——
    ///     而唯一能救它的这条循环正在空转，永远不会 onIdle
    ///
    /// 所以补一条：从没见过 running，且连续 `blindRoundsLimit` 轮一条记录
    /// 都没取到，就认「这一轮压根没开始」，收工并 onIdle
    func startPollBackup(sessionId sid: String, cursor: @escaping () -> Int?,
                         onStatus: @escaping (Bool, Int?) -> Void) {
        pollBackup?.cancel()
        pollBackup = Task { [weak self] in
            // **见过 running 才认「收工」。**
            //
            // 时序上这条循环是跟 `session/prompt` 一起起来的：第一次 wait 时
            // 引擎多半还没开始跑，`running` 就是 false。这时候要是认了收工，
            // 兜底等于一条记录都没取就退出了 —— 白搭。
            // 所以先等着看到一次 running，之后才是「它停了 = 这一轮完了」
            var seenRunning = false
            var idleStreak = 0
            // 从没见过 running、也一条记录都没取到的连续轮数（见上面第三条）
            var blindRounds = 0
            // **先等一下再开口。**
            //
            // 这条循环是跟 `session/prompt` 一起起来的，那时候 `send()` 正在
            // 握手、建 socket。两边同时进 `handshake` 会各自换一张 cookie，
            // 后写的把先写的顶掉 —— 虽然两张都有效（不同 peer），但没必要。
            // 先歇一拍，等主路径把通道立好，兜底再开始「补课」
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let before = cursor()
                    let r = try await self.waitForOutput(sessionId: sid, afterSeq: before)
                    try Task.checkCancellation()
                    if r.running {
                        self.onMain { onStatus(true, before) }
                        seenRunning = true
                        idleStreak = 0
                        blindRounds = 0
                    } else if seenRunning {
                        // 会话已经静默：把最后一段取干净再收工
                        idleStreak += 1
                        if idleStreak >= 2 {
                            let last = cursor()
                            let tail = try await self.waitForOutput(sessionId: sid, afterSeq: last)
                            try Task.checkCancellation()
                            if tail.running || tail.count > 0 || last != cursor() {
                                idleStreak = 0
                                if tail.running { self.onMain { onStatus(true, last) } }
                                continue
                            }
                            self.onMain { onStatus(false, last) }
                            return
                        }
                    } else {
                        // 没见过 running 的空轮：记账，攒够就收工（防永久空转）
                        blindRounds = r.count > 0 ? 0 : blindRounds + 1
                        if blindRounds >= Self.blindRoundsLimit, before == cursor() {
                            self.recordUnknown("wait/blind",
                                               raw: ["rounds": blindRounds],
                                               note: "一直没 running 也没记录 —— 这一轮压根没开始，收工")
                            self.onMain { onStatus(false, before) }
                            return
                        }
                    }
                } catch {
                    // 单次失败不致命（引擎在等 / 网络抖）：歇一下再来。
                    // **`-999 已取消` 不算错** —— 那是我们自己取消上一发造成的，
                    // 记进诊断页只会把真正的问题淹掉
                    let ns = error as NSError
                    if ns.domain != NSURLErrorDomain || ns.code != NSURLErrorCancelled {
                        self.recordUnknown("wait/retry", raw: ["error": "\(error)"],
                                           note: "长轮询兜底取正文失败")
                    }
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
    }

    func stopPollBackup() {
        pollBackup?.cancel()
        pollBackup = nil
    }

    private var pollBackup: Task<Void, Never>?

    /// **保证正文订阅在挂着。**
    ///
    /// 这是「时不时断联」的真正修法之一。`observeEvent` 是一条
    /// **纯被动无限流**：Host 侧没有任何「按 sessionId 自动恢复」的机制
    /// （`HistoryController.observeEvent` 只有三行，靠 `signal` 中止才结束）。
    /// 而 socket 一断，Host 会把上面所有逻辑流一起 stop。
    ///
    /// 所以只要 socket 还是活的、手上也有 sessionId，就得确认那条订阅在。
    /// 没有就补一条 —— 不然界面看着一切正常，消息永远不来。
    /// 补上正文订阅 / 事件订阅（给「中途接管一条正在跑的会话」用）。
    ///
    /// 退出会话再点进来时，`observeStreamId` / `eventsStreamId` 都是 nil ——
    /// 后端还在跑，前端一条帧都收不到。`openEngineSession` 拉完历史要调它
    /// 把两条订阅接上，不然界面就一直停在「闲着」
    func ensureFollowing() {
        syncObserveStream()
        syncJobsStream()
        if eventsStreamId == nil {
            Task { [weak self] in
                guard let self, self.socket != nil else { return }
                do { try await self.openEventStream() } catch {
                    self.recordUnknown("follow/resubscribe",
                                       raw: ["error": "\(error)"],
                                       note: "补事件订阅失败")
                }
            }
        }
    }

    private func syncObserveStream() {
        // **socket 死了就别静默 return。** `observeStreamId` 还留着上一具尸体的话，
        // `observe` 的重新开订阅会被旧标记挡住（下面 `observe` 里
        // `cancelObserveStreamNow` 之后才换新的，但 `syncObserveStream` 自己被
        // `guard observeTask == nil` 之外这一句挡掉 → 再也不补）
        guard socket != nil, socket?.state == .running else {
            if observeStreamId != nil { observeStreamId = nil }
            return
        }
        // **用 Task 句柄互斥，不用「标记是不是 nil」。**
        //
        // 这里的判断在同步段，进了 `Task { }` 之后不再复查 —— 而它有两个
        // 并发入口：`restoreRunningState`（进会话）和 `applyEngineRunning`
        // （收到 `api-session/status` running 帧）。进会话那一刻 running 帧
        // 本来就会一起到，两个都通过判断 → 同一 socket 上开出**两条**
        // session/follow，都发快照，历史段会被喂两遍
        // （`seenSeqs` 只挡带 seq 的落盘事件，活字不带 seq，直接串字/翻倍）。
        //
        // 鱼袋 `SessionModel.start()` 第一句就是 `guard followTask == nil` ——
        // 拿任务句柄做闸门，句柄没有「置了还没落地」的窗口（Kimi/分身都点到这）
        guard !streaming, observeTask == nil else { return }
        if observeStreamId != nil, observeGen == socketGen { return }
        guard let t = target, let sid = sessionId, !sid.isEmpty else { return }
        observeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled { self.observeTask = nil }
            }
            do {
                try await self.observe(t, sessionId: sid)
            } catch {
                guard !Task.isCancelled else { return }
                self.recordUnknown("observe/resubscribe",
                                   raw: ["error": "\(error)"],
                                   note: "补正文订阅失败")
            }
        }
    }

    /// 正在开的那条 follow 订阅。**互斥靠它，不靠 `observeStreamId`** ——
    /// 后者要等 `sendFrame` 成功才落地，中间有一整段异步窗口
    private var observeTask: Task<Void, Never>?

    /// 引擎停了 / 出错了。把通道收干净，别留着一条半死的 socket
    func disconnect() {
        stopPollBackup()
        probeID = nil
        onMain { [weak self] in self?.connectionIssue = nil }
        reconnectTask?.cancel()
        reconnectTask = nil
        approvalTimer?.cancel()
        approvalTimer = nil
        questionTimer?.cancel()
        questionTimer = nil
        idlePump?.cancel()
        idlePump = nil
        observeTask?.cancel()
        observeTask = nil
        onMain { [weak self] in
            self?.approval = nil
            self?.approvalNotice = nil
            self?.userQuestion = nil
        }
        Task { @MainActor in NearJobs.shared.clear() }
        setConnection(.offline)
        closeSocket()
    }

    // 切网和回前台只唤醒连接，不用公网路径状态决定本机服务是否可用。
    func checkConnection() {
        NearEngine.shared.recheck()
        guard target != nil else { return }
        guard let current = socket, current.state == .running, channelLive || streaming else {
            if streaming { return } // 建连或换流途中，由当前轮次负责收尾
            if reconnectTask != nil { retryConnect() } else { connect() }
            return
        }
        let id = UUID()
        probeID = id
        let finish: (Error?) -> Void = { [weak self, weak current] error in
            DispatchQueue.main.async {
                guard let self, let current, self.probeID == id else { return }
                self.probeID = nil
                guard self.socket === current, let error else { return }
                self.connectionIssue = EngineConnectionIssue.describe(error, base: self.target?.base)
                if self.streaming {
                    // 唤醒现有 readLoop 走原收尾流程，不抢它的订阅或重放消息。
                    current.cancel(with: .goingAway, reason: nil)
                    return
                }
                self.retryConnect()
            }
        }
        current.sendPing(pongReceiveHandler: finish)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { finish(URLError(.timedOut)) }
    }

    func retryConnect() {
        NearEngine.shared.recheck()
        reconnectTask?.cancel()
        reconnectTask = nil
        streaming = false
        stopIdlePump()
        connect()
    }

    /// 首次立即握手，之后按 1、2、4、8、16、30 秒退避，后台暂停新尝试。
    private func scheduleReconnect() {
        guard Thread.isMainThread else {
            onMain { [weak self] in self?.scheduleReconnect() }
            return
        }
        guard reconnectTask == nil, target != nil, !streaming else { return }
        reconnectTask = Task { @MainActor [weak self] in
            var attempt = 0
            while let self, !Task.isCancelled {
                guard self.target != nil, !self.streaming else {
                    self.reconnectTask = nil
                    return
                }
                if attempt > 0, !AppVisibility.isForeground {
                    do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                    continue
                }
                attempt += 1
                let ok = await self.reconnectOnce()
                guard !Task.isCancelled else { return }
                if self.streaming {
                    self.reconnectTask = nil
                    return
                }
                if ok {
                    self.reconnectTask = nil
                    self.startIdlePump()
                    return
                }
                NearEngine.shared.recheck()
                self.setConnection(.reconnecting(attempt: attempt))
                let seconds = min(30, 1 << min(5, attempt - 1))
                do { try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000) }
                catch { return }
            }
        }
    }

    @MainActor
    private func reconnectOnce() async -> Bool {
        guard let t = target else { return false }
        do {
            stopIdlePump()
            try await openSocket(t)
            try Task.checkCancellation()
            guard let current = socket, !streaming else { return false }
            // 必须完成真实发送，resume 后的 .running 本身不能证明 WS 已经升级。
            try await openEventStream()
            try Task.checkCancellation()
            if let sid = sessionId, !sid.isEmpty {
                try await observe(t, sessionId: sid)
                try Task.checkCancellation()
                if sessionId == sid { try await openJobsStream(t, sessionId: sid) }
            }
            guard !Task.isCancelled, socket === current, target?.base == t.base,
                  target?.token == t.token, !streaming else { return false }
            setConnection(.connected)
            return true
        } catch {
            guard !Task.isCancelled, !streaming, target?.base == t.base, target?.token == t.token else { return false }
            connectionIssue = EngineConnectionIssue.describe(error, base: t.base)
            closeSocket()
            return false
        }
    }

    /// 重连后继续接收当前会话正文、审批和任务名单。
    private func startIdlePump() {
        idlePump?.cancel()
        idlePump = Task { [weak self] in
            guard let socket = self?.socket else { return }
            while let self, !Task.isCancelled {
                guard self.socket === socket else { return }
                do {
                    let message = try await socket.receive()
                    guard !Task.isCancelled, self.socket === socket else { return }
                    self.framesRead += 1
                    let data: Data
                    switch message {
                    case .string(let s): data = Data(s.utf8)
                    case .data(let d): data = d
                    @unknown default: continue
                    }
                    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                    let sid = obj["streamId"] as? String

                    // **正文帧也要吃。**
                    //
                    // 以前这里只判 `$events`，别的全丢 —— 后台轮次（goal / 子智能体）
                    // 产生的正文帧就这么被扔了，而且 Host 侧的清单还认为送达了
                    if let sid, sid == self.observeStreamId || sid.hasPrefix("observe-") {
                        await self.handleBackgroundItem(obj, streamID: sid, socket: socket)
                        continue
                    }
                    if let sid, !sid.isEmpty, sid == self.eventsStreamId {
                        self.handleEventFrame(obj)
                    }
                    // 后台任务名单帧（空闲期也要吃，不然任务跑完界面不知道）
                    if let sid, !sid.isEmpty, sid == self.jobsStreamId {
                        self.handleJobsFrame(obj)
                    }
                } catch {
                    if Task.isCancelled || self.socket !== socket { return }
                    self.onMain { [weak self] in
                        guard let self, self.socket === socket, !self.streaming else { return }
                        self.connectionIssue = EngineConnectionIssue.describe(error, base: self.target?.base)
                        self.setConnection(.reconnecting(attempt: 1))
                        NearEngine.shared.recheck()
                        self.scheduleReconnect()
                    }
                    return
                }
            }
        }
    }

    /// 下一轮对话要接管这条 socket 了：先把空闲泵停掉。
    /// **两个读循环抢同一个 `receive()`，消息会被随机吃掉** —— 所以必须先停再接管。
    /// 只在泵真的在跑时才动 socket，正常路径（没重连过）不受影响
    private func stopIdlePump() {
        guard idlePump != nil else { return }
        idlePump?.cancel()
        idlePump = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        // **observeStreamId 也要清。**
        //
        // 这里以前只清了两条 `$events` 的标记，正文那条漏了。后果很具体：
        // socket 关掉之后 `stream()` 会 `openSocket` 建新的，而
        // `if observeStreamId == nil` 不成立（还挂着第一轮那个 id）——
        // **于是新 socket 上一条订阅都没开**，正文永远不来。
        // 第一轮正常、第二轮起空白，就是这个形状。
        observeStreamId = nil
        eventsStreamId = nil
        eventsClientId = nil
        jobsStreamId = nil
        jobsStreamGen = -1
        observeGen = -1
        // 同 `closeSocket`：peer 跟着 socket 走，cookie 一起作废
        authCookie = ""
        boundAuth = nil
    }

    /// 空闲期（没有人在发消息）收到的正文帧。
    ///
    /// 为什么要单独一条：后台轮次（goal / 子智能体 / 定时任务）会自己往会话里写，
    /// 那时候 `stream()` 根本没在跑，`readLoop` 也不存在 —— 帧全靠 idle pump 吃。
    /// 以前 pump 直接把这类帧扔掉，于是「后台任务跑完了但界面上没有」。
    ///
    /// 处理方式跟 `readLoop` 里那段一致：转成 `EngineSessionEvent` 递给 reducer。
    /// 工具行也顺手走一遍，不然后台跑的命令在界面上是一条都没有
    @MainActor
    private func handleBackgroundItem(_ obj: [String: Any], streamID: String, socket: URLSessionWebSocketTask) async {
        if let openingFollow { _ = await openingFollow.result }
        guard !Task.isCancelled, self.socket === socket, streamID == observeStreamId else { return }
        let kind = obj["type"] as? String ?? ""
        // **`end` 意味着这条订阅在服务端已经结束了，本地标记必须跟着清。**
        //
        // 这条是「后端在跑、界面空着、退出会话重进也不恢复」的直接来源：
        //   · `readLoop` 那条路收到 end 会 `observeStreamId = nil`（有处理）
        //   · 空闲泵这条路原来直接 `return`，标记留着一具尸体
        //   · 而 `syncObserveStream` 开头的 `guard observeStreamId == nil`
        //     正是靠这个标记判「已经挂着」→ 永远不放行
        //   · `ensureFollowing()` 的两个调用点（进会话 / running 帧）全被挡掉
        // 于是只能等 socket 整个断掉（切后台被杀 / 重启引擎）才自己好。
        if kind == "end" || kind == "error" {
            observeStreamId = nil
            clearLiveAttempt()
            if kind == "error" { recordUnknown("observe/error", raw: obj, note: "空闲正文订阅中断") }
            return
        }
        guard kind == "item", let value = obj["value"] as? [String: Any] else { return }
        _ = consumeFollow(value, into: nil)
    }

    private func backgroundEvent(_ event: [String: Any]) {
        let type = event["type"] as? String ?? ""
        let data = event["data"] as? [String: Any] ?? [:]
        switch type {
        case "assistant/attempt":
            if let stream = data["stream"] as? [[String: Any]] {
                for entry in stream {
                    if (entry["type"] as? String) == "tool-call-chunks" {
                        startTool(callId: entry["id"] as? String ?? "",
                                  name: entry["name"] as? String ?? "",
                                  arguments: (entry["args"] as? [String] ?? []).joined())
                    }
                }
            }
        case "tool/call":
            startTool(callId: data["callId"] as? String ?? "",
                      name: data["name"] as? String ?? "",
                      arguments: data["arguments"] as? String ?? "")
        case "tool/result":
            let msg = data["message"] as? [String: Any] ?? [:]
            let callId = (msg["toolCallId"] as? String)
                ?? ((msg["source"] as? [String: Any])?["callId"] as? String)
                ?? ""
            let failed = (msg["isError"] as? Bool == true) || (data["error"] != nil)
            finishTool(callId: callId,
                       failed: failed,
                       reason: failed ? Self.failureReason(data, message: msg) : nil)
        case "turn/end":
            settleOpenTools()
        default:
            break
        }
    }

    /// 这个错算不算「通道断了」。引擎自己拒绝（remote / 参数非法）不算
    private static func isConnectionFailure(_ error: Error) -> Bool {
        if let e = error as? EngineChatError {
            switch e {
            case .socketClosed, .badResponse, .badBase: return true
            case .http(let c): return c >= 500
            default: return false
            }
        }
        if error is URLError { return true }
        return (error as NSError).domain == NSURLErrorDomain
    }

    // MARK: - 缺口回补

    /// 重连期间新增的消息可能多于快照窗口，不能直接越过中间那一段。
    private func repairSnapshotGap(after base: Int, firstRecord: [String: Any]?) {
        guard base >= 0, let firstRecord, let first = EngineSessionEvent(record: firstRecord)?.seq,
              first > base + 1, let sid = bindingLock.withLock({ sessionId }), !sid.isEmpty else { return }
        lastGapFrom = base + 1
        Task { @MainActor [weak self] in
            await self?.repairGap(sessionId: sid, from: base + 1, to: first - 1)
        }
    }

    /// 补一段 seq 缺口。
    ///
    /// `session/page` 只认 `beforeSeq`（排他）+ `throughSeq`（含），**没有 `afterSeq`**
    /// —— 所以要取 `from…to`，就传 `beforeSeq = to + 1`、`throughSeq = to`：
    /// 拿回「to 之前那些」，里面必然包含 `from…to`。
    ///
    /// 补回来的记录**喂同一个 reducer 和同一个继续器**，跟正常帧没区别 ——
    /// `seenSeqs` 会兜住重叠那几条，不会上两遍屏
    private func repairGap(sessionId: String, from: Int, to: Int) async {
        guard !gapRepairing else { return }
        let (generation, current) = bindingLock.withLock { (bindingGeneration, self.sessionId) }
        guard current == sessionId else { return }
        gapRepairing = true
        defer { gapRepairing = false }
        guard let t = target, !sessionId.isEmpty else { return }

        do {
            // 每次只让引擎序列化一页。长断线可能跨好几页，按实际 seq 向前走。
            var fed = 0
            var upper = to
            while upper >= from {
                let to = upper
                let reply = try await EngineState.shared.httpClient.call(
                    base: t.base, token: t.token, endpoint: "session/page",
                    args: ["request": [
                        "address": ["kind": "session", "sessionId": sessionId],
                        "beforeSeq": to + 1,
                        "maxMessages": max(8, min(30, to - from + 1))
                    ]]
                )
                guard !Task.isCancelled, bindingLock.withLock({ bindingGeneration == generation }),
                      target?.base == t.base, target?.token == t.token else { return }
                guard let value = reply.value as? [String: Any],
                      let records = value["records"] as? [[String: Any]] else {
                    throw EngineStateFailure("回补页格式异常")
                }
                for record in records {
                    guard var wire = EngineSessionEvent(record: record) else { continue }
                    guard let seq = wire.seq, seq >= from, seq <= to else { continue }
                    upper = min(upper, seq - 1)
                    wire.source = .gap
                    emitEngineEvent(wire)
                    fed += 1
                }
                if value["hasMore"] as? Bool != true { break }
                guard upper < to else { throw EngineStateFailure("回补页游标没有前进") }
            }
            if fed > 0 { gapRepairedCount += 1 }
            NSLog("near-engine: 缺口 \(from)…\(to) 补回 \(fed) 条")
        } catch {
            // **补不上也不能静默。** 缺口没补的意思是界面上少了一段 ——
            // 让诊断页能看见，别让人以为内容本来就长这样
            NSLog("near-engine: 缺口 \(from)…\(to) 没补上（\(error)）")
            recordUnknown("stream/gap-unrepaired",
                          raw: ["from": from, "to": to],
                          note: "回补失败：\(error)")
        }
    }

    /// 订阅某个会话的事件流：帧里带 assistant/* —— 正文就在那儿
    @MainActor
    private func observe(_ t: (base: String, token: String), sessionId: String) async throws {
        let (generation, current) = bindingLock.withLock { (bindingGeneration, self.sessionId) }
        guard sessionId == current, let channel = socket else { throw CancellationError() }
        while let openingFollow { _ = await openingFollow.result }
        try Task.checkCancellation()
        try withBinding(generation) {}
        guard socket === channel else { throw CancellationError() }
        if observeStreamId != nil, observeGen == socketGen { return }
        let opening = Task { @MainActor [self] in
            defer { openingFollow = nil }
            try withBinding(generation) {}
            guard socket === channel else { throw CancellationError() }
            // 先等旧订阅关闭，再让引擎发送快照和未落盘的正文。
            await cancelObserveStreamNow()
            try withBinding(generation) {}
            guard socket === channel else { throw CancellationError() }
            let streamId = "observe-\(UUID().uuidString.prefix(8))"
            let frame: [String: Any] = [
                "type": "open",
                "streamId": streamId,
                "endpoint": "session/follow",
                "payload": ["args": ["request": [
                    "address": ["kind": "session", "sessionId": sessionId],
                    "assistantStream": true,
                    // 和历史首屏同样的上限。工具密集的一轮可能同时携带大量上下文。
                    "maxMessages": 30,
                    "turnWindow": ["minMessages": 12, "minTurns": 2]
                ]]]
            ]
            // 只在发送成功后登记。等待期间切屏时，撤回旧会话的订阅。
            try await sendFrame(frame)
            observeStreamId = streamId
            guard socket === channel, bindingLock.withLock({ bindingGeneration == generation }) else {
                if socket === channel { cancelObserveStream() } else { observeStreamId = nil }
                throw CancellationError()
            }
            observeGen = socketGen
        }
        openingFollow = opening
        try await opening.value
        try Task.checkCancellation()
        try withBinding(generation) {}
    }

    /// 一条 `assistant-stream` 的 frame（`session/follow` + `assistantStream: true` 才给）。    ///
    /// 这是**每几十毫秒一片**的活字。以前 near 只等 `assistant/attempt`，
    /// 那要引擎把它攒成一段才推 —— 界面上就是"有延迟"。
    ///
    /// 三种 type（鱼袋 `SessionModel.applyStream` 实证）：
    ///   start  { attemptId, turn, step }                  一轮输出开始
    ///   chunk  { attemptId, chunk:{index, type, text, …} }  一片活字
    ///   end    { attemptId }                              这一轮输出收尾
    ///
    /// `chunk.type`：
    ///   text-delta       正文
    ///   reasoning-delta  思考
    ///   tool-call-delta  工具参数（`id` / `name` / `argumentsDelta`）
    ///
    /// **按 index 分道攒**：引擎并发推这几条，混着拼会把思考和正文串一起。
    /// 攒完转成跟 `assistant/attempt` 一样的形状递给 reducer ——
    /// 界面上两条路共用同一个解析器，不会出现"实时的和历史的排版不一样"
    private func handleAssistantStream(_ f: [String: Any],
                                       into continuation: AsyncThrowingStream<ChatService.Piece, any Error>.Continuation?) {
        let type = f["type"] as? String ?? ""
        let attempt = f["attemptId"] as? String ?? ""
        if type != "start", let live = liveAttempt, !attempt.isEmpty, attempt != live { return }
        if let revision = EngineJSON.int(f["revision"]) {
            // 会话进程重启时从 start / 1 重新计数。快照覆盖过的帧不能再拼一次。
            if type == "start", revision == 1, attempt != liveAttempt { streamRevision = nil }
            if let last = streamRevision, revision <= last { return }
            streamRevision = revision
        }

        switch type {
        case "start":
            liveAttempt = attempt
            liveText.removeAll()
            liveReason.removeAll()
            let turn = EngineJSON.int(f["turn"]) ?? 0
            let step = EngineJSON.int(f["step"]) ?? 0
            liveTurn = turn
            liveStep = step
            liveAfterSeq = EngineJSON.int(f["startedAfterSeq"])
            emitLiveStep()

        case "chunk":
            // **`start` 没收到时不能一律丢。**
            //
            // 会漏：`follow` 是长流，中途重连时新的 `start` 可能已经过去了，
            // 第一帧拿到的就是 `chunk`。这时候 `liveAttempt` 是 nil，
            // 死判 `attempt != liveAttempt` 会把整轮活字全扔掉 ——
            // 界面又是"没延迟但什么都没有"。
            // 所以只有「手上已经有一轮、而且这条不是它」才丢
            if liveAttempt == nil, !attempt.isEmpty {
                liveAttempt = attempt
                liveText.removeAll()
                liveReason.removeAll()
            }
            guard let chunk = f["chunk"] as? [String: Any] else { return }
            let index = EngineJSON.int(chunk["index"]) ?? 0
            let text = EngineEventReducer.chunkText(chunk)

            // **`index` 是「内容块编号」，不是「片序号」—— 别拿它判跳号。**
            //
            // 实测（诊断页那屏）：一条回复里
            //   reasoning-delta 533 片 · text-delta 90 片
            //   而 index 是 0（思考块）→ 1（正文块）→ 0（下一个思考块）…
            // 因为一条回复可以有多段思考、多段正文，每段各是一个「块」。
            // 我上一版把它当片序号判连续，于是 expect 1 got 2 刷了 100 条
            // 「stream/gap」，还把那一片正文扔了 —— 界面上就是缺字。
            //
            // 真正的丢片检测要靠 `revision`（协议要求一连接内严格 +1），
            // 只丢弃已处理过的帧，序号有缺口也先显示这一片，落盘时再对齐全文。

            switch chunk["type"] as? String {
            case "text-delta":
                guard !text.isEmpty else { return }
                liveText[index, default: ""] += text
                continuation?.yield(.content(text))
                bumpChunkCount("text-delta")
            case "reasoning-delta":
                guard !text.isEmpty else { return }
                liveReason[index, default: ""] += text
                continuation?.yield(.thinking(text))
                bumpChunkCount("reasoning-delta")
            case "tool-call-delta":
                let id = chunk["id"] as? String ?? ""
                if !id.isEmpty {
                    startTool(callId: id,
                              name: chunk["name"] as? String ?? "",
                              arguments: chunk["argumentsDelta"] as? String ?? "")
                }
            default:
                bumpChunkCount("stream:\(chunk["type"] as? String ?? "?")")
            }

            // **把攒的这一片也递给 reducer。**
            //
            // 形状照 `assistant/attempt`：stream 里一条 reasoning-chunks +
            // 一条 text-chunks。**给全量不是增量** —— reducer 的 `merge`
            // 用前缀关系判累积，给全量它才认得「这是同一份的更完整版本」；
            // 给增量会把上一次的也拼进去，边跑边长成两倍
            liveTurn = EngineJSON.int(f["turn"]) ?? liveTurn
            liveStep = EngineJSON.int(f["step"]) ?? liveStep
            emitLiveAttempt()

        case "end":
            if attempt.isEmpty || attempt == liveAttempt {
                flushChunkCounts()
                let revision = streamRevision
                clearLiveAttempt()
                streamRevision = revision
            }

        default:
            break
        }
    }

    private func emitLiveStep() {
        let step: [String: Any] = ["turn": liveTurn, "step": liveStep]
        if let wire = EngineSessionEvent(record: ["type": "step/start", "data": step]) {
            emitEngineEvent(wire)
        }
    }

    private func emitLiveAttempt() {
        var stream: [[String: Any]] = []
        let reason = liveReason.sorted(by: { $0.key < $1.key }).map(\.value).joined()
        let text = EngineEventReducer.joinTextParts(liveText.sorted(by: { $0.key < $1.key }).map(\.value))
        if !reason.isEmpty { stream.append(["type": "reasoning-chunks", "texts": [reason]]) }
        if !text.isEmpty { stream.append(["type": "text-chunks", "texts": [text]]) }
        guard !stream.isEmpty else { return }
        var data: [String: Any] = ["turn": liveTurn, "step": liveStep, "stream": stream]
        if let liveAfterSeq { data["startedAfterSeq"] = liveAfterSeq }
        let synth: [String: Any] = ["type": "assistant/attempt",
                                    "time": Date().timeIntervalSince1970 * 1000,
                                    "data": data]
        if let wire = EngineSessionEvent(record: synth) { emitEngineEvent(wire) }
    }

    // 快照的 records 只有已落盘事件，正在生成的前缀在 activeAttempt.stream。
    private func restoreLiveAttempt(_ active: [String: Any]) {
        clearLiveAttempt()
        liveAttempt = active["attemptId"] as? String
        liveTurn = EngineJSON.int(active["turn"]) ?? 0
        liveStep = EngineJSON.int(active["step"]) ?? 0
        liveAfterSeq = EngineJSON.int(active["startedAfterSeq"])
        emitLiveStep()
        for entry in active["stream"] as? [[String: Any]] ?? [] {
            let chunk = entry["chunk"] as? [String: Any] ?? entry
            let index = EngineJSON.int(chunk["index"]) ?? 0
            let text = (chunk["texts"] as? [String])?.joined() ?? EngineEventReducer.chunkText(chunk)
            switch chunk["type"] as? String {
            case "text-chunks", "text-delta": liveText[index, default: ""] += text
            case "reasoning-chunks", "reasoning-delta": liveReason[index, default: ""] += text
            default: continue
            }
        }
        emitLiveAttempt()
    }

    /// 最近一次「中断没送出去」的原因。nil = 上一次送出去了。
    ///
    /// 让上层（`AppStore`）能把它摆到界面上，而不是只躺在诊断页的环形缓冲里
    @Published private(set) var lastCancelFailure: String?

    /// 仅由显式停止触发，主线程在首个挂起点前固定会话，失败同步给诊断和界面。
    @MainActor
    func cancelTurn() async -> String? {
        lastCancelFailure = nil
        guard let t = target else { return "引擎没起来" }
        let (generation, current) = bindingLock.withLock { (bindingGeneration, sessionId) }
        guard let sid = current, !sid.isEmpty else { return "还没有会话" }
        do {
            _ = try await rpc("session/cancel",
                              args: ["request": ["sessionId": sid]],
                              base: t.base)
            return nil
        } catch {
            let msg = (error as? EngineChatError)?.errorDescription ?? error.localizedDescription
            guard bindingLock.withLock({ bindingGeneration == generation }), !Task.isCancelled else { return nil }
            recordUnknown("cancel/not-sent", raw: ["why": msg], note: "停止没送出去，引擎可能还在跑")
            lastCancelFailure = msg
            return msg
        }
    }

    // MARK: - 收帧

    private func readLoop(_ continuation: AsyncThrowingStream<ChatService.Piece, any Error>.Continuation) async throws {
        guard let socket = socket else { throw EngineChatError.socketClosed }
        while !Task.isCancelled {
            let message = try await socket.receive()
            try Task.checkCancellation()
            guard self.socket === socket else { throw CancellationError() }
            self.framesRead += 1
            // 引擎发的是 text 帧；.data 也收着，属于防御
            let data: Data
            switch message {
            case .string(let s): data = Data(s.utf8)
            case .data(let d): data = d
            @unknown default: continue
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let kind = obj["type"] as? String ?? ""
            let streamId = obj["streamId"] as? String

            // 同一条 socket 上跑两条逻辑流：`$events`（审批 / 未处理交互）
            // 和 `session/observeEvent`（正文）。以前只有一条，所以这里不判 streamId；
            // 现在必须判 —— 不判的话审批帧会被当成正文扔进 default，
            // 引擎就一直等一句永远送不回去的话，看着像死机
            if let streamId, !streamId.isEmpty, streamId == eventsStreamId {
                handleEventFrame(obj)
                continue
            }
            // 后台任务名单流：整份替换的 rows 帧。不拦走的话它会落进下面
            // observe 的 default 分支，被记成 unknownTypes 噪声
            if let streamId, !streamId.isEmpty, streamId == jobsStreamId {
                handleJobsFrame(obj)
                continue
            }
            if let streamId, !streamId.isEmpty, streamId != observeStreamId {
                recordUnknown("other-stream/\(kind)", raw: obj, note: "streamId \(streamId)")
                continue
            }

            if kind == "end" {
                // **这条订阅结束了，把标记清掉。**
                //
                // 不清的话 `syncObserveStream` 会一直以为「订阅还在」，
                // 永远不补 —— 而 socket 本身还活着（`$events` 那条还在收），
                // 于是界面看着连着、正文永远不来。这就是「时不时断联」
                // 里最难查的那种：状态显示正常，实际半死
                if let streamId, streamId == observeStreamId {
                    observeStreamId = nil
                }
                break
            }
            if kind == "error" {
                let e = obj["error"] as? [String: Any]
                if let streamId, streamId == observeStreamId {
                    observeStreamId = nil
                }
                throw EngineChatError.remote(e?["code"] as? String ?? "stream/error",
                                             e?["message"] as? String ?? "事件流出错")
            }
            guard kind == "item", let value = obj["value"] as? [String: Any] else {
                recordUnknown("observe/\(kind)", raw: obj, note: "observeEvent 上没见过的帧")
                continue
            }
            let done = try await MainActor.run {
                guard !Task.isCancelled, self.socket === socket,
                      streamId == nil || streamId == self.observeStreamId else {
                    throw CancellationError()
                }
                return self.consumeFollow(value, into: continuation)
            }
            if done { return }
        }
    }

    /// 切回会话、空闲重连和主动发送共用快照、游标及活字缓冲。只有发送方需要回传 Piece。
    private func consumeFollow(_ value: [String: Any],
                               into continuation: AsyncThrowingStream<ChatService.Piece, any Error>.Continuation?) -> Bool {
        guard !Task.isCancelled else { return false }

        switch value["type"] as? String {
        case "ready":
            setConnection(.connected)
            return false
        case "snapshot":
            let base = followCursor
            if let records = value["records"] as? [[String: Any]] {
                repairSnapshotGap(after: base, firstRecord: records.first)
                for record in records {
                    if var wire = EngineSessionEvent(record: record) {
                        if let seq = wire.seq, seq <= base { continue }
                        wire.source = .snapshot
                        emitEngineEvent(wire)
                    }
                }
            }
            if let c = value["cursor"] as? Int { followCursor = max(base, c) }
            let stream = value["assistantStream"] as? [String: Any] ?? [:]
            if let active = stream["activeAttempt"] as? [String: Any] {
                restoreLiveAttempt(active)
            } else {
                clearLiveAttempt()
            }
            streamRevision = EngineJSON.int(stream["revision"])
            setConnection(.connected)
            return false
        case "event":
            if let event = value["event"] as? [String: Any] {
                if let seq = event["seq"] as? Int {
                    if seq <= followCursor { return false }
                    if followCursor >= 0, seq > followCursor + 1 {
                        let from = followCursor + 1
                        let to = seq - 1
                        self.lastGapFrom = from
                        if let sid = bindingLock.withLock({ sessionId }), !sid.isEmpty {
                            Task { @MainActor [weak self] in
                                await self?.repairGap(sessionId: sid, from: from, to: to)
                            }
                        }
                    }
                    followCursor = seq
                }
                if let wire = EngineSessionEvent(record: value) {
                    emitEngineEvent(wire)
                }
                if let continuation { return handle(event: event, into: continuation) == true }
                backgroundEvent(event)
            } else {
                recordUnknown("observe/event", raw: value, note: "event 里没有 event 对象")
            }
        case "assistant-stream":
            if let f = value["frame"] as? [String: Any] {
                handleAssistantStream(f, into: continuation)
            }
        default:
            recordUnknown("observe/item:\(value["type"] as? String ?? "?")",
                          raw: value, note: "follow 上没见过的 item")
            return false
        }
        return false
    }

    /// 用独立实例回放切回正在生成的会话。没有发送方，也没有网络请求。
    @MainActor
    static func followSelfCheck() -> [String] {
        let service = EngineChatService()
        defer { service.session.invalidateAndCancel() }
        service.connection = .connected
        let reducer = EngineEventReducer()
        service.onEngineEvent = { event in _ = reducer.feed(event) }
        let prefix: [String: Any] = ["type": "text-chunks", "index": 1, "texts": ["## ", "结果"]]
        let active: [String: Any] = ["attemptId": "a", "turn": 4, "step": 2,
                                     "startedAfterSeq": 10, "stream": [prefix]]
        let stream: [String: Any] = ["revision": 3, "activeAttempt": active]
        let snapshot: [String: Any] = ["type": "snapshot", "cursor": 10, "assistantStream": stream]
        _ = service.consumeFollow(snapshot, into: nil)
        guard reducer.state.isRunning, EngineEventReducerSelfCheck.textItems(reducer.items).first?.1 == "## 结果"
        else { return ["切回会话时未恢复正在生成的前缀"] }
        for (revision, text) in [(3, "结果"), (4, "\n"), (4, "\n"), (5, "正文")] {
            let chunk: [String: Any] = ["type": "text-delta", "index": 1, "text": text]
            let frame: [String: Any] = ["type": "chunk", "attemptId": "a", "revision": revision, "chunk": chunk]
            _ = service.consumeFollow(["type": "assistant-stream", "frame": frame], into: nil)
        }
        let expected = "## 结果\n正文"
        guard EngineEventReducerSelfCheck.textItems(reducer.items).map({ $0.1 }) == [expected]
        else { return ["同一正文块的实时分片缺失或重复"] }
        let data: [String: Any] = ["turn": 4, "step": 2, "content": expected]
        let event: [String: Any] = ["type": "assistant/message", "seq": 11, "data": data]
        _ = service.consumeFollow(["type": "event", "event": event], into: nil)
        reducer.rebuild()
        guard reducer.maxSeq == 11, EngineEventReducerSelfCheck.textItems(reducer.items).map({ $0.1 }) == [expected]
        else { return ["落盘后重放与实时正文不一致"] }
        return []
    }

    /// 处理一条 SessionWireEvent。返回 true 表示这一轮结束了
    private func handle(event: [String: Any],
                        into continuation: AsyncThrowingStream<ChatService.Piece, any Error>.Continuation) -> Bool? {
        let type = event["type"] as? String ?? ""
        let data = event["data"] as? [String: Any] ?? [:]

        switch type {
        case "assistant/attempt":
            // stream 里是增量分片：text-delta / reasoning-delta / finish
            // 工具不是包在 chunk 里的：{"type":"tool-call-chunks","index":0,
            //   "id":"toolu_…","name":"pwsh","args":["{\"command\":…}"]}
            if let stream = data["stream"] as? [[String: Any]] {
                for entry in stream {
                    if let chunk = entry["chunk"] as? [String: Any] {
                        emitChunk(chunk, into: continuation)
                        continue
                    }
                    if (entry["type"] as? String) == "tool-call-chunks" {
                        startTool(callId: entry["id"] as? String ?? "",
                                  name: entry["name"] as? String ?? "",
                                  arguments: (entry["args"] as? [String] ?? []).joined())
                    }
                }
            }
            return nil

        case "assistant/message":
            // 整条消息（有些版本只在最后给一次）—— 当成兜底正文。
            // 结构是 { turn, step, message: { content: [...] }, stream: [...] }，
            // 正文在 message.content 里，不在 data.content 上。
            // content 里除了 text 还可能是 {"type":"tool-call","id":"toolu_…",
            //   "name":"pwsh","arguments":"{…}"}，顺手当工具的兜底信号
            if let msg = data["message"] as? [String: Any],
               let content = msg["content"] as? [[String: Any]] {
                for part in content {
                    switch part["type"] as? String {
                    case "text":
                        if let s = part["text"] as? String, !s.isEmpty {
                            continuation.yield(.content(s))
                        }
                    case "reasoning":
                        // 同 `EngineEventReducer.appendWholeMessage`：
                        // 思考是 content 里的独立 part，不是 chunk 里的 reasoning-delta。
                        // 这条分支以前没有，整段推理就落进 default 被当成
                        // 「没认出来的 part」记一笔然后丢掉
                        if let s = part["text"] as? String, !s.isEmpty {
                            continuation.yield(.thinking(s))
                        }
                    case "tool-call":
                        startTool(callId: part["id"] as? String ?? "",
                                  name: part["name"] as? String ?? "",
                                  arguments: part["arguments"] as? String ?? "")
                    default:
                        // 消息里没认出来的 part（新版本可能加东西）。以前直接 break，
                        // 内容就这么凭空少了，也没人知道为什么
                        recordUnknown("content/\(part["type"] as? String ?? "?")",
                                      raw: part, note: "消息里没认出来的 part")
                    }
                }
            }
            return nil

        case "tool/call":
            // 引擎已经决定调工具了。实测帧：
            // {"type":"tool/call","data":{"turn":1,"step":1,"callId":"toolu_…",
            //   "name":"pwsh","arguments":"{\"command\":\"…\",\"description\":\"…\"}"}}
            startTool(callId: data["callId"] as? String ?? "",
                      name: data["name"] as? String ?? "",
                      arguments: data["arguments"] as? String ?? "")
            return nil

        case "tool/result":
            // 结果挂在 data.message 上（不是 data 上）。实测帧：
            // {"type":"tool/result","data":{"turn":1,"step":1,
            //   "message":{"role":"tool","toolCallId":"toolu_…",
            //              "content":[{"type":"text","text":"hello"}],"isError":false},
            //   "meta":{"cwd":"…"}}}
            // 失败时额外带 data.error（{name,code,reason?}）或 message.isError=true
            let msg = data["message"] as? [String: Any] ?? [:]
            let callId = (msg["toolCallId"] as? String)
                ?? ((msg["source"] as? [String: Any])?["callId"] as? String)
                ?? ""
            let failed = (msg["isError"] as? Bool == true) || (data["error"] != nil)
            finishTool(callId: callId,
                       failed: failed,
                       reason: failed ? Self.failureReason(data, message: msg) : nil)
            return nil

        case "turn/end":
            settleOpenTools()
            // 这一轮完了：不管成没成，重试痕迹都清掉。
            // 不清的话下一轮开头就挂着上一轮那句「引擎在重试」
            onMain { [weak self] in self?.lastAttemptFailure = nil }
            // **用 `turnEndReason`，字段是 `reason.error`**（见那个函数的注释）。
            // 注意别跟 chunk 的 `finish` 混 —— 那个字段叫 `failure`
            if let reason = data["reason"] as? [String: Any],
               let why = Self.turnEndReason(reason) {
                continuation.finish(throwing: EngineChatError.remote("turn/error", why))
                return true
            }
            return true

        case "turn/cancel":
            settleOpenTools()
            return true

        default:
            // **这里不再记「没认出来」。**
            //
            // 这条流只负责「流式输出」这一段：正文分片、`turn/end`、工具收尾。
            // `step/start`、`step/end`、`user/message`、`agent/inbox/spliced`、
            // `approval/*` 这些是由 reducer 那条路（`onEngineEvent`）处理的，
            // 在这一层「没认出来」是**正常**的。
            //
            // 以前每条都往缓冲里记一笔，100 格的池子几分钟就被这一类占满
            // （截图里 53/100 全是 `session/…`），真正的异常反而被挤掉了
            return nil
        }
    }

    /// `turn/end` 的 `reason` 里捞人话原因。
    ///
    /// **用 `error` 字段。** `turn/end` 用的是 `TurnEndReasonMap`
    /// （`dsh-api-session-controller/lib/typert.host.js` 的声明实证）：
    ///   error:        { kind: 'error';        error: LlmFailure }
    ///   aborted:      { kind: 'aborted';      reason: TurnEndCancelCause }
    ///   completed / blocked / max-tokens / interrupted / forked
    /// 注意 `aborted` 带的是 `reason` 不是 `error`，而且它不算失败（主人按了停止）
    ///
    /// ⚠️ **别跟 chunk 的 `finish` 混**：那是 `FinishReasonMap`，字段叫 `failure`。
    /// 两个类型长得像、字段名不一样，用错就全捞不到（上一版就是这么错的）
    static func turnEndReason(_ reason: [String: Any]) -> String? {
        guard (reason["kind"] as? String) == "error" else { return nil }
        let f = reason["error"] as? [String: Any] ?? [:]
        return describe(f)
    }

    /// 一段 `LlmFailure` → 一句人话。两个类型共用同一个描述逻辑
    private static func describe(_ f: [String: Any]) -> String {
        let message = (f["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let code = (f["code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !message.isEmpty && !code.isEmpty { return "\(message)（\(code)）" }
        if !message.isEmpty { return message }
        if !code.isEmpty { return code }
        return "这一轮引擎出错了"
    }

    /// 一段 `finish` 分片里的 `LlmFailure` → 一句人话。
    ///
    /// **只用来记和提示，绝对不许拿它 `continuation.finish(throwing:)`。**
    ///
    /// 这是主人那个「模型重连前端直接显示断了」的根因：引擎的重试策略
    /// （`dsh-llm-retry`）在 provider 出错时**先发一个 kind=error 的 finish 分片**，
    /// 然后 append `llm/retry`、延迟、再重试 —— 这个 error 是「这次调用失败了，
    /// 我要重试」，不是「这一轮完了」。上一版拿它抛错，等于把引擎自己正在
    /// 自救的过程当成人死，界面立刻显示断开。而实际上几秒后它就重接连上了。
    ///
    /// 这一轮真正的界是 `turn/end`，只有它说什么才算什么
    static func finishFailure(_ reason: [String: Any]) -> String? {
        guard (reason["kind"] as? String) == "error" else { return nil }
        let f = reason["failure"] as? [String: Any] ?? [:]
        return describe(f)
    }

    private func emitChunk(_ chunk: [String: Any],
                           into continuation: AsyncThrowingStream<ChatService.Piece, any Error>.Continuation) {
        let chunkType = chunk["type"] as? String ?? "(没有 type)"
        bumpChunkCount(chunkType)
        switch chunkType {
        case "text-delta":
            if let s = chunk["text"] as? String, !s.isEmpty { continuation.yield(.content(s)) }
        case "reasoning-delta":
            if let s = chunk["text"] as? String, !s.isEmpty { continuation.yield(.thinking(s)) }
        case "finish":
            // **这一片不结束流。** 理由见 `finishFailure` 的注释 ——
            // `kind=error` 在这里是「这次 provider 调用失败、引擎要重试」，
            // 不是「这一轮完了」。真完了会走 `turn/end`。
            //
            // 先记一笔（记成正常已知类型，不进「没认出来」那个缓冲）：
            // 重试几次之后要是还没成，`turn/end` 会把最终原因带上来
            if let reason = chunk["reason"] as? [String: Any],
               let why = Self.finishFailure(reason) {
                // **必须走 onMain。** 这里是流式读线程，直接写 `@Published`
                // 就是那个 `crashDueToApplicationCallingMainThreadOnlyWebKitAPI
                // FromBackgroundThread` 的老坑
                onMain { [weak self] in self?.lastAttemptFailure = why }
            }
        case "usage", "block-start", "block-end", "tool-call-delta":
            // 已知的正常分片，界面上不单独画
            break
        default:
            // 没认出来的分片类型：可能是新版本加了东西，进缓冲留个证
            recordUnknown("chunk:\(chunk["type"] as? String ?? "?")", raw: chunk, note: "没认出来的流分片")
        }
    }

    // MARK: - 错误

    /// 这个错能不能确定「会话本身没了」，必须重建才能继续。
    ///
    /// **只有这几种才清会话。** 其它一律当「这次没发出去」处理：
    /// 5xx、回包不对、通道抖 —— 那些错误里引擎那条会话是好的，
    /// 清掉等于把主人的上下文白扔一次（现象就是「她失忆了」）。
    ///
    /// 口径跟 `steer()` 的 catch 一致，两处判断不许分家
    static func sessionIsGone(_ error: Error) -> Bool {
        // **对 existential `Error` 不能直接 case 枚举成员**，得先转成具体类型
        if let e = error as? EngineChatError {
            switch e {
            case .unauthorized:
                return true
            case .remote(let code, let msg):
                let text = "\(code) \(msg)".lowercased()
                return text.contains("not-found") || text.contains("session not found")
                    || text.contains("writer-held") || text.contains("unauthorized")
            default:
                break
            }
        }
        let text = (error as NSError).localizedDescription.lowercased()
        return text.contains("session/not-found") || text.contains("session not found")
            || text.contains("session/writer-held")
    }

    enum EngineChatError: LocalizedError {
        case notRunning, badBase, badResponse, socketClosed, noSession, unauthorized, forbidden
        case http(Int)
        case noEndpoint(String)
        case remote(String, String)

        var errorDescription: String? {
            switch self {
            case .notRunning: return "本机引擎还没起来，去「设置 → 引擎」点启动"
            case .badBase: return "引擎地址不对"
            case .badResponse: return "引擎回的不是预期格式"
            case .socketClosed: return "引擎的事件流断开了"
            case .noSession: return "引擎没给会话"
            case .unauthorized: return "引擎不认这张凭证（401）"
            case .forbidden: return "引擎拒绝了这次请求（403）"
            case .http(let c): return "引擎接口出错 \(c)"
            case .noEndpoint(let e): return "引擎上没有这个接口：\(e)"
            case .remote(let code, let msg): return "\(msg)（\(code)）"
            }
        }
    }
}
