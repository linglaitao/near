#if NEAR_DIRECT
import Foundation

/// 每次配对或连接独占一个句柄。只有停止和读取配对进度可与请求并发。
final class NearDeviceLink: @unchecked Sendable {
    enum Operation: UInt8 { case prepare = 1, accept, verify, open, display, capture, tap, swipe, hold, warm, prepareBonjour, mountImage, accessibility }
    private let queue = DispatchQueue(label: "near.direct.native", qos: .userInitiated)
    private let handle: OpaquePointer
    private let lock = NSLock()
    private var firstFailure: Error?
    var failure: Error? { lock.withLock { firstFailure } }

    init() throws {
        guard let pointer = near_device_new() else { throw NearPhoneFailure("本机直连初始化失败。") }
        handle = pointer
    }

    deinit {
        near_device_stop(handle)
        let address = UInt(bitPattern: handle)
        queue.async { near_device_free(OpaquePointer(bitPattern: address)) }
    }

    func stop() { near_device_stop(handle) }
    var pairConnected: Bool { near_pair_connected(handle) != 0 }

    var pin: String? {
        let code = near_pair_code(handle)
        return code == 0 ? nil : String(format: "%06u", code - 1)
    }

    func request(_ op: Operation, port: UInt16 = 0, data: Data = Data(),
                 x: Double = 0, y: Double = 0) async throws -> Data {
        try Task.checkCancellation()
        let bytes: Data = try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                let reply = data.withUnsafeBytes { buffer in
                    near_device_request(handle, op.rawValue, port, buffer.bindMemory(to: UInt8.self).baseAddress,
                                        buffer.count, x, y)
                }
                guard reply.status == 0, let pointer = reply.bytes else {
                    near_reply_free(reply)
                    let error = Self.error(reply.status)
                    lock.withLock { if firstFailure == nil { firstFailure = error } }
                    continuation.resume(throwing: error)
                    return
                }
                if op == .capture, reply.count > 0 {
                    // 原始 PNG 直接交给 Data。Rust 的 Box 只能由配套析构函数释放。
                    let png = Data(bytesNoCopy: pointer, count: reply.count, deallocator: .custom { base, count in
                        near_reply_free(NearDeviceReply(status: 0, bytes: base.assumingMemoryBound(to: UInt8.self), count: count))
                    })
                    continuation.resume(returning: png)
                } else {
                    let result = Data(bytes: pointer, count: reply.count)
                    near_reply_free(reply)
                    continuation.resume(returning: result)
                }
            }
        }
        try Task.checkCancellation()
        return bytes
    }

    func verify(port: UInt16) async throws {
        var record = try NearPairStore.load()
        defer { record.resetBytes(in: 0..<record.count) }
        let next = try await request(.verify, port: port, data: record)
        guard next.count == 2 else { throw NearPhoneFailure("未收到协商端口。") }
        let listener = UInt16(next[0]) << 8 | UInt16(next[1])
        guard listener >= 49152, listener != port, listener != 62078 else {
            throw NearPhoneFailure("协商的本机数据端口无效。")
        }
    }

    static func error(_ code: Int32) -> Error {
        switch code {
        case 2: return NearPhoneFailure("未完成本机配对。请回 Near「设置 → 操控手机」重新发起。")
        case 3: return NearPhoneFailure("本机配对记录无效。")
        case 4: return NearPhoneFailure("已有配对验证未通过，请检查系统配对状态。")
        case 5: return NearPhoneFailure("本机 TCP 或 TLS-PSK 隧道建立失败。")
        case 6: return NearPhoneFailure("RSD 握手失败。")
        case 7: return NearPhoneFailure("RSD 缺少所需的开发者服务。请核对开发者模式及系统版本。")
        case 8: return NearImageRequired()
        case 9: return NearPhoneFailure("无法确认活动内屏、尺寸或方向。")
        case 10: return NearPhoneFailure("触摸服务或回执不可用。")
        case 11: return NearPhoneFailure("未取得有效的 PNG 截图。")
        case 12: return NearPhoneFailure("本机连接超时，已停止。")
        case 13: return CancellationError()
        case 14: return NearPhoneFailure("本机连接正忙。")
        case 15: return NearPhoneFailure("系统屏幕会话未建立或已中断，触控不可用。")
        case 16: return NearPhoneFailure("30 秒内未收到本机配对请求。请检查本地网络权限，连接 Wi-Fi 后重新发起并点选新出现的 Near。")
        case 17: return NearPhoneFailure("收到本机请求，但在生成配对码前握手中断。请重新发起配对。")
        case 18: return NearPhoneFailure("配对码已生成，但输码或系统确认未完成。请重新发起，旧码已失效。")
        case 19: return NearPhoneFailure("RSD 截图服务无法建立连接。")
        case 20: return NearPhoneFailure("无法读取开发者支持镜像，请重新下载。")
        case 21: return NearPhoneFailure("Apple 签发或系统挂载未完成，请检查网络和开发者模式。")
        default: return NearPhoneFailure("本机直连状态无效。")
        }
    }
}
#endif
