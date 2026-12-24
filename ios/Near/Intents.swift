import Foundation
import AppIntents
import AVFoundation

// MARK: - 让她成为 Siri 的嘴
//
// 主人原话：「要是能把 siri 替换成自己的 ai 就好了，咱们是不是可以做个快捷方式」
//
// **Siri 本身换不掉**，但能让她变成 Siri 的「脑子和嘴」：
//   说「嘿 Siri，Ask Near」→ 系统把话交给 near →
//   本机引擎跑完 → 把她的原话交回 Siri 念出来
//
// 三条系统通道各管一段：
//   · `AppIntent`            —— 动作能被快捷指令 / Siri / 聚焦 发现
//   · `AppShortcutsProvider` —— 装完第一次启动就自动挂进「快捷指令」，不用手拖
//   · `AssistantIntent`      —— 让 Apple 智能直接选中这条（见文末，还没接）
//
// iOS 26 起 `openAppWhenRun` 已废弃，改用 `supportedModes`。

// MARK: - 问一句，她回一句

/// **主力意图：说一句话，等她的回复，让 Siri 念出来。**
///
/// 为什么要 `ProvidesDialog`：不给的话 Siri 只说「完成」，你还得点开 App 看。
/// 给了就是她真的在 Siri 界面上回话。
struct AskNearIntent: AppIntent {
    static var title: LocalizedStringResource = "Ask Near"
    static var description = IntentDescription("把一句话发给她，等她回完再交回结果")

    @Parameter(title: "内容", requestValueDialog: "想问什么？")
    var text: String

    /// **不跳前台了**（主人 12-23）：引擎虽然是 dlopen 进 App 进程里的，但
    /// `BackgroundKeeper` 的 24 小时静音保活（audio 后台模式）让 App 在后台活着 ——
    /// 只要 App 还活着，意图就能在后台把话递进去、等她把话说完。
    /// （App 被杀了就不行：那时引擎也不在，`AskBridge` 超时返回 nil → 回一句
    /// 「她没回，进 App 看看」。）
    ///
    /// `IntentModes` 是 **iOS 26+** 才有，项目部署目标是 16.0 ——
    /// 不判断直接写会编挂（cannot find type 'IntentModes' in scope）。
    /// 老系统退回 `openAppWhenRun = false`
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }

    static var openAppWhenRun: Bool { false }

    static var parameterSummary: some ParameterSummary {
        Summary("Ask Near \(\.$text)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return .result(dialog: "你说什么？") }

        let reply = await AskBridge.shared.ask(t, timeout: 180)
        guard let reply, !reply.isEmpty else {
            return .result(dialog: "她没回，进 App 看看")
        }
        // **动态字符串必须带 `stringLiteral:` 标签。**
        //
        // 这是编挂过一次的地方：不带标签直接构造会报
        // `missing argument label 'stringLiteral:' in call`。
        // 文档上看着像能省，实际不能
        let line = Self.oneLine(reply)
        return .result(dialog: IntentDialog(stringLiteral: line))
    }

    /// Siri 念不了长篇：折成一行、截到 240 字（系统那边还会再截一次）
    static func oneLine(_ s: String, limit: Int = 240) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count <= limit ? flat : String(flat.prefix(limit)) + "…"
    }
}

// MARK: - 连续语音

/// 先打开聊天页，再由 App 接管麦克风。快捷指令本身不等待每一句的回复。
struct StartContinuousVoiceIntent: AppIntent {
    static var title: LocalizedStringResource = "开始连续语音输入"
    static var description = IntentDescription("打开 near，按停顿逐句发送到快捷指令会话。未指定时使用当前会话。")
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
    static var openAppWhenRun: Bool { true }

    @MainActor
    func perform() async throws -> some IntentResult {
        AppBus.shared.requestVoice(.start)
        return .result()
    }
}

struct StopContinuousVoiceIntent: AppIntent {
    static var title: LocalizedStringResource = "停止连续语音输入"
    static var description = IntentDescription("关闭连续监听，已发送的消息会继续处理。")
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    static var openAppWhenRun: Bool { false }

    @MainActor
    func perform() async throws -> some IntentResult {
        AppBus.shared.requestVoice(.stop)
        return .result()
    }
}

// MARK: - 开个新会话

struct NewSessionIntent: AppIntent {
    static var title: LocalizedStringResource = "开个新会话"
    static var description = IntentDescription("把 near 切到一个干净的会话")
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
    static var openAppWhenRun: Bool { true }

    @MainActor
    func perform() async throws -> some IntentResult {
        AppBus.shared.pendingNewSession = true
        NotificationCenter.default.post(name: .nearAskQueued, object: nil)
        return .result()
    }
}

// MARK: - 直接进引擎界面

struct OpenEngineIntent: AppIntent {
    static var title: LocalizedStringResource = "打开引擎界面"
    static var description = IntentDescription("直接进引擎自己那套界面")
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
    static var openAppWhenRun: Bool { true }

    @MainActor
    func perform() async throws -> some IntentResult {
        AppBus.shared.pendingOpenEngine = true
        NotificationCenter.default.post(name: .nearAskQueued, object: nil)
        return .result()
    }
}

struct OpenTasksIntent: AppIntent {
    static var title: LocalizedStringResource = "查看任务进度"
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }
    static var openAppWhenRun: Bool { true }

    @MainActor
    func perform() async throws -> some IntentResult {
        AppBus.shared.pendingTasks = true
        NotificationCenter.default.post(name: .nearAskQueued, object: nil)
        return .result()
    }
}

// MARK: - 不需要引擎的那种：手电筒

/// 这类意图的意义：**它不碰引擎**，Siri 调起来秒回。
/// 引擎没起来、App 都没起，它也能干 —— 这就是「替换 Siri」里最容易见效的那一档
struct ToggleTorchIntent: AppIntent {
    static var title: LocalizedStringResource = "开关手电筒"
    static var description = IntentDescription("不用打开 App，直接开或关手电")
    /// 不涉及引擎，不用把 App 拉到前台
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    static var openAppWhenRun: Bool { false }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: Self.setTorch(nil))
    }

    static func setTorch(_ requested: Bool?) -> IntentDialog {
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch else {
            return "这台设备没有手电"
        }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            let want = requested ?? (device.torchMode != .on)
            let mode: AVCaptureDevice.TorchMode = want ? .on : .off
            if device.torchMode != mode {
                guard device.isTorchModeSupported(mode), !want || device.isTorchAvailable else {
                    return "手电暂时不可用"
                }
                device.torchMode = mode
            }
            guard device.torchMode == mode else { return "手电状态没有切换，请再试一次" }
            return want ? "开着了" : "关了"
        } catch {
            return "没拧动，进 App 试试"
        }
    }
}

struct TorchOnIntent: AppIntent {
    static var title: LocalizedStringResource = "打开手电筒"
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    static var openAppWhenRun: Bool { false }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: ToggleTorchIntent.setTorch(true))
    }
}

struct TorchOffIntent: AppIntent {
    static var title: LocalizedStringResource = "关闭手电筒"
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    static var openAppWhenRun: Bool { false }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        .result(dialog: ToggleTorchIntent.setTorch(false))
    }
}

// MARK: - 挂进系统

struct NearShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AskNearIntent(),
            phrases: [
                "问\(.applicationName)一句",
                "跟\(.applicationName)说话",
                "问问\(.applicationName)"
            ],
            shortTitle: "问一句",
            systemImageName: "bubble.left"
        )
        AppShortcut(
            intent: StartContinuousVoiceIntent(),
            phrases: ["用\(.applicationName)开始连续语音输入", "和\(.applicationName)连续说话"],
            shortTitle: "开始连续语音输入",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: StopContinuousVoiceIntent(),
            phrases: ["停止\(.applicationName)连续语音输入"],
            shortTitle: "停止连续语音输入",
            systemImageName: "mic.slash.fill"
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
        AppShortcut(
            intent: OpenTasksIntent(),
            phrases: ["查看\(.applicationName)任务进度"],
            shortTitle: "任务进度",
            systemImageName: "checklist"
        )
        AppShortcut(
            intent: TorchOnIntent(),
            phrases: ["用\(.applicationName)开手电"],
            shortTitle: "开手电",
            systemImageName: "flashlight.on.fill"
        )
        AppShortcut(
            intent: TorchOffIntent(),
            phrases: ["用\(.applicationName)关手电"],
            shortTitle: "关手电",
            systemImageName: "flashlight.off.fill"
        )
    }
}

// MARK: - 问一句的往返桥

/// 意图和界面之间要有一次**往返**：意图把话递进去、等界面把她的回复递回来。
///
/// 用 continuation 而不是轮询：轮询要么慢，要么白烧 CPU。
///
/// **三条必须守住的**：
///   ① 只能有一个等待者（`resume` 调用两次会崩）
///   ② 超时必须能自己走 —— Siri 那边等不了太久
///   ③ 超时不抛错，返回 nil —— 抛错的话 Siri 会念一串英文错误码，
///      比什么都没说更糟
extension Notification.Name {
    /// 意图递进来一句话 —— 界面收到就 `drainBus()` 接走（后台也要能接，不必等回前台）
    static let nearAskQueued = Notification.Name("near.askQueued")
}

final class AskBridge: @unchecked Sendable {

    static let shared = AskBridge()

    private let lock = NSLock()
    /// 现在等着的那个 continuation
    private var waiting: CheckedContinuation<String?, Never>?
    /// App 刚起来、界面还没挂上时，意图递过来的那句话先存这儿
    private var queuedQuestion: String?
    /// 超时任务的标识：老超时任务的回调不能掐掉新来的等待
    private var ticket = 0
    private var deadline: Task<Void, Never>?

    private init() {}

    /// 意图这边：把话递出去，等回复（超时返 nil）
    func ask(_ text: String, timeout: TimeInterval) async -> String? {
        return await withCheckedContinuation { cont in
            // 先登记等待者，再发布问题，避免漏掉立即返回的错误。
            lock.lock()
            let old = waiting
            waiting = cont
            queuedQuestion = text
            ticket &+= 1
            let mine = ticket
            let previous = deadline
            deadline = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: UInt64(max(1, timeout) * 1_000_000_000)) }
                catch { return }
                self?.finish(nil, for: mine)
            }
            lock.unlock()
            previous?.cancel()
            old?.resume(returning: nil)

            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .nearAskQueued, object: nil)
            }
        }
    }

    struct Reply {
        let ticket: Int
        let text: String
    }

    func deliver(_ reply: Reply) {
        deliver(reply.text, for: reply.ticket)
    }

    /// 界面这边：她的这一轮说完了，交最后一句出去
    func deliver(_ text: String, for request: Int) {
        finish(text, for: request)
    }

    private func finish(_ text: String?, for request: Int) {
        lock.lock()
        guard request == ticket else { lock.unlock(); return }
        let c = waiting
        let timer = deadline
        waiting = nil
        queuedQuestion = nil
        deadline = nil
        lock.unlock()
        timer?.cancel()
        c?.resume(returning: text)
    }

    /// 界面挂载时取一次：App 刚起来时意图递过来的那句话
    func takeQuestion() -> (text: String, ticket: Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard let text = queuedQuestion else { return nil }
        queuedQuestion = nil
        return (text, ticket)
    }

    func isWaiting(for request: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return ticket == request && waiting != nil
    }
}

// MARK: - 意图和 SwiftUI 之间的一次性信箱
//
// 走单例而不是通知：意图可能在 App 没起来的时候被调起，
// 那时候 NotificationCenter 的观察者还不存在
final class AppBus {
    static let shared = AppBus()
    private init() {}

    var pendingNewSession = false
    var pendingAsk: String?
    var pendingOpenEngine = false
    var pendingTasks = false
    /// 深链进来的目标设置页
    var pendingSettings: String?

    // 冷启动时先记住最后一次操作。Siri 尚未让出前台时，只有停止能立即执行。
    enum VoiceCommand { case start, stop }
    private(set) var pendingVoice: VoiceCommand?

    @MainActor
    func requestVoice(_ command: VoiceCommand) {
        pendingVoice = command
        NotificationCenter.default.post(name: .nearAskQueued, object: nil)
    }

    @MainActor
    func takeVoice(active: Bool) -> VoiceCommand? {
        guard active || pendingVoice == .stop else { return nil }
        defer { pendingVoice = nil }
        return pendingVoice
    }

    @MainActor
    func discardVoiceStart() {
        if pendingVoice == .start { pendingVoice = nil }
    }

    func drain() -> (newSession: Bool, ask: String?, openEngine: Bool, settings: String?, tasks: Bool) {
        let r = (pendingNewSession, pendingAsk, pendingOpenEngine, pendingSettings, pendingTasks)
        pendingTasks = false
        pendingNewSession = false
        pendingAsk = nil
        pendingOpenEngine = false
        pendingSettings = nil
        return r
    }
}
