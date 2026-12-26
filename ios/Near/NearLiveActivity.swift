import Foundation
import WidgetKit
import ActivityKit

// 录音的生命周期独立于每一轮问答。结束一轮不能收掉录音指示。
@MainActor
enum VoiceActivity {
    static let id = "near.continuous.recording"
    private static var current: AnyObject?

    private static var inputTask: Task<Void, Never>?

    static func begin(foreground: Bool = false) throws {
        if !foreground {
            guard #available(iOS 18.0, *) else {
                throw NSError(domain: "Near.Voice", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "后台启动录音需要 iOS 18，请先在 near 内开启连续语音。"])
            }
        }
        guard #available(iOS 16.2, *) else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            throw NSError(domain: "Near.Voice", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "请在系统设置中允许 near 显示实时活动，再开启后台录音。"])
        }
        if current != nil { return }
        let state = NearActivityAttributes.ContentState(key: "running", text: "正在准备麦克风",
                                                         phase: "preparing", session: "Near", startedAt: Date())
        let activity = try Activity<NearActivityAttributes>.request(
            attributes: NearActivityAttributes(sessionId: id),
            content: ActivityContent(state: state, staleDate: nil), pushType: nil)
        current = activity
        Task {
            for await state in activity.activityStateUpdates {
                guard current === activity else { return }
                if state == .ended || state == .dismissed {
                    AppStore.shared?.stopContinuousVoice()
                    return
                }
            }
        }
    }

    static func observeInput(_ ear: NearEar, name: String) {
        guard #available(iOS 16.2, *) else { return }
        inputTask?.cancel()
        let recording = ear.recordingID
        inputTask = Task {
            while !Task.isCancelled, ear.recordingID == recording, ear.continuous {
                if ear.capturing && ear.receivedInput {
                    if current == nil, AppVisibility.isForeground { try? begin(foreground: true) }
                    guard let activity = current as? Activity<NearActivityAttributes> else { return }
                    var state = activity.content.state
                    state.session = String(name.prefix(60))
                    state.phase = "listening"
                    state.text = "连续语音 · 说完一句自动发送"
                    await activity.update(ActivityContent(state: state, staleDate: nil))
                    return
                }
                do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            }
        }
    }

    static func playback(_ playing: Bool, recording: UUID) {
        guard #available(iOS 16.2, *), NearEar.shared.recordingID == recording,
              let activity = current as? Activity<NearActivityAttributes> else { return }
        var state = activity.content.state
        state.phase = playing ? "speaking" : "listening"
        state.text = playing ? "正在朗读 · 结束后继续听" : "连续语音 · 说完一句自动发送"
        Task {
            guard current === activity else { return }
            await activity.update(ActivityContent(state: state, staleDate: nil))
        }
    }

    static func end() {
        inputTask?.cancel()
        inputTask = nil
        guard #available(iOS 16.2, *), let activity = current as? Activity<NearActivityAttributes> else { return }
        current = nil
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }
}

/// 灵动岛 / 锁屏实时活动 + 桌面小组件的「App 这一端」。
///
/// 只管两件事：
///   ① 把状态写进 App Group（桌面小组件的 `NearStatusWidget` 读那份）
///   ② 跑起来时挂一条 Live Activity、跑完收掉（`ActivityKit`，iOS 16.2+）
///
/// **不抢引擎的真相**：key / text / phase 都是 `AppStore.applyRunState` 算好的，
/// 这里只搬运，不自己编状态
///
/// GPT 复审 bc7e5c3 提的几条已补（12-21）：
///   · 建活动失败要把 `last` 清掉（不然相同状态永远不再试）+ 20 秒后重试一次
///   · App 重启后把系统里还在的旧活动**接管**回来（同会话）或收掉（别的会话）
///   · 换会话时带真 sessionId 比对 → 变了就收旧的开新的（以前拿 sessionName 比对，换会话看不出来）
///   · App Group 用 `containerURL != nil` 判可用（拿到 UserDefaults 不代表跨进程共享）；
///     只刷小组件那一条 timeline（`reloadTimelines(ofKind:)`）
///   · 加 `staleDate`（10 分钟），状态文案截 60 字
@MainActor
final class NearLiveActivity {

    static let shared = NearLiveActivity()

    /// 跟 Widget 扩展约好的 App Group（见 `NearStatusWidget.swift` 的 nearWidgetSuite）
    static let suite = "group.com.near.app.WQ"
    /// 桌面小组件的 kind（`NearStatusWidget` 的 StaticConfiguration(kind:))
    static let widgetKind = "NearStatusWidget"

    /// **声明成 `AnyObject`**：`Activity<NearActivityAttributes>` 是 16.1 才有的类型，
    /// 这个类本身不能挂 `@available`（调用方按 16.0 部署编译）—— 所以存基类、
    /// 用的时候在 `#available(iOS 16.2, *)` 里转回去
    private var current: AnyObject?
    /// 上一次同步过的五元组 —— 没变就不惊动系统（引擎分片一来就是几十次）
    private var last: (key: String, text: String, phase: String, sid: String, name: String)?
    /// 建活动失败后排重试用的
    private var pendingRetry: (key: String, text: String, phase: String, sid: String, name: String)?
    private var retryTask: Task<Void, Never>?

    private init() {}

    func sync(key: String, text: String, phase: String, sessionId: String, name: String) {
        // 新状态覆盖后台申请失败时留下的快照，避免完成后又重建旧活动。
        retryTask?.cancel()
        retryTask = nil
        pendingRetry = nil
        let text = String(text.prefix(60))
        let name = String(name.prefix(60))
        let sid = String((sessionId.isEmpty ? name : sessionId).prefix(80))
        if let l = last, l.key == key, l.text == text, l.phase == phase, l.sid == sid, l.name == name {
            return
        }
        last = (key, text, phase, sid, name)

        // **App Group 真去查容器在不在**（拿到 UserDefaults 不代表两个进程共享同一个）
        let groupOK = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: Self.suite) != nil
        if groupOK, let d = UserDefaults(suiteName: Self.suite) {
            d.set(key, forKey: "near.widget.key")
            d.set(key == "idle" ? "在呢" : text, forKey: "near.widget.text")
            d.set(name, forKey: "near.widget.session")
            WidgetCenter.shared.reloadTimelines(ofKind: Self.widgetKind)
        }

        guard #available(iOS 16.2, *) else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        // **重启后的旧活动**：先接管（同一个会话的那条），别的一律收掉
        if current == nil {
            for a in Activity<NearActivityAttributes>.activities {
                if a.attributes.sessionId == VoiceActivity.id { continue }
                if current == nil, a.attributes.sessionId == sid {
                    current = a
                } else {
                    Task { await a.end(nil, dismissalPolicy: .immediate) }
                }
            }
        }

        let active = current as? Activity<NearActivityAttributes>
        let start = active?.attributes.sessionId == sid ? active?.content.state.startedAt : nil
        let state = NearActivityAttributes.ContentState(key: key, text: text, phase: phase,
                                                         session: name.isEmpty ? "Near" : name,
                                                         startedAt: start ?? Date())
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(600))
        if key == "running" || key == "waiting" {
            if let a = current as? Activity<NearActivityAttributes> {
                if a.attributes.sessionId == sid {
                    Task { await a.update(content) }
                } else {
                    // **换会话了**：旧活动收掉，按新会话重开
                    current = nil
                    Task { await a.end(nil, dismissalPolicy: .immediate) }
                    request(content: content, sid: sid, state: state)
                }
            } else {
                request(content: content, sid: sid, state: state)
            }
        } else if current != nil {
            // 跑完 / 失败：把活动收掉（系统也会在 8 小时后自己收）
            let a = current as? Activity<NearActivityAttributes>
            current = nil
            let sameSession = a?.attributes.sessionId == sid
            Task {
                if sameSession {
                    await a?.end(content, dismissalPolicy: .after(Date().addingTimeInterval(12)))
                } else {
                    await a?.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
    }

    @available(iOS 16.2, *)
    private func request(content: ActivityContent<NearActivityAttributes.ContentState>,
                         sid: String, state: NearActivityAttributes.ContentState) {
        do {
            current = try Activity.request(
                attributes: NearActivityAttributes(sessionId: sid),
                content: content, pushType: nil)
        } catch {
            // **建失败别当「同步过了」**：清掉 last（下次状态变还能再试），排个 20 秒后的重试
            current = nil
            pendingRetry = last
            last = nil
            scheduleRetry()
        }
    }

    private func scheduleRetry() {
        guard retryTask == nil else { return }
        retryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            guard let self = self else { return }
            self.retryTask = nil
            guard let p = self.pendingRetry else { return }
            self.pendingRetry = nil
            self.sync(key: p.key, text: p.text, phase: p.phase, sessionId: p.sid, name: p.name)
        }
    }
}
