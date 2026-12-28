import Foundation

@main
enum TestPadChatLayout {
    static func main() {
        // 用窗口可见尺寸，覆盖 1/3 分屏、浮窗、分栏临界值、横屏和键盘挤压。
        let widths: [CGFloat] = [320, 375, 507, 694, 739, 740, 768, 820, 1024, 1194, 1366, 1600]
        let heights: [CGFloat] = [250, 420, 650, 1024]
        for width in widths {
            for height in heights {
                let layout = PadChatLayout(size: CGSize(width: width, height: height))
                let column = layout.stageColumn
                precondition(layout.width <= min(1180, width))
                if width < 740 {
                    precondition(column == 0)
                } else {
                    precondition(column >= 260 && layout.width - column >= 470)
                }
                let stage = layout.stageHeight(inColumn: column > 0)
                precondition(stage >= 0 && stage < height)
                if height >= 420 { precondition(stage >= 100) }
                for leading in [CGFloat.zero, column] {
                    let bubble = layout.bubbleWidth(leading: leading)
                    precondition(bubble >= 250 && bubble <= 620)
                    precondition(bubble + 60 <= layout.width - leading)
                }
            }
        }
        print("iPad chat layout passed")
    }
}
