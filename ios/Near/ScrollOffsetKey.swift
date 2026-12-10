import SwiftUI

/// 滚动位移探针：判断是往下翻还是往上翻
struct ScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// 输入条底边在**屏幕坐标**里的 y —— 用来看它有没有被键盘压住。
///
/// 为什么需要它：`safeAreaInset(edge: .bottom)` 让系统避让，但第三方键盘
/// （百度 / 搜狗那类）带一条候选词工具栏，系统的避让量跟它真正占的高度
/// 对不上，输入条就卡在键盘底下。**光看 `kbHeight` 补不了** ——
/// 不知道系统已经让了多少，补一遍就顶到屏幕外，补少了还是被压着。
/// 量出输入条的真实底边，跟键盘顶边一比，差的才补
struct ComposerBottomKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
