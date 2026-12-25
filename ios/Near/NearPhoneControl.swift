import Foundation

/// 一张主动请求的截图最多对应一次点击。只在等待这次点击时观察前台。
@MainActor
final class NearPhoneControl {
    static let shared = NearPhoneControl()
    private init() {}

    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private struct Screen: Equatable {
        let app: String
        let width: Double
        let height: Double
    }

    private struct Frame {
        let id: String
        let screen: Screen
        let expires: ContinuousClock.Instant
        var checked: ContinuousClock.Instant

        func valid(at now: ContinuousClock.Instant) -> Bool {
            now < expires && checked.duration(to: now) < .seconds(1)
        }
    }

    private var host: String { ICTRLClient.selectedHost }
    var canChangeHost: Bool { !acting && capture == nil && !uncertain }
    func resetFrame() { invalidate() }
    private let clock = ContinuousClock()
    private var frame: Frame?
    private var monitor: Task<Void, Never>?
    private var capture: Task<String, Error>?
    private var acting = false
    private var uncertain = false
    private let busy = Failure("手机正在执行其他操作，本次未排队。请等结果后再观察屏幕。")
    private let stale = Failure("截图已失效或前台已变化，未点击。请重新调用 phone_screenshot。")

    // 只看 device_info 的前台、点尺寸和锁屏状态。语音波形、聊天内容等画面变化不参与判断。
    private func screen(matching expected: Screen? = nil) async throws -> Screen {
        // 前台 bundle 偶尔缺失或 RPC 短暂超时，只补读一次。已观察到变化时立即拒绝。
        for attempt in 0...1 {
            if attempt > 0 { try await clock.sleep(for: .milliseconds(100)) }
            let info: [String: Any]
            do {
                info = try await ICTRLClient.call(host, method: "device_info", timeout: 2)
            } catch ICTRLClient.ICTRLError.serverUnreachable where attempt == 0 {
                continue
            }
            let system = info["system"] as? [String: Any]
            let locked = system?["screen_locked"] as? Bool
            if locked == true { throw Failure("设备已锁屏。") }
            let app = system?["foreground_app"] as? String
            let width = (info["point_width"] ?? info["screen_width"]) as? Double
            let height = (info["point_height"] ?? info["screen_height"]) as? Double
            if let expected {
                if let app, !app.isEmpty, app != expected.app { throw Failure("前台 App 已切换。") }
                if let width, width != expected.width { throw Failure("屏幕宽度已变化。") }
                if let height, height != expected.height { throw Failure("屏幕高度已变化。") }
            }
            guard locked != nil, let app, !app.isEmpty,
                  let width, let height, width > 0, height > 0 else {
                if attempt == 0 { continue }
                let missing = locked == nil ? "锁屏状态" : ((app ?? "").isEmpty ? "前台 App" : "屏幕尺寸")
                throw Failure("near 手机控制 device_info 未提供有效的\(missing)。")
            }
            return Screen(app: app, width: width, height: height)
        }
        throw Failure("无法读取 near 手机控制 device_info。")
    }

    private func invalidate() {
        monitor?.cancel()
        monitor = nil
        frame = nil
    }

    private func watch(_ screen: Screen, id: String) {
        let start = clock.now
        frame = Frame(id: id, screen: screen, expires: start + .seconds(30), checked: start)
        monitor = Task {
            var next = start + .milliseconds(250)
            while !Task.isCancelled && !acting {
                do { try await clock.sleep(until: next) } catch { return }
                guard !acting, let current = frame, current.id == id else { return }
                next = clock.now + .milliseconds(250)
                // 挂起后恢复也不能沿用旧观察。慢请求不叠加。
                guard current.valid(at: clock.now) else {
                    invalidate()
                    return
                }
                let observed = try? await self.screen(matching: screen)
                guard !Task.isCancelled, frame?.id == id else { return }
                guard observed == screen, current.valid(at: clock.now) else {
                    invalidate()
                    return
                }
                frame?.checked = clock.now
            }
        }
    }

    func screenshot(directory: URL) async throws -> String {
        guard !acting else { throw busy }
        if let capture { return try await capture.value }
        invalidate()
        // 重叠的读请求共享一次 RPC、一次落盘和同一个帧号，不缓存已完成的图片。
        let job = Task<String, Error> {
            defer { self.capture = nil }
            let before: Result<Screen, Error>
            do { before = .success(try await self.screen()) }
            catch { before = .failure(error) }
            let data = try await ICTRLClient.screenshot(self.host, scale: 2)
            let id = UUID().uuidString
            let url = directory.appendingPathComponent("shot-\(id).jpg")
            try await Self.write(data, to: url)
            let result = "截好了：\(url.path)（\(data.count) 字节）"
            let after: Screen
            do {
                after = try await self.screen(matching: before.get())
            } catch {
                return result + "。\(error.localizedDescription) 本图不可用于点击。"
            }
            self.uncertain = false
            self.watch(after, id: id)
            return result + "。前台 \(after.app)，\(after.width) × \(after.height) 点，图片像素坐标除以 2 得点坐标。phone_tap 需传 frame=\(id)，30 秒内限一次。"
        }
        capture = job
        return try await job.value
    }

    private nonisolated static func write(_ data: Data, to url: URL) async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    enum Input {
        case tap(Int, Int, frame: String)
        case launch(String)
    }

    func perform(_ input: Input) async throws -> [String: Any] {
        guard ICTRLClient.hasKey(host) else { throw ICTRLClient.ICTRLError.notPaired }
        guard !acting, capture == nil else { throw busy }
        guard !uncertain else {
            throw Failure("上次动作结果未知，请先用 phone_screenshot 核实，勿直接重试。")
        }
        acting = true
        defer { acting = false }
        switch input {
        case let .tap(x, y, id):
            guard let current = frame, id == current.id else { throw stale }
            guard x >= 0, y >= 0, Double(x) < current.screen.width, Double(y) < current.screen.height else {
                throw Failure("点击坐标超出截图的点坐标范围，未点击。")
            }
            // acting 已挡住后续请求。等在途采样结束，避免取消时丢掉刚发现的切换。
            defer { invalidate() }
            await monitor?.value
            guard frame?.id == id, current.valid(at: clock.now),
                  try await screen(matching: current.screen) == current.screen,
                  current.valid(at: clock.now) else { throw stale }
        case .launch:
            invalidate()
            _ = try await screen()
        }
        try Task.checkCancellation()
        // 发送后即使断线也不补发，必须重新观察才能解除结果未知状态。
        uncertain = true
        do {
            let result: [String: Any]
            switch input {
            case let .tap(x, y, _): result = try await ICTRLClient.tap(host, x: x, y: y)
            case let .launch(bundle): result = try await ICTRLClient.launchApp(host, bundleId: bundle)
            }
            uncertain = false
            return result
        } catch {
            throw Failure("动作未确认，勿重放，请先用 phone_screenshot 核实。\(error.localizedDescription)")
        }
    }
}
