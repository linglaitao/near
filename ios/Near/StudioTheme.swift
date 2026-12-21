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
    private static let sent = texture(UIColor(StudioPalette.mine))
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
        TimelineView(.everyMinute) { tick in
            let night = !(7..<19).contains(Calendar.current.component(.hour, from: tick.date))
            Canvas { ctx, size in
                let base = night ? Color(hex: 0x33224F) : StudioPalette.desktop
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(base))
                for row in 0...Int(size.height / 12) {
                    for x in stride(from: (row % 2) * 12, through: Int(size.width), by: 24) {
                        ctx.fill(Path(CGRect(x: x, y: row * 12, width: 12, height: 12)), with: .color(.white.opacity(night ? 0.07 : 0.45)))
                    }
                }
                if let heart = ctx.resolveSymbol(id: 1) {
                    ctx.opacity = 0.32
                    for row in 0...Int(size.height / 60) {
                        for x in stride(from: 18 + row % 2 * 36, through: Int(size.width), by: 72) {
                            ctx.draw(heart, at: CGPoint(x: x, y: row * 60 + 18))
                        }
                    }
                }
            } symbols: {
                StudioIcon(glyph: .heart, size: 16, color: night ? StudioPalette.title : StudioPalette.edge).tag(1)
            }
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
            .padding(2).background(StudioPalette.edge)
            .padding(4).background(StudioPalette.rim)
            .padding(2).background(StudioPalette.edge)
            .background(StudioPalette.edge.opacity(0.45).offset(x: 3, y: 3))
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
                            .padding([.trailing, .bottom], 2)
                    }
                    .overlay { Rectangle().fill(fill).padding(2) }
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

    var compact: Bool
    var openBrowser: () -> Void
    var rename: () -> Void

    @ObservedObject private var browser = NearBrowser.shared
    @AppStorage("near.studio.browserLayout") private var layout = "docked"
    @Binding var minimized: Bool
    @AppStorage("near.studio.activity") private var activity = true

    private var visible: Bool { browser.hasPage && browser.previewShown && !minimized }
    private var floating: Bool { layout == "floating" }

    @Binding var collapsed: Bool
    @Binding var large: Bool
    @Binding var closed: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button(action: rename) {
                    HStack(spacing: 6) {
                        StudioIcon(glyph: .heart, size: 8).padding(.leading, 9)
                        Text("LIVE").fixedSize()
                        Text(store.sessionName).lineLimit(1)
                        Spacer(minLength: 0)
                    }.frame(height: 26).contentShape(Rectangle())
                }.accessibilityHint("修改会话名")
                if minimized && browser.hasPage && browser.previewShown {
                    Button { minimized = false } label: { StudioKey(glyph: .web) }
                        .accessibilityLabel("恢复投屏")
                }
                StudioMenu {
                    Button(activity ? "隐藏工作弹幕" : "显示工作弹幕") { activity.toggle() }
                    Button("打开浏览器", action: openBrowser)
                    Button("右侧投屏") { project("docked") }
                    Button("可拖动浮窗") { project("floating") }
                } label: { StudioKey(glyph: .menu) }
                .accessibilityLabel("直播与投屏选项")
                Button { collapsed.toggle(); large = false } label: { StudioKey(glyph: .minus) }
                    .accessibilityLabel(collapsed ? "恢复直播" : "最小化直播")
                Button { large.toggle(); collapsed = false } label: { StudioKey(glyph: .zoom) }
                    .accessibilityLabel(large ? "还原直播" : "放大直播")
                Button { closed = true; large = false; collapsed = false } label: { StudioKey(glyph: .close) }
                    .accessibilityLabel("关闭直播画面")
            }
            .frame(height: 26).background(StudioPalette.title)
            if !collapsed {
                GeometryReader { geo in
                    HStack(spacing: 0) {
                        scene
                        if visible && !floating && geo.size.height >= 108 {
                            Color.clear.frame(width: StudioProjection.dockWidth(geo.size.width))
                        }
                    }
                }
                .anchorPreference(key: StudioDock.self, value: .bounds) { $0 }
                if !compact {
                    HStack(spacing: 5) {
                        StudioIcon(glyph: .heart, size: 12, color: store.busy ? StudioPalette.down : StudioPalette.edge)
                        Text(status).lineLimit(1)
                        Spacer(minLength: 0)
                        Button(action: openBrowser) {
                            HStack(spacing: 5) {
                                StudioIcon(glyph: .web, size: 12)
                                Text("浏览器")
                            }.padding(.horizontal, 7).frame(height: 24).background(StudioPanel(fill: StudioPalette.ocean))
                        }
                    }.padding(.leading, 5).background(StudioPalette.title)
                }
            }
        }
        .foregroundStyle(StudioPalette.ink).font(.studio(12)).buttonStyle(StudioPress())
        .modifier(StudioWindow(animateOpening: false))
        .onChange(of: browser.previewShown) { _ in minimized = false }
        .onChange(of: layout) { _ in browser.applyPointerTheme() }
    }

    private func project(_ mode: String) {
        layout = mode
        minimized = false
        collapsed = false
        if browser.hasPage { browser.showPreview() } else { openBrowser() }
    }

    private var scene: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack(alignment: .bottom) {
                StudioArt.room
                    .aspectRatio(348.0 / 227, contentMode: .fill)
                    .frame(width: size.width, height: size.height)
                    .clipped()
                if store.showCharacter {
                    // The GIF canvas contains clear side margins. Keep hair and hands inside the viewport.
                    character.frame(width: min(size.width * 1.24, size.height * 1.64),
                                    height: size.height * 1.06)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .bottom)
            .overlay(alignment: .topLeading) {
                if !compact && size.width >= 240 {
                    Text(store.busy ? "● ON AIR" : "♡ LIVE")
                        .font(.studio(12)).foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 3)
                        .background(StudioPalette.edge).padding(5)
                }
            }
            .overlay(alignment: .topTrailing) {
                if activity && !compact && size.width >= 280 {
                    StudioActivityBanner(phase: store.stateKey, busy: store.busy,
                                         tool: store.characterPhase == "tool", browsing: browser.agentBusy)
                        .padding(5).allowsHitTesting(false)
                }
            }
            .clipped()
        }
    }

    private var status: String {
        if !store.showCharacter { return "角色已隐藏 · 可在角色设置开启" }

        if store.stateKey == "waiting" || store.stateKey == "fail" { return store.stateText }
        if browser.agentBusy { return "浏览器 · " + (browser.agentAction ?? "操作中") }
        if store.busy { return store.characterPhase == "tool" ? "正在工作…" : "正在思考…" }
        return "超天酱  /  等待消息"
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

struct StudioDock: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let next = nextValue() { value = next }
    }
}

/// One browser host for both layouts. The stage only reports a docking rectangle.
struct StudioProjection: View {
    var dock: Anchor<CGRect>?
    @Binding var minimized: Bool
    @Binding var expanded: Bool
    @ObservedObject private var browser = NearBrowser.shared
    @AppStorage("near.studio.browserLayout") private var layout = "docked"
    @State private var fraction = CGPoint(x: 0.94, y: 0.23)
    @GestureState private var translation = CGSize.zero
    @State private var customSize: CGSize?
    @GestureState private var resize = Resize()

    private struct Resize {
        var edges: Edge.Set = []
        var delta: CGSize = .zero

        func frame(from base: CGRect, in bounds: CGSize) -> CGRect {
            var frame = base
            if edges.contains(.leading) {
                frame.origin.x = max(0, min(base.maxX - 210, base.minX + delta.width))
                frame.size.width = base.maxX - frame.minX
            } else if edges.contains(.trailing) {
                frame.size.width = min(bounds.width - base.minX, max(210, base.width + delta.width))
            }
            if edges.contains(.top) {
                frame.origin.y = max(0, min(base.maxY - 160, base.minY + delta.height))
                frame.size.height = base.maxY - frame.minY
            } else if edges.contains(.bottom) {
                frame.size.height = min(bounds.height - base.minY, max(160, base.height + delta.height))
            }
            return frame
        }
    }

    private static let handles: [Edge.Set] = [
        .top, .bottom, .leading, .trailing,
        [.top, .leading], [.top, .trailing], [.bottom, .leading], [.bottom, .trailing]
    ]

    private func resizeHandles(base: CGRect, bounds: CGSize) -> some View {
        GeometryReader { geo in
            ForEach(Self.handles.indices, id: \.self) { index in
                let edges = Self.handles[index]
                let horizontal = !edges.intersection(.horizontal).isEmpty
                let vertical = !edges.intersection(.vertical).isEmpty
                let corner = horizontal && vertical
                // Keep the center of the title bar buttons clear of the corner grips.
                let w: CGFloat = corner ? 16 : horizontal ? 12 : max(0, geo.size.width - 32)
                let h: CGFloat = corner ? 16 : vertical ? 12 : max(0, geo.size.height - 32)
                Color.clear.frame(width: w, height: h)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                        .updating($resize) { value, state, _ in
                            state = Resize(edges: edges, delta: value.translation)
                        }
                        .onEnded { value in
                            let end = Resize(edges: edges, delta: value.translation)
                                .frame(from: base, in: bounds)
                            customSize = end.size
                            if bounds.width > end.width { fraction.x = end.minX / (bounds.width - end.width) }
                            if bounds.height > end.height { fraction.y = end.minY / (bounds.height - end.height) }
                        })
                    .position(x: edges.contains(.leading) ? w / 2 : edges.contains(.trailing) ? geo.size.width - w / 2 : geo.size.width / 2,
                              y: edges.contains(.top) ? h / 2 : edges.contains(.bottom) ? geo.size.height - h / 2 : geo.size.height / 2)
            }
        }
        .accessibilityHidden(true)
    }

    static func dockWidth(_ width: CGFloat) -> CGFloat {
        min(width, 260, max(146, width * 0.44))
    }

    private var floating: Bool { layout == "floating" }
    private func openBrowser() { expanded = true }

    private func origin(_ travel: CGSize, delta: CGSize) -> CGPoint {
        CGPoint(x: min(travel.width, max(0, fraction.x * travel.width + delta.width)),
                y: min(travel.height, max(0, fraction.y * travel.height + delta.height)))
    }

    var body: some View {
        GeometryReader { geo in
            if let dock, browser.hasPage && browser.previewShown && !minimized && !expanded {
                let stage = geo[dock]
                let bounds = geo.size
                let width = min(bounds.width, max(210, customSize?.width ?? min(360, bounds.width * 0.62)))
                let height = min(bounds.height, max(160, customSize?.height ?? min(bounds.height * 0.65, 420, width * 1.35)))
                let pane = floating ? CGSize(width: width, height: height)
                    : CGSize(width: Self.dockWidth(stage.width), height: stage.height)
                let travel = CGSize(width: max(0, bounds.width - pane.width),
                                    height: max(0, bounds.height - pane.height))
                let base = CGRect(origin: origin(travel, delta: translation), size: pane)
                let frame = floating ? resize.frame(from: base, in: bounds)
                    : CGRect(origin: CGPoint(x: stage.maxX - pane.width, y: stage.minY), size: pane)
                if floating || stage.height >= 108 {
                    browserWindow(travel: travel, pane: frame.size)
                        .frame(width: frame.width, height: frame.height)
                        .overlay {
                            if floating { resizeHandles(base: base, bounds: bounds) }
                        }
                        .offset(x: frame.minX, y: frame.minY)
                        .animation(nil, value: frame)
                }
            }
        }
    }

    private func browserWindow(travel: CGSize, pane: CGSize) -> some View {
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 5) {
                    StudioIcon(glyph: .web, size: 12)
                    if pane.width >= 200 {
                        Text("BROWSER").font(.studio(12))
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 26)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                    .updating($translation) { value, state, transaction in
                        transaction.disablesAnimations = true
                        if floating { state = value.translation }
                    }
                    .onEnded { value in
                        guard floating else { return }
                        let end = origin(travel, delta: value.translation)
                        if travel.width > 0 { fraction.x = end.x / travel.width }
                        if travel.height > 0 { fraction.y = end.y / travel.height }
                    })
                Button { minimized = true } label: { StudioKey(glyph: .minus) }
                    .accessibilityLabel("最小化投屏")
                Button(action: openBrowser) { StudioKey(glyph: .zoom) }
                    .accessibilityLabel("最大化投屏")
                Button { browser.dismissPreview() } label: { StudioKey(glyph: .close) }
                    .accessibilityLabel("隐藏浏览器，保留页面")
            }
            .frame(height: 26)
            .foregroundStyle(StudioPalette.ink)
            .padding(.leading, 7)
            .background(StudioPalette.title)
            GeometryReader { box in
                // Lay out a phone-width viewport, then fit the whole visible page into the panel.
                let scale = min(1, max(0.01, box.size.width / 390))
                NearBrowserSurface(previewScale: scale)
                    .frame(width: max(1, box.size.width / scale), height: max(1, box.size.height / scale))
                    .scaleEffect(scale, anchor: .topLeading)
            }
            .clipped()
            .background(Color.white)
            if pane.height >= 160 {
                Button { layout = floating ? "docked" : "floating" } label: {
                    HStack(spacing: 3) {
                        Text(browser.title.isEmpty ? browser.url : browser.title).lineLimit(1)
                        Spacer(minLength: 0)
                        StudioIcon(glyph: .zoom, size: 12)
                    }
                    .font(.studio(12))
                    .foregroundStyle(StudioPalette.ink)
                    .padding(.horizontal, 6)
                    .frame(minHeight: 26)
                    .background(StudioPanel(fill: StudioPalette.title))
                }
                .accessibilityLabel(floating ? "切换到右侧投屏" : "切换到可拖动浮窗")
            }
        }
        .buttonStyle(StudioPress())
        .modifier(StudioWindow(animateOpening: false))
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
                                Text(selection == theme.rawValue ? "[×]" : "[ ]")
                                    .font(.system(.title3))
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
                        HStack { Text("界面动效").font(.studio()); Spacer(); NearSwitch(on: $animOn) }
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
