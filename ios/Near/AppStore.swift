import SwiftUI
import Combine

/// 给 WebView 下的一条指令。每次带新 id，保证「同一句也会再发一次」
struct CharacterCommand: Equatable {
    var id = UUID()
    var js: String

    static func emotion(_ tag: String) -> CharacterCommand {
        CharacterCommand(js: "dshNear.emotion('\(tag)')")
    }
    static func state(_ key: String) -> CharacterCommand {
        CharacterCommand(js: "dshNear.state('\(key)')")
    }
    static func expression(_ name: String?) -> CharacterCommand {
        if let name = name {
            return CharacterCommand(js: "dshNear.expression('\(name)')")
        }
        return CharacterCommand(js: "dshNear.expression(null)")
    }
    static func motion(_ name: String) -> CharacterCommand {
        CharacterCommand(js: "dshNear.motion('\(name)')")
    }
    static func config(_ s: CharacterSettings) -> CharacterCommand {
        let parts = s.hideNose ? "['Part10','Part46']" : "[]"
        let js = """
        dshNear.setConfig({scale:\(Int(s.scale)),offsetY:\(Int(s.offsetY)),opacity:\(Int(s.opacity)),followFinger:\(s.followFinger),nativeGaze:true,idleAnim:\(s.idleAnim),hideParts:\(parts),faceCenter:\(String(format: "%.3f", s.faceCenter)),faceZoom:\(String(format: "%.2f", s.faceZoom))});
        """
        return CharacterCommand(js: js)
    }
}

final class AppStore: ObservableObject {

    /// 给 MCP 那层用的全局句柄（AI 要读这一屏的上下文、要切角色状态）。
    ///
    /// 这里是强引用：`AppStore` 全 App 只有一个（`RootView` 的 `@StateObject`），
    /// 它本来就该活到进程结束，弱引用反而会让 MCP 那边在视图重建的缝隙里
    /// 读到 nil 而误判「App 状态没就绪」
    static var shared: AppStore?
    // MARK: 导航
    @Published var faceMode: Bool = false          // true = 小形态（圆脸）
    @Published var showSessions: Bool = false

    // MARK: 聊天
    /// **界面上所有气泡的唯一来源**。只有 `EngineEventReducer` 往里写，
    /// 前端不再 append / replace 自己拼的消息（乐观更新那条例外，见 `optimistic`）
    @Published var items: [ChatItem] = []
    @Published var input: String = ""
    @Published var draftAttachments: [Attachment] = []
    @Published var showJobsSheet = false

    var hasExternalEntryDraft: Bool {
        !input.isEmpty || !draftAttachments.isEmpty || !pendingImages.isEmpty
    }
    /// 引擎正在跑（或正等人类回答）。**从 `EngineRunState` 推出来**，
    /// 不再靠前端 setState("incoming"/"thinking"/"writing") 自己猜
    @Published var busy: Bool = false
    /// 插话成功时闪一下的提示。为 nil 就不显示。
    /// 单独一个字段而不是塞进 `appendNotice`：插话成功是好事，
    /// 不该在消息流里留一条系统提示把对话打断
    @Published var steerNotice: String?
    private var steerNoticeTask: Task<Void, Never>?
    /// 给状态条用的短码：idle / running / waiting / fail。
    /// ChatView 判 `stateKey == "idle"` 决定要不要显示 `stateText`
    @Published var stateKey: String = "idle"
    @Published var stateText: String = "在呢"
    @Published var backgroundTasks: Int = 0
    /// 这一轮已经过了多久（秒）。**引擎口径**：从 `turn/start` 到最后一条事件，
    /// 引擎不发事件它就不动。`elapsedKnown == false` 时界面不该显示它
    @Published var elapsed: Int = 0
    /// 引擎有没有给得出时间。false = 没有 `time` 字段，别拿本地秒表冒充
    @Published var elapsedKnown: Bool = false
    @Published var isEmptySession: Bool = true

    /// 引擎这一轮到底在干什么。`busy` / `stateKey` 都由它映射出来 ——
    /// 这是「前端不许自己攒真相」在聊天页的落点
    @Published private(set) var runState: EngineRunState = .idle

    /// 引擎事件 → 气泡 + 运行态。历史翻页（`session/page`）和实时流
    /// （`session/observeEvent`）**共用这一个实例之外的同一个类**——
    /// 历史那边每次 `HistoryParser.parse` 新建一个，实时这边是这个长期实例。
    /// 两条路同一个解析器，结果必然一致
    private let reducer = EngineEventReducer()

    /// 「已经处理到哪个 seq」的加锁盒子，给 `session/wait` 兜底轮询当游标。
    ///
    /// 为什么要单独一个：`reducer.maxSeq` 只在主线程写（`ingest` 走
    /// `@MainActor`），而兜底轮询的游标闭包在后台任务上读 ——
    /// 裸读就是数据竞争。盒子是引用类型，两边都能安全碰
    private let seqCursor = SeqCursor()

    /// 上一刻引擎是不是在跑。用来判「这一轮刚结束」——
    /// 收工才报「办好了」，冷启动不报
    private var wasRunning = false
    /// 上次同步给灵动岛 / 桌面小组件的四元组（key|text|phase|session）——
    /// 没变就不再起 `Task { @MainActor in … }`（见 applyRunState）
    private var liveActivityLast = ""
    /// 这一轮她处在哪一段：想 → 跑工具 → 写回答。
    /// **由引擎事件推**，不是猜的：`assistant/attempt` 带 reasoning 就是"在想"，
    /// `tool/call` 就是"在跑命令"，只有正文 chunk 就是"在写"
    /// 这一轮她处在哪一段：想 → 跑工具 → 写回答。
    ///
    /// **由引擎事件推**（`applyEngineBatch` 里），不是猜的。
    /// 公开成 `@Published`：思考块要不要展开全靠它判 ——
    /// 「一开始写正文/调工具就折叠」这件事必须有东西能观察到，
    /// 以前它是个裸 private var，UI 想读读不到，只能另存一套状态，
    /// 那就是两套账打架的源头
    @Published private(set) var characterPhase = "thinking"
    /// 上一次真正推给角色的 phase。不记的话一直 "running" 时每批事件都会重推一遍
    private var pushedPhase = ""

    /// 乐观更新：已经画到屏幕上、但引擎还没回 `user/message` 的那几条。
    ///
    /// **键是我们自己发出去的那个 `requestId`**，不是文本。
    ///
    /// 为什么不能用文本：以前 `optimistic[text] = id`，连发两条一模一样的话
    /// （"嗯""好""继续"这种太常见了）第二句会把第一句的键顶掉。引擎随后把
    /// 第一句推回来，`removeValue(forKey:)` 拿到的是**第二句的 id**，于是删错
    /// 对象 —— 屏幕上第一句留着，引擎那条又追加进来，主人看到的就是
    /// **「发消息有几率把上句消息一起发出来，后端只有一条」**。
    ///
    /// 引擎会把 requestId 原样放回 `user/message` 的 `source.rpcId`，
    /// 所以这是一对一、不会撞的（`MessageSourceMap` 的 `user-rpc`）
    private var optimistic: [String: UUID] = [:]
    /// 没拿到 rpcId 时的兜底：按 (role, text) 排队。
    /// 只给「引擎没回 rpcId」的老记录用，新发出的都有 id
    private var optimisticLoose: [String: [UUID]] = [:]

    /// 还没刷进 `items` 的事件。见 `ingest(_:)` —— 攒 80ms 一起收口，
    /// 不然每个分片都全屏重绘一次，主线程会饱和
    private var pendingEvents: [EngineSessionEvent] = []
    private var flushScheduled = false

    // MARK: 会话
    /// **引擎的** sessionId（形如 `session-…`）。
    ///
    /// 空串 = 这一屏还没在引擎里开过会话。以前这里是个 `UUID()`，
    /// 于是 App 自己有一套 id、引擎有一套，两边永远对不上
    /// （置顶点了没反应、发消息灌进别的会话，全是这么来的）。
    /// 现在**只认引擎给的那个**，没有就是没有
    @Published var sessionId: String = ""
    /// 会话名。新建就叫「新会话」，长按能改
    @Published var sessionName: String = "新会话"

    /// 改名。空白就当没填，回落到「新会话」
    func renameSession(_ name: String) {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        sessionName = t.isEmpty ? "新会话" : t
        persistSession()
    }

    /// 开一个新的：会话 ID 清掉（等引擎在发第一条消息时给真的），消息清空
    func newSession() {
        resetEngineSession()
        sessionName = "新会话"
        input = ""
        // 上一条引擎会话的绑定必须摘掉，否则下一句话会灌进**上一条**引擎会话
        EngineChatService.shared.unbindEngineSession()
        persistSession()
    }

    /// 把"这一屏绑在哪条引擎会话上"整个清干净。
    ///
    /// `sessionId` 为空之后，`send()` 会让引擎 `session/create` 出一条新的 ——
    /// **id 由引擎给**，前端不再造
    private(set) var openingSession: Task<Void, Never>?
    private var siriRound: (id: String, ticket: Int)?
    private var activeRoundID: String?

    private(set) var sessionGeneration = 0

    private func invalidateSessionTasks() {
        stopContinuousVoice()
        clearVoiceQueue()
        sessionGeneration &+= 1
        openingSession?.cancel()
        openingSession = nil
        if let round = siriRound {
            AskBridge.shared.deliver("会话已切换，无法继续等待回复。", for: round.ticket)
        }
        siriRound = nil
        activeRoundID = nil
        // 切屏只退出本机读流，后台任务由引擎继续跑。旧的 80ms 批次不能带进新会话。
        streamTask?.cancel()
        streamTask = nil
        pendingEvents.removeAll(keepingCapacity: true)
        flushScheduled = false
        EngineChatService.shared.stopPollBackup()
        moodTimer?.cancel()
        steerNoticeTask?.cancel()
        steerNotice = nil
        cancelFailure = nil
        // **审批 / 提问卡片也要收掉**。
        // 它们属于上一条会话：留着不清，新的一屏既没有引擎会话可对，
        // 卡片自己又可能在渲染时读到空数组 —— 表现就是「点新会话直接闪退」
        approval = nil
        approvalNotice = nil
        userQuestion = nil
        userQuestionNotice = nil
        // 新一屏不是任何引擎会话的回放：历史状态全清掉，
        // 否则发了第一条消息之后还有人去翻上一屏的"更早消息"
        viewingEngineHistory = false
        historyLoading = false
        historyEpoch &+= 1
        historyUnknownTypes = []
        historyError = nil
        historyHasMore = false
        // 换屏或本地分叉时，工作区和两个会话投影都要撤下。
        applyWorkspaceFromEngine("")
        historyOldestSeq = nil
        let generation = sessionGeneration
        Task { @MainActor in
            guard generation == sessionGeneration else { return }
            EnginePresets.shared.noteSessionPreset("")
            await EnginePermission.shared.refreshSession("")
            self.refreshPermissionMode()
        }
    }

    private func resetEngineSession() {
        invalidateSessionTasks()
        items = []
        reducer.reset()
        seqCursor.reset()
        optimistic.removeAll()
        optimisticLoose.removeAll()
        sessionId = ""
        isEmptySession = true
        applyRunState(.idle, elapsedMs: nil)
    }

    /// 现在这屏存一份到磁盘。对话一变就调，别等退出才存——iOS 说杀就杀。
    ///
    /// **只存 `.local` 的**：引擎来的气泡（`.history`，含这一轮流式追加的正文）
    /// 已经是引擎那边的账本了，再抄一份到本地，等于把同一段对话存两处。
    /// 这个函数现在实际上只存得住**乐观条目**（发出去还没被引擎确认的那几条）
    /// 和会话名 —— 引擎那边确认之后，屏幕上就只剩引擎那份了
    func persistSession() {
        let localOnly = items.compactMap { item -> ChatMessage? in
            guard case .msg(let m) = item, m.origin == .local else { return nil }
            return m
        }
        guard !localOnly.isEmpty || sessionName != "新会话" else { return }
        var stored = StoredSession(id: sessionId,
                                   name: sessionName,
                                   updatedAt: Date())
        stored.messages = localOnly.map { m in
            StoredMessage(role: m.role == .me ? "me" : "her",
                          text: m.text,
                          thinking: m.thinking)
        }
        SessionStore.shared.save(stored)
    }

    /// 从磁盘捞一屏回来（**老的本地缓存路径**）。
    ///
    /// 冷启动不再走它（见 `init`）：引擎是唯一真相源，恢复一屏应该靠
    /// `openEngineSession` → `session/page`。这里只留给还读本地缓存的入口
    func openSession(_ stored: StoredSession) {
        resetEngineSession()
        EngineChatService.shared.unbindEngineSession()
        sessionId = stored.id
        sessionName = stored.name
        items = stored.messages.map { m in
            .msg(ChatMessage(role: m.role == "me" ? .me : .her,
                             text: m.text,
                             thinking: m.thinking))
        }
        isEmptySession = items.isEmpty
        applyRunState(.idle, elapsedMs: nil)
        persistSession()
    }

    // MARK: - 引擎会话历史（只读回放）
    //
    // 两层的关系（这一轮最容易踩的地方）：
    //   · 历史 = 从 `session/page` 一页页读回来的**只读回放**，标 `origin: .history`
    //   · 本地 = 这一轮正在发、正在流式追加的气泡，标 `origin: .local`
    // 两者共用 `items` 这一个数组（`ChatView` 只认它），但**只有"点开会话"和
    // "手动重试"才会整片替换**；流式过程中的追加、替换都不碰历史那一段。
    // 反过来的顺序也不允许：发送完成**不**去重拉历史整片覆盖，否则
    // 刚流出来的那一屏会被引擎还没落盘的内容冲掉

    /// 正在拉历史
    @Published private(set) var historyLoading = false
    /// 拉不到的原因（断开 / 引擎没跑 / 回包不对）。**不静默空白**
    @Published private(set) var historyError: String?
    /// 还有更早的消息可以往上游翻
    @Published private(set) var historyHasMore = false
    /// 本页最小 seq，往更早翻页时原样传回去
    @Published private(set) var historyOldestSeq: Int?
    /// 历史拉取的代数。**换屏（reset）时要能作废上一发。**
    ///
    /// 只靠 `sid == sessionId` 判不够：翻旧页还在飞的时候点开同一条会话
    /// 重拉第一页，两次的 `sid` 一样，先发的那个回来会覆盖后发的。
    /// 加一个自增代数，旧的那发一看 `myEpoch != historyEpoch` 就自己退场
    private var historyEpoch = 0
    /// 这一屏现在是不是"引擎里那条会话的回放"
    @Published private(set) var viewingEngineHistory = false

    /// 点会话列表里的一行：钉住引擎那条会话、把历史拉回来。
    ///
    /// 为什么不再走 `selectSession`（读 `SessionStore`）：引擎的 `session-…`
    /// 在 App 本地磁盘上没有对应文件，`load()` 返回 nil，点进去什么都不会发生 ——
    /// 这正是主人说的「前端和后端根本不搭」
    func openEngineSession(_ row: EngineSessionRow) {
        // 先清干净：上一条会话的 items / reducer / 乐观条目一个都不许留
        resetEngineSession()
        sessionId = row.id
        sessionName = row.displayTitle
        applyRunState(.idle, elapsedMs: nil)
        // 把「App 这一屏」和「引擎那条会话」绑上：不绑的话发送时会另建一条
        EngineChatService.shared.bindEngineSession(row.id, appSession: row.id)
        viewingEngineHistory = true
        showSessions = false

        // **必须标 `@MainActor`。**
        // `AppStore` 本身不是 actor，`Task { }` 不继承线程，只继承隔离 ——
        // 没标的话这一整块跑在 Swift 并发的协程池上，而 `loadHistoryPage`
        // 里 `items` / `historyOldestSeq` / `isEmptySession` 全是 `@Published`。
        // 那就是「后台线程写 @Published」：SwiftUI 就地在后台刷新，
        // 刷到 Live2D 的 `updateUIView` 去调 WebKit，WebKit 直接崩
        openingSession = Task { @MainActor in
            defer { if !Task.isCancelled { openingSession = nil } }
            guard !Task.isCancelled, sessionId == row.id else { return }
            await loadHistoryPage(reset: true)
            guard !Task.isCancelled, sessionId == row.id else { return }
            // 正文不依赖权限或预设，避免这几次 RPC 把正在生成的回答挡在后面。
            EngineChatService.shared.ensureFollowing()
            // 这一屏的权限档 / 工作目录：真值在会话投影里，不猜
            await EnginePermission.shared.refreshSession(row.id)
            guard !Task.isCancelled, sessionId == row.id else { return }
            await refreshPermissionMode()
            guard !Task.isCancelled, sessionId == row.id else { return }
            // 这条会话在跑哪个 preset（投影 `agentPreset`）
            await EnginePresets.shared.refreshSession(row.id)
            guard !Task.isCancelled, sessionId == row.id else { return }
            syncAgentPresetName()
            // **进这条会话要先把「在不在跑」对齐引擎。**
            //
            // 以前这一步没有：`busy` 完全靠本轮 `send()` / `turn/end` 那条线推。
            // 退出会话再点进来时那条线早断了，`resetEngineSession()` 又把 `busy`
            // 抹成 false —— 于是**后端在跑、界面一副闲着的样子**，
            // 而且永远不会自己好（要等下一片正文帧才可能亮）。
            //
            // 现在照着鱼袋 `RemoteSessionModel.busy` 那条链，进来就问一次引擎：
            // 列表里有就信它，没有就当场刷一次列表再判
            await restoreRunningState(row.id)
        }
    }

    /// 进会话时把「在不在跑」对齐引擎。
    ///
    /// **顺序有讲究，反过来会死锁。**
    ///
    /// 上一版我先判 running、拿不到就直接 return，`ensureFollowing()` 写在后面 ——
    /// 于是「拿不到 running 就不订阅，不订阅就更拿不到 running」，
    /// 后端在跑、前端一片静默，而且永远不会自己好。
    ///
    /// 现在照鱼袋 `SessionKeeper.acquire → resume() → start()`：
    /// **订阅无条件先开**，状态是订阅之后才对齐的。
    @MainActor
    func restoreRunningState(_ engineSessionId: String) async {
        guard !engineSessionId.isEmpty, sessionId == engineSessionId else { return }

        // 1. **先订阅。** 不看在不在跑 —— 快照和后续帧都走这条流
        EngineChatService.shared.ensureFollowing()

        // 2. **无条件重读一次列表，而且要 force。**
        //
        // 以前这里是 `if 列表里没有这条 { refreshSessions() }` —— 也就是
        // 「重进一个已有会话」永远不刷新，读的是内存里那份旧快照。
        //
        // 而 `refreshSessions()` 自己还有 `guard !loading else { return }`：
        // 进会话那一刻引擎刚推过 `api-session/status`（`noteEngineActivity`
        // 的 1.2 秒去抖），那次刷新正在飞 → 进会话这次**一个请求都没发**。
        // 两个条件叠在一起就是主人报的：
        //   **「会话在跑，重新进会话会直接显示已完成」**
        //
        // 现在：force 会等前一次跑完再自己问一次，绝不丢弃
        let state = EngineState.shared
        await state.refreshSessions(force: true)
        guard sessionId == engineSessionId else { return }   // 中途被切走了
        // **被取消的（比如回前台那趟被下次抖动顶掉）就别往下走了** ——
        // 取消后还去写 runState 等于把「回来对齐」这件事做了半截
        if Task.isCancelled { return }

        // 3. **只走 `applyRunState` 这一个写入口。**
        //
        // 上一版这里直接写 `busy = true`，而 `applyRunState` 是 `busy` 的
        // 真正来源 —— 随便一次 `applyRunState(.idle)` 就把它拨回去了，
        // 两个写入口互相打架。`turnId: -1` 表示「本轮 id 不知道，
        // 但引擎说在跑」，不比任何真实 turn
        if state.isRunning(sessionId: engineSessionId) {
            if !runState.isRunning { applyRunState(.running(turnId: -1), elapsedMs: nil) }
        } else if runState.isRunning {
            // 引擎说没在跑：把本地那个「在跑」的假象收掉，
            // 但**不清用时** —— 那是引擎给的最后一轮的值，清掉看着像丢数据
            applyRunState(.idle, elapsedMs: reducer.elapsedMs)
        }
    }

    /// 引擎当场推的「这条会话在不在跑」→ 界面。
    ///
    /// **这是 `busy` 的第二条真源**（第一条是本轮的 `turn/start` / `turn/end`）。
    ///
    /// 为什么需要它：`turn/end` 是会丢的（socket 半死、App 被杀、切后台）。
    /// 丢了之后 `busy` 就一直停在发送那一刻的 true，界面永远「在跑」；
    /// 反过来退出会话重进，`busy` 从 false 起，后端明明在跑却显示闲着。
    /// 两个方向的错都只有一个解法：**问引擎**。
    ///
    /// 只管当前这一屏那条会话，别的会话的判决不碰界面
    @MainActor
    func applyEngineRunning(sessionId sid: String, running: Bool) {
        guard !sid.isEmpty, sid == sessionId else { return }
        if running {
            // 走同一个写入口，别绕开 `applyRunState` 自己改 `busy`
            if !runState.isRunning { applyRunState(.running(turnId: -1), elapsedMs: nil) }
            EngineChatService.shared.ensureFollowing()
        } else if runState.isRunning {
            // 引擎说跑完了：不管本地怎么想，收工
            applyRunState(.idle, elapsedMs: reducer.elapsedMs)
        }
    }

    /// 这一页里引擎给了、但 reducer 没认出来的事件类型。
    /// 非空就说明引擎加了新东西，界面上少了内容 —— 调试面板能看见
    @Published private(set) var historyUnknownTypes: [String] = []

    /// 拉一页历史。
    ///
    /// - Parameter reset: true = 重新拉最新一页（整片替换）；false = 往更早翻一页（拼在前面）
    /// **必须标 `@MainActor`。**
    ///
    /// 光在外面套 `Task { @MainActor in }` 不够：SE-0338 规定 nonisolated 的
    /// `async` 函数从 actor 上下文调用时**不继承执行器**，`await` 一到就切到
    /// 全局并发池。那个 `Task` 只保证「进闭包时在主线程」，管不到这里。
    ///
    /// 而这个函数体里 `historyLoading` / `items` / `historyOldestSeq` /
    /// `historyHasMore` / `historyUnknownTypes` / `isEmptySession` / `historyError`
    /// 全是 `@Published` —— 在后台写它们，SwiftUI 就在后台就地刷新，
    /// 刷到 Live2D 的 `updateUIView` 去调 WebKit，进程直接没
    @MainActor
    func loadHistoryPage(reset: Bool = false) async {
        guard !Task.isCancelled, viewingEngineHistory else { return }
        // **reset 请求不许被这个闸门挡掉。**
        //
        // 原来这里是无条件 `guard !historyLoading else { return }`，
        // 而触发场景很常见：上滑翻旧页还在飞的时候，主人切去另一个会话、
        // 点开就要拉它的第一页 —— 那次 reset 请求直接返回，
        // 上一发回来又因 `sid != sessionId` 被丢掉，**新会话一页都没有**。
        //
        // 现在分两种：普通翻页（reset=false）才排队，reset 是「换屏」，
        // 优先级最高，放它进去（切屏比一页数据要紧）
        if !reset, historyLoading { return }
        // 已经到底了就别再打接口（除非是主动重试）
        if !reset, !historyHasMore { return }

        let sid = sessionId
        guard !sid.isEmpty else { return }
        let before = reset ? nil : historyOldestSeq

        // **换屏时先把老的那一发作废**：回来的结果会因为 `sid != sessionId`
        // 或 `epoch` 变了对不上而被丢掉，不会覆盖新一屏
        historyEpoch &+= 1
        let myEpoch = historyEpoch
        historyLoading = true
        if reset { historyError = nil }
        // 只有最新请求拥有加载标记。切会话单独复位，旧请求的 defer 不得关掉新请求的进度。
        defer { if myEpoch == historyEpoch { historyLoading = false } }

        do {
            let page = try await EngineHistory.shared.load(sessionId: sid,
                                                           beforeSeq: before,
                                                           limit: Self.historyPageSize)
            // 拉的过程中切到别的会话了、或者被更新的一发顶掉了：
            // 这份结果属于上一屏，扔掉
            guard !Task.isCancelled, sid == sessionId, myEpoch == historyEpoch else { return }

            // 换会话时 resetEngineSession 已清空旧账本。请求飞行期间 follow 可能
            // 先带回最新消息，不能在第一页回包时再清一次。
            let events = page.records.compactMap { EngineSessionEvent(record: $0) }
            if reset {
                reducer.rebuild(inserting: events)
                seqCursor.store(reducer.maxSeq)
            } else if !page.items.isEmpty {
                reducer.rebuild(inserting: events)
            } else if !events.isEmpty {
                // 只有轮次边界等事件的页，也参与重放。
                reducer.rebuild(inserting: events)
            }
            var timeline = reducer.items
            // 仍在等确认的本机输入不在日志中，翻页不能让它们消失。
            let pending = Set(optimistic.values).union(optimisticLoose.values.flatMap { $0 })
            for case .msg(let m) in items where pending.contains(m.id) {
                if !timeline.contains(where: { Self.sameOwnerMessage($0, m) }) {
                    timeline.append(.msg(m))
                }
            }
            items = timeline
            historyOldestSeq = page.oldestSeq ?? historyOldestSeq
            let advanced = page.oldestSeq.map { seq in before.map { seq < $0 } ?? true } ?? false
            historyHasMore = page.hasMore && advanced
            historyUnknownTypes = page.unknownTypes
            isEmptySession = items.isEmpty
            historyError = nil
        } catch {
            guard !Task.isCancelled, sid == sessionId, myEpoch == historyEpoch else { return }
            // 断线 / 引擎没跑 / 回包不对，都要在界面上说出来，并给一个重试
            historyError = HistoryFailure.describe(error)
        }
    }

    /// 断线之后那个「重试」按钮
    func retryHistory() {
        // 同上面的理由：不标 `@MainActor` 就是在协程池上改 `@Published`
        let generation = sessionGeneration
        Task { @MainActor in
            guard sessionGeneration == generation else { return }
            await loadHistoryPage(reset: true)
        }
    }

    /// 自动往更早翻页的节流闸。
    ///
    /// **为什么必须有这道闸。** ChatView 里挂着 `Color.clear.onAppear` 做
    /// 「一页不够铺满屏幕就再拉一页」的自动翻页。可 `historyLoading` 每次
    /// 翻转都会让 SwiftUI 重建那个触发视图 —— 于是 onAppear 立刻又进一次，
    /// 一页接一页，屏幕还停在同一屏上疯狂往后翻。
    /// 2026-12-10 那批崩溃（`Thread stack size exceeded due to excessive recursion`，
    /// 栈里是 `loadHistoryPage(reset:)` 连续 6 帧 + `ObservableObjectPublisher.send`）
    /// 就是这条自激链。
    ///
    /// 现在两次自动翻页之间至少隔 0.6 秒 —— 手滑翻得再快也够看一眼，机器不会打转。
    private var lastAutoOlderAt: Date = .distantPast

    /// 现在能不能自动往更早翻一页。顺便把节流时间戳往前推。
    @MainActor
    func takeAutoOlderSlot() -> Bool {
        let now = Date()
        guard now.timeIntervalSince(lastAutoOlderAt) >= 0.6 else { return false }
        lastAutoOlderAt = now
        return true
    }

    /// 当前这一屏最后一条消息的预览。
    ///
    /// 列表上那句摘要：**当前这屏直接读本地 `items`**，不等 `session/page` 那一趟。
    /// 两条理由：① 发完一条消息，列表上的预览立刻就该变（不用等网络回）；
    /// ② 摘要请求每条会话要回 ~70KB（实测），当前会话没必要再拉一次
    var lastMessagePreview: String? {
        guard !sessionId.isEmpty else { return nil }
        for item in items.reversed() {
            guard case .msg(let m) = item, !m.text.isEmpty else { continue }
            return String(m.text.replacingOccurrences(of: "\n", with: " ").prefix(60))
        }
        return nil
    }

    /// 一页多少条消息（引擎按**消息**算，不是按事件算）
    static let historyPageSize = 30

    // 会话列表这块**只有一份**：`EngineState.shared.sessions`（引擎的 `session/list`）。
    // 这里原来还有一套 `sessions: [Session]`（从本地磁盘读 StoredSession），
    // 跟引擎那份并排存在，同一件事两个账本 —— 已经删掉（连同造它的
    // `makeSessions` 和两个时间格式器）。视图要列表就读 `EngineState`

    /// 置顶 / 取消置顶。
    ///
    /// 键换成**引擎的 sessionId**（`PinStore`）：以前写 `SessionStore.setPinned(s.sid)`，
    /// 而列表行的 `sid` 是引擎的 `session-…`，本地磁盘上根本没有这个文件，
    /// `setPinned` 里 `guard let s = load(id)` 直接返回 —— 点了等于没点。
    /// 视图观察 `PinStore.shared`，写完会自己重排
    func togglePin(_ s: Session) {
        guard !s.sid.isEmpty else { return }
        PinStore.shared.toggle(s.sid)
        Haptics.select()
    }

    /// 点列表里那一行（**老的本地路径**）。
    ///
    /// 列表页现在走 `openEngineSession(_:)`，这个方法只留给还读本地缓存的入口
    func selectSession(_ s: Session) {
        guard let stored = SessionStore.shared.load(s.sid) else { return }
        openSession(stored)
    }

    /// 删掉一屏。
    ///
    /// 引擎没有「删会话」这条 RPC（`session` 命名空间里只有 create / cancel /
    /// fork / rename / events / page …，实测列了一遍），所以这里只能清**本地**：
    /// 磁盘缓存 + 置顶标记。引擎里那条还在，下次刷新列表它照样回来 ——
    /// 界面不要假装删掉了
    func deleteSession(_ s: Session) {
        SessionStore.shared.delete(s.sid)
        PinStore.shared.setPinned(s.sid, false)
        if s.sid == sessionId {
            newSession()
        }
        // 列表不用在这儿重排：`PinStore.pinned` 变了视图自己会刷，
        // 引擎那份列表（`EngineState.sessions`）本来就不受本地删除影响
    }
    // `sheetOpen` 删了。
    //
    // 它原来是「底部弹出面板开着的时候，常亮底栏要让位」的开关，但底栏早就交给
    // 系统的 `TabView` 了，
    // 这个值**全项目 0 处读、9 处只写** —— 每次面板开合都白推一次 `@Published`，
    // 让 ChatView 多重算一遍 body。留着是死状态
    /// 往下翻的时候把底栏和输入条收起来，往上翻再浮回来
    @Published var chromeHidden: Bool = false

    // MARK: 角色
    @Published var role: CharacterSettings = .default {
        didSet { schedulePersistRole() }
    }
    @Published var characterReady: Bool = false
    /// 对话走本机引擎还是走云端 API。单开一个 key，不塞进 CharacterSettings
    @Published var useLocalEngine: Bool = (UserDefaults.standard.object(forKey: "near.useLocalEngine") as? Bool) ?? false {
        didSet { UserDefaults.standard.set(useLocalEngine, forKey: "near.useLocalEngine") }
    }
    /// 角色整个显示/隐藏的开关。单开一个 key，不塞进 CharacterSettings ——
    /// 那个结构是 Codable 自动合成的，往里加字段的话，主人手机上已经存好的那
    /// 一份解不开，滑杆参数会全部掉回默认值
    @Published var showCharacter: Bool = (UserDefaults.standard.object(forKey: "near.showCharacter") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(showCharacter, forKey: "near.showCharacter") }
    }
    @Published var characterError: String? = nil
    @Published var command: CharacterCommand? = nil
    /// 从模型里读出来的可用动作 / 表情，调试指令拿它做匹配
    @Published var motions: [String] = []
    @Published var expressions: [String] = []
    /// 等着随下一条消息发出去的图片。以前图片只是往 prompt 里拼一句
    /// 「【图片：name】」——假的，图根本没发出去。现在真走 base64
    var pendingImages: [EngineChatService.EngineImage] = []

    // MARK: 会话 / 设置（全部来自引擎，前端不存一份）

    /// 权限档（引擎的 `permissionPresets/catalog` + 会话投影 `permissions.currentValue`）。
    /// 这一屏的"现在是哪一档"由 `EnginePermission` 管，`currentMode` 只是它的视图
    ///
    /// 视图给它赋值 = 主人换档 → 真的发命令回引擎（见 `pushPermissionPreset`）。
    /// 引擎回读之后再写回来（`applyingPermissionFromEngine` 挡住递归）
    @Published var currentMode: AgentMode = AgentMode.engineUnknown {
        didSet {
            guard !applyingPermissionFromEngine else { return }
            let picked = currentMode
            let id = sessionId
            Task { @MainActor in
                guard self.sessionId == id else { return }
                self.pushPermissionPreset(picked)
            }
        }
    }

    /// 正在把引擎给的值写回 `currentMode`（这时候不该再发命令） */
    private var applyingPermissionFromEngine = false

    /// 上下文用了多少（0…1）。
    ///
    /// **分子分母都来自引擎**（`contextPressure` 的 `projectedTokens` / `contextWindow`），
    /// 算不出来就是 nil —— 界面那边判 nil 就不显示，不拿本地字数估一个数糊上去。
    ///
    /// **不标 `@MainActor`，改成在主线程读一次再存。**
    ///
    /// 它要读的 `EnginePermission.shared.usage` 是 `@MainActor` 隔离的，
    /// 而非隔离上下文直接读是编译错。给属性标 `@MainActor` 也不行 ——
    /// `ChatView.body` 里那句 `if let frac = store.usageFraction` 会变成
    /// 「非隔离上下文读主 actor 属性」，同一个错换个地方。
    ///
    /// 所以：让 `EnginePermission` 在刷新投影时**把比例抄一份给这里**
    /// （`usagePercent`），界面只读这个非隔离的值
    var usageFraction: Double? {
        usagePercent
    }

    /// 上下文占用百分比（0…1）。**由 `EnginePermission` 在主线程算好写进来**，
    /// 这里只存不改 —— 存的是引擎真值算出来的比例，不是本地估的数
    @Published var usagePercent: Double?

    /// **用量明细（给聊天页那个胶囊用的）。**
    ///
    /// 以前只有 `usagePercent` 一个数、而且只在「正在跑」时挂在圆脸那行尾巴上 ——
    /// 停下来就看不见了。主人说「上下文显示放聊天页方便」，所以把整份
    /// `NearTokenUsage`（输入/输出/缓存/三块拆分/窗口）也抄一份到这儿，
    /// 聊天页随时能看
    @Published var usageDetail: NearTokenUsage = NearTokenUsage()

    // `pickedModeValue` 整块删了。
    //
    // 它原本是「主人选了就压过引擎回读」的本地覆盖层，持久化在
    // `texts["permission.picked"]`。本意是点完别被投影拨回去。
    //
    // **但这层覆盖把开关变成了单向的**：主人改主意想从「只读」换回
    // 「完全访问」，覆盖还挂在那儿压着，界面永远不动 —— 他点破的就是这个
    // （「我知道那个完全访问为啥改不了了，你绑定到加号里的调节了」）。
    //
    // 一个比引擎读数更强势的本地副本，等于这颗开关从此失效；
    // 也违反项目那条「引擎相关的值不许有本地副本」。现在只剩引擎这一个真源

    /// 引擎声明的 preset 清单（`agentPresets/list`）。
    ///
    /// 这才是主人说的「模式」：YAML 声明的一整套插件组合，引擎给几套就几套，
    /// 名字和说明都是它给的。跟上面的 `currentMode`（权限档，只有三档）
    /// **不是一回事**，以前挤在同一个 selector 里才看着不对
    @Published private(set) var agentPresets: [AgentPreset] = []
    /// 界面上显示的那个预设名
    @Published private(set) var agentPresetName: String = AgentPreset.unknown.name
    /// 当前 preset 的 id（`AgentPreset.id`）。列表里标「选中」用 ——
    /// 只比 name 不行：引擎给的名字可能重名，id 才是唯一标识
    @Published private(set) var agentPresetId: String = ""
    /// 预设清单读不到的原因。**镜像一份到 store** —— 视图不能直接读
    /// `EnginePresets.shared.lastError`（那是 @MainActor，View 的 body 不是）
    @Published private(set) var agentPresetError: String? = nil

    /// 把 preset 清单镜像进来（不参与对话，只给 selector 显示）
    ///
    /// **必须标 `@MainActor`。** `EnginePresets` 整个类是 `@MainActor` 隔离的，
    /// 它的 `$presets` / `$sessionId` / `$defaultId` 这些投影也只能在主 actor 上碰。
    /// `AppStore` 本身不是 actor，这个 func 默认是非隔离的 —— 从那儿读
    /// 会报 `main actor-isolated property '$presets' can not be referenced
    /// from a nonisolated context`（上一版就是这么编挂的）
    @MainActor
    private func bindAgentPresets() {
        let svc = EnginePresets.shared
        svc.$presets
            .receive(on: RunLoop.main)
            .sink { [weak self] list in
                Task { @MainActor in
                    self?.agentPresets = list
                    self?.syncAgentPresetName()
                }
            }
            .store(in: &engineSinks)
        svc.$wantedForNewSession
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.syncAgentPresetName() }
            }
            .store(in: &engineSinks)
        svc.$sessionId
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.syncAgentPresetName() }
            }
            .store(in: &engineSinks)
        svc.$defaultId
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.syncAgentPresetName() }
            }
            .store(in: &engineSinks)
        svc.$lastError
            .receive(on: RunLoop.main)
            .sink { [weak self] e in
                Task { @MainActor in
                    if self?.agentPresetError != e { self?.agentPresetError = e }
                }
            }
            .store(in: &engineSinks)
    }

    @MainActor
    private func syncAgentPresetName() {
        let cur = EnginePresets.shared.current
        if agentPresetName != cur.name { agentPresetName = cur.name }
        if agentPresetId != cur.id { agentPresetId = cur.id }
    }

    /// 选「下一个新会话用哪个 preset」。
    ///
    /// 引擎的 `agentPresets/select` 是按会话切的、而且会话开过就锁死，
    /// 所以这里只记住选择，等 `session/create` 那一下带进去
    @MainActor
    func chooseAgentPreset(_ id: String) {
        let err = EnginePresets.shared.choose(id)
        if let err { approvalNotice = err }
        syncAgentPresetName()
    }

    /// 工作区清单。引擎的 `workspace` 命名空间这一轮还没接（没验到对外 RPC），
    /// 所以**就是空的** —— 以前这里是 `Workspace.samples` 两条假数据
    @Published var workspaces: [Workspace] = []

    /// 当前工作目录。真值来自会话投影 `values.workingDirectory`（实测有这个字段），
    /// 没读到就空串 —— 界面上显示「默认工作区」，不要写「引擎没给」
    ///
    /// **`private(set)` + 两个入口，不用 `didSet` 往回退。**
    /// 原来那版是 `didSet` 里把值写回去、再顺手改 `workspaceNotice` ——
    /// 那等于在 `Published.send()` 的执行栈里再触发一次 send。Combine 的
    /// `ObservableObjectPublisher` 用的 `os_unfair_lock` 不可重入，主线程
    /// 就锁在自己身上（崩溃日志里那条 `os_unfair_lock_lock_slow` 就是它）
    @Published private(set) var currentWorkspace: String = ""

    /// 引擎投影写进来 —— 唯一合法的写入口
    func applyWorkspaceFromEngine(_ path: String) {
        if currentWorkspace != path { currentWorkspace = path }
    }

    /// 界面想切工作区。引擎没有这个接口，只能拒绝并说清楚 ——
    /// 不留一个「点了不发生」的开关
    func requestWorkspace(_ name: String) {
        guard name != currentWorkspace else { return }
        workspaceNotice = "引擎没提供切工作区的接口，这次选择没有发出去"
    }
    /// 上面那句说明
    @Published var workspaceNotice: String? = nil

    /// 当前模型的显示名。
    ///
    /// 真值链：引擎 `llm-deepseek.value.models` 里 `id` 对应的 `name`
    /// （例如 `deepseek-flash` → `DeepSeek-V4.1-Flash`），拿不到就退回 id 原文，
    /// 连 id 都没有就明说"引擎没给"。**不许写死一个模型名**
    @Published var modelTitle: String = "引擎没给"

    /// 从外面点「模型」「权限」这些，要真的落到那一页，不能总停在首页。
    /// 按 tab 分开存：两个 tab 共用一份的话，点完「模型」会把「角色」那页也重置掉，
    /// 切回角色 tab 看到的不是角色页
    @Published var settingsEntry: [AppTab: String] = [:]
    @Published var settingsNonce: [AppTab: Int] = [:]

    // 通用设置值。
    //
    // **这几个容器只装 App 自己的偏好**（引擎没有对应项的），不许往里塞引擎值 ——
    // 引擎有的一律走 `EngineSettings`（`settings/describe` → `settings/update`）。
    // 判据见 `near-交接.md`「设置项归谁管」：换个手机还该在的才归本地
    @Published var toggles: [String: Bool] = [:] { didSet { savePrefs() } }
    @Published var picks: [String: Int] = [:] { didSet { savePrefs() } }
    @Published var numbers: [String: Double] = [:] { didSet { savePrefs() } }
    @Published var texts: [String: String] = [:] { didSet { savePrefs() } }

    // MARK: 引擎通道 / 审批 / 调试
    /// 跟引擎的通道现在什么状态。断着的时候输入条要说出来，别装能发
    @Published var engineConnection: EngineChatService.ConnectionState = .offline
    @Published private(set) var engineConnectionIssue: String?

    /// 最近一次「中断没送出去」的原因。`nil` = 上一次送出去了。
    ///
    /// 中转自 `EngineChatService.lastCancelFailure`：ChatView 只观察 `AppStore`，
    /// 不中转的话界面上永远看不见 —— 那条失败就白记了
    @Published var cancelFailure: String?
    /// 引擎正在等一句话的确认。不回它，工具就永远卡在那儿
    @Published var approval: EngineChatService.Approval? = nil
    /// 审批怎么收场的（拒绝 / 超时 / 送不回去）。卡片收起之后要把原因说出来
    @Published var approvalNotice: String? = nil
    /// 审批回复正在发往引擎（按钮置灰防连点）
    @Published var approvalSending = false
    /// 没认出来的引擎事件，调试用。环形缓冲，最多 100 条
    @Published var unknownEvents: [EngineChatService.UnknownEvent] = []

    /// 引擎各类型分片到过几次。诊断「思考为什么不发」用（见 `EngineChatService.chunkCounts`）
    @Published var chunkCounts: [String: Int] = [:]

    /// 启动自检的失败项。**空数组 = 全过**。
    /// Release 也会跑（数据在 `Resources/fixtures`，打进包里了），
    /// 结果显示在「设置 → 引擎」，装上就能知道这版改对没改对
    @Published var selfCheckFailures: [String] = []
    /// 引擎在等一次提问的回答（`ask_user_question`）。不回它，引擎就永久卡着。
    /// **纯展示容器**：这里只镜像 `EngineChatService` 上的那一条，不参与 `items` / `busy`
    @Published var userQuestion: EngineChatService.UserQuestion? = nil
    /// 提问卡怎么收场的（撤回 / 超时 / 送不回去）
    @Published var userQuestionNotice: String? = nil

    private var streamTask: Task<Void, Never>?
    /// 收表情用的定时器。推完情绪自己回 neutral，别挂着不散
    private var moodTimer: Task<Void, Never>?
    private var engineSinks: Set<AnyCancellable> = []

    private let roleKey = "near.role.settings.v2"

    init() {
        AppStore.shared = self
        loadRole()
        loadPrefs()
        bindEngineChannel()
        faceMode = !role.fullBody
        // **冷启动不再从本地磁盘恢复一屏对话**。
        // 以前这里 `openSession(SessionStore.shared.all().first)`，把上次存的
        // 消息数组直接铺回 `items` —— 那是前端自己攒的第二本账。引擎是唯一真相源：
        // 要看上次那屏，走 `openEngineSession`（`session/page`）从引擎读。
        // `SessionStore` 还留着（会话名 / 置顶这类 App 偏好），但不再当消息来源
        bindEngineFacts()
        applyRunState(.idle, elapsedMs: nil)

        #if DEBUG
        // 事件 → 气泡的规则自检：拿隔离实例的真实 record 跑一遍，
        // 断言"8 条 record → 1 条主人说的气泡 + failed 状态 + 330ms"。
        // 数据在 Resources/fixtures/session-page-records.*.json
        EngineEventReducerSelfCheck.report()
        #endif
        // **Release 也跑**，结果摆到「设置 → 引擎」页。
        // 以前只在 DEBUG 跑，而主人装的是 Release 包 —— 自检等于没写，
        // 「改没改对」只能靠他自己在手机上试
        selfCheckFailures = EngineEventReducerSelfCheck.run() + NearVoiceConfig.selfCheck()
        Task { @MainActor [weak self] in
            let failures = EngineChatService.followSelfCheck()
            if !failures.isEmpty { self?.selfCheckFailures.append(contentsOf: failures) }
        }
    }

    /// 盯住引擎那几样"真值"，一变就刷新 App 上的显示。
    ///
    /// 为什么不一进页面读一次：引擎那边模型可以被网页端改掉 / 可以换一份
    /// settings 文档，读一次就定住的话 App 上显示的是旧值，看着像"前端自己记着"
    private func bindEngineFacts() {
        // `$loading` / `$presets` 这些投影是 `@MainActor` 隔离的
        // （`EngineSettings` / `EnginePermission` 本身都是 @MainActor），
        // 而 `init()` 不是。所以整段订阅的建立也得跳上主线程，
        // 不能在 init 里直接读那些 publisher
        Task { @MainActor [weak self] in self?.bindEngineFactsOnMain() }
    }

    @MainActor
    private func bindEngineFactsOnMain() {
        let settings = EngineSettings.shared
        // 模型名：`llm-deepseek.models` 里 id → name
        //
        // 每个 sink 都往 `Task { @MainActor in … }` 里跳一下：
        // `AppStore` 现在是 `@MainActor`（它整个就是 UI store），而 Combine 的
        // sink 闭包是非隔离的。`.receive(on: RunLoop.main)` 只保证"跑在主线程"，
        // 编译器不认它是 MainActor 上下文，所以得自己跳
        settings.$namespaces
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.refreshModelTitle() }
            }
            .store(in: &engineSinks)
        settings.$loading
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.refreshModelTitle() }
            }
            .store(in: &engineSinks)

        // 权限档：catalog（引擎有哪些档）+ 会话投影（这一屏现在是哪一档）
        EnginePermission.shared.$presets
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.refreshPermissionMode() }
            }
            .store(in: &engineSinks)
        EnginePermission.shared.$currentValue
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.refreshPermissionMode() }
            }
            .store(in: &engineSinks)

        // 工作目录：会话投影 `values.workingDirectory`
        EnginePermission.shared.$workingDirectory
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.applyWorkspaceFromEngine(EnginePermission.shared.workingDirectory ?? "")
                }
            }
            .store(in: &engineSinks)

        // 模式（agent preset）：引擎给几套就几套，名字全是它给的
        bindAgentPresets()

        refreshModelTitle()
        refreshPermissionMode()
        syncAgentPresetName()
    }

    /// 模型显示名。拿不到就明说，不编。
    /// 真值住在 `EngineSettings`（`@MainActor`），所以这里也得隔离 ——
    /// 调用点一律从 `Task { @MainActor in … }` 里进
    @MainActor
    func refreshModelTitle() {
        let settings = EngineSettings.shared
        let title: String
        if let entry = settings.currentModelEntry {
            title = entry.name
        } else if let id = settings.currentModelId, !id.isEmpty {
            // 清单里没有但引擎给了 id：显示原文，别翻译
            title = id
        } else {
            title = "引擎没给"
        }
        if modelTitle != title { modelTitle = title }
        // **模型清单也镜像一份到 store。**
        //
        // 视图（`ChatView` 的加号面板）不能直接读 `EngineSettings.shared` ——
        // 那是 `@MainActor` 隔离的，`View.body` 不是隔离上下文。
        // 设置页能读是因为它整个 `struct` 都标了 `@MainActor`
        let catalog = settings.modelCatalog
        if modelCatalog != catalog { modelCatalog = catalog }
        let catalogErr = settings.modelCatalogError
        if modelCatalogError != catalogErr { modelCatalogError = catalogErr }
        let cur = settings.currentModelId ?? ""
        if currentModelId != cur { currentModelId = cur }
        let prov = settings.currentProvider ?? ""
        if currentProvider != prov { currentProvider = prov }
        let eff = settings.currentReasoningEffort ?? ""
        if currentReasoningEffort != eff { currentReasoningEffort = eff }
    }

    /// 引擎现在用的思考程度（`agent-default-model.reasoningEffort`）。
    /// 空串 = 交给引擎自己挑
    @Published private(set) var currentReasoningEffort: String = ""

    /// 改思考程度：真发 `settings/update("agent-default-model", {"reasoningEffort": value})`
    @MainActor
    func setReasoningEffort(_ value: String) async {
        let error = await EngineSettings.shared.setReasoningEffort(value)
        if let error {
            approvalNotice = error
            return
        }
        approvalNotice = nil
        refreshModelTitle()
    }

    /// 引擎支持的模型清单（跨 provider，`EngineModelEntry.provider` 说明属于哪家）
    @Published private(set) var modelCatalog: [EngineModelEntry] = []
    /// **清单为什么是空的**（`session/modelCatalog` 失败原因）。
    ///
    /// 「引擎没模型」和「请求被拒」在界面上长得一样，但治的方向相反
    @Published private(set) var modelCatalogError: String?
    /// 引擎现在用的模型 id（`agent-default-model.model`）
    @Published private(set) var currentModelId: String = ""
    /// 引擎现在用的 provider（`agent-default-model.provider`）——
    /// 跟 `currentModelId` 配套，切换时必须一起改
    @Published private(set) var currentProvider: String = ""

    /// 切模型：真发 `settings/update("agent-default-model", {"provider":…, "model":…})`
    ///
    /// **provider 跟着一起写**，不然引擎会拿旧 provider 配新模型，
    /// 报 `pi-ai provider "a" has no configured model "…"`，新会话直接起不来
    @MainActor
    func selectModel(_ entry: EngineModelEntry) async {
        let error = await EngineSettings.shared.selectModel(entry)
        if let error {
            approvalNotice = error
            return
        }
        approvalNotice = nil
        // **写完重读清单，不靠回包猜。**
        //
        // `settings/update` 的 schema 里 `model` / `provider` 都是 `z.string()`，
        // **不校验这个模型存不存在**（实测：写 `no-such-model` 也回 ok:true）。
        // 所以「写成功」不等于「切成了一个能用的模型」——
        // 只有重读一次 catalog、看目标还在不在 `routableProviders` 里，才算真的切了
        await EngineSettings.shared.refresh()
        await EngineSettings.shared.refreshModelCatalog()
        refreshModelTitle()
    }

    /// **重拉模型清单。** 清单空了或者主人想刷新时点这个。
    ///
    /// 原来没有这个入口：清单只在引擎 `.running` 那一次拉
    /// （`AppStore.swift:1240`），失败就再也没有第二次机会
    @MainActor
    func reloadModelCatalog() async {
        await EngineSettings.shared.refreshModelCatalog()
        refreshModelTitle()
        if let why = EngineSettings.shared.modelCatalogError {
            approvalNotice = why
        } else if modelCatalog.isEmpty {
            approvalNotice = "清单拉到了，但引擎里一个可路由的模型都没有 —— 去引擎设置里配 provider 或 key"
        }
    }

    /// 当前权限档 → `currentMode`。
    ///
    /// 空会话读默认值，已有会话以投影为准。
    @MainActor
    func refreshPermissionMode() {
        let perm = EnginePermission.shared
        let target: AgentMode
        if sessionId.isEmpty {
            // **「探索未至之境」这页还没有引擎会话 —— 绝不能拿 `currentValue` 当它。**
            //
            // `currentValue` 是「这一屏那条会话」的投影。空会话页根本没有会话，
            // 那个值要么是空、要么还残留着**上一条**会话的档位。主人选完默认档
            // 回到这页，界面读的却是旧会话的「完全访问」—— 提了四遍就是这个。
            //
            // 这页显示「将来新会话会用哪一档」= 引擎的 `defaultPreset`。
            // 读不到就老实说「档位未读到」，不拿旧会话的值冒充
            let raw = perm.defaultPreset.isEmpty
                ? EngineSettings.shared.string("permission", "defaultPreset")
                : perm.defaultPreset
            guard let value = raw, !value.isEmpty else {
                let unknown = AgentMode.engineUnknown
                if currentMode.value != unknown.value {
                    applyingPermissionFromEngine = true
                    currentMode = unknown
                    applyingPermissionFromEngine = false
                }
                return
            }
            target = Self.mode(for: value, in: perm)
        } else {
            // 有会话：**引擎说哪一档就是哪一档。**
            //
            // 以前这里有一层 `pickedModeValue` 本地覆盖（主人点了就压过引擎），
            // 本意是「点完别被投影拨回去」。但主人点破了一件事：
            // **这层覆盖把开关变成了单向的** —— 他改主意想换回「完全访问」，
            // 覆盖还挂在那儿压着，界面永远不动。覆盖比读数更强势，
            // 就等于这颗开关从此失效。
            //
            // 现在没有覆盖层：读到什么显示什么，点了就发引擎，回来再读。
            // 这才是「引擎是唯一真相源」
            target = perm.mode
        }
        // 比较整个 value，不是 name —— name 是引擎给的英文 id，
        // 两个不同档偶尔会撞同一个 name，那样就永远不刷新了
        guard currentMode.value != target.value else { return }
        applyingPermissionFromEngine = true
        currentMode = target
        applyingPermissionFromEngine = false
    }

    /// 一个 value → 界面用的 `AgentMode`（名字查引擎 catalog，查不到就用原文）
    ///
    /// **必须标 `@MainActor`**：它读 `EnginePermission.presets`，那个属性是
    /// 主 actor 隔离的。`static` 不会自动继承外层类的隔离
    @MainActor
    private static func mode(for value: String, in perm: EnginePermission) -> AgentMode {
        let name = perm.presets.first(where: { $0.value == value })?.name ?? value
        return AgentMode.describe(value, name: name)
    }

    /// 点了权限档。
    ///
    /// `ChatView` 里 `store.currentMode = mode` 会走到这儿（didSet），
    /// 由它把命令发回引擎 —— 这就是"点了要发生"的那一半
    ///
    private var changingPermission = false

    @MainActor
    private func pushPermissionPreset(_ mode: AgentMode) {
        let permission = EnginePermission.shared
        let id = sessionId
        refreshPermissionMode()
        guard !changingPermission, !mode.value.isEmpty,
              permission.presets.contains(where: { $0.value == mode.value }) else { return }
        changingPermission = true
        Task { @MainActor in
            defer { changingPermission = false }
            guard self.sessionId == id else { return }
            if self.sessionId.isEmpty {
                let error = await permission.select(mode.value)
                await permission.refreshCatalog()
                guard sessionId.isEmpty else { return }
                approvalNotice = error
            } else {
                guard sessionId == id else { return }
                let result = await EngineChatService.shared.runCommand("/permission " + mode.value, forSession: id)
                guard sessionId == id else { return }
                await permission.refreshSession(id)
                guard sessionId == id else { return }
                if !result.ok {
                    approvalNotice = result.text
                } else if permission.currentValue != mode.value {
                    approvalNotice = "尚未确认权限变更，请刷新会话"
                }
            }
            refreshPermissionMode()
        }
    }

    // MARK: - 引擎通道

    /// 把 EngineChatService 那几样状态镜像过来，界面只认 store。
    /// 另外盯住引擎的 phase：起来了就把通道接上，停了就收干净
    private func bindEngineChannel() {
        let svc = EngineChatService.shared

        // **事件回调常驻，不跟轮次走。**
        //
        // 以前它只在 `send()` 里挂上、`finishRound()` 里摘掉 —— 那意味着一轮
        // 结束到下一轮开始之间，**没有任何人接引擎的正文帧**：`emitEngineEvent`
        // 里 `guard let sink` 直接 return，帧就这么没了。
        // 于是退出会话再点进来（走 `session/page` 重放）才看得到东西。
        //
        // 引擎是唯一真相源，它的推送不该因为"这一轮结束了"就断线。
        // 挂一次，活到进程结束
        svc.onEngineEvent = { [weak self] event in
            // 服务已在主线程核验绑定，直接入队，避免再排队时恰好切换了会话。
            self?.ingest(event)
        }
        svc.onTool = nil
        svc.onPromptAccepted = { [weak self] id in
            self?.finishVoice(id, status: "已收到")
        }
        // **引擎把会话 id 交上来时，先把 AppStore 这份补上，再起兜底轮询。**
        //
        // 以前 AppStore 的 `sessionId` 只有"点开历史会话"那条路会写，
        // 发第一条消息时它是空串 —— 于是兜底轮询拿空串去 `session/wait`，
        // 引擎回 `cannot encode an empty path segment`，每 1.5 秒刷一条
        svc.onSessionReady = { [weak self] sid, requestID in
            Task { @MainActor in
                guard let self, self.activeRoundID == requestID else { return }
                if self.sessionId != sid {
                    self.sessionId = sid
                    self.refreshLiveActivity()
                }
                self.startPollBackupIfReady()
            }
        }

        svc.$connection
            .receive(on: RunLoop.main)
            .sink { [weak self] s in
                Task { @MainActor in self?.engineConnection = s }
            }
            .store(in: &engineSinks)
        svc.$connectionIssue
            .receive(on: RunLoop.main)
            .sink { [weak self] issue in
                Task { @MainActor in self?.engineConnectionIssue = issue }
            }
            .store(in: &engineSinks)
        svc.$approval
            .receive(on: RunLoop.main)
            .sink { [weak self] a in
                Task { @MainActor in self?.approval = a }
            }
            .store(in: &engineSinks)
        svc.$approvalNotice
            .receive(on: RunLoop.main)
            .sink { [weak self] n in
                Task { @MainActor in self?.approvalNotice = n }
            }
            .store(in: &engineSinks)
        // 审批回复「正在发送」也要透上来：卡片按钮靠它置灰防连点
        svc.$approvalSending
            .receive(on: RunLoop.main)
            .sink { [weak self] s in
                Task { @MainActor in self?.approvalSending = s }
            }
            .store(in: &engineSinks)
        // 「停止没送出去」的原因也要透上来 —— ChatView 不是直接观察
        // `EngineChatService`（它只观察 `store`），所以这儿中转一次。
        // 不中转的话那个字段就只是躺着，界面上永远看不见
        svc.$lastCancelFailure
            .receive(on: RunLoop.main)
            .sink { [weak self] why in
                Task { @MainActor in self?.cancelFailure = why }
            }
            .store(in: &engineSinks)
        svc.$unknownEvents
            .receive(on: RunLoop.main)
            .sink { [weak self] e in
                Task { @MainActor in self?.unknownEvents = e }
            }
            .store(in: &engineSinks)
        svc.$chunkCounts
            .receive(on: RunLoop.main)
            .sink { [weak self] c in
                Task { @MainActor in self?.chunkCounts = c }
            }
            .store(in: &engineSinks)
        svc.$userQuestion
            .receive(on: RunLoop.main)
            .sink { [weak self] q in
                Task { @MainActor in self?.userQuestion = q }
            }
            .store(in: &engineSinks)
        svc.$userQuestionNotice
            .receive(on: RunLoop.main)
            .sink { [weak self] n in
                Task { @MainActor in self?.userQuestionNotice = n }
            }
            .store(in: &engineSinks)
        NearEngine.shared.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in
                Task { @MainActor in
                    guard phase == NearEngine.shared.phase else { return }
                    if phase == .running {
                        EngineChatService.shared.connect()
                        // 引擎起来了才是拉真值的时候：模型清单 + 权限档。
                        // 之前这两样都是写死的假数据，界线就在这儿
                        await EngineSettings.shared.refresh()
                        // **MCP 端点对账。**
                        //
                        // 引擎每次重启都会从 settings document 读回
                        // `mcp-manager.servers.near-local.url`；而 App 这边的
                        // listener 是在 `NearApp.init` 里就 start 的 —— 端口拿到
                        // 的那一刻引擎还没起来，`settings/describe` 也还没回来，
                        // 那次登记必然放弃。这里是**唯一"引擎确定活着、settings
                        // 确定读得到"的时刻**，必须补一次，否则整个生命周期
                        // 都不会再登记（模型看不见任何工具 —— 主人报的
                        // 「模型自己都不知道自己能调用」）
                        await NearMCPRegister.ensureRegistered()
                        await EnginePermission.shared.refreshCatalog()
                        // **权限档也自愈。** 引擎记的默认档可能是已经被删掉的
                        // 僵尸值 —— 它不报错，只是每次新建会话都回落。
                        // 对不上 catalog 就换成引擎清单里第一个
                        //
                        // **修完必须说一句。** 静默换档等于绕过主人改他的权限设置，
                        // 而且换的可能是更保守的档，他会以为「怎么突然变严格了」
                        if let healed = await EnginePermission.shared.healDefaultPresetIfUnknown() {
                            await EnginePermission.shared.refreshCatalog()
                            self?.approvalNotice =
                                "引擎里记的权限档已经不存在了，已换成引擎清单里的「\(healed.shortName)」"
                        }
                        // 模式清单也在这儿拉：引擎没起来就没有清单，
                        // selector 里该是「预设未读到」而不是几个假选项
                        await EnginePresets.shared.refreshList()
                        // **模型清单走 `session/modelCatalog`** ——
                        // 那是引擎自己说「哪些模型现在真能路由」的接口。
                        // 别自己从 settings 拼：命名空间名 ≠ 适配器注册名，
                        // 拼错了就是 `NO_ADAPTER`
                        await EngineSettings.shared.refreshModelCatalog()
                        self?.refreshModelTitle()
                        // **默认模型自愈。**
                        //
                        // 依据是 `session/modelCatalog` 的 `default`（引擎说它
                        // 现在用哪个 provider + model，那个一定路由得通）。
                        // 本地记的跟它不一样，就是本地错了。不写死任何名字
                        if let fixed = await EngineSettings.shared.healDefaultModelIfUnknown() {
                            self?.refreshModelTitle()
                            self?.approvalNotice =
                                "引擎的默认模型原来配错了，已经换成「\(fixed.name)」（\(fixed.provider)）"
                        }
                        self?.refreshPermissionMode()
                        self?.syncAgentPresetName()
                    } else if phase == .idle || phase == .error || phase == .notInstalled ||
                                phase == .stopping || phase == .starting {
                        EngineChatService.shared.disconnect()
                    }
                }
            }
            .store(in: &engineSinks)
    }

    /// 审批卡上的两个按钮。应答会真发回引擎（见 EngineChatService.answerApproval）
    func respondApproval(allow: Bool) {
        EngineChatService.shared.answerApproval(allow: allow)
    }

    /// 提问卡提交：整批答案一起送（见 EngineChatService.answerUserQuestions）
    func answerUserQuestion(_ answers: [EngineChatService.Answer]) {
        EngineChatService.shared.answerUserQuestions(answers)
    }

    /// 提问卡上的「撤回」：真的把 rejected 送回引擎，不是只把卡片收起来
    func dismissUserQuestion() {
        EngineChatService.shared.dismissUserQuestion()
    }

    /// 通道断着的时候给用户一个「再试一次」，别只能重启引擎
    func reconnectEngineChannel() {
        EngineChatService.shared.retryConnect()
    }

    // MARK: - 引擎事件 → 界面（`items` 的唯一写入口）

    /// 一条引擎事件进来。
    ///
    /// 历史是 `EngineHistory` → `HistoryParser` → 同一个 `EngineEventReducer`；
    /// 实时是 `EngineChatService.onEngineEvent` → 这里。**两条路一个解析器**，
    /// 结果必然一致（`seq` 去重负责重叠的部分）。
    ///
    /// 除了「历史整片替换」和「乐观更新」这两处，`items` 不许有别的写入口
    private func ingest(_ event: EngineSessionEvent) {
        // follow 的首屏比历史页更宽。旧记录由向上翻页加载，不能追加在最新一轮下方。
        // 断线缺口的补包走独立来源，仍交给 reducer 按 seq 去重。
        if event.source == .snapshot, let seq = event.seq, reducer.maxSeq > 0, seq <= reducer.maxSeq { return }
        // **攒一小会儿再刷**，不要来一个分片就改一次 `items`。
        //
        // 引擎吐正文是一秒几十片，每片都写一次 `@Published items` 的话，
        // SwiftUI 会跟着重绘几十次；而气泡里的 `RichText` 每次求值都要把整段
        // markdown 重新切块 + 重新解析一遍 —— 一条长回复就是几百轮，
        // 主线程直接饱和，表现就是「后端有消息、前端点什么都没反应」。
        //
        // 80ms 是折中：视觉上还是流式的，一帧内最多刷一次
        pendingEvents.append(event)
        // 开始帧不能和同批到达的结束帧一起吞掉。正文仍然合批刷新。
        if (event.type == "turn/start" || event.type == "turn/end"), event.source != .snapshot {
            flushEvents()
            return
        }
        guard !flushScheduled else { return }
        flushScheduled = true
        // 用 Task 睡，不用 `DispatchQueue.main.asyncAfter`：
        // 项目里的并发规范是「不用 GCD，只用 Swift concurrency」。
        // 80ms 之后在主线程收口，一帧内最多刷一次
        let generation = sessionGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard let self, self.sessionGeneration == generation else { return }
            self.flushScheduled = false
            self.flushEvents()
        }
    }

    private func flushEvents() {
        guard !pendingEvents.isEmpty else { return }
        let batch = pendingEvents
        pendingEvents.removeAll(keepingCapacity: true)
        applyEngineBatch(batch)
    }

    /// 一条 `assistant/attempt` 里有没有推理正文。
    ///
    /// 认三种形状：`reasoning-chunks`（批量）、`chunk` 里 `type=reasoning-delta`、
    /// 以及 `content` 里 `type=reasoning` 的 part —— 三种引擎版本都发过
    private static func hasReasoning(_ data: [String: Any]) -> Bool {
        if data["type"] as? String == "reasoning-chunks",
           let texts = data["texts"] as? [String], texts.contains(where: { !$0.isEmpty }) { return true }
        if let arr = data["reasoning-chunks"] as? [String], !arr.isEmpty { return true }
        if let chunk = data["chunk"] as? [String: Any],
           (chunk["type"] as? String) == "reasoning-delta" { return true }
        if let arr = data["reasoning-chunks"] as? [Any], !arr.isEmpty { return true }
        return false
    }

    /// 有没有正文分片。只看文本，不看工具调用
    private static func hasText(_ data: [String: Any]) -> Bool {
        if data["type"] as? String == "text-chunks",
           let texts = data["texts"] as? [String], texts.contains(where: { !$0.isEmpty }) { return true }
        if let chunk = data["chunk"] as? [String: Any],
           (chunk["type"] as? String) == "text-delta",
           let s = chunk["text"] as? String, !s.isEmpty { return true }
        if let arr = data["text-chunks"] as? [String], !arr.isEmpty { return true }
        if let arr = data["text-chunks"] as? [Any], !arr.isEmpty { return true }
        return false
    }

    /// 一批事件一次性收口：**只在最后写一次 `items`**
    private func applyEngineBatch(_ batch: [EngineSessionEvent]) {
        var collected: [ChatItem] = []
        var ended = false
        var state = runState
        var elapsedMs: Double?
        /// 这一批里最后一句压缩提示（一条就够，一批不该有两条压缩）
        var collectedNote: String?
        // 先攒在本地变量里，这一批收完只赋一次。`characterPhase` 现在是
        // `@Published`（思考块要观察它才知道该折了），一批里改十几次
        // 就是十几次 UI 重算
        var phase = characterPhase

        for event in batch {
            // **她正处在哪一段，就在这儿判。** 引擎事件是唯一真相：
            // 带 `reasoning` 的 chunk 是"在想"，`tool/call` 是"在跑命令"，
            // 只有 `text-delta` 是"在写字"。
            //
            // 放在主线程的这批里判 —— `ingest` 可能从后台回调进来，
            // 在那儿写 `characterPhase` 就和这里的读构成数据竞争
            switch event.type {
            case "tool/call", "tool/result":
                phase = "tool"
            case "assistant/attempt":
                // 实时帧同时带着先前的推理和正在增长的正文，正文优先。
                let stream = event.data["stream"] as? [[String: Any]] ?? []
                if Self.hasText(event.data) || stream.contains(where: Self.hasText) { phase = "writing" }
                else if Self.hasReasoning(event.data) || stream.contains(where: Self.hasReasoning) { phase = "thinking" }
            case "step/start":
                phase = "thinking"
            case "turn/start":
                phase = "thinking"
            default:
                break
            }

            let delta = reducer.feed(event)
            if event.type == "turn/end", delta.changed {
                let reason = event.data["reason"] as? [String: Any]
                ended = reason?["kind"] as? String == "completed"
                    && (event.source == .live || belongsToActiveRequest())
            }
            if !delta.upserts.isEmpty { collected.append(contentsOf: delta.upserts) }
            // **压缩要说一句。** 上下文被删了一截换成摘要 ——
            // 不吭声主人只会觉得「她怎么忘了我刚说过什么」。
            // 走 `approvalNotice`：`AppStore` 里没有自己的 toast 队列，
            // 这条跟「权限档自愈」「默认模型自愈」同一条通道
            if let note = delta.compactNote { collectedNote = note }
            state = delta.state
            if let ms = delta.elapsedMs { elapsedMs = ms }
        }

        if let note = collectedNote {
            approvalNotice = note
        }

        if !collected.isEmpty {
            var next = items
            for item in collected {
                Self.upsert(item, into: &next,
                            optimistic: &optimistic, loose: &optimisticLoose)
            }
            items = next          // 一次赋值 = 一次通知
        }
        // 这一批判出来的阶段，一次写进去
        if characterPhase != phase { characterPhase = phase }
        // 游标跟着 reducer 往前走：兜底轮询拿它要"这之后"的记录
        seqCursor.store(reducer.maxSeq)
        applyRunState(state, elapsedMs: elapsedMs)
        if ended, case .idle = state { deliverReply() }
        let empty = items.isEmpty
        if isEmptySession != empty { isEmptySession = empty }
    }

    private func applyEngineDelta(_ delta: EngineReduceDelta) {
        for item in delta.upserts { upsert(item) }
        applyRunState(delta.state, elapsedMs: delta.elapsedMs)
        let empty = items.isEmpty
        if isEmptySession != empty { isEmptySession = empty }
    }

    /// 批量版：在本地副本上改，不碰 `@Published`
    private static func upsert(_ item: ChatItem,
                                into list: inout [ChatItem],
                                optimistic: inout [String: UUID],
                                loose: inout [String: [UUID]]) {
        var item = item
        if case .msg(var m) = item, m.role == .me {
            if let pid = Self.takeOptimistic(for: m, from: &optimistic, loose: &loose),
               let i = list.firstIndex(where: { $0.id == pid }) {
                if case .msg(let old) = list[i], !old.images.isEmpty,
                   m.rpcId == old.rpcId || m.rpcId == nil {
                    if m.images.isEmpty || m.images.contains(where: { $0.isEmpty }) {
                        m.images = old.images
                        item = .msg(m)
                    }
                }
                list.remove(at: i)
            }
        }
        // **同一条主人消息只许有一条。** 三条路（历史 / follow 快照 / 兜底轮询）
        // 都会送同一条 `user/message` 进来，按 UUID 比是撞不上的
        if case .msg(let m) = item, m.role == .me,
           let i = list.firstIndex(where: { Self.sameOwnerMessage($0, m) }) {
            var kept = m
            if case .msg(let old) = list[i], !old.images.isEmpty,
               m.images.isEmpty || m.images.contains(where: { $0.isEmpty }) {
                kept.images = old.images
            }
            kept.id = list[i].id      // 保住旧 id：视图不重建、入场动画不弹第二下
            list[i] = .msg(kept)
            return
        }
        if let i = list.firstIndex(where: { $0.id == item.id }) {
            list[i] = item
        } else {
            list.append(item)
        }
    }

    /// 两个 `.me` 气泡是不是引擎日志里的同一条。
    ///
    /// 只看能**跨路径稳定**的东西：`engineId`（引擎给的消息 id）、`rpcId`
    /// （我们自己发出去的 requestId）、`engineSeq`（日志序号）。
    /// **绝不比文本** —— 连说两句「好」是两件事，比文本会把真的第二条吃掉。
    ///
    /// 为什么需要它：历史页、`session/follow` 快照、兜底轮询三条路都会把同一条
    /// `user/message` 送进来，而每条路自己 `UUID()` 造身份，靠 `id` 永远撞不上
    ///
    /// **顺序有讲究：先 id，再 rpcId，**最后**才看 seq。**
    /// `engineSeq` 只是「这条会话日志里的第几条」，**引擎重启 seq 会从 0 再来**，
    /// 而且换会话后老的 `.me` 可能还留在 `items` 里 —— 单靠 seq 相等就合并，
    /// 会把「上一条会话的第 8 条」和「这条会话的第 8 条」当成同一条，
    /// 直接吃掉了主人真发的一句话。所以 seq 只在两边**都没有** id 时才用，
    /// 而且要连着把 rpcId 也比过
    private static func sameOwnerMessage(_ existing: ChatItem, _ incoming: ChatMessage) -> Bool {
        guard case .msg(let old) = existing, old.role == .me else { return false }
        // ① 引擎给的消息 id 最硬：它跨路径、跨重启都稳定
        if let a = old.engineId, let b = incoming.engineId, !a.isEmpty, !b.isEmpty {
            return a == b
        }
        // ② 我们自己发的 requestId：同样是一对一的，但只在乐观条目那侧有
        if let a = old.rpcId, let b = incoming.rpcId, !a.isEmpty, !b.isEmpty {
            return a == b
        }
        // ③ 最后才退到 seq。**两边都得有 id 缺失才走这里** ——
        // 走到这一步说明至少一边没 id（老记录 / 别的来源），
        // 这时 seq 是唯一能用的线索
        if let a = old.engineSeq, let b = incoming.engineSeq { return a == b }
        return false
    }

    /// 从待确认表里摘掉「引擎刚推回来的这条」对应的本地气泡，返回它的 id。
    ///
    /// **先按 rpcId 找，找不到才退回按文本排队。** 两步顺序不能反：
    /// 按文本找会在同一天连说两句一样的话时配错对象（删了新的、留下旧的），
    /// 那正是「把上句一起发出来」的来源。
    ///
    /// **两本账都要清。** 走 rpcId 命中时，`loose` 里同 id 那份也得摘掉 ——
    /// 不摘的话队列会随会话越堆越长，而之后任何一条**没有 rpcId** 的 `.me`
    /// （历史老记录、别的客户端发的、`source` 缺 rpcId）`removeFirst()` 会拿到
    /// 一个早就删掉的 id：删除落空、reducer 那条被 append → 屏幕上两条一样的话。
    /// 我第一版就漏了这一句。
    private static func takeOptimistic(for m: ChatMessage,
                                       from map: inout [String: UUID],
                                       loose: inout [String: [UUID]]) -> UUID? {
        if let rid = m.rpcId, !rid.isEmpty, let pid = map.removeValue(forKey: rid) {
            // 把 loose 里这一条摘掉（它可能排在任何一个文本键下面）。
            // **先收键再改**：边遍历字典边删会撞上
            // 「Simultaneous accesses to ... but modification requires exclusive access」
            let hitKeys = loose.filter { $0.value.contains(pid) }.map { $0.key }
            for k in hitKeys {
                guard var left = loose[k] else { continue }
                left.removeAll { $0 == pid }
                if left.isEmpty { loose.removeValue(forKey: k) } else { loose[k] = left }
            }
            return pid
        }
        // 兜底：引擎没给 rpcId（老记录 / 别的来源）。按文本**先进先出**，
        // 这样连说两句一样的话时，先回来的配先发出的那条
        let key = Self.looseKey(m.text)
        if var queue = loose[key], !queue.isEmpty {
            let pid = queue.removeFirst()
            if queue.isEmpty { loose.removeValue(forKey: key) } else { loose[key] = queue }
            return pid
        }
        return nil
    }

    /// 兜底表的键。空文本（纯图片消息）单独归一组 —— 不然两张图会互相顶
    private static func looseKey(_ text: String) -> String {
        text.isEmpty ? "\u{0}image" : text
    }

    /// 登记一条「已经画上屏、等引擎确认」的气泡。
    ///
    /// 两本账都记：rpcId 那本精确、文本那本排队兜底
    private func registerOptimistic(_ m: ChatMessage) {
        if let rid = m.rpcId, !rid.isEmpty {
            optimistic[rid] = m.id
            if !m.images.isEmpty { SentPictures.store(m.images, request: rid) }
        }
        let key = Self.looseKey(m.text)
        optimisticLoose[key, default: []].append(m.id)
    }

    /// 撤销一条登记（插话失败、气泡要撤掉时用）。
    /// 两本账都得清 —— 只清一本，另一本会留个孤儿 id 在那儿
    private func forgetOptimistic(_ m: ChatMessage) {
        if let rid = m.rpcId, !rid.isEmpty {
            optimistic.removeValue(forKey: rid)
        }
        let key = Self.looseKey(m.text)
        if var queue = optimisticLoose[key] {
            queue.removeAll { $0 == m.id }
            if queue.isEmpty { optimisticLoose.removeValue(forKey: key) } else { optimisticLoose[key] = queue }
        }
    }

    /// 按 id 就地替换，没有就追加。
    ///
    /// 引擎的 `user/message` 回来时，把同一句话的**乐观条目**摘掉 ——
    /// 不摘就是界面上两条一模一样的话
    private func upsert(_ item: ChatItem) {
        if case .msg(let m) = item, m.role == .me {
            if let pid = Self.takeOptimistic(for: m, from: &optimistic, loose: &optimisticLoose),
               let i = items.firstIndex(where: { $0.id == pid }) {
                items.remove(at: i)
            }
        }
        // 同一条主人消息只许有一条（判据见 `sameOwnerMessage`）
        if case .msg(let m) = item, m.role == .me,
           let i = items.firstIndex(where: { Self.sameOwnerMessage($0, m) }) {
            var kept = m
            kept.id = items[i].id
            items[i] = .msg(kept)
            return
        }
        if let i = items.firstIndex(where: { $0.id == item.id }) {
            items[i] = item
        } else {
            items.append(item)
        }
    }

    /// 运行态 → `busy` / `stateKey` / `stateText` / `elapsed`。
    ///
    /// 全部判等再写：引擎一秒能推几十条分片，每个 `@Published` 都赋值的话
    /// 整页会跟着重算几十次
    // 锁屏只显示步骤和工具名，避免暴露指令、文件路径、消息和朗读原文。
    private var activityDetail: (String, String) {
        let step = reducer.taskStep.map { "第\($0)步 · " } ?? ""
        switch runState {
        case .running(let turn) where turn < 0:
            return ("正在分析请求", "analyzing")
        case .running:
            if let tool = reducer.taskTool, !tool.isEmpty {
                let command = ["bash", "shell", "exec", "exec_command", "run_command"].contains(tool.lowercased())
                return (step + "执行 " + String(tool.prefix(24)), command ? "command" : "tool")
            }
            return characterPhase == "writing" ? (step + "正在回复", "writing") : (step + "思考中", "thinking")
        case .waitingApproval: return (step + "等待确认", "approval")
        case .waitingQuestion: return (step + "等待回答", "question")
        case .failed: return (step + "执行失败", "failed")
        case .idle: return (step + (reducer.taskOutcome ?? "已结束"), "ended")
        }
    }

    /// 切后台前同步冲刷尚未派发的那一帧。不能等到后台才首次申请。
    @MainActor
    func refreshLiveActivity() {
        let (text, phase) = activityDetail
        NearLiveActivity.shared.sync(key: stateKey, text: text, phase: phase,
                                     sessionId: sessionId, name: sessionName)
        NearLiveActivity.shared.reconcile()
    }

    private func applyRunState(_ state: EngineRunState, elapsedMs: Double?) {
        // **进「等主人」那两种态时叫一声。**
        //
        // 只有「刚进去」那一下才发 —— `running → waitingApproval` 这个切换
        // 在一条流里可能来回好几次（审批完又跑、又审批），每次都发就是刷屏。
        // 判据是 `runState`（上一条）跟新状态比，变了才发。
        //
        // 审批和提问分两个方法两个 id：同 id 的本地通知会被后一条顶掉，
        // 那样「刚问了问题、又冒出一个审批」就只剩一条
        if state != runState {
            switch state {
            case .waitingApproval:
                let a = EngineChatService.shared.approval
                Notifier.shared.needsApproval(tool: a?.toolName, reason: a?.reason)
            case .waitingQuestion:
                let q = EngineChatService.shared.userQuestion
                let text = q?.items.first?.question ?? "有个问题要问你"
                Notifier.shared.hasQuestion(text: text)
            default:
                break
            }
        }

        runState = state

        let blocking = state.isRunning || state.blocksInput
        if busy != blocking {
            busy = blocking
            // 后台保活：有活在跑（或等审批）就开静音音频，跑完就停
            BackgroundKeeper.shared.setBusy(blocking)
        }

        let key: String
        let text: String
        switch state {
        case .idle:
            key = "idle"; text = "在呢"
        case .running:
            key = "running"; text = "引擎在跑…"
        case .waitingApproval:
            key = "waiting"; text = "等你确认"
        case .waitingQuestion:
            key = "waiting"; text = "等你回答"
        case .failed:
            key = "fail"; text = "没弄成"
        }
        let keyChanged = stateKey != key
        if keyChanged { stateKey = key }
        if stateText != text { stateText = text }

        // **用时一律照引擎给的时间来，不做本地秒表。**
        //
        // 主人原话：「别一直数秒按时间来」。
        //
        // 我前两轮加过本地秒表（`tickElapsed` / `tickBase`），两个毛病：
        //   ① `tickBase` 上一轮的值没清，新一条消息直接从 160 秒开始数
        //   ② 引擎只在**发事件**时带时间戳，本地自己每秒补 —— 那两个数
        //      各走各的，数字会来回抽
        //
        // 现在只做一件事：引擎说多少就多少。引擎这一批没给
        // （纯 usage 之类）就保持上一次的值，**不清零也不自己走**
        let stillGoing: Bool
        switch state {
        case .running, .waitingApproval, .waitingQuestion: stillGoing = true
        case .idle, .failed: stillGoing = false
        }
        if let ms = elapsedMs {
            elapsedKnown = true
            let seconds = Int(ms / 1000)
            if elapsed != seconds { elapsed = seconds }
        } else if !stillGoing {
            // 只有"这一轮已经不在跑"的时候才归零 —— 在跑的时候清零会让数字往回跳
            elapsedKnown = false
            if elapsed != 0 { elapsed = 0 }
        }

        // **灵动岛 / 桌面小组件跟着这一套走。** key / text / phase 都是上面算好的，
        // 那边只搬运不编状态（见 NearLiveActivity.swift）。
        // `applyRunState` 不是 @MainActor，而 ActivityKit / WidgetCenter 要在主线程碰
        // → 套一层 `Task { @MainActor in … }`；四元组没变就不起新任务（引擎分片一来就是几十次）
        let (progress, livePhase) = activityDetail
        let liveActivityKey = [key, progress, livePhase, sessionName, sessionId].joined(separator: "|")
        if liveActivityLast != liveActivityKey {
            liveActivityLast = liveActivityKey
            let ak = key, at = progress, ap = livePhase, asid = sessionId, anm = sessionName
            let generation = sessionGeneration
            Task { @MainActor in
                guard self.liveActivityLast == liveActivityKey, self.sessionGeneration == generation else { return }
                TaskPiP.shared.update(key: ak, title: anm, progress: at)
                NearLiveActivity.shared.sync(key: ak, text: at, phase: ap, sessionId: asid, name: anm)
            }
        }

        // 角色那侧跟运行态走（表情是本地偏好，但"现在在跑"这件事是引擎说的）。
        //
        // **状态要细分到「她在干什么」**，不能只有「在跑 / 没跑」两档 ——
        // 一眼看过去，思考、跑命令、写回答长得一模一样，那这个角色就只是个
        // 转圈动画。`live2d.js` 的 STATES 里每一档都有自己的头身角度、
        // 眼高、呼吸深浅和头发摆幅。
        //
        // 传给网页的 key 必须是它认识的那几个（见 `live2d.js` 的 STATES）：
        //   idle / thinking / tool / writing / success / fail
        //
        // **两件事都要判**：`key` 变了（在跑 ↔ 没跑），或者 `characterPhase` 变了
        // （思考 → 跑命令 → 写回答）。只判前者的话，一轮对话里她从「想」切到
        // 「跑命令」时状态键一直是 "running"，角色就永远摆着「正在想」那个姿势
        let phaseChanged = characterPhase != pushedPhase
        if keyChanged || (phaseChanged && key == "running") {
            // 这一轮是不是刚结束（从「在跑」落到「不跑」）—— 才报「办好了」
            let justFinished = wasRunning && !state.isRunning
            switch key {
            case "running":
                pump(.state(characterPhase))
                pushedPhase = characterPhase
            case "waiting":
                pump(.state("thinking"))
            case "fail":
                pump(.state("fail"))
            default:
                // 正常收工给一个「办好了」，让她有个收尾的表情；
                // 冷启动那次（没跑过任何东西）别报喜
                pump(.state(justFinished ? "success" : "idle"))
                // 回 idle 之后，下次再开跑时 phase 该重新算一遍
                pushedPhase = ""
            }
            wasRunning = state.isRunning
        }
    }

    // MARK: - 秒表

    /// **本地秒表已经整个删掉了。**
    ///
    /// 主人原话：「别一直数秒按时间来」。
    ///
    /// 原来那套（`tickTask` / `tickStart` / `tickBase`）有两个毛病：
    ///   ① `tickBase` 上一轮的值没清 —— 新发一条消息直接从 160 秒开始数
    ///   ② 它跟引擎的时间戳各走各的，数字来回抽
    ///
    /// 现在 `elapsed` 只有一处写入口：`applyRunState` 里照引擎给的
    /// `delta.elapsedMs` 落。引擎不给（纯 usage 那几条）就保持上一次的值

    // MARK: - 通用设置存盘

    private static let prefsKey = "near.prefs.v1"

    private struct Prefs: Codable {
        var toggles: [String: Bool] = [:]
        var picks: [String: Int] = [:]
        var numbers: [String: Double] = [:]
        var texts: [String: String] = [:]
    }

    private func loadPrefs() {
        guard let data = UserDefaults.standard.data(forKey: Self.prefsKey),
              let p = try? JSONDecoder().decode(Prefs.self, from: data) else { return }
        toggles = p.toggles
        picks = p.picks
        numbers = p.numbers
        texts = p.texts
    }

    private func savePrefs() {
        let p = Prefs(toggles: toggles, picks: picks, numbers: numbers, texts: texts)
        guard let data = try? JSONEncoder().encode(p) else { return }
        UserDefaults.standard.set(data, forKey: Self.prefsKey)
    }

    // MARK: - 新会话

    /// 删掉一条气泡（**只删本地显示**）。
    ///
    /// 引擎那边没有「删一条消息」的 RPC（`session` 命名空间实测只有
    /// create / cancel / fork / rename / page / events / prompt …），
    /// 所以删了只是这一屏不显示，下次点进这条会话它还会从 `session/page` 回来。
    /// 界面不要假装删掉了
    func deleteMessage(_ id: UUID) {
        items.removeAll { item in
            if case .msg(let m) = item { return m.id == id }
            return false
        }
        optimistic = optimistic.filter { entry in
            items.contains(where: { $0.id == entry.value })
        }
        // loose 表是「同一句话排队」的那份，删消息后要一起把孤儿摘掉
        optimisticLoose = optimisticLoose.compactMapValues { ids in
            let alive = ids.filter { id in items.contains(where: { $0.id == id }) }
            return alive.isEmpty ? nil : alive
        }
        isEmptySession = items.isEmpty
        persistSession()
    }

    func clearMessages() {
        items = []
        optimistic.removeAll()
        // **清空这一屏等于换了一条会话的账**：loose 那份也得跟着清，
        // 而且游标要归零 —— `reducer.reset()` 已经把 `seenSeqs` 抹掉了，
        // 引擎把同一批 user/message 再推一次时会被当新消息画出来（重复）。
        // 兜底轮询还带着旧的最大 seq，不进位就永远取不到记录
        optimisticLoose.removeAll()
        seqCursor.reset()
        reducer.reset()
        isEmptySession = true
        applyRunState(.idle, elapsedMs: nil)
    }

    /// 从这里分叉：把这条之前的上下文整段留下，后面的砍掉，当成一个新会话接着聊。
    ///
    /// **本地只做"这一屏显示什么"**：真正的分叉在引擎那边是 `session/fork`，
    /// 这一轮没接（未实测）。不收窄的话，下一句话会带着半截上下文进**原来那条**
    /// 引擎会话，看着像分叉其实没分
    func fork(from id: UUID) {
        guard let idx = items.firstIndex(where: {
            if case .msg(let m) = $0 { return m.id == id }
            return false
        }) else { return }

        invalidateSessionTasks()
        let keep = Array(items.prefix(through: idx))
        items = keep
        optimistic = optimistic.filter { entry in
            keep.contains(where: { $0.id == entry.value })
        }
        optimisticLoose = optimisticLoose.compactMapValues { ids in
            let alive = ids.filter { id in keep.contains(where: { $0.id == id }) }
            return alive.isEmpty ? nil : alive
        }
        isEmptySession = keep.isEmpty
        chromeHidden = false
        // 分叉出去就是一屏新的：引擎会话绑定摘掉，下一句话由引擎新开一条
        sessionId = ""
        EngineChatService.shared.unbindEngineSession()
        // **游标也要归零。** `fork` 之后那条会话由引擎新开、seq 从 0 起，
        // 兜底轮询带旧会话的最大 seq 当 `afterSeq` 会大于所有记录 ——
        // 一旦 socket 半死就彻底静默，一条记录也补不回来。
        // `resetEngineSession` 里是明确调了它的，这里漏了
        seqCursor.reset()
        reducer.reset()
        applyRunState(.idle, elapsedMs: nil)
    }

    func startNewSession() {
        // 走 newSession 那条路：会话 ID 清掉（等引擎给真的）、当前这屏先落盘
        persistSession()
        newSession()
        showSessions = false
    }

    // MARK: - 调试指令

    /// 调试指令的反馈。**不进对话**：这些是 App 自己的提示（"做了：自拍"），
    /// 不是引擎说的话。`ChatView` 想显示就显示，不显示也不影响任何状态
    @Published var debugNotice: String? = nil

    /// 测试用：输入「动作 自拍」「表情 脸红」「状态 思考」「情绪 shy」，她直接做，不花 token。
    ///
    /// **它只管角色演出**（动作 / 表情 / 情绪 / 隐藏部件都是 App 本地偏好），
    /// 不碰对话：
    ///   · 不往 `items` 里插气泡（那会变成"前端自己攒的对话内容"）
    ///   · 不改 `busy` / `stateKey`（运行态只由引擎事件决定）
    ///   · 不冒充引擎的指令解析 —— 引擎那边没有这套语法
    /// 所以它只 `pump` 角色指令 + 设一句 `debugNotice`，然后把这个输入吞掉
    private func handleDebugCommand(_ text: String) -> Bool {
        let parts = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            .map { String($0) }

        func notice(_ s: String) {
            debugNotice = s
        }

        guard let first = parts.first else { return false }

        // 口语化的词，直接给指令用
        let moodAlias: [String: String] = [
            "害羞": "shy", "脸红": "shy", "害臊": "shy",
            "开心": "happy", "高兴": "happy", "笑": "happy",
            "生气": "annoyed", "烦": "annoyed", "凶": "annoyed",
            "难过": "sad", "伤心": "sad", "哭": "sad",
            "困": "sleepy", "睡": "sleepy", "睡着": "sleepy",
            "惊讶": "surprised", "吃惊": "surprised",
            "想": "thinking", "思考": "thinking",
            "喜欢": "love", "爱": "love",
            "正常": "neutral", "默认": "neutral"
        ]

        if parts.count == 1 {
            if first == "动作" || first == "动作列表" || first == "列出动作" || first == "motionlist" {
                notice(motions.isEmpty ? "还没读到动作，等她加载完再说" :
                        "动作：\(motions.joined(separator: "、"))")
                return true
            }
            if first == "表情" || first == "表情列表" || first == "列出表情" || first == "exprlist" {
                notice(expressions.isEmpty ? "还没读到表情，等她加载完再说" :
                        "表情：\(expressions.joined(separator: "、"))")
                return true
            }
            if motions.contains(where: { $0.lowercased() == first.lowercased() }) {
                pump(.motion(first))
                notice("做了：\(first)")
                return true
            }
            if let hit = expressions.first(where: { $0 == first || $0.contains(first) }) {
                pump(.expression(hit))
                notice("表情：\(hit)")
                return true
            }
            if let tag = moodAlias[first] {
                pump(.emotion(tag))
                notice("\(first) → \(tag)")
                return true
            }
            return false
        }

        // `parts[1]` 必须给边界：只打「动作」两个字回车时，split 只切出
        // 一段，直接取 `[1]` 就是越界崩溃。这条以前就躺在热路径上
        let key = parts[0].lowercased()
        let value = parts.count > 1
            ? parts[1].trimmingCharacters(in: .whitespaces)
            : ""

        switch key {
        case "动作", "motion":
            pump(.motion(value))
            notice("做了：\(value)")
            return true
        case "表情", "expression", "expr":
            pump(.expression(value))
            notice("表情：\(value)")
            return true
        case "状态", "state":
            pump(.state(value))
            notice("状态：\(value)")
            return true
        case "情绪", "emotion":
            pump(.emotion(value))
            notice("情绪：\(value)")
            return true
        case "部件":
            // 「部件 关」把鼻子藏起来，「部件 开」露出来
            role.hideNose = (value == "关" || value == "关掉" || value == "hide")
            notice(role.hideNose ? "鼻子藏起来了" : "鼻子露出来了")
            return true
        default:
            return false
        }
    }

    // MARK: - 斜杠指令

    /// 输入以 `/` 开头就当引擎指令（`/compact` …）交给 `commands/execute`。
    ///
    /// 返回 true = 这条已经被当成指令吃掉了（输入框清空），false = 不是指令 / 不认识
    /// —— 不认识的就让它当普通消息发出去，引擎真要拒也轮不到我们猜
    private func runSlashCommand(_ text: String, siriTicket: Int? = nil) -> Bool {
        guard text.hasPrefix("/"), text.count > 1 else { return false }
        self.input = ""
        debugNotice = nil
        let sid = sessionId, generation = sessionGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            let r = await EngineChatService.shared.runCommand(text, forSession: sid)
            if let ticket = siriTicket { AskBridge.shared.deliver(r.text, for: ticket) }
            guard self.sessionGeneration == generation, self.sessionId == sid else { return }
            self.approvalNotice = r.ok ? "指令好了：\(r.text)" : "指令没成：\(r.text)"
        }
        return true
    }

    // MARK: - 发送

    /// **插话：一轮正跑着的时候，把这句话塞进当前这一轮。**
    ///
    /// 三条必须先想清的事：
    ///   1. **插话不是新消息。** 它进的是引擎那边的当前轮，本地照实画成一条
    ///      「我说的话」挂在轮中间，不新起一轮
    ///   2. **插不进去要退回。** 引擎刚收尾那一刻会回 `session/steer-unavailable` ——
    ///      那时这句话不该丢，气泡也要撤掉
    ///   3. **不碰 busy / runState。** 这一轮还在跑，插话不改变它的运行态；
    ///      乱改会让界面上「正在跑」的圆脸提前停。`busy` 只有 `applyRunState`
    ///      一个写入点
    ///
    /// **先画气泡是有账要还的**：引擎收到 steer 之后会把这条当成
    /// `user/message` 推回来，reducer 再画一条 `.me` —— 不登记就会重复。
    /// 登记走 rpcId（跟 `send()` 同一条规矩），不拿文本当键
    private func steerNow(siriTicket: Int? = nil, voiceText: String? = nil) {
        let generation = sessionGeneration
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)

        // **调试指令不进插话。** 动作 / 表情 / 状态 / 情绪只喂给角色，
        // 一轮在跑的时候说「表情 happy」也不该塞给模型，让它回一句"好的我笑了"
        if handleDebugCommand(text) { return }
        // 斜杠指令（`/compact` 等）不插话，走引擎指令通道
        if runSlashCommand(text) { return }

        guard !text.isEmpty || !pendingImages.isEmpty else { return }
        input = ""
        debugNotice = nil

        let outgoingPictures = pendingImages.compactMap { Data(base64Encoded: $0.base64) }
        let pictures = pendingImages
        pendingImages = []

        // 先画出来：按了发送，屏幕上必须立刻有反应，不能等引擎回话
        let reqId = EngineChatService.newRequestId()
        trackVoice(voiceText, id: reqId)
        let mine = ChatMessage(role: .me, text: text, images: outgoingPictures,
                               rpcId: reqId)
        registerOptimistic(mine)
        withAnimation(Motion.spring(response: 0.36, dampingFraction: 0.86)) {
            items.append(.msg(mine))
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            guard sessionGeneration == generation else { return }
            let why = await EngineChatService.shared.steer(text: text, images: pictures,
                                                           requestId: reqId)
            guard sessionGeneration == generation else { return }
            finishVoice(reqId, status: why == nil ? "已收到" : "插话未确认")
            guard let why else {
                // 进去了。给一句很轻的反馈 —— 主人得知道这句是插进去的，
                // 不是排到下一轮去了
                steerNotice = "插进去了"
                steerNoticeTask?.cancel()
                steerNoticeTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 1_600_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.2)) { self?.steerNotice = nil }
                }
                return
            }
            if let ticket = siriTicket {
                AskBridge.shared.deliver(why, for: ticket)
            }
            // **没插上：把刚画的那条撤掉。**
            //
            // 留着它比不留更糟 —— 屏幕上有一条"我说了"的气泡，可引擎根本没收，
            // 模型下一句不会理它。主人会以为她装没听见。
            // `roundKey(for:)` 是往回找最近一条 `.me`，删掉这条正好让这一轮
            // 的键回到上一条，轮次切分不受影响
            forgetOptimistic(mine)
            withAnimation(.easeOut(duration: 0.18)) {
                items.removeAll { item in
                    if case .msg(let m) = item { return m.id == mine.id }
                    return false
                }
            }
            appendNotice("插话没成：\(why)（这句没发出去，重新按发送就是新消息）")
            // 文字退回输入框，别让主人重打
            if input.isEmpty { input = text }
            if pendingImages.isEmpty { pendingImages = pictures }
        }
    }

    private func prepareSend(_ siriTicket: Int?, voiceText: String?) -> Bool {
        func reject(_ reason: String) {
            appendNotice(reason)
            if let voiceText { Notifier.shared.voice("引擎未连接，未发送", text: voiceText) }
            if let ticket = siriTicket {
                AskBridge.shared.deliver(reason, for: ticket)
            }
        }
        // 只走本机引擎。云端那条（ChatService）代码留着但不接 ——
        // 主人要的是真的 Harness：会话、工具、插件全在本机，不偷偷绕回云端。
        // 引擎没起来就老实说，别假装能聊
        guard EngineChatService.shared.isAvailable,
              NearEngine.shared.phase == .running else {
            reject("本机引擎没起来，主人。去「设置 → 引擎」点一下启动，等状态变绿再说话。")
            return false
        }

        // 引擎活着但通道断了（重连中 / 连接失败）：别假装能发。
        // 以前没有这一层，断线时点发送只会静默失败，看着像她不理人。
        //
        // **但断线时点发送，先给它一次自救机会。**
        // `scheduleReconnect` 最多试 5 次，打完就 `.offline` 且不再自启 ——
        // 而 `.offline.blocksSending` 为真，用户从此点发送只会看到一句灰提示，
        // 永远回不来。网络抖一下（尤其从后台回来）就踩上。
        // 现在：断着就顺手 `retryConnect()`，然后照实说「在重连，等两秒再发」，
        // 而不是让那句话烂在框里
        let link = EngineChatService.shared.connection
        if link.blocksSending {
            EngineChatService.shared.retryConnect()
            reject("通道断着（\(link.label)），正在重连。等两秒再发一次；一直不行就去「设置 → 引擎」看一眼。")
            return false
        }

        if busy, let ticket = siriTicket {
            guard let id = activeRoundID else {
                reject("目标会话正在运行，暂时无法接收快捷指令，请稍后重试。")
                return false
            }
            siriRound = (id, ticket)
        }
        return true
    }

    // 连发在同一个会话内逐句等 prompt 回执，不等整轮回复。第一句可能还在创建会话。
    private var voiceQueue: [(text: String, prepare: (() -> Void)?)] = []
    private var voicePending: (id: String, text: String)?

    @MainActor
    func startContinuousVoice(prepareFirst: (() -> Void)? = nil) {
        let ear = NearEar.shared
        guard !ear.isListening else { return }
        var prepare = prepareFirst
        ear.listenContinuous(onDone: { [weak self] text in
            guard let self else { return }
            let sentence = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sentence.isEmpty else { return }
            guard self.voiceQueue.count < 8 else {
                self.appendNotice("语音积压，未发送：\(sentence)")
                Notifier.shared.voice("队列已满，未发送", text: sentence)
                return
            }
            self.voiceQueue.append((sentence, prepare))
            prepare = nil
            self.sendNextVoice()
        })
        if ear.continuous {
            ear.onRecordingStopped = { VoiceActivity.end() }
            VoiceActivity.observeInput(ear, name: sessionName)
        }
    }

    func stopContinuousVoice() {
        if NearEar.shared.continuous { NearEar.shared.stop() }
    }

    private func sendNextVoice() {
        guard voicePending == nil, !voiceQueue.isEmpty else { return }
        let next = voiceQueue.removeFirst()
        // 只在同步提交时借用输入框，连着来的句子和打字草稿不能互相覆盖。
        let draft = input
        let pictures = pendingImages
        input = next.text
        pendingImages = []
        next.prepare?()
        send(siriTicket: nil, voiceText: next.text)
        if !draft.isEmpty { input = draft }
        if !pictures.isEmpty { pendingImages = pictures }
        if voicePending == nil { sendNextVoice() }
    }

    private func trackVoice(_ text: String?, id: String) {
        guard let text else { return }
        voicePending = (id, text)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let pending = self?.voicePending, pending.id == id else { return }
            Notifier.shared.voice("已识别，等待引擎确认", text: pending.text)
        }
    }

    private func finishVoice(_ id: String, status: String) {
        guard let pending = voicePending, pending.id == id else { return }
        voicePending = nil
        Notifier.shared.voice(status, text: pending.text)
        if status != "已收到" { NearLog.log("asr", status) }
        DispatchQueue.main.async { [weak self] in self?.sendNextVoice() }
    }

    private func clearVoiceQueue() {
        if let pending = voicePending { finishVoice(pending.id, status: "接收未确认") }
        for item in voiceQueue { Notifier.shared.voice("已取消，未发送", text: item.text) }
        voiceQueue.removeAll()
    }

    /// 发一条新消息（新起一轮）。
    ///
    /// **这里只发指令，不画正文**：
    ///   · 自己那句 → 先画一条乐观条目，引擎的 `user/message` 一到就顶掉
    ///   · 她的正文 → 全靠引擎的 `assistant/attempt` 事件，reducer 拼出来
    ///   · 忙不忙 → 全靠 `turn/start` / `turn/end`，前端不猜
    ///
    /// **忙的时候不走这儿，走 `steerNow()`** —— 见下面那条注释
    func send() { send(siriTicket: nil) }

    func send(siriTicket: Int?, voiceText: String? = nil) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)

        // **调试指令第一步就拦。**
        //
        // 必须在忙闲分叉之前：动作 / 表情 / 状态 / 情绪这些只喂给角色（本地演出），
        // 不进对话。以前它在 `busy` 分叉之后就晚了 —— 一轮在跑的时候说「表情 happy」
        // 会被当成插话发给模型，它还得回一句"好的我笑了"
        if handleDebugCommand(text) {
            if let voiceText { Notifier.shared.voice("本地指令", text: voiceText) }
            if let ticket = siriTicket { AskBridge.shared.deliver(debugNotice ?? "指令已处理。", for: ticket) }
            return
        }
        // **斜杠指令**（`/compact` 等）走引擎 commands/execute，不当成聊天发出去
        if runSlashCommand(text, siriTicket: siriTicket) {
            if let voiceText { Notifier.shared.voice("已识别斜杠指令", text: voiceText) }
            return
        }

        // 只发图、没打字也要能发出去。
        //
        // **`busy` 卡死时自动松开。** 真实踩到的：第一条跑完 `turn/end` 没上来，
        // `busy` 一直 true，第二条在这儿被 `!busy` **静默** return ——
        // 连消息气泡都不加，界面上「连正在跑都没有」，刷新才从
        // `session/page` 看到。这里判一下：busy 但引擎其实没在跑，就是卡住了
        if busy, !runState.isRunning, !runState.blocksInput {
            applyRunState(runState, elapsedMs: reducer.elapsedMs)
        }
        guard prepareSend(siriTicket, voiceText: voiceText) else { return }
        if busy, voiceText != nil || siriTicket != nil {
            steerNow(siriTicket: siriTicket, voiceText: voiceText)
            return
        }
        // **忙的时候不是「不能发」，是「插话」。**
        //
        // 以前这里是 `guard ... , !busy else { return }` —— 一轮在跑时按发送
        // 什么都不发生，输入框里的字也留在原地，看着像卡了。而引擎本来就支持
        // 把话塞进当前那一轮（`session/prompt` 的 `mode: "steer"`，
        // 见 `EngineChatService.steer` 里的实测依据），这条路一直空着没人走
        if busy {
            steerNow()
            return
        }
        guard !text.isEmpty || !pendingImages.isEmpty else { return }
        input = ""
        debugNotice = nil
        // **每发一条，用时清零。**
        //
        // 这就是「发条消息直接从 160 秒开始数」的原因：上一轮的用时
        // 没清，被当成了这一轮的起点。现在发消息那一刻就归零，
        // 之后只跟引擎给的值走
        elapsed = 0
        elapsedKnown = false

        // 发消息时把沉下去的底栏叫回来
        if chromeHidden { chromeHidden = false }

        isEmptySession = false
        // 发新消息这一刻，按「收起时机」把上一轮的工作步骤折起来。
        // 要在 append 之前调 —— `currentRoundKey` 取的是最后一条「我说的」，
        // 先把这句塞进去就变成折新一轮了
        collapseOnNewInputIfNeeded()
        // 图片在本地留一份，界面才画得出来。base64 就是原始字节
        let outgoingPictures = pendingImages.compactMap { Data(base64Encoded: $0.base64) }
        // **先造 requestId，再用它登记。** 引擎会把同一个 id 放回
        // `user/message` 的 `source.rpcId`，回来时靠它一对一配上 ——
        // 用文本当键会在连说两句一样的话时配错对象
        let reqId = EngineChatService.newRequestId()
        trackVoice(voiceText, id: reqId)
        let mine = ChatMessage(role: .me, text: text, images: outgoingPictures,
                               rpcId: reqId)
        registerOptimistic(mine)
        withAnimation(Motion.spring(response: 0.36, dampingFraction: 0.86)) {
            items.append(.msg(mine))
        }

        // 按发送那一刻先摆出「在跑」—— 引擎的 `turn/start` 可能晚到几十毫秒，
        // 不先摆着的话点发送到第一次有反应之间会空一拍。
        // **不在这里起本地秒表**：用时只跟引擎给的值走（见 `applyRunState`）
        applyRunState(.running(turnId: -1), elapsedMs: nil)
        let images = pendingImages
        pendingImages = []

        // 接收引擎事件：**这是正文和运行态的唯一来源**。
        // 回调已经在 `bindEngineChannel()` 里常驻挂上了，这里不再重复挂 ——
        // 每轮重挂一次会在收尾时留下"摘掉"的窗口，那段时间的帧全丢
        // （以前就是 send 里挂、finishRound 里摘，退出会话再进来才看得见东西）

        // **长轮询兜底，跟 WebSocket 并行跑。**
        //
        // **必须等引擎把 sessionId 交上来。** 真实踩到的坑：这里直接用
        // `sessionId` 起循环，而第一条消息之前它还是空串（真 id 由
        // `session/create` 回来才写进 AppStore）。空串送去 `session/wait`
        // 引擎当场回：
        //   remote("gateway/internal", "failed to observe session \"\": cannot encode an empty path segment")
        // 然后每 1.5 秒刷一条，把诊断页刷满，兜底一条记录也取不到。
        //
        // 所以等 AppStore 这边拿到 id 再起 —— 由 `startPollBackupIfReady()`
        // 在 sessionId 落定后调（见 `openSession` / `onSessionReady`）。
        // **必须跳主线程**：那个函数是 `@MainActor` 的，而 `send()` 不是
        // （上一版直接调，编译报 main actor-isolated ... in a synchronous nonisolated context）
        Task { @MainActor [weak self] in
            guard let self, self.activeRoundID == reqId else { return }
            self.startPollBackupIfReady()
        }

        // 这个 Task 必须挂到 streamTask 上，不然「停止」按钮只是把 busy 置 false，
        // for try await 还在跑 —— 用户看到的「已停」是假的
        activeRoundID = reqId
        if let ticket = siriTicket { siriRound = (reqId, ticket) }
        let destination = sessionId
        streamTask = Task { @MainActor in
            guard !Task.isCancelled, sessionId == destination, activeRoundID == reqId else { return }
            var lastWordPing = Date.distantPast
            do {
                let stream = EngineChatService.shared.stream(text: text,
                                                             appSession: Self.appSessionKey(sessionId),
                                                             images: images,
                                                             requestId: reqId)
                for try await piece in stream {
                    guard !Task.isCancelled, activeRoundID == reqId else { return }
                    // 正文不进这里 —— reducer 已经画好了。这里只借分片的节奏
                    // 让角色的嘴动起来（0.4 秒一次：每个 token 都喊太重）
                    if case .content = piece,
                       Date().timeIntervalSince(lastWordPing) > 0.4 {
                        lastWordPing = Date()
                        pump(CharacterCommand(js: "dshNear.word()"))
                    }
                }
            } catch {
                guard !Task.isCancelled, activeRoundID == reqId else { return }
                // **错误原文要一个字都别丢。**
                //
                // 以前这里只拼又拼一遍 code：`errorDescription` 里已经带着
                // `（code）` 了，后面再 `+= "（\(code)）"` 会变成
                // `Insufficient Balance（turn/error）（turn/error）`。
                // 更要紧的是以前引擎压根没把 `reason.failure.message` 交上来
                // （字段名找错了，见 `EngineChatService.failureFrom`），
                // 主人只看到「没认出来」，真实原因余额不足一个字没露
                let msg = (error as? EngineChatService.EngineChatError)?.errorDescription
                    ?? (error as? ChatService.ChatError)?.errorDescription
                    ?? error.localizedDescription
                let lower = msg.lowercased()
                if lower.contains("insufficient balance") || lower.contains("insufficient_quota") {
                    appendNotice("聊天模型余额或额度不足，请检查引擎当前模型的账户。原始错误：\(msg)")
                } else {
                    appendNotice("断了：\(msg)")
                }
                finishVoice(reqId, status: "发送未确认")
                if let round = siriRound, round.id == reqId {
                    AskBridge.shared.deliver(msg, for: round.ticket)
                }
            }

            guard !Task.isCancelled, activeRoundID == reqId else { return }
            await finishRound()
            guard !Task.isCancelled, activeRoundID == reqId else { return }

            // 末尾的情绪词给角色（气泡里不显示是 reducer 的事，这里只管表情）。
            //
            // **推完要自己收回来。** 以前推了就不管，那张脸一直挂着 ——
            // 下一轮要是没状态切换（`setState` 只在 `st.mood` 存在时才改表情），
            // 表情就一直停在上一轮那个。主人报的就是「不会回正」。
            // 现在 3 秒后无条件回 neutral，跟点她那个 `react._t` 是同一套节奏
            if let last = lastAssistantText(),
               let mood = Self.trailingMood(last) {
                pump(.emotion(mood))
                moodTimer?.cancel()
                moodTimer = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    guard !Task.isCancelled else { return }
                    self?.pump(.emotion("neutral"))
                }
            }

            // 只回复本轮接到的请求，旧轮次结束时不能抢走下一次 Siri 的回复。
            activeRoundID = nil
            if let round = siriRound, round.id == reqId {
                siriRound = nil
                let text = lastAssistantText() ?? ""
                let last = AskBridge.Reply(ticket: round.ticket, text: text.isEmpty ? "这轮没有收到回复。" : text)
                AskBridge.shared.deliver(last)
            }
        }
    }

    /// 一轮收尾：落盘、让列表跟着变、必要时推一条通知。
    ///
    /// **不摘事件回调。** 以前这里 `onEngineEvent = nil`，收尾到下一轮之间
    /// 引擎推来的正文帧没人接，直接扔了 —— 退出去再点进来（`session/page`
    /// 重放）才看得到东西。回调现在活到进程结束
    ///
    /// **也不立刻停兜底轮询。** 这条函数是 `for try await` 循环退出时调的，
    /// 而那条循环可能在 `turn/end` 之前就结束了（socket 半死就是这个形状）。
    /// 以前在这里 `stopPollBackup()`，等于把唯一能补正文的路一起掐了 ——
    /// 第二条消息「连正在跑都没有」就是这么来的。
    /// 兜底自己会认收工（见过 running 才停，见 `startPollBackup`），交给它
    ///
    /// **不改 `busy` / `stateKey`** —— 那两样由引擎的 `turn/end` 决定。
    /// 只有"引擎连不上、压根没推 `turn/end`"这种收尾才兜一下
    /// **同 `loadHistoryPage`，必须标 `@MainActor`。**
    /// 这条路径每轮对话都走：`applyRunState` 一次写五个 `@Published`、
    /// `persistSession` 在后台读 `items`（跟主线程写并发就是数据竞争）、
    /// `PinStore.prune` 还在后台改 `SessionsView` 观察着的那份集合
    @MainActor
    private func finishRound() async {
        // 流结束有时早于 80ms 的 UI 合批，先提交尾帧。
        flushEvents()
        // 引擎没给结局（断线 / 流异常退出）时别一直转圈
        if runState.isRunning { applyRunState(.idle, elapsedMs: reducer.elapsedMs) }

        // 按「工作步骤收起时机」把这一轮的工作步骤折起来。
        // 收的是**这一轮**：键取最后一条「我说的」消息 —— 一轮里它不变
        autoCollapseIfNeeded()

        persistSession()

        // 这一轮说完，列表上的时间 / 摘要得跟着变：
        //   ① 引擎的 `updatedAt` / `lastPromptAt` 变了 → 重拉一次列表
        //   ② 列表上那句预览不在 `session/list` 里（实测没有这个字段）→ 单独补这一条
        // 只在收尾时打这一次，不是每秒轮询
        let sid = sessionId
        // 列表刷新可能耗时数秒，不能阻塞 Siri 或在恢复后读取另一轮的消息。
        Task { @MainActor in
            await EngineState.shared.refreshSessions()
            await EngineState.shared.refreshSummaries(ids: [sid])
        }

        // 人不在看着屏幕的时候推一条。在看着就不推 —— 那叫打扰
        if case .failed = runState {
            Notifier.shared.failed("这轮没答完，进来看看")
        }
    }

    // 重连快照可能包含许多历史轮次。只允许补播本机正在等的那轮。
    private func belongsToActiveRequest() -> Bool {
        guard let activeRoundID else { return false }
        for case .msg(let message) in reducer.items.reversed() where message.role == .me {
            return message.rpcId == activeRoundID
        }
        return false
    }

    private var handledReply: UUID?

    private func deliverReply() {
        guard let message = lastAssistantMessage(), handledReply != message.id else { return }
        handledReply = message.id
        let foreground = AppVisibility.isForeground
        if !foreground {
            Notifier.shared.reply(session: sessionName, preview: message.text, id: message.id)
        }
        let key = foreground ? "tts.auto" : "tts.background"
        let enabled = UserDefaults.standard.object(forKey: "near." + key) as? Bool ?? !foreground
        if enabled { NearSpeaker.shared.say(message.text) }
    }

    private func lastAssistantText() -> String? { lastAssistantMessage()?.text }

    private func lastAssistantMessage() -> ChatMessage? {
        for item in items.reversed() {
            guard case .msg(let m) = item else { continue }
            if m.role == .me { return nil }
            if !m.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return m }
        }
        return nil
    }

    /// 正文末尾那一个情绪词（`happy` / `shy` …）。没有就 nil
    private static func trailingMood(_ text: String) -> String? {
        let moods: Set<String> = ["happy", "shy", "annoyed", "love", "sad",
                                  "sleepy", "thinking", "surprised"]
        let last = text.split(separator: "\n").last
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let word = last.lowercased()
        return moods.contains(word) ? word : nil
    }

    /// 会话 id 落定了才起兜底轮询。
    ///
    /// 谁调：`ingest`（引擎第一条事件带 `session` 信息）、`openEngineSession`
    /// （点开一条历史会话）、以及 `send()` 之后 `sessionId` 被 `ensureSession`
    /// 填上的那一刻。**空串绝不发出去** —— 引擎会用
    /// `cannot encode an empty path segment` 顶回来
    @MainActor
    private func startPollBackupIfReady() {
        guard !sessionId.isEmpty else { return }
        let svc = EngineChatService.shared
        guard svc.isAvailable else { return }
        let generation = sessionGeneration, round = activeRoundID
        svc.startPollBackup(sessionId: sessionId,
                            cursor: { [weak self] in self?.seqCursor.value },
                            onIdle: { [weak self] in
                                Task { @MainActor in
                                    guard let self, self.sessionGeneration == generation,
                                          self.activeRoundID == round else { return }
                                    if self.runState.isRunning {
                                        self.applyRunState(.idle, elapsedMs: self.reducer.elapsedMs)
                                    }
                                }
                            })
    }

    /// 引擎会话 → `EngineChatService` 里那张映射表的键。
    ///
    /// 还没开会话（`sessionId` 为空）时给一个固定的占位键：**前端不再为
    /// 这件事编一个 uuid**，真正的 id 由引擎 `session/create` 回来之后写进
    /// `sessionId`（见 `EngineChatService.ensureSession`）
    private static func appSessionKey(_ sessionId: String) -> String {
        sessionId.isEmpty ? "pending" : sessionId
    }

    /// App 自己的提示（"引擎没起来"这类），**不是引擎正文**。
    ///
    /// 标 `.local` 让 `ChatView` 能跟引擎来的气泡分开显示；不写进 reducer，
    /// 也不改运行态 —— 它只说明"这次没发出去"
    private func appendNotice(_ text: String) {
        withAnimation(Motion.spring(response: 0.36, dampingFraction: 0.86)) {
            items.append(.msg(ChatMessage(role: .her, text: text)))
        }
        isEmptySession = false
        persistSession()
    }

    func cancel() {
        clearVoiceQueue()
        if let round = siriRound {
            AskBridge.shared.deliver("本轮已停止。", for: round.ticket)
            siriRound = nil
        }
        activeRoundID = nil
        streamTask?.cancel()
        streamTask = nil
        // **不摘事件回调**：按了停止，引擎随后还会推 `turn/end(aborted)`
        // 和被打断的正文尾巴，摘掉的话这些全丢，界面停在半截
        //
        // **不提前停兜底轮询。** 原来这里就 `stopPollBackup()` 了 ——
        // 而按停止之后正是最需要它的时候：那一轮的尾巴（被打断前吐的字、
        // `turn/end(aborted)`）只能靠它补。停了就永远补不回来，
        // 界面看着像「停在半句」。收尾那条线自己会在 `turn/end` 之后停。
        //
        // 停止是**主人的动作**，不用等引擎回 `turn/end`：先把界面收回来，
        // 但**要确认引擎真收到**。原来 `interrupt()` 是 `_ = try?`，
        // 失败一个字都不留：界面显示已停，引擎还在跑工具改文件。
        applyRunState(.idle, elapsedMs: reducer.elapsedMs)
        // 被打断时那条还没吐字的空气泡留在列表里很难看，收掉
        if let last = items.last, case .msg(let m) = last,
           m.role == .her, m.text.isEmpty, m.thinking.isEmpty, m.replyFiles.isEmpty, m.images.isEmpty {
            items.removeLast()
        }
        // 发中断，失败要说出来
        let generation = sessionGeneration
        Task { @MainActor [weak self] in
            guard let self, self.sessionGeneration == generation, self.activeRoundID == nil else { return }
            if let why = await EngineChatService.shared.cancelTurn() {
                guard self.sessionGeneration == generation, self.activeRoundID == nil else { return }
                appendNotice("停止没送出去：\(why)。引擎那边可能还在跑，稍等一下再看。")
            }
        }
    }

    /// 往角色那头发一条指令
    func pump(_ cmd: CharacterCommand) {
        command = cmd
    }

    // MARK: - 角色

    func pushRoleConfig() {
        pump(.config(role))
    }

    func switchCharacter(_ id: CharacterID) {
        guard role.character != id else { return }
        role.character = id
        characterReady = false
        pump(.config(role))
    }

    func toggleFaceMode() {
        let next = !faceMode

        // **先把 `role` 整份算好，一次赋值。**
        // 原来是 `role.fullBody = …` 再 `role.scale = …`，`role` 是结构体，
        // 连写两次就是两次 `Published.send()`，每次都会让 SwiftUI 整页重算，
        // 而这一页里挂着两个 WebView —— `updateUIView` 跟着跑两趟、
        // 两次跨进程 `evaluateJavaScript`。切形态本来就慢，一半慢在这儿
        var r = role
        r.fullBody = !next
        // 捅一下角色大小：1% 肉眼看不出来，但会逼网页重跑一次取景。
        // 圆脸切过去那一下之所以停在错的取景上，就是因为切完没人重新算过。
        // 加减正好抵消；再夹一下范围，免得切几百次之后撞到 30 / 120 的边
        let delta: Double = next ? 1 : -1
        r.scale = min(300, max(10, r.scale + delta))
        role = r

        // 动画只裹这一次写入
        withAnimation(Motion.spring(response: 0.34, dampingFraction: 0.86)) {
            faceMode = next
        }
    }

    /// 设置页选「圆圈 / 全身」时走这里，两个状态永远一致
    func setFullBody(_ v: Bool) {
        withAnimation(Motion.spring(response: 0.34, dampingFraction: 0.86)) {
            role.fullBody = v
            faceMode = !v
        }
    }

    private func loadRole() {
        guard let data = UserDefaults.standard.data(forKey: roleKey),
              let decoded = try? JSONDecoder().decode(CharacterSettings.self, from: data) else {
            role = .default
            return
        }
        role = decoded

        // 老版本把这个开关默认打开，小鱼的脸（Part46 就是脸蛋）被它整块藏掉了。
        // 这里一次性关掉，只跑一次；之后主人自己在设置里改成什么就是什么
        let migrated = "near.hideNose.off.v1"
        if !UserDefaults.standard.bool(forKey: migrated) {
            UserDefaults.standard.set(true, forKey: migrated)
            role.hideNose = false
            persistRole()
        }
    }

    /// 防抖用：挂着的那次落盘
    private var persistRoleWork: DispatchWorkItem?

    private func persistRole() {
        guard let data = try? JSONEncoder().encode(role) else { return }
        UserDefaults.standard.set(data, forKey: roleKey)
    }

    /// 拖动滑杆时 role 每帧都变。原来 didSet 里直接落盘，等于一秒六十次 JSON 编码
    /// 加六十次 UserDefaults 写，手指跟着发涩。攒 300 毫秒再写一次，最后一帧的值不会丢
    private func schedulePersistRole() {
        persistRoleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.persistRole()
        }
        persistRoleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    // MARK: - 设置值（摆设页）

    func binding(toggle key: String, fallback: Bool) -> Binding<Bool> {
        Binding(
            // **通知开关走 `NearNotifyPrefs`（UserDefaults 直存）。**
            //
            // `Notifier` 在 `Task` 里跑、不是 `@MainActor`，读不了这个
            // `@Published` 字典。所以两边共享 UserDefaults ——
            // 开关写进去，`Notifier` 发之前读一遍
            //
            // **主题那两个（`glassOn` / `animOn`）同理**：`Motion.spring` 是
            // 全局函数、不在任何 actor 里，读不了这里的字典。
            // 所以把「谁能被非隔离代码读到」这件事统一成一条规矩：
            // **凡是非隔离代码要读的开关，都照 `near.<key>` 直写一份**
            get: { [weak self] in
                if key.hasPrefix("notify.") || key == "animOn" || key == "glassOn"
                    || key == "tts.enabled" || key == "tts.auto" || key == "tts.background" || key == "tts.lipSync"
                    || key == "statusBar" || key == "bg.always" {
                    let d = UserDefaults.standard
                    if d.object(forKey: "near." + key) == nil { return fallback }
                    return d.bool(forKey: "near." + key)
                }
                return self?.toggles[key] ?? fallback
            },
            set: { [weak self] v in
                if key.hasPrefix("notify.") {
                    NearNotifyPrefs.set(key, v)
                }
                if key == "animOn" || key == "glassOn" || key == "tts.enabled"
                    || key == "tts.auto" || key == "tts.background" || key == "tts.lipSync"
                    || key == "statusBar" || key == "bg.always" {
                    UserDefaults.standard.set(v, forKey: "near." + key)
                    if key == "tts.lipSync" { Live2DBridge.speech(false) }
                }
                self?.toggles[key] = v
            }
        )
    }

    func binding(pick key: String, fallback: Int) -> Binding<Int> {
        Binding(
            // **`tts.rate` 也照 `near.<key>` 直写一份**：`NearSpeaker.rate`
            // 不在 actor 里，读不了这里的 `picks` 字典
            get: { [weak self] in
                if key == "tts.rate" {
                    let d = UserDefaults.standard
                    if d.object(forKey: "near." + key) == nil { return fallback }
                    return d.integer(forKey: "near." + key)
                }
                return self?.picks[key] ?? fallback
            },
            set: { [weak self] v in
                if key == "tts.rate" {
                    UserDefaults.standard.set(v, forKey: "near." + key)
                }
                self?.picks[key] = v
            }
        )
    }

    // MARK: - 工作步骤展示（照 dsh 的三组）

    /// 展示详细程度。取值和 dsh 一样四档：
    ///   compact 简洁 · standard 标准 · detailed 详细 · verbose 完全展开
    /// 默认 `standard`（dsh 那边不选也是这个量级）
    var transcriptLevel: TranscriptLevel {
        TranscriptLevel(rawValue: picks["transcript.level"] ?? -1) ?? .standard
    }

    /// 收起时机。`completion` 回答结束后 / `nextInput` 下次有新消息时
    var collapseTiming: CollapseTiming {
        CollapseTiming(rawValue: picks["transcript.collapse"] ?? -1) ?? .completion
    }

    /// 收起后保留哪些回复。`all` 全部回复 / `final` 仅最终回答
    var foldedReplies: FoldedReplies {
        FoldedReplies(rawValue: picks["transcript.folded"] ?? -1) ?? .all
    }

    /// 一轮跑完时按「收起时机」决定要不要把工作步骤折起来
    func autoCollapseIfNeeded() {
        guard collapseTiming == .completion else { return }
        let key = currentRoundKey
        guard !key.isEmpty, !collapsedRounds.contains(key) else { return }
        collapsedRounds.insert(key)
    }

    /// 有新消息进来时按「收起时机」折上一次（只折，不推别的）
    func collapseOnNewInputIfNeeded() {
        guard collapseTiming == .nextInput else { return }
        // 发新消息这一刻，手上这一轮（上一轮）就该收起来了
        let key = currentRoundKey
        guard !key.isEmpty, !collapsedRounds.contains(key) else { return }
        collapsedRounds.insert(key)
    }

    /// 哪些轮的工作步骤被收起了。键是「轮次」，不是单条消息 ——
    /// 一轮里的工具、思考要一起折
    @Published var collapsedRounds: Set<String> = []

    /// 这一轮叫什么。用最后一条消息的 id 顶 ——
    /// 一轮里最后那条会换（流式追加），所以不能拿它当稳定键
    var currentRoundKey: String {
        // 取最后一条**我自己发的**消息：它一轮里不会变
        for item in items.reversed() {
            if case .msg(let m) = item, m.role == .me { return m.id.uuidString }
        }
        return ""
    }

    /// 某个条目属于哪一轮。往回找最近一条「我说的」消息 ——
    /// 它和工具组在同一轮里，所以拿它的 id 当这一轮的键
    func roundKey(for itemID: UUID) -> String {
        guard let at = items.firstIndex(where: { $0.id == itemID }) else { return "" }
        for item in items[0...at].reversed() {
            if case .msg(let m) = item, m.role == .me { return m.id.uuidString }
        }
        return ""
    }
}

// MARK: - 工作步骤的三组取值（名字和顺序照 dsh）

/// 展示详细程度（`settings.transcript.*`）
enum TranscriptLevel: Int, CaseIterable, Identifiable {
    case compact = 0
    case standard = 1
    case detailed = 2
    case verbose = 3

    var id: Int { rawValue }

    /// 引擎/文案照 dsh 的 `settings.transcript.*`
    var title: String {
        switch self {
        case .compact: return "简洁"
        case .standard: return "标准"
        case .detailed: return "详细"
        case .verbose: return "完全展开"
        }
    }

    /// 界面上该显示多少：工具行、参数、结果三层各自开不开
    var showsToolLines: Bool { self != .compact }
    var showsArguments: Bool { self == .detailed || self == .verbose }
    var showsResult: Bool { self == .verbose }
    var showsThinking: Bool { self != .compact }
}

/// 收起时机（`settings.collapse.*`）
enum CollapseTiming: Int, CaseIterable, Identifiable {
    case completion = 0
    case nextInput = 1

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .completion: return "回答结束后"
        case .nextInput: return "下次有新消息时"
        }
    }
}

/// 收起后保留哪些回复（`settings.foldedReplies.*`）
enum FoldedReplies: Int, CaseIterable, Identifiable {
    case all = 0
    case final = 1

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .all: return "全部回复"
        case .final: return "仅最终回答"
        }
    }
}
