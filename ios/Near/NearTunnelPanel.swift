import SwiftUI
import Network
import NetworkExtension
import UIKit

struct NearTunnelPanel: View {
    @ObservedObject private var tunnel = NearTunnelCheck.shared

    private var deviceSymbol: String {
        if UIDevice.current.userInterfaceIdiom == .pad { return "ipad" }
        if #available(iOS 16.1, *) { return "iphone.gen3" }
        return "iphone"
    }

    private var supportsWirelessPairing: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("本机直连", systemImage: deviceSymbol).font(.headline)
            Text("\(UIDevice.current.model) · iOS \(UIDevice.current.systemVersion)")
                .font(.caption).foregroundStyle(.secondary)
            Text(tunnel.note).font(.subheadline).textSelection(.enabled)
            #if NEAR_DIRECT
            if let started = tunnel.pairStarted {
                HStack {
                    ProgressView()
                    Text("配对已用时")
                    Text(started, style: .timer).monospacedDigit().fixedSize()
                }.font(.caption)
            }
            if let pin = tunnel.pin {
                Text("Near 配对码 \(pin)").font(.headline).privacySensitive()
            }
            if supportsWirelessPairing, !tunnel.paired, let status = tunnel.pairActivityStatus {
                pairActivityHint(status)
            }
            if (tunnel.showNetworkSettings && !tunnel.testing) ||
                (supportsWirelessPairing && !tunnel.paired && tunnel.pairActivityStatus == .disabled),
               let url = URL(string: UIApplication.openSettingsURLString) {
                Link("打开 Near 的系统设置", destination: url)
            }
            if tunnel.testing {
                let stopTitle = tunnel.connected ? "断开本机" : "取消并断开"
                Button(tunnel.pairStarted == nil ? stopTitle : "停止配对", role: .destructive) { tunnel.cancel() }
                    .buttonStyle(.bordered)
            } else {
                if tunnel.paired {
                    Button("连接本机并开启屏幕会话") { tunnel.toggle(direct: true) }
                        .buttonStyle(.borderedProminent)
                    if supportsWirelessPairing && tunnel.needsImage {
                        Button("安装开发者支持镜像并重连") { tunnel.confirmImage = true }
                            .confirmationDialog("在这台设备上安装开发者支持镜像？", isPresented: $tunnel.confirmImage, titleVisibility: .visible) {
                                Button("下载、验证并安装") { tunnel.toggle(direct: true, install: true) }
                            } message: {
                                Text("首次从 GitHub 下载约 21 MB 并校验。安装时通过 HTTP 向 Apple 提交设备个性化标识和随机数以申请签名，请使用可信网络。重启后可能需要重新安装。")
                            }
                    }
                    Button("删除本机配对记录", role: .destructive) { tunnel.confirmForget = true }
                        .confirmationDialog("仅从本机钥匙串删除直连记录？", isPresented: $tunnel.confirmForget) {
                            Button("删除记录", role: .destructive) { tunnel.forget() }
                        }
                } else if supportsWirelessPairing {
                    let title = UIDevice.current.userInterfaceIdiom == .pad ? "配对这台 iPad" : "配对这台 iPhone"
                    Button(title) { tunnel.pair() }
                        .buttonStyle(.borderedProminent)
                    Text("先打开系统「设置 → 隐私与安全性 → 开发者模式」，再回 Near 点「\(title)」。允许本地网络后，请在 30 秒内回设置点选 Near。配对期间局域网可见临时名称，仅接收这台设备的连接。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("本机无线首配需要 iOS 或 iPadOS 27 及以上版本。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if tunnel.paired {
                Text("已配对，连接时无需再输码。缺少开发者服务时可在本页准备支持镜像。若系统询问是否添加 VPN 配置，确认由 Near 发起后再允许。启动时可能断开其他 VPN。")
                    .font(.caption).foregroundStyle(.secondary)
                Text("触控期间屏幕画面仅在本机传输，用后即丢弃，不录音。仅主动截图时保存图片。")
                    .font(.caption).foregroundStyle(.secondary)
                Text("连接后回到 Near 聊天即可操控。仅限解锁且 Near 在前台，切后台或满 15 分钟自动断开。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if supportsWirelessPairing {
                Text("开发者模式开关本身不会批准配对。首配无需启动 VPN。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            #else
            Text("当前构建不支持本机直连，请使用真机版本。")
            #endif
            DisclosureGroup("高级诊断") {
                Text(tunnel.bundleSummary).font(.caption).textSelection(.enabled)
                if !tunnel.diagnostic.isEmpty { Text(tunnel.diagnostic).font(.caption).textSelection(.enabled) }
                if !tunnel.attempt.isEmpty {
                    Text("本次日志编号 \(tunnel.attempt) · 系统日志筛选 NearTunnel / vpn")
                        .font(.caption).textSelection(.enabled)
                    Button("复制连接诊断") {
                        UIPasteboard.general.string = "NearTunnel [\(tunnel.attempt)] · iOS \(UIDevice.current.systemVersion)\n\(tunnel.bundleSummary)\n\(tunnel.note)\n\(tunnel.diagnostic)"
                    }.disabled(tunnel.testing)
                }
                Text("端口测试不会发起配对。临时 VPN 可能断开其他 VPN，测试结束后会断开。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("测试 VPN 端口") { tunnel.toggle() }.disabled(tunnel.testing)
                #if !NEAR_DIRECT
                if tunnel.testing { Button("停止测试") { tunnel.cancel() } }
                #endif
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .contentCard(radius: 16, material: .thinMaterial)
        .padding(.horizontal, 18)
        .onAppear { tunnel.refreshPairing() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if !tunnel.testing { tunnel.refreshPairing() }
        }
    }

    #if NEAR_DIRECT
    @MainActor
    private func pairActivityHint(_ status: NearPairActivity.Status) -> some View {
        Group {
            switch status {
            case .disabled:
                Text("没开实时活动。请到系统设置里打开 Near 的「实时活动」，也可以切回 Near 查看配对码。")
            case .waitingForForeground:
                Text("回到 Near 前台后会尝试开启实时活动。")
            case .unavailable:
                Text("当前安装的 Near 缺少可用的实时活动扩展。请切回 Near 查看配对码。")
            case .failed:
                Text("系统未能启动实时活动。请切回 Near 查看配对码。")
            case .dismissed:
                Text("实时活动已收起。请切回 Near 查看配对码。")
            case .live:
                Text("可切回 Near 查看配对码。支持灵动岛的机型也可长按灵动岛查看。")
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }
    #endif
}

// 生命周期归 App 持有，离开设置返回聊天不会切断连接。
@MainActor
final class NearTunnelCheck: ObservableObject {
    static let shared = NearTunnelCheck()
    @Published private(set) var note = "尚未连接"
    @Published private(set) var testing = false
    @Published private(set) var connected = false
    @Published private(set) var attempt = ""
    @Published private(set) var diagnostic = ""
    @Published private(set) var paired = false
    // 包内声明在本次安装期间固定。实际共享权限仍由容器和钥匙串的读写结果判断。
    let bundleSummary: String = {
        func description(_ name: String, _ bundle: Bundle?) -> String {
            guard let bundle else { return "\(name) · 未找到" }
            let group = bundle.infoDictionary?["NearTunnelGroup"] as? String
            return "\(name) · \(bundle.bundleIdentifier ?? "无 ID") · \(group ?? "未声明组")"
        }
        var lines = ["安装包声明（Bundle ID / App Group）", description("Near", Bundle.main)]
        for name in ["NearTunnel", "NearWidget"] {
            let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent(name + ".appex")
            lines.append(description(name, url.flatMap { Bundle(url: $0) }))
        }
        return lines.joined(separator: "\n")
    }()

    var summary: String {
        if connected { return "本机已连接" }
        if testing { return "处理中…" }
        return paired ? "已配对 · 未连接" : "本机直连"
    }

    func refreshPairing() {
        #if NEAR_DIRECT
        paired = NearPairStore.hasRecord
        if pairStarted == nil {
            pairActivityStatus = paired ? nil : NearPairActivity.availabilityIssue
        }
        #endif
    }

    private var work: Task<Void, Never>?
    private var readDiagnostic: Task<Void, Never>?
    private var manager: NETunnelProviderManager?
    // 重签后扩展标识未必是主包名拼后缀。只选择随当前应用嵌入的 packet tunnel。
    private var embeddedProviderID: String? {
        guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent("NearTunnel.appex"),
              let plugin = Bundle(url: url),
              let info = plugin.infoDictionary?["NSExtension"] as? [String: Any],
              info["NSExtensionPointIdentifier"] as? String == "com.apple.networkextension.packet-tunnel",
              let principal = info["NSExtensionPrincipalClass"] as? String,
              principal.hasSuffix(".PacketTunnelProvider"),
              let executable = plugin.executableURL, FileManager.default.fileExists(atPath: executable.path)
        else { return nil }
        return plugin.bundleIdentifier
    }

    #if NEAR_DIRECT
    @Published private(set) var pin: String?
    @Published private(set) var pairStarted: Date?
    @Published private(set) var pairActivityStatus: NearPairActivity.Status?
    @Published private(set) var showNetworkSettings = false
    @Published var confirmForget = false
    @Published var confirmImage = false
    @Published private(set) var needsImage = false
    private var installing = false
    private var discovery: NearSelfPair?
    private var link: NearDeviceLink?
    private var active: NearDirectControl?

    func forget() {
        guard !testing else { return }
        showNetworkSettings = false
        do {
            try NearPairStore.forget()
            needsImage = false
            readDiagnostic?.cancel()
            diagnostic = ""
            refreshPairing()
            note = "已删除 Near 的本机配对记录，系统侧授权未更改。"
        } catch { note = error.localizedDescription }
    }

    func pair() {
        guard !testing else { return }
        guard UIApplication.shared.isProtectedDataAvailable else { note = "请先解锁设备。"; return }
        testing = true
        pairStarted = Date()
        note = "正在准备配对…"
        work = Task {
            defer { finish() }
            do {
                let device = try NearDeviceLink()
                link = device
                let service = NearSelfPair()
                discovery = service
                let elapsed = NearPhoneTimings.shared.start("首次配对（含等待批准）")
                defer { elapsed() }
                try await service.pair(on: device, activityStatus: { [weak self] status in
                    self?.pairActivityStatus = status
                }) { [weak self] message, code in
                    guard !Task.isCancelled else { return }
                    self?.pin = code
                    self?.note = message
                }
                refreshPairing()
                note = "配对记录已保存。点「连接本机并开启屏幕会话」继续。"
            } catch is CancellationError { note = "已停止配对，本次服务已关闭。" }
            catch { note = error.localizedDescription }
        }
    }

    private func runDirect(_ session: NETunnelProviderSession, port: UInt16, image: URL?, ready: () -> Void) async throws {
        let device = try NearDeviceLink()
        link = device
        note = "正在验证本机配对端口 \(port)…"
        do {
            let verify = NearPhoneTimings.shared.start("配对验证")
            defer { verify() }
            do { try await device.verify(port: port) }
            catch is CancellationError { throw CancellationError() }
            catch {
                throw NearPhoneFailure("本机配对端口 \(port) 验证失败。\(error.localizedDescription)")
            }
        }
        try Task.checkCancellation()
        guard session.status == .connected else { throw NearPhoneFailure("验证配对时 VPN 已断开。") }
        if let image {
            guard UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable else {
                throw NearPhoneFailure("请解锁并保持 Near 在前台安装镜像。")
            }
            note = "正在申请 Apple 签名并挂载开发者支持镜像…"
            let stopTimer = NearPhoneTimings.shared.start("开发者支持镜像安装")
            defer { stopTimer() }
            let result = try await device.request(.mountImage, data: Data(image.path.utf8))
            guard result.count == 1, session.status == .connected else {
                throw NearPhoneFailure("安装后未能确认本机连接，请重连。")
            }
            // RSD 返回的是连接时的服务快照，挂载后必须重新验证并创建新隧道。
            note = "正在重新验证配对并刷新开发者服务…"
            try await Task.sleep(nanoseconds: 700_000_000)
            try await device.verify(port: port)
            try Task.checkCancellation()
        }
        let backend = NearDirectControl(device)
        active = backend
        note = "正在建立 TLS-PSK 隧道并检查 RSD、屏幕及触摸服务…"
        let display = try await backend.open()
        try Task.checkCancellation()
        guard session.status == .connected else { throw NearPhoneFailure("建立屏幕会话时 VPN 已断开。") }
        needsImage = backend.needsImage
        try NearPhoneControl.shared.useDirect(backend)
        connected = true
        ready()
        note = "已直连本机 · \(Int(display.width)) × \(Int(display.height)) 点 · 仅限 Near 前台"
        if let reason = backend.touchFailure { note += "\n触控不可用，仅支持截图和文本输入。\(reason)" }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(900)
        while clock.now < deadline {
            if let fault = device.failure { throw fault }
            guard session.status == .connected else { throw NearPhoneFailure("VPN 已断开。") }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        note = "已达 15 分钟，连接已断开。配对记录仍然保留。"
    }
    #endif

    func leaveForeground() {
        #if NEAR_DIRECT
        // 配对时需要切到系统设置，只有操控阶段要求持续位于前台。
        if active != nil || installing { cancel() }
        #endif
    }

    private func finish() {
        connected = false
        #if NEAR_DIRECT
        installing = false
        active?.stop()
        active = nil
        link?.stop()
        link = nil
        showNetworkSettings = discovery?.policyDenied == true && work?.isCancelled == false
        discovery?.stop()
        discovery = nil
        pin = nil
        if pairStarted != nil {
            pairActivityStatus = paired ? nil : NearPairActivity.availabilityIssue
        }
        pairStarted = nil
        #endif
        manager?.connection.stopVPNTunnel()
        manager = nil
        testing = false
        work = nil
    }

    func cancel() {
        connected = false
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
    func toggle(direct: Bool = false, install: Bool = false) {
        if testing {
            cancel()
            return
        }
        testing = true
        work = Task {
            defer { finish() }
            var phase = "准备 VPN"
            let trace = UUID().uuidString
            attempt = String(trace.prefix(8))
            readDiagnostic?.cancel()
            diagnostic = ""
            do {
                guard let providerID = embeddedProviderID, !providerID.isEmpty else {
                    note = "当前安装包缺少有效的 NearTunnel 扩展，请检查重签后是否保留了扩展。"
                    return
                }
                var candidate: UInt16 = 49152
                #if NEAR_DIRECT
                let elapsed = NearPhoneTimings.shared.start("连接总计")
                defer { if direct { elapsed() } }
                if direct && !NearPhoneControl.shared.canConnectDirect {
                    throw NearPhoneFailure("请先结束当前手机操作。")
                }
                var image: URL?
                if install {
                    guard direct, needsImage, ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 else {
                        throw NearPhoneFailure("请先检查本机开发者服务。")
                    }
                    phase = "准备开发者支持镜像"
                    installing = true
                    note = "正在下载或校验开发者支持镜像…"
                    image = try await NearDeveloperImage.prepare()
                    try Task.checkCancellation()
                }
                phase = "本机端口发现"
                note = "正在查询本机 RemotePairing 端口…"
                let service = NearSelfPair()
                discovery = service
                let discover = NearPhoneTimings.shared.start("Bonjour 本机发现")
                do {
                    defer { discover() }
                    candidate = try await service.localPort()
                } catch {
                    try Task.checkCancellation()
                    if direct { throw error }
                    NearLog.log("vpn", "[\(attempt)] 诊断未取得本机公告，仅检查默认端口")
                }
                try Task.checkCancellation()
                #endif
                note = "正在载入 Near 本机 VPN…"
                phase = "载入 VPN 配置"
                let vpn = NearPhoneTimings.shared.start("VPN 配置与启动")
                defer { vpn() }
                NearLog.log("vpn", "[\(attempt)] 内嵌扩展 \(providerID) · 正在读配置")
                let saved = try await NETunnelProviderManager.loadAllFromPreferences()
                try Task.checkCancellation()
                let matches = saved.filter {
                    ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerID
                }
                guard matches.allSatisfy({ [.invalid, .disconnected].contains($0.connection.status) }) else {
                    note = "Near 隧道正在使用，请先在系统设置中断开"
                    return
                }
                let profile = matches.first(where: { $0.isEnabled }) ?? matches.first ?? NETunnelProviderManager()
                let existing = profile.protocolConfiguration as? NETunnelProviderProtocol
                if existing?.serverAddress != "10.7.0.1" || existing?.disconnectOnSleep != true
                    || (existing?.providerConfiguration?["nearProtocol"] as? String) != "2"
                    || existing?.includeAllNetworks == true || profile.isOnDemandEnabled || !profile.isEnabled {
                    let config = NETunnelProviderProtocol()
                    config.providerBundleIdentifier = providerID
                    config.serverAddress = "10.7.0.1"
                    config.providerConfiguration = ["nearProtocol": "2"]
                    config.disconnectOnSleep = true
                    config.includeAllNetworks = false
                    profile.protocolConfiguration = config
                    profile.localizedDescription = "Near 本机操控"
                    profile.isOnDemandEnabled = false
                    profile.isEnabled = true
                    note = "请允许添加 Near VPN 配置"
                    phase = "保存 VPN 配置"
                    try await profile.saveToPreferences()
                }
                try Task.checkCancellation()
                phase = "重读 VPN 配置"
                try await profile.loadFromPreferences()
                try Task.checkCancellation()
                guard let savedProtocol = profile.protocolConfiguration as? NETunnelProviderProtocol,
                      profile.isEnabled, !profile.isOnDemandEnabled, !savedProtocol.includeAllNetworks,
                      savedProtocol.providerBundleIdentifier == providerID, savedProtocol.serverAddress == "10.7.0.1",
                      savedProtocol.providerConfiguration?["nearProtocol"] as? String == "2" else {
                    throw NearPhoneFailure("重读的 VPN 配置、地址或版本与内嵌扩展不匹配（\(providerID)）。")
                }
                guard let session = profile.connection as? NETunnelProviderSession else {
                    note = "无法创建扩展会话，请检查 NearTunnel 签名"
                    return
                }
                #if NEAR_DIRECT
                diagnostic = NearPairStore.storageStatus
                #endif
                note = "正在启动隧道…"
                phase = "startTunnel · \(providerID)"
                guard [.invalid, .disconnected].contains(session.status) else {
                    throw NearPhoneFailure("重读时隧道已在使用，请先断开。")
                }
                manager = profile
                NearLog.log("vpn", "[\(attempt)] startTunnel 请求 \(providerID) · direct=\(direct)")
                try await start(session, direct: direct, trace: trace)
                vpn()
                let tag = attempt
                readDiagnostic = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    guard !Task.isCancelled else { return }
                    let text = await NearTunnelTrace.diagnostic(tag)
                    guard let self, !Task.isCancelled, self.attempt == tag else { return }
                    self.diagnostic = [self.diagnostic, text].filter { !$0.isEmpty }.joined(separator: "\n")
                }
                phase = "本机 TCP 回环"
                let check = NearPhoneTimings.shared.start(phase)
                defer { check() }
                let ports: [UInt16] = candidate == 49152 ? [49152, 62078] : [candidate, 49152, 62078]
                var reached: UInt16?
                var results: [String] = []
                for port in ports {
                    try Task.checkCancellation()
                    guard session.status == .connected else { throw NearPhoneFailure("检查端口时 VPN 已断开。") }
                    note = "正在检查 10.7.0.1:\(port)…"
                    let ok = await Self.connect(port)
                    try Task.checkCancellation()
                    guard session.status == .connected else { throw NearPhoneFailure("检查端口时 VPN 已断开。") }
                    NearLog.log("vpn", "[\(attempt)] TCP \(port) · \(ok ? "已连接" : "未连接")")
                    results.append("\(port) \(ok ? "通" : "未通")")
                    if ok, reached == nil { reached = port }
                    if ok && direct { break }
                }
                check()
                try Task.checkCancellation()
                let tried = ports.map { String($0) }.joined(separator: " / ")
                guard let port = reached else {
                    throw NearPhoneFailure("10.7.0.1 的 \(tried) 均未接通。请检查 Wi-Fi、开发者模式和 VPN 配置。")
                }
                if !direct {
                    note = "10.7.0.1 · " + results.joined(separator: " / ")
                    note += port == 62078 ? "\n仅 lockdown 可达，未接通 RemotePairing。" : "\n回环已通，尚未验证配对身份。"
                    return
                }
                if port == 62078 {
                    throw NearPhoneFailure("回环已通（lockdown 62078），RemotePairing 端口未接通。请确认开发者模式和本地网络权限后重试。")
                }
                #if NEAR_DIRECT
                phase = "直连会话"
                try await runDirect(session, port: port, image: image, ready: elapsed)
                #else
                throw NearPhoneFailure("当前构建不支持本机直连。")
                #endif
            } catch is CancellationError {
                note = "已断开"
            } catch {
                #if NEAR_DIRECT
                if error is NearImageRequired, !Task.isCancelled { needsImage = true }
                #endif
                var reason = error is LocalizedError ? error.localizedDescription : Self.describe(error)
                if let connection = manager?.connection {
                    reason += " · VPN 状态 \(connection.status.rawValue)"
                    if [.invalid, .disconnected, .disconnecting].contains(connection.status) {
                        do { try await connection.fetchLastDisconnectError() }
                        catch {
                            reason += " · 最近断开原因 " + Self.describe(error)
                            let cause = error as NSError
                            if cause.domain == "NEVPNConnectionErrorDomain", cause.code == 12 {
                                reason += " · 查看同编号的 startTunnel entered 记录。若没有，请核对重签后主应用和扩展的 Packet Tunnel 权限。"
                            }
                        }
                    }
                }
                guard !Task.isCancelled else { note = "已断开"; return }
                NearLog.log("vpn", "[\(attempt)] \(phase) · \(reason)")
                note = "连接失败 · \(phase) · \(reason)"
            }
        }
    }

    private func start(_ session: NETunnelProviderSession, direct: Bool, trace: String) async throws {
        // 200 ms 轮询会漏掉快速连接再断开的过程。用通知记录中间状态，仍以当前状态判成功。
        let observation = NearTunnelStartup()
        let tag = attempt
        let observer = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange,
                                                              object: session, queue: .main) { _ in
            observation.record(session.status, tag: tag)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let mode = direct ? "nearDirect" : "nearProbe"
        try session.startTunnel(options: [mode: NSNumber(value: true), "nearAttempt": trace as NSString])
        let clock = ContinuousClock()
        let until = clock.now + .seconds(12)
        repeat {
            try Task.checkCancellation()
            let status = session.status
            observation.record(status, tag: tag)
            if status == .connected { return }
            if observation.started && (status == .invalid || status == .disconnected) {
                throw NearPhoneFailure("扩展在启动阶段断开")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        } while clock.now < until
        throw NearPhoneFailure(observation.started ? "隧道启动超过 12 秒" : "12 秒内未观察到扩展进入连接状态")
    }

    private static func describe(_ error: Error) -> String {
        let e = error as NSError
        var details = "\(e.domain) \(e.code) · \(e.localizedDescription)"
        var underlying = e.userInfo[NSUnderlyingErrorKey] as? NSError
        for _ in 0..<3 {
            guard let next = underlying else { break }
            details += " · \(next.domain) \(next.code) · \(next.localizedDescription)"
            underlying = next.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return details
    }

    // 与 Rust 的 RemotePairing 连接一样绑定虚拟接口，避免错误命中同地址的局域网设备。
    private static func connect(_ port: UInt16) async -> Bool {
        guard let endpoint = NWEndpoint.Port(rawValue: port) else { return false }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "10.7.0.2", port: .any)
        let socket = NWConnection(host: "10.7.0.1", port: endpoint, using: parameters)
        defer { socket.cancel() }
        socket.start(queue: .main)
        for _ in 0..<30 {
            if Task.isCancelled { return false }
            switch socket.state {
            case .ready: return true
            case .failed, .cancelled: return false
            default: try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        return false
    }
}

// 系统状态通知与轮询共用同一条去重后的时间线。
private final class NearTunnelStartup: @unchecked Sendable {
    private let lock = NSLock()
    private let start = ProcessInfo.processInfo.systemUptime
    private var previous: NEVPNStatus?
    private var seen = false
    var started: Bool {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }

    func record(_ status: NEVPNStatus, tag: String) {
        lock.lock()
        defer { lock.unlock() }
        guard previous != status else { return }
        previous = status
        if status == .connecting || status == .reasserting || status == .connected { seen = true }
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        NearLog.log("vpn", "[\(tag)] startTunnel +\(elapsed) ms · 状态 \(status.rawValue)")
    }
}
