import Foundation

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
        case keychain = "NearPair access"
        case writeFailed = "writePackets failed"
        case stopped = "stopTunnel"
    }

    private struct Entry: Codable {
        let time: Date
        let tag: UInt32
        let stage: Stage
        let code: Int?
    }

    private static let io = DispatchQueue(label: "com.near.tunnel.diagnostics", qos: .utility)
    // 主程序、隧道和小组件只用各自 Info.plist 明确指定的组，不枚举签名里的其他组。
    static func configuredGroup(default fallback: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: "NearTunnelGroup") as? String ?? fallback
    }

    static let group = configuredGroup(default: "group.com.near.app.WQ")

    private static var url: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent("near-tunnel-stages.json")
    }

    private static func entries(at file: URL) -> [Entry] {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 65536,
              let data = try? Data(contentsOf: file),
              let rows = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return Array(rows.suffix(96))
    }

    static func record(_ tag: String, _ stage: Stage, code: Int? = nil) {
        guard let id = UInt32(tag, radix: 16) else { return }
        let row = Entry(time: Date(), tag: id, stage: stage, code: code)
        io.async {
            guard let file = url else { return }
            var rows = Array(entries(at: file).suffix(95))
            rows.append(row)
            try? JSONEncoder().encode(rows).write(to: file, options: .atomic)
        }
    }

    // 异步日志只用于解释签名和启动状态，不能作为 TCP 放行条件。
    static func diagnostic(_ tag: String) async -> String {
        await Task.detached(priority: .utility) {
            guard let file = url else { return "主应用无法访问 \(group)，请核对重签权限。仅影响共享日志。" }
            guard let id = UInt32(tag, radix: 16) else { return "日志编号无效" }
            let rows = entries(at: file).filter { $0.tag == id }
            guard let last = rows.last else {
                return "\(group) 未见本次扩展日志，请核对两端签名或系统日志。"
            }
            var status = "\(group) · 已读到本次扩展日志 · \(last.stage.rawValue)"
            if let code = rows.last(where: { $0.stage == .keychain })?.code {
                status += code == 0 ? "\n扩展可见配对条目" : "\n扩展未读到配对条目（OSStatus \(code)）"
            }
            return status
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
            return "\(clock.string(from: row.time)) [NearTunnel] [\(tag)] \(row.stage.rawValue)\(code)"
        }.joined(separator: "\n")
    }

    static func clear() {
        if let file = url { try? FileManager.default.removeItem(at: file) }
    }
}
