import Foundation

@main
enum TestNearLoopback {
    static func packet(_ port: UInt16, ip: Int = 20, tcp: Int = 20, length: Int = 40) -> Data {
        var p = Data(repeating: 0, count: length)
        p[0] = 0x40 | UInt8(ip / 4)
        p[2] = UInt8(length >> 8)
        p[3] = UInt8(length & 255)
        p[6] = 0x40
        p[8] = 64
        p[9] = 6
        p[10] = 0x55
        p.replaceSubrange(12..<20, with: [10, 7, 0, 2, 10, 7, 0, 1] as [UInt8])
        p[ip] = 0xc1
        p[ip + 2] = UInt8(port >> 8)
        p[ip + 3] = UInt8(port & 255)
        p[ip + 12] = UInt8(tcp / 4) << 4
        p[ip + 13] = 0x18
        p[ip + 16] = 0x7a
        for i in (ip + tcp)..<length { p[i] = UInt8(truncatingIfNeeded: i) }
        return p
    }

    static func main() {
        for port: UInt16 in [49152, 62078, 55009, 65535, 8222] {
            for original in [packet(port), packet(port, ip: 24, tcp: 32, length: 1500)] {
                var expected = original
                expected.swapAt(15, 19)
                precondition(NearLoopback.reflect(original) == expected)
                precondition(NearLoopback.reflect(expected) == nil)
                let slice = (Data([0]) + original).dropFirst()
                precondition(NearLoopback.reflect(slice) == expected)
            }
        }
        let base = packet(49152)
        for count in 0..<40 { precondition(NearLoopback.reflect(base.prefix(count)) == nil) }
        precondition(NearLoopback.reflect(packet(49152, length: 1501)) == nil)
        let failures: [(Int, UInt8)] = [
            (0, 0x65), (0, 0x44), (0, 0x46), (2, 1), (3, 39), (3, 41),
            (6, 0x20), (6, 1), (6, 0x80), (7, 1), (9, 17), (9, 1),
            (12, 127), (15, 1), (16, 192), (19, 3), (32, 0x40), (32, 0x60)
        ]
        for (index, value) in failures {
            var p = base
            p[index] = value
            precondition(NearLoopback.reflect(p) == nil)
        }
        print("PASS Near loopback · address swap only, dynamic TCP, options, MTU, fragments and malformed packets")
    }
}
