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
    // MARK: 导航
    @Published var faceMode: Bool = false          // true = 小形态（圆脸）
    @Published var showSessions: Bool = false

    // MARK: 聊天
    @Published var items: [ChatItem] = []
    @Published var input: String = ""
    @Published var busy: Bool = false
    @Published var stateKey: String = "idle"
    @Published var stateText: String = "在呢"
    @Published var backgroundTasks: Int = 0
    @Published var elapsed: Int = 0
    @Published var isEmptySession: Bool = true

    // MARK: 会话
    /// 会话的稳定 ID，复制出去能对上引擎那边
    @Published var sessionId: String = UUID().uuidString
    /// 会话名。新建就叫「新会话」，长按能改
    @Published var sessionName: String = "新会话"

    /// 改名。空白就当没填，回落到「新会话」
    func renameSession(_ name: String) {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        sessionName = t.isEmpty ? "新会话" : t
        persistSession()
    }

    /// 开一个新的：会话 ID 换掉，消息清空
    func newSession() {
        items = []
        history = []
        sessionId = UUID().uuidString
        sessionName = "新会话"
        isEmptySession = true
        input = ""
        // 上一条引擎会话的绑定必须摘掉，否则下一句话会灌进**上一条**引擎会话
        EngineChatService.shared.unbindEngineSession()
        // 新一屏不是任何引擎会话的回放：历史状态全清掉，
        // 否则发了第一条消息之后还有人去翻上一屏的"更早消息"
        viewingEngineHistory = false
        historyLoading = false
        historyError = nil
        historyHasMore = false
        historyOldestSeq = nil
        persistSession()
    }

    /// 现在这屏存一份到磁盘。对话一变就调，别等退出才存——iOS 说杀就杀。
    ///
    /// **只存 `.local` 的**：从引擎读回来的历史已经是引擎那边的账本了，
    /// 再抄一份到本地，等于把同一段对话存两处 —— 哪天引擎那边多了一句，
    /// 本地这份就是旧的，打开时到底显示哪份又得再争一次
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

    /// 从磁盘捞一屏回来
    func openSession(_ stored: StoredSession) {
        sessionId = stored.id
        sessionName = stored.name
        items = stored.messages.map { m in
            .msg(ChatMessage(role: m.role == "me" ? .me : .her,
                             text: m.text,
                             thinking: m.thinking))
        }
        history = stored.messages.map {
            ["role": $0.role == "me" ? "user" : "assistant", "content": $0.text]
        }
        isEmptySession = items.isEmpty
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
    /// 这一屏现在是不是"引擎里那条会话的回放"
    @Published private(set) var viewingEngineHistory = false

    /// 点会话列表里的一行：钉住引擎那条会话、把历史拉回来。
    ///
    /// 为什么不再走 `selectSession`（读 `SessionStore`）：引擎的 `session-…`
    /// 在 App 本地磁盘上没有对应文件，`load()` 返回 nil，点进去什么都不会发生 ——
    /// 这正是主人说的「前端和后端根本不搭」
    func openEngineSession(_ row: EngineSessionRow) {
        sessionId = row.id
        sessionName = row.displayTitle
        // 把「App 这一屏」和「引擎那条会话」绑上：不绑的话发送时会另建一条
        EngineChatService.shared.bindEngineSession(row.id, appSession: row.id)

        items = []
        history = []
        isEmptySession = true
        historyHasMore = false
        historyOldestSeq = nil
        historyError = nil
        viewingEngineHistory = true
        showSessions = false

        Task { await loadHistoryPage(reset: true) }
    }

    /// 拉一页历史。
    ///
    /// - Parameter reset: true = 重新拉最新一页（整片替换）；false = 往更早翻一页（拼在前面）
    func loadHistoryPage(reset: Bool = false) async {
        guard viewingEngineHistory else { return }
        // 上滑到头时 onAppear / 滚动会给好几次，只让一页在飞
        guard !historyLoading else { return }
        // 已经到底了就别再打接口（除非是主动重试）
        if !reset, !historyHasMore { return }

        let sid = sessionId
        guard !sid.isEmpty else { return }
        let before = reset ? nil : historyOldestSeq

        historyLoading = true
        if reset { historyError = nil }
        defer { historyLoading = false }

        do {
            let page = try await EngineHistory.shared.load(sessionId: sid,
                                                           beforeSeq: before,
                                                           limit: Self.historyPageSize)
            // 拉的过程中切到别的会话了：这份结果属于上一屏，扔掉
            guard sid == sessionId else { return }

            if reset {
                items = page.items
            } else if !page.items.isEmpty {
                items = page.items + items
            }
            historyOldestSeq = page.oldestSeq ?? historyOldestSeq
            historyHasMore = page.hasMore
            isEmptySession = items.isEmpty
            historyError = nil
        } catch {
            guard sid == sessionId else { return }
            // 断线 / 引擎没跑 / 回包不对，都要在界面上说出来，并给一个重试
            historyError = HistoryFailure.describe(error)
        }
    }

    /// 断线之后那个「重试」按钮
    func retryHistory() {
        Task { await loadHistoryPage(reset: true) }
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

    /// 会话列表：从磁盘读。引擎那份列表在 `EngineState.sessions`，
    /// 这个只给还走本地缓存的地方兜底（列表页已经换成引擎数据源）
    func reloadSessions() {
        sessions = Self.makeSessions(SessionStore.shared.all())
    }


    /// 列表行的时间怎么显示：今天给时分，更早给日期。
    /// 以前是拿"现在"判一次，结果整列都用同一个格式 ——
    /// 今天打开 App，上周的会话也显示成 HH:mm，列表上分不出哪天
    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "MM-dd"
        return f
    }()

    private static func makeSessions(_ stored: [StoredSession]) -> [Session] {
        stored.map { st in
            let fmt = Calendar.current.isDateInToday(st.updatedAt) ? timeFmt : dateFmt
            var s = Session(name: st.name, time: fmt.string(from: st.updatedAt))
            s.sid = st.id
            s.updatedAt = st.updatedAt
            s.pinned = st.pinned
            s.preview = st.preview
            return s
        }
    }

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
        reloadSessions()
    }
    /// 底部弹出面板开着的时候，常亮底栏要让位
    @Published var sheetOpen: Bool = false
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

    // MARK: 会话 / 设置
    /// 别拿样例顶着：没有会话就该是空的，列表页自己去磁盘读
    @Published var sessions: [Session] = []
    @Published var currentMode: AgentMode = AgentMode.all[0]
    @Published var workspaces: [Workspace] = Workspace.samples
    @Published var currentWorkspace: String = "默认工作区"
    @Published var modelTitle: String = "DeepSeek-V4.1-Flash"

    /// 从外面点「模型」「权限」这些，要真的落到那一页，不能总停在首页。
    /// 按 tab 分开存：两个 tab 共用一份的话，点完「模型」会把「角色」那页也重置掉，
    /// 切回角色 tab 看到的不是角色页
    @Published var settingsEntry: [AppTab: String] = [:]
    @Published var settingsNonce: [AppTab: Int] = [:]

    // 通用设置值。以前只躺在内存里，重启就回默认，等于整页摆设。
    // 现在每个改动都落盘，跟角色设置一个待遇
    @Published var toggles: [String: Bool] = [:] { didSet { savePrefs() } }
    @Published var picks: [String: Int] = [:] { didSet { savePrefs() } }
    @Published var numbers: [String: Double] = [:] { didSet { savePrefs() } }
    @Published var texts: [String: String] = [:] { didSet { savePrefs() } }

    // MARK: 引擎通道 / 审批 / 调试
    /// 跟引擎的通道现在什么状态。断着的时候输入条要说出来，别装能发
    @Published var engineConnection: EngineChatService.ConnectionState = .offline
    /// 引擎正在等一句话的确认。不回它，工具就永远卡在那儿
    @Published var approval: EngineChatService.Approval? = nil
    /// 审批怎么收场的（拒绝 / 超时 / 送不回去）。卡片收起之后要把原因说出来
    @Published var approvalNotice: String? = nil
    /// 没认出来的引擎事件，调试用。环形缓冲，最多 100 条
    @Published var unknownEvents: [EngineChatService.UnknownEvent] = []
    /// 引擎在等一次提问的回答（`ask_user_question`）。不回它，引擎就永久卡着。
    /// **纯展示容器**：这里只镜像 `EngineChatService` 上的那一条，不参与 `items` / `busy`
    @Published var userQuestion: EngineChatService.UserQuestion? = nil
    /// 提问卡怎么收场的（撤回 / 超时 / 送不回去）
    @Published var userQuestionNotice: String? = nil

    private var history: [[String: String]] = []
    private var streamTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var engineSinks: Set<AnyCancellable> = []

    private let roleKey = "near.role.settings.v2"

    init() {
        loadRole()
        loadPrefs()
        bindEngineChannel()
        faceMode = !role.fullBody
        // 会话只读一遍盘，恢复上次和列表都用这一份。
        // 以前 restoreLastSession() 和 reloadSessions() 各扫一遍目录，冷启动要等两趟
        let all = SessionStore.shared.all()
        if let last = all.first {
            openSession(last)
        }
        sessions = Self.makeSessions(all)
    }

    // MARK: - 引擎通道

    /// 把 EngineChatService 那几样状态镜像过来，界面只认 store。
    /// 另外盯住引擎的 phase：起来了就把通道接上，停了就收干净
    private func bindEngineChannel() {
        let svc = EngineChatService.shared
        svc.$connection
            .receive(on: RunLoop.main)
            .sink { [weak self] s in self?.engineConnection = s }
            .store(in: &engineSinks)
        svc.$approval
            .receive(on: RunLoop.main)
            .sink { [weak self] a in self?.approval = a }
            .store(in: &engineSinks)
        svc.$approvalNotice
            .receive(on: RunLoop.main)
            .sink { [weak self] n in self?.approvalNotice = n }
            .store(in: &engineSinks)
        svc.$unknownEvents
            .receive(on: RunLoop.main)
            .sink { [weak self] e in self?.unknownEvents = e }
            .store(in: &engineSinks)
        svc.$userQuestion
            .receive(on: RunLoop.main)
            .sink { [weak self] q in self?.userQuestion = q }
            .store(in: &engineSinks)
        svc.$userQuestionNotice
            .receive(on: RunLoop.main)
            .sink { [weak self] n in self?.userQuestionNotice = n }
            .store(in: &engineSinks)
        NearEngine.shared.$phase
            .receive(on: RunLoop.main)
            .sink { phase in
                if phase == .running {
                    EngineChatService.shared.connect()
                } else if phase == .idle || phase == .error || phase == .notInstalled {
                    EngineChatService.shared.disconnect()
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

    func deleteMessage(_ id: UUID) {
        items.removeAll { item in
            if case .msg(let m) = item { return m.id == id }
            return false
        }
        // 删完要跟着更新空态并落盘，不然删光了还是一片空白、下次打开又冒出来
        isEmptySession = items.isEmpty
        persistSession()
    }

    func clearMessages() {
        items = []
        history = []
        isEmptySession = true
        stateKey = "idle"
        stateText = "在呢"
    }

    /// 从这里分叉：把这条之前的上下文整段留下，后面的砍掉，当成一个新会话接着聊
    func fork(from id: UUID) {
        guard let idx = items.firstIndex(where: {
            if case .msg(let m) = $0 { return m.id == id }
            return false
        }) else { return }

        let keep = Array(items.prefix(through: idx))
        items = keep
        history = keep.compactMap { item in
            guard case .msg(let m) = item else { return nil }
            return ["role": m.role == .me ? "user" : "assistant", "content": m.text]
        }
        isEmptySession = keep.isEmpty
        stateKey = "idle"
        stateText = "在呢"
        chromeHidden = false
    }

    func startNewSession() {
        // 走 newSession 那条路，会话 ID 会换成新的、当前这屏先落盘
        persistSession()
        newSession()
        stateKey = "idle"
        stateText = "在呢"
        showSessions = false
        pump(.state("idle"))
    }

    // MARK: - 调试指令

    /// 测试用：输入「动作 自拍」「表情 脸红」「状态 思考」「情绪 shy」，她直接做，不花 token
    private func handleDebugCommand(_ text: String) -> Bool {
        let parts = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            .map { String($0) }

        func say(_ s: String) {
            isEmptySession = false
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                items.append(.msg(ChatMessage(role: .her, text: s)))
            }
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
                say(motions.isEmpty ? "还没读到动作，等她加载完再说" :
                        "动作：\(motions.joined(separator: "、"))")
                return true
            }
            if first == "表情" || first == "表情列表" || first == "列出表情" || first == "exprlist" {
                say(expressions.isEmpty ? "还没读到表情，等她加载完再说" :
                        "表情：\(expressions.joined(separator: "、"))")
                return true
            }
            if motions.contains(where: { $0.lowercased() == first.lowercased() }) {
                pump(.motion(first))
                say("做了：\(first)")
                return true
            }
            if let hit = expressions.first(where: { $0 == first || $0.contains(first) }) {
                pump(.expression(hit))
                say("表情：\(hit)")
                return true
            }
            if let tag = moodAlias[first] {
                pump(.emotion(tag))
                say("\(first) → \(tag)")
                return true
            }
            return false
        }

        let key = parts[0].lowercased()
        let value = parts[1].trimmingCharacters(in: .whitespaces)

        switch key {
        case "动作", "motion":
            pump(.motion(value))
            say("做了：\(value)")
            return true
        case "表情", "expression", "expr":
            pump(.expression(value))
            say("表情：\(value)")
            return true
        case "状态", "state":
            pump(.state(value))
            say("状态：\(value)")
            return true
        case "情绪", "emotion":
            pump(.emotion(value))
            say("情绪：\(value)")
            return true
        case "部件":
            // 「部件 关」把鼻子藏起来，「部件 开」露出来
            role.hideNose = (value == "关" || value == "关掉" || value == "hide")
            say(role.hideNose ? "鼻子藏起来了" : "鼻子露出来了")
            return true
        default:
            return false
        }
    }

    // MARK: - 发送

    func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // 只发图、没打字也要能发出去
        guard !text.isEmpty || !pendingImages.isEmpty, !busy else { return }
        input = ""

        // 调试指令先拦一道：动作 / 表情 / 状态 / 情绪，直接喂给角色，不进 AI
        if handleDebugCommand(text) { return }

        // 发消息时把沉下去的底栏叫回来
        if chromeHidden { chromeHidden = false }

        isEmptySession = false
        // 先把这一轮要发的图在本地留一份，界面才画得出来。
        // base64 就是原始字节，转回去给气泡显示
        let outgoingPictures = pendingImages.compactMap { Data(base64Encoded: $0.base64) }
        withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
            items.append(.msg(ChatMessage(role: .me, text: text, images: outgoingPictures)))
        }
        history.append(["role": "user", "content": text])

        busy = true
        elapsed = 0
        startTimer()
        setState("incoming")
        pump(.state("incoming"))

        // 只走本机引擎。云端那条（ChatService）代码留着但不接 ——
        // 主人要的是真的 Harness：会话、工具、插件全在本机，不偷偷绕回云端。
        // 引擎没起来就老实说，别假装能聊
        guard EngineChatService.shared.isAvailable,
              NearEngine.shared.phase == .running else {
            let notice = ChatMessage(role: .her, text: "本机引擎没起来，主人。去「设置 → 引擎」点一下启动，等状态变绿再说话。")
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                items.append(.msg(notice))
            }
            finish(busy: false, state: "fail")
            return
        }

        // 引擎活着但通道断了（重连中 / 连接失败）：别假装能发。
        // 以前没有这一层，断线时点发送只会静默失败，看着像她不理人
        let link = EngineChatService.shared.connection
        if link.blocksSending {
            let notice = ChatMessage(role: .her,
                                     text: "跟引擎的通道断着（\(link.label)）。\(link.detail)。")
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                items.append(.msg(notice))
            }
            finish(busy: false, state: "fail")
            return
        }

        // 这个 Task 必须挂到 streamTask 上，不然「停止」按钮只是把 busy 置 false，
        // for try await 还在跑，每来一个 token 继续往 items 里写 ——
        // 用户看到的「已停」是假的，再发一条就是两个流同时写同一个 items
        streamTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard busy, !Task.isCancelled else { return }
            setState("thinking")
            pump(.state("thinking"))

            var placeholder = ChatMessage(role: .her, text: "")
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                items.append(.msg(placeholder))
            }
            setState("writing")
            pump(.state("writing"))

            var collected = ""
            var thinking = ""
            var lastWordPing = Date.distantPast
            // 工具调用走旁路：引擎那边吐一条就画一张卡。
            // 同一个 callId 会来两次（running / done），靠 ToolLine.id 认领替换
            EngineChatService.shared.onTool = { [weak self] line in
                Task { @MainActor in
                    guard let self = self else { return }
                    if let i = self.items.firstIndex(where: { $0.id == line.id }) {
                        self.items[i] = .tool(line)
                    } else {
                        self.items.append(.tool(line))
                    }
                }
            }
            let images = pendingImages
            pendingImages = []
            do {
                let stream = EngineChatService.shared.stream(text: text,
                                                             history: history,
                                                             appSession: sessionId,
                                                             images: images)
                for try await piece in stream {
                    if Task.isCancelled { break }
                    switch piece {
                    case .thinking(let t):
                        thinking += t
                        placeholder.thinking = thinking
                        replace(placeholder)
                    case .content(let c):
                        // 每个 token 都喊一声太重（一秒几十次跨进程 JS 调用），
                        // 只在第一个字喊一次又只张一下嘴。0.4 秒一次，嘴能一直动
                        if Date().timeIntervalSince(lastWordPing) > 0.4 {
                            lastWordPing = Date()
                            pump(CharacterCommand(js: "dshNear.word()"))
                        }
                        collected += c
                        placeholder.text = collected
                        replace(placeholder)
                    }
                }
            } catch {
                // 现在只走引擎，错误也只会是引擎那边的。云端那个 ChatError
                // 留着当兜底，但正常情况下轮不到
                let msg = (error as? EngineChatService.EngineChatError)?.errorDescription
                    ?? (error as? ChatService.ChatError)?.errorDescription
                    ?? error.localizedDescription
                placeholder.text = collected.isEmpty ? "断了：\(msg)" : collected
                replace(placeholder)
                finish(busy: false, state: "fail")
                return
            }

            // 末尾的情绪词剥出来给角色，气泡里不显示
            let moods = ["happy", "shy", "annoyed", "love", "sad", "sleepy", "thinking", "surprised"]
            var shown = collected
            let lines = collected.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            if let last = lines.last?.lowercased(), moods.contains(last) {
                shown = collected.replacingOccurrences(
                    of: "\n?\\s*[a-zA-Z]+\\s*$",
                    with: "",
                    options: .regularExpression
                ).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            placeholder.text = shown
            replace(placeholder)
            if !shown.isEmpty {
                history.append(["role": "assistant", "content": shown])
            }

            finish(busy: false, state: "success")

            if let last = lines.last?.lowercased(), moods.contains(last) {
                try? await Task.sleep(nanoseconds: 60_000_000)
                pump(.emotion(last))
            }
        }
    }

    func cancel() {
        streamTask?.cancel()
        streamTask = nil
        tickTask?.cancel()
        tickTask = nil
        busy = false
        // 被打断时那条还没吐字的空气泡留在列表里很难看，收掉
        if let last = items.last, case .msg(let m) = last,
           m.role == .her, m.text.isEmpty, m.thinking.isEmpty {
            items.removeLast()
        }
        setState("idle")
        pump(.state("idle"))
    }

    private func replace(_ msg: ChatMessage) {
        if let idx = items.firstIndex(where: {
            if case .msg(let m) = $0 { return m.id == msg.id }
            return false
        }) {
            items[idx] = .msg(msg)
        }
    }

    private func finish(busy flag: Bool, state: String) {
        busy = flag
        tickTask?.cancel()
        tickTask = nil
        // 这一轮收尾，把工具回调摘掉 —— 不摘的话上一轮残留的流
        // 还会往 items 里塞卡片，跟下一条消息抢
        EngineChatService.shared.onTool = nil
        setState(state)
        pump(.state(state))
        // 一轮说完就落盘。iOS 说杀就杀，等到退出再存等于没存
        persistSession()

        // 这一轮说完，列表上的时间 / 摘要得跟着变：
        //   ① 引擎的 `updatedAt` / `lastPromptAt` 变了 → 重拉一次列表
        //   ② 列表上那句预览不在 `session/list` 里（实测没有这个字段）→ 单独补这一条
        // 只在收尾时打这一次，不是每秒轮询
        let sid = sessionId
        Task { @MainActor in
            await EngineState.shared.refreshSessions()
            await EngineState.shared.refreshSummaries(ids: [sid])
            PinStore.shared.prune(keeping: Set(EngineState.shared.sessions.map { $0.id }))
        }

        // 人不在看着屏幕的时候推一条。在看着就不推 —— 那叫打扰
        switch state {
        case "success":
            if let last = items.last, case .msg(let m) = last, m.role == .her {
                Notifier.shared.reply(session: sessionName, preview: m.text)
            }
        case "fail":
            Notifier.shared.failed("这轮没答完，进来看看")
        default:
            break
        }
    }

    private func startTimer() {
        tickTask?.cancel()
        tickTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { break }
                elapsed += 1
            }
        }
    }

    private func setState(_ key: String) {
        stateKey = key
        switch key {
        case "idle": stateText = "在呢"
        case "thinking": stateText = "正在想…"
        case "writing": stateText = "写着呢…"
        case "success": stateText = "办好了"
        case "fail": stateText = "没弄成"
        case "incoming": stateText = "来消息了"
        case "idleLong": stateText = "睡着了…"
        default: stateText = "在呢"
        }
        if key == "idle" || key == "success" || key == "fail" {
            elapsed = 0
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
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            faceMode.toggle()
        }
        // 记住上次：设置页的「默认形态」跟这里同步
        role.fullBody = !faceMode

        // 捅一下角色大小：1% 肉眼看不出来，但会逼网页重跑一次取景。
        // 圆脸切过去那一下之所以停在错的取景上，就是因为切完没人重新算过。
        // 加减正好抵消；再夹一下范围，免得切几百次之后撞到 30 / 120 的边
        let delta: Double = faceMode ? 1 : -1
        role.scale = min(300, max(10, role.scale + delta))
    }

    /// 设置页选「圆圈 / 全身」时走这里，两个状态永远一致
    func setFullBody(_ v: Bool) {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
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
            get: { [weak self] in self?.toggles[key] ?? fallback },
            set: { [weak self] v in self?.toggles[key] = v }
        )
    }

    func binding(pick key: String, fallback: Int) -> Binding<Int> {
        Binding(
            get: { [weak self] in self?.picks[key] ?? fallback },
            set: { [weak self] v in self?.picks[key] = v }
        )
    }
}
