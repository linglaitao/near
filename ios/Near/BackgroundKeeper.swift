import Foundation
import UIKit

/// 切后台时给自己争取几分钟。
///
/// iOS 在 App 进后台后很快挂起进程，正在写的会话文件、正在跑的引擎状态
/// 都可能卡在半截。`beginBackgroundTask` 是系统唯一给的合法窗口：
/// 一般 30 秒上下，能用来把该落盘的落完、把该收的收干净。
///
/// 这不是"后台保活" —— 想常驻只有音乐/定位/蓝牙那几条路，这个 App 不该走。
final class BackgroundKeeper {

    static let shared = BackgroundKeeper()

    private var taskId: UIBackgroundTaskIdentifier = .invalid
    private var startedAt: Date?

    private init() {}

    func enterBackground() {
        guard taskId == .invalid else { return }
        startedAt = Date()
        taskId = UIApplication.shared.beginBackgroundTask(withName: "near.flush") { [weak self] in
            // 系统要收回了，立刻放手，不然下次直接降权
            self?.finish()
        }
    }

    func enterForeground() {
        finish()
    }

    /// 还剩多少秒。超了就别再写东西了
    var remaining: TimeInterval {
        guard let t = startedAt else { return 0 }
        return max(0, 27 - Date().timeIntervalSince(t))
    }

    private func finish() {
        guard taskId != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskId)
        taskId = .invalid
        startedAt = nil
    }
}
