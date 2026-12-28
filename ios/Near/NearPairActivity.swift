import ActivityKit
import UIKit

@MainActor
final class NearPairActivity {
    private var publish: ((String, String?) -> Void)?
    private var dismiss: (() -> Void)?

    static func clearOrphans() {
        guard #available(iOS 16.2, *) else { return }
        for activity in Activity<NearPairAttributes>.activities {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    func start() -> Bool {
        guard #available(iOS 16.2, *), UIApplication.shared.applicationState == .active,
              ActivityAuthorizationInfo().areActivitiesEnabled else { return false }
        let state = NearPairAttributes.ContentState(phase: "等连接", pin: nil)
        let expires = Date().addingTimeInterval(60)
        do {
            let activity = try Activity<NearPairAttributes>.request(
                attributes: NearPairAttributes(),
                content: ActivityContent(state: state, staleDate: expires, relevanceScore: 100),
                pushType: nil)
            // 只有握手、出码两次更新。串行提交，避免迟来的“握手中”盖掉配对码。
            var last: Task<Void, Never>?
            publish = { phase, pin in
                let previous = last
                last = Task {
                    await previous?.value
                    guard !Task.isCancelled else { return }
                    let next = NearPairAttributes.ContentState(phase: phase, pin: pin)
                    await activity.update(ActivityContent(state: next, staleDate: expires, relevanceScore: 100))
                }
            }
            dismiss = {
                last?.cancel()
                let previous = last
                Task {
                    await previous?.value
                    let final = NearPairAttributes.ContentState(phase: "已结束", pin: nil)
                    await activity.end(ActivityContent(state: final, staleDate: nil), dismissalPolicy: .immediate)
                }
            }
            return true
        } catch {
            NearLog.log("pair", "实时活动未启动 \((error as NSError).code)")
            return false
        }
    }

    func update(_ phase: String, pin: String? = nil) { publish?(phase, pin) }

    func end() {
        publish = nil
        dismiss?()
        dismiss = nil
    }
}
