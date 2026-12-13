import Foundation
import UserNotifications

/// 本地通知。系统层九项里的第一项，之前完全是白的。
///
/// 用途就三个：她说完了、她没弄成、引擎起来了。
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
        // 当场读一次真值：`authorized` 那个缓存可能是启动那会儿的旧值
        let ok = await checkAuthorization()
        guard ok else { return false }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: id,
                                        content: content,
                                        trigger: nil)   // nil = 立刻
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            center.add(req) { err in c.resume(returning: err == nil) }
        }
    }

    /// 她说完了。只有在后台才推，前台有界面看
    func reply(session: String, preview: String) {
        guard !AppVisibility.isForeground else { return }
        let t = preview.replacingOccurrences(of: "\n", with: " ")
        // 没有会话名时拿**应用名**兜底，所以这里跟着 Info.plist 走，
        // 不写死名字 —— 改一次应用名，通知标题自动跟上
        let fallback = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Near"
        Task {
            await post(title: session.isEmpty ? fallback : session,
                       body: String(t.prefix(80)),
                       id: "near.reply.\(session)")
        }
    }

    func failed(_ why: String) {
        guard !AppVisibility.isForeground else { return }
        Task { await post(title: "这轮没弄成", body: String(why.prefix(120)), id: "near.fail") }
    }

    /// 引擎起来了。这个只在值得说的时候说 —— 自动启的那次不吵人
    func engineReady(version: String) {
        guard !AppVisibility.isForeground else { return }
        Task {
            await post(title: "引擎起来了", body: "版本 \(version)，点进去就能用。", id: "near.engine")
        }
    }
}

/// 记一下 App 在不在前台。scenePhase 是 SwiftUI 的，这里是给单例用的
enum AppVisibility {
    /// 默认当后台：只有 RootView 明确报告 active 才改
    static var isForeground = true
}
