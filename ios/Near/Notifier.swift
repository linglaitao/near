import Foundation
import UserNotifications

/// 本地通知。系统层九项里的第一项，之前完全是白的。
///
/// 包括任务进度、语音回执和引擎状态。
/// 都只在 App 不在前台的时候发 —— 人在看着屏幕，弹通知是打扰。
final class Notifier {

    static let shared = Notifier()

    private let center = UNUserNotificationCenter.current()
    private var authorized = false
    private init() {}

    /// 启动时问一次。问过就不再问（系统一辈子只弹一次）
    func requestAuthorization() {
        center.getNotificationSettings { [weak self] s in
            guard let self = self else { return }
            if s.authorizationStatus == .notDetermined {
                self.center.requestAuthorization(options: [.alert, .sound, .badge]) { ok, _ in
                    self.authorized = ok
                }
            } else {
                self.authorized = (s.authorizationStatus == .authorized
                                   || s.authorizationStatus == .provisional)
            }
        }
    }

    /// 设置页点「去申请」时用：**等系统真的给了答案再返回**，
    /// 好让调用方立刻重读状态。启动那次是 fire-and-forget，这次不是
    func requestAuthorizationNow() async {
        let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                c.resume(returning: granted)
            }
        }
        authorized = ok
    }

    /// 异步查当前授权状态。设置页要读，所以单独开一个口子 ——
    /// `getNotificationSettings` 没法同步等，只能 await
    func checkAuthorization() async -> Bool {
        let ok: Bool = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            center.getNotificationSettings { s in
                c.resume(returning: s.authorizationStatus == .authorized
                                    || s.authorizationStatus == .provisional)
            }
        }
        authorized = ok
        return ok
    }

    /// 走一遍。**返回到底发没发出去**，别让调用方猜。
    ///
    /// 以前是 `guard authorized else { return }` —— 而 `authorized` 是启动时
    /// `requestAuthorization()` 那个 fire-and-forget 的结果，冷启动后极短
    /// 窗口内它还是 `false`。那时候通知静默不发，`notify` 工具却照回
    /// 「交给系统了」，模型于是很确定地告诉主人「设好了」，手机一声没响。
    ///
    /// 现在把它拆成两件事：`authorized` 只知道「上次查到的状态」，
    /// 真要发就当场查一次（`checkAuthorization()` 有缓存效果，不贵）
    @discardableResult
    func post(title: String, body: String, id: String = UUID().uuidString) async -> Bool {
        await schedule(title: title, body: body, id: id, silent: false)
    }

    private func schedule(title: String, body: String, id: String, silent: Bool) async -> Bool {
        // 当场读一次真值：`authorized` 那个缓存可能是启动那会儿的旧值
        let ok = await checkAuthorization()
        guard ok else { return false }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if !silent { content.sound = .default }
        let req = UNNotificationRequest(identifier: id,
                                        content: content,
                                        trigger: nil)   // nil = 立刻
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            center.add(req) { err in c.resume(returning: err == nil) }
        }
    }

    /// 每句话独立保留。不放提示音，避免连发麦克风收到自己的通知。
    func voice(_ status: String, text: String) {
        guard !AppVisibility.isForeground, NearNotifyPrefs.allows(NearNotifyPrefs.voiceKey) else { return }
        let preview = text.replacingOccurrences(of: "\n", with: " ").prefix(64)
        Task {
            let ok = await schedule(title: "连续语音", body: "\(status)：\(preview)",
                                    id: "near.voice.\(UUID().uuidString)", silent: true)
            if !ok { NearLog.log("asr", "语音回执未送达，请检查系统通知权限") }
        }
    }

    /// 她说完了。只有在后台才推，前台有界面看
    func reply(session: String, preview: String, id: UUID) {
        guard !AppVisibility.isForeground else { return }
        // 总开关 / 分类开关关着就别发（`设置 → 通用 → 通知` 那四行）
        guard NearNotifyPrefs.allows(NearNotifyPrefs.doneKey) else { return }
        let t = preview.replacingOccurrences(of: "\n", with: " ")
        // 没有会话名时拿**应用名**兜底，所以这里跟着 Info.plist 走，
        // 不写死名字 —— 改一次应用名，通知标题自动跟上
        let fallback = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Near"
        Task {
            let ok = await post(title: session.isEmpty ? fallback : session,
                                body: String(t.prefix(80)),
                                id: "near.reply.\(id.uuidString)")
            if !ok { NearLog.log("notify", "回复通知提交失败，请检查系统通知授权") }
        }
    }

    func failed(_ why: String) {
        guard !AppVisibility.isForeground else { return }
        guard NearNotifyPrefs.allows(NearNotifyPrefs.failKey) else { return }
        Task { await post(title: "这轮没弄成", body: String(why.prefix(120)), id: "near.fail") }
    }

    /// 引擎起来了。这个只在值得说的时候说 —— 自动启的那次不吵人
    func engineReady(version: String) {
        guard !AppVisibility.isForeground else { return }
        Task {
            await post(title: "引擎起来了", body: "版本 \(version)，点进去就能用。", id: "near.engine")
        }
    }

    /// **要主人点头才能往下走。** 审批卡（想跑命令 / 改文件）——
    /// 人不看着屏幕的时候，那一步就卡在那儿，一轮对话停住。
    ///
    /// 跟「说完了」是两回事：说完了可以不催，**卡住了必须叫人**
    func needsApproval(tool: String?, reason: String?) {
        guard !AppVisibility.isForeground else { return }
        guard NearNotifyPrefs.allows(NearNotifyPrefs.approvalKey) else { return }
        var bits: [String] = []
        if let tool, !tool.isEmpty { bits.append("她要跑「\(tool)」") }
        else { bits.append("她要你确认一下") }
        if let reason, !reason.isEmpty {
            bits.append(String(reason.prefix(60)))
        }
        bits.append("点进来放行")
        Task {
            await post(title: "等你确认", body: bits.joined(separator: " · "),
                       id: "near.approval")
        }
    }

    /// **她有个问题要问你。** 提问卡（选项 / 填字）——
    /// 同样是「卡住了必须叫人」，可它跟审批是两个入口（`userQuestion`），
    /// id 也要分开 —— 同一个 id 会互相顶掉
    func hasQuestion(text: String) {
        guard !AppVisibility.isForeground else { return }
        guard NearNotifyPrefs.allows(NearNotifyPrefs.questionKey) else { return }
        Task {
            await post(title: "问你一句", body: String(text.prefix(90)),
                       id: "near.question")
        }
    }
}

/// 记一下 App 在不在前台。scenePhase 是 SwiftUI 的，这里是给单例用的
enum AppVisibility {
    /// 默认当后台：只有 RootView 明确报告 active 才改
    static var isForeground = false
}

// MARK: - 通知的开关

/// 设置 → 通用 → 通知中的分类开关。
///
/// **默认全开**：以前这四类是无条件发的，主人没说话就不该改他的行为。
/// 存在 UserDefaults（App 偏好，不是引擎值）。
///
/// 为什么单独一个 enum 而不是塞进 `AppStore.toggles`：`Notifier` 是
/// 非隔离的（`Task` 里调），读不了 `@Published` 的字典 —— 那边读
/// 会撞并发。UserDefaults 本身线程安全，从这里读最省事
enum NearNotifyPrefs {

    /// 跟 SettingsData.notifyPage 的 toggle key 对上
    static let masterKey = "notify.master"
    static let voiceKey = "notify.voice"
    static let doneKey = "notify.done"
    static let failKey = "notify.fail"
    static let approvalKey = "notify.approval"
    static let questionKey = "notify.question"

    static func isOn(_ key: String) -> Bool {
        // 没写过 = 默认开（`object(forKey:)` 为 nil 说明没设置过）
        let d = UserDefaults.standard
        if d.object(forKey: "near." + key) == nil { return true }
        return d.bool(forKey: "near." + key)
    }

    /// 总开关 + 分类开关都开着才算开
    static func allows(_ categoryKey: String) -> Bool {
        guard isOn(masterKey) else { return false }
        return isOn(categoryKey)
    }

    /// 写一个（`AppStore` 的 toggle binding 会调）
    static func set(_ key: String, _ on: Bool) {
        UserDefaults.standard.set(on, forKey: "near." + key)
    }
}
