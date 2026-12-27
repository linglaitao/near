import Foundation

/// 每帧只授权一个手势或一次文本输入，未知结果不重放。
@MainActor
final class NearPhoneControl {
    static let shared = NearPhoneControl()
    private init() {}

    private typealias Failure = NearPhoneFailure
    private typealias Screen = NearPhoneScreen
    private var backend: (any NearPhoneBackend)?
    private func connected() throws -> any NearPhoneBackend {
        guard let backend else { throw Failure("请在设置 → 操控手机中连接本机。已有配对记录可直接连接。") }
        return backend
    }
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

    var canConnectDirect: Bool { backend == nil && !acting && capture == nil }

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
        backend = nil
    }

    func info() async throws -> [String: Any] {
        guard !acting else { throw busy }
        let token = generation
        let result = try await connected().info()
        guard token == generation, !Task.isCancelled else { throw CancellationError() }
        return result
    }
    private let clock = ContinuousClock()
    private var frame: Frame?
    private var monitor: Task<Void, Never>?
    private var capture: Task<String, Error>?
    private var acting = false
    private var unconfirmed = false
    private var sampling = false
    private let busy = Failure("手机正在执行其他操作，本次未排队。请等结果后再观察屏幕。")
    private let stale = Failure("截图已失效或前台已变化，未操作。请重新调用 phone_screenshot。")

    private func screen(matching expected: Screen? = nil, stage: String? = nil) async throws -> Screen {
        let elapsed = stage.map { NearPhoneTimings.shared.start($0) }
        defer { elapsed?() }
        let token = generation
        let observed = try await connected().screen(matching: expected)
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
                self.sampling = true
                let observed = try? await self.screen(matching: screen)
                self.sampling = false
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
        let source = try connected()
        if let capture { return try await capture.value }
        invalidate()
        let token = generation
        // 同时到达的截图共享一次读取、一次落盘和同一帧号。
        let job = Task<String, Error> {
            let elapsed = NearPhoneTimings.shared.start("截图总计")
            defer { elapsed(); self.capture = nil }
            let before = try await self.screen(stage: "截图前核验")
            guard token == self.generation else { throw CancellationError() }
            let photo = try await source.screenshot(on: before)
            try Task.checkCancellation()
            guard token == self.generation, !photo.bytes.isEmpty else { throw self.stale }
            let id = UUID().uuidString
            let url = directory.appendingPathComponent("shot-\(id).\(photo.format.rawValue)")
            let saved = NearPhoneTimings.shared.start("截图写盘")
            do {
                defer { saved() }
                try await Self.write(photo.bytes, to: url)
            }
            let result = "截好了：\(url.path)（\(photo.bytes.count) 字节）"
            let after: Screen
            do {
                try Task.checkCancellation()
                guard token == self.generation else { throw CancellationError() }
                after = try await self.screen(matching: before, stage: "截图后核验")
            } catch {
                guard token == self.generation, !Task.isCancelled else { throw CancellationError() }
                return result + "。\(error.localizedDescription) 本图不可用于点击。"
            }
            guard token == self.generation, !Task.isCancelled else { throw CancellationError() }
            self.unconfirmed = false
            self.watch(after, id: id)
            return result + "。前台 \(after.app)，\(after.width) × \(after.height) 点，图片像素坐标除以 \(after.scale) 得点坐标。点击、长按、滑动或输入需传 frame=\(id)，30 秒内限一次。"
        }
        capture = job
        return try await job.value
    }

    private nonisolated static func write(_ data: Data, to url: URL) async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    func perform(_ input: NearPhoneInput) async throws -> [String: Any] {
        let token = generation
        let source = try connected()
        guard !acting, capture == nil else { throw busy }
        guard !unconfirmed else {
            throw Failure("上次动作结果未知，请先用 phone_screenshot 核实，勿直接重试。")
        }
        guard let current = frame, input.id == current.id else { throw stale }
        try input.validate(current.screen)
        let elapsed = NearPhoneTimings.shared.start(input.label + "总计")
        acting = true
        defer { elapsed(); acting = false }
        // 睡眠中的监视器可立即唤醒，已发出的屏幕检查必须等回执。
        if sampling { await monitor?.value } else { monitor?.cancel() }
        guard frame?.id == current.id, token == generation,
              let latest = frame, latest.valid(at: clock.now) else {
            invalidate()
            throw stale
        }
        invalidate()
        let observed = try await screen(matching: current.screen, stage: "操作前核验")
        try Task.checkCancellation()
        guard token == generation, latest.valid(at: clock.now) else { throw stale }
        unconfirmed = true
        do {
            let result = try await source.send(input, on: observed)
            guard token == generation, !Task.isCancelled else { throw CancellationError() }
            unconfirmed = false
            return result
        } catch {
            throw Failure("动作未确认，勿重放，请先用 phone_screenshot 核实。\(error.localizedDescription)")
        }
    }
}

enum NearPhoneInput: Sendable {
    case tap(Int, Int, frame: String)
    case hold(Int, Int, milliseconds: Int, frame: String)
    case swipe(Int, Int, Int, Int, milliseconds: Int, frame: String)
    case type(String, frame: String)

    var label: String {
        switch self {
        case .tap: return "点击"
        case .hold: return "长按"
        case .swipe: return "滑动"
        case .type: return "输入"
        }
    }

    var id: String {
        switch self {
        case .tap(_, _, let id), .hold(_, _, _, let id), .swipe(_, _, _, _, _, let id), .type(_, let id):
            return id
        }
    }

    func validate(_ screen: NearPhoneScreen) throws {
        func point(_ x: Int, _ y: Int) throws {
            guard x >= 0, y >= 0, Double(x) < screen.width, Double(y) < screen.height else {
                throw NearPhoneFailure("坐标超出截图的点坐标范围。")
            }
        }
        func duration(_ ms: Int) throws {
            guard (80...2000).contains(ms) else { throw NearPhoneFailure("时长须在 80 到 2000 毫秒之间。") }
        }
        switch self {
        case let .tap(x, y, _): try point(x, y)
        case let .hold(x, y, ms, _): try point(x, y); try duration(ms)
        case let .swipe(x, y, u, v, ms, _): try point(x, y); try point(u, v); try duration(ms)
        case .type(let text, _):
            guard !text.isEmpty, text.utf8.count <= 4096,
                  text.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw NearPhoneFailure("仅允许输入 1 到 4096 字节的单行文本。")
            }
        }
    }
}
