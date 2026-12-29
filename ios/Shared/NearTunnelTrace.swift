import Foundation

// 主应用和扩展共用同一份只读握手格式。日志编号来自本次 startTunnel 的 UUID。
enum NearTunnelHandshake {
    static let command: UInt8 = 7

    static func request(_ tag: String) -> Data {
        Data([command]) + Data(tag.utf8)
    }
}

/// 扩展是唯一写入方。仅保存阶段和整数状态，不记录配对数据、端口或网络内容。
/// 没有共享容器时继续走系统日志，不以文件是否存在判定隧道就绪。
enum NearTunnelTrace {
    enum Stage: String, Codable {
        case entered = "startTunnel entered"
        case rejected = "startTunnel rejected"
        case settings = "setTunnelNetworkSettings begin"
        case failed = "setTunnelNetworkSettings failed"
        case applied = "setTunnelNetworkSettings completed"
        case ready = "packetFlow armed"
        case started = "startTunnel completion returned"
        case message = "handleAppMessage entered"
        case missingHandler = "handleAppMessage missing callback"
        case reply = "handleAppMessage reply"
        case stopped = "stopTunnel"
    }

    private struct Entry: Codable {
        let time: Date
        let tag: UInt32
        let stage: Stage
        let code: Int?
        let result: Int?
    }

    private static let io = DispatchQueue(label: "com.near.tunnel.diagnostics", qos: .utility)
    private static var url: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.near.app.WQ")?
            .appendingPathComponent("near-tunnel-stages.json")
    }

    private static func entries(at file: URL) -> [Entry] {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 65536,
              let data = try? Data(contentsOf: file),
              let rows = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return Array(rows.suffix(96))
    }

    static func record(_ tag: String, _ stage: Stage, code: Int? = nil, result: Int? = nil) {
        guard let id = UInt32(tag, radix: 16) else { return }
        let row = Entry(time: Date(), tag: id, stage: stage, code: code, result: result)
        io.async {
            guard let file = url else { return }
            var rows = Array(entries(at: file).suffix(95))
            rows.append(row)
            try? JSONEncoder().encode(rows).write(to: file, options: .atomic)
        }
    }

    // 共享文件是异步写入的诊断证据，绝不能据此放行。只显示本次启动的记录。
    static func handshakeSummary(_ tag: String) async -> String {
        await Task.detached(priority: .utility) {
            guard let file = url, let id = UInt32(tag, radix: 16) else {
                return "无法读取共享记录，请按编号查 NearTunnel 系统日志"
            }
            let rows = entries(at: file).filter { $0.tag == id }
            guard let last = rows.last else { return "未读到本次 startTunnel 记录，请核对扩展系统日志及 App Group" }
            let started = rows.contains { $0.stage == .started } ? "startTunnel 已回调" : "未见启动回调"
            let handshake = rows.filter { $0.code == Int(NearTunnelHandshake.command) }
            let received = handshake.filter { $0.stage == .message }.count
            let replies = handshake.filter { $0.stage == .reply }
            if let reply = replies.last, let byte = reply.result {
                return "\(started) · 指令 7 收到 \(received) 次，已回调 \(replies.count) 次，末次回执 \(byte)"
            }
            if handshake.contains(where: { $0.stage == .missingHandler }) {
                return "\(started) · 扩展收到指令 7，系统未提供回调"
            }
            let status = received == 0 ? "未见指令 7 进入扩展" : "收到指令 7，未见回调记录"
            return "\(started) · \(status) · 最后记录 \(last.stage.rawValue)"
        }.value
    }

    static func snapshot() -> String {
        guard let file = url else { return "主应用无法访问共享容器，请按编号查 NearTunnel 系统日志。" }
        let rows = entries(at: file)
        guard !rows.isEmpty else { return "没有共享记录。请核对扩展签名及 App Group，再按编号查系统日志。" }
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "MM-dd HH:mm:ss.SSS"
        return rows.map { row in
            let tag = String(format: "%08X", row.tag)
            let code = row.code.map { " code=\($0)" } ?? ""
            let result = row.result.map { " reply=\($0)" } ?? ""
            return "\(clock.string(from: row.time)) [NearTunnel] [\(tag)] \(row.stage.rawValue)\(code)\(result)"
        }.joined(separator: "\n")
    }

    static func clear() {
        if let file = url { try? FileManager.default.removeItem(at: file) }
    }
}
