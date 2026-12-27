import SwiftUI
import WidgetKit
import ActivityKit

/// 同一份状态驱动紧凑岛、展开岛与锁屏。计时由系统推进。
struct NearLiveActivityWidget: Widget {
    private typealias State = NearActivityAttributes.ContentState

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NearActivityAttributes.self) { context in
            HStack(spacing: 12) {
                badge(context.state, compact: false)
                VStack(alignment: .leading, spacing: 4) {
                    Text(name(context.state)).font(.headline).lineLimit(1)
                    Text(detail(context.state)).font(.subheadline).foregroundStyle(.white.opacity(0.8)).lineLimit(2)
                }
                Spacer(minLength: 2)
                progress(context.state, compact: false, stale: context.isStale)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 17).padding(.vertical, 14)
            .widgetURL(destination(context))
            .activityBackgroundTint(Color(red: 0.055, green: 0.065, blue: 0.075).opacity(0.95))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        badge(context.state, compact: false)
                        Text(name(context.state)).font(.headline)
                            .lineLimit(1).truncationMode(.tail).minimumScaleFactor(0.8)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    progress(context.state, compact: false, stale: context.isStale)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(spacing: 10) {
                        Text(detail(context.state))
                            .font(.subheadline.weight(.medium)).lineLimit(2)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right").font(.caption.bold())
                            .foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                    .padding(.horizontal, 5).padding(.vertical, 3)
                }
            } compactLeading: {
                HStack(spacing: 3) {
                    badge(context.state, compact: true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(String(name(context.state).prefix(3))).font(.system(size: 10, weight: .bold))
                        Text(shortPhase(context.state)).font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1).minimumScaleFactor(0.75)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(name(context.state))，\(detail(context.state))")
            } compactTrailing: {
                progress(context.state, compact: true, stale: context.isStale)
            } minimal: {
                badge(context.state, compact: true)
                    .accessibilityLabel("\(name(context.state))，\(detail(context.state))")
            }
            .widgetURL(destination(context))
            .keylineTint(tint(context.state))
        }
    }

    private func destination(_ context: ActivityViewContext<NearActivityAttributes>) -> URL? {
        var url = URLComponents()
        url.scheme = "near"
        url.host = "chat"
        let id = context.state.targetSession ?? context.attributes.sessionId
        if !id.isEmpty && id != "near.continuous.recording" {
            url.queryItems = [URLQueryItem(name: "session", value: id)]
        }
        return url.url
    }

    private func name(_ state: State) -> String { state.session.isEmpty ? "Near" : state.session }

    private func badge(_ state: State, compact: Bool) -> some View {
        let size: CGFloat = compact ? 14 : 32
        return ZStack(alignment: .bottomTrailing) {
            Circle().fill(tint(state).opacity(0.18))
                .overlay {
                    Image(systemName: icon(state)).font(.system(size: compact ? 10 : 16, weight: .semibold))
                        .foregroundStyle(tint(state))
                }
            Circle().fill(tint(state)).frame(width: compact ? 5 : 9, height: compact ? 5 : 9)
                .overlay(Circle().stroke(.black, lineWidth: 1)).offset(x: 1, y: 1)
        }
        .frame(width: size, height: size)
    }

    private func progress(_ state: State, compact: Bool, stale: Bool) -> some View {
        VStack(alignment: .trailing, spacing: compact ? 0 : 2) {
            Group {
                if let start = state.startedAt {
                    if let end = state.endedAt {
                        let seconds = max(0, Int(end.timeIntervalSince(start)))
                        Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
                    } else {
                        Text(start, style: .timer)
                    }
                }
            }
            .font(.system(size: compact ? 11 : 17, weight: .semibold).monospacedDigit())
            .lineLimit(1).minimumScaleFactor(0.65)
            .multilineTextAlignment(.trailing)
            .frame(width: compact ? 40 : 78, alignment: .trailing)
            Text(stale && state.endedAt == nil ? "待更新" : status(state))
                .font(.system(size: compact ? 9 : 12, weight: .medium))
                .lineLimit(1).foregroundStyle(tint(state))
        }
        .accessibilityElement(children: .combine)
    }

    private func status(_ state: State) -> String {
        switch state.key {
        case "fail": return "失败"
        case "idle":
            if state.text.contains("失败") { return "失败" }
            if state.text.contains("受阻") { return "受阻" }
            if state.text.contains("停止") { return "已停止" }
            if state.text.contains("截断") { return "已截断" }
            if state.text.contains("已结束") || state.text.contains("朗读结束") { return "已结束" }
            return "完成"
        case "waiting": return state.phase == "question" ? "待回答" : "待确认"
        default: return "进行中"
        }
    }

    private func detail(_ state: State) -> String {
        if state.phase == "command" { return state.text.replacingOccurrences(of: "执行 ", with: "执行命令 · ") }
        return state.text
    }

    private func shortPhase(_ state: State) -> String {
        if state.key == "idle" || state.key == "fail" { return status(state) }
        switch state.phase {
        case "approval": return "确认"
        case "question": return "回答"
        case "preparing": return "录音"
        case "listening": return "在听"
        case "synthesizing": return "合成"
        case "speaking": return "朗读"
        case "analyzing": return "分析"
        case "command": return "命令"
        case "tool": return "执行"
        case "writing": return "回复"
        default: return "思考"
        }
    }

    private func icon(_ state: State) -> String {
        switch state.key {
        case "waiting": return "hand.raised.fill"
        case "fail": return "exclamationmark.triangle.fill"
        case "idle": return status(state) == "完成" ? "checkmark" : "stop.fill"
        default: break
        }
        switch state.phase {
        case "listening", "preparing": return "mic.fill"
        case "synthesizing", "speaking": return "speaker.wave.2.fill"
        case "command": return "terminal"
        case "tool": return "wrench.and.screwdriver.fill"
        case "writing": return "pencil"
        default: return "ellipsis.bubble.fill"
        }
    }

    private func tint(_ state: State) -> Color {
        switch status(state) {
        case "失败": return .red
        case "进行中", "完成": return .green
        case "已停止", "已结束": return .gray
        default: return .orange
        }
    }
}
