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
    static func studio(_ size: CGFloat = 16, relativeTo style: Font.TextStyle = .body) -> Font {
        .custom("Fusion-Pixel-12px-Prop-zh-Hans-Regular", size: size, relativeTo: style)
    }
}

enum StudioPalette {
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

struct StudioWindow: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduce
    var animateOpening = true
    @State private var step: CGFloat = 1
    func body(content: Content) -> some View {
        content.padding(8).background(StudioPalette.paper)
            .overlay {
                ZStack {
                    Rectangle().strokeBorder(StudioPalette.edge, lineWidth: 8)
                    Rectangle().inset(by: 2).strokeBorder(StudioPalette.rim, lineWidth: 4)
                }.allowsHitTesting(false)
            }
            .shadow(color: StudioPalette.edge.opacity(0.55), radius: 0, x: 3, y: 3)
            .scaleEffect(reduce ? 1 : step)
            .task {
                guard animateOpening, !reduce, Motion.animEnabled else { return }
                for value in [CGFloat(0.84), 0.91, 0.97, 1] {
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { step = value }
                    do { try await Task.sleep(nanoseconds: 42_000_000) } catch { step = 1; return }
                }
            }
    }
}

struct StudioPanel: View {
    var fill: Color = StudioPalette.paper
    var edge: Color = StudioPalette.edge
    var body: some View {
        Rectangle().fill(fill)
            .overlay(Rectangle().strokeBorder(edge, lineWidth: 1))
            .overlay(alignment: .bottom) { Color.black.opacity(0.65).frame(height: 2) }
            .overlay(alignment: .trailing) { Color.black.opacity(0.65).frame(width: 2) }
            .shadow(color: .black.opacity(0.85), radius: 0, x: 3, y: 3)
            .allowsHitTesting(false)
    }
}

struct StudioPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .brightness(configuration.isPressed ? 0.14 : 0)
            .offset(x: configuration.isPressed ? 2 : 0, y: configuration.isPressed ? 2 : 0)
    }
}

struct StudioWallpaper: View {
    var body: some View {
        LinearGradient(colors: [StudioPalette.ocean, StudioPalette.desktop, StudioPalette.accent],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                Canvas { context, size in
                    var tiles = Path()
                    for y in stride(from: CGFloat.zero, to: size.height, by: 16) {
                        for x in stride(from: CGFloat.zero, to: size.width, by: 16) {
                            if Int((x+y)/16).isMultiple(of: 2) {
                                tiles.addRect(CGRect(x: x, y: y, width: 16, height: 16))
                            }
                        }
                    }
                    context.fill(tiles, with: .color(.white.opacity(0.33)))
                }
            }.allowsHitTesting(false)
    }
}

struct StudioTitleBar: View {
    var title: String
    var symbol: String = "sparkle"
    var trailing: String = "NEAR"
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 8, weight: .bold)).foregroundStyle(StudioPalette.edge)
            Text(title).font(.studio(15, relativeTo: .caption)).lineLimit(1).layoutPriority(1)
            VStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { _ in
                    Rectangle().fill(StudioPalette.ink.opacity(0.38)).frame(height: 1)
                }
            }
            Text(trailing).font(.studio(12, relativeTo: .caption2)).lineLimit(1)
                .foregroundStyle(StudioPalette.gold).padding(.horizontal, 4).padding(.vertical, 2)
                .background(StudioPalette.inset)
        }
        .foregroundStyle(StudioPalette.ink)
        .padding(.horizontal, 7).frame(height: 26)
        .background(StudioPalette.title)
        .overlay(alignment: .bottom) { StudioPalette.pink.frame(height: 1) }
    }
}

struct StudioControl: View {
    var symbol: String
    var label: String
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(StudioPalette.ink)
                .frame(width: 36, height: 32)
                .background(StudioPanel(fill: StudioPalette.inset))
        }
        .buttonStyle(StudioPress())
        .accessibilityLabel(label)
    }
}

struct StudioRoomBackdrop: View {
    var body: some View {
        LinearGradient(colors: [StudioPalette.ocean, StudioPalette.desktop], startPoint: .top, endPoint: .bottom)
            .overlay {
                Canvas { context, size in
                    let w = size.width, h = size.height
                    guard w > 0, h > 0 else { return }
                    for i in 0..<16 {
                        let x = CGFloat(i) * w / 16
                        let rect = CGRect(x: x, y: 0, width: w/32, height: h)
                        context.fill(Path(rect), with: .color(.white.opacity(0.29)))
                    }
                    for i in 0..<20 {
                        let x = w * CGFloat((i*37+9)%97)/100
                        let y = h * CGFloat((i*53+7)%87)/100
                        var star = Path()
                        star.addRect(CGRect(x: x-4,y: y-1,width: 10,height: 2))
                        star.addRect(CGRect(x: x,y: y-5,width: 2,height: 10))
                        context.fill(star, with: .color(i%3 == 0 ? StudioPalette.edge.opacity(0.38) : .white))
                    }
                }
            }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Observing browser snapshots here keeps two-second updates out of ChatView.
struct StudioStage: View {
    @ObservedObject var store: AppStore
    var bridge: Live2DBridge
    var compact: Bool
    var openBrowser: () -> Void
    var rename: () -> Void

    @ObservedObject private var browser = NearBrowser.shared
    @AppStorage("near.studio.browserLayout") private var layout = "docked"
    @Binding var minimized: Bool
    @AppStorage("near.studio.activity") private var activity = true

    private var visible: Bool { browser.hasPage && browser.previewShown && !minimized }
    private var floating: Bool { layout == "floating" }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "heart.fill").font(.system(size: 10))
                Button(action: rename) {
                    Text(store.sessionName).font(.studio(15, relativeTo: .caption)).lineLimit(1)
                }.buttonStyle(StudioPress()).accessibilityHint("修改会话名")
                Spacer(minLength: 0)
                if minimized && browser.hasPage && browser.previewShown {
                    Button { minimized = false } label: {
                        Label("恢复", systemImage: "macwindow").font(.studio(13))
                            .foregroundStyle(StudioPalette.cyan).padding(4).background(StudioPalette.inset)
                    }.buttonStyle(StudioPress())
                }
                Text(store.busy ? "ON AIR" : "IDLE")
                    .font(.studio(13, relativeTo: .caption2))
                    .foregroundStyle(StudioPalette.gold)
                StudioMenu {
                    Button { activity.toggle() } label: {
                        Label(activity ? "隐藏工作弹幕" : "显示工作弹幕", systemImage: "text.bubble")
                    }
                    if browser.hasPage {
                        Button(action: openBrowser) { Label("展开完整浏览器", systemImage: "safari") }
                    }
                    Button { layout = "docked" } label: { Label("右侧投屏", systemImage: "sidebar.right") }
                    Button { layout = "floating" } label: { Label("可拖动浮窗", systemImage: "macwindow") }
                    if browser.hasPage {
                        Button { minimized = false; browser.showPreview() } label: { Label("显示浏览器", systemImage: "globe") }
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 30)
                }
                .accessibilityLabel("直播间浏览器布局")
            }
            .font(.system(.caption, design: .monospaced, weight: .semibold))
            .foregroundStyle(StudioPalette.ink)
            .padding(.leading, 10)
            .frame(height: 26)
            .background(StudioPalette.title)

            GeometryReader { geo in
                HStack(spacing: 6) {
                    character.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if visible && !floating && geo.size.height >= 108 {
                        Color.clear.frame(width: StudioProjection.dockWidth(geo.size.width))
                    }
                }
            }
            .anchorPreference(key: StudioDock.self, value: .bounds) { $0 }
            HStack(spacing: 6) {
                Rectangle().fill(store.busy ? StudioPalette.pink : StudioPalette.cyan)
                    .frame(width: 5, height: 5)
                Text(status).font(.studio(13, relativeTo: .caption)).lineLimit(1)
                Spacer(minLength: 0)
                Text("♡ NEAR").font(.system(size: 9, design: .monospaced))
            }
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(StudioPalette.ink)
            .padding(.horizontal, 10)
            .frame(height: 21)
            .background(StudioPalette.inset)
        }
        .modifier(StudioWindow())
        .onChange(of: browser.previewShown) { _ in minimized = false }
        .onChange(of: layout) { _ in browser.applyPointerTheme() }
    }

    private var status: String {

        if !store.showCharacter { return "角色已隐藏 · 可在角色设置开启" }

        if store.stateKey == "waiting" || store.stateKey == "fail" { return store.stateText }
        if browser.agentBusy { return "浏览器 · " + (browser.agentAction ?? "操作中") }
        if store.busy { return store.characterPhase == "tool" ? "正在工作…" : "正在思考…" }
        return "在这里，陪你把事情做好。"
    }

    // Stage settings never overwrite the user's Near model or saved position.
    private var stageRole: CharacterSettings {
        var role = store.role
        role.character = .big
        return role
    }

    private var character: some View {
        ZStack(alignment: .bottom) {
            StudioRoomBackdrop()
            if store.showCharacter {
                StudioCast(busy: store.busy, phase: store.stateKey, tool: store.characterPhase == "tool",
                           browsing: browser.agentBusy) {
                    Live2DView(character: .big, settings: stageRole,
                           command: store.command, faceMode: false, bridge: bridge,
                           onReady: { _ in
                               store.characterReady = true
                               store.characterError = nil
                           },
                           onTap: { _, _ in }, onError: { store.characterError = $0 },
                           onRecovered: { store.characterError = nil },
                           onMeta: { motions, expressions in
                               store.motions = motions
                               store.expressions = expressions
                           })
                    .allowsHitTesting(true)
                }
            }
            if !compact && !visible {
                VStack(spacing: 4) {
                    StudioShortcut(icon: "globe", title: "浏览器", fill: StudioPalette.ocean, action: openBrowser)
                    StudioShortcut(icon: "folder.fill", title: "会话", fill: StudioPalette.accent) {
                        store.showSessions = true
                    }
                }
                .padding(.leading, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
            if activity && !compact && !(floating && visible) {
                StudioActivityBanner(phase: store.stateKey, busy: store.busy,
                                     tool: store.characterPhase == "tool", browsing: browser.agentBusy)
                    .padding(8).allowsHitTesting(false)
            }
        }
        .clipped()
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
                let width = min(bounds.width, min(360, max(210, bounds.width * 0.62)))
                let height = min(bounds.height, max(145, min(bounds.height * 0.65, 420, width * 1.35)))
                let pane = floating ? CGSize(width: width, height: height)
                    : CGSize(width: Self.dockWidth(stage.width), height: stage.height)
                let travel = CGSize(width: max(0, bounds.width - pane.width),
                                    height: max(0, bounds.height - pane.height))
                let point = origin(travel, delta: translation)
                if floating || stage.height >= 108 {
                    browserWindow(travel: travel, pane: pane)
                        .frame(width: pane.width, height: pane.height)
                        .offset(x: floating ? point.x : stage.maxX - pane.width,
                                y: floating ? point.y : stage.minY)
                        .transaction { $0.disablesAnimations = true; $0.animation = nil }
                }
            }
        }
    }

    private func browserWindow(travel: CGSize, pane: CGSize) -> some View {
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 5) {
                    Image(systemName: "globe")
                    if pane.width >= 186 {
                        Text("BROWSER").font(.system(size: 9, weight: .bold, design: .monospaced))
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 30)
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
                Button { minimized = true } label: {
                    Image(systemName: "minus").font(.system(size: 20)).frame(width: 27, height: 27)
                        .background(StudioPanel(fill: StudioPalette.raised))
                        .frame(width: 29, height: 29)
                }.accessibilityLabel("最小化投屏")
                Button(action: openBrowser) {
                    Image(systemName: "macwindow").font(.system(size: 18))
                        .frame(width: 27, height: 27)
                        .background(StudioPanel(fill: StudioPalette.raised))
                        .frame(width: 29, height: 29)
                }.accessibilityLabel("最大化投屏")
                Button { browser.dismissPreview() } label: {
                    Image(systemName: "xmark").font(.system(size: 20)).frame(width: 27, height: 27)
                        .background(StudioPanel(fill: StudioPalette.accent, edge: StudioPalette.pink))
                        .frame(width: 29, height: 29)
                }
                .accessibilityLabel("隐藏浏览器，保留页面")
            }
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(StudioPalette.ink)
            .padding(.leading, 7)
            .background(StudioPalette.title)
            GeometryReader { box in
                // Lay out a phone-width viewport, then fit the whole visible page into the panel.
                let scale = min(1, max(0.01, box.size.width / 390))
                NearBrowserSurface()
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
                        Image(systemName: floating ? "sidebar.right" : "macwindow")
                    }
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(StudioPalette.ink)
                    .padding(.horizontal, 6)
                    .frame(minHeight: 32)
                    .background(StudioPalette.paper)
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
                Text("给日常，换一种心情。")
                    .font(.system(.title2, weight: .semibold))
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
                                    Text(theme.title).font(.system(.body, weight: .semibold))
                                    Text(theme == .studio ? "粉彩桌面 · 超天酱 · 实时投屏" : "轻盈留白 · 原生玻璃")
                                        .font(.system(.caption)).foregroundStyle(Palette.dim)
                                }
                                Spacer()
                                Image(systemName: selection == theme.rawValue ? "checkmark.circle.fill" : "circle")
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
                    Toggle("玻璃模糊", isOn: $glassOn).disabled(selection == VisualTheme.studio.rawValue)
                    if selection == VisualTheme.studio.rawValue {
                        Text("直播间使用实色复古窗口，切回 Near 后恢复你的玻璃偏好。")
                            .font(.system(.caption)).foregroundStyle(Palette.dim)
                    }
                    Toggle("界面动效", isOn: $animOn)
                }
                .font(.system(.callout)).foregroundStyle(Palette.ink)
                .padding(16).contentCard(radius: 16)
            }
            .padding(20).padding(.bottom, 110)
        }
    }
}

struct ThemeMiniature: View {
    var studio: Bool
    var body: some View {
        ZStack {
            if studio { StudioWallpaper() } else { Color(hex: 0xF6F7F9) }
            VStack(spacing: 7) {
                if studio {
                    StudioTitleBar(title: "NEAR / LIVE", trailing: "♡")
                    StudioRoomBackdrop().frame(height: 60).overlay {
                        if let url = StudioPose.wave.url, let image = UIImage(contentsOfFile: url.path) {
                            Image(uiImage: image).resizable().interpolation(.none).scaledToFit()
                        }
                    }
                } else {
                    Circle().fill(Color(hex: 0xE0E2E9)).frame(width: 55, height: 55)
                }
                HStack { Rectangle().fill(studio ? StudioPalette.raised : Color(hex: 0xE4E6EB))
                    .frame(width: 112, height: 8); Spacer() }
                HStack { Spacer(); Rectangle().fill(studio ? StudioPalette.mine : Color(hex: 0x34363B))
                    .frame(width: 85, height: 15) }
                HStack { Rectangle().fill(studio ? StudioPalette.accent : Color.white).frame(height: 17) }
            }
            .padding(12)
        }
        .accessibilityHidden(true)
    }
}
