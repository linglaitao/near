import SwiftUI
import WebKit

/// 把引擎自己那套界面装进 WKWebView。
///
/// 为什么不直接写原生聊天：引擎对外是 Typert RPC（`/api` + descriptor + codec + SSE），
/// Swift 里从零实现对等于重写一份 typegen。而引擎本身就带一个完整的 web GUI，
/// 浏览器能打开的东西 WKWebView 一样能打开 —— 内置网页端是所有同类 App 的走法。
///
/// 鉴权：`dsh web` 认的是 **URL 上的 token**，不是请求头。它拿到 token 后回
/// 303 + 一张 `dsh-auth-*` 的 HttpOnly cookie，之后所有 `/api` 都靠这张 cookie。
/// WKWebView 自己会存 cookie，所以只要首屏请求把 token 拼进 query，后面就不用管了。
/// （请求头里也带一份 Bearer，给个别认头的路由兜底。）
struct EngineWebView: UIViewRepresentable {

    let baseUrl: String
    let token: String?
    /// 外部改这个值就会重新加载，用来接「重试」
    var reloadTick: Int = 0
    var onProgress: (Double) -> Void = { _ in }
    var onFail: (String?) -> Void = { _ in }
    var onReady: () -> Void = {}

    func makeCoordinator() -> Coord {
        Coord(parent: self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        // 引擎的 cookie 认在同一个 data store 上，换一次就掉登录
        cfg.websiteDataStore = .default()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []

        // 先把 token 注进去，再让页面的任何 JS 有机会跑
        if let t = token, !t.isEmpty {
            let js = """
            (function () {
              if (location.origin !== new URL(\(jsString(baseUrl))).origin) return;
              var T = \(jsString(t));
              window.__DSH_TOKEN__ = T;
              function authInit(h) {
                try {
                  h = h || {};
                  if (window.Headers && h instanceof window.Headers) {
                    if (!h.has('Authorization')) h.set('Authorization', 'Bearer ' + T);
                    return h;
                  }
                  if (Array.isArray(h)) {
                    if (!h.some(function (p) { return String(p[0]).toLowerCase() === 'authorization'; })) {
                      h.push(['Authorization', 'Bearer ' + T]);
                    }
                    return h;
                  }
                  var k = Object.keys(h);
                  var has = k.some(function (x) { return x.toLowerCase() === 'authorization'; });
                  if (!has) h['Authorization'] = 'Bearer ' + T;
                  return h;
                } catch (e) { return h; }
              }
              if (window.fetch) {
                var of = window.fetch;
                window.fetch = function (input, init) {
                  try {
                    var target = new URL(input.url || input, location.href);
                    if (target.origin !== location.origin) return of.call(this, input, init);
                    init = init || {};
                    init.headers = authInit(init.headers);
                    init.credentials = init.credentials || 'include';
                  } catch (e) {}
                  return of.call(this, input, init);
                };
              }
              try {
                var oo = XMLHttpRequest.prototype.open;
                var os = XMLHttpRequest.prototype.setRequestHeader;
                XMLHttpRequest.prototype.open = function () {
                  this.__dshAuth = new URL(arguments[1], location.href).origin === location.origin;
                  return oo.apply(this, arguments);
                };
                XMLHttpRequest.prototype.setRequestHeader = function (k, v) {
                  var r = os.apply(this, arguments);
                  if (this.__dshAuth && String(k).toLowerCase() !== 'authorization') {
                    try { os.call(this, 'Authorization', 'Bearer ' + T); } catch (e) {}
                    this.__dshAuth = false;
                  }
                  return r;
                };
              } catch (e) {}
            })();
            """
            let script = WKUserScript(source: js,
                                      injectionTime: .atDocumentStart,
                                      forMainFrameOnly: false)
            cfg.userContentController.addUserScript(script)
        }

        let web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.isOpaque = true
        web.backgroundColor = UIColor.systemBackground
        web.scrollView.backgroundColor = UIColor.systemBackground
        web.allowsBackForwardNavigationGestures = true
        // 网页里按窗口自适应，别让引擎那套布局以为自己是 iPad
        web.scrollView.contentInsetAdjustmentBehavior = .never
        if #available(iOS 16.4, *) { web.isInspectable = true }

        context.coordinator.observe(web)
        context.coordinator.load(web, force: true)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        // 同 `Live2DView` / `MapWeb`：视图更新只许在主线程。
        // 这一处原来漏了 —— 而它正是「引擎界面开着 + 后台写 store」时
        // 最容易命中的那一条：`load` 里走 `web.load(req)`，后台调用同样崩
        guard Thread.isMainThread else {
            NSLog("near: EngineWebView.updateUIView 在非主线程被调用，丢弃这次更新")
            return
        }
        context.coordinator.parent = self
        context.coordinator.load(web, force: false)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coord) {
        coordinator.stopObserving()
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
        uiView.stopLoading()
    }

    // MARK: - Coordinator

    final class Coord: NSObject, WKNavigationDelegate, WKUIDelegate {

        var parent: EngineWebView
        private var loadedKey: String = ""
        private var progressObs: NSKeyValueObservation?

        init(parent: EngineWebView) {
            self.parent = parent
        }

        func observe(_ web: WKWebView) {
            progressObs = web.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                let p = view.estimatedProgress
                // 这个类被 WKUIDelegate / WKNavigationDelegate 顺带推成 MainActor，
                // 直接从 KVO 闭包里碰 parent 会吃「跨隔离访问」的警告，
                // 显式跳回主线程再把值递出去
                Task { @MainActor in self?.parent.onProgress(p) }
            }
        }

        func stopObserving() {
            progressObs?.invalidate()
            progressObs = nil
        }

        /// 首屏把 token 拼进 query。`dsh web` 就是靠这个换 cookie 的
        private func urlWithToken() -> URL? {
            var target = parent.baseUrl
            if let t = parent.token, !t.isEmpty,
               var comps = URLComponents(string: parent.baseUrl) {
                var items = comps.queryItems ?? []
                if !items.contains(where: { $0.name == "token" }) {
                    items.append(URLQueryItem(name: "token", value: t))
                    comps.queryItems = items
                }
                if let s = comps.string { target = s }
            }
            return URL(string: target)
        }

        func load(_ web: WKWebView, force: Bool) {
            let key = "\(parent.baseUrl)|\(parent.token ?? "")|\(parent.reloadTick)"
            guard key != loadedKey || force else { return }
            loadedKey = key
            guard let u = urlWithToken() else {
                DispatchQueue.main.async { [weak self] in self?.parent.onFail("引擎返回了无效的本机地址") }
                return
            }
            var req = URLRequest(url: u)
            req.timeoutInterval = 20
            if let t = parent.token, !t.isEmpty {
                req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
            }
            web.load(req)
        }

        // MARK: 导航

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.onFail(nil)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.onProgress(1)
            parent.onReady()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let ns = error as NSError
            // 页面自己发起的取消不算失败，不然一切换就弹红
            if ns.code == NSURLErrorCancelled { return }
            parent.onFail(EngineConnectionIssue.describe(error, base: parent.baseUrl))
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            let ns = error as NSError
            if ns.code == NSURLErrorCancelled { return }
            parent.onFail(EngineConnectionIssue.describe(error, base: parent.baseUrl))
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            parent.onFail("引擎页面进程已退出，正在重新加载")
        }

        // MARK: 网页里的新窗口

        /// 引擎里有些链接是 target=_blank 或者 window.open 出来的。
        /// 不接这个回调的话点了完全没反应 —— 一律在当前这层里打开
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
            }
            return nil
        }

        // 文件上传不用自己接。`WKUIDelegate` 那个
        // `webView(_:runOpenPanelWith:initiatedByFrame:completionHandler:)` 和它带的
        // `WKOpenPanelParameters` 是 **iOS 18.4 才加进来**的（WebKit 2024 年秋才给 iOS 补），
        // 这个工程部署在 16.0，写上就是 "only available in iOS 18.4 or newer"。
        // 而 iOS 上 `<input type="file">` 本来就走系统默认的选取面板，什么都不用做。
    }

    /// 塞进 JS 字符串里的值要先转义，不然 token 里有引号就把脚本撑破了
    private func jsString(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }
}

/// 包一层：引擎没起来的时候老实说，别给一片白
struct EngineWebPage: View {

    @ObservedObject var engine: NearEngine
    var close: () -> Void

    @State private var progress: Double = 0
    @State private var failure: String? = nil
    @State private var retryTick = 0
    @State private var retryDelay = 1
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let base = engine.baseUrl {
                EngineWebView(baseUrl: base,
                              token: engine.token,
                              reloadTick: retryTick,
                              onProgress: { p in
                                  // 只收不发，避免每帧都触发整页重算
                                  if abs(p - progress) > 0.02 || p >= 1 { progress = p }
                              },
                              onFail: { msg in
                                  if failure != msg { failure = msg }
                                  if msg != nil { engine.recheck() }
                              },
                              onReady: { failure = nil; retryDelay = 1 })
                    .id(engine.token)
                    .ignoresSafeArea(edges: .bottom)

                // 顶部那条细进度条：引擎首屏要跑一堆插件，不给点动静就像卡死了
                if progress < 1, failure == nil {
                    GeometryReader { geo in
                        Rectangle()
                            .fill(Palette.blue.opacity(0.85))
                            .frame(width: geo.size.width * max(0.04, progress), height: 2)
                            .animation(.easeOut(duration: 0.25), value: progress)
                    }
                    .frame(height: 2)
                    .padding(.top, Screen.top)
                    .allowsHitTesting(false)
                }

                if let msg = failure {
                    failureCard(msg)
                        .task(id: scenePhase) {
                            guard scenePhase == .active else { return }
                            do { try await Task.sleep(nanoseconds: UInt64(retryDelay) * 1_000_000_000) }
                            catch { return }
                            guard !Task.isCancelled, failure == msg, engine.baseUrl == base else { return }
                            retryDelay = min(30, retryDelay * 2)
                            reloadPage()
                        }
                }
            } else {
                notReady
            }

            // 引擎界面是一整块全屏 WebView，它自己那几个页面里没有退路。
            // 不在这儿摆一个返回，点进来就真出不去了
            Button { close() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(.callout, weight: .semibold))
                    .foregroundStyle(Palette.inkSoft)
                    .glassCircle(38)
            }
            .buttonStyle(GlassPressStyle())
            .padding(.leading, 14)
            .padding(.top, Screen.top + 6)
        }
        .background(AppBackground().ignoresSafeArea())
    }

    private func reloadPage() {
        engine.recheck()
        failure = nil
        progress = 0
        retryTick &+= 1
    }

    private func failureCard(_ msg: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "bolt.slash")
                .font(.system(.title2, weight: .light))
                .foregroundStyle(Palette.fail)
            Text("引擎界面没打开")
                .font(.system(.headline))
                .foregroundStyle(Palette.ink)
            Text(msg)
                .font(.system(.footnote))
                .foregroundStyle(Palette.dim)
                .multilineTextAlignment(.center)
                .lineLimit(4)
                .padding(.horizontal, 32)
            Text("\(retryDelay) 秒后自动重试").font(.caption).foregroundStyle(Palette.dim)
            Button { reloadPage() } label: {
                Text("重试")
                    .font(.system(.callout, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 26)
                    .padding(.vertical, 11)
                    .background(Capsule().fill(Palette.iconDeep))
            }
            .buttonStyle(GlassPressStyle())
        }
        .padding(24)
        .contentCard(radius: 22)
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var notReady: some View {
        VStack(spacing: 12) {
            Image(systemName: "bolt.slash")
                .font(.system(.title, weight: .light))
                .foregroundStyle(Palette.chevron)
            Text("引擎还没起来")
                .font(.system(.headline))
                .foregroundStyle(Palette.inkSoft)
            Text(engine.lastError ?? engine.phase.label)
                .font(.system(.footnote))
                .foregroundStyle(Palette.dim)
                .multilineTextAlignment(.center)
                .lineLimit(4)
                .padding(.horizontal, 40)
            if engine.phase == .error || engine.phase == .installed {
                Button("重试启动") { engine.start { _ in } }
            }
            Button("关掉") { close() }
                .font(.system(.callout, weight: .medium))
                .foregroundStyle(Palette.blue)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
