import SwiftUI
import WidgetKit

/// near 的桌面小组件 + 灵动岛/锁屏实时活动 —— 整个扩展的入口。
///
/// 这个 target 的部署目标是 16.2（见 `ios/project.yml`），所以 ActivityKit
/// 那几个 API 在这里可以直接写，不用 availability 判断
@main
struct NearWidgetBundle: WidgetBundle {
    var body: some Widget {
        NearStatusWidget()
        NearLiveActivityWidget()
        NearPairWidget()
    }
}
