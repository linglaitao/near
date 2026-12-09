import Foundation

// MARK: - 会话历史（只读回放）
//
// 为什么单开一个文件：
//   `EngineState` 已经承载「会话列表镜像 + HTTP 客户端 + 字段探测」，再往里塞
//   历史分页和一套事件解析，那个类会奔着两千行去。历史这一半的生命周期也不一样：
//   列表是"全量、一条"、历史是"按会话、一页一页"。
//
// 协议（实测，不是猜的。隔离实例 3986 上真发过请求）：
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
// **噪声必须滤掉**：一次对话里 user/message 会来好几条，其中 `source.kind` 是
// `runtime-context` / `time-context` 的是引擎自己灌进去的上下文（system-reminder、
// 技能清单、时间戳），不是主人说的话。实测第一条会话 4 条 user/message 里只有
// 1 条是 `kind:"user"`，其余全是注入。不滤的话界面上全是几千字的系统提示。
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
        let records = value["records"] as? [[String: Any]] ?? []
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
            guard case .msg(let m) = item else { return nil }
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
    /// 本页最小事件的 seq。往更早翻页时原样传回去（`beforeSeq` 是排他的）
    var oldestSeq: Int?
    /// 引擎明确说还有没有更早的
    var hasMore = false
    /// 这一页原始 record 条数（诊断用：0 条 = 引擎这会话真没记录）
    var rawCount = 0
}

// MARK: - 解析

/// 把 `session/page` 的 records 还原成界面上那一串气泡。
///
/// 纯函数、不碰网络，方便单独核对：给它一堆真实抓到的 record，看吐出来什么。
enum HistoryParser {

    static func parse(records: [[String: Any]]) -> EngineHistoryPage {
        var page = EngineHistoryPage()

        /// (turn, step) → 正在拼的那条她的气泡在数组里的下标
        var assistantAt: [String: Int] = [:]
        /// callId → 工具行在数组里的下标
        var toolAt: [String: Int] = [:]

        for record in records {
            guard let event = record["event"] as? [String: Any] else { continue }
            let seq = intValue(event["seq"])
            if let seq = seq {
                page.oldestSeq = min(page.oldestSeq ?? seq, seq)
            }
            let type = event["type"] as? String ?? ""
            let data = event["data"] as? [String: Any] ?? [:]

            switch type {
            case "user/message":
                guard let text = userText(data) else { continue }
                page.items.append(.msg(ChatMessage(role: .me, text: text, origin: .history)))

            case "assistant/attempt":
                appendAttempt(data, into: &page.items, at: &assistantAt)

            case "assistant/message":
                appendMessage(data, into: &page.items, at: &assistantAt)

            case "tool/call":
                let callId = data["callId"] as? String ?? ""
                guard !callId.isEmpty else { continue }
                let label = EngineChatService.toolLabel(data["name"] as? String ?? "工具",
                                                        arguments: data["arguments"] as? String ?? "")
                if let idx = toolAt[callId] {
                    page.items[idx] = .tool(ToolLine(id: page.items[idx].id, text: label, style: .running))
                } else {
                    let line = ToolLine(text: label, style: .running)
                    toolAt[callId] = page.items.count
                    page.items.append(.tool(line))
                }

            case "tool/result":
                let msg = data["message"] as? [String: Any] ?? [:]
                let callId = (msg["toolCallId"] as? String)
                    ?? ((msg["source"] as? [String: Any])?["callId"] as? String)
                    ?? ""
                guard !callId.isEmpty else { continue }
                let failed = (msg["isError"] as? Bool == true) || (data["error"] != nil)
                if let idx = toolAt[callId] {
                    // 认领：同一行从 running 换成 done / failed，位置不动
                    let existing = page.items[idx].id
                    let text = labelOf(page.items[idx])
                    page.items[idx] = .tool(ToolLine(id: existing, text: text,
                                                     style: failed ? .failed : .done))
                }

            default:
                // session/title、turn/*、step/*、request/header、request/context、
                // agent/inbox/spliced、system/message、permission/*、sandbox/*、
                // approval/* 都不上气泡 —— 它们要么是引擎内部账本，要么是给模型的
                // 系统提示。**报错事件（turn/end 里的 reason.error）也不渲染**：
                // 隔离实例没 key 时每条消息都会带一条 MISSING_CREDENTIAL，
                // 画出来就是一屏"出错了"，那不是主人说过的话
                continue
            }
        }

        return page
    }

    // MARK: 单个事件的解析

    /// 主人真发的那句话。`source.kind` 不是 `user` 的一律当注入的上下文
    private static func userText(_ data: [String: Any]) -> String? {
        let source = data["source"] as? [String: Any]
        let kind = source?["kind"] as? String
        // 没有 source 的（老格式）按主人发的算
        if let kind = kind, kind != "user" { return nil }

        let content = data["content"] as? [[String: Any]] ?? []
        var parts: [String] = []
        for part in content {
            switch part["type"] as? String {
            case "text":
                if let t = part["text"] as? String, !t.isEmpty { parts.append(t) }
            case "image":
                // 历史里图片只留了个记录，正文读不回来（引擎那边是附件）
                parts.append("【图片】")
            default:
                continue
            }
        }
        let text = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// `assistant/attempt`：正文和思考都是增量分片，攒到同一条气泡里
    private static func appendAttempt(_ data: [String: Any],
                                      into items: inout [ChatItem],
                                      at map: inout [String: Int]) {
        let key = stepKey(data)
        let stream = data["stream"] as? [[String: Any]] ?? []

        var text = ""
        var thinking = ""
        for entry in stream {
            if let chunk = entry["chunk"] as? [String: Any] {
                switch chunk["type"] as? String {
                case "text-delta":
                    text += chunk["text"] as? String ?? ""
                case "reasoning-delta":
                    thinking += chunk["text"] as? String ?? ""
                default:
                    // finish（含错误收尾）之类：没有正文可拼
                    continue
                }
                continue
            }
            // 工具分片在 surface 上是单独事件（tool/call），这里不重复建行
        }

        if text.isEmpty && thinking.isEmpty {
            // 这一 attempt 只有 finish/error —— 别建一条空气泡
            return
        }

        if let idx = map[key] {
            guard case .msg(let old) = items[idx] else { return }
            // 同一 turn/step 重试：只有一个真有内容时用有内容的那次
            var merged = old
            if !text.isEmpty { merged.text = text }
            if !thinking.isEmpty { merged.thinking = thinking }
            items[idx] = .msg(merged)
            return
        }

        let msg = ChatMessage(role: .her, text: text, thinking: thinking, origin: .history)
        map[key] = items.count
        items.append(.msg(msg))
    }

    /// `assistant/message`：整条消息一次性给出（老版本 / 兜底路径）
    private static func appendMessage(_ data: [String: Any],
                                      into items: inout [ChatItem],
                                      at map: inout [String: Int]) {
        let key = stepKey(data)
        let message = data["message"] as? [String: Any] ?? [:]
        let content = message["content"] as? [[String: Any]] ?? []

        var text = ""
        for part in content where (part["type"] as? String) == "text" {
            text += part["text"] as? String ?? ""
        }
        if text.isEmpty { return }

        if let idx = map[key], case .msg(let old) = items[idx] {
            // 已经由 attempt 拼出来了：优先留更长的那份（同一个 step 的完整文本）
            if old.text.count >= text.count { return }
            items[idx] = .msg(ChatMessage(id: old.id, role: .her, text: text,
                                          thinking: old.thinking, origin: .history))
            return
        }
        let msg = ChatMessage(role: .her, text: text, origin: .history)
        map[key] = items.count
        items.append(.msg(msg))
    }

    // MARK: 小工具

    private static func stepKey(_ data: [String: Any]) -> String {
        "\(intValue(data["turn"]) ?? -1)-\(intValue(data["step"]) ?? -1)"
    }

    private static func labelOf(_ item: ChatItem) -> String {
        if case .tool(let t) = item { return t.text }
        return "工具"
    }

    private static func intValue(_ any: Any?) -> Int? {
        guard let any = any, !(any is Bool) else { return nil }
        if let n = any as? Int { return n }
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String { return Int(s) }
        return nil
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
