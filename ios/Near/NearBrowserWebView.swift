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

    /// **同一时刻只有一个 Holder 能抢这个 WKWebView**（WorkBuddy 审查 建议 6）。
    ///
    /// `BrowserPage`（设置里那一页）和 `BrowserFullView`（小窗点开那页）都通过
    /// `NearBrowserSurface` 用同一个 web —— 而 `TabView` 会把非当前 tab 的
    /// 视图树也留着。两边同时活着时，谁 `layoutSubviews` 后跑谁把 web 抢走，
    /// 可能让全屏那页变空白。
    ///
    /// 判据：**谁最后进入 window 谁当宿主**（后出现的那个才在屏幕上）。
    ///
    /// **弱引用持有 Holder**（复审补的）：`ObjectIdentifier` 不 retain 对象，旧 Holder
    /// 被释放后那个 ID 永远匹配不上任何活 Holder → 所有 Holder 都 return → 持续空白。
    /// 用 WeakBox 存弱引用；owner 为空（已释放）或已离开 window 时，谁都能接手
    private final class WeakBox<T: AnyObject> {
        weak var value: T?
        init(_ v: T) { value = v }
    }
    private final class ActiveHolder {
        static var current: WeakBox<Holder>?
    }

    final class Holder: UIView {

        var web: WKWebView

        init(_ web: WKWebView) {
            self.web = web
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        /// 自己是不是（或者可以当）当前宿主
        private var canAdopt: Bool {
            guard let owner = ActiveHolder.current?.value else { return true }
            if owner === self { return true }
            // owner 已经离开 window（被释放或卸掉）→ 让给别人
            return owner.window == nil
        }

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
            // 后出现的（进入 window 的）当宿主
            ActiveHolder.current = WeakBox(self)
            adoptIfNeeded()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            // 不是当前宿主就别抢 —— 抢了会把全屏那页的 web 夺走。
            // 但**宿主空着时谁都可以接手**：全屏那页关掉后 owner 变 nil，
            // 设置里那一页还活着（TabView 留着非当前 tab 的视图树）
            guard canAdopt else { return }
            guard bounds.width > 0, bounds.height > 0 else { return }
            if web.superview === self, web.frame != bounds {
                web.frame = bounds
            } else if web.superview !== self {
                adoptIfNeeded()
            }
        }

        /// 让 web 成为这个容器的子视图，并且跟容器一样大
        func adoptIfNeeded() {
            guard canAdopt else { return }
            guard bounds.width > 0, bounds.height > 0 else { return }
            ActiveHolder.current = WeakBox(self)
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

// MARK: - 聊天页右下角的小窗
//
// 照鱼袋 `BrowserThumbnail`：112×140 的盒子、页面快照、点一下摊开浏览器页、
// 右上角 ✕ 只关预览不关页面。
//
// **自己观察 NearBrowser、自己起快照循环。** 不能让 ChatView 观察 ——
// 那 2 秒一次的 `@Published thumbnail` 会把整张聊天页的 body 每次都重算
// （`rows` 是 O(items) 的计算属性，长会话直接卡成幻灯片）。
// 观察圈缩到这个小视图里，重算的也只有它。
struct BrowserThumbView: View {

    var onTap: () -> Void

    @ObservedObject private var browser = NearBrowser.shared

    /// 拖出去的位移。松手超过阈值 = 滑到屏幕外隐藏（调 dismissPreview）
    @State private var drag: CGSize = .zero

    private static let box = CGSize(width: 112, height: 140)
    /// 拖出多远算「滑出去」。横向 / 竖向分开给：横向只要 ~90，
    /// 竖向要 ~160（小窗本身在右下角，往下拖出屏幕要跨过安全区）
    private static let hideX: CGFloat = 90
    private static let hideY: CGFloat = 160

    var body: some View {
        // 没有页面、或者主人关掉了预览 → 整块不画（不留一个地球占着位置）
        if browser.hasPage && browser.previewShown {
            thumb
        }
    }

    private var thumb: some View {
        let size: CGSize = {
            guard let img = browser.thumbnail, img.size.width > 0, img.size.height > 0 else {
                let s = min(Self.box.width / 9, Self.box.height / 17)
                return CGSize(width: (9 * s).rounded(), height: (17 * s).rounded())
            }
            let s = min(Self.box.width / img.size.width, Self.box.height / img.size.height)
            return CGSize(width: (img.size.width * s).rounded(),
                          height: (img.size.height * s).rounded())
        }()
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        // **✕ 必须是手势外面的兄弟节点。**
        //
        // 原先 ✕ 挂在 `.overlay` 里、`.highPriorityGesture` 挂在 overlay 之后：
        // highPriorityGesture 的优先级高于子视图手势，那个 20pt 的 ✕ 会被
        // 「点一下摊开」的 onTapGesture 整个吃掉 —— 点 ✕ 反而摊开了浏览器。
        // 现在 ✕ 和缩略图平级放在 ZStack 里，手势只加在缩略图那一块上
        return ZStack(alignment: .topTrailing) {
            ZStack {
                if let img = browser.thumbnail {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size.width, height: size.height)
                } else {
                    Palette.cardSoft
                    Image(systemName: "globe")
                        .font(.system(.title3, weight: .light))
                        .foregroundStyle(Palette.dimFaint)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Palette.hairline.opacity(0.25), lineWidth: 1))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            .contentShape(shape)
            // **点一下摊开**（不用 Button —— 拖动要跟点击共用这块区域）
            .onTapGesture {
                Haptics.tap()
                onTap()
            }
            // **拖拽把手势放在小窗自己身上**（不能放在外层铺满屏幕的 frame 上，
            // 那样整块屏都会吃手势）。minimumDistance 10：短点仍走 onTapGesture
            .highPriorityGesture(
                DragGesture(minimumDistance: 10)
                    .onChanged { v in
                        drag = v.translation
                    }
                    .onEnded { v in
                        let dx = abs(v.translation.width)
                        let dy = abs(v.translation.height)
                        if dx > Self.hideX || dy > Self.hideY {
                            // 拖出屏幕 → 隐藏（只是关预览，页面还在）
                            Haptics.tap()
                            NearBrowser.shared.dismissPreview()
                        }
                        withAnimation(Motion.spring(response: 0.26, dampingFraction: 0.82)) {
                            drag = .zero
                        }
                    }
            )

            // ✕ = 只是关掉这个小窗，页面还在（点浏览器那一页能看到）
            Button {
                Haptics.tap()
                NearBrowser.shared.dismissPreview()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Palette.dimSoft)
                    .frame(width: 20, height: 20)
                    .background(Palette.card, in: Circle())
                    .overlay(Circle().strokeBorder(Palette.hairline.opacity(0.2), lineWidth: 1))
                    .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
            }
            .buttonStyle(.plain)
            .offset(x: 8, y: -8)
            .accessibilityLabel("关掉小窗")
        }
        .offset(drag)
        .padding(.trailing, 18)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .accessibilityLabel(browser.title.isEmpty ? "浏览器" : "浏览器：" + browser.title)
        // **小窗开着的时候拍快照。** 不在页面上就不拍（`takeThumbnail` 里判了）
        .task {
            while !Task.isCancelled {
                await NearBrowser.shared.takeThumbnail()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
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
