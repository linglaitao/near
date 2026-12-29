import ActivityKit
import SwiftUI
import WidgetKit

struct NearPairWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NearPairAttributes.self) { context in
            // 锁屏和待机画面不展示配对码。
            HStack(spacing: 12) {
                Image(systemName: "iphone.and.arrow.forward").foregroundStyle(.teal)
                Text("Near 本机配对").font(.headline)
                Spacer()
                Text(context.isStale ? "已过期" : context.state.phase)
            }.padding()
        } dynamicIsland: { context in
            let pin = context.isStale ? nil : context.state.pin
            let phase = context.isStale ? "已过期" : context.state.phase
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("Near 配对", systemImage: "link").foregroundStyle(.mint)
                }
                DynamicIslandExpandedRegion(.trailing) { Text(phase) }
                DynamicIslandExpandedRegion(.bottom) {
                    if let pin {
                        Text(verbatim: pin).font(.system(size: 32, weight: .bold, design: .monospaced))
                            .tracking(4).privacySensitive()
                        Text("仅在刚刚点选的 Near 系统配对窗中输入").font(.caption)
                    } else if phase == "准备中" {
                        Text("请留在 Near，等待配对服务就绪").font(.caption)
                    } else if phase == "等连接" {
                        Text("在「设置 → 开发者模式」点选 Near").font(.caption)
                    }
                }
            } compactLeading: {
                Image(systemName: "link").foregroundStyle(.mint)
            } compactTrailing: {
                Text(verbatim: pin ?? phase)
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .lineLimit(1).minimumScaleFactor(0.75).privacySensitive(pin != nil)
            } minimal: {
                Image(systemName: pin == nil ? "link" : "number").foregroundStyle(.mint)
            }
        }
    }
}
