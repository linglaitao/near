import Foundation
import WidgetKit
import ActivityKit
import UIKit

// iPadOS 16.2 已有 ActivityKit 的类型，但 iPad 从 17 起才支持实时活动。
// 旧 iPad 仍可在前台录音和刷新普通小组件。
@MainActor
private var supportsLiveActivities: Bool {
    if #available(iOS 17.0, *) { return true }
    return UIDevice.current.userInterfaceIdiom != .pad
}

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
        guard #available(iOS 16.2, *), supportsLiveActivities else { return }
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
        guard #available(iOS 16.2, *), supportsLiveActivities else { return }
        inputTask?.cancel()
        let recording = ear.recordingID
        inputTask = Task {
            while !Task.isCancelled, ear.recordingID == recording, ear.continuous {
                if ear.capturing && ear.receivedInput {
                    if current == nil, AppVisibility.isForeground { try? begin(foreground: true) }
                    guard let activity = current as? Activity<NearActivityAttributes> else { return }
                    var state = activity.content.state
                    state.session = String(name.prefix(60))
                    state.targetSession = AppStore.shared?.sessionId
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

/// 任务和普通朗读共用一条活动，连续语音的录音指示独立管理。
@MainActor
final class NearLiveActivity {
    static let shared = NearLiveActivity()
    static let suite = "group.com.near.app.WQ"
    static let widgetKind = "NearStatusWidget"

    private struct Snapshot: Equatable {
        let key: String
        let text: String
        let phase: String
        let sid: String
        let name: String
        var active: Bool { key == "running" || key == "waiting" }
    }

    private var engine: Snapshot?
    private var speech: Snapshot?
    private var rendered: Snapshot?
    private var current: AnyObject?
    private var startedAt: Date?
    private var retryTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private var restored = false
    private var dismissed = false

    private init() {}

    func sync(key: String, text: String, phase: String, sessionId: String, name: String) {
        let value = Snapshot(key: key, text: String(text.prefix(60)), phase: phase, sid: sessionId,
                             name: name.isEmpty ? "Near" : String(name.prefix(60)))
        guard engine != value else { return }
        engine = value
        reconcile()
    }

    func reading(_ phase: String?, sessionId: String, name: String) {
        if let phase, !NearEar.shared.continuous {
            speech = Snapshot(key: "running", text: phase == "speaking" ? "正在朗读" : "正在合成语音",
                              phase: phase, sid: speech?.sid ?? sessionId,
                              name: speech?.name ?? (name.isEmpty ? "Near" : String(name.prefix(60))))
        } else {
            guard let previous = speech else { return }
            speech = nil
            if engine == nil {
                engine = Snapshot(key: "idle", text: "朗读结束", phase: "ended", sid: previous.sid, name: previous.name)
            }
        }
        reconcile()
    }

    private func publishWidget(_ value: Snapshot) {
        let suite = NearTunnelTrace.configuredGroup(default: Self.suite)
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: suite) != nil,
              let group = UserDefaults(suiteName: suite) else { return }
        group.set(value.key, forKey: "near.widget.key")
        group.set(value.key == "idle" ? "在呢" : value.text, forKey: "near.widget.text")
        group.set(value.name, forKey: "near.widget.session")
        WidgetCenter.shared.reloadTimelines(ofKind: Self.widgetKind)
    }

    func reconcile() {
        guard let value = engine?.active == true ? engine : (speech ?? engine) else { return }
        let old = rendered
        if old != value {
            publishWidget(value)
            rendered = value
        }
        guard #available(iOS 16.2, *), supportsLiveActivities else { return }
        typealias Live = Activity<NearActivityAttributes>
        if !restored {
            restored = true
            for item in Activity<NearActivityAttributes>.activities where item.attributes.sessionId != VoiceActivity.id {
                let target = item.content.state.targetSession ?? item.attributes.sessionId
                if current == nil, value.active, !value.sid.isEmpty, target == value.sid,
                   item.activityState == .active || item.activityState == .stale {
                    current = item
                    startedAt = item.content.state.startedAt
                } else {
                    Task { await item.end(nil, dismissalPolicy: .immediate) }
                }
            }
        }
        // 新会话最早的一帧可能没有 ID，拿到 ID 后原地更新，后台也能继续。
        let switched = old.map { $0.sid != value.sid && !$0.sid.isEmpty } ?? false
        if switched || !value.active {
            retryTask?.cancel()
            retryTask = nil
            dismissed = false
            if let item = current as? Live {
                let wasReading = old?.phase == "speaking" || old?.phase == "synthesizing"
                let final = NearActivityAttributes.ContentState(
                    key: value.key, text: wasReading ? "朗读结束" : value.text, phase: "ended",
                    session: value.name, startedAt: startedAt, endedAt: Date(), targetSession: value.sid)
                let previous = updateTask
                previous?.cancel()
                updateTask = nil
                current = nil
                Task {
                    await previous?.value
                    if switched {
                        await item.end(nil, dismissalPolicy: .immediate)
                    } else {
                        await item.end(ActivityContent(state: final, staleDate: nil),
                                       dismissalPolicy: .after(Date().addingTimeInterval(12)))
                    }
                }
            }
            startedAt = nil
        }
        guard value.active else { return }
        if startedAt == nil { startedAt = Date() }
        if let item = current as? Live {
            if item.activityState == .dismissed { dismissed = true }
            if item.activityState == .dismissed || item.activityState == .ended { current = nil }
        }
        guard !dismissed, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let state = NearActivityAttributes.ContentState(
            key: value.key, text: value.text, phase: value.phase, session: value.name,
            startedAt: startedAt, targetSession: value.sid)
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(600))
        if let item = current as? Live {
            guard old != value || item.activityState == .stale else { return }
            let previous = updateTask
            previous?.cancel()
            updateTask = Task { [weak self] in
                await previous?.value
                guard !Task.isCancelled, self?.current === item else { return }
                await item.update(content)
            }
            return
        }
        guard UIApplication.shared.applicationState != .background else { return }
        do {
            current = try Activity.request(attributes: NearActivityAttributes(sessionId: value.sid),
                                           content: content, pushType: nil)
            retryTask?.cancel()
            retryTask = nil
        } catch {
            NearLog.log("activity", "实时活动申请失败 \((error as NSError).code)")
            guard retryTask == nil else { return }
            retryTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.retryTask = nil
                self.reconcile()
            }
        }
    }
}
