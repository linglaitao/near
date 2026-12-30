import Foundation
import Network

/// VPN 可能遮住默认路径。分别观察两种物理网络，只用于解释结果，不拦截蜂窝尝试。
@MainActor
final class NearTunnelProbe {
    private let wifi = NWPathMonitor(requiredInterfaceType: .wifi)
    private let cellular = NWPathMonitor(requiredInterfaceType: .cellular)
    private var wifiUp: Bool?
    private var cellularUp: Bool?
    private(set) var localNetworkDenied = false

    init() {
        wifi.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in self?.wifiUp = path.status == .satisfied }
        }
        cellular.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in self?.cellularUp = path.status == .satisfied }
        }
        wifi.start(queue: .main)
        cellular.start(queue: .main)
    }

    func stop() {
        wifi.cancel()
        cellular.cancel()
    }

    var network: String {
        func state(_ up: Bool?) -> String { up.map { $0 ? "可用" : "不可用" } ?? "未知" }
        return "Wi-Fi \(state(wifiUp)) · 蜂窝 \(state(cellularUp))"
    }

    var hint: String {
        if localNetworkDenied { return "系统拒绝了本地网络访问，请在设置中允许 Near 访问本地网络后重试。" }
        if wifiUp == false && cellularUp == true {
            return "当前蜂窝可用，Wi-Fi 未连通。这步请先连上 Wi-Fi 或另一台手机的热点，再回 Near 重连。只打开 Wi-Fi 开关不够，无需电脑。"
        }
        if wifiUp == true {
            return "已检测到 Wi-Fi。请在「高级诊断」查看本次收发包数与端口错误，无需重新配对。"
        }
        return "请先接入 Wi-Fi 再重连。若仍失败，请复制「高级诊断」中的连接诊断。"
    }

    struct Result {
        let connected: Bool
        let timedOut: Bool
        let detail: String
    }

    // 与 Native/Reach.rs 一样约束本地地址。它不等于指定 utun，实际收包另看同编号扩展计数。
    func connect(_ port: UInt16, limitMS: UInt64) async throws -> Result {
        guard let endpoint = NWEndpoint.Port(rawValue: port) else {
            return Result(connected: false, timedOut: false, detail: "TCP \(port) · 端口无效")
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "10.7.0.2", port: .any)
        let socket = NWConnection(host: "10.7.0.1", port: endpoint, using: parameters)
        defer { socket.cancel() }
        let start = DispatchTime.now().uptimeNanoseconds
        var waiting: NWError?
        var pathInfo = "系统未提供路径"
        socket.start(queue: .main)
        while true {
            try Task.checkCancellation()
            if let path = socket.currentPath {
                pathInfo = Self.describe(path)
                if path.status == .unsatisfied && path.unsatisfiedReason == .localNetworkDenied {
                    localNetworkDenied = true
                }
            }
            let ms = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            let outcome: String
            var connected = false
            var timedOut = false
            let state = socket.state
            switch state {
            case .ready:
                connected = true
                outcome = "已接通，有 TCP 应答，服务身份待验证"
            case .failed(let error):
                if case .posix(.ETIMEDOUT) = error { timedOut = true }
                outcome = "失败 · " + Self.describe(error)
            case .cancelled:
                outcome = "系统取消"
            default:
                if case .waiting(let error) = state { waiting = error }
                if ms < limitMS {
                    try await Task.sleep(nanoseconds: 50_000_000)
                    continue
                }
                timedOut = waiting == nil
                if case .posix(.ETIMEDOUT)? = waiting { timedOut = true }
                outcome = "App 限时 \(limitMS) ms 已到，无法判断是否监听" + (waiting == nil ? " · 无系统错误码" : "")
            }
            let previous = waiting.map { " · 等待时 " + Self.describe($0) } ?? ""
            return Result(connected: connected, timedOut: timedOut,
                          detail: "TCP \(port) · \(ms) ms · \(outcome)\(previous)\n路径 \(pathInfo)")
        }
    }

    private static func describe(_ error: NWError) -> String {
        switch error {
        case .posix(.ECONNREFUSED): return "POSIX \(POSIXErrorCode.ECONNREFUSED.rawValue) · 连接被拒，可能没有服务监听"
        case .posix(let code): return "POSIX \(code.rawValue) · \(error.localizedDescription)"
        case .dns(let code): return "DNS \(code)"
        case .tls(let code): return "TLS \(code)"
        @unknown default: return error.localizedDescription
        }
    }

    private static func describe(_ path: NWPath) -> String {
        let types: [(NWInterface.InterfaceType, String)] = [
            (.wifi, "Wi-Fi"), (.cellular, "蜂窝"), (.wiredEthernet, "有线"),
            (.loopback, "lo"), (.other, "其他")
        ]
        let names = types.compactMap { path.usesInterfaceType($0.0) ? $0.1 : nil }
        var details = [String(describing: path.status)] + names
        if path.status == .unsatisfied { details.append(String(describing: path.unsatisfiedReason)) }
        if case .hostPort(.ipv4(let address), _)? = path.localEndpoint {
            details.append(address.rawValue == Data([10, 7, 0, 2]) ? "本地 10.7.0.2" : "本地地址不匹配")
        }
        return details.joined(separator: " · ")
    }
}
