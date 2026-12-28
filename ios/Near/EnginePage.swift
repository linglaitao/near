import SwiftUI
import UIKit

/// 本机引擎那一页：现在到底跑到哪一步、起没起来、为什么起不来。
/// 以前这些全都埋在后台上，用户点进来只看到一行写死的「● 运行中」。
struct EnginePage: View {

    @ObservedObject private var engine = NearEngine.shared
    /// 链路自述那几个计数不是 `@Published`（写它们的是读循环，跨线程），
    /// 所以这里靠 `connection` 这个已发布的字段带着重绘 ——
    /// 再挂一个 1 秒的本地节拍，保证页面开着的时候数字会自己刷新
    @ObservedObject private var chat = EngineChatService.shared
    @State private var tick = 0
    @ObservedObject var store: AppStore
    var push: (String) -> Void
    var toast: (String) -> Void

    @State private var busy = false
    @State private var showEngineUI = false
    /// 导出诊断包时交给系统分享的那个文件（`sheet(item:)` 用）
    @State private var shareFile: ShareFile?
    /// 「重置运行环境」是否已经点亮（两次点击制的第一步）
    @State private var armedReset = false

    var body: some View {
        VStack(spacing: 18) {
            statusCard
            if engine.phase == .installing {
                progressCard
            }
            actionCard
            if let err = engine.lastError, !err.isEmpty {
                errorCard(err)
            }
            detailCard
            connectionCard
            linkCard
            chunkCountCard
            selfCheckCard
            unknownEventCard
            dangerCard
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .fullScreenCover(isPresented: $showEngineUI) {
            EngineWebPage(engine: engine, close: { showEngineUI = false })
        }
        // 链路计数不是 @Published，靠这个一秒的节拍带着刷新。
        // 页面开着才跑，离开就停（`.task` 自己会随视图消失取消）
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                tick &+= 1
            }
        }
    }

    // MARK: 状态

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    NearPill(round: true)
                        .fill(tint.opacity(0.14))
                        .frame(width: 46, height: 46)
                    NearPill(round: true)
                        .fill(tint)
                        .frame(width: 10, height: 10)
                        .shadow(color: tint.opacity(0.7), radius: 6)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(engine.phase.label)
                        .font(VisualTheme.isStudio ? .studio() : .system(.body, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                    Text(subtitle)
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                        .foregroundStyle(Palette.dim)
                        .lineLimit(2)
                }
                Spacer()
            }

            if engine.phase == .running, let u = engine.baseUrl {
                Divider().overlay(Palette.hairline.opacity(0.14))
                HStack {
                    Text("接口")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                        .foregroundStyle(Palette.dim)
                    Spacer()
                    Text(u)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(Palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                .fill(Color.white)
                .shadow(color: Palette.shadow.opacity(0.07), radius: 12, x: 0, y: 4)
        )
    }

    private var subtitle: String {
        switch engine.phase {
        case .running:
            return "已在本机跑起来了，对话和工具都走它"
        case .starting:
            return "Node 正在加载，等它报 running"
        case .installing:
            return engine.installNote.isEmpty ? "正在解开运行时" : engine.installNote
        case .installed:
            return "运行时已解好，随时可以启动"
        case .notInstalled:
            return "App 里那份 runtime.zip 还没解出来"
        case .error:
            return engine.lastError ?? "起不来了，下面有原因"
        case .stopping:
            return "正在收尾"
        case .idle:
            return "还没动过"
        }
    }

    private var tint: Color {
        switch engine.phase {
        case .running: return Palette.green
        case .error: return Palette.fail
        case .installing, .starting, .stopping: return Palette.warn
        default: return Palette.dotGray
        }
    }

    // MARK: 进度

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("解压运行时")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                    .foregroundStyle(Palette.dim)
                Spacer()
                Text("\(Int(engine.installProgress * 100))%")
                    .font(.system(.footnote, design: .monospaced, weight: .medium))
                    .foregroundStyle(Palette.ink)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    NearPill().fill(Palette.borderSoft)
                    NearPill()
                        .fill(Palette.blue)
                        .frame(width: max(6, g.size.width * engine.installProgress))
                }
            }
            .frame(height: 6)

            Text("上万个小文件，每个都要算一遍 sha256，慢是正常的")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.hintGray)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                .fill(Color.white)
                .shadow(color: Palette.shadow.opacity(0.07), radius: 12, x: 0, y: 4)
        )
    }

    // MARK: 按钮

    private var actionCard: some View {
        VStack(spacing: 0) {
            row("启动引擎", cta: "启动", enabled: !busy && engine.phase != .running && engine.phase != .starting) {
                busy = true
                engine.start { r in
                    busy = false
                    switch r {
                    case .success: toast("开始启了")
                    case .failure(let e): toast((e as? EngineFailure)?.message ?? e.localizedDescription)
                    }
                }
            }
            Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
            row("停止引擎", cta: "停止", enabled: !busy && engine.phase == .running) {
                engine.stop()
                toast("停了")
            }
            Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
            row("重装运行时", cta: "重装", enabled: !busy) {
                busy = true
                engine.install { r in
                    busy = false
                    switch r {
                    case .success: toast("装好了")
                    case .failure(let e): toast((e as? EngineFailure)?.message ?? e.localizedDescription)
                    }
                }
            }
            Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
            // **诊断包是这次补的。** 以前设置首页那张表里有一行「诊断包 · 导出」，
            // 但那行在 `SettingsData.enginePage` 里 —— 这一页根本不读那个常量，
            // 所以那行从来没被渲染过，是个死条目。
            //
            // 现在真做：把当前状态 + 链路计数 + 未识别事件 + 自检结果写成
            // 一个文本文件，交给系统分享面板（AirDrop / 存文件 / 发给自己）
            row("诊断包", cta: "导出", enabled: true) {
                exportDiagnostics()
            }
            Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
            // **落盘日志导出**（2026-12-19 补）。主人报「切后台再回来卡死」，
            // 而 iOS 的系统日志这边拿不到 —— 所以 App 自己记一份可导出的
            // 状态变化日志（前后台 / 连接 / HTTP / 引擎阶段，不记正文和 key）。
            // 点这一行 → 写一份带环境头的 txt → 系统分享面板
            row("运行日志", cta: "导出", enabled: true) {
                exportRunLog()
            }
            Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
            // 引擎一起来就有自己的界面了 —— 这个按钮是当下唯一能真的用上它的入口
            row("打开引擎界面", cta: "打开",
                enabled: engine.phase == .running && engine.baseUrl != nil) {
                showEngineUI = true
            }
        }
        .background(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                .fill(Color.white)
                .shadow(color: Palette.shadow.opacity(0.07), radius: 12, x: 0, y: 4)
        )
        .sheet(item: $shareFile) { f in
            ActivityView(items: [f.url])
        }
    }

    /// 拼一份诊断文本，落盘，交给系统分享。
    ///
    /// **只放诊断用的东西**：版本、阶段、链路计数、未识别事件类型、
    /// 自检结果。**不倒聊天内容、不倒 API key** —— 主人把这份文件发出去时
    /// 不该顺带把自己的对话和密钥一起发出去
    private func exportDiagnostics() {
        var lines: [String] = []
        func kv(_ k: String, _ v: String) { lines.append(k + ": " + v) }
        func head(_ t: String) {
            lines.append("")
            lines.append("===== " + t + " =====")
        }

        head("环境")
        let info = Bundle.main.infoDictionary ?? [:]
        kv("应用版本", info["CFBundleShortVersionString"] as? String ?? "?")
        kv("构建号", info["CFBundleVersion"] as? String ?? "?")
        kv("构建 commit", info["NearBuildCommit"] as? String ?? "?")
        let v = ProcessInfo.processInfo.operatingSystemVersion
        kv("iOS", "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)")
        kv("机型", Self.deviceModel())
        kv("时间", ISO8601DateFormatter().string(from: Date()))

        head("引擎")
        kv("阶段", engine.phase.label)
        kv("已装版本", engine.installedVersion ?? "—")
        kv("Node", engine.nodeVersion ?? "—")
        kv("接口", engine.baseUrl ?? "—")
        kv("最后错误", engine.lastError ?? "无")
        kv("安装进度", String(format: "%.0f%%", engine.installProgress * 100))
        kv("安装步骤", engine.installNote.isEmpty ? "—" : engine.installNote)

        head("链路")
        kv("连接", store.engineConnection.label)
        kv("收到帧", "\(chat.framesRead)")
        kv("送到界面", "\(chat.eventsDelivered)")
        kv("没人接（丢了）", "\(chat.droppedNoSink)")
        kv("缺口补过", "\(chat.gapRepairedCount)")
        kv("最近缺口下界", chat.lastGapFrom.map { String($0) } ?? "无")
        kv("这一轮状态", store.stateKey)
        kv("在跑", store.busy ? "是" : "否")

        head("未识别事件（\(store.unknownEvents.count) 种）")
        if store.unknownEvents.isEmpty {
            lines.append("没有。引擎发过来的帧都认出来了")
        } else {
            // **`unknownEvents` 里是结构体，不是字符串**（`UnknownEvent`：
            // `at` / `type` / `summary`）。直接 `"· " + e` 编不过：
            // binary operator '+' cannot be applied to 'String' 和 'UnknownEvent'
            //
            // 诊断包里要的是「哪个类型、出现几次」—— 逐个列 `summary` 会把
            // 300 字符的原始 JSON 灌进文件，几十条就是几十 KB 噪声
            for e in store.unknownEvents {
                let t = e.type.isEmpty ? "（没给类型）" : e.type
                lines.append("· \(t)  @ \(Self.shortTime(e.at))")
            }
        }

        head("分片类型")
        if store.chunkCounts.isEmpty {
            lines.append("这一轮还没收到分片")
        } else {
            for (k, n) in store.chunkCounts.sorted(by: { $0.key < $1.key }) {
                lines.append("· \(k): \(n)")
            }
        }

        head("自检")
        if store.selfCheckFailures.isEmpty {
            lines.append("七组断言全过")
        } else {
            for f in store.selfCheckFailures { lines.append("· " + f) }
        }

        let text = lines.joined(separator: "\n")
        let stamp = Int(Date().timeIntervalSince1970)
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        let url = dir.appendingPathComponent("near-diagnostics-\(stamp).txt")
        // **写盘丢后台**：这份东西几十 KB，主线程写也就一两毫秒，
        // 但它在点按钮那一下，别跟按压动画抢帧
        let target = url
        Task.detached(priority: .utility) {
            let ok = (try? text.write(to: target, atomically: true, encoding: .utf8)) != nil
            await MainActor.run {
                if ok {
                    shareFile = ShareFile(url: target)
                } else {
                    toast("写诊断文件失败（临时目录不可写？）")
                }
            }
        }
    }

    /// 导出落盘日志：环境头 + `NearLog` 最近 800 行。
    ///
    /// 环境头必须有 —— 主人报 bug 时先看构建 commit / iOS 版本 / 机型；
    /// 日志本体只记状态和失败，没有聊天正文和密钥
    private func exportRunLog() {
        let info = Bundle.main.infoDictionary ?? [:]
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let header = [
            "Near 运行日志",
            "构建 commit: " + ((info["NearBuildCommit"] as? String) ?? "?"),
            "版本: " + ((info["CFBundleShortVersionString"] as? String) ?? "?")
                + " (" + ((info["CFBundleVersion"] as? String) ?? "?") + ")",
            "iOS: \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            "机型: " + Self.deviceModel(),
            "导出时间: " + ISO8601DateFormatter().string(from: Date())
        ].joined(separator: "\n")
        guard let url = NearLog.exportSnapshot(header: header) else {
            toast("写日志文件失败")
            return
        }
        shareFile = ShareFile(url: url)
    }

    /// 诊断包里用的短时间（`06:44:12`）。
    ///
    /// **不用 `ISO8601DateFormatter` 造静态实例**：那样每个文件一份 formatter，
    /// 而且 `DateFormatter` 不是线程安全的。诊断包只在主线程拼一次，
    /// 就地造一个、用完丢掉最省事
    private static func shortTime(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: d)
    }

    /// 机型标识。`uname` 的 `machine` 比 `UIDevice.model` 细（后者全是 "iPhone"）
    private static func deviceModel() -> String {
        var sys = utsname()
        guard uname(&sys) == 0 else { return "?" }
        let mirror = Mirror(reflecting: sys.machine)
        var out = ""
        for child in mirror.children {
            guard let v = child.value as? Int8, v != 0 else { break }
            out.append(Character(UnicodeScalar(UInt8(bitPattern: v))))
        }
        return out.isEmpty ? "?" : out
    }

    // MARK: 危险操作

    /// **重置运行环境。**
    ///
    /// 这条原来躺在 `SettingsData.enginePage` 里 —— 而那一页根本不会被渲染
    /// （`EnginePage` 不读那个常量），所以**重置入口一直是不可达的**。
    /// 而它是运行环境坏掉时唯一的补救手段：runtime 解包不完整、
    /// node_modules 被写坏、cordis.patch 撞了 revision —— 都只能靠它。
    ///
    /// 两次点击制（照 `SettingsView.performDanger` 的规矩）：
    /// 第一次点亮，三秒内再点才真执行。不用 alert 是因为同一视图链上
    /// 挂两个 alert，iOS 16 只让最后一个生效
    private var dangerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                if armedReset {
                    armedReset = false
                    Haptics.warn()
                    engine.resetRuntime()
                    toast("运行时重置了，看上面进度")
                } else {
                    Haptics.select()
                    armedReset = true
                    toast("再点一次才真重置")
                    // 三秒没再点就自己收回去
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        armedReset = false
                    }
                }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("重置运行环境")
                            .font(VisualTheme.isStudio ? .studio() : .system(.subheadline, weight: .medium))
                            .foregroundStyle(armedReset ? Palette.failDeep : Palette.fail)
                        Text("删掉 runtime 目录重新解包。引擎设置和目标文件不受影响")
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                            .foregroundStyle(Palette.dimFaint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Text(armedReset ? "再点一次" : "重置")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .semibold))
                        .foregroundStyle(armedReset ? Palette.failDeep : Palette.fail)
                }
                .padding(14)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                .fill(Palette.fail.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                .strokeBorder(Palette.fail.opacity(0.16), lineWidth: 1)
        )
    }

    private func row(_ label: String, cta: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Text(label)
                .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                .foregroundStyle(enabled ? Palette.ink : Palette.ink.opacity(0.35))
            Spacer()
            Button(action: action) {
                Text(cta)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                    .foregroundStyle(enabled ? Palette.blue : Palette.dim.opacity(0.4))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        NearPill().fill(enabled ? Palette.blue.opacity(0.1) : Color.clear)
                    )
            }
            .disabled(!enabled)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    // MARK: 错误

    private func errorCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.fail)
                Text("起不来的原因")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                    .foregroundStyle(Palette.failDeep)
            }
            Text(text)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(Palette.failMuted)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                .fill(Palette.failWash)
                .shadow(color: Palette.shadow.opacity(0.05), radius: 10, x: 0, y: 3)
        )
    }

    // MARK: 详情

    private var detailCard: some View {
        VStack(spacing: 0) {
            detail("运行时版本", engine.installedVersion ?? "—")
            Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
            detail("Node 版本", engine.nodeVersion ?? "—")
            Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
            // 装的到底是哪一版。以前只能靠「界面长什么样」猜，
            // 改完编完装了上一版白折腾好几轮
            detail("构建", Bundle.main.object(forInfoDictionaryKey: "NearBuildCommit") as? String ?? "本地")
            Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
            detail("对话走", store.useLocalEngine && engine.phase == .running ? "本机引擎" : "云端 API")
            Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
            // 真开关，不是摆设。打开之后聊天那条流改由 EngineChatService 走
            // POST /api/session/prompt + WebSocket /api/remote.mux
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("对话交给本机引擎")
                        .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                        .foregroundStyle(Palette.ink)
                    Text(engine.phase == .running
                         ? "引擎跑着，聊天直接走它，不再出网"
                         : "引擎还没起来，先点上面的「启动」")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                        .foregroundStyle(Palette.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                NearSwitch(on: $store.useLocalEngine)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
        }
        .background(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                .fill(Color.white)
                .shadow(color: Palette.shadow.opacity(0.07), radius: 12, x: 0, y: 4)
        )
    }

    private func detail(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
                .foregroundStyle(Palette.dim)
            Spacer()
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(Palette.ink)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: 通道 / 调试

    /// 跟引擎的通道：WebSocket + `$events` 流。断着的时候这儿能看见，也能再试一次
    private var connectionCard: some View {
        HStack(spacing: 10) {
            NearPill(round: true)
                .fill(linkTint)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 3) {
                Text("通道 · " + store.engineConnection.label)
                    .font(VisualTheme.isStudio ? .studio() : .system(.subheadline, weight: .medium))
                    .foregroundStyle(Palette.ink)
                Text(engine.lastError ?? store.engineConnectionIssue ?? store.engineConnection.detail)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("重连") {
                EngineChatService.shared.retryConnect()
                toast("在重连了")
            }
            .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
            .foregroundStyle(engine.phase == .running ? Palette.blue : Palette.dim.opacity(0.4))
            .disabled(engine.phase != .running)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                .fill(Color.white)
                .shadow(color: Palette.shadow.opacity(0.07), radius: 12, x: 0, y: 4)
        )
    }

    private var linkTint: Color {
        switch store.engineConnection {
        case .connected: return Palette.green
        case .connecting, .reconnecting: return Palette.warn
        case .offline: return Palette.dotGray
        }
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// 没认出来的事件。以前 `EngineChatService` 里一句 `default: continue`
    /// 就扔了，调试时完全看不到缺口；现在留最近 100 条在这儿
    private var unknownEventCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("没认出来的事件")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                    .foregroundStyle(Palette.dim)
                Spacer()
                Text("\(store.unknownEvents.count) / \(EngineChatService.unknownEventLimit)")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(Palette.hintGray)
                if !store.unknownEvents.isEmpty {
                    Button("清空") {
                        EngineChatService.shared.clearUnknownEvents()
                        toast("清了")
                    }
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .medium))
                    .foregroundStyle(Palette.blue)
                }
            }

            if store.unknownEvents.isEmpty {
                Text("没有。引擎发过来的帧都认出来了")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.hintGray)
            } else {
                // 最新的在最上面，只摆 20 条 —— 全摆出来会把这页撑成一堵墙
                ForEach(Array(store.unknownEvents.prefix(20))) { e in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(e.type)
                                .font(.system(.caption2, design: .monospaced, weight: .medium))
                                .foregroundStyle(Palette.ink)
                            Spacer()
                            Text(Self.clock.string(from: e.at))
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(Palette.hintGray)
                        }
                        Text(e.summary)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(Palette.dim)
                            .lineLimit(3)
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                .fill(Color.white)
                .shadow(color: Palette.shadow.opacity(0.07), radius: 12, x: 0, y: 4)
        )
    }

    /// 分片类型计数。
    ///
    /// 存在的理由只有一个：「设了高思考深度还是没有 reasoning」到底卡在哪一侧。
    /// 这里把引擎实际发过来的分片按类型数出来 —— 正文几千片、思考 0 片，
    /// 那就是引擎没吐，跟前端没关系；有数却没显示，才轮到查 reducer。
    private var chunkCountCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("分片类型")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                    .foregroundStyle(Palette.dim)
                Spacer()
                if !store.chunkCounts.isEmpty {
                    Button("清空") {
                        EngineChatService.shared.clearChunkCounts()
                        toast("清了")
                    }
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .medium))
                    .foregroundStyle(Palette.blue)
                }
            }

            if store.chunkCounts.isEmpty {
                Text("这一轮还没收到分片")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.hintGray)
            } else {
                ForEach(store.chunkCounts.sorted { $0.value > $1.value }, id: \.key) { kv in
                    HStack(spacing: 6) {
                        Text(kv.key)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(kv.key.hasPrefix("reasoning")
                                             ? Palette.ink : Palette.dim)
                        Spacer(minLength: 8)
                        Text("\(kv.value)")
                            .font(.system(.caption2, design: .monospaced, weight: .medium))
                            .foregroundStyle(Palette.ink)
                    }
                }
                Text(chunkVerdict)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.hintGray)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                .fill(Color.white)
                .shadow(color: Palette.shadow.opacity(0.07), radius: 12, x: 0, y: 4)
        )
    }

    /// 直接给一句人话结论，省得人对着一堆数字猜
    private var chunkVerdict: String {
        let r = store.chunkCounts["reasoning-delta"] ?? 0
        let t = store.chunkCounts["text-delta"] ?? 0
        if t == 0 && r == 0 { return "还没开始这一轮。" }
        if r == 0 {
            return "引擎一个 reasoning-delta 都没发（正文 \(t) 片）。思考不显示是引擎侧的事，不是前端把它丢了。"
        }
        return "引擎发了 \(r) 片 reasoning-delta。要是界面上还是看不到，那就是 reducer 那边没接住。"
    }

    /// **实时链路自述。**
    ///
    /// 主人连着三次报「后端跑着、前端什么都没有，退出会话刷新才有」。
    /// 前两轮我都在猜（握手、回调），改完没变化。这张卡把数据流
    /// 每一步都摆出来，让问题自己露头：
    ///
    ///   socket 有/没有 → 两条订阅在不在 → 收了多少帧 → 递给界面多少条 → 丢了多少
    ///
    /// 判读很直接：
    ///   · `收 0 帧` → 帧根本没到 App，问题在 socket 那层
    ///   · `收 N 帧` 但 `事件 0 条` → 帧到了但没被认成会话事件（格式对不上）
    ///   · `丢 N 条` → 到了、但没人接（`onEngineEvent` 是 nil）
    private var linkCard: some View {
        let svc = EngineChatService.shared
        // 读一下 tick，让这个卡片跟着每秒的节拍重算（SwiftUI 只看被读过的东西）
        _ = tick
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("实时链路")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                    .foregroundStyle(Palette.dim)
                Spacer()
                Text(svc.linkReport)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(Palette.ink)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                .fill(Color.white)
                .shadow(color: Palette.shadow.opacity(0.07), radius: 12, x: 0, y: 4)
        )
    }

    /// 启动自检的结果。
    ///
    /// 为什么要在 Release 里也摆出来：改 reducer 的人（我）手里没有编译器，
    /// 一轮云端构建四十几分钟。以前改完只能靠猜，错了就是主人装上、试、
    /// 截图、回来骂一轮。现在装上第一条消息都不用发，看这张卡就知道
    /// 气泡剥离 / 幂等 / 工具链路 / 半行缓冲 / **reasoning part** 这几条断言过不过。
    private var selfCheckCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("启动自检")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                    .foregroundStyle(Palette.dim)
                Spacer()
                if store.selfCheckFailures.isEmpty {
                    Label("全过", systemImage: "checkmark.circle.fill")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .medium))
                        .foregroundStyle(Palette.green)
                } else {
                    Label("\(store.selfCheckFailures.count) 项红",
                          systemImage: "exclamationmark.circle.fill")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .medium))
                        .foregroundStyle(Palette.warn)
                }
            }

            if store.selfCheckFailures.isEmpty {
                Text("气泡剥离 / 幂等 / 工具链路 / 未知事件 / 半行缓冲 / 重发去重 / reasoning part —— 七组断言全过")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.hintGray)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(Array(store.selfCheckFailures.enumerated()), id: \.offset) { _, item in
                    Text("· " + item)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(Palette.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                .fill(Color.white)
                .shadow(color: Palette.shadow.opacity(0.07), radius: 12, x: 0, y: 4)
        )
    }
}

/// 要分享出去的那个文件。`sheet(item:)` 用 ——
/// 走 item 而不是 `@State Bool` 是照 `ChatView.SharedPNG` 那条经验：
/// 「先赋路径、再置 true」那两步在真机上让 sheet 拿到过空值
struct ShareFile: Identifiable {
    let id = UUID()
    let url: URL
}
