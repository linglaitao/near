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

        private weak var previous: Holder?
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
                if web.superview === self {
                    web.removeFromSuperview()
                    ActiveHolder.current = nil
                    if let previous, previous.window != nil, previous.web === web {
                        previous.adoptIfNeeded()
                    }
                }
                previous = nil
                return
            }
            // 后出现的（进入 window 的）当宿主
            if let owner = ActiveHolder.current?.value, owner !== self, owner.window != nil {
                previous = owner
            }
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
                UIView.performWithoutAnimation { web.frame = bounds }
            } else if web.superview !== self {
                adoptIfNeeded()
            }
        }

        /// 让 web 成为这个容器的子视图，并且跟容器一样大
        func adoptIfNeeded() {
            guard window != nil, canAdopt else { return }
            guard bounds.width > 0, bounds.height > 0 else { return }
            ActiveHolder.current = WeakBox(self)
            if web.superview !== self {
                web.removeFromSuperview()
                web.frame = bounds
                addSubview(web)
            } else if web.frame != bounds {
                UIView.performWithoutAnimation { web.frame = bounds }
            }
        }
    }
}

/// **小窗的画面层：一个常驻的 `UIImageView`。**
///
/// 以前是 SwiftUI 的 `Image(uiImage:)` —— 每 2 秒换一张图，SwiftUI 走自己那套
/// 图片重建流程，画面明明没变也跟着重画，观感就是小窗「闪」。
/// 交给 UIKit 后换图只是改一个属性（外面再套 `performWithoutAnimation`），
/// 同一张图同一个实例就不动。**小窗保持显示、视图身份不变期间会一直复用它**；
/// 外层条件 `browser.hasPage && browser.previewShown` 变了它还是会被拆建
private struct ThumbnailCanvas: UIViewRepresentable {
    let image: UIImage?

    func makeUIView(context: Context) -> UIImageView {
        let v = UIImageView()
        v.contentMode = .scaleAspectFill
        v.clipsToBounds = true
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.setContentHuggingPriority(.defaultLow, for: .horizontal)
        v.setContentHuggingPriority(.defaultLow, for: .vertical)
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return v
    }

    func updateUIView(_ v: UIImageView, context: Context) {
        if v.image !== image {
            UIView.performWithoutAnimation { v.image = image }
        }
    }
}

// MARK: - 聊天页右下角的小窗
//
// 照鱼袋 `BrowserThumbnail`：112×140 的盒子、页面快照、点一下摊开浏览器页、
// 长按打开操作面板，关闭预览保留页面。
//
// **自己观察 NearBrowser、自己起快照循环。** 不能让 ChatView 观察 ——
// 那 2 秒一次的 `@Published thumbnail` 会把整张聊天页的 body 每次都重算
// （`rows` 是 O(items) 的计算属性，长会话直接卡成幻灯片）。
// 观察圈缩到这个小视图里，重算的也只有它。
struct BrowserThumbView: View {

    var onTap: () -> Void

    @ObservedObject private var browser = NearBrowser.shared

    /// **停靠位置**（左上角点，屏幕坐标）。nil = 还没拖过 → 默认右下角
    @State private var resting: CGPoint?
    /// 当前手势位移
    @GestureState private var drag: CGSize = .zero
    @State private var still: UIImage?
    @State private var showActions = false
    @State private var openAfterDismiss = false

    /// **固定尺寸**（不再按快照图片比例算）。
    ///
    /// 主人 2026-12-17：小窗拖动会闪动、还会自动弹回原位。
    /// 闪是因为 `size` 每次根据 `thumbnail` 的宽高算 —— 每 2 秒一张新快照，
    /// 宽高比略有不同 → 小窗尺寸跳着变。现在盒子写死 112×140，`scaledToFill` + 裁切
    private static let box = CGSize(width: 112, height: 140)
    /// 默认离右边/下边多远
    private static let edge: CGFloat = 18
    /// 滑出屏幕后露出来的那一点点（pt）
    private static let peep: CGFloat = 20

    var body: some View {
        // 没有页面、或者主人关掉了预览 → 整块不画（不留一个地球占着位置）
        if browser.hasPage && browser.previewShown {
            GeometryReader { geo in
                if browser.folded {
                    Button { if !showActions { browser.folded = false } } label: {
                        Image(systemName: "globe").font(.title2)
                            .foregroundStyle(Palette.ink).glassCircle(48)
                    }
                    .buttonStyle(.plain).accessibilityLabel("展开浏览器小窗")
                    .simultaneousGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                        Haptics.tap()
                        showActions = true
                    })
                    .accessibilityHint("长按查看小窗操作")
                    .accessibilityAction(named: "小窗操作") { showActions = true }
                    .padding(14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                } else {
                    thumb(in: geo.size)
                        .onAppear { still = browser.thumbnail; browser.watchThumbnail(true) }
                        .onChange(of: browser.thumbnail) { image in
                            if drag == .zero { still = image }
                        }
                        .onChange(of: drag == .zero) { released in
                            if released { still = browser.thumbnail }
                        }
                        .onDisappear { browser.watchThumbnail(false) }
                }
            }
            .sheet(isPresented: $showActions, onDismiss: {
                if openAfterDismiss {
                    openAfterDismiss = false
                    if browser.hasPage { onTap() }
                }
            }) {
                VStack(spacing: 14) {
                    Text(browser.title.isEmpty ? "浏览器" : browser.title)
                        .font(.headline).lineLimit(1).truncationMode(.middle)
                    Button { showActions = false; browser.folded = false } label: {
                        Label("展开小窗", systemImage: "rectangle").frame(maxWidth: .infinity).glassCapsule()
                    }
                    Button { openAfterDismiss = true; showActions = false } label: {
                        Label("全屏浏览", systemImage: "arrow.up.left.and.arrow.down.right")
                            .frame(maxWidth: .infinity).glassCapsule()
                    }
                    Button(role: .destructive) { showActions = false; browser.dismissPreview() } label: {
                        Text("关闭小窗").frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
                .padding(.horizontal, 24)
                .presentationDetents([.height(270), .large])
                .presentationDragIndicator(.visible)
            }
        }
    }

    /// 停靠点和全局手势位移分开，避免移动中的局部坐标反过来影响位移。
    private func origin(in box: CGSize, translation: CGSize) -> CGPoint {
        let home = CGPoint(x: box.width - Self.edge - Self.box.width,
                           y: box.height - Self.edge - Self.box.height)
        let point = resting ?? home
        let base = CGPoint(x: min(max(0, point.x), max(0, box.width - Self.box.width)),
                           y: min(max(14, point.y), max(14, box.height - Self.box.height)))
        return CGPoint(x: base.x + translation.width, y: base.y + translation.height)
    }

    @ViewBuilder
    private func thumb(in container: CGSize) -> some View {
        let p = origin(in: container, translation: drag)
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        ZStack(alignment: .topLeading) {
            ZStack {
                Palette.cardSoft
                // 常驻 UIKit 画面层（见 ThumbnailCanvas）：同一身份、同一张图不重画
                ThumbnailCanvas(image: still)
                    .frame(width: Self.box.width, height: Self.box.height)
                if still == nil {
                    Image(systemName: "globe")
                        .font(.system(.title3, weight: .light))
                        .foregroundStyle(Palette.dimFaint)
                }
            }
            .frame(width: Self.box.width, height: Self.box.height)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Palette.hairline.opacity(0.25), lineWidth: 1))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            .contentShape(shape)
            .onTapGesture { Haptics.tap(); onTap() }
            .simultaneousGesture(dragGesture(container: container))
            .contextMenu {
                Button(action: onTap) { Label("全屏浏览", systemImage: "arrow.up.left.and.arrow.down.right") }
                Button { browser.folded = true } label: { Label("收纳为小球", systemImage: "circle") }
                Button(role: .destructive) { browser.dismissPreview() } label: { Label("关闭小窗", systemImage: "xmark") }
            }
            .accessibilityHint("轻点全屏，长按查看小窗操作")
            .offset(x: p.x, y: p.y)
            // 位移和快照都不继承聊天页的隐式动画。
            .transaction { transaction in
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
        .frame(width: container.width, height: container.height, alignment: .topLeading)
        .accessibilityLabel(browser.title.isEmpty ? "浏览器" : "浏览器：" + browser.title)
    }

    private func dragGesture(container: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($drag) { value, state, transaction in
                transaction.animation = nil
                state = value.translation
            }
            .onEnded { v in
                let p = origin(in: container, translation: v.translation)
                let right = p.x >= container.width - Self.peep
                let left = p.x + Self.box.width <= Self.peep
                let bottom = p.y >= container.height - Self.peep

                if right || left || bottom {
                    Haptics.tap()
                    withAnimation(Motion.spring(response: 0.26, dampingFraction: 0.82)) {
                        browser.folded = true
                        resting = nil
                    }
                    return
                }
                // 放哪停哪（夹在屏幕内）
                let nx = min(max(0, p.x), max(0, container.width - Self.box.width))
                let ny = min(max(14, p.y), max(14, container.height - Self.box.height))
                resting = CGPoint(x: nx, y: ny)
            }
    }
}

// Draw above WebKit so page styles, navigation and preview scaling cannot hide the cursor.
private struct StudioPointer: View {
    let sample: BrowserPointerSample?
    let scale: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var target: CGPoint?
    @State private var pressed = false
    @State private var visible = false

    private static let bitmap = [
        "#", "##", "#w#", "#ww#", "#www#", "#wwww#", "#wwwww#",
        "#wwwwww#", "#wwwwwww#", "#wwwwwwww#", "#wwwww#####",
        "#ww#ww#", "#w#.#ww#", "##..#ww#", "#....#ww#", ".....#ww#", "......##"
    ]

    var body: some View {
        GeometryReader { geo in
            if let target {
                let unit = (16.0 / 17) / max(0.01, scale)
                let x = target.x * geo.size.width
                let y = target.y * geo.size.height
                Canvas { context, _ in
                    for (row, line) in Self.bitmap.enumerated() {
                        for (col, pixel) in line.enumerated() where pixel != "." {
                            let rect = CGRect(x: CGFloat(col) * unit, y: CGFloat(row) * unit,
                                              width: unit, height: unit)
                            context.fill(Path(rect), with: .color(pixel == "#" ? StudioPalette.ink :
                                (pressed ? StudioPalette.title : Color.white)), style: FillStyle(antialiased: false))
                        }
                    }
                }
                .frame(width: 11 * unit, height: 17 * unit)
                .scaleEffect(pressed ? 0.72 : 1, anchor: .topLeading)
                .scaleEffect(x: x + 11 * unit > geo.size.width ? -1 : 1,
                             y: y + 17 * unit > geo.size.height ? -1 : 1, anchor: .topLeading)
                .overlay(alignment: .topLeading) {
                    if pressed {
                        Circle().stroke(StudioPalette.edge, lineWidth: unit)
                            .frame(width: 12 * unit, height: 12 * unit)
                            .offset(x: -6 * unit, y: -6 * unit)
                    }
                }
                .offset(x: x, y: y)
                .opacity(visible ? 1 : 0)
            }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
        .task(id: sample?.id) {
            guard let sample else { visible = false; return }
            let age = max(0, Date().timeIntervalSince(sample.time))
            guard age < 4 else { visible = false; return }
            let animate = !reduceMotion && Motion.animEnabled
            let moving = animate && visible && target != sample.point
            pressed = false
            visible = true
            withAnimation(moving ? .linear(duration: 0.14) : nil) { target = sample.point }
            do {
                if moving { try await Task.sleep(nanoseconds: 140_000_000) }
                if sample.pressed && age < 0.2 {
                    pressed = true
                    try await Task.sleep(nanoseconds: 200_000_000)
                    pressed = false
                }
                try await Task.sleep(nanoseconds: UInt64((4 - age) * 1_000_000_000))
                visible = false
            } catch { return }
        }
    }
}

// MARK: - 浏览器页里那块「真页面」
//
// 有页面开着就显示页面；还没打开就只留提示 —— 不摆一个空白 WebView，
// 也不去 `webView()`（那会白建一个实例）。
struct NearBrowserSurface: View {
    var previewScale: CGFloat = 1

    @ObservedObject private var browser = NearBrowser.shared

    var body: some View {
        // 让 `currentWebView` 有得读，同时跟着 title/url 刷新
        if let web = browser.currentWebView, browser.hasPage {
            NearBrowserWebView(web: web)
                .overlay {
                    if VisualTheme.isStudio {
                        StudioPointer(sample: browser.pointerSample, scale: previewScale)
                    }
                }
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
