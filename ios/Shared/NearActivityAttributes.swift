import Foundation
import ActivityKit

/// 灵动岛 / 锁屏实时活动的数据契约 —— **App 和 Widget 扩展共用这一份**。
///
/// 放在 `ios/Shared/`，`project.yml` 里主 target 和 `NearWidget` 都挂了这份
/// source —— 两边必须同一个类型名，不然 `ActivityConfiguration(for:)`
/// 认不出 App 发的那条活动。
///
/// 部署目标是 16.0，而 ActivityKit 是 16.1 起才有 —— 整个类型挂 availability，
/// 用到它的地方都先 `#available(iOS 16.2, *)`（`ActivityContent` 那套 API 是 16.2）
@available(iOS 16.1, *)
struct NearActivityAttributes: ActivityAttributes {
    /// 首次请求时的会话。新会话拿到引擎 ID 之前可以为空。
    var sessionId: String

    /// 随时间变的那部分 —— `key` 跟 `AppStore.stateKey` 同一口径：
    /// running / waiting / fail（idle 时活动会被收掉）
    struct ContentState: Codable, Hashable {
        var key: String
        /// 状态短句：「引擎在跑…」「等你确认」
        var text: String
        /// 她现在在做哪一段（thinking / tool / writing）—— 引擎说是哪段就哪段
        var phase: String
        /// 会话名（主人 12-21：灵动岛应该显示会话名，不该写死「绫濑桃」）
        var session: String
        /// 交给系统计时，避免每秒从 App 推送一次状态。
        var startedAt: Date? = nil
        var endedAt: Date? = nil
        // attributes 不可变。首轮可能在送出后才拿到真实 ID。
        var targetSession: String? = nil
    }
}
