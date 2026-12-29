import SwiftUI

/// 滚动位移探针：判断是往下翻还是往上翻
struct ScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// 「离底部还有多远」的探针（低版本兜底用；iOS 18+ 走 `onScrollGeometryChange`）。
///
/// **别拿顶部的 `ScrollOffsetKey` 当离底距离用** —— 那个是「离顶多远」：
/// 滚到最底下时它最小，判出来的正好是反的（bot 验收点名的那个 bug）。
/// 这里量的是整段消息内容底边到视口底边的距离，0 = 贴底
struct MessageBottomYKey: PreferenceKey {
    static var defaultValue: CGFloat? { nil }
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        if let next = nextValue() { value = next }
    }
}

// 离底距离的两条测量路径合在一个 modifier 里：
//   · iOS 18+ → `onScrollGeometryChange`：contentSize / contentOffset / containerSize
//     都是系统真值（含 contentInsets），滚动时由系统驱动，不依赖视图探针
//   · iOS 16/17 → 没有滚动几何 API，退回 `MessageBottomYKey` 那根探针
// 两条路都把「离底还剩多少 pt」传进来（0 = 贴底）
//
// 第二个参数标记低版本探针。距离本身不代表拖动意图。
struct BottomDistanceObserver: ViewModifier {
    let handle: (CGFloat, Bool) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: CGFloat.self) { g in
                // **离底还剩多少 = 内容底边 − 可见区底边。**
                //
                // 别用 `contentSize + contentInsets − contentOffset − containerSize` 那一套：
                // 本页输入条是 `safeAreaInset` 挂的，各口径对它算不算进 contentInsets 各说各话，
                // 算出来永远多（或少）一个输入条高度 → 按钮常驻不消失（2026-12-21 主人报的）。
                // `visibleRect` 是系统拿 offset/insets/containerSize 现算好的**可见区（内容坐标）**，
                // 直接拿它比最省事：贴底时 visibleRect.maxY == contentSize.height → 0
                max(0, g.contentSize.height - g.visibleRect.maxY)
            } action: { _, distance in
                handle(distance, false)
            }
        } else {
            content.onPreferenceChange(MessageBottomYKey.self) { d in
                if let d { handle(d, true) }
            }
        }
    }
}

// 翻页时由系统保持正在阅读的行可见，不把每次几何变化换成一次 scrollTo。
struct ChatRowTargets: ViewModifier {
    let reading: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 17, *) {
            content.scrollTargetLayout(isEnabled: reading)
        } else { content }
    }
}

struct ChatResizeAnchor: ViewModifier {
    let following: Bool
    @State private var visibleID: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(following ? .bottom : .top, for: .sizeChanges)
                .defaultScrollAnchor(.bottom, for: .alignment)
                .scrollPosition(id: $visibleID)
        } else if #available(iOS 17.0, *) {
            content.defaultScrollAnchor(following ? .bottom : .top)
                .scrollPosition(id: $visibleID)
        } else {
            content
        }
    }
}

/// 手指只接触屏幕（如点击收键盘）不算拖动。
///
/// 为什么要它：离底距离变大有两种来路 ——
///   ① 主人往上翻（该停掉自动跟随）
///   ② 内容变长（流式涨字、代码块展开、图片加载）把底边推远（**不该**停）
/// 只按距离阈值判就把 ② 也当成 ① 了（GPT 复审点出来的）。
/// 这里把系统的滚动阶段翻成三个给 ChatView 用的档：
///   · `.user`  — interacting / decelerating：手在拖或在滑
///   · `.animating` — 程序 `scrollTo` 的动画（「一键到底」正在飞）
///   · `.idle` — 停下来了
enum ScrollDriverPhase {
    case user, animating, idle, other
}

struct ScrollDriverWatcher: ViewModifier {
    let onChange: (ScrollDriverPhase) -> Void
    @GestureState private var dragging = false

    init(onChange: @escaping (ScrollDriverPhase) -> Void) {
        self.onChange = onChange
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollPhaseChange { _, phase in
                switch phase {
                case .interacting, .decelerating: onChange(.user)
                case .animating: onChange(.animating)
                case .idle: onChange(.idle)
                default: onChange(.other)
                }
            }
        } else {
            content
                .simultaneousGesture(DragGesture().updating($dragging) { value, state, _ in
                    state = abs(value.translation.height) > abs(value.translation.width)
                })
                .onChange(of: dragging) { onChange($0 ? .user : .idle) }
        }
    }
}

// 键盘通知只控制输入条的装饰间距，不作为滚动事件。

struct ChatHeaderHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

extension View {
    func measureChatHeader() -> some View {
        background(GeometryReader { size in
            Color.clear.preference(key: ChatHeaderHeight.self, value: size.size.height)
        })
    }
}
