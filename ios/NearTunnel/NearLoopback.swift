import Foundation

/// 唯一入口为本机虚拟接口。只改变地址，TCP 两端的端口和内容都原样保留。
enum NearLoopback {
    static let mtu = 1500

    static func reflect(_ packet: Data) -> Data? {
        guard (40...mtu).contains(packet.count) else { return nil }
        let valid = packet.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> Bool in
            guard p[0] >> 4 == 4, p[9] == 6,
                  Int(p[2]) << 8 | Int(p[3]) == p.count,
                  p[6] & 0xbf == 0, p[7] == 0, // 只允许 DF，无保留位、MF 或偏移
                  p[12..<16].elementsEqual([10, 7, 0, 2]),
                  p[16..<20].elementsEqual([10, 7, 0, 1]) else { return false }
            let ip = Int(p[0] & 15) * 4
            guard ip >= 20, ip <= p.count - 20 else { return false }
            let tcp = Int(p[ip + 12] >> 4) * 4
            return tcp >= 20 && ip + tcp <= p.count
        }
        guard valid else { return nil }
        // 已校验两个 /32 仅末字节不同。对调不改变 IP 头或 TCP 伪首部的一补码和。
        var result = packet
        result.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
            p.swapAt(15, 19)
        }
        return result
    }
}
