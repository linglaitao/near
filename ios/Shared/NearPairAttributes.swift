import ActivityKit
import Foundation

// 独立活动，不和聊天、朗读、连发共用 session 或历史记录。
@available(iOS 16.2, *)
struct NearPairAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let phase: String
        let pin: String?
    }
}
