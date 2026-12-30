import Foundation

/// 扩展是唯一写入方。仅保存阶段、计数和错误域/码，不记录配对数据、端口或网络内容。
/// 没有共享容器时继续走系统日志，不以文件是否存在判定隧道就绪。
enum NearTunnelTrace {
    enum Stage: String, Codable {
        case entered = "startTunnel entered"
        case rejected = "startTunnel rejected"
        case settings = "setTunnelNetworkSettings begin"
        case failed = "setTunnelNetworkSettings failed"
        case applied = "setTunnelNetworkSettings completed"
        case ready = "packetFlow armed"
        case flow = "packetFlow"
        case started = "startTunnel completion returned"
        case keychain = "NearPair access"
        case writeFailed = "writePackets failed"
        case expired = "session expired"
        case stopped = "stopTunnel"

        var terminal: Bool {
            switch self {
            case .failed, .rejected, .writeFailed, .expired, .stopped: return true
            default: return false
            }
        }
    }

    // 每次启动独立计数。只统计已通过 NearLoopback 校验的 TCP 标志，不保留报文。
    struct Flow: Codable {
        // 旧版快照没有回调次数。用可选值保留升级前的日志。
        var callbacks: Int? = 0
        var emptyReads: Int? = 0
        var read = 0
        var reflected = 0
        var written = 0
        var syn = 0
        var synAck = 0
        var reset = 0

        mutating func received(_ count: Int) {
            callbacks = (callbacks ?? 0) + 1
            if count == 0 { emptyReads = (emptyReads ?? 0) + 1 }
            read += count
        }

        mutating func reflectedTCP(flags: UInt8) {
            reflected += 1
            if flags & 0x04 != 0 { reset += 1 }
            if flags & 0x12 == 0x02 { syn += 1 }
            if flags & 0x12 == 0x12 { synAck += 1 }
        }

        var summary: String {
            let calls = callbacks.map { "readPackets 回调 \($0) · 空批次 \(emptyReads ?? 0)\n" } ?? ""
            return calls + "收包 \(read) · 反射 \(reflected) · 丢弃 \(read - reflected) · 写回 \(written) · 写失败 \(reflected - written)"
                + "\nSYN \(syn) · SYN+ACK \(synAck) · RST \(reset)"
        }
    }

    static let route = "IPv4 10.7.0.2/32 → 仅 10.7.0.1/32 · 排除默认路由 · MTU 1500 · 未设置 DNS、IPv6、代理"

    private struct Entry: Codable {
        let time: Date
        let uptime: TimeInterval?
        let tag: UInt32
        let stage: Stage
        let context: String?
        let code: Int?
        let flow: Flow?

        var label: String {
            let suffix = (context.map { " · \($0)" } ?? "") + (code.map { " code=\($0)" } ?? "")
            switch stage {
            case .stopped: return "系统调用 stopTunnel · NEProviderStopReason" + suffix
            case .expired: return "扩展达到时限，主动断开（\(code ?? 0) 秒）"
            case .writeFailed: return "扩展写回失败，主动断开" + suffix
            default: break
            }
            return stage.rawValue + suffix + (stage == .settings ? " · \(NearTunnelTrace.route)" : "")
        }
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

    static func record(_ tag: String, _ stage: Stage, context: String? = nil, code: Int? = nil, flow: Flow? = nil) {
        guard let id = UInt32(tag, radix: 16) else { return }
        let row = Entry(time: Date(), uptime: ProcessInfo.processInfo.systemUptime, tag: id, stage: stage,
                        context: context.map { String($0.prefix(120)) }, code: code, flow: flow)
        let write: @Sendable () -> Void = {
            guard let file = url else { return }
            var rows = Array(entries(at: file).suffix(95))
            rows.append(row)
            try? JSONEncoder().encode(rows).write(to: file, options: .atomic)
        }
        // 系统可能在 stopTunnel 的 completion 返回后立即挂起扩展。仅最后一条在扩展工作队列等落盘。
        if stage.terminal { io.sync(execute: write) }
        else { io.async(execute: write) }
    }

    // 异步日志只用于解释签名和启动状态，不能作为 TCP 放行条件。
    static func diagnostic(_ tag: String, since start: TimeInterval?, ended: Bool,
                           requestedStop: TimeInterval?) async -> String {
        await Task.detached(priority: .utility) {
            guard let file = url else { return "主应用无法访问 \(group)，请核对重签权限。仅影响共享日志。" }
            guard let id = UInt32(tag, radix: 16) else { return "日志编号无效" }
            let rows = entries(at: file).filter { $0.tag == id }
            guard !rows.isEmpty else {
                return "\(group) 未见本次扩展日志，收发包数未知。请核对两端签名或系统日志。"
            }
            let stages = rows.filter { $0.stage != .flow && $0.stage != .keychain }.map { row -> String in
                guard let start, let uptime = row.uptime else { return row.label }
                return "+\(Int((uptime - start) * 1000)) ms · " + row.label
            }
            var status = "\(group) · 本次扩展记录\n"
            if ended {
                if let terminal = rows.first(where: { $0.stage.terminal }), let at = terminal.uptime {
                    if let requestedStop, requestedStop <= at {
                        status += "主 App 先请求停止，随后扩展记录了结束事件。\n"
                    } else if terminal.stage == .stopped {
                        status += "系统先通知扩展停止。具体原因见 stopTunnel 的原因码。\n"
                    } else {
                        status += "扩展先报告失败或达到时限，见下方记录。\n"
                    }
                } else {
                    status += "未读到扩展结束记录，无法据此判断扩展是否崩溃。\n"
                }
            }
            status += stages.joined(separator: "\n")
            if let flow = rows.compactMap(\.flow).last {
                status += "\n扩展累计 · \(flow.summary)"
                if !rows.contains(where: { $0.stage == .ready }) {
                    status += "\n未见读取启动记录。"
                } else if flow.read == 0 {
                    status += "\n截至记录时未收到包，尚不能确认 TCP 进入隧道。"
                } else if flow.reflected == 0 {
                    status += "\n已收到包，均未通过 IPv4 TCP 回环校验。"
                }
            } else {
                status += "\n未取得本次收发包计数。"
            }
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
            let flow = row.flow.map { " · " + $0.summary.replacingOccurrences(of: "\n", with: " · ") } ?? ""
            return "\(clock.string(from: row.time)) [NearTunnel] [\(tag)] \(row.label)\(flow)"
        }.joined(separator: "\n")
    }

    static func clear() {
        if let file = url { try? FileManager.default.removeItem(at: file) }
    }
}
