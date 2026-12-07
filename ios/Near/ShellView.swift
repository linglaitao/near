import SwiftUI
import WebKit

struct ShellView: UIViewRepresentable {

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()

        // 注册自定义协议：页面走 near://app/，同源，fetch 和 ES module 都能用
        cfg.setURLSchemeHandler(NearSchemeHandler(), forURLScheme: NearSchemeHandler.scheme)

        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")

        let web = WKWebView(frame: .zero, configuration: cfg)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.allowsBackForwardNavigationGestures = false

        if #available(iOS 16.4, *) {
            web.isInspectable = true
        }

        if let url = URL(string: "\(NearSchemeHandler.scheme)://\(NearSchemeHandler.host)/chat.html") {
            web.load(URLRequest(url: url))
        }
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
