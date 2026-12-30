import Foundation
import CoreFoundation

// MARK: - 引擎事件 → 界面状态（唯一的一处解析）
//
// 这个文件是「前端不许自己攒真相」的落地：`items` 上的每一个气泡、`busy` /
// `stateKey` 上的每一个状态，都只能从**引擎事件**推出来。前端不再猜、不再拼。
//
// ## 为什么历史 record 和实时帧要进同一个函数
//
// 实测（隔离实例 3984，两轮真实会话）两条路的**事件对象结构完全一样**：
//
//   历史 `session/page` → {"cursor":27,"hasMore":true,"records":[
//                            {"type":"event","event":{…}}]}
//   实时 `session/observeEvent` → {"type":"item","streamId":"obs-…",
//                                   "value":{"type":"event","event":{…}}}
//
// 剥掉外面那层信封，里面都是 `{type, seq, time, data, surfaceOp?}`。
// 所以两条路都先归一化成 `EngineSessionEvent`，再喂 `EngineEventReducer`——
// 两个入口一个函数，结果必然一致。**不许给实时流另写一套解析。**
//
// ## 幂等
//
// 历史翻页会和实时流重叠（翻页拉的是同一段日志）。`seq` 是引擎日志里
// 单调递增的序号，用它去重：同一条事件喂两次，第二次什么也不产出。
//
// ## 事件全集从哪来
//
// 三个来源，可信度从高到低：
//   1. 本文件实测的 15 种（隔离实例真抓到、真进了 `session/page`）
//   2. 引擎声明的 63 种（`@deepseek-ai/dsh-session/lib/types/known-event-types.js`
//      的 `KNOWN_SESSION_EVENT_TYPES`——引擎自己拒绝解释集合外的事件）
//   3. `SessionEventMap` 的 wire 形状（`dsh-api-session-controller` 的
//      `typert.host.js`，逐字段的 TS 声明）
// 认不出来的一律**不改 items、不改 state**，只把类型记进 `unknownTypes`，
// 让缺口可见 —— 不再是 `default: continue` 那种静默丢弃。

// MARK: - 归一化事件

/// 一条引擎会话事件。历史 record 和实时帧都先变成它。
struct EngineSessionEvent {

    let type: String
    /// 首屏快照和补页仍参与归约，但不能单凭旧 turn/end 触发通知或朗读。
    enum Source { case live, snapshot, gap }
    var source: Source = .live
    /// 引擎日志里的序号。历史翻页和实时流靠它去重
    let seq: Int?
    /// 引擎给的时间，**毫秒**（实测 1796821528752）。
    /// 不是 Date() —— 前端不许拿本地钟当引擎的时间
    let timeMs: Double?
    private(set) var data: [String: Any]

    // request/context 等可能携带完整上下文。重放只需要它们的序号、时间和类型。
    var replayRecord: EngineSessionEvent {
        let source = data["source"] as? [String: Any]
        let internalPrompt = type == "user/message" && (source?["kind"] as? String ?? "user") != "user"
        guard internalPrompt || EngineEventReducer.silentTypes.contains(type) else { return self }
        var record = self
        record.data = internalPrompt ? ["source": source ?? [:]] : [:]
        return record
    }
    /// 只有 message 类事件带：`append` / 其它 surface 意图。
    /// 实测 `user/message` / `system/message` 上是 `"append"`
    let surfaceOp: String?

    /// 历史 record `{"type":"event","event":{…}}` 和实时帧的 `value`
    /// `{"type":"event","event":{…}}` **是同一个形状** —— 所以一个入口。
    /// 顺手也容忍直接把 event 本体递进来（测试里好写）
    init?(record: [String: Any]) {
        let event = (record["event"] as? [String: Any]) ?? record
        guard let type = event["type"] as? String, !type.isEmpty else { return nil }
        self.type = type
        self.seq = EngineJSON.int(event["seq"])
        self.timeMs = EngineJSON.double(event["time"])
        self.data = event["data"] as? [String: Any] ?? [:]
        self.surfaceOp = event["surfaceOp"] as? String
    }
}

// MARK: - 运行态

/// 这一轮引擎在干什么。**这是 `busy` / `stateKey` 的唯一来源**。
enum EngineRunState: Equatable {
    /// 没有活动轮次
    case idle
    /// 某一轮正在跑（`turn/start` 到 `turn/end` 之间）
    case running(turnId: Int)
    /// 引擎在等一句「行不行」（工具执行前的确认）。不属于会话事件流，
    /// 但 reducer 仍认历史里那两条 `approval/asked` / `approval/decided`
    case waitingApproval(id: String)
    /// 引擎在等主人回答一个问题（`user-questions` waterfall）
    case waitingQuestion
    /// 这一轮是**失败了**结束的。`reason` 是引擎给的原话，直接能摆给人看
    case failed(reason: String)

    /// 要不要挡住输入条。等人类回答的时候也挡住 —— 那会儿发出去的话
    /// 引擎会排进队列，看着像"发了没反应"
    var blocksInput: Bool {
        switch self {
        case .idle: return false
        case .running, .failed: return false
        case .waitingApproval, .waitingQuestion: return true
        }
    }

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

// MARK: - 增量

/// 一次 `feed` 的产出。**是增量不是全量**：`upserts` 里只放新增或改过的条目，
/// 上层按 `id` upsert 就地替换（流式追加就靠这个，不用整片重画）。
struct EngineReduceDelta {
    var upserts: [ChatItem] = []
    var state: EngineRunState = .idle
    /// 重复帧、普通正文和投影不能用旧的 reducer 状态覆盖会话的实时状态。
    var updatesRunState = false
    /// 从 `turn/start` 到**最后一条事件**的毫秒数。
    ///
    /// 注意这是**引擎口径**的时间：引擎不发事件它就不动，不是每秒跳的秒表。
    /// 引擎没给 `time` 时是 nil —— 那时候界面上就该不显示，不许拿本地钟冒充
    var elapsedMs: Double?
    /// 这一条事件有没有真的改变什么。false = 幂等命中或与界面无关的事件
    var changed = false
    /// **压缩有结果时给一句话。** nil = 这一条事件跟压缩无关。
    ///
    /// 上下文压缩会把历史删掉一截换成摘要 —— 那是**主人的历史被改动了**，
    /// 不吭声他就只会觉得「她怎么忘了我刚才说过什么」。
    /// 以前 `compaction/*` 全在 `silentTypes` 里当「故意不画」，等于把她失忆
    /// 这件事藏起来了
    var compactNote: String?
}

// MARK: - reducer

/// 引擎事件 → `[ChatItem]` 增量 + 运行态。
///
/// 有状态，但**行为是确定的**：同一串事件喂出来的结果永远一样（`seq` 去重保证
/// 重复喂没影响）。所以 `#if DEBUG` 的 selfCheck 能拿真实 record 断言。
final class EngineEventReducer {

    // MARK: 对外只读状态

    private(set) var items: [ChatItem] = []
    private(set) var state: EngineRunState = .idle
    private var activeTurn: Int?
    func hasSeen(_ seq: Int) -> Bool { seenSeqs.contains(seq) }
    private(set) var taskStep: Int?
    private(set) var taskTool: String?
    private(set) var taskOutcome: String?
    private(set) var elapsedMs: Double?

    /// 已喂过的事件，翻页后按日志顺序保存。
    ///
    /// 为什么要留着：历史（`session/page`）和实时（`session/follow`）是两条路，
    /// 谁先到不一定。旧的做法是「到达顺序 = 气泡顺序」，于是重进会话时
    /// 先到的实时快照把新消息排在上面、后到的历史记录把老消息追在下面 ——
    /// 主人看到的「第一条消息跑下面，后面的消息跑上面」。
    ///
    /// 现在 `rebuild(inserting:)` 拿它和一批历史事件按 `seq` 排序后整体重放：
    /// 不管谁先到，时间线都只有一种顺序。
    ///
    /// 保留本会话已加载的消息。单轮可超过 2000 个事件，按事件数裁头会切断正文。
    private var allEvents: [EngineSessionEvent] = []
    // 同一 step 的无序号活字只保留最后一份全量快照，落盘后由正式记录接管。
    private var liveAt: [String: Int] = [:]

    /// 认不出来的事件类型（去重、保序）。给调试面板看"缺口"长什么样 ——
    /// 以前 `default: continue` 把不认识的扔了，查都没法查
    private(set) var unknownTypes: [String] = []

    // MARK: 内部

    /// 已经处理过的 seq。历史翻页和实时流重叠时全靠它
    private var seenSeqs: Set<Int> = []
    /// **处理到哪儿了。** 给 `session/wait` 的 `afterSeq` 当游标用（排他的）。
    ///
    /// 为什么要单独记一个最大值、而不是从 `seenSeqs` 里取 max：那个集合
    /// 每轮 `feed` 都往里塞，取 max 要遍历，而这条被长轮询每秒问一次。
    /// 顺手维护一个数就行。**只往前推，不回退** —— 引擎重启 seq 从 0 再来，
    /// 回退会让轮询重复取一大堆老记录
    private(set) var maxSeq: Int = 0
    /// "turn-step" → assistant 气泡在 items 里的下标
    private var assistantAt: [String: Int] = [:]
    // step 是生成过程的身份。同一步可以提交多条有独立 id 的消息。
    private var committedReplies: [String: [String: String]] = [:]
    // 只含附件或推理的消息不能封住这一步后续的正文。
    private var committedTextSteps: Set<String> = []
    /// callId → 工具行在 items 里的下标
    private var toolAt: [String: Int] = [:]
    // 翻页会重放整本日志。保留同一会话的行身份，否则懒列表会把已读气泡全部拆掉重建。
    private enum RowKey: Hashable {
        case event(Int), reply(String), tool(String)
    }
    private var rowIDs: [RowKey: UUID] = [:]

    private func rowID(_ key: RowKey) -> UUID {
        if let id = rowIDs[key] { return id }
        let id = UUID()
        rowIDs[key] = id
        return id
    }
    /// 这一轮 `turn/start` 的时间（毫秒）
    private var turnStartMs: Double?
    /// 见过的最大事件时间（毫秒）。elapsed 拿它减 turnStartMs
    private var lastEventMs: Double?


    func reset() {
        rowIDs = [:]
        taskStep = nil
        taskTool = nil
        taskOutcome = nil
        items = []
        state = .idle
        activeTurn = nil
        elapsedMs = nil
        unknownTypes = []
        seenSeqs = []
        maxSeq = 0
        assistantAt = [:]
        committedReplies = [:]
        committedTextSteps = []
        toolAt = [:]
        turnStartMs = nil
        lastEventMs = nil
        allEvents = []
        liveAt = [:]
    }

    // MARK: 按 seq 重排重放

    /// **把一批历史事件按 `seq` 并进账本，然后整条时间线重放一遍。**
    ///
    /// 为什么必须这么做：`items` 的顺序以前等于「事件到达顺序」。历史
    /// （`session/page`）和实时（`session/follow` 快照 / 增量）谁先到不一定 ——
    /// 重进会话时 follow 快照先把最新一段灌进 items，历史页后到的旧记录
    /// 被 **append 到尾部**，屏幕上就是「第一条消息在最下面」。
    ///
    /// 现在不管到达顺序如何，都拿全量账本按 `seq` 排好再喂：
    ///   · 历史页与快照重叠的部分靠 `seenSeqs` 去重（同一 seq 只进一次）
    ///   · 没 `seq` 的合成事件（活字 `assistant/attempt`）跟着它前一条有 seq 的
    ///     事件后面走，保持相对顺序
    /// 重放结果写回 `items` —— 时间线永远只有一种顺序。
    func rebuild(inserting page: [EngineSessionEvent] = []) {
        // ① 并进账本（seq 去重）
        var have = Set<Int>()
        for e in allEvents { if let s = e.seq { have.insert(s) } }
        for e in page {
            if let s = e.seq {
                if have.contains(s) { continue }
                have.insert(s)
            }
            remember(e)
        }
        // ② 重连可能先收到活字，再收到历史页。优先使用引擎提供的起点，
        // 同序号时落盘事件排在活字前，不用浮点偏移模拟序号。
        var keys: [(seq: Int, live: Bool, index: Int)] = []
        keys.reserveCapacity(allEvents.count)
        var lastSeq = Int.max
        for (i, e) in allEvents.enumerated() {
            if let s = e.seq {
                lastSeq = s
                keys.append((s, false, i))
            } else {
                keys.append((EngineJSON.int(e.data["startedAfterSeq"]) ?? lastSeq, true, i))
            }
        }
        let order = keys.sorted { a, b in
            if a.seq != b.seq { return a.seq < b.seq }
            if a.live != b.live { return !a.live }
            return a.index < b.index
        }
        let ordered = order.map { allEvents[$0.index] }

        // ③ 整段重放（先抄一份，reset 会清空账本）
        let previousIDs = rowIDs
        var attachments: [UUID: [ReplyFile]] = [:]
        for case .msg(let message) in items where !message.replyFiles.isEmpty {
            attachments[message.id] = message.replyFiles
        }
        reset()
        rowIDs = previousIDs
        allEvents.reserveCapacity(ordered.count)
        for e in ordered { _ = feed(e) }
        // 同一条消息中内容未变的附件保留原 ID，避免重新加载预览或重建临时文件。
        if !attachments.isEmpty {
            for index in items.indices {
                guard case .msg(var message) = items[index], let files = attachments[message.id] else { continue }
                message.replyFiles = message.replyFiles.map { next in
                    files.first { $0.name == next.name && $0.image == next.image &&
                        $0.location == next.location && $0.encoded == next.encoded } ?? next
                }
                items[index] = .msg(message)
            }
        }
    }

    private func remember(_ event: EngineSessionEvent) {
        if event.type == "assistant/attempt" {
            let key = Self.stepKey(event)
            // 保留最后一份实时快照，落盘只含附件时翻页仍有正文。迟到的快照不覆盖成稿。
            guard event.seq != nil || !committedTextSteps.contains(key) else { return }
            if event.seq == nil, let index = liveAt[key] {
                allEvents[index] = event
                return
            }
            if event.seq == nil { liveAt[key] = allEvents.count }
        } else if event.seq == nil {
            return
        }
        allEvents.append(event.replayRecord)
    }

    // MARK: 喂一条事件

    @discardableResult
    func feed(_ event: EngineSessionEvent) -> EngineReduceDelta {

        // ① 幂等：这条 seq 已经处理过
        if let seq = event.seq {
            if seenSeqs.contains(seq) {
                var same = EngineReduceDelta()
                same.state = state
                same.elapsedMs = elapsedMs
                return same          // changed 保持 false
            }
            seenSeqs.insert(seq)
            if seq > maxSeq { maxSeq = seq }
        }
        remember(event)

        // ② 时间线：只往前走（引擎重启后 seq 会从 0 再来，时间也可能回退）
        if let ms = event.timeMs, ms > (lastEventMs ?? -Double.greatestFiniteMagnitude) {
            lastEventMs = ms
        }

        var delta = EngineReduceDelta()
        let previousState = state

        switch event.type {

        case "turn/start":
            taskStep = nil
            taskTool = nil
            taskOutcome = nil
            activeTurn = EngineJSON.int(event.data["turn"])
            turnStartMs = event.timeMs
            elapsedMs = 0
            state = .running(turnId: activeTurn ?? -1)
            delta.updatesRunState = true

        case "turn/end", "turn/cancel":
            activeTurn = nil
            delta.updatesRunState = true
            settleOpenTools(into: &delta)
            let reason: [String: Any] = event.type == "turn/cancel"
                ? ["kind": "aborted"] : (event.data["reason"] as? [String: Any] ?? [:])
            state = Self.stateAfterTurnEnd(reason)
            taskTool = nil
            switch reason["kind"] as? String {
            case "completed": taskOutcome = "已完成"
            case "error": taskOutcome = "失败"
            case "blocked": taskOutcome = "受阻"
            case "max-tokens":
                taskOutcome = "已截断"
                var note = ChatNote(text: "回复达到模型输出上限，已停止生成。可发送「继续」接着写。")
                if let seq = event.seq { note.id = rowID(.event(seq)) }
                items.append(.note(note))
                delta.upserts.append(.note(note))
            case "aborted", "interrupted": taskOutcome = "已停止"
            default: taskOutcome = "已结束"
            }
            if let start = turnStartMs, let end = event.timeMs, end >= start {
                elapsedMs = end - start
            }
            turnStartMs = nil

        case "step/start":
            taskStep = EngineJSON.int(event.data["step"])
            taskTool = nil
            taskOutcome = nil
            activeTurn = EngineJSON.int(event.data["turn"]) ?? activeTurn
            state = .running(turnId: activeTurn ?? -1)
            delta.updatesRunState = true

        case "step/end":
            // step 结束不代表轮次结束，`turn/end` 才作数。这里什么都不改
            break

        case "user/message":
            if var msg = Self.userMessage(event) {
                if let seq = event.seq { msg.id = rowID(.event(seq)) }
                // **`items` 也要记一笔。**
                // `appendAttempt` / `appendWholeMessage` / `startTool` 三处都往
                // `self.items` 里追加了，唯独这条漏了 —— 于是启动自检拿 real.json
                // 喂 8 条，期待「1 条气泡（主人说的）」，实际拿到 0 条，三项全红。
                // 界面上看不出来（`AppStore` 只吃 `delta.upserts`），
                // 但自检和幂等判断都以 `items` 为准
                items.append(.msg(msg))
                delta.upserts.append(.msg(msg))
            }

        case "assistant/attempt":
            if let msg = appendAttempt(event, into: &delta) {
                delta.upserts.append(.msg(msg))
            }

        case "assistant/message":
            if let msg = appendWholeMessage(event, into: &delta) {
                delta.upserts.append(.msg(msg))
            }

        case "tool/call":
            if let line = startTool(event, into: &delta) {
                // 长轮次可能从工具开始，已完成调用的重复更新不能重启任务。
                if line.style == .running {
                    activeTurn = EngineJSON.int(event.data["turn"]) ?? activeTurn
                    state = .running(turnId: activeTurn ?? -1)
                    delta.updatesRunState = true
                    taskTool = event.data["name"] as? String
                }
                delta.upserts.append(.tool(line))
            }

        case "tool/result":
            taskTool = nil
            if let line = finishTool(event, into: &delta) {
                delta.upserts.append(.tool(line))
            }

        case "approval/asked":
            // wire 形状（`SessionEventMap`）：{ id, toolName, callId?, reason? }
            // **未在隔离实例上实测到** —— 没有 API key，引擎走不到要审批那一步
            let id = (event.data["id"] as? String) ?? ""
            state = .waitingApproval(id: id)
            delta.updatesRunState = true

        case "approval/decided":
            // 同一轮内审批结束后继续执行，不会再发一次 turn/start。
            if case .waitingApproval(let id) = state,
               id.isEmpty || event.data["id"] as? String == id {
                state = .running(turnId: activeTurn ?? -1)
                delta.updatesRunState = true
            }

        case "compaction/summary":
            // **压缩真发生了，要说一句。**
            //
            // 形状（`dsh-compaction-basic/lib/index.js` 的 `commitCompactionBody`）：
            //   { compactionId, summary, shadowedRange:{start,end},
            //     shadowedSeqs:[…], shadowedTokenCount, provider, model, usage? }
            //
            // 所以「删了多少」引擎自己给了（`shadowedTokenCount`），
            // 不用自己加 —— 自己加等于编
            let cut = EngineJSON.int(event.data["shadowedTokenCount"])
            var note = "上下文压缩了"
            if let cut, cut > 0 {
                note += "，删掉 \(NearTokenUsage.num(cut)) 个 token"
            }
            let range = event.data["shadowedRange"] as? [String: Any] ?? [:]
            if let a = EngineJSON.int(range["start"]), let b = EngineJSON.int(range["end"]) {
                note += "（第 \(a)–\(b) 条记录）"
            }
            note += "。压缩前的内容不再在上下文里 —— 要看原文得问我要"
            delta.compactNote = note

        case "compaction/end":
            // 结束时才带 error（失败也是 `compaction/end` + error 收口）。
            //
            // `error` 是 `errorChain(error)` 的产物 —— 实测是**对象**不是字符串
            // （链上有 message / code / cause）。直接 `String(describing:)` 一个字典
            // 会吐成 `["message": Optional("…")]`，界面没法看。所以按 message 取，
            // 取不到才退回整份
            if let err = event.data["error"], !(err is NSNull) {
                delta.compactNote = "上下文压缩失败了："
                    + EngineChatService.oneLine(Self.errorLine(err), limit: 60)
            }

        case "compaction/prune":
            // 只删不改摘要。同样给了 shadowedTokenCount
            if let cut = EngineJSON.int(event.data["shadowedTokenCount"]), cut > 0 {
                delta.compactNote = "上下文裁掉 \(NearTokenUsage.num(cut)) 个 token 的旧记录"
            }

        case "turn/error":
            activeTurn = nil
            delta.updatesRunState = true
            // **引擎侧的硬失败要说话。**
            //
            // 以前 `turn/error` 落进 `default:`，只往 `unknownTypes` 记一笔 ——
            // 界面上一个字都不显示，主人看到的就是「会话直接用不了，断了」，
            // 而引擎其实已经把原因写在事件里了。
            //
            // 实测的一种：`Previous tool results require reconciliation before
            // another step` —— 意思是**上一轮有工具调用的结果没配对**（结果没
            // 送回来 / 送晚了 / 通道被掐），引擎拒绝继续。这种只能在引擎侧
            // 或会话侧收场，界面上唯一能做的是**把原话说出来 + 给一条自救的路**
            let raw = event.data["error"] ?? event.data["reason"]
                ?? event.data["message"] ?? event.data
            let why = EngineChatService.oneLine(Self.errorLine(raw), limit: 120)
            state = .failed(reason: why)
            if why.contains("reconciliation") || why.contains("tool result") {
                delta.compactNote = "这一轮断了：引擎说上一轮的工具结果没对上（\(why)）。"
                    + "开个新会话能接着聊；这个会话里的一次工具调用没收尾，引擎不肯往下走"
            } else {
                delta.compactNote = "这一轮引擎报错了：\(why)"
            }

        default:
            // 引擎内部账本 / 给模型的系统提示 / 投影快照 —— 都不上气泡。
            // 但**要留痕**：记进 unknownTypes，调试面板能看见
            if !Self.silentTypes.contains(event.type) {
                if !unknownTypes.contains(event.type) { unknownTypes.append(event.type) }
            }
        }

        // ③ elapsed 跟着最后一条事件走（引擎口径，不跳秒）
        if case .running = state, let start = turnStartMs, let last = lastEventMs, last >= start {
            elapsedMs = last - start
        }

        delta.state = state
        delta.elapsedMs = elapsedMs
        // **压缩的提示也算「变了」** —— 上层据此把这句话显示出来
        delta.changed = !delta.upserts.isEmpty || state != previousState || delta.compactNote != nil
        return delta
    }

    /// `turn/end` 的 `reason.kind` → 运行态。
    ///
    /// **`turn/end` 用的是 `TurnEndReasonMap`**（`dsh-api-session-controller`
    /// 的 typert 声明实证），七个值：
    ///   completed / aborted / blocked / error / max-tokens / interrupted / forked
    /// `error` 带 **`reason.error: LlmFailure`**，`aborted` 带 `reason.reason`。
    ///
    /// ⚠️ 这个跟 chunk 的 `finish`（`FinishReasonMap`，字段叫 `failure`）
    /// 是两个类型。上一版把它们当成一个、按 `failure` 找，于是这一处永远 miss，
    /// 原因退化成「这一轮引擎出错了」—— 自检里那条
    /// 「失败原因应带引擎原话」红的就是这个。
    ///
    /// `aborted` 是主人按了停止，不算失败；`max-tokens` 内容还在，只是截断
    private static func stateAfterTurnEnd(_ reason: [String: Any]) -> EngineRunState {
        let kind = reason["kind"] as? String ?? ""
        switch kind {
        case "error":
            let message = EngineChatService.turnEndReason(reason) ?? "这一轮引擎出错了"
            return .failed(reason: message)
        case "completed", "blocked", "aborted", "interrupted", "max-tokens", "forked", "":
            return .idle
        default:
            return .idle
        }
    }

    /// 引擎给的 error → 一行。
    ///
    /// `compaction/end` 的 `error` 是 `errorChain(error)` 的产物，实测是**对象**
    /// 不是字符串（链上有 message / code / cause）。直接 `String(describing:)`
    /// 一个字典会吐成 `["message": Optional("…")]`，界面没法看
    private static func errorLine(_ any: Any) -> String {
        if let s = any as? String, !s.isEmpty { return s }
        if let d = any as? [String: Any] {
            if let m = d["message"] as? String, !m.isEmpty { return m }
            if let c = d["code"] as? String, !c.isEmpty { return c }
        }
        return "引擎没给原因"
    }

    // MARK: - user/message

    /// 主人真发的那句话。
    ///
    /// **过滤规则（实测，四种 kind）**：一轮对话里 `user/message` 会来好几条，
    /// `source.kind` 只有 `"user"` 那条是主人说的，其余都是引擎自己灌的上下文：
    ///   - `runtime-context`（工作目录 / 沙箱策略 / 审批策略 / 身份）
    ///   - `skill-catalog`（技能清单，几千字）
    ///   - `time-context`（时间戳）
    /// 实测那条会话 4 条 user/message 里只有 1 条是 `"user"`。
    /// 不滤的话界面上一屏系统提示。
    ///
    /// 规则写成「kind 存在且不是 user 就丢」而不是「只认 runtime-context/time-context」：
    /// `MessageSourceMap` 里 kind 有十几种（model / tool / system-prompt /
    /// model-selection / tool-registry / action-cards / team-message / …），
    /// 逐个列必然漏。**白名单只留 user，其余一律当注入**。
    private static func userMessage(_ event: EngineSessionEvent) -> ChatMessage? {
        // surfaceOp 存在且不是 append = 这条是在改已有的 surface 条目，不是新消息。
        // 实测老记录里 user/message 全是 append
        if let op = event.surfaceOp, op != "append" { return nil }

        let source = event.data["source"] as? [String: Any]
        if let kind = source?["kind"] as? String, kind != "user" { return nil }

        // **把我们自己发出去的 requestId 挂在消息上。**
        //
        // `MessageSourceMap` 里 `'user-rpc': { kind: 'user'; rpcId: SessionRequestId; … }`
        // —— 引擎会把它收到的那个 requestId 原样还回来。这是**唯一能把
        // 「引擎这条消息」和「我本地画的乐观气泡」一对一配上**的东西。
        //
        // 以前靠文本比（`optimistic[text]`），连发两条一样的话时后一条会把
        // 前一条的键顶掉，于是引擎推回来删错了对象 —— 现象就是主人报的
        // 「发消息有几率把上句消息一起发出来，后端只有一条」
        let rpcId = source?["rpcId"] as? String

        let content = event.data["content"] as? [[String: Any]] ?? []
        var parts: [String] = []
        var images: [Data] = []
        // **认不出来的 part 也要留个占位，别让整条消息消失。**
        //
        // 以前 default 直接 continue，最后 `guard !text.isEmpty || !images.isEmpty`
        // 把整条丢掉 —— 主人发过的纯图片 / 纯文件消息，重进会话就看不见了。
        // 不是图没渲染，是**这条消息不存在**。
        //
        // 引擎的 part 类型不止 text / image（还有 attachment 引用、file 等，
        // `MessageSourceMap` 一族里就能看到十几种 kind）。认不出具体是什么，
        // 至少要说「这里有个东西我画不出来」，而不是装作没有
        var unknownParts = 0
        for part in content {
            switch part["type"] as? String {
            case "text":
                if let t = part["text"] as? String, !t.isEmpty { parts.append(t) }
            case "image", "attachment", "file":
                let mime = (part["mimeType"] ?? part["mediaType"] ?? part["mime"]) as? String
                guard part["type"] as? String == "image" || mime?.hasPrefix("image/") == true else {
                    unknownParts += 1
                    continue
                }
                let source = part["source"] as? [String: Any]
                var encoded = (part["data"] ?? source?["data"] ?? part["base64"]) as? String
                if let uri = encoded, uri.hasPrefix("data:image/"), let comma = uri.firstIndex(of: ",") {
                    encoded = String(uri[uri.index(after: comma)...])
                }
                // 引用不当正文拼。空槽保留多图顺序，显示时按请求号和序号取本机缓存。
                images.append(encoded.flatMap { Data(base64Encoded: $0) } ?? Data())
            default:
                unknownParts += 1
                continue
            }
        }
        var text = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        // 一个能显示的字都没有、但有认不出的 part：给一句占位，
        // 让这条消息至少在列表里存在
        if text.isEmpty && images.isEmpty && unknownParts > 0 {
            text = unknownParts == 1 ? "【附件】" : "【附件 ×\(unknownParts)】"
        }
        guard !text.isEmpty || !images.isEmpty else { return nil }
        var msg = ChatMessage(role: .me, text: text, images: images,
                              origin: .history, rpcId: rpcId)
        // **把去重键挂上。** 以前 `.me` 一个都没有 —— `engineSeq` 全文件只在
        // `appendAttempt`（assistant 那条分支）赋过值，`data.id` 一次都没被读。
        // 后果：历史页（独立 reducer）与 `session/follow` 快照（主 reducer）
        // 各建一条 `.me`，`upsert` 只按 UUID 比，认不出是同一条 ——
        // 退出会话重进，自己那句话就变成两条
        if let seq = event.seq { msg.engineSeq = seq }
        msg.engineId = event.data["id"] as? String
        return msg
    }

    // MARK: - assistant/attempt

    /// `assistant/attempt` 的正文。
    ///
    /// `AssistantStreamRecord`（源码实证）有**四种**形态，不是一种：
    ///   {type:"chunk", chunk:{type:"text-delta"|"reasoning-delta"|…, text}}
    ///   {type:"text-chunks",      time0, index, dt:[…], texts:[…]}
    ///   {type:"reasoning-chunks", time0, index, dt:[…], texts:[…]}
    ///   {type:"tool-call-chunks", time0, index, dt:[…], id, name?, args:[…]}
    /// 旧的 `HistoryParser` 只认第一种 —— 历史里真的出现批量形态时正文会整段丢。
    /// 这里四种都收。
    ///
    /// **累积还是增量**：引擎在同一条 step 上可能重复发 attempt（重试、或者
    /// 一次给全量）。不猜，用前缀关系判：
    ///   新文本以旧文本开头 → 是同一份的更完整版本，替换
    ///   旧文本以新文本开头 → 新的更短，保留旧的
    ///   互不为前缀         → 重试给出的新全量，采用新版本
    private func appendAttempt(_ event: EngineSessionEvent,
                               into delta: inout EngineReduceDelta) -> ChatMessage? {
        let key = Self.stepKey(event)
        guard !committedTextSteps.contains(key) else { return nil }
        let stream = event.data["stream"] as? [[String: Any]] ?? []

        var textParts: [Int: String] = [:]
        var thinking = ""
        var files = ReplyFile.parts(in: event.data)
        for entry in stream {
            switch entry["type"] as? String {
            case "chunk":
                if let chunk = entry["chunk"] as? [String: Any] {
                    if let file = ReplyFile(chunk) { files.append(file); continue }
                    let index = EngineJSON.int(chunk["index"]) ?? 0
                    if (chunk["type"] as? String) == "text-delta",
                       let s = chunk["text"] as? String, !s.isEmpty {
                        textParts[index, default: ""] += s
                        continue
                    }
                    if let t = chunk["type"] as? String, t.contains("reason") || t.contains("think"),
                       !Self.chunkText(chunk).isEmpty {
                        thinking += Self.chunkText(chunk)
                        continue
                    }
                    Self.takeChunk(chunk, text: &textParts[index, default: ""], thinking: &thinking)
                }
            case "text-chunks":
                textParts[EngineJSON.int(entry["index"]) ?? 0, default: ""] += (entry["texts"] as? [String] ?? []).joined()
            case "reasoning-chunks":
                thinking += (entry["texts"] as? [String] ?? []).joined()
            case "tool-call-chunks":
                // 工具行的建立走 tool/call 事件（source of truth）。
                // 这里只顺手把名字和参数拼起来当兜底信号 —— 有些版本不给 tool/call
                let id = entry["id"] as? String ?? ""
                if !id.isEmpty {
                    let args = (entry["args"] as? [String] ?? []).joined()
                    _ = startTool(callId: id,
                                  name: entry["name"] as? String ?? "",
                                  arguments: args,
                                  into: &delta)
                }
            default:
                if let file = ReplyFile(entry) { files.append(file) }
            }
        }

        let text = Self.joinTextParts(textParts.sorted { $0.key < $1.key }.map(\.value))
        return mergeReply(event, key: key, text: text, thinking: thinking, files: files)
    }

    /// 同一 index 的 delta 原样拼接。不同正文块要保留行首，否则 Markdown 标记失效。
    static func joinTextParts(_ parts: [String]) -> String {
        var result = ""
        for part in parts where !part.isEmpty {
            if !result.isEmpty, !result.hasSuffix("\n"), !part.hasPrefix("\n") { result += "\n" }
            result += part
        }
        return result
    }

    private func mergeReply(_ event: EngineSessionEvent, key: String, text: String,
                            thinking: String, files: [ReplyFile]) -> ChatMessage? {
        guard !text.isEmpty || !thinking.isEmpty || !files.isEmpty else { return nil }

        if let idx = assistantAt[key], idx < items.count, case .msg(var old) = items[idx] {
            old.text = Self.merge(old.text, text)
            if !thinking.isEmpty { old.thinking = Self.merge(old.thinking, thinking) }
            old.addReplyFiles(files)
            // 助手的一条气泡可能合并多条日志。分叉要包含最后一次已提交的更新。
            if let seq = event.seq { old.engineSeq = max(old.engineSeq ?? seq, seq) }
            items[idx] = .msg(old)
            return old
        }

        var msg = ChatMessage(role: .her, text: text, thinking: thinking, origin: .history)
        msg.id = rowID(.reply(key))
        msg.addReplyFiles(files)
        if let seq = event.seq { msg.engineSeq = seq }
        assistantAt[key] = items.count
        items.append(.msg(msg))
        return msg
    }

    /// `assistant/message`：整条消息一次性给出（有些路径只发这个）。
    /// 结构 { turn, step, message:{content:[…]}, stream:[…], usage? }
    private func appendWholeMessage(_ event: EngineSessionEvent,
                                    into delta: inout EngineReduceDelta) -> ChatMessage? {
        let step = Self.stepKey(event)
        let message = event.data["message"] as? [String: Any] ?? [:]
        let raw = message["content"] ?? event.data["content"]
        let content = raw as? [[String: Any]] ?? []
        let files = ReplyFile.parts(in: event.data)

        var parts = (raw as? String).map { [$0] } ?? []
        var thinking = ""
        for part in content {
            switch part["type"] as? String {
            case "text":
                let s = part["text"] as? String ?? ""
                if s.isEmpty { break }
                parts.append(s)
            case "reasoning":
                // **推理内容在这儿，不在 `reasoning-delta` chunk 里。**
                //
                // 引擎把思考当成 content 里的**独立 part** 发：
                //   {"type":"reasoning","text":"Still denied. So bash is blocked…"}
                // 以前这个 switch 只有 text / tool-call 两个 case，
                // reasoning 落到 `default: continue` 被直接扔掉 ——
                // 所以「设了高思考深度却一个字都没有」，而引擎那边其实一直在发。
                // 这张图里的「没认出来的 part · content/reasoning」就是证据
                thinking += part["text"] as? String ?? ""
            case "tool-call":
                let id = part["id"] as? String ?? ""
                if !id.isEmpty {
                    _ = startTool(callId: id,
                                  name: part["name"] as? String ?? "",
                                  arguments: part["arguments"] as? String ?? "",
                                  into: &delta)
                }
            default:
                continue
            }
        }
        let id = (message["id"] ?? event.data["id"]) as? String
        let identity = id.flatMap { $0.isEmpty ? nil : "id:\($0)" }
            ?? event.seq.map { "seq:\($0)" } ?? "current"
        let key = committedReplies[step]?[identity] ?? (committedReplies[step] == nil ? step : "\(step)/\(identity)")
        var text = Self.joinTextParts(parts)
        if let stream = event.data["stream"] as? [[String: Any]] {
            var indexed: [Int: String] = [:]
            for entry in stream {
                let chunk = entry["chunk"] as? [String: Any] ?? entry
                let index = EngineJSON.int(chunk["index"]) ?? 0
                switch chunk["type"] as? String {
                case "text-chunks": indexed[index, default: ""] += (chunk["texts"] as? [String] ?? []).joined()
                case "text-delta": indexed[index, default: ""] += Self.chunkText(chunk)
                default: continue
                }
            }
            let full = Self.joinTextParts(indexed.sorted { $0.key < $1.key }.map(\.value))
            // 落盘消息可能只含预览。仅当同一条记录的流确实补全该前缀时才采用它。
            if text.isEmpty || full.hasPrefix(text) { text = full }
        }
        guard let reply = mergeReply(event, key: key, text: text, thinking: thinking, files: files) else { return nil }
        committedReplies[step, default: [:]][identity] = key
        if !text.isEmpty { committedTextSteps.insert(step) }
        return reply
    }



    // MARK: - 工具

    /// `tool/call`（`SessionEventMap` 实证）：{ turn, step, callId, name, arguments }
    /// `arguments` 在 wire 上是**原样的 JSON 字符串**（引擎没替你解开）
    private func startTool(_ event: EngineSessionEvent,
                           into delta: inout EngineReduceDelta) -> ToolLine? {
        startTool(callId: event.data["callId"] as? String ?? "",
                  name: event.data["name"] as? String ?? "",
                  arguments: event.data["arguments"] as? String ?? "",
                  into: &delta)
    }

    private func startTool(callId: String,
                           name: String,
                           arguments: String,
                           into delta: inout EngineReduceDelta) -> ToolLine? {
        guard !callId.isEmpty else { return nil }
        let label = EngineChatService.toolLabel(name.isEmpty ? "工具" : name,
                                                arguments: arguments)
        if let idx = toolAt[callId], idx < items.count, case .tool(var line) = items[idx] {
            // 同一个 callId 又来了（参数在分片里补全 / 重试）：原地刷新文字，
            // 状态不动（还在跑就还是 running）
            line.text = label
            if !arguments.isEmpty { line.command = Self.prettyArguments(arguments) }
            items[idx] = .tool(line)
            return line
        }
        let line = ToolLine(id: rowID(.tool(callId)), text: label,
                            style: .running,
                            command: Self.prettyArguments(arguments))
        toolAt[callId] = items.count
        items.append(.tool(line))
        return line
    }

    /// 引擎给的 `arguments` 是一串原样 JSON（`{"command":"pwd","description":"…"}`）。
    /// 摊开给主人看的时候，能拆就把 `command` / `path` 这类字段拎出来，
    /// 拆不动就原样给 —— 别为了好看把原文吞了
    private static func prettyArguments(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return "" }
        guard let data = t.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return t
        }
        // 工具参数里最值得看的那几个键
        // 保留编辑工具提供的原始补丁或替换片段，供工作台和工具详情查看。
        if let patch = (obj["patch"] ?? obj["patchText"]) as? String, !patch.isEmpty {
            return patch
        }
        if let old = (obj["old_string"] ?? obj["oldString"]) as? String,
           let new = (obj["new_string"] ?? obj["newString"]) as? String {
            let path = (obj["file_path"] ?? obj["path"]) as? String ?? ""
            let before = old.components(separatedBy: "\n").map { "- " + $0 }
            let after = new.components(separatedBy: "\n").map { "+ " + $0 }
            return ([path] + before + after).joined(separator: "\n")
        }
        for key in ["command", "cmd", "script", "pattern", "path", "file_path", "query", "url"] {
            if let v = obj[key] as? String, !v.isEmpty { return v }
        }
        if let pretty = try? JSONSerialization.data(withJSONObject: obj,
                                                    options: [.prettyPrinted, .sortedKeys]),
           let s = String(data: pretty, encoding: .utf8) {
            return s
        }
        return t
    }

    /// `tool/result`：{ turn, step, message:{role:"tool", source:{kind:"tool",callId},
    ///   toolCallId, content:[…], isError?}, error?:{name,code,reason?}, meta? }
    private func finishTool(_ event: EngineSessionEvent,
                            into delta: inout EngineReduceDelta) -> ToolLine? {
        let message = event.data["message"] as? [String: Any] ?? [:]
        let callId = (message["toolCallId"] as? String)
            ?? ((message["source"] as? [String: Any])?["callId"] as? String)
            ?? ""
        guard !callId.isEmpty else { return nil }

        let failed = (message["isError"] as? Bool == true) || (event.data["error"] != nil)
        let reason = failed ? Self.failureReason(event.data, message: message) : nil

        // 有的版本只发 result 不发 call：补一行，别让结果凭空消失
        if toolAt[callId] == nil {
            _ = startTool(callId: callId, name: "", arguments: "", into: &delta)
        }
        guard let idx = toolAt[callId], idx < items.count, case .tool(var line) = items[idx] else {
            return nil
        }
        line.style = failed ? .failed : .done
        if let reason = reason { line.text = line.text + " · " + reason }

        // 回了什么，单独存：命令和结果在面板上要分两块，不能糊成一段
        let parts = message["content"] as? [[String: Any]] ?? []
        let output = parts.compactMap { part -> String? in
            guard (part["type"] as? String) == "text" else { return nil }
            let s = part["text"] as? String ?? ""
            return s.isEmpty ? nil : s
        }.joined(separator: "\n")
        if !output.isEmpty {
            line.result = line.result.isEmpty ? output : line.result + "\n" + output
        }
        if let reason = reason, !line.result.contains(reason) {
            line.result = line.result.isEmpty ? reason : line.result + "\n" + reason
        }

        items[idx] = .tool(line)
        return line
    }

    /// 这一轮结束了还有没收尾的工具行 —— 别让它在界面上一直转圈
    private func settleOpenTools(into delta: inout EngineReduceDelta) {
        for (_, idx) in toolAt where idx < items.count {
            guard case .tool(var line) = items[idx], line.style == .running else { continue }
            line.style = .done
            items[idx] = .tool(line)
            delta.upserts.append(.tool(line))
        }
    }

    // MARK: - 小工具

    /// `text-delta` / `reasoning-delta` / 其它分片
    static func takeChunk(_ chunk: [String: Any],
                          text: inout String,
                          thinking: inout String) {
        let type = chunk["type"] as? String ?? ""
        // **字段名不止 `text`。** 引擎的 `StreamChunk` 按类型给不同字段名，
        // 不同版本也漂过（见过 `delta` / `content` / `value`）。
        // 只认 `text` 的话，那个分片到了也会被当成空串 —— 界面上就是
        // 「思考一个字都没有」，而计数里 `reasoning-delta` 明明在涨。
        // 三个都试，谁先给非空用谁
        let body = Self.chunkText(chunk)

        switch type {
        case "text-delta":
            text += body
        case "reasoning-delta":
            thinking += body
        default:
            // 类型名变了但**带 text 字段的 reasoning/text**：按前缀兜一层。
            // 认不出来的（block-start / block-end / usage / finish /
            // tool-call-delta）本来就不带正文，走不到这里
            let low = type.lowercased()
            if body.isEmpty { break }
            if low.contains("reason") || low.contains("think") {
                thinking += body
            } else if low.contains("text") {
                text += body
            }
        }
    }

    /// 从一个分片里取正文。三种字段名都试，取第一个非空的
    static func chunkText(_ chunk: [String: Any]) -> String {
        for key in ["text", "delta", "content", "value"] {
            if let s = chunk[key] as? String, !s.isEmpty { return s }
        }
        return ""
    }

    /// 两份同源文本怎么合。
    ///
    /// 判据是「新这份跟旧的那份什么关系」：
    ///   ① **旧的整个是新的一份的开头** → 新的是累积版，替换（流式最常见）
    ///   ② **新的整个是旧的一份的开头** → 旧的更全，留着（乱序到达）
    ///   ③ **两者互不为前缀** → 两种可能，要分开：
    ///      · 旧的是新的**后半段连续内容**（`new` 里能找到整段 `old`）
    ///        → 这是重试，新版本包含旧内容，取新的
    ///      · 其余 → **这是重试产出的一段完全不同的文字，取新的**
    ///
    /// ③ 原来写的是 `old + new` —— 直接把两段拼起来。
    /// 引擎的 provider 出错会自己重试（`llm-retry`：先发一个 kind=error 的
    /// finish 分片，等一会儿再发一次），重试产出的是**另一段文字**，
    /// 于是屏幕上同一段回答连着出现两遍。这是「重试」这条路上最脏的数据。
    ///
    /// **为什么取新的而不是旧的**：重试就是「上一遍不要了」。用户要看的是
    /// 最终那份；两段都留反而更乱。同时也避免无限增长 ——
    /// 一个坏 provider 连重试五次，旧写法会拼出五份。
    ///
    /// ⚠️ 这条只在「同一条 step 又来一份完整文本」时被调（`appendAttempt` /
    /// `appendWholeMessage`）。它们各自的 `text` 是**把整条 stream 拼完**的
    /// 一整份，不是单片增量 —— 所以「互不为前缀」在这里只可能是重试。
    static func merge(_ old: String, _ new: String) -> String {
        guard !new.isEmpty else { return old }
        guard !old.isEmpty else { return new }
        if new.hasPrefix(old) { return new }
        if old.hasPrefix(new) { return old }
        // 互不为前缀 = 重试产出的新版本。取新的
        return new
    }

    /// 老记录没有轮次或步骤时，用日志身份隔开，不能把不同答案都覆盖到 -1/-1。
    private static func stepKey(_ event: EngineSessionEvent) -> String {
        let turn = EngineJSON.int(event.data["turn"])
        let step = EngineJSON.int(event.data["step"])
        if let seq = event.seq, turn == nil || step == nil { return "seq-\(seq)" }
        return "\(turn ?? -1)-\(step ?? -1)"
    }

    /// `tool/result` 失败时说人话：优先 `error.code`，其次结果正文首行
    private static func failureReason(_ data: [String: Any],
                                      message: [String: Any]) -> String? {
        if let err = data["error"] as? [String: Any] {
            for key in ["code", "reason", "name"] {
                if let s = err[key] as? String, !s.isEmpty {
                    return EngineChatService.oneLine(s, limit: 40)
                }
            }
            return "工具报错"
        }
        if message["isError"] as? Bool == true {
            for part in (message["content"] as? [[String: Any]] ?? []) {
                if let s = part["text"] as? String, !s.isEmpty {
                    return EngineChatService.oneLine(s, limit: 40)
                }
            }
            return "工具报错"
        }
        return nil
    }

    /// 这一类事件**永远不上气泡、也不算未知**：引擎内部账本、给模型的系统提示、
    /// 投影快照。列在这儿是明确的"我们知道它，故意不画"
    ///
    /// 上半段是本文件实测见过的（隔离实例 3984 的真实日志），
    /// 下半段按 `KNOWN_SESSION_EVENT_TYPES` 补全
    static let silentTypes: Set<String> = [
        // —— 实测见过 ——
        "permission/preset", "sandbox/mode", "approval/policy",
        "agent/inbox/spliced", "system/message",
        "request/header", "request/context",
        "session/title", "session/title-llm-request",
        "agent-preset/selected", "model/selection", "working-directory/change",
        // —— 引擎声明过、但跑不到界面上的 ——
        "session/end-seed", "developer/message",
        // **`compaction/start` 还是不画**：那只是「要压了」，
        // 压完才有话可说（结果在 `compaction/summary` / `end` / `prune` 里，
        // 上面那三个 case 已经接了）
        "compaction/start",
        "feedback/message-delete", "feedback/message-put", "feedback/record",
        "goal/change", "hook/invoked", "hook/result",
        "image/offload", "job/registered", "job/settled",
        "llm/retry", "llm/retry-started",
        "plan/mode", "schedule/change",
        "session-log-deepseek/delivery-accepted",
        "subagent/catalog", "subagent/descriptor", "subagent/model-selection-policy",
        "team/member", "team/message/delivered", "team/message/queued", "team/mode", "team/task",
        "todo/write", "deliverables/presented",
        "tool-workflow/agent-end", "tool-workflow/agent-start",
        "tool-workflow/run-end", "tool-workflow/run-start",
        "tool/ptc-dispatch", "tool/ptc-dispatch-start",
        "web/deepseek-search-llm-request", "workspace/changes",
        "command/done", "command/run"
    ]
}

// MARK: - JSON 取值（JSONSerialization 把布尔也桥成 NSNumber，别把 true 当数字）

enum EngineJSON {

    // JSONSerialization 把数字 0/1 也桥接成能转 Bool 的 NSNumber，按 CF 类型区分。
    private static func numeric(_ value: Any?) -> NSNumber? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n
    }

    static func int(_ any: Any?) -> Int? {
        if let n = numeric(any) { return n.intValue }
        if let s = any as? String { return Int(s) }
        return nil
    }

    static func double(_ any: Any?) -> Double? {
        if let n = numeric(any), n.doubleValue.isFinite { return n.doubleValue }
        if let s = any as? String, let d = Double(s), d.isFinite { return d }
        return nil
    }
}

// MARK: - 自检
//
// 规矩：**断言的是真实抓到的 record**，不是手编的。
//
// 数据放在 `Resources/fixtures/` 里，跟设置页那轮存 `settings-describe.json`
// 一个路子 —— 原样 JSON 落成文件，比在源码里转义一遍可信（也免得一长串
// 引号把括号自检工具带偏）：
//   session-page-records.real.json       隔离实例 3984 上 `session/page` 的原样回包
//                                        （会话 `session-7cb30b62-…`，`maxMessages:200`，
//                                        共 20 条、`hasMore:false`），按 seq 挑了 8 条
//   session-page-records.synthetic.json  **合成**的，明确标了不是实测
//                                        （没 API key → 引擎不会真调工具、也没有审批）
// 以前整段包在 `#if DEBUG` 里 —— 结果 Release 包（也就是主人手机上的那个）
// 一个字都不编，自检等于没写。现在 release 也编，启动跑一遍，
// 结果摆到「设置 → 引擎」页，主人装上就能看见哪条红了，不用等我翻日志
enum EngineEventReducerSelfCheck {

    /// 从 bundle 里读 fixture。读不到就是 nil —— 那种情况**报失败**，
    /// 不许静默当成"全过"
    static func records(_ name: String) -> [[String: Any]]? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "fixtures")
                ?? Bundle.main.url(forResource: name, withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj["records"] as? [[String: Any]]
    }

    static func textItems(_ items: [ChatItem]) -> [(String, String)] {
        items.compactMap { item in
            guard case .msg(let m) = item else { return nil }
            return (m.role == .me ? "me" : "her", m.text)
        }
    }

    static func toolItems(_ items: [ChatItem]) -> [(String, String)] {
        items.compactMap { item in
            guard case .tool(let t) = item else { return nil }
            let style: String
            switch t.style {
            case .running: style = "running"
            case .done: style = "done"
            case .failed: style = "failed"
            }
            return (style, t.text)
        }
    }

    /// 跑一遍所有断言，返回失败项（空 = 全过）
    static func run() -> [String] {
        var failures: [String] = []

        func check(_ ok: Bool, _ what: String) {
            if !ok { failures.append(what) }
        }

        failures.append(contentsOf: TaskReportCheck.run())
        failures.append(contentsOf: replayChecks())

        let probe = EngineEventReducer()
        func start(_ seq: Int) -> EngineSessionEvent? {
            EngineSessionEvent(record: ["type": "turn/start", "seq": NSNumber(value: seq)])
        }
        if let old = start(9000), let first = start(0), let next = start(1) {
            probe.feed(old)
            probe.reset()
            probe.feed(first)
            probe.feed(next)
            check(first.seq == 0 && next.seq == 1 && probe.maxSeq == 1, "换会话后保留新日志的 0、1，清掉旧游标")
            check(EngineJSON.int(NSNumber(value: true)) == nil, "不能把布尔值当序号")
        } else {
            failures.append("解析游标测试事件失败")
        }

        guard let realJSON = records("session-page-records.real") else {
            failures.append("读不到 fixtures/session-page-records.real.json —— 自检等于没跑")
            return failures
        }
        guard let syntheticJSON = records("session-page-records.synthetic") else {
            failures.append("读不到 fixtures/session-page-records.synthetic.json")
            return failures
        }

        // ① 真实 8 条 → 只应有 1 条气泡（主人那句），state 是 failed
        let r = EngineEventReducer()
        for record in realJSON {
            guard let event = EngineSessionEvent(record: record) else {
                failures.append("真实 record 解不开：\(record)")
                continue
            }
            r.feed(event)
        }
        let texts = textItems(r.items)
        check(texts.count == 1, "真实 8 条应只出 1 条气泡，实际 \(texts.count) 条：\(texts)")
        check(texts.first?.0 == "me", "那一条应是主人说的（me），实际 \(texts.first?.0 ?? "nil")")
        check(texts.first?.1 == "observe 探针：一句话", "那一条正文不对：\(texts.first?.1 ?? "nil")")
        check(toolItems(r.items).isEmpty, "真实数据里没有工具调用，不该出工具行")
        if case .failed(let reason) = r.state {
            check(reason.contains("no API key"), "失败原因应带引擎原话，实际：\(reason)")
        } else {
            failures.append("turn/end kind=error，state 应是 .failed，实际 \(r.state)")
        }
        // elapsed：turn/start 1796821528752 → turn/end 1796821529082 = 330ms
        check(r.elapsedMs == 330.0,
              "elapsed 应是 330ms（引擎时间戳算出来的），实际 \(r.elapsedMs.map { String($0) } ?? "nil")")
        check(r.unknownTypes.isEmpty, "真实这 8 条全认识，不该有未知类型：\(r.unknownTypes)")

        // ② 幂等：同一批再喂一遍，一条都不许变
        let before = textItems(r.items)
        let beforeState = r.state
        for record in realJSON {
            guard let event = EngineSessionEvent(record: record) else { continue }
            let delta = r.feed(event)
            check(delta.upserts.isEmpty,
                  "幂等失败：重喂 \(event.type) seq=\(event.seq.map { String($0) } ?? "nil") 又产出了 \(delta.upserts.count) 条")
        }
        // 元组数组不能直接 `==`（元组不遵循 Equatable，Swift 5.9 也不行），
        // 拼成字符串再比。分隔符用 U+001F，正文里不会出现
        check(textItems(r.items).map { "\($0.0)\u{1F}\($0.1)" }
                == before.map { "\($0.0)\u{1F}\($0.1)" },
              "幂等失败：重喂之后气泡变了")
        check(r.state == beforeState, "幂等失败：重喂之后状态变了")

        // ③ 合成的工具链路
        let t = EngineEventReducer()
        for record in syntheticJSON {
            guard let event = EngineSessionEvent(record: record) else {
                failures.append("合成 record 解不开：\(record)")
                continue
            }
            t.feed(event)
        }
        let tt = textItems(t.items)
        check(tt.count == 1 && tt[0].0 == "her", "合成数据应出 1 条 her 气泡，实际 \(tt)")
        check(tt.first?.1 == "你好，主人", "text-chunks 批量形态没拼对：\(tt.first?.1 ?? "nil")")
        let tools = toolItems(t.items)
        check(tools.count == 1, "应出 1 条工具行，实际 \(tools.count)")
        check(tools.first?.0 == "done", "工具收尾后应是 done，实际 \(tools.first?.0 ?? "nil")")
        check(tools.first?.1.contains("pwsh") == true, "工具行里应有工具名 pwsh：\(tools.first?.1 ?? "nil")")
        check(t.state == .idle, "completed 收尾后应是 idle，实际 \(t.state)")

        // ④ 未知事件要留痕，但不许动界面
        let u = EngineEventReducer()
        let unknown: [String: Any] = ["type": "event",
                                      "event": ["type": "brand-new/thing",
                                                "seq": 1, "time": 1, "data": [String: Any]()]]
        if let event = EngineSessionEvent(record: unknown) {
            let d = u.feed(event)
            check(d.upserts.isEmpty, "未知事件不该产出气泡")
            check(u.unknownTypes == ["brand-new/thing"], "未知事件应记进 unknownTypes：\(u.unknownTypes)")
        }


        // ⑦ **推理内容走的是 content 里的独立 part，不是 chunk 里的 reasoning-delta**
        //
        // 实测（06:49 那一屏「没认出来的事件」）引擎发的是：
        //   {"type":"reasoning","text":"Still denied. So bash is blocked…"}
        // 挂在 `assistant/message` 的 `message.content` 数组里。
        // 以前的 switch 只有 text / tool-call，reasoning 掉进 default 被扔掉 ——
        // 这就是「设了高思考深度却一个字都没有、而同一条消息在云端 API 那边显示正常」的全部原因。
        // 这条自检盯着它，谁再把 case 删了会立刻红。
        let th = EngineEventReducer()
        let withReasoning: [String: Any] = ["event": [
            "type": "assistant/message", "seq": 950, "time": 950.0,
            "data": [
                "turn": 1, "step": 1,
                "message": ["content": [
                    ["type": "reasoning", "text": "先看 22 开没开"],
                    ["type": "text", "text": "好"]
                ]]
            ]
        ]]
        if let event = EngineSessionEvent(record: withReasoning) {
            th.feed(event)
            let her = th.items.compactMap { item -> ChatMessage? in
                guard case .msg(let m) = item, m.role == .her else { return nil }
                return m
            }
            check(her.count == 1, "带 reasoning 的 assistant/message 应出 1 条 her 气泡，实际 \(her.count)")
            check(her.first?.thinking == "先看 22 开没开",
                  "reasoning part 没进 thinking（「想过 N 字」永远不出现就是这儿）：实际 \(her.first?.thinking ?? "nil")")
            check(her.first?.text == "好",
                  "正文应只包含 text part：实际 \(her.first?.text ?? "nil")")
        } else {
            failures.append("reasoning 用的那条 record 解不开")
        }

        // ⑧ **思考分片的字段名不止 `text`。**
        //
        // 只认 `chunk["text"]` 的写法有个静默失败：分片确实到了
        // （`chunkCounts["reasoning-delta"]` 在涨），但字段叫 `delta` / `content`
        // ——拿不到值就是空串，拼进 thinking 之后等于什么都没加。
        // 界面上表现正是「思考全部折叠、一个字都不出来」，而计数看着正常。
        let alt = EngineEventReducer()
        let altRecord: [String: Any] = ["event": [
            "type": "assistant/attempt", "seq": 960, "time": 960.0,
            "data": ["turn": 1, "step": 1, "stream": [
                ["type": "chunk", "chunk": ["type": "reasoning-delta", "delta": "换个字段名也得认"]],
                ["type": "chunk", "chunk": ["type": "thinking-delta", "content": "连类型名漂了也要认"]]
            ]]
        ]]
        if let event = EngineSessionEvent(record: altRecord) {
            alt.feed(event)
            let her = alt.items.compactMap { item -> ChatMessage? in
                guard case .msg(let m) = item, m.role == .her else { return nil }
                return m
            }
            check(her.count == 1, "只有思考分片时也该出一条 her 气泡，实际 \(her.count)")
            let think = her.first?.thinking ?? ""
            check(think.contains("换个字段名也得认"),
                  "`delta` 字段没认出来：实际 \(think)")
            check(think.contains("连类型名漂了也要认"),
                  "`thinking-delta` 这个类型名没认出来：实际 \(think)")
        } else {
            failures.append("字段名兼容用的那条 record 解不开")
        }

        return failures
    }

    private static func replayChecks() -> [String] {
        let reducer = EngineEventReducer()
        func attempt(_ texts: [String], seq: Int? = nil) -> EngineSessionEvent? {
            let stream: [[String: Any]] = [["type": "text-chunks", "texts": texts, "index": 1]]
            let data: [String: Any] = ["turn": 1, "step": 2, "startedAfterSeq": 2010, "stream": stream]
            var record: [String: Any] = ["type": "assistant/attempt", "data": data]
            if let seq { record["seq"] = seq }
            return EngineSessionEvent(record: record)
        }
        guard let first = attempt(["甲"]), let live = attempt(["甲", "乙"]),
              let final = attempt(["甲乙", "丙"], seq: 2011),
              let older = EngineSessionEvent(record: ["type": "assistant/message", "seq": 1,
                                                       "data": ["content": "前一条"]]),
              let end = EngineSessionEvent(record: ["type": "turn/end", "seq": 2012,
                                                     "data": ["reason": ["kind": "max-tokens"]]]) else {
            return ["重连测试记录解析失败"]
        }
        reducer.feed(first)
        reducer.feed(live)
        let liveRow = reducer.items.last?.id
        var page = [older]
        #if DEBUG
        // 长历史仅在调试版跑，避免拖慢后台快捷指令冷启动。
        page += (2...2010).compactMap { EngineSessionEvent(record: ["type": "request/context", "seq": $0]) }
        #endif
        reducer.rebuild(inserting: page)
        guard liveRow != nil, liveRow == reducer.items.last?.id else { return ["翻页改变了正在阅读的消息 ID"] }
        guard textItems(reducer.items).map({ $0.1 }) == ["前一条", "甲乙"] else {
            return ["翻页时丢失旧消息或正在生成的正文"]
        }
        reducer.feed(final)
        reducer.feed(end)
        reducer.rebuild(inserting: [older, final, end])
        guard textItems(reducer.items).map({ $0.1 }) == ["前一条", "甲乙丙"],
              reducer.items.count == 3, case .note(let note) = reducer.items.last,
              note.text.contains("输出上限") else { return ["落盘去重或输出上限提示失败"] }
        let rendered = EngineEventReducer()
        func committed(_ seq: Int, _ id: String, _ content: [[String: String]]) -> EngineSessionEvent? {
            let message: [String: Any] = ["id": id, "content": content]
            let data: [String: Any] = ["turn": 1, "step": 2, "message": message]
            return EngineSessionEvent(record: ["type": "assistant/message", "seq": seq, "data": data])
        }
        guard let header = committed(21, "a", [["type": "text", "text": "前言"], ["type": "text", "text": "## 标题"]]),
              let tail = committed(22, "b", [["type": "text", "text": "尾段"]]),
              let body = attempt(["完整", "正文"], seq: 19),
              let partial = committed(20, "p", [["type": "reasoning", "text": "过程"]]) else {
            return ["多段消息测试记录解析失败"]
        }
        rendered.feed(partial)
        rendered.feed(header)
        rendered.feed(tail)
        rendered.feed(live)
        rendered.rebuild(inserting: [body, header])
        guard textItems(rendered.items).map({ $0.1 }) == ["完整正文", "前言\n## 标题", "尾段"] else {
            return ["同一步多消息、倒序翻页或 Markdown 边界丢失"]
        }
        let delayed = EngineEventReducer()
        delayed.feed(partial)
        delayed.feed(first)
        delayed.feed(live)
        guard textItems(delayed.items).map({ $0.1 }) == ["甲乙"] else {
            return ["仅有过程的消息阻断了后续正文"]
        }
        let short: [String: Any] = ["turn": 1, "step": 2, "id": "p", "content": "甲乙",
                                    "stream": final.data["stream"] ?? []]
        guard let preview = EngineSessionEvent(record: ["type": "assistant/message", "seq": 2011, "data": short])
        else { return ["预览记录解析失败"] }
        delayed.feed(preview)
        delayed.rebuild()
        guard textItems(delayed.items).map({ $0.1 }) == ["甲乙丙"] else {
            return ["落盘预览截断了同一条记录的完整流"]
        }
        #if DEBUG
        let table = MarkdownTableModel.parse("|列一|列二|\n|---|---|\n甲|乙\n丙")
        guard table?.rows == [["甲", "乙"], ["丙", ""]] else { return ["两列表格短行被丢弃"] }
        let blocks = MessageMarkdown.parse("## 标题\n\n- 列表\n\n~~~swift\nlet i = 1\n~~~\n\n$$x^2$$\n\n![图](https://example.org/image.png)")
        guard blocks.count == 5, case .paragraph(_, level: 2) = blocks[0],
              case .item = blocks[1], case .code = blocks[2], case .formula = blocks[3],
              case .media = blocks[4] else { return ["富文本分块回归"] }
        #endif
        return []
    }

    /// 启动时跑一遍（只在 DEBUG 里，release 不编译这段）
    static func report() {
        let failures = run()
        if failures.isEmpty {
            print("[EngineEventReducer] selfCheck 全过：真实 8 条 + 合成 4 条，幂等/过滤/工具/失败态都对")
        } else {
            print("[EngineEventReducer] selfCheck 失败 \(failures.count) 项：")
            for f in failures { print("  · \(f)") }
        }
    }
}
