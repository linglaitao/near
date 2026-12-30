import Foundation
import Darwin
import NetworkExtension
import OSLog
import Security

// 仅在 Near 发起的有限时会话内反射本机 TCP。控制与数据服务都由主应用验证。
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "NearTunnel", category: "vpn")
    private let queue = DispatchQueue(label: "com.near.tunnel.flow")
    private var generation: UUID?
    private var pending: ((Error?) -> Void)?
    private var attempt = "—"
    private var flow = NearTunnelTrace.Flow()
    private var snapshotPending = false
    private var snapshots = 0

    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        let trace = (options?["nearAttempt"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
        let tag = String(trace.uuidString.prefix(8))
        log.notice("[\(tag, privacy: .public)] startTunnel entered")
        NearTunnelTrace.record(tag, .entered)
        queue.async {
            guard self.generation == nil else {
                self.log.error("[\(tag, privacy: .public)] startTunnel duplicate · NearTunnel 1")
                NearTunnelTrace.record(tag, .rejected, context: "NearTunnel", code: 1)
                completionHandler(NSError(domain: "NearTunnel", code: 1))
                return
            }
            let config = self.protocolConfiguration as? NETunnelProviderProtocol
            let version = config?.providerConfiguration?["nearProtocol"] as? String
            let direct = (options?["nearDirect"] as? NSNumber)?.boolValue == true
            let probe = (options?["nearProbe"] as? NSNumber)?.boolValue == true
            self.log.notice("[\(tag, privacy: .public)] profile v\(version ?? "?", privacy: .public) direct=\(direct) probe=\(probe)")
            guard version == "2", direct != probe else {
                NearTunnelTrace.record(tag, .rejected, context: "NearTunnel.Start", code: 2)
                self.log.error("[\(tag, privacy: .public)] invalid profile or missing start options")
                completionHandler(NSError(domain: "NearTunnel.Start", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "扩展已启动，配置版本或启动模式无效，请从 Near 重新连接。"
                ]))
                return
            }
            let id = UUID()
            self.attempt = tag
            self.generation = id
            self.flow = NearTunnelTrace.Flow()
            self.snapshotPending = false
            self.snapshots = 0
            self.pending = completionHandler
            let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "10.7.0.1")
            settings.mtu = NSNumber(value: NearLoopback.mtu)
            let mask = "255.255.255.255"
            let ip = NEIPv4Settings(addresses: ["10.7.0.2"], subnetMasks: [mask])
            ip.includedRoutes = [NEIPv4Route(destinationAddress: "10.7.0.1", subnetMask: mask)]
            ip.excludedRoutes = [NEIPv4Route.default()]
            settings.ipv4Settings = ip
            NearTunnelTrace.record(tag, .settings)
            self.log.notice("[\(tag, privacy: .public)] setTunnelNetworkSettings begin · \(NearTunnelTrace.route, privacy: .public)")
            self.setTunnelNetworkSettings(settings) { error in
                self.queue.async {
                    guard self.generation == id else { return }
                    let finish = self.pending
                    self.pending = nil
                    if let error {
                        let cause = error as NSError
                        NearTunnelTrace.record(tag, .failed, context: cause.domain, code: cause.code)
                        self.log.error("[\(tag, privacy: .public)] setTunnelNetworkSettings failed: \(cause.domain, privacy: .public) \(cause.code)")
                        self.generation = nil
                        finish?(cause)
                    } else {
                        self.log.notice("[\(tag, privacy: .public)] setTunnelNetworkSettings completed, starting packet flow")
                        NearTunnelTrace.record(tag, .applied)
                        self.pump(id)
                        NearTunnelTrace.record(tag, .ready, flow: self.flow)
                        self.log.notice("[\(tag, privacy: .public)] packetFlow.readPackets armed · startTunnel ready")
                        finish?(nil)
                        NearTunnelTrace.record(tag, .started)
                        Self.checkPairAccess(tag)
                        self.log.notice("[\(tag, privacy: .public)] startTunnel completion returned")
                    }
                }
            }
            self.queue.asyncAfter(deadline: .now() + 8) {
                guard self.generation == id, let finish = self.pending else { return }
                self.pending = nil
                self.generation = nil
                self.log.error("[\(tag, privacy: .public)] setTunnelNetworkSettings timed out · NearTunnel.Settings -1001")
                NearTunnelTrace.record(tag, .failed, context: "NearTunnel.Settings", code: -1001)
                finish(NSError(domain: "NearTunnel.Settings", code: -1001, userInfo: [
                    NSLocalizedDescriptionKey: "setTunnelNetworkSettings 在 8 秒内未回调"
                ]))
            }
            self.queue.asyncAfter(deadline: .now() + (direct ? 960 : 90)) {
                guard self.generation == id else { return }
                self.log.notice("[\(tag, privacy: .public)] session lifetime reached")
                self.recordFlow(.expired, code: direct ? 960 : 90)
                self.clear()
                self.cancelTunnelWithError(nil)
            }
        }
    }

    private func clear() {
        generation = nil
        pending?(CancellationError())
        pending = nil
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        queue.async {
            self.log.notice("[\(self.attempt, privacy: .public)] stopTunnel reason=\(reason.rawValue)")
            let context: String?
            switch reason {
            case .userInitiated: context = "用户或应用请求"
            case .providerFailed: context = "扩展失败"
            case .noNetworkAvailable: context = "无可用网络"
            case .unrecoverableNetworkChange: context = "网络变化后无法恢复"
            case .configurationFailed: context = "配置失败"
            case .sleep: context = "设备休眠"
            default: context = nil
            }
            self.recordFlow(.stopped, context: context, code: Int(reason.rawValue))
            self.clear()
            completionHandler()
        }
    }

    // 只查条目是否可见。扩展不取配对数据，也不等待检查成功才开始转包。
    private static func checkPairAccess(_ tag: String) {
        DispatchQueue.global(qos: .utility).async {
            let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            guard let bundle = Bundle(url: app)?.bundleIdentifier else { return }
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: bundle + ".remote-pairing",
                kSecAttrAccount as String: "this-iphone-v1",
                kSecAttrSynchronizable as String: false,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            let status = SecItemCopyMatching(query as CFDictionary, nil)
            NearTunnelTrace.record(tag, .keychain, code: Int(status))
        }
    }

    private func recordFlow(_ stage: NearTunnelTrace.Stage, context: String? = nil, code: Int? = nil) {
        log.notice("[\(self.attempt, privacy: .public)] \(stage.rawValue, privacy: .public) · \(self.flow.summary, privacy: .public)")
        NearTunnelTrace.record(attempt, stage, context: context, code: code, flow: flow)
    }

    // 首批立即记录，启动期合并后续快照。屏幕会话中不持续写盘，停止时再记最终值。
    private func snapshot(_ id: UUID) {
        guard !snapshotPending, snapshots < 24 else { return }
        snapshots += 1
        if snapshots == 1 {
            recordFlow(.flow)
            return
        }
        snapshotPending = true
        queue.asyncAfter(deadline: .now() + .milliseconds(200)) {
            guard self.generation == id else { return }
            self.snapshotPending = false
            self.recordFlow(.flow)
        }
    }

    private func pump(_ id: UUID) {
        packetFlow.readPackets { packets, families in
            self.queue.async {
                guard self.generation == id else { return }
                let ok = autoreleasepool {
                    var batch = [Data]()
                    self.flow.received(packets.count)
                    for (packet, family) in zip(packets, families) where family.int32Value == AF_INET {
                        guard let reply = NearLoopback.reflect(packet) else { continue }
                        // reflect 已验证 IPv4 和 TCP 首部长度，包括可变长 IP 选项。
                        let flags = reply.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
                            p[Int(p[0] & 15) * 4 + 13]
                        }
                        self.flow.reflectedTCP(flags: flags)
                        batch.append(reply)
                    }
                    guard !batch.isEmpty else { return true }
                    let written = self.packetFlow.writePackets(batch, withProtocols:
                        Array(repeating: NSNumber(value: AF_INET), count: batch.count))
                    if written { self.flow.written += batch.count }
                    return written
                }
                guard ok else {
                    self.log.error("[\(self.attempt, privacy: .public)] packetFlow.writePackets failed")
                    self.recordFlow(.writeFailed, context: "NearTunnel.Loopback", code: 1)
                    self.clear()
                    self.cancelTunnelWithError(NSError(domain: "NearTunnel.Loopback", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "本机回环写回失败，已断开 Near VPN。"]))
                    return
                }
                self.snapshot(id)
                if packets.isEmpty {
                    // readPackets 没有错误参数。记录空批次后稍等再挂读取，防止连续空回调占满队列。
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(50)) {
                        if self.generation == id { self.pump(id) }
                    }
                } else {
                    self.pump(id)
                }
            }
        }
    }
}
