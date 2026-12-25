import Foundation

// MARK: - 会话历史（只读回放）
//
// 为什么单开一个文件：
//   `EngineState` 已经承载「会话列表镜像 + HTTP 客户端 + 字段探测」，再往里塞
//   历史分页和一套事件解析，那个类会奔着两千行去。历史这一半的生命周期也不一样：
//   列表是"全量、一条"、历史是"按会话、一页一页"。
//
// 协议（实测，不是猜的。隔离实例 3986 / 3984 上真发过请求）：
//   POST /api/session/page
//   args: {"request":{"address":{"kind":"session","sessionId":"session-…"},
//                     "maxMessages": 20, "beforeSeq": <?>}}
//   → {"cursor": 27, "hasMore": true, "records":[
//        {"type":"event","event":{"type":"user/message","seq":8,"time":1796779399857,
//                                 "data":{…},"surfaceOp":"append"}}, …]}
//
//   实测要点：
//   · `maxMessages` 的**单位是消息条数**，不是事件条数 —— maxMessages:6 回了 20 条 record
//     （中间夹着 request/header、request/context、session/title…）
//   · `beforeSeq` 是**排他的**：传 14 回来的是 seq 0…13，所以"往更早翻一页"直接传
//     本页最小 seq，不用减一
//   · `hasMore` 会明确告诉你到头了（回 seq 0 那页时为 false），不用自己猜
//   · `cursor` 是**整条日志的末尾 seq**，不是本页末尾，别拿它当分页游标
//   · 同一条会话被别的进程占着写时读是允许的（写才会回 `session/writer-held`）
//
//   **实测（3984，本轮）**：`session/observeEvent` **不回放已落盘的历史** ——
//   订阅一条有 20 条记录的会话，不发 prompt 时 8 秒内收到 **0 条事件**。
//   所以历史只能靠这条分页接口，实时只推订阅之后的新事件。两条路天然不重叠，
//   边界上偶尔重叠的那几条靠 `seq` 去重（reducer 负责）。
//
// 消息在历史里的长相（实测抓到的原始帧）：
//   user/message   {"content":[{"type":"text","text":"回复一个字：好"}],
//                   "source":{"kind":"user","rpcId":"…"},"role":"user","id":"…"}
//   assistant/attempt {"turn":1,"step":1,"stream":[{"type":"chunk","time":…,
//                       "chunk":{"type":"text-delta","text":"…"}}]}
//   assistant/message {"message":{"content":[{"type":"text","text":"…"}]}}
//   tool/call      {"callId":"toolu_…","name":"pwsh","arguments":"{…}"}
//   tool/result    {"message":{"toolCallId":"toolu_…","content":[{"type":"text","text":"…"}],
//                             "isError":false}}
//   session/title  {"title":"…","messageSeqs":[8],"source":{"kind":"fallback"}}
//
// **噪声必须滤掉**：一次对话里 user/message 会来好几条，`source.kind` 不是
// `"user"` 的全是引擎自己灌进去的上下文。实测一条会话里出现过四种 kind：
// `user` / `runtime-context` / `skill-catalog` / `time-context`——
// 4 条 user/message 里只有 1 条是主人真说的。规则在
// `EngineEventReducer.userMessage`，**只有它一处**，别在这儿再写一遍。
@MainActor
final class EngineHistory {

    static let shared = EngineHistory()

    private init() {}

    /// 拉一页。
    ///
    /// - Parameters:
    ///   - sessionId: 引擎的 `session-…`，不是 App 本地那个 uuid
    ///   - beforeSeq: 传本页 `oldestSeq` 取更早一页；nil = 取最新一页
    ///   - limit: **消息条数**上限（引擎按消息算，不按事件算）
    func load(sessionId: String, beforeSeq: Int?, limit: Int = 30) async throws -> EngineHistoryPage {
        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else {
            throw HistoryFailure.notRunning
        }
        guard !sessionId.isEmpty else { throw HistoryFailure.noSession }

        var request: [String: Any] = [
            "address": ["kind": "session", "sessionId": sessionId],
            "maxMessages": limit
        ]
        if let beforeSeq = beforeSeq {
            request["beforeSeq"] = beforeSeq
        }

        let reply = try await EngineState.shared.httpClient.call(
            base: base,
            token: token,
            endpoint: "session/page",
            args: ["request": request]
        )

        guard let value = reply.value as? [String: Any] else {
            throw HistoryFailure.badPayload("session/page 回的不是对象")
        }
        guard let records = value["records"] as? [[String: Any]] else {
            throw HistoryFailure.badPayload("session/page 缺少有效的 records 数组")
        }
        var page = HistoryParser.parse(records: records)
        page.rawCount = records.count
        page.hasMore = (value["hasMore"] as? Bool) ?? false
        return page
    }

    /// 只取"最后一条像人话的消息"，给列表页做摘要。
    ///
    /// 为什么要单开一条：列表里 `session/list` 只给 `updatedAt` 和
    /// `projections.sessionListMetadata.lastPromptAt`，**没有最后一条消息的正文**
    /// （实测整条 item 里没有 preview/summary/snippet 之类字段）。
    /// 摘要只能从事件里捞。
    ///
    /// 为什么 `limit` 是 6 而不是 2：`maxMessages` 数的是**消息条数**，而一轮对话里
    /// user/message 往往有好几条是引擎注入的上下文。**实测**同一条会话：
    ///   maxMessages=2 → 拿回 seq 10、11（全是注入），真人那句（seq 8）被切掉
    ///   maxMessages=3 → 仍然一条真话都没有
    ///   maxMessages=4 → 拿回 seq 8…19，真人那句在里面 ✓
    /// 所以给 6 留点余量（带工具调用的回合消息更多）
    func lastMessageSummary(sessionId: String) async throws -> String? {
        let page = try await load(sessionId: sessionId, beforeSeq: nil, limit: 6)
        // 从后往前找第一条有字的（她说的优先，其次主人说的）
        let texts = page.items.compactMap { item -> ChatMessage? in
            guard case .msg(var m) = item else { return nil }
            if m.text.isEmpty, let file = m.replyFiles.first {
                m.text = (file.image ? "【图片】" : "【文件】") + file.name
            }
            return m.text.isEmpty ? nil : m
        }
        if let her = texts.last(where: { $0.role == .her }) { return her.text }
        return texts.last?.text
    }
}

// MARK: - 一页历史

/// 一页历史解析出来的东西。
///
/// 放在顶层而不是 `EngineHistory` 里：`EngineHistory` 是 `@MainActor` 的，
/// 解析器（`HistoryParser`）是纯函数，不该为了拿一个返回类型就被拖进主 actor
struct EngineHistoryPage {
    /// 从旧到新，直接喂给 `ChatView`
    var items: [ChatItem] = []
    /// 这一页的原始 records。**给主 reducer 重放用。**
    ///
    /// 历史和实时必须落进同一本 `seenSeqs`：`session/follow` 的首帧快照
    /// 会把同一段日志再喂一遍，两份各用独立实例的话，同一条 `user/message`
    /// 会被建成两个 UUID 不同的气泡 —— 那就是「退出会话重进，自己那句两条」
    var records: [[String: Any]] = []
    /// 本页最小事件的 seq。往更早翻页时原样传回去（`beforeSeq` 是排他的）
    var oldestSeq: Int?
    /// 引擎明确说还有没有更早的
    var hasMore = false
    /// 这一页原始 record 条数（诊断用：0 条 = 引擎这会话真没记录）
    var rawCount = 0
    /// 这一页里 reducer 没认出来的事件类型。非空就说明引擎加了新东西，
    /// 界面上少了内容 —— 别静默
    var unknownTypes: [String] = []
}

// MARK: - 解析

/// 把 `session/page` 的 records 还原成界面上那一串气泡。
///
/// **这里不再有第二套解析**：全部委托给 `EngineEventReducer` ——
/// 实时流走的是同一个 reducer，两条路必然产出一致的结果。
/// 这个 enum 只是"把一批 records 变成一页"的适配层。
enum HistoryParser {

    static func parse(records: [[String: Any]]) -> EngineHistoryPage {
        var page = EngineHistoryPage()
        // 原始 records 一并带出去：`loadHistoryPage(reset:)` 要拿它喂主 reducer
        page.records = records
        let reducer = EngineEventReducer()

        for record in records {
            guard let event = EngineSessionEvent(record: record) else { continue }
            if let seq = event.seq {
                page.oldestSeq = min(page.oldestSeq ?? seq, seq)
            }
            reducer.feed(event)
        }

        page.items = reducer.items
        page.unknownTypes = reducer.unknownTypes
        return page
    }
}

// MARK: - 错误

enum HistoryFailure: LocalizedError {

    case notRunning
    case noSession
    case badPayload(String)

    var errorDescription: String? {
        switch self {
        case .notRunning:
            return "引擎没跑，拉不到历史"
        case .noSession:
            return "这条会话没有引擎 sessionId"
        case .badPayload(let why):
            return "历史回包对不上：\(why)"
        }
    }

    /// 给界面看的一句话。连不上要说得明白 —— 不许静默空白
    static func describe(_ error: Error) -> String {
        if let failure = error as? HistoryFailure {
            return failure.errorDescription ?? "拉不到历史"
        }
        if let failure = error as? EngineStateFailure {
            return failure.message
        }
        if let urlError = error as? URLError {
            return "连不上引擎：\(urlError.localizedDescription)"
        }
        return error.localizedDescription
    }
}
