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
    var focused: ObjectIdentifier? = nil
}

struct NearPhonePhoto {
    enum Format: String { case jpg, png }
    let bytes: Data
    let format: Format
}

/// 仅返回已确认解锁的屏幕。任何一次已观察到的变化都不能通过重读抹掉。
@MainActor
protocol NearPhoneBackend: AnyObject {
    func info() async throws -> [String: Any]
    func screen(matching expected: NearPhoneScreen?) async throws -> NearPhoneScreen
    func screenshot(on screen: NearPhoneScreen) async throws -> NearPhonePhoto
    func send(_ action: NearPhoneInput, on screen: NearPhoneScreen) async throws -> [String: Any]
}
