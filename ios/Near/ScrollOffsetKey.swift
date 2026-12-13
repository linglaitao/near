import SwiftUI

/// 滚动位移探针：判断是往下翻还是往上翻
struct ScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// 这里原来还有一个 `ComposerBottomKey`（输入条底边在屏幕坐标里的 y，
// 用来对付第三方键盘那条候选词工具栏）。**已经删了**：
// 现在的做法改成直接读 `keyboardWillChangeFrame` 的屏幕高 - 键盘顶
// （见 `ChatView` 那条 onReceive），两者是同一件事的两条路，
// 留着一个零引用的 PreferenceKey 只会让下一个人以为还有一条活的路径

