import Foundation

/// 一张主动请求的截图最多对应一次点击。只在等待这次点击时观察前台。
@MainActor
final class NearPhoneControl {
    static let shared = NearPhoneControl()
    private init() {}

    private typealias Failure = NearPhoneFailure
    private typealias Screen = NearPhoneScreen
    private var backend: any NearPhoneBackend = NearICTRLBackend()
    private var generation = UUID()

    private struct Frame {
        let id: String
        let screen: Screen
        let expires: ContinuousClock.Instant
        var checked: ContinuousClock.Instant

        func valid(at now: ContinuousClock.Instant) -> Bool {
            now < expires && checked.duration(to: now) < .seconds(1)
        }
    }

    private var idleOnLegacy: Bool { backend is NearICTRLBackend && !acting && capture == nil }
    var canChangeHost: Bool { idleOnLegacy && unconfirmed == nil }
    var canConnectDirect: Bool { idleOnLegacy && unconfirmed != .legacy }

    func resetFrame() {
        generation = UUID()
        capture?.cancel()
        invalidate()
    }

    func useDirect(_ next: any NearPhoneBackend) throws {
        guard canConnectDirect else { throw busy }
        resetFrame()
        backend = next
    }

    func endDirect(_ current: any NearPhoneBackend) {
        guard backend === current else { return }
        resetFrame()
        backend = NearICTRLBackend()
    }

    func reloadHost() {
        guard canChangeHost else { return }
        resetFrame()
        backend = NearICTRLBackend()
    }

    func info() async throws -> [String: Any] {
        guard !acting else { throw busy }
        let token = generation
        let result = try await backend.info()
        guard token == generation, !Task.isCancelled else { throw CancellationError() }
        return result
    }
    private let clock = ContinuousClock()
    private var frame: Frame?
    private var monitor: Task<Void, Never>?
    private var capture: Task<String, Error>?
    private var acting = false
    // 掉线后只允许原后端的有效截图解除动作结果未知，重连本身不算确认。
    private enum Origin { case legacy, direct }
    private var origin: Origin { backend is NearICTRLBackend ? .legacy : .direct }
    private var unconfirmed: Origin?
    private let busy = Failure("手机正在执行其他操作，本次未排队。请等结果后再观察屏幕。")
    private let stale = Failure("截图已失效或前台已变化，未点击。请重新调用 phone_screenshot。")

    private func screen(matching expected: Screen? = nil) async throws -> Screen {
        let token = generation
        let observed = try await backend.screen(matching: expected)
        guard token == generation, !Task.isCancelled else { throw CancellationError() }
        if let expected, expected != observed { throw stale }
        return observed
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
        if let unconfirmed, unconfirmed != origin {
            throw Failure("上次直连动作结果未知，请先重新连接本机并截图核实。")
        }
        if let capture { return try await capture.value }
        invalidate()
        let token = generation
        let source = backend
        // 同时到达的截图共享一次读取、一次落盘和同一帧号。
        let job = Task<String, Error> {
            defer { self.capture = nil }
            let before = try await self.screen()
            guard token == self.generation else { throw CancellationError() }
            let photo = try await source.screenshot(on: before)
            try Task.checkCancellation()
            guard token == self.generation, !photo.bytes.isEmpty else { throw self.stale }
            let id = UUID().uuidString
            let url = directory.appendingPathComponent("shot-\(id).\(photo.format.rawValue)")
            try await Self.write(photo.bytes, to: url)
            let result = "截好了：\(url.path)（\(photo.bytes.count) 字节）"
            let after: Screen
            do {
                try Task.checkCancellation()
                guard token == self.generation else { throw CancellationError() }
                after = try await self.screen(matching: before)
            } catch {
                guard token == self.generation, !Task.isCancelled else { throw CancellationError() }
                return result + "。\(error.localizedDescription) 本图不可用于点击。"
            }
            guard token == self.generation, !Task.isCancelled else { throw CancellationError() }
            self.unconfirmed = nil
            self.watch(after, id: id)
            return result + "。前台 \(after.app)，\(after.width) × \(after.height) 点，图片像素坐标除以 \(after.scale) 得点坐标。phone_tap 需传 frame=\(id)，30 秒内限一次。"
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
        let token = generation
        let source = backend
        let observed: Screen
        guard !acting, capture == nil else { throw busy }
        guard unconfirmed == nil else {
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
            observed = current.screen
        case .launch:
            guard source.supportsLaunch else { throw Failure("本机直连不支持启动其他 App。") }
            invalidate()
            observed = try await screen()
        }
        try Task.checkCancellation()
        guard token == generation else { throw stale }
        // 发送后即使断线也不补发，必须重新观察才能解除结果未知状态。
        unconfirmed = origin
        do {
            let result: [String: Any]
            switch input {
            case let .tap(x, y, _): result = try await source.tap(x: x, y: y, on: observed)
            case let .launch(bundle): result = try await source.launch(bundle)
            }
            guard token == generation, !Task.isCancelled else { throw CancellationError() }
            unconfirmed = nil
            return result
        } catch {
            throw Failure("动作未确认，勿重放，请先用 phone_screenshot 核实。\(error.localizedDescription)")
        }
    }
}
