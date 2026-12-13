import SwiftUI
import WebKit

// MARK: - 桥

/// 拿着 WKWebView 的引用，让 SwiftUI 那边能往页面里塞 JS
final class MapBridge: ObservableObject {
    /// 同 `Live2DBridge.shared`：MCP 那层要指挥地图时得找到它。
    /// 地图页只有一个（`CyberMapView` 里那个 `@StateObject`），所以这里不需要
    /// Live2DBridge 那套「先注册先算」的槽位表，一个强引用就够 ——
    /// `web` 本身是 weak，不会把 WKWebView 一起吊住
    static var shared: MapBridge?

    weak var web: WKWebView?

    init() { MapBridge.shared = self }

    func call(_ js: String) {
        DispatchQueue.main.async { [weak self] in
            self?.web?.evaluateJavaScript(js) { _, _ in }
        }
    }

    /// 要返回值的版本：`window.__snapshot()` 是个同步返回对象的函数，
    /// WebKit 会把普通对象桥成 `[String: Any]`。页面没加载好时 result 为 nil
    func call(_ js: String, done: @escaping (Any?) -> Void) {
        DispatchQueue.main.async { [weak self] in
            // 分开解包：`self?.web` 这种可选链在 web 本身是可选时会叠成两层，
            // 一个 guard 只剥掉一层，后面调 evaluateJavaScript 就不是可选了
            guard let bridge = self, let web = bridge.web else { done(nil); return }
            web.evaluateJavaScript(js) { result, _ in done(result) }
        }
    }

    /// 把一条攻击事件画成球面上的弧。
    ///
    /// `stage` → `map.html` 那套颜色键的映射就这一张表，两边必须一致
    /// （`map.html` 的 COLORS：scout/probe/brute/load/hit/own/data）。
    static func kind(for stage: AttackStage) -> String {
        switch stage {
        case .recon:    return "scout"
        case .probe:    return "probe"
        case .trial:    return "brute"
        case .upload:   return "load"
        case .hit:      return "hit"
        case .takeover: return "own"
        case .exfil:    return "data"
        }
    }

    /// 推一条弧。`map.html` 的 `__event` 认 `{ tag, kind, from, to:{ip} }`，
    /// 端点坐标由页面自己 lookup，查不到就不画（它不会编一个位置出来）。
    ///
    /// `job` 是**同一条线的身份证**：同一条 job 的第二个阶段不会新开一条弧，
    /// 而是在原来那条上追加颜色 —— 这样走完一次就是一条彩虹，不是一地碎线
    func arc(stage: AttackStage, target: String, tag: String, detail: String?, job: String) {
        guard !target.isEmpty else { return }
        var payload: [String: Any] = [
            "kind": MapBridge.kind(for: stage),
            "tag": tag.isEmpty ? stage.label : tag,
            "to": ["ip": target]
        ]
        if !job.isEmpty { payload["job"] = job }
        if let detail, !detail.isEmpty { payload["label"] = detail }
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        call("window.__event && window.__event(\(json))")
    }

    /// 收线：这条 job 的弧压暗、几秒后退场。
    /// 不这么做的话，跑完一轮所有线都僵在球上，看着像卡死
    func closeJob(_ job: String) {
        guard !job.isEmpty else { return }
        let payload: [String: Any] = ["close": job]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        call("window.__event && window.__event(\(json))")
    }

    /// 全屏地图页的字幕。
    ///
    /// 原生那套 `AttackCaptionsView` 挂在聊天页，翻到地图这一页就看不见了 ——
    /// 而这一页恰恰是最需要「她在做什么」的时候。网页那边有个 `__caption`，
    /// 一次最多三条、自己淡出
    func caption(_ text: String, job: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        var payload: [String: Any] = ["text": t]
        if !job.isEmpty { payload["job"] = job }
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        // 网页那边两种调法都认，这里直接给对象
        call("window.__caption && window.__caption(\(json))")
    }
}

/// 页面每半秒推一次的快照，只用来让原生这边知道现在打到哪了
struct MapSnapshot {
    var mode: String = "demo"
    var ready: Bool = false
    var paused: Bool = false
    var real: Bool = false
    var total: Int = 0
    var selfIp: String = ""
    var selfCity: String = ""
    var targetIp: String = ""
    var targetCity: String = ""
    var km: Int = 0
}

// MARK: - WebView 包装

private struct MapWeb: UIViewRepresentable {
    let url: URL
    @ObservedObject var bridge: MapBridge
    var onSnapshot: (MapSnapshot) -> Void

    func makeCoordinator() -> Coord {
        Coord(self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(NearSchemeHandler(), forURLScheme: NearSchemeHandler.scheme)
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        cfg.userContentController.add(context.coordinator, name: "nearMap")

        let web = WKWebView(frame: .zero, configuration: cfg)
        web.isOpaque = true
        web.backgroundColor = UIColor(red: 0.016, green: 0.024, blue: 0.047, alpha: 1)
        web.scrollView.backgroundColor = web.backgroundColor
        web.scrollView.isScrollEnabled = false
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.showsVerticalScrollIndicator = false
        web.scrollView.showsHorizontalScrollIndicator = false
        web.allowsBackForwardNavigationGestures = false
        if #available(iOS 16.4, *) { web.isInspectable = true }

        context.coordinator.web = web
        bridge.web = web
        web.load(URLRequest(url: url))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        // 同 `Live2DView`：视图更新只许在主线程。`web.load` 也一样，
        // 后台调用同样会把进程带走
        guard Thread.isMainThread else {
            NSLog("near: MapWeb.updateUIView 在非主线程被调用，丢弃这次更新")
            return
        }
        // 只有目标变了才重载，别每次状态刷新都 reload
        if context.coordinator.loadedURL != url.absoluteString {
            context.coordinator.loadedURL = url.absoluteString
            web.load(URLRequest(url: url))
        }
    }

    /// 关掉这一页时真的把它拆掉。
    /// 以前什么都没做：userContentController 强引用着 Coord，Coord 又握着
    /// 带着 @State 的闭包，页面里的地球动画和 __pause 定时器一直跑到 webview 析构。
    /// 叠上下层还在跑的 Live2D，一个"打地图"的会话就是两个 WebContent 同时在满帧
    static func dismantleUIView(_ web: WKWebView, coordinator: Coord) {
        web.configuration.userContentController
            .removeScriptMessageHandler(forName: "nearMap")
        web.stopLoading()
        web.loadHTMLString("<html><body style='background:#04060C'></body></html>", baseURL: nil)
        coordinator.web = nil
    }

    final class Coord: NSObject, WKScriptMessageHandler {
        let parent: MapWeb
        weak var web: WKWebView?
        var loadedURL: String?

        init(_ parent: MapWeb) {
            self.parent = parent
            self.loadedURL = parent.url.absoluteString
        }

        func userContentController(_ c: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard let d = message.body as? [String: Any] else { return }
            // JS 的数字 / 布尔过桥后是 NSNumber，直接 as? Int / as? Bool 有时候拿不到
            func num(_ k: String) -> NSNumber? { d[k] as? NSNumber }
            var s = MapSnapshot()
            s.mode = d["mode"] as? String ?? "demo"
            s.ready = num("ready")?.boolValue ?? false
            s.paused = num("paused")?.boolValue ?? false
            s.real = num("real")?.boolValue ?? false
            s.total = num("total")?.intValue ?? 0
            s.km = num("km")?.intValue ?? 0
            if let me = d["self"] as? [String: Any] {
                s.selfIp = me["ip"] as? String ?? ""
                s.selfCity = me["city"] as? String ?? ""
            }
            if let t = d["target"] as? [String: Any] {
                s.targetIp = t["ip"] as? String ?? ""
                s.targetCity = t["city"] as? String ?? ""
            }
            let snap = s
            DispatchQueue.main.async { self.parent.onSnapshot(snap) }
        }
    }
}

// MARK: - 主页面

struct CyberMapView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @AppStorage("near.map.consent") private var consentGiven = false

    @StateObject private var bridge = MapBridge()
    @State private var showConsent = false
    @State private var paused = false
    @State private var target: String = ""
    @State private var input: String = ""
    @State private var snap = MapSnapshot()
    @State private var showTargetEditor = false
    /// 可视化调试台（`viz-lab.html`，打进包的那个页面）
    @State private var showLab = false
    @State private var targetDraft = ""
    @FocusState private var inputFocused: Bool

    /// 真探测
    @State private var probe = ProbeEngine()
    @State private var probeStarted = false
    @State private var openPorts = 0
    @State private var probing = false

    private var mapURL: URL {
        // **带上构建号。**
        //
        // `NearSchemeHandler` 虽然发了 `Cache-Control: no-cache`，但
        // `WKWebView` 自己的资源缓存和 service worker 不认这一套 ——
        // 同一串 URL 会一直吃上次那份 HTML。于是 `map.html` 明明改了，
        // 手机上看着还是老样子（这几天最费劲的就是这个）。
        //
        // 构建号一变，URL 就变了，缓存自然失效。同一次安装内它是稳定的，
        // 不会每次打开都重新下载
        let build = Bundle.main.object(forInfoDictionaryKey: "NearBuildCommit") as? String ?? "local"
        var s = "near://app/map.html?embed=1&v=\(build)"
        let t = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty {
            s += "&real=1"
            let enc = t.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? t
            s += "&target=\(enc)"
        }
        return URL(string: s) ?? URL(string: "near://app/map.html?embed=1")!
    }

    var body: some View {
        ZStack {
            Color(red: 0.016, green: 0.024, blue: 0.047)
                .ignoresSafeArea()

            MapWeb(url: mapURL, bridge: bridge, onSnapshot: { s in
                snap = s
                if s.paused != paused { paused = s.paused }
                // 页面把两点的坐标查好了，这才轮到真探测出场
                if s.ready && s.real && !probeStarted
                    && !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    probeStarted = true
                    startProbe()
                }
            })
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                bottomBar
            }

            if showConsent {
                ConsentOverlay(
                    onAgree: {
                        consentGiven = true
                        withAnimation(Motion.spring(response: 0.22, dampingFraction: 0.86)) { showConsent = false }
                    },
                    onLeave: { dismiss() }
                )
                .transition(.opacity)
            }
        }
        .onAppear {
            if !consentGiven { showConsent = true }
        }
        .onChange(of: target) { _ in
            // 换目标：把上一轮探测掐掉，新页面会重新触发
            probe.stop()
            probeStarted = false
            probing = false
            openPorts = 0
        }
        .onDisappear {
            probe.stop()
        }
        .sheet(isPresented: $showTargetEditor) { targetSheet }
        .fullScreenCover(isPresented: $showLab) {
            VizLabView(target: target)
        }
    }

    // MARK: 顶栏

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(MapPalette.accentSoft)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color.black.opacity(0.42)))
                    .overlay(Circle().stroke(MapPalette.line.opacity(0.32), lineWidth: 0.6))
                    // 视觉保持 34，命中区补到 44
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }

            Spacer()

            if probing {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(MapPalette.warn)
                    Text("探测中")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(MapPalette.warn)
                }
                .padding(.trailing, 2)
            } else if openPorts > 0 {
                Text("\(openPorts) 端口")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(MapPalette.ok)
                    .padding(.trailing, 2)
            }

            Button {
                targetDraft = target
                showTargetEditor = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "scope")
                        .font(.system(size: 11, weight: .semibold))
                    Text(target.isEmpty ? "设目标" : target)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(MapPalette.accentSoft)
                // 目标名一长就把整个胶囊顶出屏幕外，右边那半个字直接被裁掉。
                // 限宽 + 中间截断，再长的域名也是三条点。
                // 132 是给锤子那个按钮让出来的位置 —— 168 的时候
                // 390 宽的屏幕上顶栏已经挤到「设目标」三个字都在抖
                .frame(maxWidth: 132, alignment: .trailing)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(Capsule().fill(Color.black.opacity(0.42)))
                .overlay(Capsule().stroke(MapPalette.line.opacity(0.32), lineWidth: 0.6))
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())

            // 可视化调试台：那个能在浏览器里喂事件、看弧线、看字幕的页面
            Button {
                showLab = true
            } label: {
                Image(systemName: "hammer")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MapPalette.accentSoft)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color.black.opacity(0.42)))
                    .overlay(Circle().stroke(MapPalette.line.opacity(0.32), lineWidth: 0.6))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
    }

    // MARK: 底部栏

    private var bottomBar: some View {
        HStack(spacing: 9) {
            // 暂停
            Button {
                paused.toggle()
                bridge.call("window.__pause && window.__pause(\(paused ? "true" : "false"))")
            } label: {
                Image(systemName: paused ? "play.fill" : "pause.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(paused ? MapPalette.onAccent : MapPalette.accentSoft)
                    .frame(width: 38, height: 38)
                    .background(
                        Circle().fill(paused
                            ? MapPalette.ok
                            : Color.black.opacity(0.48))
                    )
                    .overlay(Circle().stroke(MapPalette.line.opacity(paused ? 0 : 0.34),
                                             lineWidth: 0.6))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }

            // 消息输入
            HStack(spacing: 6) {
                TextField("", text: $input,
                          prompt: Text("说点什么…")
                              // 这里是 Text 上的 foregroundStyle，那是 iOS 17 才有的
                              // 修饰符（View 上的 foregroundStyle 才是 15+）。
                              // target 是 16，只能退回 foregroundColor
                              .foregroundColor(MapPalette.hint))
                    .font(.system(size: 14))
                    .foregroundStyle(MapPalette.body)
                    .focused($inputFocused)
                    .submitLabel(.send)
                    .onSubmit(sendMsg)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 10)

                Button(action: sendMsg) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 13, weight: .heavy))
                        .foregroundStyle(canSend ? MapPalette.onAccent : MapPalette.accentDeep)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(canSend
                            ? MapPalette.accent
                            : Color.white.opacity(0.06)))
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .disabled(!canSend)
                .padding(.trailing, 3)
            }
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.black.opacity(0.52))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(MapPalette.line.opacity(0.3), lineWidth: 0.6)
            )
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
        .padding(.top, 6)
    }

    private var canSend: Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !store.busy
    }

    private func sendMsg() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !store.busy else { return }
        input = ""
        inputFocused = false
        store.input = text
        store.send()
    }

    // MARK: 真探测

    /// 弧不是画出来的了：DNS 真查、端口真连、HTTP 头真拿，走一步推一条
    private func startProbe() {
        let host = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return }
        probing = true
        openPorts = 0

        probe.run(host: host, onEvent: { ev in
            DispatchQueue.main.async {
                pushEvent(tag: ev.tag, kind: ev.kind.rawValue)
            }
        }, onDone: { count in
            DispatchQueue.main.async {
                probing = false
                openPorts = count
                pushEvent(tag: count > 0 ? "开放 \(count) 个端口" : "没开的口子",
                          kind: count > 0 ? "probe" : "scout")
            }
        })
    }

    private func pushEvent(tag: String, kind: String) {
        let payload: [String: String] = ["tag": tag, "kind": kind]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        bridge.call("window.__event && window.__event(\(json))")
    }

    // MARK: 目标

    private var targetSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("标靶")
                .font(.system(.headline))
                .foregroundStyle(.primary)

            Text("填 IP 或域名，回到演示就留空。只打自己有权打的东西。")
                .font(.system(.footnote))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextField("自己有权测的 IP 或域名", text: $targetDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .font(.system(.body, design: .monospaced))
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))

            // 这里原来摆着三个快捷目标（8.8.8.8 / 1.1.1.1 / github.com）。
            // 清掉了：一个工具自带「去打这些公网主机」的按钮，性质就变了，
            // 目标该由用的人自己填

            HStack {
                Button("演示模式") {
                    target = ""
                    paused = false
                    showTargetEditor = false
                }
                .font(.system(.callout))
                .foregroundStyle(.secondary)
                .padding(.vertical, 13)
                .padding(.horizontal, 10)
                .contentShape(Rectangle())

                Spacer()

                Button("开始检测") {
                    target = targetDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    paused = false
                    showTargetEditor = false
                }
                .font(.system(.callout, weight: .semibold))
                .padding(.vertical, 13)
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
        }
        .padding(20)
        .presentationDetents([.height(340)])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - 风险提示

private struct ConsentOverlay: View {
    var onAgree: () -> Void
    var onLeave: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.78).ignoresSafeArea()

            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(MapPalette.warn)
                    Text("风险提示")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(MapPalette.warnText)
                }

                VStack(alignment: .leading, spacing: 10) {
                    bullet("本模块只用于网络安全学习和**已授权的标靶训练**。")
                    bullet("请只对自己拥有、或已取得书面授权的目标使用。")
                    bullet("未经授权对他人系统进行扫描、探测或攻击，属于违法行为。")
                    bullet("使用者的一切行为与作者无关，作者不承担任何连带责任。")
                }

                Text("继续即表示你已阅读并同意以上内容。")
                    .font(.system(size: 11))
                    .foregroundStyle(MapPalette.accentDim)

                VStack(spacing: 9) {
                    Button(action: onAgree) {
                        Text("我已知悉，进入")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(MapPalette.onAccent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(MapPalette.accent)
                            )
                    }

                    Button(action: onLeave) {
                        Text("返回")
                            .font(.system(size: 13))
                            .foregroundStyle(MapPalette.accentDim)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                }
                .padding(.top, 2)
            }
            .padding(22)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(MapPalette.panel.opacity(0.97))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(MapPalette.warn.opacity(0.28), lineWidth: 0.8)
            )
            .padding(.horizontal, 24)
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Text("·").foregroundStyle(MapPalette.warn)
            // 用 LocalizedStringKey 才能吃到 **粗体**，直接给 String 会当纯文本
            Text(LocalizedStringKey(text))
                .font(.system(size: 12.5))
                .foregroundStyle(MapPalette.footnote)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}


// MARK: - 可视化调试台

/// 把 `web/viz-lab.html` 那个调试台原样搬进 App。
///
/// 它是「喂事件 → 看弧线 / 看字幕 / 看事件日志」的那个页面，
/// 以前只能在电脑上开浏览器看。现在打进包，地图页右上角那个锤子按钮进去。
///
/// `?lab=1` 出右侧调试面板（窄屏会自动改成底部抽屉）。
/// 不带 sse 参数时是本地模式：粘 `@@EV` 行进去就能看效果
struct VizLabView: View {
    @Environment(\.dismiss) private var dismiss

    /// 地图页上设的目标。调试台打开时带上，右上那个 TARGET 面板才不是
    /// 页面自带的假 `1.2.3.4`（不然看着像在打法兰克福）
    var target: String = ""

    private var url: URL {
        let build = Bundle.main.object(forInfoDictionaryKey: "NearBuildCommit") as? String ?? "local"
        var s = "near://app/viz-lab.html?lab=1&v=\(build)"
        let t = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty {
            let enc = t.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? t
            s += "&target=\(enc)"
        }
        return URL(string: s) ?? URL(string: "near://app/viz-lab.html?lab=1")!
    }

    var body: some View {
        // **不用 NavigationStack 包**。
        //
        // 这页面是满屏 canvas + 右侧/底部面板，`100vh / 100vw` 全都按视口算。
        // 套一层导航栏就凭空少 44pt，`#lab` 抽屉和画布会各错一截，
        // 看着跟在浏览器里对不上。关闭按钮改成浮在右上角
        ZStack(alignment: .topTrailing) {
            LabWeb(url: url)
                .ignoresSafeArea()

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Color(red: 0.75, green: 0.95, blue: 1))
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Color.black.opacity(0.55)))
                    .overlay(Circle().stroke(Color(red: 0.43, green: 0.88, blue: 1).opacity(0.3),
                                             lineWidth: 0.6))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .padding(.trailing, 10)
            .padding(.top, 8)
        }
    }
}

private struct LabWeb: UIViewRepresentable {
    let url: URL

    final class Coord: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // 页面脚本跑起来了，`window.__lab` 这才存在。
            // 之前攒的那些事件在这里一次性回放
            VizLabBridge.shared.didLoad()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            VizLabBridge.shared.detach(webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            VizLabBridge.shared.detach(webView)
        }
    }

    func makeCoordinator() -> Coord { Coord() }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(NearSchemeHandler(), forURLScheme: NearSchemeHandler.scheme)
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.isOpaque = true
        web.backgroundColor = UIColor(red: 0.016, green: 0.024, blue: 0.047, alpha: 1)
        web.scrollView.backgroundColor = web.backgroundColor
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.navigationDelegate = context.coordinator
        if #available(iOS 16.4, *) { web.isInspectable = true }
        VizLabBridge.shared.attach(web)
        web.load(URLRequest(url: url))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    static func dismantleUIView(_ web: WKWebView, coordinator: Coord) {
        VizLabBridge.shared.detach(web)
    }
}
