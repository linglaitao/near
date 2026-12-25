import SwiftUI
import UIKit

/// 全屏跟手：手势装在 window 上，不抢视图的触摸。
/// 之前在 SwiftUI 层用 DragGesture(minimumDistance: 0) 挂在整个页面上，
/// 结果和 ScrollView 抢着识别，列表就划不动了——这个 bug 就是这么来的。
final class GazeTracker: NSObject, UIGestureRecognizerDelegate {

    static let shared = GazeTracker()

    private weak var installedWindow: UIWindow?
    private var pan: UIPanGestureRecognizer?
    private var tap: UITapGestureRecognizer?
    private var retries = 0
    private var installGeneration = 0

    /// 找当前真正在用的那个窗口。
    /// `connectedScenes.first` 在多 scene 或者刚启动那一刻经常不是前台的，
    /// 所以要挑 activationState == .foregroundActive 的那个
    private func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard let windows = active?.windows else { return nil }
        return windows.first { $0.isKeyWindow } ?? windows.first
    }

    var onMove: ((CGPoint) -> Void)?
    var onTap: ((CGPoint) -> Void)?

    /// 聊天页离开时把两条手势和闭包一起摘掉。
    /// 以前只摘了 pan，tap 一直留在 window 上：换页面后点哪儿都还会
    /// 往 Live2D 发一条 pat，而且闭包强钉着 ChatView 的 bridge 和 store
    func uninstall() {
        installGeneration &+= 1
        retries = 0
        if let p = pan, let w = installedWindow { w.removeGestureRecognizer(p) }
        if let t = tap, let w = installedWindow { w.removeGestureRecognizer(t) }
        pan = nil
        tap = nil
        installedWindow = nil
        onMove = nil
        onTap = nil
    }

    func install() {
        guard let win = keyWindow() else {
            // onAppear 那一刻窗口可能还没就位（connectedScenes 里还没前台 scene）。
            // 以前这里直接 return 就再也不装了 —— 表现就是「跟手一条都发不出去」，
            // 而且因为没有任何报错，看着像手势装好了其实压根没有
            if retries < 6 {
                retries += 1
                let generation = installGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    guard let self, self.installGeneration == generation else { return }
                    self.install()
                }
            }
            return
        }
        retries = 0
        guard installedWindow !== win || pan == nil else { return }

        if let old = pan, let oldWin = installedWindow {
            oldWin.removeGestureRecognizer(old)
        }
        if let old = tap, let oldWin = installedWindow {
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
        tap = t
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
