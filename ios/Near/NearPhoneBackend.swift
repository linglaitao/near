import Foundation

struct NearPhoneFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct NearPhoneScreen: Equatable {
    let app: String
    let width: Double
    let height: Double
    let scale: Double
    let display: String
    let turn: Int
}

struct NearPhonePhoto {
    enum Format: String { case jpg, png }
    let bytes: Data
    let format: Format
}

/// 仅返回已确认解锁的屏幕。任何一次已观察到的变化都不能通过重读抹掉。
@MainActor
protocol NearPhoneBackend: AnyObject {
    var supportsLaunch: Bool { get }
    func info() async throws -> [String: Any]
    func screen(matching expected: NearPhoneScreen?) async throws -> NearPhoneScreen
    func screenshot(on screen: NearPhoneScreen) async throws -> NearPhonePhoto
    func tap(x: Int, y: Int, on screen: NearPhoneScreen) async throws -> [String: Any]
    func launch(_ bundle: String) async throws -> [String: Any]
}

@MainActor
final class NearICTRLBackend: NearPhoneBackend {
    let supportsLaunch = true
    private let host = ICTRLClient.selectedHost

    func info() async throws -> [String: Any] {
        try await ICTRLClient.deviceInfo(host)
    }

    func screen(matching expected: NearPhoneScreen?) async throws -> NearPhoneScreen {
        for attempt in 0...1 {
            if attempt > 0 { try await Task.sleep(nanoseconds: 100_000_000) }
            let info: [String: Any]
            do {
                info = try await ICTRLClient.call(host, method: "device_info", timeout: 2)
            } catch ICTRLClient.ICTRLError.serverUnreachable where attempt == 0 {
                continue
            }
            let system = info["system"] as? [String: Any]
            let locked = system?["screen_locked"] as? Bool
            if locked == true { throw NearPhoneFailure("设备已锁屏。") }
            let app = system?["foreground_app"] as? String
            let width = (info["point_width"] ?? info["screen_width"]) as? Double
            let height = (info["point_height"] ?? info["screen_height"]) as? Double
            if let expected {
                if let app, !app.isEmpty, app != expected.app { throw NearPhoneFailure("前台 App 已切换。") }
                if let width, width != expected.width { throw NearPhoneFailure("屏幕宽度已变化。") }
                if let height, height != expected.height { throw NearPhoneFailure("屏幕高度已变化。") }
            }
            guard locked == false, let app, !app.isEmpty, let width, let height,
                  width.isFinite, height.isFinite, width > 0, height > 0 else {
                if attempt == 0 { continue }
                throw NearPhoneFailure("device_info 缺少有效的锁屏状态、前台 App 或点尺寸。")
            }
            return NearPhoneScreen(app: app, width: width, height: height, scale: 2, display: host, turn: 0)
        }
        throw NearPhoneFailure("无法读取手机状态。")
    }

    func screenshot(on screen: NearPhoneScreen) async throws -> NearPhonePhoto {
        let data = try await ICTRLClient.screenshot(host, scale: screen.scale)
        return NearPhonePhoto(bytes: data, format: .jpg)
    }

    func tap(x: Int, y: Int, on screen: NearPhoneScreen) async throws -> [String: Any] {
        try await ICTRLClient.tap(host, x: x, y: y)
    }

    func launch(_ bundle: String) async throws -> [String: Any] {
        try await ICTRLClient.launchApp(host, bundleId: bundle)
    }
}
