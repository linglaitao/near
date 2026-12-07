import SwiftUI
import UIKit

/// 全屏跟手：手势装在 window 上，不抢视图的触摸。
/// 之前在 SwiftUI 层用 DragGesture(minimumDistance: 0) 挂在整个页面上，
/// 结果和 ScrollView 抢着识别，列表就划不动了——这个 bug 就是这么来的。
final class GazeTracker: NSObject, UIGestureRecognizerDelegate {

    static let shared = GazeTracker()

    private weak var installedWindow: UIWindow?
    private var pan: UIPanGestureRecognizer?

    var onMove: ((CGPoint) -> Void)?
    var onTap: ((CGPoint) -> Void)?

    func install() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let win = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first else { return }
        guard installedWindow !== win || pan == nil else { return }

        if let old = pan, let oldWin = installedWindow {
            oldWin.removeGestureRecognizer(old)
        }

        let p = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        p.cancelsTouchesInView = false
        p.delaysTouchesBegan = false
        p.delaysTouchesEnded = false
        p.delegate = self
        win.addGestureRecognizer(p)

        let t = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        t.cancelsTouchesInView = false
        t.delegate = self
        win.addGestureRecognizer(t)

        pan = p
        installedWindow = win
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        guard let win = installedWindow else { return }
        onMove?(g.location(in: win))
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        guard let win = installedWindow else { return }
        onTap?(g.location(in: win))
    }

    // 和滚动、点击同时识别，绝不独占
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        false
    }
}
