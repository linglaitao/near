import SwiftUI
import Network
import NetworkExtension
import UIKit

struct NearTunnelPanel: View {
    @StateObject private var tunnel = NearTunnelCheck()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("高级诊断 · VPN 配对端口").font(.headline)
            Text("\(UIDevice.current.model) · iOS \(UIDevice.current.systemVersion) · 本机系统读取")
                .font(.caption).foregroundStyle(.secondary)
            Text(tunnel.note).font(.subheadline)
            Text("此测试不会启动手机控制服务。临时 VPN 可能断开其他 VPN。仅测试本机配对端口，结束后自动断开。尚未配对或接入 RSD。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(tunnel.testing ? "停止测试" : "测试 VPN 端口") {
                    tunnel.toggle()
                }
                .buttonStyle(.borderedProminent)
                if tunnel.testing { ProgressView() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 18)
        .onDisappear { tunnel.cancel() }
    }
}

@MainActor
private final class NearTunnelCheck: ObservableObject {
    @Published private(set) var note = "未测试"
    @Published private(set) var testing = false
    private var work: Task<Void, Never>?
    private var manager: NETunnelProviderManager?
    private var providerID: String { (Bundle.main.bundleIdentifier ?? "com.near.app") + ".NearTunnel" }

    func cancel() {
        work?.cancel()
        manager?.connection.stopVPNTunnel()
    }

    func toggle() {
        if testing {
            cancel()
            return
        }
        testing = true
        work = Task {
            defer {
                manager?.connection.stopVPNTunnel()
                manager = nil
                testing = false
                work = nil
            }
            do {
                note = "正在载入 Near 本机 VPN…"
                let saved = try await NETunnelProviderManager.loadAllFromPreferences()
                try Task.checkCancellation()
                let profile = saved.first {
                    ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerID
                } ?? NETunnelProviderManager()
                guard [.invalid, .disconnected].contains(profile.connection.status) else {
                    note = "Near 隧道正在使用，请先在系统设置中断开"
                    return
                }
                let config = NETunnelProviderProtocol()
                config.providerBundleIdentifier = providerID
                config.serverAddress = "10.7.0.1"
                config.disconnectOnSleep = true
                profile.protocolConfiguration = config
                profile.localizedDescription = "Near 本机操控"
                profile.isOnDemandEnabled = false
                profile.isEnabled = true
                note = "请允许添加 Near VPN 配置"
                try await profile.saveToPreferences()
                try await profile.loadFromPreferences()
                try Task.checkCancellation()
                guard let session = profile.connection as? NETunnelProviderSession else {
                    note = "无法创建扩展会话，请检查 NearTunnel 签名"
                    return
                }
                note = "正在启动隧道…"
                try session.startTunnel()
                manager = profile
                for _ in 0..<60 {
                    if session.status == .connected { break }
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
                try Task.checkCancellation()
                guard session.status == .connected else {
                    note = "VPN 未连接，请检查扩展是否嵌入及两端签名权限"
                    return
                }
                note = "VPN 已连接，正在检查本机配对端口…"
                guard try await Self.message(1, session) else {
                    note = "VPN 已连接，扩展未就绪"
                    return
                }
                try Task.checkCancellation()
                let connected = await Self.connect()
                try Task.checkCancellation()
                let returned = try await Self.message(2, session)
                try Task.checkCancellation()
                if connected && returned {
                    note = "本机 TCP 49152 握手成功，服务身份尚未验证"
                } else {
                    note = "VPN 已连接，未确认 49152 握手。请检查开发者模式，配对端口也可能已变化"
                }
            } catch is CancellationError {
                note = "已停止测试"
            } catch {
                note = "连接测试失败 · " + error.localizedDescription
            }
        }
    }

    private static func message(_ code: UInt8, _ session: NETunnelProviderSession) async throws -> Bool {
        return try await withCheckedThrowingContinuation { continuation in
            let reply = NearTunnelReply(continuation)
            do {
                try session.sendProviderMessage(Data([code])) { data in
                    reply.finish(.success(data == Data([1])))
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { reply.finish(.success(false)) }
            } catch {
                reply.finish(.failure(error))
            }
        }
    }

    private static func connect() async -> Bool {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "10.7.0.2", port: .any)
        let socket = NWConnection(host: "10.7.0.1", port: 49152, using: parameters)
        defer { socket.cancel() }
        socket.start(queue: .main)
        for _ in 0..<40 {
            if Task.isCancelled { return false }
            switch socket.state {
            case .ready: return true
            case .failed, .cancelled: return false
            default: try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        return false
    }
}

// The provider callback and the timeout can race. Only one may resume the caller.
private final class NearTunnelReply: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: CheckedContinuation<Bool, Error>?

    init(_ value: CheckedContinuation<Bool, Error>) { pending = value }

    func finish(_ result: Result<Bool, Error>) {
        lock.lock()
        let value = pending
        pending = nil
        lock.unlock()
        value?.resume(with: result)
    }
}
