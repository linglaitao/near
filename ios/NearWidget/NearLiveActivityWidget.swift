import SwiftUI
import WidgetKit
import ActivityKit

/// 灵动岛 + 锁屏实时活动：她在跑 / 等你确认的时候挂在岛上。
///
/// 数据全部来自 App 侧的 `NearLiveActivity.sync`（那边是 `AppStore.applyRunState`
/// 算出来的 key / text / phase）—— 这里不自己猜状态
struct NearLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NearActivityAttributes.self) { context in
            lockScreen(context.state)
                .activityBackgroundTint(Color(red: 0.08, green: 0.08, blue: 0.10).opacity(0.86))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Circle().fill(tint(context.state.key)).frame(width: 8, height: 8)
                        Text(context.state.session.isEmpty ? "Near" : context.state.session)
                            .font(.system(size: 13, weight: .semibold))
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(statusLabel(context.state))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(context.state.text)
                        .font(.system(size: 13))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                Circle().fill(tint(context.state.key))
                    .frame(width: 7, height: 7)
                    .padding(.leading, 6)
            } compactTrailing: {
                Text(compactLabel(context.state))
                    .font(.system(size: 11, weight: .medium))
                    .padding(.trailing, 4)
            } minimal: {
                Circle().fill(tint(context.state.key)).frame(width: 8, height: 8)
            }
            .keylineTint(tint(context.state.key))
        }
    }

    @ViewBuilder
    private func lockScreen(_ state: NearActivityAttributes.ContentState) -> some View {
        HStack(spacing: 10) {
            Circle().fill(tint(state.key)).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(state.session.isEmpty ? "Near" : state.session) · \(statusLabel(state))")
                    .font(.system(size: 13, weight: .semibold))
                Text(state.text)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
    }

    private func tint(_ key: String) -> Color {
        switch key {
        case "running": return .green
        case "waiting": return .orange
        case "fail": return .red
        default: return .gray
        }
    }

    private func statusLabel(_ state: NearActivityAttributes.ContentState) -> String {
        switch state.key {
        case "idle": return "结束"
        case "fail": return "失败"
        case "waiting": return "等待"
        default: return phaseText(state.phase)
        }
    }

    private func compactLabel(_ state: NearActivityAttributes.ContentState) -> String {
        if state.key == "waiting" || state.key == "idle" || state.key == "fail" {
            return statusLabel(state)
        }
        if state.text.hasPrefix("第"), let end = state.text.firstIndex(of: "步") {
            return String(state.text[...end])
        }
        return phaseShort(state.phase)
    }

    private func phaseText(_ phase: String) -> String {
        switch phase {
        case "listening": return "在听"
        case "thinking": return "在想"
        case "tool": return "在跑命令"
        case "writing": return "在写"
        default: return "在呢"
        }
    }

    private func phaseShort(_ phase: String) -> String {
        switch phase {
        case "listening": return "听"
        case "thinking": return "想"
        case "tool": return "跑"
        case "writing": return "写"
        default: return "…"
        }
    }
}
