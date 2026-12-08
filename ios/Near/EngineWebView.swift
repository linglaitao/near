import SwiftUI
import WebKit

/// 把引擎自己那套界面装进 WKWebView。
///
/// 为什么不直接写原生聊天：引擎对外是 Typert RPC（`/api` + descriptor + codec），
/// Swift 里从零实现对等于重写一份 typegen。而引擎本身就带一个完整的 web GUI，
/// 浏览器能打开的东西 WKWebView 一样能打开 —— 这是当下唯一能让 aiHarness
/// 真正跑起来的路。
///
/// 鉴权：引擎给的是 `Authorization: Bearer <token>`。WKWebView 只能给
/// 首屏请求加头，之后前端自己发的 fetch 带不上。所以注入一段脚本，
/// 把 token 挂到 window 上，并把 fetch / XHR 统一改写成带头。
struct EngineWebView: UIViewRepresentable {

    let baseUrl: String
    let token: String?

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        cfg.websiteDataStore = .default()
        cfg.allowsInlineMediaPlayback = true

        // 关键：先把 token 注进去，再让页面的任何 JS 有机会跑
        if let t = token, !t.isEmpty {
            let js = """
            (function () {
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
                  this.__dshAuth = true;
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
        web.isOpaque = true
        web.backgroundColor = UIColor.systemBackground
        web.allowsBackForwardNavigationGestures = false
        if #available(iOS 16.4, *) { web.isInspectable = true }

        load(web)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        // 引擎重启后 baseUrl 会变，变了才重载
        guard context.coordinator.loaded != baseUrl else { return }
        context.coordinator.loaded = baseUrl
        load(web)
    }

    private func load(_ web: WKWebView) {
        guard let u = URL(string: baseUrl) else { return }
        var req = URLRequest(url: u)
        req.timeoutInterval = 20
        if let t = token, !t.isEmpty {
            req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        }
        web.load(req)
    }

    func makeCoordinator() -> Coord { Coord(base: baseUrl) }

    final class Coord {
        var loaded: String
        init(base: String) { loaded = base }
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

    var body: some View {
        ZStack {
            if let base = engine.baseUrl {
                EngineWebView(baseUrl: base, token: engine.token)
                    .ignoresSafeArea(edges: .bottom)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "bolt.slash")
                        .font(.system(.title, weight: .light))
                        .foregroundStyle(Palette.chevron)
                    Text("引擎还没起来")
                        .font(.system(.headline))
                        .foregroundStyle(Palette.inkSoft)
                    Text(engine.lastError ?? "去「设置 → 引擎」点一下启动，等状态变绿再进来。")
                        .font(.system(.footnote))
                        .foregroundStyle(Palette.dim)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                        .padding(.horizontal, 40)
                    Button("关掉") { close() }
                        .font(.system(.callout, weight: .medium))
                        .foregroundStyle(Palette.blue)
                        .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(AppBackground().ignoresSafeArea())
    }
}
