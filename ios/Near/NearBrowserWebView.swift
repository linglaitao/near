import SwiftUI
import WebKit

// MARK: - 在 SwiftUI 页面里显示内置浏览器那个 WKWebView
//
// `NearBrowser.shared` 里的 WebView 是进程级单例：模型通过 `browser_*` 工具
// 操作的就是它。这一层只负责**把同一个实例**放进 SwiftUI 的视图树 ——
// 不是另建一个（另建一个登录态、滚动位置、当前页面全是另一份）。
//
// 照鱼袋 `BrowserView.swift:898-940` 的 `BrowserWebView`：
// 外面包一个 `Holder` 容器，靠 `didMoveToWindow` / `layoutSubviews`
// 接管那个 WebView 并让它跟着容器大小。
//
// **一个 WKWebView 同一时刻只能有一个 superview。** 所以：
//   · 浏览器页出现时 Holder 把它从 window 底层（`attachIfDetached`）拿过来
//   · 浏览器页消失时 Holder 把它还回去（`NearBrowser.attachIfDetached()`）
// 这样小窗快照（每 2 秒一次）和浏览器页里的真实画面永远看的是同一个页面。

struct NearBrowserWebView: UIViewRepresentable {

    /// 要被显示的 WebView（`NearBrowser.shared.currentWebView`）
    let web: WKWebView

    func makeUIView(context: Context) -> Holder {
        Holder(web)
    }

    func updateUIView(_ view: Holder, context: Context) {
        // 换实例（理论上不会：`currentWebView` 就是那个单例）时重新接管
        if view.web !== web { view.web = web }
        view.adoptIfNeeded()
    }

    final class Holder: UIView {

        var web: WKWebView

        init(_ web: WKWebView) {
            self.web = web
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else {
                // **页面关掉了，把 web 还回去。**
                //
                // 不摘的话这个 Holder 被 SwiftUI 释放后，web 还挂在一个
                // 已经不在窗口里的父视图上（superview 是弱引用，会悬空）——
                // 下一次 `attachIfDetached` 里 `w.window == nil` 才救得回来，
                // 但那之前的快照全拍不到。先摘干净，让 `attachIfDetached`
                // 下一步把它插回窗口底层
                if web.superview === self { web.removeFromSuperview() }
                return
            }
            // 从窗口底层（或别的页面）拿过来
            adoptIfNeeded()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if web.superview === self, web.frame != bounds {
                web.frame = bounds
            } else if web.superview !== self, bounds.width > 0, bounds.height > 0 {
                adoptIfNeeded()
            }
        }

        /// 让 web 成为这个容器的子视图，并且跟容器一样大
        func adoptIfNeeded() {
            guard bounds.width > 0, bounds.height > 0 else { return }
            if web.superview !== self {
                web.removeFromSuperview()
                web.frame = bounds
                addSubview(web)
            } else if web.frame != bounds {
                web.frame = bounds
            }
        }
    }
}

// MARK: - 浏览器页里那块「真页面」
//
// 有页面开着就显示页面；还没打开就只留提示 —— 不摆一个空白 WebView，
// 也不去 `webView()`（那会白建一个实例）。
struct NearBrowserSurface: View {

    @ObservedObject private var browser = NearBrowser.shared

    var body: some View {
        // 让 `currentWebView` 有得读，同时跟着 title/url 刷新
        if let web = browser.currentWebView, browser.hasPage {
            NearBrowserWebView(web: web)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "globe")
                    .font(.system(.title2, weight: .light))
                    .foregroundStyle(Palette.dimFaint)
                Text("还没打开页面 —— 上面填个地址，或让她用 browser_open 打开")
                    .font(.system(.caption2))
                    .foregroundStyle(Palette.dimFaint)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
