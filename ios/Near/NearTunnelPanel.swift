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
            Text("临时 VPN 可能断开其他 VPN。这里只检查配对端口的 TCP 握手，结束后自动断开，不会启动上方的控制服务。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(tunnel.testing ? "停止并断开" : "测试 VPN 端口") {
                    tunnel.toggle()
                }
                .buttonStyle(.borderedProminent)
                if tunnel.testing { ProgressView() }
            }
            #if NEAR_DIRECT
            Text("实验直连仅用于这台已解锁的 iPhone。请先开启开发者模式。直连期间仅允许在 Near 前台截图和点击，离开此页即断开。")
                .font(.caption).foregroundStyle(.secondary)
            if let pin = tunnel.pin {
                Text("系统配对码 \(pin)").font(.headline).privacySensitive()
            }
            if !tunnel.testing {
                Button("配对这台 iPhone") { tunnel.pair() }
                Button("连接本机并切换到直连（限时）") { tunnel.toggle(direct: true) }
                Button("删除本机直连记录", role: .destructive) { tunnel.confirmForget = true }
                    .confirmationDialog("仅从本机钥匙串删除直连记录？", isPresented: $tunnel.confirmForget) {
                        Button("删除记录", role: .destructive) { tunnel.forget() }
                    }
            }
            #endif
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .contentCard(radius: 16, material: .thinMaterial)
        .padding(.horizontal, 18)
        .onDisappear { tunnel.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            tunnel.cancel()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            tunnel.leaveForeground()
        }
    }
}

@MainActor
private final class NearTunnelCheck: ObservableObject {
    @Published private(set) var note = "未测试"
    @Published private(set) var testing = false
    private var work: Task<Void, Never>?
    private var manager: NETunnelProviderManager?
    // 重签后扩展标识未必是主包名拼后缀。只选择随当前应用嵌入的 packet tunnel。
    private var embeddedProviderID: String? {
        guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent("NearTunnel.appex"),
              let plugin = Bundle(url: url),
              let info = plugin.infoDictionary?["NSExtension"] as? [String: Any],
              info["NSExtensionPointIdentifier"] as? String == "com.apple.networkextension.packet-tunnel"
        else { return nil }
        return plugin.bundleIdentifier
    }

    #if NEAR_DIRECT
    @Published private(set) var pin: String?
    @Published var confirmForget = false
    private var discovery: NearSelfPair?
    private var link: NearDeviceLink?
    private var active: NearDirectControl?

    func forget() {
        guard !testing else { return }
        do {
            try NearPairStore.forget()
            note = "已删除本机直连记录，系统侧授权请在开发者模式中管理。"
        } catch { note = error.localizedDescription }
    }

    func pair() {
        guard !testing, UIApplication.shared.isProtectedDataAvailable else { return }
        testing = true
        note = "正在发布本机配对服务…"
        work = Task {
            defer { finish() }
            do {
                let device = try NearDeviceLink()
                link = device
                let service = NearSelfPair()
                discovery = service
                try await service.pair(on: device) { [weak self] code in
                    self?.pin = code
                    self?.note = code == nil
                        ? "请到设置 → 隐私与安全性 → 开发者模式批准 Near。如系统要求验证码，请返回此页查看。"
                        : "请在系统配对界面输入此码，不要分享。"
                }
                note = "已保存本机配对记录。可手动连接验证 RSD。"
            } catch is CancellationError { note = "已停止配对" }
            catch { note = error.localizedDescription }
        }
    }

    private func runDirect(_ session: NETunnelProviderSession, port: UInt16) async throws {
        let device = try NearDeviceLink()
        link = device
        note = "正在验证本机配对…"
        guard try await Self.message(3, session, port: port) else { throw NearPhoneFailure("控制端口未获准。") }
        let next = try await device.verify(port: port)
        try Task.checkCancellation()
        guard try await Self.message(4, session, port: next) else { throw NearPhoneFailure("协商端口未获准。") }
        let backend = NearDirectControl(device)
        active = backend
        note = "正在建立 TLS-PSK 隧道并检查 RSD、屏幕及触摸服务…"
        let display = try await backend.open()
        try Task.checkCancellation()
        try NearPhoneControl.shared.useDirect(backend)
        note = "已直连本机 · \(Int(display.width)) × \(Int(display.height)) 点 · 仅限 Near 前台"
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(45)
        while clock.now < deadline {
            if let fault = device.failure { throw fault }
            guard session.status == .connected else { throw NearPhoneFailure("VPN 已断开。") }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        note = "直连验收时间结束，已切回 iCTRL。"
    }
    #endif

    func leaveForeground() {
        #if NEAR_DIRECT
        // 配对时需要切到系统设置，只有操控阶段要求持续位于前台。
        if active != nil { cancel() }
        #endif
    }

    private func finish() {
        #if NEAR_DIRECT
        active?.stop()
        active = nil
        link?.stop()
        link = nil
        discovery?.stop()
        discovery = nil
        pin = nil
        #endif
        manager?.connection.stopVPNTunnel()
        manager = nil
        testing = false
        work = nil
    }

    func cancel() {
        work?.cancel()
        #if NEAR_DIRECT
        active?.stop()
        link?.stop()
        discovery?.stop()
        pin = nil
        #endif
        manager?.connection.stopVPNTunnel()
    }

    @MainActor
    func toggle(direct: Bool = false) {
        if testing {
            cancel()
            return
        }
        testing = true
        work = Task {
            defer { finish() }
            do {
                guard let providerID = embeddedProviderID, !providerID.isEmpty else {
                    note = "当前安装包缺少有效的 NearTunnel 扩展，请检查重签后是否保留了扩展。"
                    return
                }
                #if NEAR_DIRECT
                var controlPort: UInt16?
                if direct {
                    guard NearPhoneControl.shared.canConnectDirect else { throw NearPhoneFailure("请先结束当前手机操作。") }
                    note = "正在通过 Bonjour 查找本机 RemotePairing 服务…"
                    let service = NearSelfPair()
                    discovery = service
                    controlPort = try await service.localPort()
                    try Task.checkCancellation()
                }
                #endif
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
                if direct {
                    try session.startTunnel(options: ["nearDirect": NSNumber(value: true)])
                } else {
                    // 仅本次诊断由启动选项开启原有的单端口、限时握手。就绪由启动完成回调保证。
                    try session.startTunnel(options: ["nearProbe": NSNumber(value: true)])
                }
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
                #if NEAR_DIRECT
                if let controlPort {
                    try await runDirect(session, port: controlPort)
                    return
                }
                #endif
                note = "VPN 已连接，正在检查本机配对端口…"
                try Task.checkCancellation()
                let connected = await Self.connect()
                try Task.checkCancellation()
                guard session.status == .connected else { throw NearPhoneFailure("检查端口时 VPN 已断开") }
                let returned: Bool
                do {
                    returned = try await Self.message(2, session)
                } catch {
                    try Task.checkCancellation()
                    let tcp = connected ? "本机 TCP 已连接" : "本机 TCP 未连接"
                    note = "\(tcp)，扩展未确认握手。\(error.localizedDescription)"
                    return
                }
                try Task.checkCancellation()
                if connected && returned {
                    note = "本机 TCP 49152 握手成功，服务身份尚未验证"
                } else {
                    note = "未确认 49152 握手。请检查开发者模式，配对端口也可能已变化"
                }
            } catch is CancellationError {
                note = "已停止测试"
            } catch {
                note = "连接测试失败 · " + error.localizedDescription
            }
        }
    }

    private static func message(_ code: UInt8, _ session: NETunnelProviderSession, port: UInt16? = nil) async throws -> Bool {
        var bytes = Data([code])
        if let port { bytes.append(contentsOf: [UInt8(port >> 8), UInt8(port & 255)]) }
        return try await withCheckedThrowingContinuation { continuation in
            let reply = NearTunnelReply(continuation)
            do {
                try session.sendProviderMessage(bytes) { data in
                    guard let data, data == Data([0]) || data == Data([1]) else {
                        reply.finish(.failure(NearPhoneFailure("VPN 扩展通信异常（指令 \(code)），没有有效回执")))
                        return
                    }
                    reply.finish(.success(data == Data([1])))
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    reply.finish(.failure(NearPhoneFailure("等待 VPN 扩展响应超时")))
                }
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
