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
struct BottomDistanceObserver: ViewModifier {
    let handle: (CGFloat) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: CGFloat.self) { g in
                max(0, g.contentSize.height + g.contentInsets.bottom
                       - g.contentOffset.y - g.containerSize.height)
            } action: { _, distance in
                handle(distance)
            }
        } else {
            content.onPreferenceChange(MessageBottomYKey.self) { d in
                if let d { handle(d) }
            }
        }
    }
}

// 这里原来还有一个 `ComposerBottomKey`（输入条底边在屏幕坐标里的 y，
// 用来对付第三方键盘那条候选词工具栏）。**已经删了**：
// 现在的做法改成直接读 `keyboardWillChangeFrame` 的屏幕高 - 键盘顶
// （见 `ChatView` 那条 onReceive），两者是同一件事的两条路，
// 留着一个零引用的 PreferenceKey 只会让下一个人以为还有一条活的路径

