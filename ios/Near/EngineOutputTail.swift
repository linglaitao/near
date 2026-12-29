import Foundation

/// 宿主已遮住已知凭证，但插件也能输出任意内容。只保留可识别的诊断字段，
/// 不直接记录原始行、路径、URL、请求参数、聊天内容或宿主的状态字典。
enum EngineOutputTail {
    private static let signals = [
        "ERR_IOS_HOST_HEAP_LIMIT", "heap out of memory", "Allocation failed", "heap limit",
        "FATAL ERROR", "Uncaught", "UnhandledPromiseRejection", "RangeError", "TypeError",
        "SyntaxError", "ReferenceError", "ERR_MODULE_NOT_FOUND", "ERR_WORKER_OUT_OF_MEMORY",
        "ENOMEM", "EMFILE", "ENOSPC", "EADDRINUSE", "ECONNRESET", "ETIMEDOUT",
        "session/follow", "session/page", "listBundles", "listPlugins", "plugin-manager",
        "worker", "watchdog", "timeout", "warning", "error", "ready", "listening",
        "old log lines dropped", "oversized log line discarded"
    ]

    static func decode(_ data: Data) -> [String] {
        guard let events = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        var result: [String] = []
        for event in events.reversed() {
            guard let stream = event["stream"] as? String, stream == "stdout" || stream == "stderr",
                  let line = event["line"] as? String ?? event["message"] as? String else { continue }
            let fields = line.split(whereSeparator: { $0.isWhitespace })
            if fields.count == 5, fields.first == "[near-heap]",
               let seconds = UInt32(fields[1]), let used = UInt32(fields[2]),
               let limit = UInt32(fields[3]), let external = UInt32(fields[4]) {
                result.append("\(stream) +\(seconds)s V8 heap \(used)/\(limit) MiB · external \(external) MiB")
            } else {
                let tags = signals.filter { line.localizedCaseInsensitiveContains($0) }.prefix(5)
                let detail = tags.isEmpty ? "内容已隐藏" : tags.joined(separator: " · ")
                result.append("\(stream) \(detail) (\(line.utf8.count) B)")
            }
            if result.count == 48 { break }
        }
        return Array(result.reversed())
    }
}
