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
    static let desktop = Color(hex: 0x0B0619)
    static let paper = Color(hex: 0x211239)
    static let inset = Color(hex: 0x130C26)
    static let raised = Color(hex: 0x39205B)
    static let ink = Color(hex: 0xFFF5FF)
    static let muted = Color(hex: 0xD1B7EE)
    static let pink = Color(hex: 0xFF6FCB)
    static let cyan = Color(hex: 0x52F5FF)
    static let gold = Color(hex: 0xFFF36B)
    static let edge = Color(hex: 0xAF80FF)
    static let accent = Color(hex: 0xA20A69)
    static let ocean = Color(hex: 0x084462)
    static let title = LinearGradient(colors: [Color(hex: 0x451697), accent, Color(hex: 0x76126D)],
                                      startPoint: .leading, endPoint: .trailing)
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

struct StudioScanlines: View {
    var body: some View {
        Canvas { context, size in
            var lines = Path()
            for y in stride(from: CGFloat.zero, to: size.height, by: 3) {
                lines.addRect(CGRect(x: 0, y: y, width: size.width, height: 1))
            }
            context.fill(lines, with: .color(.black.opacity(0.18)))
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct StudioWallpaper: View {
    var body: some View {
        LinearGradient(colors: [StudioPalette.desktop, Color(hex: 0x311056), StudioPalette.desktop],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                Canvas { context, size in
                    var grid = Path()
                    for n in stride(from: -size.height, through: size.width, by: 18) {
                        grid.move(to: CGPoint(x: n, y: 0))
                        grid.addLine(to: CGPoint(x: n + size.height, y: size.height))
                        grid.move(to: CGPoint(x: n, y: size.height))
                        grid.addLine(to: CGPoint(x: n + size.height, y: 0))
                    }
                    context.stroke(grid, with: .color(StudioPalette.edge.opacity(0.24)), lineWidth: 0.6)
                }
                StudioScanlines()
            }.allowsHitTesting(false)
    }
}

struct StudioTitleBar: View {
    var title: String
    var symbol: String = "sparkle"
    var trailing: String = "NEAR"
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 12, weight: .bold)).foregroundStyle(StudioPalette.cyan)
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
        .padding(.horizontal, 7).frame(minHeight: 25)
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

/// A pixel skyline drawn behind the live model. No per-frame redraw timer.
struct StudioRoomBackdrop: View {
    var body: some View {
        LinearGradient(colors: [StudioPalette.desktop, Color(hex: 0x401178), Color(hex: 0xC31489)],
                       startPoint: .top, endPoint: .bottom)
            .overlay {
                Canvas { context, size in
                    let w = size.width, h = size.height
                    guard w > 0, h > 0 else { return }
                    let horizon = h * 0.79
                    let r = min(w * 0.18, h * 0.32)
                    let center = CGPoint(x: w * 0.77, y: h * 0.4)
                    for i in 0..<54 {
                        let x = CGFloat((i * 137) % 317) / 317 * w
                        let y = CGFloat((i * 41) % 103) / 103 * h * 0.61
                        let star = CGRect(x: x.rounded(), y: y.rounded(), width: i % 6 == 0 ? 3 : 1, height: 1)
                        context.fill(Path(star), with: .color(i % 2 == 0 ? StudioPalette.cyan : StudioPalette.ink))
                    }
                    context.drawLayer { layer in
                        layer.clip(to: Path(ellipseIn: CGRect(x: center.x-r, y: center.y-r, width: 2*r, height: 2*r)))
                        for i in 0..<20 {
                            let band = CGRect(x: center.x-r, y: center.y-r + CGFloat(i)*r/10,
                                              width: 2*r, height: r/10 * (i < 9 ? 1.05 : 0.68))
                            layer.fill(Path(band), with: .color(i < 6 ? StudioPalette.cyan : (i < 11 ? StudioPalette.edge : StudioPalette.pink)))
                        }
                    }
                    for i in 0...Int(w / 13) {
                        let x = CGFloat(i * 13)
                        let height = CGFloat(2 + (i * 17) % 9) * h * 0.027
                        let top = horizon - height
                        context.fill(Path(CGRect(x: x, y: top, width: 14, height: height+1)), with: .color(StudioPalette.desktop))
                        for j in 0..<Int(height / 6) where (i + j) % 3 != 0 {
                            let light = CGRect(x: x + 2, y: top + 3 + CGFloat(j * 6), width: 5, height: 2)
                            context.fill(Path(light), with: .color(i % 2 == 0 ? StudioPalette.pink : StudioPalette.cyan))
                        }
                    }
                    context.fill(Path(CGRect(x: 0, y: horizon, width: w, height: h-horizon)), with: .color(StudioPalette.inset))
                    var grid = Path()
                    for i in -10...10 {
                        grid.move(to: CGPoint(x: w/2 + CGFloat(i)*w/24, y: horizon))
                        grid.addLine(to: CGPoint(x: w/2 + CGFloat(i)*w/8, y: h))
                    }
                    for fraction in [CGFloat(0), 0.025, 0.07, 0.14] {
                        grid.move(to: CGPoint(x: 0, y: horizon + fraction*h))
                        grid.addLine(to: CGPoint(x: w, y: horizon + fraction*h))
                    }
                    context.stroke(grid, with: .color(StudioPalette.pink.opacity(0.75)), lineWidth: 1)
                }
                StudioScanlines()
            }.clipped().allowsHitTesting(false).accessibilityHidden(true)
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
    @State private var minimized = false
    @State private var floatingOrigin = CGPoint(x: 0.34, y: 0.25)
    @GestureState private var translation = CGSize.zero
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
            .frame(height: 30)
            .background(StudioPalette.title)

            GeometryReader { geo in
                let size = geo.size
                let paneW = min(max(0, size.width - 8), 260, max(146, size.width * (floating ? 0.57 : 0.44)))
                let paneH = max(0, min(size.height - 8, max(120, size.height * 0.78)))
                let origin = clampedOrigin(in: size, pane: CGSize(width: paneW, height: paneH))
                ZStack(alignment: .topLeading) {
                    HStack(spacing: 6) {
                        character
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        if visible && !floating && paneH >= 80 {
                            // The same WKWebView is shown in either layout, never duplicated.
                            Color.clear.frame(width: paneW)
                        }
                    }
                    if visible && paneH >= 80 {
                        browserWindow(in: size, pane: CGSize(width: paneW, height: paneH))
                            .frame(width: paneW, height: floating ? paneH : size.height - 8)
                            .offset(x: floating ? origin.x : size.width - paneW - 4,
                                    y: floating ? origin.y : 4)
                    }
                }
            }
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
        .background(StudioPalette.paper)
        .overlay(Rectangle().strokeBorder(StudioPalette.cyan, lineWidth: 1).allowsHitTesting(false))
        .onChange(of: browser.previewShown) { _ in minimized = false }
        .onChange(of: layout) { _ in browser.applyPointerTheme() }
    }

    private var status: String {
        if let error = store.characterError, !error.isEmpty { return "角色加载失败 · 可在角色设置重试" }
        if !store.showCharacter { return "角色已隐藏 · 可在角色设置开启" }
        if !store.characterReady { return "正在连接角色…" }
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

    private func browserWindow(in stageSize: CGSize, pane: CGSize) -> some View {
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 5) {
                    Image(systemName: "globe")
                    if pane.width >= 186 {
                        Text("BROWSER").font(.system(size: 9, weight: .bold, design: .monospaced))
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 4)
                    .updating($translation) { value, state, _ in
                        if floating { state = value.translation }
                    }
                    .onEnded { value in
                        guard floating else { return }
                        // Relative position survives a keyboard resize and a device rotation.
                        let x = min(max(4, stageSize.width * floatingOrigin.x), max(4, stageSize.width - pane.width - 4))
                        let y = min(max(4, stageSize.height * floatingOrigin.y), max(4, stageSize.height - pane.height - 4))
                        floatingOrigin = CGPoint(
                            x: min(max(4, x + value.translation.width), max(4, stageSize.width - pane.width - 4)) / max(1, stageSize.width),
                            y: min(max(4, y + value.translation.height), max(4, stageSize.height - pane.height - 4)) / max(1, stageSize.height))
                    })
                Button { minimized = true } label: {
                    Image(systemName: "minus").frame(width: 23, height: 21)
                        .background(StudioPanel(fill: StudioPalette.raised))
                        .frame(width: 29, height: 32)
                }.accessibilityLabel("最小化投屏")
                Button { layout = floating ? "docked" : "floating" } label: {
                    Image(systemName: floating ? "sidebar.right" : "macwindow")
                        .frame(width: 23, height: 21)
                        .background(StudioPanel(fill: StudioPalette.raised))
                        .frame(width: 29, height: 32)
                }
                .accessibilityLabel(floating ? "切换到右侧投屏" : "切换到可拖动浮窗")
                Button { browser.dismissPreview() } label: {
                    Image(systemName: "xmark").frame(width: 23, height: 21)
                        .background(StudioPanel(fill: StudioPalette.accent, edge: StudioPalette.pink))
                        .frame(width: 29, height: 32)
                }
                .accessibilityLabel("隐藏浏览器，保留页面")
            }
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(StudioPalette.ink)
            .padding(.leading, 7)
            .background(StudioPalette.ocean)
            NearBrowserSurface()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .background(Color.white)
            if pane.height >= 120 {
                Button(action: openBrowser) {
                    HStack(spacing: 3) {
                        Text(browser.title.isEmpty ? browser.url : browser.title).lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(StudioPalette.ink)
                    .padding(.horizontal, 6)
                    .frame(minHeight: 32)
                    .background(StudioPalette.paper)
                }
                .accessibilityLabel("展开完整浏览器")
            }
        }
        .buttonStyle(StudioPress())
        .background(StudioPanel(fill: StudioPalette.inset))
        .overlay(Rectangle().strokeBorder(StudioPalette.cyan, lineWidth: 1).allowsHitTesting(false))
    }

    private func clampedOrigin(in size: CGSize, pane: CGSize) -> CGPoint {
        CGPoint(x: min(max(4, size.width * floatingOrigin.x + translation.width), max(4, size.width - pane.width - 4)),
                y: min(max(4, size.height * floatingOrigin.y + translation.height), max(4, size.height - pane.height - 4)))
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
                                    Text(theme == .studio ? "霓虹夜景 · 像素窗口 · 实时投屏" : "轻盈留白 · 原生玻璃")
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
                    StudioRoomBackdrop().frame(height: 60)
                } else {
                    Circle().fill(Color(hex: 0xE0E2E9)).frame(width: 55, height: 55)
                }
                HStack { Rectangle().fill(studio ? StudioPalette.raised : Color(hex: 0xE4E6EB))
                    .frame(width: 112, height: 8); Spacer() }
                HStack { Spacer(); Rectangle().fill(studio ? StudioPalette.pink : Color(hex: 0x34363B))
                    .frame(width: 85, height: 15) }
                HStack { Rectangle().fill(studio ? StudioPalette.cyan : Color.white).frame(height: 17) }
            }
            .padding(12)
        }
        .accessibilityHidden(true)
    }
}
