import Foundation
import NetworkExtension

/// 每次启动独占一份观察记录，保留配置到异步断开结束。系统的最近错误本身没有本次编号。
@MainActor
final class NearTunnelMonitor {
    private let profile: NETunnelProviderManager
    let session: NETunnelProviderSession
    private let tag: String
    let began = ProcessInfo.processInfo.systemUptime
    private var observer: NSObjectProtocol?
    private var previous: NEVPNStatus?
    private var history: [String] = []
    private var accepted = false
    private var started = false
    private var ending = false
    private(set) var requestedStop: TimeInterval?
    private var lastError: String?

    init(profile: NETunnelProviderManager, session: NETunnelProviderSession, tag: String) {
        self.profile = profile
        self.session = session
        self.tag = tag
    }

    private var elapsed: Int { Int((ProcessInfo.processInfo.systemUptime - began) * 1000) }

    @discardableResult
    private func record() -> NEVPNStatus {
        let status = session.status
        guard previous != status else { return status }
        previous = status
        if [.connecting, .connected, .reasserting, .disconnecting].contains(status) { started = true }
        let event = "+\(elapsed) ms 状态 \(status.rawValue)"
        if history.count == 24 { history.removeFirst() }
        history.append(event)
        NearLog.log("vpn", "[\(tag)] \(event)")
        return status
    }

    func start(direct: Bool, trace: String) async throws {
        try Task.checkCancellation()
        observer = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange,
                                                          object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.record() }
        }
        let mode = direct ? "nearDirect" : "nearProbe"
        try session.startTunnel(options: [mode: NSNumber(value: true), "nearAttempt": trace as NSString])
        accepted = true
        let clock = ContinuousClock()
        let until = clock.now + .seconds(12)
        repeat {
            try Task.checkCancellation()
            let status = record()
            if status == .connected { return }
            if started && (status == .invalid || status == .disconnected || status == .disconnecting) {
                throw NearPhoneFailure("扩展在启动阶段断开")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        } while clock.now < until
        throw NearPhoneFailure(started ? "隧道启动超过 12 秒" : "12 秒内未观察到扩展进入连接状态")
    }

    // 取消按钮和工作任务的 defer 可能先后到达。只报告第一次决定，避免覆盖外部断开的证据。
    func stop(reason: String, report: (String) -> Void) {
        guard !ending else { return }
        ending = true
        let status = record()
        let prefix = "断开 · +\(elapsed) ms · 状态 \(status.rawValue)"
        guard accepted else {
            report("\(prefix) · 启动请求未完成，主 App 未发出停止请求")
            return
        }
        if status == .disconnecting || (started && (status == .disconnected || status == .invalid)) {
            report("\(prefix) · VPN 已先行断开或正在断开，主 App 未请求停止。请核对扩展和系统记录。")
            return
        }
        // 尚未观察到 connecting 时也要撤销已提交的启动请求，防止取消后才连上。
        report("\(prefix) · 主 App 请求\(started ? "停止 VPN" : "撤销待确认的启动") · \(reason)")
        requestedStop = ProcessInfo.processInfo.systemUptime
        session.stopVPNTunnel()
    }

    func disconnectReport() async -> String {
        defer {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
        }
        let result = await disconnectError()
        return "VPN 状态变化 · " + history.joined(separator: " → ") + "\n" + result
    }

    private func disconnectError() async -> String {
        guard accepted else { return "未查询上次连接的断开错误。" }
        // stopVPNTunnel 是异步请求。既不在状态 3 时取旧错误，也不无限等待系统回调。
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !Task.isCancelled {
            let status = record()
            if status == .disconnected || status == .invalid { break }
            guard clock.now < deadline else { return "3 秒内未确认断开，未读取最近错误。" }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard !Task.isCancelled else { return "" }
        let label = started ? "系统最近断开错误" : "系统最近断开错误（未观测到本次启动，可能来自上次）"
        session.fetchLastDisconnectError { [weak self] error in
            let message = error.map { Self.errorCodes($0 as NSError) } ?? "未返回错误码"
            Task { @MainActor in self?.lastError = message }
        }
        let until = clock.now + .seconds(2)
        while !Task.isCancelled && lastError == nil && clock.now < until {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return "\(label) · \(lastError ?? "2 秒内未收到回调")"
    }

    private nonisolated static func errorCodes(_ error: NSError) -> String {
        var codes = ["\(error.domain) \(error.code)"]
        var cause = error.userInfo[NSUnderlyingErrorKey] as? NSError
        for _ in 0..<3 {
            guard let next = cause else { break }
            codes.append("\(next.domain) \(next.code)")
            cause = next.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        if error.domain == "NEVPNConnectionErrorDomain", error.code == 12 {
            codes.append("请核对同编号的 startTunnel entered 记录及两端的 Packet Tunnel 权限。")
        }
        return codes.joined(separator: " · ")
    }
}
