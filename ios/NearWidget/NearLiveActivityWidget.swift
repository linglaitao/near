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
                .widgetURL(destination(context.state))
                .activityBackgroundTint(Color(red: 0.08, green: 0.08, blue: 0.10).opacity(0.86))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        symbol(context.state)
                        Text(context.state.session.isEmpty ? "Near" : context.state.session)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    elapsed(context.state)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(context.state.text).font(.subheadline.weight(.medium)).lineLimit(2)
                        if !isVoice(context.state) {
                            Link(destination: URL(string: "near://tasks")!) {
                                Label("查看任务", systemImage: "checklist").font(.caption)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                symbol(context.state).padding(.leading, 3)
            } compactTrailing: {
                Text(compactLabel(context.state))
                    .font(.system(size: 11, weight: .medium))
                    .padding(.trailing, 4)
            } minimal: {
                symbol(context.state)
            }
            .widgetURL(destination(context.state))
            .keylineTint(tint(context.state.key))
        }
    }

    @ViewBuilder
    private func lockScreen(_ state: NearActivityAttributes.ContentState) -> some View {
        HStack(spacing: 10) {
            symbol(state)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(state.session.isEmpty ? "Near" : state.session) · \(statusLabel(state))")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(state.text)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            elapsed(state)
        }
        .padding(12)
    }

    private func isVoice(_ state: NearActivityAttributes.ContentState) -> Bool {
        ["preparing", "listening", "speaking"].contains(state.phase)
    }

    private func destination(_ state: NearActivityAttributes.ContentState) -> URL? {
        URL(string: isVoice(state) || state.key == "waiting" ? "near://chat" : "near://tasks")
    }

    @ViewBuilder private func elapsed(_ state: NearActivityAttributes.ContentState) -> some View {
        if let start = state.startedAt, state.key == "running" || state.key == "waiting" {
            Text(start, style: .timer).font(.caption.monospacedDigit())
                .multilineTextAlignment(.trailing).frame(width: 66)
        } else {
            Text(statusLabel(state)).font(.caption)
        }
    }

    private func symbol(_ state: NearActivityAttributes.ContentState) -> some View {
        let name: String
        switch (state.key, state.phase) {
        case ("waiting", _): name = "hand.raised.fill"
        case ("fail", _): name = "exclamationmark.triangle.fill"
        case ("idle", _): name = "checkmark.circle"
        case (_, "listening"): name = "waveform"
        case (_, "preparing"): name = "mic"
        case (_, "speaking"): name = "speaker.wave.2.fill"
        case (_, "tool"): name = "wrench.and.screwdriver.fill"
        case (_, "writing"): name = "pencil"
        default: name = "ellipsis.bubble.fill"
        }
        return Image(systemName: name).font(.caption.weight(.bold))
            .foregroundStyle(tint(state.key)).accessibilityLabel(statusLabel(state))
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
        case "waiting": return state.text.contains("回答") ? "待回答" : "待确认"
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
        case "preparing": return "准备录音"
        case "speaking": return "朗读中"
        case "thinking": return "在想"
        case "tool": return "在跑命令"
        case "writing": return "在写"
        default: return "在呢"
        }
    }

    private func phaseShort(_ phase: String) -> String {
        switch phase {
        case "listening": return "听"
        case "preparing": return "准备"
        case "speaking": return "读"
        case "thinking": return "想"
        case "tool": return "跑"
        case "writing": return "写"
        default: return "…"
        }
    }
}
