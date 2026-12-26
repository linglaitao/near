import SwiftUI
import UIKit

/// App appearance only. Engine settings remain owned by the engine.
enum VisualTheme: String, CaseIterable, Identifiable {
    case near
    case studio

    static let storageKey = "near.visualTheme"
    var id: String { rawValue }
    var title: String { self == .studio ? "心动直播间" : "Near" }
    static var current: VisualTheme {
        VisualTheme(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .near
    }
    static var isStudio: Bool { current == .studio }
}

extension Font {
    static func studio(_ size: CGFloat = 12, relativeTo style: Font.TextStyle = .body) -> Font {
        .custom("Fusion-Pixel-12px-Prop-zh-Hans-Regular", size: size, relativeTo: style)
    }
}

enum StudioPalette {
    static let silver = Color(hex: 0xC0C0C0)
    static let desktop = Color(hex: 0xEFCFEF)
    static let paper = Color(hex: 0xFDF8FD)
    static let inset = Color(hex: 0xFDF8FD)
    static let raised = Color(hex: 0xEFCFEF)
    static let ink = Color(hex: 0x1403A6)
    static let muted = Color(hex: 0x58418F)
    static let pink = Color(hex: 0x4D23CD)
    static let cyan = Color(hex: 0x1239E5)
    static let gold = Color(hex: 0x1403A6)
    static let edge = Color(hex: 0x4D23CD)
    static let accent = Color(hex: 0x90F3E1)
    static let ocean = Color(hex: 0xCDECFD)
    static let title = Color(hex: 0xF0D1F1)
    static let rim = Color(hex: 0x90F4E4)
    static let mine = Color(hex: 0x4CF653)
    static let sentBubble = Color(hex: 0xDADCE0)
    static let down = Color(hex: 0xCC1415)
    static let chat = [0xE75252, 0xA1B7F0, 0x8BD5FF, 0x8DFFC6, 0xFAFF8D, 0xFFCA10, 0xEAA0E8].map { Color(hex: UInt32($0)) }
}

struct StudioBubble: View {
    let mine: Bool
    private static func texture(_ color: UIColor) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 15, height: 15), format: format).image { ctx in
            UIColor(StudioPalette.edge).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 15, height: 15))
            color.setFill()
            ctx.fill(CGRect(x: 1, y: 1, width: 13, height: 13))
            UIColor.white.withAlphaComponent(0.55).setFill()
            ctx.fill(CGRect(x: 1, y: 1, width: 13, height: 1))
            ctx.fill(CGRect(x: 1, y: 2, width: 1, height: 12))
            UIColor(StudioPalette.edge).withAlphaComponent(0.18).setFill()
            ctx.fill(CGRect(x: 2, y: 13, width: 12, height: 1))
            ctx.fill(CGRect(x: 13, y: 2, width: 1, height: 11))
        }
    }
    private static let sent = texture(UIColor(StudioPalette.sentBubble))
    private static let received = texture(UIColor(StudioPalette.ocean))
    var body: some View {
        Image(uiImage: mine ? Self.sent : Self.received)
            .resizable(capInsets: EdgeInsets(top: 7, leading: 7, bottom: 7, trailing: 7), resizingMode: .stretch)
            .interpolation(.none)
    }
}

enum StudioArt {
    private static func load(_ name: String, ext: String = "png") -> Image {
        guard let path = Bundle.main.path(forResource: name, ofType: ext, inDirectory: "StudioCast"),
              let bitmap = UIImage(contentsOfFile: path) else { return Image(systemName: "heart") }
        return Image(uiImage: bitmap).resizable().interpolation(.none)
    }
    static let room = load("Room")
    static let ame = load("Ame")

}

struct StudioWallpaper: View {
    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(
                Gradient(colors: [Color(hex: 0xFFE7F7), Color(hex: 0xE2DDFF)]),
                startPoint: .zero, endPoint: CGPoint(x: size.width, y: size.height)))
            var stitch = Path()
            for row in 0...Int(size.height / 24) {
                for col in -1...Int(size.width / 32) {
                    let x = col * 32 + row % 2 * 16
                    for i in 0..<4 {
                        stitch.addRect(CGRect(x: x + i * 4, y: row * 24 + abs(i - 2) * 4, width: 5, height: 3))
                    }
                }
            }
            ctx.fill(stitch, with: .color(StudioPalette.ocean.opacity(0.65)))
        }.allowsHitTesting(false)
    }
}

// Separate layers keep the inner and outer strokes crisp even on a short window.
struct StudioWindow: ViewModifier {
    var animateOpening = true
    @State private var step = CGFloat(1)
    @Environment(\.accessibilityReduceMotion) private var reduce

    func body(content: Content) -> some View {
        content.background(StudioPalette.paper)
            .padding(2).background(StudioPanel(fill: StudioPalette.rim))
            .background(StudioPalette.edge.opacity(0.28).offset(x: 2, y: 2))
            .scaleEffect(reduce ? 1 : step)
            .task(id: reduce) {
                step = 1
                guard animateOpening, !reduce, Motion.animEnabled else { return }
                defer { step = 1 }
                for scale in [CGFloat(0.78), 0.9, 0.96] {
                    withTransaction(Transaction(animation: nil)) { step = scale }
                    do { try await Task.sleep(nanoseconds: 38_000_000) } catch { return }
                }
            }
    }
}

struct StudioPanel: View {
    var fill = StudioPalette.paper
    var edge = StudioPalette.edge
    var recessed = false
    var body: some View {
        let shade = edge.opacity(0.43)
        Rectangle().fill(fill)
            .overlay {
                Rectangle().fill(recessed ? Color.white : shade)
                    .overlay {
                        Rectangle().fill(recessed ? shade : Color.white)
                            .padding([.trailing, .bottom], 1)
                    }
                    .overlay { Rectangle().fill(fill).padding(1) }
                    .padding(1)
            }
            .overlay(Rectangle().strokeBorder(edge, lineWidth: 1))
            .allowsHitTesting(false)
    }
}

struct StudioPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                if configuration.isPressed {
                    StudioPanel(fill: .clear, recessed: true).mask(Rectangle().strokeBorder(lineWidth: 3))
                }
            }
            .offset(x: configuration.isPressed ? 1 : 0, y: configuration.isPressed ? 1 : 0)
    }
}

enum StudioGlyph: String {
    case note = "03f/03f/031/031/031/031/1f1/3f1/3e1/001"
    case restore = "3ff/3ff/201/ff9/809/80f/808/808/ff8"
    case heart = "39c/7fe/fff/fff/7fe/3fc/1f8/0f0/060"
    case close = "e07/f0f/79e/3fc/1f8/0f0/1f8/3fc/79e/f0f/e07"
    case zoom = "fff/fff/fff/c03/c03/c03/c03/c03/c03/c03/fff"
    case minus = "000/000/000/000/000/000/000/000/ffc/ffc/ffc"
    case folder = "780/ffc/fff/c03/fff/801/801/801/801/fff"
    case web = "1f8/36c/666/fff/c63/c63/c63/fff/666/36c/1f8"
    case menu = "fff/fff/000/000/fff/fff/000/000/fff/fff"
    case chat = "fff/801/801/ab5/ab5/801/fff/180/300/200"
    case plus = "060/060/060/060/fff/fff/060/060/060/060"
    case gear = "060/666/7fe/3fc/f0f/f0f/3fc/7fe/666/060"
    case star = "060/060/0f0/0f0/fff/fff/0f0/0f0/060/060"
}

struct StudioIcon: View {
    let glyph: StudioGlyph
    var size: CGFloat = 16
    var color = StudioPalette.edge
    var body: some View {
        Canvas { ctx, bounds in
            let unit = bounds.width / 12
            let rows = glyph.rawValue.split(separator: "/")
            for (y, row) in rows.enumerated() {
                let bits = Int(row, radix: 16) ?? 0
                for x in 0..<12 where bits & (2048 >> x) != 0 {
                    let rect = CGRect(x: CGFloat(x) * unit, y: CGFloat(y + (12 - rows.count) / 2) * unit,
                                      width: unit, height: unit)
                    ctx.fill(Path(rect), with: .color(color), style: FillStyle(antialiased: false))
                }
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct StudioKey: View {
    let glyph: StudioGlyph
    var body: some View {
        StudioIcon(glyph: glyph, size: 10)
            .frame(width: 16, height: 16)
            .background(StudioPanel(fill: glyph == .close ? StudioPalette.title : StudioPalette.ocean))
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
    }
}

struct StudioTitleBar: View {
    let title: String
    var trailing = ""
    var close: (() -> Void)?
    var body: some View {
        HStack(spacing: 6) {
            StudioIcon(glyph: .star, size: 8).padding(.leading, 9)
            Text(title).lineLimit(1)
            Spacer(minLength: 0)
            Text(trailing).padding(.trailing, 4)
            if let close {
                Button(action: close) { StudioKey(glyph: .close) }.accessibilityLabel("关闭")
            }
        }
        .buttonStyle(StudioPress()).font(.studio(12)).foregroundStyle(StudioPalette.ink)
        .frame(height: 26).background(StudioPalette.title)
        .overlay(alignment: .bottom) { StudioPalette.edge.frame(height: 1) }
    }
}

struct StudioStage: View {
    @ObservedObject var store: AppStore
    var characterOnly = false

    @ObservedObject private var browser = NearBrowser.shared
    @AppStorage("near.studio.activity") private var activity = true

    var body: some View {
        if characterOnly { character } else { scene }
    }

    private var scene: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack(alignment: .bottom) {
                StudioArt.room
                    .aspectRatio(348.0 / 227, contentMode: .fill)
                    .frame(width: size.width, height: size.height)
                    .clipped()
                // JINE 最大化后桌面高度为零，停止隐藏舞台的动图播放。
                if store.showCharacter && size.height > 0 {
                    character.frame(width: size.width, height: size.height, alignment: .bottom)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .bottom)
            .overlay(alignment: .topLeading) {
                if size.width >= 240 {
                    Text(store.busy ? "● ON AIR" : "♡ LIVE")
                        .font(.studio(12)).foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 3)
                        .background(StudioPalette.edge).padding(5)
                }
            }
            .overlay(alignment: .topTrailing) {
                if activity && size.width >= 280 {
                    StudioActivityBanner(phase: store.stateKey, busy: store.busy,
                                         tool: store.characterPhase == "tool", browsing: browser.agentBusy)
                        .padding(5).allowsHitTesting(false)
                }
            }
            .clipped()
        }
    }

    private var character: some View {
        StudioCast(activity: castActivity)
    }

    private var castActivity: StudioCast.Activity {
        if store.stateKey == "fail" { return .failed }
        if store.stateKey == "waiting" { return .waiting }
        if browser.agentBusy || (store.busy && store.characterPhase == "tool") { return .working }
        return store.busy ? .thinking : .idle
    }
}

struct ThemeSettingsPage: View {
    @AppStorage(VisualTheme.storageKey) private var selection = VisualTheme.near.rawValue
    @AppStorage("near.glassOn") private var glassOn = true
    @AppStorage("near.animOn") private var animOn = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text("界面主题")
                    .font(VisualTheme.isStudio ? .studio() : .system(.title2, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                Text("主题只改变外观。会话、角色和引擎设置都会保留。")
                    .font(.system(.footnote)).foregroundStyle(Palette.dim)
                ForEach(VisualTheme.allCases) { theme in
                    Button {
                        Haptics.select()
                        selection = theme.rawValue
                        NearBrowser.shared.applyPointerTheme()
                    } label: {
                        VStack(alignment: .leading, spacing: 12) {
                            ThemeMiniature(studio: theme == .studio).frame(height: 155).clipped()
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(theme.title).font(VisualTheme.isStudio ? .studio() : .system(.body, weight: .semibold))
                                    Text(theme == .studio ? "粉彩桌面 · 超天酱 · 实时投屏" : "轻盈留白 · 原生玻璃")
                                        .font(.system(.caption)).foregroundStyle(Palette.dim)
                                }
                                Spacer()
                    if VisualTheme.isStudio {
                        Text(selection == theme.rawValue ? "[X]" : "[ ]").font(.studio())
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: selection == theme.rawValue ? "checkmark.circle.fill" : "circle")
                            .font(.title3).foregroundStyle(selection == theme.rawValue ? Palette.ink : Palette.dim)
                            .accessibilityHidden(true)
                    }
                            }
                        }
                        .foregroundStyle(Palette.ink)
                        .padding(14)
                        .background(Palette.card)
                        .overlay(Rectangle().strokeBorder(selection == theme.rawValue ? Palette.blue : Palette.line,
                                                          lineWidth: selection == theme.rawValue ? 2 : 1))
                    }
                    .buttonStyle(StudioPress())
                    .accessibilityAddTraits(selection == theme.rawValue ? .isSelected : [])
                }
                VStack(spacing: 12) {
                    if !VisualTheme.isStudio { Toggle("玻璃模糊", isOn: $glassOn) }
                    if selection == VisualTheme.studio.rawValue {
                        Text("直播间使用实色复古窗口，切回 Near 后恢复你的玻璃偏好。")
                            .font(.system(.caption)).foregroundStyle(Palette.dim)
                    }
                    if VisualTheme.isStudio {
                    HStack {
                        Text("界面动效").font(.studio())
                        Spacer()
                        NearSwitch(on: $animOn).accessibilityLabel("界面动效")
                    }
                    } else { Toggle("界面动效", isOn: $animOn) }
                }
                .font(.system(.callout)).foregroundStyle(Palette.ink)
                .padding(16).contentCard(radius: 16)
            }
            .padding(20).padding(.bottom, 110)
        }
    }
}

struct ThemeMiniature: View {
    let studio: Bool
    var body: some View {
        ZStack {
            if studio {
                StudioWallpaper()
                HStack(spacing: 5) {
                    VStack(spacing: 0) {
                        StudioTitleBar(title: "LIVE", trailing: "♡")
                        StudioArt.room.overlay { StudioCast(activity: .idle) }.clipped()
                    }.modifier(StudioWindow(animateOpening: false))
                    VStack(spacing: 0) {
                        StudioTitleBar(title: "JINE")
                        VStack(spacing: 6) {
                            Text("你好呀").padding(7).background(StudioBubble(mine: false))
                            Text("♡").padding(7).background(StudioBubble(mine: true)).padding(.leading, 24)
                        }.font(.studio(12)).foregroundStyle(StudioPalette.ink)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }.frame(width: 86).modifier(StudioWindow(animateOpening: false))
                }.padding(6)
            } else {
                Color(hex: 0xF6F7F9)
                VStack {
                    Circle().fill(Color(hex: 0xE0E2E9)).frame(width: 55, height: 55)
                    HStack { Color(hex: 0xE4E6EB).frame(width: 112, height: 8); Spacer() }
                    HStack { Spacer(); Color(hex: 0x34363B).frame(width: 85, height: 15) }
                    Color.white.frame(height: 17)
                }.padding(12)
            }
        }.accessibilityHidden(true)
    }
}
