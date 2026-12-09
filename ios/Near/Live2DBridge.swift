import SwiftUI
import WebKit
import QuartzCore

/// 原生 → Live2D 的轻量通道。
/// 跟手这种每帧都要发的，绝不能走 store 的 @Published，不然整个聊天页会重绘到卡死。
final class Live2DBridge: ObservableObject {

    weak var web: WKWebView?
    private var lastSent: CFTimeInterval = 0

    /// p 是屏幕坐标（0..width / 0..height），会被换成 0..1000 的归一化值
    func gaze(_ p: CGPoint, in size: CGSize) {
        let now = CACurrentMediaTime()
        // 60 帧一帧一次。原来卡在 0.03（约 33 帧），手指快一点就一顿一顿的
        guard now - lastSent > 0.016 else { return }
        lastSent = now
        guard let web = web else { return }

        let w = max(1, size.width)
        let h = max(1, size.height)
        let x = Int(max(0, min(1000, p.x / w * 1000)))
        let y = Int(max(0, min(1000, p.y / h * 1000)))
        web.evaluateJavaScript("window.dshNear && dshNear.gaze(\(x),\(y))", completionHandler: nil)
    }

    func send(_ js: String) {
        web?.evaluateJavaScript(js, completionHandler: nil)
    }
}
