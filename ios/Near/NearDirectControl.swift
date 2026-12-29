#if NEAR_DIRECT
import UIKit
import CoreImage
import ImageIO
import Vision

/// 首轮仅允许 Near 自己作为前台。跨 App 之前必须取得可验证的前台 bundle 和锁屏信号。
@MainActor
final class NearDirectControl: NearPhoneBackend {
    private let link: NearDeviceLink
    private var live = true
    private(set) var touchFailure: String?
    private(set) var needsImage = false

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
        let focus = scene.windows.first(where: { $0.isKeyWindow }).flatMap { Self.focused(in: $0) }
        return NearPhoneScreen(app: app, width: w, height: h, scale: width / w,
                               display: display.id, turn: display.turn, focused: focus.map { ObjectIdentifier($0) })
    }

    func open() async throws -> NearPhoneScreen {
        let scene = try foreground()
        let data: Data
        do {
            let elapsed = NearPhoneTimings.shared.start("RSD 连接与显示器识别")
            defer { elapsed() }
            data = try await link.request(.open)
        }
        let value = try checked(JSONDecoder().decode(Display.self, from: data), in: foreground())
        let elapsed = NearPhoneTimings.shared.start("屏幕会话与 HID 预热")
        defer { elapsed() }
        let status = try await link.request(.warm, data: Data(UIDevice.current.systemVersion.utf8))
        guard try foreground() === scene, status.count == 1, let code = status.first else {
            throw NearPhoneFailure("预热期间活动窗口已变化或触控回执无效。")
        }
        needsImage = code == 8
        if code != 0 { touchFailure = NearDeviceLink.error(Int32(code)).localizedDescription }
        return value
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
        let elapsed = NearPhoneTimings.shared.start("本机信息")
        defer { elapsed() }
        let scene = try foreground()
        let orientation = try await link.request(.accessibility).first ?? 0
        let value = try await screen(matching: nil)
        guard try foreground() === scene else { throw NearPhoneFailure("读取设备信息期间活动窗口已变化。") }
        let device = UIDevice.current
        return ["backend": "CoreDevice", "model": device.model, "system_version": device.systemVersion,
                "accessibility_ready": orientation != 0, "accessibility_orientation": Int(orientation),
                "touch_ready": touchFailure == nil, "touch_status": touchFailure ?? "已预热",
                "point_width": value.width, "point_height": value.height, "scale": value.scale,
                "system": ["foreground_app": value.app, "screen_locked": false]]
    }

    func screenshot(on screen: NearPhoneScreen) async throws -> NearPhonePhoto {
        _ = try foreground()
        let capture = NearPhoneTimings.shared.start("CoreDevice 截图")
        let data: Data
        do {
            defer { capture() }
            data = try await link.request(.capture)
        }
        _ = try foreground()
        let elapsed = NearPhoneTimings.shared.start("图片核验与转向")
        defer { elapsed() }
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

    private struct Swipe: Encodable {
        let end_x: Double
        let end_y: Double
        let duration_ms: Int
    }

    func send(_ action: NearPhoneInput, on screen: NearPhoneScreen) async throws -> [String: Any] {
        let scene = try foreground()
        guard scene.screen.bounds.size == CGSize(width: screen.width, height: screen.height),
              Bundle.main.bundleIdentifier == screen.app else { throw NearPhoneFailure("前台或屏幕已变。") }
        try action.validate(screen)
        if let touchFailure {
            switch action {
            case .type: break
            default: throw NearPhoneFailure(touchFailure)
            }
        }
        switch action {
        case let .tap(x, y, _):
            let elapsed = NearPhoneTimings.shared.start("HID 点击")
            defer { elapsed() }
            _ = try await link.request(.tap, x: Double(x) / screen.width, y: Double(y) / screen.height)
        case let .hold(x, y, ms, _):
            let elapsed = NearPhoneTimings.shared.start("HID 长按")
            defer { elapsed() }
            _ = try await link.request(.hold, port: UInt16(ms), x: Double(x) / screen.width, y: Double(y) / screen.height)
        case let .swipe(x, y, u, v, ms, _):
            let elapsed = NearPhoneTimings.shared.start("HID 滑动")
            defer { elapsed() }
            let path = Swipe(end_x: Double(u) / screen.width, end_y: Double(v) / screen.height, duration_ms: ms)
            _ = try await link.request(.swipe, data: JSONEncoder().encode(path),
                                       x: Double(x) / screen.width, y: Double(y) / screen.height)
        case .type(let text, _):
            // 整段中文一次交给本机输入系统，不经剪贴板，也不模拟回车键。
            let elapsed = NearPhoneTimings.shared.start("文本输入")
            defer { elapsed() }
            guard let window = scene.windows.first(where: { $0.isKeyWindow }),
                  let view = Self.focused(in: window), ObjectIdentifier(view) == screen.focused,
                  !view.isHidden, view.isUserInteractionEnabled else {
                throw NearPhoneFailure("请先聚焦 Near 内可编辑的非敏感文本框。")
            }
            let blocked: Set<UITextContentType> = [.oneTimeCode, .password, .newPassword, .creditCardNumber]
            if let field = view as? UITextField, field.isEnabled, field.markedTextRange == nil,
               !field.isSecureTextEntry, !blocked.contains(field.textContentType ?? .init(rawValue: "")) {
                field.insertText(text)
            } else if let field = view as? UITextView, field.isEditable, field.markedTextRange == nil,
                      !field.isSecureTextEntry, !blocked.contains(field.textContentType ?? .init(rawValue: "")) {
                field.insertText(text)
            } else {
                throw NearPhoneFailure("当前输入框不支持直连输入。")
            }
            return ["ok": true, "backend": "Near UITextInput", "characters": text.count]
        }
        guard try foreground() === scene else { throw NearPhoneFailure("操作期间前台已变化。") }
        return ["ok": true, "backend": "Universal HID", "receipt": "已发送触控，界面变化需重新截图核实。"]
    }

    private static func focused(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        for child in view.subviews {
            if let match = focused(in: child) { return match }
        }
        return nil
    }
}
#endif
