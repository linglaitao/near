import Foundation
import CoreMotion
import QuartzCore

/// **陀螺仪联动**（主人 12-21）：手机往哪边歪，她的视线就往哪边偏；晃得狠了她会晕。
///
/// 数据走 `Live2DBridge.send` → `live2d.js` 的 `dshNear.tilt(x,y)` / `dshNear.dizzy(秒)`。
/// **不走 `@Published`**：30fps 写状态会像以前每帧写 @State 那样把整页重绘到卡死
/// （跟 `GazeTracker` / `gaze()` 是同一个道理）。
final class NearMotion {

    static let shared = NearMotion()

    private let manager = CMMotionManager()
    /// 上一次发 tilt 的时刻（30fps 节流）
    private var lastSent: CFTimeInterval = 0
    /// 连续「晃」的计数：攒够 4 次才判晕，抖一下就晕太容易误触
    private var shakeHits = 0
    /// 晕到什么时候（这之前不再重复触发）
    private var dizzyUntil: CFTimeInterval = 0

    private init() {}

    /// 聊天页出现时开：真机才有陀螺仪，模拟器/不可用时静默什么都不做。
    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 30.0
        // 回主队列：Live2DBridge.send 里 evaluateJavaScript 只许在主线程碰
        manager.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
            guard let self = self, let m = m else { return }
            self.handle(m)
        }
    }

    /// 离开聊天页就停 —— 后台一直读传感器白耗电（也会被系统统计成异常耗电）。
    func stop() {
        manager.stopDeviceMotionUpdates()
        shakeHits = 0
    }

    private func handle(_ m: CMDeviceMotion) {
        let now = CACurrentMediaTime()

        // **倾角**：重力向量在屏幕 x（左右）/ y（上下）上各剩多少。
        // 竖着拿时 gravity ≈ (0, -1, 0)：往右歪 x 变正；往后仰 y 往 0 靠
        let tx = max(-1, min(1, m.gravity.x * 2.6))
        let ty = max(-1, min(1, (m.gravity.y + 1) * 2.2))
        if now - lastSent >= 0.033 {
            lastSent = now
            Live2DBridge.shared?.send(
                String(format: "window.dshNear && dshNear.tilt(%.3f,%.3f)", tx, ty))
        }

        // **摇晃**：去掉重力后的加速度（userAcceleration）—— 够大就是主人在晃手机
        let a = m.userAcceleration
        let mag = sqrt(a.x * a.x + a.y * a.y + a.z * a.z)
        if mag > 1.15 { shakeHits += 1 }
        else if shakeHits > 0 { shakeHits -= 1 }
        if shakeHits >= 4, now > dizzyUntil {
            dizzyUntil = now + 3.2
            shakeHits = 0
            Live2DBridge.shared?.send("window.dshNear && dshNear.dizzy(3.0)")
        }
    }
}
