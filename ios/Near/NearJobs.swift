import Foundation
import Combine

// MARK: - 后台任务（engine job roster）
//
// 2026-12-19 · 路线图第③段补的「后台任务」。
//
// 引擎这边 `job/list` 是条**流**（WebSocket `remote.mux` 上的逻辑流）：
//   open { endpoint: "job/list", payload: { args: { request: { sessionId } } } }
//   ← { type:"item", value:{ type:"rows", jobs:[…] } }   （整份替换，每次生命周期变化推一次）
// 每条 job 的字段（typert schema 实证）：
//   id / kind / label / owner / status(running|stopping|completed|failed|killed)
//   progress / detail / startedAt / finishedAt / output{ total, earliest }
//
// 这里只做两件事：**存引擎刚推的那份名单**（不自己攒、不自己猜状态），
// 以及转手 `job/kill`（「按人的名义杀掉」）。
//
// 名单除了「状态行那颗胶囊」之外还开一张小页（ChatView 的 `jobsSheet`），
// 主人能看到到底有几个在跑、跑到哪、为什么停的，并且可以点「停掉」。

struct NearJob: Identifiable, Equatable {
    var id: String
    var kind: String
    var label: String
    /// running / stopping / completed / failed / killed
    var status: String
    var progress: String = ""
    var detail: String = ""
    /// epoch ms（引擎给的）
    var startedAt: Double?
    var finishedAt: Double?

    var isLive: Bool { status == "running" || status == "stopping" }

    var statusLine: String {
        switch status {
        case "running": return "在跑"
        case "stopping": return "正在停"
        case "completed": return "完成"
        case "failed": return "失败"
        case "killed": return "被停掉"
        default: return status.isEmpty ? "状态未知" : status
        }
    }
}

@MainActor
final class NearJobs: ObservableObject {

    static let shared = NearJobs()

    @Published private(set) var jobs: [NearJob] = []
    /// 引擎那条 `job/list` 流有没有开着（诊断用）
    @Published private(set) var streamNote: String = ""

    private init() {}

    var runningCount: Int { jobs.filter(\.isLive).count }

    /// 状态行胶囊上那句话：只报有几个在跑（完成的不用挂在那儿）
    var capsuleLine: String {
        let n = runningCount
        if n > 0 { return "\(n) 个后台任务运行中" }
        return ""
    }

    /// 设置页那一行的一眼值
    var brief: String {
        if !streamNote.isEmpty { return "还没读到（\(streamNote)）" }
        if jobs.isEmpty { return "没有后台任务" }
        let live = runningCount
        return live > 0 ? "\(jobs.count) 个 · \(live) 个在跑" : "\(jobs.count) 个"
    }

    /// 收到一帧 `rows`：**整份替换**（引擎的语义就是 whole-set）
    func apply(_ rows: [[String: Any]]) {
        var out: [NearJob] = []
        out.reserveCapacity(rows.count)
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty else { continue }
            let output = row["output"] as? [String: Any] ?? [:]
            var progress = (row["progress"] as? String) ?? ""
            if progress.isEmpty, let total = EngineJSON.int(output["total"]), total > 0 {
                progress = "\(total) 字节输出"
            }
            out.append(NearJob(
                id: id,
                kind: (row["kind"] as? String) ?? "",
                label: (row["label"] as? String) ?? id,
                status: (row["status"] as? String) ?? "",
                progress: progress,
                detail: (row["detail"] as? String) ?? "",
                startedAt: EngineJSON.double(row["startedAt"]),
                finishedAt: EngineJSON.double(row["finishedAt"])
            ))
        }
        // 正在跑的排前面，其余按开始时间从新到旧
        out.sort { a, b in
            if a.isLive != b.isLive { return a.isLive }
            return (a.startedAt ?? 0) > (b.startedAt ?? 0)
        }
        if jobs != out { jobs = out }
        if !streamNote.isEmpty { streamNote = "" }
    }

    func note(_ text: String) {
        if streamNote != text { streamNote = text }
    }

    /// 换会话 / 断线：旧名单作废
    func clear() {
        if !jobs.isEmpty { jobs = [] }
        note("")
    }

    /// 让引擎停一条任务（人的名义）。nil = 引擎收下了；字符串 = 为什么没送出去
    func kill(_ id: String, sessionId: String) async -> String? {
        await EngineChatService.shared.killJob(sessionId: sessionId, jobId: id)
    }
}
