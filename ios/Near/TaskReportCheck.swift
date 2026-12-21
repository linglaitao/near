import Foundation

enum TaskReportCheck {
    static func run() -> [String] {
        var failures: [String] = []
        func replay(_ steps: [String], mismatch: Bool = false, device: Bool = true,
                    passed: Bool = true, end: String = "completed") -> TaskReport {
            var report = TaskReport()
            var seq = 0
            func feed(_ type: String, _ data: [String: Any]) {
                seq += 1
                let event: [String: Any] = ["seq": seq, "type": type, "data": data]
                if let parsed = EngineSessionEvent(record: event) {
                    report.consume(parsed, keyword: "提醒")
                    report.consume(parsed, keyword: "提醒")
                }
            }
            feed("turn/start", [:])
            feed("user/message", ["content": [["type": "text", "text": "提醒"]]])
            for step in steps {
                var proof: [String: Any] = ["stage": step, "revision": mismatch && step == "test" ? "b" : "a",
                    "passed": passed || step != "test", "artifact": "log-" + step]
                if device { proof["device"] = "sample" }
                guard let data = try? JSONSerialization.data(withJSONObject: proof) else { continue }
                let body = String(decoding: data, as: UTF8.self)
                feed("tool/call", ["callId": step, "name": "check"])
                let message: [String: Any] = ["toolCallId": step, "isError": false,
                    "content": [["type": "text", "text": body]]]
                feed("tool/result", ["message": message])
            }
            feed("turn/end", ["reason": ["kind": end]])
            return report
        }
        let all = TaskReport.stages
        let full = replay(all)
        if !full.accepted || full.matchSequence != 2 || full.buildSequence != 6 {
            failures.append("任务验收：完整证据或事件去重错误")
        }
        if replay([]).accepted || replay(all, mismatch: true).accepted || replay(all, device: false).accepted ||
            replay(all, passed: false).accepted || replay(all, end: "aborted").accepted ||
            replay(all + ["build"]).accepted || replay(Array(all.reversed())).accepted {
            failures.append("任务验收：缺失、错版、重编、终止或乱序证据误通过")
        }
        if replay(all, end: "error").failureSequence == nil { failures.append("任务验收：漏报执行失败") }
        return failures
    }
}
