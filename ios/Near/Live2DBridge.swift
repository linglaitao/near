import SwiftUI
import WebKit
import QuartzCore

/// 原生 → Live2D 的轻量通道。
/// 跟手这种每帧都要发的，绝不能走 store 的 @Published，不然整个聊天页会重绘到卡死。
final class Live2DBridge: ObservableObject {

    /// 给 MCP 那层用的全局句柄：AI 要换表情时得找到当前这个实例。
    ///
    /// 不是一个 `static var shared` 直接存实例，是因为这个 bridge 会被建**两次**：
    /// `ChatView` 主界面一次、`CharacterSettingsPage` 的预览一次。单个变量就是
    /// 「谁后建谁赢」—— 设置页一开就把主界面顶掉，设置页一关那个实例被释放，
    /// 句柄跟着变 nil 而且**再也回不到主界面那个**，AI 从此指挥不动角色。
    /// 改成一组弱槽位、取第一个活着的：主界面先注册，天然排在前面。
    private final class Slot {
        weak var bridge: Live2DBridge?
        init(_ b: Live2DBridge) { bridge = b }
    }
    private static var slots: [Slot] = []

    /// 当前挂着的 bridge（先注册的先算）
    static var shared: Live2DBridge? {
        slots.removeAll { $0.bridge == nil }
        return slots.compactMap(\.bridge).first { $0.ready && $0.web != nil } ?? slots.first?.bridge
    }

    weak var web: WKWebView? {
        didSet { if oldValue !== web { ready = false } }
    }
    // 音色预览和聊天可能各有一份角色。只向已就绪的页面发电平，重载时重放最新状态。
    private static var speechScript = "window.dshNear && dshNear.tts(false,null,\(lipSyncEnabled))"
    private static var lipSyncEnabled: Bool {
        UserDefaults.standard.object(forKey: "near.tts.lipSync") as? Bool ?? true
    }
    var ready = false {
        didSet { if ready && !oldValue { send(Self.speechScript) } }
    }

    static func speech(_ playing: Bool, level: Float? = nil) {
        let enabled = lipSyncEnabled
        let amount = level.map { String($0) } ?? "null"
        let script = "window.dshNear && dshNear.tts(\(playing && enabled),\(amount),\(enabled))"
        if speechScript == script { return }
        speechScript = script
        for bridge in slots.compactMap(\.bridge) where bridge.ready && bridge.web != nil {
            bridge.send(script)
        }
    }

    func apply(_ script: String, done: @escaping (Any?) -> Void) {
        Task { @MainActor [weak self] in
            for _ in 0..<80 {
                if let self, self.ready, let view = self.web {
                    view.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { result in
                        switch result {
                        case .success(let value): done(value)
                        case .failure(let error): done(error)
                        }
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            done(nil)
        }
    }
    private var lastSent: CFTimeInterval = 0

    init() { Live2DBridge.slots.append(Slot(self)) }

    deinit { Live2DBridge.slots.removeAll { $0.bridge == nil } }

    /// p 是屏幕坐标（0..width / 0..height），会被换成 0..1000 的归一化值
    func gaze(_ p: CGPoint, in size: CGSize) {
        // **先判线程再动 `lastSent`。** 反过来的话，后台调用会把节流用的
        // 时间戳写脏，之后主线程该跳的帧跳不过去、该发的被吞掉
        guard Thread.isMainThread else { return }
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

    /// 往页面里塞一段 JS。
    ///
    /// **一定在主线程上发。** `WKWebView.evaluateJavaScript` 是「只许主线程」的接口，
    /// 从后台调 WebKit 会直接
    /// `crashDueToApplicationCallingMainThreadOnlyWebKitAPIFromBackgroundThread`
    /// 把整个进程带走 —— 崩溃日志里那一批就是这么死的
    func send(_ js: String) {
        guard let web = web else { return }
        if Thread.isMainThread {
            web.evaluateJavaScript(js, completionHandler: nil)
        } else {
            DispatchQueue.main.async { web.evaluateJavaScript(js, completionHandler: nil) }
        }
    }

    /// 要结果的版本（MCP 那边用）。
    /// `window.dshNear && dshNear.xxx()` 这种写法在 `dshNear` 不存在时是**静默短路**，
    /// 不带回调就分不清「演了」和「什么都没发生」—— 而 AI 会拿这句话当真。
    /// 所以这里把 JS 的返回值（网页侧这几个函数都 `return true/false`）交回调用方；
    /// 网页还没加载好时 result 是 nil，调用方据此如实报错。
    func send(_ js: String, done: @escaping (Any?) -> Void) {
        guard let web = web else { done(nil); return }
        // 统一排到主线程发；WebKit 再保证 completion 回到主线程
        if Thread.isMainThread {
            web.evaluateJavaScript(js) { result, _ in done(result) }
        } else {
            DispatchQueue.main.async {
                web.evaluateJavaScript(js) { result, _ in done(result) }
            }
        }
    }
}
