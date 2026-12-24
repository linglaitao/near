import Foundation
import Darwin
import NetworkExtension

// Only a single local TCP handshake is needed for the transport test.
// Never route DNS, internet traffic, or another device through this extension.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let queue = DispatchQueue(label: "com.near.tunnel.flow")
    private var generation: UUID?
    private var pending: ((Error?) -> Void)?
    private var gate = NearLocalFlow()

    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        queue.async {
            guard self.generation == nil else {
                completionHandler(NSError(domain: "NearTunnel", code: 1))
                return
            }
            let id = UUID()
            self.generation = id
            self.pending = completionHandler
            let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "10.7.0.1")
            let mask = "255.255.255.255"
            let ip = NEIPv4Settings(addresses: ["10.7.0.2"], subnetMasks: [mask])
            ip.includedRoutes = [NEIPv4Route(destinationAddress: "10.7.0.1", subnetMask: mask)]
            settings.ipv4Settings = ip
            settings.mtu = 1500
            self.setTunnelNetworkSettings(settings) { error in
                self.queue.async {
                    guard self.generation == id else { return }
                    let finish = self.pending
                    self.pending = nil
                    if error != nil {
                        self.generation = nil
                    } else {
                        self.pump(id)
                    }
                    finish?(error)
                }
            }
            self.queue.asyncAfter(deadline: .now() + 90) {
                guard self.generation == id else { return }
                self.clear()
                self.cancelTunnelWithError(nil)
            }
        }
    }

    private func clear() {
        generation = nil
        gate = NearLocalFlow()
        pending?(CancellationError())
        pending = nil
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        queue.async {
            self.clear()
            completionHandler()
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        queue.async {
            guard self.generation != nil, self.pending == nil else {
                completionHandler?(nil)
                return
            }
            if messageData == Data([1]) {
                self.gate = NearLocalFlow()
                self.gate.deadline = .now() + 6
                completionHandler?(Data([1]))
            } else if messageData == Data([2]) {
                completionHandler?(Data([self.gate.answered ? 1 : 0]))
                self.gate = NearLocalFlow()
            } else {
                completionHandler?(nil)
            }
        }
    }

    private func pump(_ id: UUID) {
        packetFlow.readPackets { packets, families in
            self.queue.async {
                guard self.generation == id else { return }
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
    private var client: Int?
    private(set) var answered = false

    mutating func returnPacket(_ packet: Data) -> Data? {
        guard DispatchTime.now() < deadline, (40...1500).contains(packet.count) else { return nil }
        var bytes = Array(packet)
        func word(_ i: Int) -> Int { (Int(bytes[i]) << 8) | Int(bytes[i + 1]) }
        let header = Int(bytes[32] >> 4) * 4
        guard bytes[0] == 0x45, word(2) == bytes.count, word(6) & 0xbfff == 0,
              bytes[8] > 0, bytes[9] == 6, header >= 20, 20 + header == bytes.count,
              bytes[12..<20].elementsEqual([10, 7, 0, 2, 10, 7, 0, 1]) else { return nil }
        let from = word(20), to = word(22), flags = bytes[33] & 0x17
        if client == nil {
            guard to == 49152, from > 49152, from != 62078, flags == 2 else { return nil }
            client = from
        }
        guard (from == client && to == 49152) || (from == 49152 && to == client) else { return nil }
        if from == 49152 && flags == 0x12 { answered = true }
        // Swapping the addresses preserves both IPv4 and TCP pseudo-header sums.
        bytes.swapAt(15, 19)
        return Data(bytes)
    }
}
