import Foundation

// Rebuild from engine records. A successful turn alone never proves a successful build.
struct TaskReport {
    struct Evidence: Decodable, Equatable {
        let stage: String
        let revision: String
        let artifact: String
        let passed: Bool
        let device: String?
    }
    static let stages = ["write", "build", "run", "test", "accept"]
    var sequence = -1
    var started = false
    var outcome = ""
    var answer = ""
    var problem = ""
    var latestTool = ""
    var proofs: [Evidence] = []
    var matchSequence: Int?
    var buildSequence: Int?
    var failureSequence: Int?
    private var calls = Set<String>()

    var accepted: Bool {
        started && outcome == "completed" && problem.isEmpty && calls.isEmpty &&
        proofs.map(\.stage) == Self.stages && proofs.allSatisfy(\.passed)
    }

    var summary: String {
        if accepted { return "验收记录齐全 · 请核对原件" }
        if !problem.isEmpty { return "需处理 · " + problem }
        if outcome == "completed" { return "已结束 · 证据 \(proofs.count)/5" }
        if !outcome.isEmpty { return "未完成 · " + outcome }
        return started ? "尚无结束记录" : "等待轮次记录"
    }

    private static func text(_ message: [String: Any]) -> String {
        let parts = message["content"] as? [[String: Any]] ?? []
        return parts.compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n")
    }

    // Only read a whole structured tool result, never instructions or quoted assistant text.
    private mutating func record(_ output: String, seq: Int) {
        guard output.utf8.count <= 32768,
              let receipt = try? JSONDecoder().decode(Evidence.self, from: Data(output.utf8)),
              let index = Self.stages.firstIndex(of: receipt.stage),
              receipt.revision.count <= 1024, receipt.artifact.count <= 1024,
              !receipt.revision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !receipt.artifact.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if receipt.stage == "build" { buildSequence = seq }
        if !receipt.passed {
            problem = receipt.stage + " 未通过"
            failureSequence = seq
            proofs = Array(proofs.prefix(index))
            return
        }
        // Re-running a step invalidates every downstream receipt.
        if index < proofs.count { proofs.removeSubrange(index...) }
        guard index == proofs.count,
              index == 0 || proofs.first?.revision == receipt.revision,
              index < 2 || receipt.device?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
              index < 3 || proofs[2].device == receipt.device else { return }
        proofs.append(receipt)
    }

    mutating func consume(_ event: EngineSessionEvent, keyword: String) {
        guard let seq = event.seq, seq > sequence else { return }
        sequence = seq
        let data = event.data
        let message = data["message"] as? [String: Any] ?? data
        switch event.type {
        case "turn/start":
            started = true
            outcome = ""
            problem = ""
            answer = ""
            latestTool = ""
            calls.removeAll()
            proofs.removeAll()
        case "tool/call":
            guard started, outcome.isEmpty, let id = data["callId"] as? String, !id.isEmpty else { return }
            calls.insert(id)
            latestTool = data["name"] as? String ?? ""
        case "tool/result":
            let source = message["source"] as? [String: Any]
            guard started, outcome.isEmpty,
                  let id = (message["toolCallId"] as? String) ?? (source?["callId"] as? String),
                  calls.remove(id) != nil else { return }
            if message["isError"] as? Bool == true || data["error"] != nil {
                problem = "工具调用失败 · " + String(id.prefix(32))
                failureSequence = seq
            } else if message["isError"] as? Bool == false {
                record(Self.text(message), seq: seq)
            }
        case "assistant/message", "user/message":
            let line = Self.text(message)
            if event.type == "assistant/message" && !line.isEmpty { answer = String(line.prefix(2000)) }
            if !keyword.isEmpty && line.localizedCaseInsensitiveContains(keyword) { matchSequence = seq }
        case "turn/end":
            let reason = data["reason"] as? [String: Any] ?? [:]
            outcome = reason["kind"] as? String ?? "unknown"
            if outcome == "error" {
                failureSequence = seq
                problem = String((EngineChatService.turnEndReason(reason) ?? "引擎执行失败").prefix(240))
            }
        default: break
        }
    }
}
