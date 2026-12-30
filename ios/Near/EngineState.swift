import Foundation
import Combine

// MARK: - 引擎状态的镜像层

/// App 侧的引擎状态镜像。会话操作以引擎回执为准。
///
/// 为什么要有这一层：
///   App 里原来自己攒了一套本地会话（AppStore.sessions / SessionStore），
///   引擎那边其实也有会话、有标题、有模型 —— 两边各过各的，
///   结果就是引擎里明明叫「回复一个字：好」，列表上全是「新会话」。
///   引擎是唯一事实源。App 只转发操作、展示回包，不另存标题和归档状态。
///
/// 为什么不塞进 `EngineChatService`：
///   那边跑的是 WebSocket 流 + 工具行，生命周期跟一条一元 RPC 完全不同，
///   而且它现在正在改。会话列表这种拉一次就完的活，单独一条链路最稳：
///   两边并存、互不牵制，cookie 走同一份 `HTTPCookieStorage` 也没冲突。
///
/// 协议（照抓到的真实报文实现，不是猜的）：
///   认证  `GET /connect?token=…&interactions=answer` → 302 + 一张 HttpOnly cookie，
///         之后所有请求带这张 cookie
///   一元  `POST /api/<ns>/<method>`，体是 client-request 信封：
///         `{"type":"client-request","rpcId":"<uuid>","method":"ns/method","payload":{"args":{…}}}`
///         回 server-response 信封：
///         `{"type":"server-response","rpcId":"<同一个>","result":{"ok":true,"value":{…}}}`
///         **失败也是 HTTP 200**，只是 `result.ok == false`，错误在 `result.error.{code,message}`
@MainActor
final class EngineState: ObservableObject {

    static let shared = EngineState()

    // MARK: - 对外状态

    /// 引擎里真实的会话列表，按 updatedAt 从新到旧。空就是引擎真没有会话，
    /// 不是"还没拉" —— 那种情况看 `loading`
    @Published private(set) var sessions: [EngineSessionRow] = []
    // session/list 不带归档集合。nil 表示尚未取得 workspace 基线，不能当成全未归档。
    @Published private(set) var archivedSessionIDs: Set<String>?
    @Published private(set) var archiveError: String?
    @Published private(set) var changingSessionID: String?
    private var archiveRevision = 0
    private var engineGeneration = 0

    /// 最近一次失败的原因。**不静默吞**：引擎没跑、cookie 过期、
    /// 接口 404、引擎自己 result.ok=false，全落这儿给界面兜底
    @Published private(set) var lastError: String?

    @Published private(set) var loading = false

    /// 正在飞的那次 `session/list`。
    ///
    /// `refreshSessions(force:)` 靠它等前一次跑完再自己问 —— 等 Task 比轮询
    /// `loading` 布尔靠谱：布尔在「Task 已经起、还没置 true」那段有缝
    private var inflight: Task<Void, Never>?

    /// `session/list` 的**原始回包**（整个信封的字符串原文）。
    ///
    /// 留它是因为 items 里到底有哪些字段一开始谁也没验过：
    /// 引擎哪天加/改字段，先看这里就能发现，不用重新抓包。
    /// 会话多的时候这段会很长，只当诊断用，别整段往界面上摆
    @Published private(set) var rawSessionListJSON: String?

    /// 回包里所有 item 出现过的**顶层 key**（并集，按首次出现顺序）。
    ///
    /// 探测用：引擎给每条会话补了什么字段（parentSessionId 之类）会在这儿直接冒出来。
    /// 实测顶层是 sessionId / updatedAt / agentAvailable / formatStatus /
    /// running / blank / cwd / projections，标题不在顶层
    @Published private(set) var sessionItemKeys: [String] = []

    /// `projections.values` 里出现过的 key（并集）。
    ///
    /// 标题、模型、权限、工作目录这些全埋在这一层里 —— 顶层看不见它们。
    /// 实测有 title / modelSelection / agentPreset / permissions /
    /// workingDirectory / tokenUsage / sessionListMetadata 等
    @Published private(set) var sessionProjectionKeys: [String] = []

    /// 可选模型清单。
    ///
    /// **endpoint 未确认，留待下一轮** —— 这只是个容器，谁也别往里猜数据。
    /// 已知线索：`session/list` 的 `projections.values.modelSelection` 里带着
    /// 每条会话的 `lastUsed` / `next`（`{provider, model}`），说明模型信息在引擎里；
    /// 但"引擎支持哪些模型"是另一条接口，本轮不瞎猜地址，宁可不写
    @Published private(set) var models: [String] = []

    /// 列表上那句预览（最后一条像人话的消息）。
    ///
    /// `session/list` 里没有这个字段（实测整条 item 只有 sessionId / updatedAt /
    /// projections，projection 里最接近的也只有 `sessionListMetadata.lastPromptAt`），
    /// 所以摘要得从 `session/page` 捞：见 `refreshSummaries(ids:)`
    @Published private(set) var summaries: [String: SessionSummary] = [:]

    private let http = EngineHTTPClient()

    /// 给历史那一层（`EngineHistory`）复用同一条握手 / cookie 链路。
    ///
    /// 为什么不各写一份：`EngineHTTPClient` 里有一整套「engine 重启但端口复用 →
    /// 401 → 强制重握一次」的逻辑，抄一份出去就必然有一份会漏掉这段。
    /// （`EngineSettings.swift` 已经抄了一份，那是上一轮的事，这轮不再加第三份）
    var httpClient: EngineHTTPClient { http }

    /// 合并「引擎有动静」的待执行刷新（见 `noteEngineActivity`）
    private var feedRefreshTask: Task<Void, Never>?

    private init() {}

    // MARK: - 读

    /// 拉一次会话列表。
    ///
    /// 不抛错：失败落 `lastError`。界面只管读 `sessions` / `lastError` 两个状态，
    /// 不用在每个调用点写 do/catch。
    ///
    /// - Parameter force: **等前一次跑完再自己跑一次**，绝不丢弃。
    ///   进会话对齐运行态（`restoreRunningState`）必须用 `force: true`。
    func refreshSessions(force: Bool = false) async {
        // 下拉刷新和 onAppear 很容易同时打进来，只让一次在飞。
        //
        // **`force` 时不能丢弃，但也不能各自开一个。**
        //
        // 第一版写成「等前一次的 Task，然后自己创建 job」—— 一 await 就交出
        // 主线程，两个 force 调用**会一起醒来**，各自建 job、后者覆盖 `inflight`，
        // 于是请求照样并发：先回来的把 `loading` 放开，晚回来的又覆盖 `sessions`。
        // （Kimi 审出来的）
        //
        // 现在改成**串行排队**：`await inflight` 之后**重新检查**，
        // 直到轮到自己时前面确实没人了才发。`while` 而不是 `if`，就是补那个缝
        // **排队也要能被取消。** 2026-12-19 主人报「切后台再回来还是卡死」：
        // 回前台会调 `restoreRunningState` → `refreshSessions(force: true)`，
        // 而每次 scenePhase 抖动都会来一发 force。以前这里是无条件
        // `await running.value` —— Task 被 cancel 了也照样排着，一次 15 秒超时
        // 叠一次，排成一长串，界面就是「只有加载圈在转」。
        // 现在每等一次都看 Task.isCancelled，取消的请求立刻走人。
        while let running = inflight {
            guard force, !Task.isCancelled else { return }
            _ = await running.value
            if Task.isCancelled { return }
            // 醒来后回到循环顶重新看 —— 别人可能又接了一次
        }
        if Task.isCancelled { return }

        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else {
            // 引擎没起来不是"错误"，但界面得知道为什么列表是空的
            lastError = "引擎没跑（没有 baseUrl / token），会话列表读不到"
            clearSessions()
            return
        }

        // 必须在 job 完成前释放占位。等待者可能先于创建者恢复，
        // 若反复 await 已完成的 job，主线程就可能一直空转。
        let job = Task { @MainActor in
            defer { self.inflight = nil }
            await self.performRefresh(base: base, token: token)
        }
        inflight = job
        await job.value
    }

    /// 真正干活的那一半。单独拆出来是为了让 `refreshSessions` 能把 Task 挂到
    /// `inflight` 上（原来 `loading = true` 跟实际请求之间隔着一段 sync 代码，
    /// force 的调用方没法可靠地等到它）
    private func performRefresh(base: String, token: String) async {
        guard !Task.isCancelled else { return }
        loading = true
        defer { loading = false }

        do {
            // `_request` 是**下划线开头**的那个请求描述符，本身是空对象 ——
            // 写成 "request" 引擎会当参数不对
            let reply = try await http.call(base: base,
                                            token: token,
                                            endpoint: "session/list",
                                            args: ["_request": [String: Any]()])
            guard !Task.isCancelled else { return }
            rawSessionListJSON = reply.text
            let parsed = try Self.parseSessions(reply.value)
            // **列表这份 running 跟 `$events` 那条通知是同一个值**（引擎里都来自
            // `agent.status === "running"`，见 `running` 字段那段注释），差的只是时效。
            //
            // 所以：手上已经有当场推来的判决（`liveRunning`）就用它盖一遍 ——
            // 不盖的话每次刷新都把它抹成列表那一刻的旧值，界面看着「在跑却显示闲着」
            sessions = parsed.rows.map { row in
                var r = row
                // 活判决盖过来时两样一起改：`agentAvailable` 保持它自己的语义
                // （有没有活 Agent），`running` 才是「在跑」。
                // 早先我把 live 同时写进 agentAvailable，那是拿「在跑」污染
                // 「有没有 Agent」—— 两个字段本来就该各说各的
                if let live = liveRunning[r.id] { r.running = live }
                return r
            }
            sessionItemKeys = parsed.itemKeys
            sessionProjectionKeys = parsed.projectionKeys
            // 会话没了就把它的摘要也扔掉，别让缓存无限长
            let alive = Set(sessions.map { $0.id })
            summaries = summaries.filter { alive.contains($0.key) }
            // 只凭完整回包清理置顶。离线、请求失败或行解析不全时保留用户选择。
            if parsed.complete { PinStore.shared.prune(keeping: alive) }
            lastError = nil
        } catch {
            guard !Task.isCancelled else { return }
            lastError = Self.describe(error)
        }
    }

    /// 清掉本地缓存。
    ///
    /// 引擎重启 / 停止时调：上一轮进程的会话 id 在新进程里根本不存在，
    /// 留着只会让界面显示一堆点进去必然失败的行
    func reset() {
        engineGeneration &+= 1
        changingSessionID = nil
        inflight?.cancel()
        feedRefreshTask?.cancel()
        feedRefreshTask = nil
        clearSessions()
        models = []
        lastError = nil
        loading = false
        http.forgetAuth()
    }

    /// 模型清单。
    ///
    /// **空壳**：endpoint 还没确认，这一轮只占位，什么请求都不发。
    /// 硬写一个自己猜的地址，等于让调用方以为「拿到空列表 = 引擎没模型」，
    /// 那比不做更糟
    func refreshModels() async {
        // 下一轮补：先确认能列模型的 endpoint（候选是 session/list 之外的
        // 某条 catalog / models 接口），再回来填。眼下留空
    }

    private func clearSessions() {
        archiveRevision &+= 1
        archivedSessionIDs = nil
        archiveError = nil
        sessions = []
        rawSessionListJSON = nil
        sessionItemKeys = []
        sessionProjectionKeys = []
        summaries = [:]
        liveRunning = [:]
    }

    // MARK: - 会话管理

    func refreshArchives() async {
        guard let base = NearEngine.shared.baseUrl, let token = NearEngine.shared.token else { return }
        archiveRevision &+= 1
        let revision = archiveRevision
        do {
            let ids = try await EngineHTTPClient().archiveSnapshot(base: base, token: token)
            guard !Task.isCancelled, revision == archiveRevision,
                  base == NearEngine.shared.baseUrl, token == NearEngine.shared.token else { return }
            archivedSessionIDs = ids
            archiveError = nil
        } catch {
            guard !Task.isCancelled, revision == archiveRevision,
                  base == NearEngine.shared.baseUrl, token == NearEngine.shared.token else { return }
            archiveError = "归档分组读取失败，\(archivedSessionIDs == nil ? "暂列全部会话" : "保留上次分组")。\(Self.describe(error))"
        }
    }

    enum SessionChange {
        case archive(Bool)
        case delete
    }

    func forkSession(_ source: String, atSeq: Int?, title: String) async throws -> (EngineSessionRow, String?) {
        guard changingSessionID == nil, !source.isEmpty, let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else { throw EngineStateFailure("引擎尚未就绪或正在处理其他会话操作。") }
        let generation = engineGeneration
        changingSessionID = source
        defer { if engineGeneration == generation { changingSessionID = nil } }
        @MainActor func checkSource() throws {
            try Task.checkCancellation()
            guard generation == engineGeneration, base == NearEngine.shared.baseUrl,
                  token == NearEngine.shared.token else { throw EngineStateFailure("引擎已切换，请刷新会话列表。") }
        }
        let client = EngineHTTPClient()
        var request: [String: Any] = ["sessionId": source]
        if let atSeq { request["atSeq"] = atSeq }
        try checkSource()
        let reply = try await client.call(base: base, token: token, endpoint: "session/fork", args: ["request": request])
        try checkSource()
        guard let value = reply.value as? [String: Any],
              let child = value["sessionId"] as? String, !child.isEmpty, child != source else {
            throw EngineStateFailure("引擎未返回有效的分叉会话 ID，请先刷新列表核对。")
        }
        // 普通分叉的列表投影不保证包含 forkLineage。将来源写入子会话标题，跨设备也能看到。
        let parent = sessions.first(where: { $0.id == source })?.title ?? title
        let name = "分叉 · \(parent.prefix(24)) · \(source.suffix(8))"
        var row = EngineSessionRow(id: child, title: nil, updatedAt: nil)
        var notice: String?
        do {
            let result = try await client.call(base: base, token: token, endpoint: "session/rename",
                                               args: ["request": ["sessionId": child, "title": name]])
            guard let value = result.value as? [String: Any], let title = value["title"] as? String,
                  !title.isEmpty else { throw EngineStateFailure("引擎未确认标题") }
            row.title = title
        } catch {
            // 分叉已经成功。命名失败不能重新 fork 或丢掉子会话。
            notice = "分叉已创建，来源标题未保存。\(Self.describe(error))"
        }
        try checkSource()
        noteEngineActivity()
        return (row, notice)
    }

    func changeSession(_ id: String, _ change: SessionChange) async throws {
        guard changingSessionID == nil, !id.isEmpty, !id.contains("/"), sessions.contains(where: { $0.id == id }),
              let base = NearEngine.shared.baseUrl, let token = NearEngine.shared.token else {
            throw EngineStateFailure("会话或引擎状态已变化，请刷新后重试。")
        }
        let generation = engineGeneration
        changingSessionID = id
        defer { if generation == engineGeneration { changingSessionID = nil } }
        let client = EngineHTTPClient()
        @MainActor func checkTarget() throws {
            try Task.checkCancellation()
            guard generation == engineGeneration, base == NearEngine.shared.baseUrl,
                  token == NearEngine.shared.token else { throw EngineStateFailure("引擎已切换，请刷新会话列表。") }
        }
        try checkTarget()
        switch change {
        case .archive(let archived):
            let method = archived ? "workspace/archiveSession" : "workspace/unarchiveSession"
            let reply: EngineHTTPClient.Reply
            do {
                reply = try await client.call(base: base, token: token, endpoint: method,
                                              args: ["request": ["sessionId": id]])
            } catch EngineStateFailure.remote(code: "workspace/session-active", message: _) {
                throw EngineStateFailure("会话仍有活动任务，请结束后再归档。")
            }
            try checkTarget()
            guard let value = reply.value as? [String: Any],
                  let ids = value["archivedSessionIds"] as? [String], ids.contains(id) == archived else {
                throw EngineStateFailure("引擎没有确认归档状态，请刷新后核对。")
            }
            archiveRevision &+= 1
            archivedSessionIDs = Set(ids)
            archiveError = nil
        case .delete:
            try await client.deleteSession(base: base, token: token, id: id)
            try checkTarget()
            // 旧 list 可能在删除前已取到数据，禁止它再把这条会话放回来。
            inflight?.cancel()
            archiveRevision &+= 1
            archivedSessionIDs?.remove(id)
            sessions.removeAll { $0.id == id }
            summaries[id] = nil
            liveRunning[id] = nil
        }
    }

    // MARK: - 跟着引擎自己刷新（不是轮询）

    /// `$events` 上 `api-session/added` 的 `args[0]` 就是**完整的一行**
    /// （实测：和 `session/list` 的 item 同结构，带 projections / title / updatedAt）。
    /// 所以新建会话不用再打一次 list —— 直接把这行塞进列表。
    func applyFeedRow(_ json: [String: Any]) {
        guard let row = Self.parseRow(json) else {
            // 结构变了就别硬塞，退回一次整表刷新
            noteEngineActivity()
            return
        }
        if let i = sessions.firstIndex(where: { $0.id == row.id }) {
            if sessions[i] != row { sessions[i] = row }
        } else {
            sessions.append(row)
        }
        sessions.sort(by: Self.ordering)
    }

    /// `$events` 上 `api-session/status` 给出的**活的** running 判决。
    ///
    /// 为什么不直接信 `session/list` 里的 `running`：那一份是引擎写盘时的快照，
    /// 工具正跑着的时候它可能还是 false（鱼袋 `AppModel.swift` 的注释原话：
    /// "`session/list` can read idle while a tool call runs"）。
    /// 而 `api-session/status` 是引擎**当场**推的，才是真的。
    ///
    /// 所以：这份覆盖列表值。列表刷新回来之后要用它盖一遍
    private var liveRunning: [String: Bool] = [:]

    /// 收下引擎关于「这条会话在不在跑」的当场判决
    func noteRunning(sessionId: String, running: Bool, confirmedByWait: Bool = false) {
        guard !sessionId.isEmpty else { return }
        // **不管值变没变，都要喂给界面。**
        //
        // 原来这里是 `if liveRunning[sessionId] == running { return }` ——
        // 值没变就短路。可界面侧的 `busy` 会被**别的地方**改掉
        // （`cancel()`、`finishRound()` 兜底、`send()` 里的自救），
        // 而引擎那边 `running` 一直是 true 就没再推过 ——
        // 于是界面永远停在 false，再也拨不回来。
        //
        // 引擎推一次 status 就是一次「现在的真相」，收到就转达，不替它省这一下。
        // 鱼袋也不做这个短路（`AppModel.swift` 里无条件 `record(.status(...))`）
        liveRunning[sessionId] = running
        // 列表里那条也跟着改，界面不用等下一轮 list
        if let i = sessions.firstIndex(where: { $0.id == sessionId }) {
            if sessions[i].running != running { sessions[i].running = running }
        }
        // **直接喂给聊天页。**
        //
        // 只改列表的话，正在看的那一屏不会变 —— 它读的是 `AppStore.busy`，
        // 而那个标志只在 `send()` / `turn/end` 那条线上动。退出会话重进时
        // 那条线早断了，后端在跑、界面闲着，就是这个缺口
        AppStore.shared?.applyEngineRunning(sessionId: sessionId, running: running, confirmedByWait: confirmedByWait)
    }

    /// 某条会话现在到底在不在跑：优先引擎当场推的判决，其次列表。
    ///
    /// **两者是同一个值**（引擎里都来自 `agent.status === "running"`，
    /// 见 `running` 字段那段注释），差的只是时效：`$events` 当场推、列表要问。
    func isRunning(sessionId: String) -> Bool {
        if let live = liveRunning[sessionId] { return live }
        return sessions.first(where: { $0.id == sessionId })?.looksRunning ?? false
    }

    /// `$events` 断了 / 引擎停了：把活表清空。
    ///
    /// 鱼袋在连接丢失时立刻 `runningStatus = [:]`，理由是一张实时状态表
    /// 留着过期的 true，比没有更糟 —— 界面会一直假装在跑，而且不会自己好。
    /// 清掉之后 `isRunning` 退回列表快照，重连时列表会重新读一次
    func forgetLiveRunning() {
        if liveRunning.isEmpty { return }
        liveRunning = [:]
    }

    /// `$events` 上有动静（`api-session/status` / `activity` / `error`）。
    ///
    /// 为什么走这条而不是定时轮询：这三类 emit 是引擎**自己**在会话有变化时推的
    /// （实测：发一条 prompt 依次推 status=true → activity → status=false），
    /// 有变化才有帧，安静的时候一帧都没有 —— 比"每 N 秒打一次 list"省得多。
    ///
    /// 但 emit **不是全量通知**：实测 `session/rename` 改标题之后一个 emit 都不推，
    /// 所以列表页可见期间还留了一条低频兜底（见 `SessionsView`）。
    func noteEngineActivity() {
        guard feedRefreshTask == nil else { return }   // 1.2 秒内的多次变化合成一次
        feedRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.feedRefreshTask = nil
            await self.refreshSessions()
        }
    }

    /// 把列表上露头那几条的摘要补齐/更新。
    ///
    /// 代价（实测数字）：每条会话一次 `session/page`，maxMessages 必须给 6 ——
    /// 给 2 / 3 时拿回来的全是被注入的上下文消息，真人那句被切掉了；
    /// 一次回包约 **70KB**（大头是 `request/header` 里的工具定义）。
    /// 所以：只拉传进来的 ids（列表露头的 8 条），而且带版本号
    /// （`previewStamp`）—— 时间没变的直接跳过，不重拉。串行发，避免一屏会话
    /// 同时打十几条请求
    func refreshSummaries(ids: [String]) async {
        let todo = sessions.filter { ids.contains($0.id) }.filter { row in
            guard let cached = summaries[row.id] else { return true }
            return cached.stamp != (row.previewStamp ?? 0)
        }
        guard !todo.isEmpty else { return }

        for row in todo.prefix(12) {
            if Task.isCancelled { return }
            let stamp = row.previewStamp ?? 0
            do {
                let text = try await EngineHistory.shared.lastMessageSummary(sessionId: row.id)
                guard !Task.isCancelled else { return }
                // 取摘要期间会话可能已删除，或者新一轮的摘要已先返回。
                guard let current = sessions.first(where: { $0.id == row.id }),
                      (current.previewStamp ?? 0) == stamp else { continue }
                // **空也缓存**：这一轮引擎那边确实没有可显示的文字（比如报错收尾），
                // 不缓存的话每次兜底轮询都会为它再拉 70KB
                summaries[row.id] = SessionSummary(text: text ?? "", stamp: stamp)
            } catch {
                // 请求本身失败（断开 / 超时）才不写缓存：下次再试。
                // 也不动 lastError —— 列表本身是好的，别因为一句预览把整页标成"拉不到"
                continue
            }
        }
    }

    private static func describe(_ error: Error) -> String {
        if let failure = error as? EngineStateFailure { return failure.message }
        if let urlError = error as? URLError { return "连不上引擎：\(urlError.localizedDescription)" }
        return error.localizedDescription
    }

    // MARK: - 解析

    private struct Parsed {
        var complete = true
        var rows: [EngineSessionRow] = []
        var itemKeys: [String] = []
        var projectionKeys: [String] = []
    }

    /// 把 `session/list` 的 `value` 拆成列表行。
    ///
    /// 字段名不写死一个：标题先在 `projections.values.title`（实测在这），
    /// 再退回 item 顶层的 `title`（引擎自己的本地快照会往顶层放一份）。
    /// 两个都没有就是 nil —— **不编默认标题**，那正是老的「全是新会话」的来历
    private static func parseSessions(_ value: Any) throws -> Parsed {
        var out = Parsed()

        let items: [[String: Any]]
        if let dict = value as? [String: Any], let array = dict["items"] as? [[String: Any]] {
            items = array
        } else if let array = value as? [[String: Any]] {
            // 容一手：万一哪天直接回数组，也别整条解析失败
            items = array
        } else {
            throw EngineStateFailure("session/list 的回包里没有 items 数组")
        }

        var seenItemKey = Set<String>()
        var seenProjectionKey = Set<String>()

        for item in items {
            // 字段探测要在「认不出 sessionId」之前做：认不出的行也是证据
            for key in item.keys where seenItemKey.insert(key).inserted {
                out.itemKeys.append(key)
            }
            let values = (item["projections"] as? [String: Any])?["values"] as? [String: Any]
            if let values = values {
                for key in values.keys where seenProjectionKey.insert(key).inserted {
                    out.projectionKeys.append(key)
                }
            }

            if let row = parseRow(item) { out.rows.append(row) }
            else { out.complete = false }
        }

        // 字典的 key 顺序本来就不稳定，不排一下的话每次刷新数组都会「变化」，
        // 平白触发一轮界面重算
        out.itemKeys.sort()
        out.projectionKeys.sort()
        out.rows.sort(by: Self.ordering)
        return out
    }

    /// 单条 item → 列表行。`session/list` 的 items 和 `$events` 上
    /// `api-session/added` 的 args[0] **是同一个结构**（实测），所以共用一份解析。
    /// 两边各写一份的话，feed 那条迟早会漏字段
    static func parseRow(_ item: [String: Any]) -> EngineSessionRow? {
        guard let sid = (item["sessionId"] as? String) ?? (item["id"] as? String),
              !sid.isEmpty else { return nil }

        let values = (item["projections"] as? [String: Any])?["values"] as? [String: Any]
        let rawTitle = (values?["title"] as? String) ?? (item["title"] as? String)
        let title = (rawTitle?.isEmpty == false) ? rawTitle : nil

        var row = EngineSessionRow(id: sid, title: title,
                                   updatedAt: number(item["updatedAt"]).map(epochSeconds))
        row.blank = (item["blank"] as? Bool) ?? false
        row.running = (item["running"] as? Bool) ?? false
        row.agentAvailable = (item["agentAvailable"] as? Bool) ?? false
        // `lastPromptAt` 在 projections.values.sessionListMetadata 里（实测）。
        // 它比 `updatedAt` 更像「最后一次真说话」：建出来没聊过的会话也有
        // updatedAt，但没有 lastPromptAt
        if let meta = values?["sessionListMetadata"] as? [String: Any],
           let stamp = number(meta["lastPromptAt"]) {
            row.lastPromptAt = epochSeconds(stamp)
        }
        return row
    }

    /// 列表的统一排序：最近说话的在最上。时间相同的按 id 排，
    /// 免得每次刷新顺序乱跳（list 的 diff 会抖）
    static func ordering(_ a: EngineSessionRow, _ b: EngineSessionRow) -> Bool {
        switch (a.previewStamp, b.previewStamp) {
        case let (l?, r?): return l == r ? a.id < b.id : l > r
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil): return a.id < b.id
        }
    }

    /// JSONSerialization 把布尔也桥成 NSNumber，别把 `true` 当时间戳读
    private static func number(_ any: Any?) -> Double? {
        EngineJSON.double(any)
    }

    /// 引擎给的是 `Date.now()` 的**毫秒**（实测 1796780114583）。
    /// 1e11 秒已经是公元 5138 年，正常会话时间不可能到那儿，
    /// 所以超过它的一律按毫秒折成秒 —— 上层拿到的统一是 Unix 秒
    private static func epochSeconds(_ raw: Double) -> Double {
        raw > 100_000_000_000 ? raw / 1000 : raw
    }
}

// MARK: - 列表行

/// 引擎里的一条会话在列表里的样子。
///
/// 只放引擎**真的给了**的字段：没标题就是 nil，不在结构里编「新会话」。
/// 要加字段（running / blank / parentSessionId 之类）就往这儿加，
/// 别在视图里另外算一套
struct EngineSessionRow: Identifiable, Equatable {

    /// 引擎的 sessionId，形如 `session-55eb9fee-bfbb-4f90-9e8d-bb2e1619aa45`。
    /// 点进去、订阅、改名都要用它
    let id: String

    /// 引擎给这条会话起的标题（`projections.values.title`）。没起过就是 nil
    var title: String?

    /// Unix **秒**，已经从引擎的毫秒折算过；引擎没给就是 nil
    var updatedAt: Double?

    /// `projections.values.sessionListMetadata.lastPromptAt`，Unix 秒。
    /// 建了没聊过的会话没有这一项
    var lastPromptAt: Double?

    /// 引擎说这条会话还是空的（`blank: true`）
    var blank = false

    /// 引擎说这条会话正在跑（`running: true`）。
    ///
    /// **这不是「写盘快照」，是引擎的实时记账。** 源头是
    /// `dsh-api-session-controller/lib/index.js:2756`
    /// 的 `running: agents.get(id)?.status === "running"`，
    /// 而 `agent/status` 一变就 `emit("api-session/status", …)`（`:3895`）。
    ///
    /// 换句话说 `session/list` 拿到的这一项，跟 `$events` 上那条通知是**同一个值**，
    /// 只是到达路径不同。我以前注释说它「工具跑着时可能还是 false」——**错的**，
    /// 那句话让后面一系列判断都建立在错前提上。
    ///
    /// 真实差异只有时效：`$events` 当场推，`session/list` 要问一次。
    /// 所以 `liveRunning` 优先、列表兜底，这个顺序是对的。
    var running = false

    /// 引擎说这条会话现在**握着一个活着的 Agent**（`agentAvailable`）。
    ///
    /// **这个字段不是「在跑」，别拿它判 running。**
    /// 引擎那边是这么填的（`dsh-api-session-controller/lib/index.js:2754`）：
    /// ```js
    /// agentAvailable: this.ctx.agents.get(session.id)?.session === session,
    /// running:        this.ctx.agents.get(session.id)?.status === "running",
    /// ```
    /// 前者只管「这个会话在内存里有没有 Agent 实例」—— 一条打开过的会话就是
    /// true，跟本轮跑没跑完毫无关系。**拿它判「在跑」= 恒真 = 界面永远在转圈**。
    ///
    /// 我上午把它并进 `looksRunning` 就是犯了这个错，这里留着字段只作诊断用。
    var agentAvailable = false

    /// 这条会话现在算不算在跑。
    ///
    /// **只认 `running`**（引擎那边是 `status === "running"`）。
    /// `agentAvailable` 一律不参与 —— 见上面那条注释。
    var looksRunning: Bool { running }

    /// 列表按它排、界面上显示的时间也用它：有 lastPromptAt 就用它，否则用 updatedAt。
    /// 摘要缓存拿它当"版本号"—— 它一变就说明又有新消息，摘要必须重拉
    var previewStamp: Double? { lastPromptAt ?? updatedAt }

    /// 列表上显示什么。引擎没给标题就老实说没有 ——
    /// 这比显示「新会话」可信，至少能让主人知道「引擎那边这条还没标题」
    var displayTitle: String {
        guard let title = title, !title.isEmpty else { return "（无标题会话）" }
        return title
    }

    /// 排序和"今天/更早"的格式化都走这个。nil 就是引擎没给时间
    var updatedDate: Date? {
        previewStamp.map { Date(timeIntervalSince1970: $0) }
    }
}

/// 列表上那句预览。`session/list` 里**没有**这个字段（实测），
/// 只能从历史里捞：见 `EngineState.refreshSummaries`
struct SessionSummary: Equatable {
    var text: String
    /// 摘要对应的是哪一版 `previewStamp`。时间变了就说明该重拉
    var stamp: Double
}

// MARK: - 最小 HTTP 客户端

/// 只干一件事：把一条一元 RPC 发出去、把信封拆开。
///
/// 自己写一份而不是复用 `EngineChatService`：那份带着 WebSocket、工具行、
/// 会话绑定一堆状态，这里一样都用不上。
///
/// **不加 `private`**：历史那一层（`EngineHistory`）要复用它 —— 握手 / 401 重握
/// 这套逻辑只能有一份，抄出去的第二份迟早漏掉某一段
final class EngineHTTPClient {

    struct Reply {
        let value: Any
        let text: String
    }

    private let session: URLSession
    deinit { session.finishTasksAndInvalidate() }
    /// 已经握过手的引擎地址。引擎重启换了端口，这个就对不上了，得重握
    private var authedBase: String?
    /// 当前这一张 cookie，就一对 `name=value`。
    ///
    /// **不走 `HTTPCookieStorage` 了**：
    ///   · 共享那只按域名存、不分端口 —— 引擎每换一次端口就多一张 `dsh-auth-<hash>`，
    ///     攒多了全被拼进 Cookie 头，超过 Node 的 16KB 上限 → HTTP 431（client error）
    ///   · 自己 new 一只又抓不到 302 上的 Set-Cookie（跳过去那条 404 没有）→ 握手 401
    ///
    /// 现在照 `EngineChatService` 的做法，用 RedirectBlocker 把 302 拦下来，
    /// 直接从响应头里取这一对，只带它
    private var cachedCookie = ""

    init(requestTimeout: TimeInterval = 15, resourceTimeout: TimeInterval = 30) {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = requestTimeout
        cfg.timeoutIntervalForResource = resourceTimeout
        cfg.waitsForConnectivity = false
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        session = URLSession(configuration: cfg,
                             delegate: EngineStateRedirectBlocker.shared,
                             delegateQueue: nil)
    }

    func call(base: String, token: String, endpoint: String, args: [String: Any]) async throws -> Reply {
        let inventory = endpoint == "pluginManager/listBundles" || endpoint == "pluginManager/listPlugins"
        let start = ProcessInfo.processInfo.systemUptime
        var authorized: TimeInterval?
        defer {
            if inventory {
                let end = ProcessInfo.processInfo.systemUptime
                let auth = Int(((authorized ?? end) - start) * 1000)
                let rpc = authorized.map { "\(Int((end - $0) * 1000)) ms" } ?? "未发出"
                NearLog.log("plugin", "\(endpoint) 认证 \(auth) ms · 请求 \(rpc)")
            }
        }
        try await authorize(base: base, token: token, force: false)
        authorized = ProcessInfo.processInfo.systemUptime
        if inventory { try Task.checkCancellation() }
        do {
            return try await post(base: base, endpoint: endpoint, args: args)
        } catch EngineStateFailure.unauthorized {
            // 引擎重启过、端口却复用了：base 没变，手里那张 cookie 其实已经作废。
            // 上面"base 一样就跳过握手"会一直短路，于是永远 401 ——
            // 所以这里强制重握一次再放行
            try await authorize(base: base, token: token, force: true)
            if inventory { try Task.checkCancellation() }
            return try await post(base: base, endpoint: endpoint, args: args)
        }
    }

    /// 引擎重启 / 停止：这台的身份缓存作废。
    ///
    /// **不删 `HTTPCookieStorage` 里的 cookie**：它按 domain 存，不分端口，
    /// 删了会把同域其它实例（桌面版那个）的登录态一起干掉；重新握手时新 cookie 会盖掉旧的
    func forgetAuth() {
        authedBase = nil
        cachedCookie = ""
    }

    // MARK: 认证

    private func authorize(base: String, token: String, force: Bool) async throws {
        if !force, authedBase == base, !cachedCookie.isEmpty { return }

        guard var comps = URLComponents(string: base) else {
            throw EngineStateFailure("引擎地址不是合法 URL：\(base)")
        }
        comps.path = "/connect"
        comps.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "interactions", value: "answer")
        ]
        guard let url = comps.url else {
            throw EngineStateFailure("拼不出握手地址：\(base)")
        }

        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // RedirectBlocker 拦着不跟那条 302 —— 跟上 ./api/remote.mux 是 404、没有 Set-Cookie
        let (_, resp) = try await session.data(for: req)
        let http = resp as? HTTPURLResponse

        // 302 的响应头里就有 Set-Cookie，直接取这一对
        if let raw = http?.value(forHTTPHeaderField: "Set-Cookie"),
           let pair = EngineChatService.firstCookiePair(raw), !pair.isEmpty {
            cachedCookie = pair
            authedBase = base
            return
        }

        let code = http?.statusCode ?? -1
        throw EngineStateFailure("握手没拿到会话 cookie（引擎回了 HTTP \(code)），token 可能是旧的")
    }

    /// 手里只这一张
    private func cookieHeader(base: String) -> String { cachedCookie }

    // 单独取一帧工作区基线。不要在聊天的 WebSocket 上抢读 follow 或中断消息流。
    func archiveSnapshot(base: String, token: String) async throws -> Set<String> {
        try await authorize(base: base, token: token, force: false)
        guard var parts = URLComponents(string: Self.join(base, "/api/remote.mux")) else {
            throw EngineStateFailure("工作区连接地址无效")
        }
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        guard let url = parts.url else { throw EngineStateFailure("工作区连接地址无效") }
        var request = URLRequest(url: url)
        request.setValue(cookieHeader(base: base), forHTTPHeaderField: "Cookie")
        let socket = session.webSocketTask(with: request)
        let stream = UUID().uuidString
        let frame: [String: Any] = ["type": "open", "streamId": stream, "endpoint": "workspace/follow",
                                    "payload": ["args": [String: Any]()]]
        let data = try JSONSerialization.data(withJSONObject: frame)
        try Task.checkCancellation()
        socket.resume()
        let timeout = Task {
            try await Task.sleep(nanoseconds: 10_000_000_000)
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer {
            timeout.cancel()
            socket.cancel(with: .normalClosure, reason: nil)
        }
        return try await withTaskCancellationHandler {
            try await socket.send(.string(String(decoding: data, as: UTF8.self)))
            while true {
                try Task.checkCancellation()
                let bytes: Data
                switch try await socket.receive() {
                case .string(let text): bytes = Data(text.utf8)
                case .data(let data): bytes = data
                @unknown default: throw EngineStateFailure("工作区响应格式未知")
                }
                guard let envelope = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      envelope["streamId"] as? String == stream else { continue }
                guard envelope["type"] as? String == "item",
                      let item = envelope["value"] as? [String: Any], item["type"] as? String == "baseline",
                      let value = item["value"] as? [String: Any],
                      let ids = value["archivedSessionIds"] as? [String] else {
                    throw EngineStateFailure("workspace/follow 未返回归档集合")
                }
                return Set(ids)
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    // 原生桥的删除接口独立于 Typert。先问当前宿主，确认支持才提交一次，不重试写请求。
    func deleteSession(base: String, token: String, id: String) async throws {
        try await authorize(base: base, token: token, force: false)
        func send(_ path: String, body: Data? = nil) async throws -> [String: Any] {
            try Task.checkCancellation()
            guard let url = URL(string: Self.join(base, "/dsh-go/v1/sessions/" + path)) else {
                throw EngineStateFailure("删除地址无效")
            }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            req.setValue(cookieHeader(base: base), forHTTPHeaderField: "Cookie")
            if let body {
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = body
            }
            let (data, response) = try await session.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard status == 200, let value, value["error"] == nil else {
                let detail = value?["error"] as? [String: Any]
                switch detail?["code"] as? String {
                case "session-active": throw EngineStateFailure("会话仍有任务运行，请结束后再删除。")
                case "session-related": throw EngineStateFailure("会话关联了计划任务，请先处理这些任务。")
                case "writer-held": throw EngineStateFailure("会话正在写入，请稍后重试。")
                case "not-found": throw EngineStateFailure("引擎未找到此会话，请刷新列表。")
                case "unavailable": throw EngineStateFailure("当前引擎未启用安全删除。")
                default: throw EngineStateFailure("引擎未确认删除（HTTP \(status)），请刷新后核对。")
                }
            }
            return value
        }
        let capability = try await send("deletion")
        guard capability["supported"] as? Bool == true, capability["version"] as? Int == 1 else {
            throw EngineStateFailure("当前引擎不支持安全删除，已保留会话。")
        }
        let reply = try await send("delete", body: JSONSerialization.data(withJSONObject: ["sessionId": id]))
        guard reply["deleted"] as? Bool == true, reply["sessionId"] as? String == id else {
            throw EngineStateFailure("删除回执与会话不符，请刷新后核对。")
        }
    }

    // MARK: 一元调用

    private func post(base: String, endpoint: String, args: [String: Any]) async throws -> Reply {
        guard let url = URL(string: Self.join(base, "/api/\(endpoint)")) else {
            throw EngineStateFailure("引擎地址不是合法 URL：\(base)")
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
        // 引擎的信任栅栏：同 authority 的 Origin 放行，不带 Origin 也放行，
        // 跨站 Origin / sec-fetch-site: cross-site 会 403。所以干脆不带 ——
        // 自己加一个 Origin 反而可能因为拼接不一致被拒
        let cookie = cookieHeader(base: base)
        if !cookie.isEmpty {
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw EngineStateFailure("回包不是 HTTP 响应")
        }

        switch http.statusCode {
        case 200:
            break
        case 401:
            throw EngineStateFailure.unauthorized
        case 403:
            throw EngineStateFailure.http(403, "引擎拒了这个来源（Origin / sec-fetch-site）")
        case 404:
            throw EngineStateFailure.http(404, "引擎没有 \(endpoint) 这个接口")
        default:
            throw EngineStateFailure.http(http.statusCode,
                                          HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
        }

        let text = String(decoding: data, as: UTF8.self)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw EngineStateFailure("HTTP 200 但回包不是 JSON（前 120 字：\(Self.prefix(text))）")
        }
        guard let result = obj["result"] as? [String: Any] else {
            throw EngineStateFailure("回包里没有 result（收的可能是别的 rpcId 的帧）")
        }

        if let ok = result["ok"] as? Bool, ok {
            return Reply(value: result["value"] ?? [String: Any](), text: text)
        }

        // 失败也走 HTTP 200，错误藏在 result.error 里 —— 这里必须显式抛，
        // 不然调用方会以为拿到的是空列表
        let err = result["error"] as? [String: Any]
        let code = err?["code"] as? String ?? "unknown"
        let message = err?["message"] as? String ?? "引擎没接受这个调用"
        throw EngineStateFailure.remote(code: code, message: message)
    }

    private static func join(_ base: String, _ path: String) -> String {
        var trimmed = base
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed + path
    }

    private static func prefix(_ text: String) -> String {
        text.count <= 120 ? text : String(text.prefix(120))
    }
}

// MARK: - 错误

/// 镜像层的错误。每条都带中文说明 —— `lastError` 是直接往界面上摆的，
/// 默认的 "The operation couldn't be completed (Near.… error 3.)" 谁也读不懂
///
/// 不加 `private`：`EngineHistory` 要把同一批错误翻成"拉不到历史"那句话
enum EngineStateFailure: LocalizedError {

    case unauthorized
    case badEnvelope(String)
    case http(Int, String)
    case remote(code: String, message: String)
    case other(String)

    /// 方便写 `throw EngineStateFailure("……")`
    init(_ text: String) {
        self = .other(text)
    }

    var message: String {
        switch self {
        case .unauthorized:
            return "引擎不认这张 cookie（401），握手可能已经过期"
        case .badEnvelope(let why):
            return "回包不像 Typert 响应：\(why)"
        case .http(let code, let why):
            return "引擎回 HTTP \(code)：\(why)"
        case .remote(let code, let message):
            return "引擎拒绝了这次调用（\(code)）：\(message)"
        case .other(let text):
            return text
        }
    }

    var errorDescription: String? { message }
}

/// 拦住 `/connect` 那条 302 的跳转（跟过去是 404，Set-Cookie 只在 302 上）
private final class EngineStateRedirectBlocker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {

    static let shared = EngineStateRedirectBlocker()

    private override init() { super.init() }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
