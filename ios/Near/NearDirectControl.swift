#if NEAR_DIRECT
import UIKit
import CoreImage
import ImageIO
import Vision

/// 首轮仅允许 Near 自己作为前台。跨 App 之前必须取得可验证的前台 bundle 和锁屏信号。
@MainActor
final class NearDirectControl: NearPhoneBackend {
    let supportsLaunch = false
    private let link: NearDeviceLink
    private var live = true

    private struct Display: Decodable {
        let id: String
        let width: Int
        let height: Int
        let turn: Int
    }

    init(_ link: NearDeviceLink) { self.link = link }

    func stop() {
        live = false
        link.stop()
        NearPhoneControl.shared.endDirect(self)
    }

    private func foreground() throws -> UIWindowScene {
        let app = UIApplication.shared
        let scenes = app.connectedScenes.compactMap { $0 as? UIWindowScene }.filter {
            $0.activationState == .foregroundActive && $0.screen == UIScreen.main && $0.windows.contains { $0.isKeyWindow }
        }
        guard live, !Task.isCancelled, app.applicationState == .active, app.isProtectedDataAvailable,
              scenes.count == 1, let scene = scenes.first, scene.interfaceOrientation != .unknown else {
            throw NearPhoneFailure("仅在解锁且 Near 是唯一活动前台时允许本机直连。")
        }
        return scene
    }

    private func checked(_ display: Display, in scene: UIWindowScene) throws -> NearPhoneScreen {
        let size = scene.screen.bounds.size
        let w = Double(size.width), h = Double(size.height)
        let rotated = display.turn % 2 != 0
        let width = Double(rotated ? display.height : display.width)
        let height = Double(rotated ? display.width : display.height)
        guard let app = Bundle.main.bundleIdentifier, !app.isEmpty, !display.id.isEmpty,
              (0...3).contains(display.turn), w > 0, h > 0, width > 0, height > 0,
              scene.interfaceOrientation.isLandscape == (width > height),
              abs(width - w * scene.screen.nativeScale) < 2,
              abs(height - h * scene.screen.nativeScale) < 2 else {
            throw NearPhoneFailure("系统屏幕和 CoreDevice 报告的尺寸或方向不一致。")
        }
        return NearPhoneScreen(app: app, width: w, height: h, scale: width / w,
                               display: display.id, turn: display.turn)
    }

    func open() async throws -> NearPhoneScreen {
        _ = try foreground()
        let data = try await link.request(.open)
        return try checked(JSONDecoder().decode(Display.self, from: data), in: foreground())
    }

    func screen(matching expected: NearPhoneScreen?) async throws -> NearPhoneScreen {
        let prior = try foreground()
        let bytes = try await link.request(.display)
        let scene = try foreground()
        let value = try checked(JSONDecoder().decode(Display.self, from: bytes), in: scene)
        guard prior === scene, expected == nil || expected == value else {
            throw NearPhoneFailure("活动屏幕已改变。")
        }
        return value
    }

    func info() async throws -> [String: Any] {
        let value = try await screen(matching: nil)
        let device = UIDevice.current
        return ["backend": "CoreDevice", "model": device.model, "system_version": device.systemVersion,
                "point_width": value.width, "point_height": value.height, "scale": value.scale,
                "system": ["foreground_app": value.app, "screen_locked": false]]
    }

    func screenshot(on screen: NearPhoneScreen) async throws -> NearPhonePhoto {
        _ = try foreground()
        let data = try await link.request(.capture)
        _ = try foreground()
        let png = try await Self.upright(data, on: screen)
        _ = try foreground()
        return NearPhonePhoto(bytes: png, format: .png)
    }

    private nonisolated static func upright(_ data: Data, on screen: NearPhoneScreen) async throws -> Data {
        let failure = NearPhoneFailure("无法核对截图像素尺寸和屏幕方向。")
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              (props[kCGImagePropertyOrientation] as? Int ?? 1) == 1 else { throw failure }
        func matches(_ w: Int, _ h: Int) -> Bool {
            abs(Double(w) - screen.width * screen.scale) < 2 && abs(Double(h) - screen.height * screen.scale) < 2
        }
        if matches(width, height), screen.turn != 2 { return data }
        guard screen.turn != 0, (screen.turn == 2 ? matches(width, height) : matches(height, width)),
              let image = CIImage(data: data), let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw failure }
        let orientation: [CGImagePropertyOrientation] = [.up, .right, .down, .left]
        guard let png = CIContext().pngRepresentation(of: image.oriented(orientation[screen.turn]),
                                                       format: .RGBA8, colorSpace: space) else { throw failure }
        return png
    }

    func tap(x: Int, y: Int, on screen: NearPhoneScreen) async throws -> [String: Any] {
        let scene = try foreground()
        guard scene.screen.bounds.size == CGSize(width: screen.width, height: screen.height),
              Bundle.main.bundleIdentifier == screen.app else { throw NearPhoneFailure("前台或屏幕已变。") }
        _ = try await link.request(.tap, x: Double(x) / screen.width, y: Double(y) / screen.height)
        return ["ok": true, "backend": "Universal HID", "x": x, "y": y]
    }

    func launch(_ bundle: String) async throws -> [String: Any] {
        throw NearPhoneFailure("直连验收期间不允许启动其他 App。")
    }
}
#endif
