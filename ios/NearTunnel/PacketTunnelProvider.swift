import Foundation
import Darwin
import NetworkExtension
import OSLog

// 诊断只允许一次空载握手。直连仅接受 App 确认的本机控制流和协商后的数据流。
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "NearTunnel", category: "vpn")
    private let queue = DispatchQueue(label: "com.near.tunnel.flow")
    private var generation: UUID?
    private var pending: ((Error?) -> Void)?
    private var gate = NearLocalFlow()
    private var direct = false
    private var probing = false
    private var loggedRead = false

    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        log.notice("startTunnel entered")
        queue.async {
            guard self.generation == nil else {
                self.log.error("startTunnel duplicate · NearTunnel 1")
                completionHandler(NSError(domain: "NearTunnel", code: 1))
                return
            }
            let id = UUID()
            self.generation = id
            self.direct = (options?["nearDirect"] as? NSNumber)?.boolValue == true
            let probe = !self.direct && (options?["nearProbe"] as? NSNumber)?.boolValue == true
            self.pending = completionHandler
            self.loggedRead = false
            self.log.notice("startTunnel options direct=\(self.direct) probe=\(probe)")
            let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "10.7.0.1")
            // 与 LocalDevVPN 一致，接口前缀和唯一目标的主机路由分开。
            // RSD 地址由 Reach.rs 后续协商，仅在它的用户态隧道使用。
            let mask = "255.255.255.255"
            let ip = NEIPv4Settings(addresses: ["10.7.0.2"], subnetMasks: ["255.255.255.0"])
            ip.includedRoutes = [NEIPv4Route(destinationAddress: "10.7.0.1", subnetMask: mask)]
            ip.excludedRoutes = [NEIPv4Route.default()]
            settings.ipv4Settings = ip
            self.log.notice("setTunnelNetworkSettings begin · IPv4 10.7.0.2/24 → 10.7.0.1/32 · default excluded · system MTU · no DNS/IPv6")
            self.setTunnelNetworkSettings(settings) { error in
                self.queue.async {
                    guard self.generation == id else { return }
                    let finish = self.pending
                    self.pending = nil
                    if let error {
                        let cause = error as NSError
                        self.log.error("setTunnelNetworkSettings: \(cause.domain, privacy: .public) \(cause.code), \(cause.localizedDescription, privacy: .public)")
                        self.generation = nil
                        finish?(cause)
                    } else {
                        self.log.notice("setTunnelNetworkSettings completed, starting packet flow")
                        self.gate = NearLocalFlow()
                        self.probing = probe
                        if probe { self.gate.deadline = .now() + 6 }
                        self.pump(id)
                        self.log.notice("packetFlow.readPackets armed · startTunnel ready")
                        finish?(nil)
                    }
                }
            }
            self.queue.asyncAfter(deadline: .now() + 8) {
                guard self.generation == id, let finish = self.pending else { return }
                self.pending = nil
                self.generation = nil
                self.log.error("setTunnelNetworkSettings timed out · NearTunnel.Settings -1001")
                finish(NSError(domain: "NearTunnel.Settings", code: -1001, userInfo: [
                    NSLocalizedDescriptionKey: "setTunnelNetworkSettings 在 8 秒内未回调"
                ]))
            }
            self.queue.asyncAfter(deadline: .now() + (self.direct ? 960 : 90)) {
                guard self.generation == id else { return }
                self.log.notice("session lifetime reached")
                self.clear()
                self.cancelTunnelWithError(nil)
            }
        }
    }

    private func clear() {
        generation = nil
        direct = false
        probing = false
        gate = NearLocalFlow()
        pending?(CancellationError())
        pending = nil
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        queue.async {
            self.log.info("stopTunnel reason=\(reason.rawValue)")
            self.clear()
            completionHandler()
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        queue.async {
            self.log.info("handleAppMessage command=\(messageData.first ?? 0) reply=\(completionHandler != nil)")
            // 诊断协议。1 只询问就绪状态，2 取走本轮结果。空回执留给系统通信失败。
            if messageData == Data([1]) || messageData == Data([2]) {
                guard self.generation != nil else { completionHandler?(Data([3])); return }
                guard self.pending == nil else { completionHandler?(Data([2])); return }
                guard self.probing else { completionHandler?(Data([4])); return }
                if messageData == Data([1]) {
                    let live = DispatchTime.now() < self.gate.deadline
                    completionHandler?(Data([live ? 1 : 5]))
                } else {
                    let answered = self.gate.answered
                    self.probing = false
                    self.gate = NearLocalFlow()
                    completionHandler?(Data([answered ? 1 : 0]))
                }
                return
            }
            guard self.generation != nil else { completionHandler?(Data([3])); return }
            guard self.pending == nil else { completionHandler?(Data([2])); return }
            if self.direct {
                completionHandler?(Data([self.gate.authorize(messageData) ? 1 : 0]))
            } else {
                completionHandler?(Data([6]))
            }
        }
    }

    private func pump(_ id: UUID) {
        packetFlow.readPackets { packets, families in
            self.queue.async {
                guard self.generation == id else { return }
                if !self.loggedRead {
                    self.loggedRead = true
                    self.log.notice("packetFlow first read count=\(packets.count)")
                }
                for (packet, family) in zip(packets, families) where family.int32Value == AF_INET {
                    if let local = self.gate.returnPacket(packet) {
                        self.packetFlow.writePackets([local], withProtocols: [family])
                    }
                }
                self.pump(id)
            }
        }
    }
}

struct NearLocalFlow {
    var deadline = DispatchTime(uptimeNanoseconds: 0)
    private var control = NearSocketFlow(port: 49152)
    private var dataFlow: NearSocketFlow?
    private var direct = false
    var answered: Bool { control.answered }

    mutating func authorize(_ message: Data) -> Bool {
        guard message.count == 3 else { return false }
        let port = Int(message[1]) << 8 | Int(message[2])
        guard port >= 49152, port != 62078 else { return false }
        switch message[0] {
        case 3 where !direct:
            direct = true
            deadline = .now() + 15
            control = NearSocketFlow(port: port)
        case 4 where direct && DispatchTime.now() < deadline && control.answered && dataFlow == nil:
            guard port != control.port, port != control.client else { return false }
            dataFlow = NearSocketFlow(port: port)
            deadline = .now() + 930
        default:
            return false
        }
        return true
    }

    mutating func returnPacket(_ packet: Data) -> Data? {
        guard DispatchTime.now() < deadline, (40...1500).contains(packet.count) else { return nil }
        var bytes = Array(packet)
        func word(_ i: Int) -> Int { (Int(bytes[i]) << 8) | Int(bytes[i + 1]) }
        let header = Int(bytes[32] >> 4) * 4
        guard bytes[0] == 0x45, word(2) == bytes.count, word(6) & 0xbfff == 0,
              bytes[8] > 0, bytes[9] == 6, header >= 20, 20 + header <= bytes.count,
              bytes[12..<20].elementsEqual([10, 7, 0, 2, 10, 7, 0, 1]) else { return nil }
        let from = word(20), to = word(22), flags = bytes[33] & 0x17
        let payload = bytes.count - 20 - header
        guard direct || payload == 0 else { return nil }
        if from == control.port || to == control.port {
            guard control.accepts(from, to, flags, payload) else { return nil }
        } else {
            guard from != control.client, to != control.client,
                  dataFlow?.accepts(from, to, flags, payload) == true else { return nil }
        }
        // Swapping the addresses preserves both IPv4 and TCP pseudo-header sums.
        bytes.swapAt(15, 19)
        return Data(bytes)
    }
}

private struct NearSocketFlow {
    let port: Int
    private(set) var client: Int?
    private(set) var answered = false
    private var closed = false

    init(port: Int) { self.port = port }

    mutating func accepts(_ from: Int, _ to: Int, _ flags: UInt8, _ payload: Int) -> Bool {
        guard !closed else { return false }
        if client == nil {
            guard to == port, from >= 49152, from != 62078, from != port,
                  flags == 2, payload == 0 else { return false }
            client = from
        }
        let outbound = from == client && to == port
        let inbound = from == port && to == client
        guard outbound || inbound else { return false }
        if !answered {
            guard payload == 0 else { return false }
            if inbound && flags == 0x12 { answered = true }
            else if !(outbound && flags == 2) && flags & 4 == 0 { return false }
        } else if flags == 2 {
            return false
        }
        if flags & 4 != 0 { closed = true }
        return true
    }
}
