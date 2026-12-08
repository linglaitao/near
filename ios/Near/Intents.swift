import Foundation
import AppIntents

/// 快捷指令 / Siri / 聚焦。系统层里这一项以前完全没做。
///
/// 只做两件最顺手的：开个新会话、把一段话发给她。
/// `AppShortcutsProvider` 会在 App 第一次启动后自动把这些挂进「快捷指令」App，
/// 不用用户自己拖。
struct NewSessionIntent: AppIntent {
    static var title: LocalizedStringResource = "开个新会话"
    static var description = IntentDescription("把 near 切到一个干净的会话")

    /// App 不在前台就打开它 —— 新会话总得有人看着
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            AppBus.shared.pendingNewSession = true
        }
        return .result()
    }
}

struct AskNearIntent: AppIntent {
    static var title: LocalizedStringResource = "问在呢一句"
    static var description = IntentDescription("把一句话发给在呢，然后打开 App 看回复")

    @Parameter(title: "内容", requestValueDialog: "想问什么？")
    var text: String

    static var openAppWhenRun: Bool = true
    static var parameterSummary: some ParameterSummary {
        Summary("问在呢 \(\.$text)")
    }

    func perform() async throws -> some IntentResult {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return .result() }
        await MainActor.run {
            AppBus.shared.pendingAsk = t
        }
        return .result()
    }
}

struct OpenEngineIntent: AppIntent {
    static var title: LocalizedStringResource = "打开引擎界面"
    static var description = IntentDescription("直接进引擎自己那套界面")
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        await MainActor.run { AppBus.shared.pendingOpenEngine = true }
        return .result()
    }
}

struct NearShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AskNearIntent(),
            phrases: ["问\(.applicationName)一句", "跟\(.applicationName)说话"],
            shortTitle: "问一句",
            systemImageName: "bubble.left"
        )
        AppShortcut(
            intent: NewSessionIntent(),
            phrases: ["给\(.applicationName)开个新会话"],
            shortTitle: "新会话",
            systemImageName: "square.and.pencil"
        )
        AppShortcut(
            intent: OpenEngineIntent(),
            phrases: ["打开\(.applicationName)引擎"],
            shortTitle: "引擎界面",
            systemImageName: "bolt.horizontal.circle"
        )
    }
}

/// 意图和 SwiftUI 之间的一次性信箱。意图跑完，界面自己来取。
/// 走单例而不是通知，是因为意图可能在 App 没起来的时候被调起，
/// 那时候 NotificationCenter 的观察者还不存在
final class AppBus {
    static let shared = AppBus()
    private init() {}

    var pendingNewSession = false
    var pendingAsk: String?
    var pendingOpenEngine = false
    /// 深链进来的目标设置页
    var pendingSettings: String?

    func drain() -> (newSession: Bool, ask: String?, openEngine: Bool, settings: String?) {
        let r = (pendingNewSession, pendingAsk, pendingOpenEngine, pendingSettings)
        pendingNewSession = false
        pendingAsk = nil
        pendingOpenEngine = false
        pendingSettings = nil
        return r
    }
}
