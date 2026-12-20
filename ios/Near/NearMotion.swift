import Foundation
import CoreMotion
import QuartzCore
import UIKit

/// **陀螺仪联动**（主人 12-21）：手机往哪边歪，她的视线就往哪边偏；晃得狠了她会晕。
///
/// 数据走 `Live2DBridge.send` → `live2d.js` 的 `dshNear.tilt(x,y)` / `dshNear.dizzy(秒)`。
/// **不走 `@Published`**：30fps 写状态会像以前每帧写 @State 那样把整页重绘到卡死
/// （跟 `GazeTracker` / `gaze()` 是同一个道理）。
///
/// GPT 复审（12-21）提的几条都照做了：
///   · 高频 deviceMotion 不进主队列 → 专用串行 OperationQueue，只把「最终两个数」扔回主线程发 JS
///   · 晃 4 下 = **4 个独立峰值**（过 1.2g 记一次、回落到 0.45g 才重新武装、1.5 秒窗口、5 秒冷却）
///     —— 不然 30Hz 下抖 0.13 秒就凑够 4 次，放下手机都能把她晃晕
///   · 倾斜 20Hz 才发一次，变化小于 0.015 不发（静止时不烧 JS 调用）
///   · 进后台自动停采样，回前台接着采（scenePhase 那一层在 RootView，这里听通知兜底）
final class NearMotion: NSObject {

    static let shared = NearMotion()

    private let manager = CMMotionManager()
    /// 串行队列：采样 / 滤波 / 摇晃判定都在这儿跑，状态变量就不会被两边同时写
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "near.motion"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .utility
        return q
    }()

    /// 上一次发 tilt 的时刻（20Hz 节流）
    private var lastSent: CFTimeInterval = 0
    private var lastTX: Double = 0
    private var lastTY: Double = 0

    /// 摇晃的「过了高峰、等回落」门闩 + 窗口里攒了几个独立峰
    private var peakArmed = true
    private var peakHits = 0
    private var peakWindowStart: CFTimeInterval = 0
    /// 页面还想不想让它开着（onAppear 开 / onDisappear 关）—— 回前台时靠它决定要不要重新采样
    private var wanted = false
    private var observersInstalled = false

    private override init() { super.init() }

    /// 聊天页出现时开：真机才有陀螺仪，模拟器/不可用时静默什么都不做。
    func start() {
        installObserversIfNeeded()
        wanted = true
        resume()
    }

    /// 离开聊天页就停 —— 一直读传感器白耗电。
    func stop() {
        wanted = false
        pause()
    }

    private func resume() {
        guard wanted, manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 30.0
        manager.startDeviceMotionUpdates(to: queue) { [weak self] m, _ in
            guard let self = self, let m = m, self.wanted else { return }
            self.handle(m)
        }
    }

    private func pause() {
        manager.stopDeviceMotionUpdates()
        peakHits = 0
        peakArmed = true
    }

    /// 后台停、回前台接着采（只装一次）
    private func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(willResign), name: UIApplication.willResignActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(didBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    @objc private func willResign() { pause() }
    @objc private func didBecomeActive() { resume() }

    private func handle(_ m: CMDeviceMotion) {
        let now = CACurrentMediaTime()

        // 开关在「设置 → 角色 → 陀螺仪联动」（near.gyroOn，默认开）
        let d = UserDefaults.standard
        if d.object(forKey: "near.gyroOn") != nil, !d.bool(forKey: "near.gyroOn") { return }

        // **倾角**：重力向量在屏幕 x（左右）/ y（上下）上各剩多少。
        // 竖着拿时 gravity ≈ (0, -1, 0)：往右歪 x 变正；往后仰 y 往 0 靠
        let tx = max(-1, min(1, m.gravity.x * 2.6))
        let ty = max(-1, min(1, (m.gravity.y + 1) * 2.2))
        if now - lastSent >= 0.033,                      // 30Hz（20Hz 那版主人说「不像实时的」）
           abs(tx - lastTX) > 0.006 || abs(ty - lastTY) > 0.006 {   // 死区也收小
            lastSent = now
            lastTX = tx
            lastTY = ty
            // Live2DBridge.send 自己会跳到主线程（evaluateJavaScript 只许主线程）
            Live2DBridge.shared?.send(
                String(format: "window.dshNear && dshNear.tilt(%.3f,%.3f)", tx, ty))
        }

        // **摇晃：独立峰值检测。** 过 1.2g 记一个峰、降到 0.45g 以下才重新武装；
        // 1.5 秒窗口里攒够 4 个峰才算「主人真在晃」→ 晕 3 秒，冷却 5 秒
        let a = m.userAcceleration
        let mag = sqrt(a.x * a.x + a.y * a.y + a.z * a.z)
        if mag > 1.2 {
            if peakArmed {
                peakArmed = false
                if now - peakWindowStart > 1.5 { peakWindowStart = now; peakHits = 0 }
                peakHits += 1
            }
        } else if mag < 0.45 {
            peakArmed = true
        }
        if peakHits >= 4, now - peakWindowStart <= 1.5, now >= nextDizzyAt {
            nextDizzyAt = now + 5.0
            peakHits = 0
            Live2DBridge.shared?.send("window.dshNear && dshNear.dizzy(3.0)")
        }
    }

    /// 下一次允许触发晕的时刻（冷却 5 秒）
    private var nextDizzyAt: CFTimeInterval = 0
}
