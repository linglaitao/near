import SwiftUI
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
                Text("已配对，连接时无需再输码。仅用 5G / 4G 时，VPN 可能显示已连接，但本机端口仍不通。建议先接入 Wi-Fi 或另一台手机的热点。若系统询问是否添加 VPN 配置，确认由 Near 发起后再允许。启动时可能断开其他 VPN。")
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
                    }.disabled(tunnel.testing || tunnel.readingTrace)
                }
                Text("端口测试不会发起配对。测试结束或连接失败时，Near 会请求关闭自己启动的 VPN。仅蜂窝网络可能无法回环，可接入 Wi-Fi 后对比。")
                    .font(.caption).foregroundStyle(.secondary)
                Text("49152 是 RemotePairing 的默认端口，实际端口可能变动。62078 只测试 lockdown。端口接通后，正式连接才会验签并检查 RSD 和开发者服务。")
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
    @Published private var appDiagnostic = ""
    @Published private var extensionDiagnostic: String? = ""
    var readingTrace: Bool { extensionDiagnostic == nil }
    var diagnostic: String {
        [appDiagnostic, extensionDiagnostic ?? "正在核对 VPN 状态和本次扩展日志…"]
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }
    @Published private(set) var paired = false
    // 包内声明在本次安装期间固定。实际共享权限仍由容器和钥匙串的读写结果判断。
    let bundleSummary: String = {
        func description(_ name: String, _ bundle: Bundle?) -> String {
            guard let bundle else { return "\(name) · 未找到" }
            let group = bundle.infoDictionary?["NearTunnelGroup"] as? String
            return "\(name) · \(bundle.bundleIdentifier ?? "无 ID") · \(group ?? "未声明组")"
        }
        let build = Bundle.main.object(forInfoDictionaryKey: "NearBuildCommit") as? String ?? "未知"
        var lines = ["构建 \(build) · 安装包声明（Bundle ID / App Group）", description("Near", Bundle.main)]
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
    private var vpnMonitor: NearTunnelMonitor?

    private func resetDiagnostic() {
        readDiagnostic?.cancel()
        #if NEAR_DIRECT
        showNetworkSettings = false
        #endif
        attempt = ""
        appDiagnostic = ""
        extensionDiagnostic = ""
    }

    private func detail(_ line: String) {
        appDiagnostic += (appDiagnostic.isEmpty ? "" : "\n") + line
        NearLog.log("vpn", "[\(attempt)] \(line)")
    }

    // 等待扩展合并最后一批计数，绝不让日志可用性决定连接结果。
    @MainActor
    private func refreshTrace(afterStop monitor: NearTunnelMonitor? = nil) {
        readDiagnostic?.cancel()
        let tag = attempt
        let began = (monitor ?? vpnMonitor)?.began
        extensionDiagnostic = nil
        readDiagnostic = Task { [weak self] in
            if let monitor {
                let result = await monitor.disconnectReport()
                guard !Task.isCancelled, self?.attempt == tag else { return }
                self?.detail(result)
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            let text = await NearTunnelTrace.diagnostic(tag, since: began, ended: monitor != nil,
                                                        requestedStop: monitor?.requestedStop)
            guard let self, !Task.isCancelled, self.attempt == tag else { return }
            self.extensionDiagnostic = text
        }
    }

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
            resetDiagnostic()
            refreshPairing()
            note = "已删除 Near 的本机配对记录，系统侧授权未更改。"
        } catch { note = error.localizedDescription }
    }

    func pair() {
        guard !testing else { return }
        guard UIApplication.shared.isProtectedDataAvailable else { note = "请先解锁设备。"; return }
        resetDiagnostic()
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
        detail("RemotePairing \(port) · 验签通过，已协商动态隧道端口")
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
        detail("RSD 握手完成 · 已确认屏幕服务")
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
        if active != nil || installing { cancel(reason: "Near 离开前台") }
        #endif
    }

    private func finish(reason: String = "配对结束") {
        connected = false
        #if NEAR_DIRECT
        installing = false
        active?.stop()
        active = nil
        link?.stop()
        link = nil
        showNetworkSettings = (showNetworkSettings || discovery?.policyDenied == true) && work?.isCancelled == false
        discovery?.stop()
        discovery = nil
        pin = nil
        if pairStarted != nil {
            pairActivityStatus = paired ? nil : NearPairActivity.availabilityIssue
        }
        pairStarted = nil
        #endif
        if let monitor = vpnMonitor {
            monitor.stop(reason: reason, report: detail)
            vpnMonitor = nil
            refreshTrace(afterStop: monitor)
        }
        testing = false
        work = nil
    }

    func cancel(reason: String = "用户取消或断开") {
        guard testing else { return }
        connected = false
        work?.cancel()
        #if NEAR_DIRECT
        active?.stop()
        link?.stop()
        discovery?.stop()
        pin = nil
        #endif
        vpnMonitor?.stop(reason: reason, report: detail)
    }

    @MainActor
    func toggle(direct: Bool = false, install: Bool = false) {
        if testing {
            cancel()
            return
        }
        testing = true
        resetDiagnostic()
        work = Task {
            var endReason = direct ? "屏幕会话达到 15 分钟" : "端口测试完成"
            defer { finish(reason: endReason) }
            var phase = "准备 VPN"
            let trace = UUID().uuidString
            attempt = String(trace.prefix(8))
            do {
                try Task.checkCancellation()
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
                    if let port = try await service.localPort() {
                        candidate = port
                        detail("Bonjour · 本机 RemotePairing 公告 \(port)")
                    } else {
                        detail("Bonjour · 未发现本机公告，尝试默认端口 49152")
                    }
                } catch {
                    try Task.checkCancellation()
                    detail("Bonjour · \(error.localizedDescription)")
                    if direct { throw error }
                    detail("仅诊断默认端口")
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
                detail(NearPairStore.storageStatus)
                #endif
                note = "正在启动隧道…"
                phase = "startTunnel · \(providerID)"
                guard [.invalid, .disconnected].contains(session.status) else {
                    throw NearPhoneFailure("重读时隧道已在使用，请先断开。")
                }
                let monitor = NearTunnelMonitor(profile: profile, session: session, tag: attempt)
                vpnMonitor = monitor
                detail("VPN 配置已核对 · v2 · \(providerID) · 非全局 · 按需连接关闭")
                let port: UInt16
                do {
                    let probe = NearTunnelProbe()
                    defer { probe.stop() }
                    NearLog.log("vpn", "[\(attempt)] startTunnel 请求 \(providerID) · direct=\(direct)")
                    try await monitor.start(direct: direct, trace: trace)
                    try Task.checkCancellation()
                    vpn()
                    phase = "本机 TCP 回环"
                    let check = NearPhoneTimings.shared.start(phase)
                    defer { check() }
                    port = try await checkPorts(session, probe: probe, candidate: candidate, direct: direct)
                }
                try Task.checkCancellation()
                guard direct else { return }
                #if NEAR_DIRECT
                phase = "直连会话"
                refreshTrace()
                try await runDirect(session, port: port, image: image, ready: elapsed)
                #else
                throw NearPhoneFailure("当前构建不支持本机直连。")
                #endif
            } catch is CancellationError {
                endReason = "连接任务取消"
                note = "已断开"
            } catch {
                endReason = "\(phase)失败"
                #if NEAR_DIRECT
                if error is NearImageRequired, !Task.isCancelled { needsImage = true }
                #endif
                var reason = error is LocalizedError ? error.localizedDescription : Self.describe(error)
                if let monitor = vpnMonitor {
                    let status = monitor.session.status
                    if status == .connected {
                        reason = "当时 VPN 已连接（状态 \(status.rawValue)）。" + reason
                    } else {
                        reason += " · VPN \(status == .disconnecting ? "正在断开" : "未连接")（状态 \(status.rawValue)）"
                    }
                }
                guard !Task.isCancelled else { note = "已断开"; return }
                detail("\(phase) · \(reason)")
                note = "连接失败 · \(phase) · \(reason)"
            }
        }
    }

    @MainActor
    private func checkPorts(_ session: NETunnelProviderSession, probe: NearTunnelProbe,
                            candidate: UInt16, direct: Bool) async throws -> UInt16 {
        guard session.status == .connected else { throw NearPhoneFailure("开始检查端口前 VPN 已断开。") }
        detail("探测前 VPN 已连接（状态 \(session.status.rawValue)）· \(probe.network)")
        detail("TCP 绑定 10.7.0.2 → 10.7.0.1")
        let ports: [UInt16] = candidate == 49152 ? [49152, 62078] : [candidate, 49152, 62078]
        var reachable = Set<UInt16>()
        var candidateTimedOut = false
        // VPN 状态 3 和路由可用可能有时间差。只在首选端口超时且未接通任何配对端口时补测一次。
        for (index, port) in (ports + [candidate]).enumerated() {
            try Task.checkCancellation()
            guard session.status == .connected else { throw NearPhoneFailure("检查端口时 VPN 已断开。") }
            let retry = index == ports.count
            if retry {
                guard candidateTimedOut, !probe.localNetworkDenied, reachable.isSubset(of: [62078]) else { break }
                detail("RemotePairing \(port) 首次超时，保持同一 VPN 补测一次")
            }
            note = "正在\(retry ? "复查" : "检查") 10.7.0.1:\(port)…"
            let result = try await probe.connect(port, limitMS: retry ? 3000 : 1500)
            try Task.checkCancellation()
            detail(result.detail)
            guard session.status == .connected else { throw NearPhoneFailure("检查端口时 VPN 已断开。") }
            if index == 0 { candidateTimedOut = result.timedOut }
            if result.connected {
                reachable.insert(port)
                if direct && port != 62078 { break }
            }
        }
        detail("探测结束 · \(probe.network)")
        guard let port = ports.first(where: { reachable.contains($0) }) else {
            #if NEAR_DIRECT
            showNetworkSettings = probe.localNetworkDenied
            #endif
            let tried = ports.map { String($0) }.joined(separator: " / ")
            detail("尚未接通本机端口，未进行配对验证、RSD 握手或镜像挂载。")
            throw NearPhoneFailure("10.7.0.1 的 \(tried) 均未接通。\(probe.hint)")
        }
        if !direct {
            let results = ports.map { "\($0) \(reachable.contains($0) ? "通" : "未通")" }
            note = "10.7.0.1 · " + results.joined(separator: " / ")
            note += port == 62078 ? "\n仅 lockdown 可达，未接通 RemotePairing。" : "\n回环已通，尚未验证配对身份。"
        } else if port == 62078 {
            throw NearPhoneFailure("回环已通（lockdown 62078），RemotePairing 未接通。请检查开发者模式后重试。")
        }
        return port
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
}
