import Foundation

/// 使用当前窗口扣除安全区、底栏和键盘后的尺寸。分屏时设备方向与窗口比例可以相反。
struct PadChatLayout {
    let size: CGSize

    var width: CGFloat { min(1180, max(0, size.width)) }

    // 宽窗给角色留一列，消息至少有 470pt。窄窗和半屏上下排。
    var stageColumn: CGFloat {
        width >= 740 ? min(420, (width * 0.36).rounded()) : 0
    }

    func stageHeight(inColumn: Bool) -> CGFloat {
        if inColumn { return min(stageColumn * 0.85, max(0, size.height - 156)) }
        return min(224, max(0, min(size.height * 0.27, size.height - 300)))
    }

    func bubbleWidth(leading: CGFloat) -> CGFloat {
        let chat = max(0, width - leading)
        // 预留左右内边距和对侧气泡留白。
        return max(1, min(620, chat * 0.86, chat - 60))
    }
}
