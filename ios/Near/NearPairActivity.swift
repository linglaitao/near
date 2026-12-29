import ActivityKit
import UIKit

@MainActor
final class NearPairActivity {
    enum Status {
        case waitingForForeground, disabled, unavailable, failed, live, dismissed
    }

    // 重签时扩展可能改名或被移除。以扩展类型为准，不能把隧道当作小组件。
    private static let hasWidget: Bool = {
        guard let folder = Bundle.main.builtInPlugInsURL,
              let plugins = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return false }
        return plugins.contains { url in
            guard let widget = Bundle(url: url),
                  let info = widget.infoDictionary?["NSExtension"] as? [String: Any],
                  info["NSExtensionPointIdentifier"] as? String == "com.apple.widgetkit-extension",
                  let executable = widget.executableURL else { return false }
            return FileManager.default.fileExists(atPath: executable.path)
        }
    }()

    static var availabilityIssue: Status? {
        guard #available(iOS 16.2, *), hasWidget else { return .unavailable }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return .disabled }
        return nil
    }

    private var current: AnyObject?
    private var pendingUpdate: Task<Void, Never>?
    private var report: (@MainActor (Status) -> Void)?
    private var wasActive = false
    private var attempts = 0
    private let clock = ContinuousClock()
    private var retryAt: ContinuousClock.Instant?
    private var phase = "准备中"
    private var pin: String?
    private var expires = Date()

    static func clearOrphans() {
        guard #available(iOS 16.2, *) else { return }
        for activity in Activity<NearPairAttributes>.activities {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    func start(report: @escaping @MainActor (Status) -> Void) {
        self.report = report
        guard #available(iOS 16.2, *) else { report(.unavailable); return }
        expires = Date().addingTimeInterval(60)
        if UIApplication.shared.applicationState != .active {
            NearLog.log("pair", "实时活动等待 Near 回到前台")
            report(.waitingForForeground)
        }
        refresh()
    }

    // 沿用配对轮询。只在首次进入前台、回前台或一次延迟重试时申请，后台只更新。
    func refresh() {
        guard let report, !Task.isCancelled else { return }
        guard #available(iOS 16.2, *) else { return }
        if let activity = current as? Activity<NearPairAttributes> {
            if activity.activityState == .dismissed || activity.activityState == .ended {
                NearLog.log("pair", "实时活动已被收起")
                report(.dismissed)
                end()
            }
            return
        }
        guard UIApplication.shared.applicationState == .active else {
            wasActive = false
            return
        }
        guard !wasActive || (retryAt.map { $0 <= clock.now } ?? false) else { return }
        wasActive = true
        retryAt = nil
        if let issue = Self.availabilityIssue {
            NearLog.log("pair", issue == .disabled ? "实时活动未获授权" : "实时活动扩展不可用")
            report(issue)
            return
        }
        guard attempts < 2 else { return }
        attempts += 1
        let state = NearPairAttributes.ContentState(phase: phase, pin: pin)
        do {
            current = try Activity<NearPairAttributes>.request(
                attributes: NearPairAttributes(),
                content: ActivityContent(state: state, staleDate: expires, relevanceScore: 100),
                pushType: nil)
            NearLog.log("pair", "实时活动已启动，阶段=\(phase) 第\(attempts)次")
            report(.live)
        } catch {
            let failure = error as NSError
            NearLog.log("pair", "实时活动未启动 \(failure.domain) \(failure.code) 第\(attempts)次")
            if attempts == 1 { retryAt = clock.now + .milliseconds(500) }
            report(.failed)
        }
    }

    func update(_ phase: String, pin: String? = nil) {
        guard report != nil else { return }
        // 系统弹窗可能跨过握手甚至出码。补启动时只取本轮最新进度。
        self.phase = phase
        self.pin = pin
        if phase == "等连接" { expires = Date().addingTimeInterval(60) }
        guard #available(iOS 16.2, *), let activity = current as? Activity<NearPairAttributes> else { return }
        let state = NearPairAttributes.ContentState(phase: phase, pin: pin)
        let content = ActivityContent(state: state, staleDate: expires, relevanceScore: 100)
        let previous = pendingUpdate
        previous?.cancel()
        pendingUpdate = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, self?.current === activity else { return }
            await activity.update(content)
        }
    }

    func end() {
        report = nil
        pin = nil
        retryAt = nil
        guard #available(iOS 16.2, *), let activity = current as? Activity<NearPairAttributes> else { return }
        current = nil
        let previous = pendingUpdate
        previous?.cancel()
        pendingUpdate = nil
        Task { [phase] in
            await previous?.value
            let final = NearPairAttributes.ContentState(phase: "已结束", pin: nil)
            await activity.end(ActivityContent(state: final, staleDate: nil), dismissalPolicy: .immediate)
            NearLog.log("pair", "实时活动已结束，阶段=\(phase)")
        }
    }
}
