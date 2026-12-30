import SwiftUI
import WidgetKit
import UIKit

/// 桌面小组件读的那把钥匙（App Group）。
///
/// 和主应用读取相同的 NearTunnelGroup，旧配置回退到原有默认组。自签时如果描述文件里
/// 没勾 App Group，`UserDefaults(suiteName:)` 会返回 nil → 小组件显示占位文案，
/// 不崩；那条「没数据」本身就是没勾 group 的信号
private let nearWidgetSuite = NearTunnelTrace.configuredGroup(default: "group.com.near.app.WQ")

struct NearWidgetEntry: TimelineEntry {
    let date: Date
    let key: String
    let text: String
    let session: String
}

struct NearWidgetProvider: TimelineProvider {

    func placeholder(in context: Context) -> NearWidgetEntry {
        NearWidgetEntry(date: Date(), key: "running", text: "引擎在跑…", session: "near")
    }

    func getSnapshot(in context: Context, completion: @escaping (NearWidgetEntry) -> Void) {
        completion(current())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NearWidgetEntry>) -> Void) {
        // 没有推送、也没有远程刷新 —— 15 分钟让系统重新拉一次
        let e = current()
        completion(Timeline(entries: [e], policy: .after(Date().addingTimeInterval(15 * 60))))
    }

    private func current() -> NearWidgetEntry {
        // **App Group 真去查容器在不在**（GPT 复审：拿到 UserDefaults 不代表两进程共享同一个）
        let groupOK = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: nearWidgetSuite) != nil
        guard groupOK, let d = UserDefaults(suiteName: nearWidgetSuite) else {
            return NearWidgetEntry(date: Date(), key: "fail",
                                   text: "共享数据不可用（App Group 没开）", session: "near")
        }
        return NearWidgetEntry(
            date: Date(),
            key: d.string(forKey: "near.widget.key") ?? "idle",
            text: d.string(forKey: "near.widget.text") ?? "还没对话",
            session: d.string(forKey: "near.widget.session") ?? "near"
        )
    }
}

struct NearStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "NearStatusWidget", provider: NearWidgetProvider()) { entry in
            NearStatusWidgetView(entry: entry)
        }
        .configurationDisplayName("她的近况")
        .description("她现在在干嘛、最近一句状态（数据来自 App 写进 App Group 的那份）")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct NearStatusWidgetView: View {
    let entry: NearWidgetEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 8, height: 8)
                Text("绫濑桃").font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
            }
            Text(entry.text)
                .font(.system(size: 15, weight: .medium))
                .lineLimit(2)
            Spacer(minLength: 0)
            Text(entry.session)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // 动态系统底色（浅色白 / 深色黑）—— 之前写死浅色，深色模式下字是浅色贴浅底
        .nearWidgetBackground(Color(UIColor.systemBackground))
    }

    private var tint: Color {
        switch entry.key {
        case "running": return .green
        case "waiting": return .orange
        case "fail": return .red
        default: return .gray
        }
    }
}

private extension View {
    /// iOS 17 起小组件必须用 `containerBackground` 铺底（不然系统会画一片红）
    @ViewBuilder
    func nearWidgetBackground(_ color: Color) -> some View {
        if #available(iOS 17.0, *) {
            containerBackground(for: .widget) { color }
        } else {
            background(color)
        }
    }
}
