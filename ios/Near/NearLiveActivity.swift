import Foundation
import WidgetKit
import ActivityKit

/// 灵动岛 / 锁屏实时活动 + 桌面小组件的「App 这一端」。
///
/// 只管两件事：
///   ① 把状态写进 App Group（桌面小组件的 `NearStatusWidget` 读那份）
///   ② 跑起来时挂一条 Live Activity、跑完收掉（`ActivityKit`，iOS 16.2+）
///
/// **不抢引擎的真相**：key / text / phase 都是 `AppStore.applyRunState` 算好的，
/// 这里只搬运，不自己编状态
@MainActor
final class NearLiveActivity {

    static let shared = NearLiveActivity()

    /// 跟 Widget 扩展约好的 App Group（见 `NearStatusWidget.swift` 的 nearWidgetSuite）
    static let suite = "group.com.near.app.WQ"

    /// **声明成 `AnyObject`**：`Activity<NearActivityAttributes>` 是 16.1 才有的类型，
    /// 这个类本身不能挂 `@available`（调用方按 16.0 部署编译）—— 所以存基类、
    /// 用的时候在 `#available(iOS 16.2, *)` 里转回去
    private var current: AnyObject?
    /// 上一次同步过的四元组 —— 没变就不惊动系统（引擎分片一来就是几十次）
    private var last: (key: String, text: String, phase: String, session: String)?

    private init() {}

    func sync(key: String, text: String, phase: String, session: String) {
        if let l = last, l.key == key, l.text == text, l.phase == phase, l.session == session {
            return
        }
        last = (key, text, phase, session)

        // 桌面小组件那份。自签把 App Group 剥掉时 suiteName 拿到 nil → 跳过，不崩
        if let d = UserDefaults(suiteName: Self.suite) {
            d.set(key, forKey: "near.widget.key")
            d.set(text, forKey: "near.widget.text")
            d.set(session, forKey: "near.widget.session")
        }
        WidgetCenter.shared.reloadAllTimelines()

        guard #available(iOS 16.2, *) else { return }
        let state = NearActivityAttributes.ContentState(key: key, text: text, phase: phase)
        if key == "running" || key == "waiting" {
            if let a = current as? Activity<NearActivityAttributes> {
                Task { await a.update(ActivityContent(state: state, staleDate: nil)) }
            } else {
                do {
                    current = try Activity.request(
                        attributes: NearActivityAttributes(sessionId: session),
                        content: ActivityContent(state: state, staleDate: nil),
                        pushType: nil)
                } catch {
                    current = nil
                }
            }
        } else if current != nil {
            // 跑完 / 失败：把活动收掉（系统也会在 8 小时后自己收）
            let a = current as? Activity<NearActivityAttributes>
            current = nil
            Task { await a?.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
