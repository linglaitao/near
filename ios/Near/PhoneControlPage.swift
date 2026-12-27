import SwiftUI
import UIKit
import Combine

struct PhoneControlPage: View {
    let toast: (String) -> Void
    @ObservedObject private var timings = NearPhoneTimings.shared

    var body: some View {
        VStack(spacing: 16) {
            NearTunnelPanel()
            VStack(alignment: .leading, spacing: 10) {
                Label("本机耗时", systemImage: "stopwatch").font(.headline)
                if timings.rows.isEmpty {
                    Text("连接或操作后显示各环节实际用时。").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    ForEach(timings.rows) { row in
                        HStack {
                            Text(row.label)
                            Spacer()
                            Text(row.value).monospacedDigit()
                        }
                        .font(.subheadline)
                    }
                    Button("复制耗时报告") {
                        UIPasteboard.general.string = timings.report
                        toast("已复制本机耗时，不含输入内容和配对信息")
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentCard(radius: 16, material: .thinMaterial)
            .padding(.horizontal, 18)
        }
        .padding(.top, 8)
    }
}

// 旧配对诊断源码只供独立维护。所有 Near 工程均未启用它，也没有路由。
#if NEAR_LEGACY_PAIRING
@MainActor
final class NearICTRLPairing: ObservableObject {

    static let shared = NearICTRLPairing()

    enum Phase: Equatable {
        /// 服务连不上（`/whoami` 不通）
        case unreachable(String)
        /// 服务通着，但没配对
        case ready(device: String?, id: String?)
        /// 配对请求已发出，正等设备上点「允许」（可能卡 90 秒）
        case pairing
        /// 配好了
        case paired(device: String?, id: String?)
        /// 配对失败
        case failed(String)

        var isPaired: Bool {
            if case .paired = self { return true }
            return false
        }
    }

    @Published private(set) var phase: Phase = .unreachable("还没测")
    var canPair: Bool {
        switch phase {
        case .ready, .failed: return true
        default: return false
        }
    }
    @Published private(set) var host = ICTRLClient.selectedHost
    /// 配对过程中显示「已经等了几秒」—— 卡 90 秒不给反馈，人会以为死了
    @Published private(set) var waitedSeconds = 0

    private var probeID = UUID()
    private var ticking: Task<Void, Never>?
    private init() {}

    // MARK: 探活

    /// 探一次 `/whoami`。
    ///
    /// **配对状态和连通性是两件事**：服务通了但没钥匙 → `ready`；
    /// 服务都不通 → `unreachable`（这种情况下点「配对」也只会超时，
    /// 界面上该先把「去把服务开起来」说清）
    func probe() async {
        if case .pairing = phase { return }
        let token = UUID()
        probeID = token
        let address = host
        var identity: [String: Any]?
        var detail = ""
        for timeout in [2.0, 5.0] {
            guard !Task.isCancelled, probeID == token, host == address else { return }
            do {
                identity = try await ICTRLClient.serviceIdentity(address, timeout: timeout)
                break
            } catch let error as URLError {
                switch error.code {
                case .cannotConnectToHost: detail = "无法建立 TCP 连接，请检查 iCTRL 是否运行以及端口是否正确"
                case .timedOut: detail = "等待 /whoami 响应超时，请检查控制服务是否仍在运行"
                case .appTransportSecurityRequiresSecureConnection: detail = "系统阻止了该地址的 HTTP 请求"
                default: detail = error.localizedDescription
                }
                detail += "（\(error.code.rawValue)）"
                guard timeout == 2, [.timedOut, .cannotConnectToHost, .networkConnectionLost].contains(error.code) else { break }
                try? await Task.sleep(nanoseconds: 350_000_000)
            } catch {
                detail = error.localizedDescription
                break
            }
        }
        guard !Task.isCancelled, host == address, probeID == token else { return }
        if case .pairing = phase { return }
        guard let info = identity else {
            if ICTRLClient.hasKey(host) {
                phase = .unreachable("连不上 \(host)，配对记录已保留。\(detail)")
            } else if !detail.isEmpty {
                phase = .unreachable("\(host) · \(detail)")
            } else {
                phase = .unreachable("连不上 \(host) 的 /whoami")
            }
            return
        }
        let id = info["device_id"] as? String
        let name = info["name"] as? String
        guard let saved = ICTRLClient.load(host) else {
            phase = .ready(device: name, id: id)
            return
        }
        if let prior = saved.deviceId, prior != id {
            phase = .failed("设备身份已变化，请核对服务地址后重新配对")
            return
        }
        do {
            do {
                _ = try await ICTRLClient.call(address, method: "device_info", timeout: 5)
            } catch ICTRLClient.ICTRLError.serverUnreachable {
                // 冷启动时服务可能已能回答 whoami，但还没准备好处理 RPC。
                // 只重新验证同一台设备，不重发配对或任何操控动作。
                try await Task.sleep(nanoseconds: 500_000_000)
                guard host == address, probeID == token else { return }
                guard let next = await ICTRLClient.whoami(address, timeout: 3) else {
                    throw ICTRLClient.ICTRLError.serverUnreachable
                }
                guard host == address, probeID == token, !Task.isCancelled else { return }
                guard let id, !id.isEmpty, next["device_id"] as? String == id else {
                    phase = .failed("设备身份已变化，请核对服务地址后重新配对")
                    return
                }
                _ = try await ICTRLClient.call(address, method: "device_info", timeout: 8)
            }
            guard host == address, probeID == token, !Task.isCancelled else { return }
            phase = .paired(device: name ?? saved.deviceName, id: id)
        } catch ICTRLClient.ICTRLError.serverUnreachable {
            guard host == address, probeID == token, !Task.isCancelled else { return }
            phase = .unreachable("已读到设备信息，但 \(address) 在验证时未响应。已保留配对记录，请确认服务仍在运行后重新测试。")
        } catch {
            guard host == address, probeID == token, !Task.isCancelled else { return }
            phase = .failed("控制服务已响应，设备验证失败：" + Self.describe(error))
        }
    }

    func pair() async {
        guard canPair else { return }
        let token = UUID()
        probeID = token
        let address = host
        phase = .pairing
        waitedSeconds = 0
        // 秒表：纯粹为了让人知道「它还在等，不是死了」
        ticking?.cancel()
        ticking = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, case .pairing = self.phase else { return }
                self.waitedSeconds += 1
            }
        }
        defer {
            ticking?.cancel()
            ticking = nil
        }

        do {
            let creds = try await ICTRLClient.pair(
                host: address,
                clientName: "near",
                timeout: 90
            )
            guard probeID == token, address == host else { return }
            phase = .paired(device: creds.deviceName, id: creds.deviceId)
        } catch ICTRLClient.ICTRLError.serverUnreachable {
            guard probeID == token, address == host else { return }
            phase = .unreachable("配对请求未收到 \(host) 的响应，请先测试控制服务。")
        } catch {
            guard probeID == token, address == host else { return }
            phase = .failed(Self.describe(error))
        }
    }

    /// 忘掉这把钥匙（换设备 / 重配对时用）
    @MainActor
    func forget() -> Bool {
        probeID = UUID()
        guard ICTRLClient.forget(host) else { return false }
        phase = .ready(device: nil, id: nil)
        Task { @MainActor in await probe() }
        return true
    }

    /// 改地址（万一设备把服务开在别的端口）
    func setHost(_ v: String) {
        let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != host else { return }
        probeID = UUID()
        UserDefaults.standard.set(trimmed, forKey: "near.phone.host")
        host = trimmed
        phase = .unreachable("还没测")
    }

    private static func describe(_ error: Error) -> String {
        if let e = error as? ICTRLClient.ICTRLError {
            return e.errorDescription ?? "配对失败"
        }
        if let urlError = error as? URLError {
            if urlError.code == .timedOut {
                return "等太久了（设备上没点「允许」？）"
            }
            return "连不上：\(urlError.localizedDescription)"
        }
        return error.localizedDescription
    }
}

// MARK: - 页面

struct LegacyPairingPage: View {

    var toast: (String) -> Void

    @ObservedObject private var pairing = NearICTRLPairing.shared
    @State private var hostText: String = ICTRLClient.selectedHost
    @State private var busy = false

    var body: some View {
        VStack(spacing: 18) {
            Color.clear.frame(height: 8)

            statusCard
            hostCard
            whatItDoes

            Text("配对是单向换密钥：我们给公钥、设备回一段用共享密钥异或过的 token。"
                 + "整个过程没有明文 key 上过网络，钥匙存在钥匙串里。")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dimFaint)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.top, 2)
        }
    }

    private func run(_ body: @escaping () async -> Void) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        await body()
    }

    // MARK: 状态

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                NearPill(round: true)
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                Text(statusTitle)
                    .font(VisualTheme.isStudio ? .studio() : .system(.subheadline, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                Spacer(minLength: 0)
                if case .pairing = pairing.phase {
                    ProgressView().scaleEffect(0.5).frame(width: 14, height: 14)
                }
            }

            Text(statusDetail)
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .foregroundStyle(Palette.dim)
                .fixedSize(horizontal: false, vertical: true)

            // **配对要等设备上点「允许」。** 不给秒数就是干等 90 秒 ——
            // 那看着跟卡死一模一样
            if case .pairing = pairing.phase, pairing.waitedSeconds > 0 {
                Text("已经等了 \(pairing.waitedSeconds) 秒 · 去手机上点那个「允许」")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.warn)
            }

            HStack(spacing: 10) {
                Button {
                    Task { @MainActor in await run { await pairing.probe() } }
                } label: {
                    Text("测试控制服务")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                        .foregroundStyle(Palette.ink)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(NearPill().fill(Palette.cardSoft))
                        .overlay(NearPill().stroke(Palette.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(busy)

                if !pairing.phase.isPaired {
                    Button {
                        Task { @MainActor in await run { await pairing.pair() } }
                    } label: {
                        Text("配对")
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .semibold))
                            .foregroundStyle(Palette.card)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(NearPill().fill(Palette.ink))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy || !pairing.canPair)
                } else {
                    Button {
                        toast(pairing.forget() ? "钥匙删了，要用得重新配对" : "未删除。请检查操控状态和钥匙串。")
                    } label: {
                        Text("删除钥匙")
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                            .foregroundStyle(Palette.failDeep)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(NearPill().fill(Palette.cardSoft))
                            .overlay(NearPill().stroke(Palette.line, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 2)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentCard(radius: 20)
        .padding(.horizontal, 16)
    }

    private var dotColor: Color {
        switch pairing.phase {
        case .paired: return Palette.okText
        case .ready: return Palette.warn
        case .pairing: return Palette.warn
        case .unreachable, .failed: return Palette.failDeep
        }
    }

    private var statusTitle: String {
        switch pairing.phase {
        case .paired: return "已配对"
        case .ready: return "服务通着，还没配对"
        case .pairing: return "正在配对"
        case .unreachable: return "连不上控制服务"
        case .failed: return "设备验证失败"
        }
    }

    private var statusDetail: String {
        switch pairing.phase {
        case .paired(let device, let id):
            var s = "设备：" + (device ?? "（设备没报名字）")
            if let id, !id.isEmpty { s += "\nID：" + id }
            return s + "\n四个 phone_* 工具现在能用了"
        case .ready(let device, _):
            var s = "设备：" + (device ?? "（没报名字）")
            return s + "\n点下面的「配对」，手机那侧会弹一次「允许」，点了才通"
        case .pairing:
            return "请求已经发出去了，等设备那边确认。**这一步可能要等到 90 秒**"
        case .unreachable(let why):
            return why + "\n" + ICTRLClient.pairingHelp
        case .failed(let why):
            return why
        }
    }

    // MARK: 地址

    private var hostCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("服务地址")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .tracking(0.6)
                .foregroundStyle(Palette.dim)
                .padding(.horizontal, 6)

            HStack(spacing: 10) {
                TextField("host:port", text: $hostText)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(Palette.ink)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { applyHost() }

                Button {
                    applyHost()
                } label: {
                    Text("用这个")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                        .foregroundStyle(Palette.ink)
                }
                .buttonStyle(.plain)
            }
            .padding(14)
            .contentCard(radius: 18)

            Button("恢复本机默认地址") {
                hostText = ICTRLClient.defaultHost
                applyHost()
            }.disabled(busy)
            Text("127.0.0.1:8200 指向这台 iPhone。端口由独立安装的 iCTRL 运行器监听，Near 和 VPN 测试都不会启动它。改完点「用这个」重新测试。")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dimFaint)
                .padding(.horizontal, 6)
        }
        .padding(.horizontal, 16)
    }

    @MainActor
    private func applyHost() {
        guard !busy else {
            toast("请先完成当前操作或重新截图确认状态")
            return
        }
        let address = hostText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: "http://" + address),
              parts.host?.isEmpty == false, let port = parts.port, (1...65535).contains(port),
              parts.user == nil, parts.password == nil, parts.path.isEmpty,
              parts.query == nil, parts.fragment == nil else {
            toast("请填写有效的主机和端口，例如 127.0.0.1:8200")
            return
        }
        pairing.setHost(address)
        Task { @MainActor in await run { await pairing.probe() } }
    }

    // MARK: 说明

    private var whatItDoes: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "hand.tap")
                    .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                    .foregroundStyle(Palette.inkSoft)
                Text("配对之后她能做到")
                    .font(VisualTheme.isStudio ? .studio() : .system(.subheadline, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                Spacer(minLength: 0)
            }
            bullet("phone_info", "读机身信息（型号、系统版本、电量）")
            bullet("phone_tap", "在屏幕某个坐标点一下")
            bullet("phone_launch", "按 bundle id 启动一个 App")
            bullet("phone_screenshot", "截当前屏幕，存成文件给她自己看")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentCard(radius: 20)
        .padding(.horizontal, 16)
    }

    private func bullet(_ name: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(name)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(Palette.dimSoft)
                .frame(width: 118, alignment: .leading)
            Text(text)
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dim)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

#endif
