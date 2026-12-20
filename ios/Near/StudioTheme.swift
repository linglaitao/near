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
    static let ink = Color(hex: 0x403354)
    static let muted = Color(hex: 0x70617F)
    static let paper = Color(hex: 0xFFF9F0)
    static let pink = Color(hex: 0xF5C7DC)
    static let lilac = Color(hex: 0xDCD1F4)
    static let mint = Color(hex: 0xBFEAE4)
    static let accent = Color(hex: 0x76529B)
    static let white = Color(hex: 0xFFFCF9)
}

/// Two-pixel desktop bevels stay sharp at every device scale.
struct StudioPanel: View {
    var fill: Color = StudioPalette.paper
    var body: some View {
        Rectangle().fill(fill)
            .overlay(Rectangle().strokeBorder(StudioPalette.ink, lineWidth: 1))
            .overlay {
                Rectangle().inset(by: 2).strokeBorder(StudioPalette.white.opacity(0.9), lineWidth: 1)
            }
            .shadow(color: StudioPalette.ink.opacity(0.17), radius: 0, x: 3, y: 3)
    }
}

struct StudioWallpaper: View {
    var body: some View {
        LinearGradient(colors: [StudioPalette.lilac, StudioPalette.pink.opacity(0.68), StudioPalette.paper],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                Canvas { context, size in
                    var tiles = Path()
                    var stars = Path()
                    for row in stride(from: CGFloat(0), through: size.height, by: 24) {
                        for col in stride(from: CGFloat(0), through: size.width, by: 24) {
                            if Int((row + col) / 24).isMultiple(of: 2) {
                                tiles.addRect(CGRect(x: col, y: row, width: 24, height: 24))
                            }
                            if Int((row + col * 3) / 24).isMultiple(of: 11) {
                                stars.addRect(CGRect(x: col - 1, y: row - 5, width: 2, height: 10))
                                stars.addRect(CGRect(x: col - 4, y: row - 1, width: 8, height: 2))
                            }
                        }
                    }
                    context.fill(tiles, with: .color(.white.opacity(0.19)))
                    context.fill(stars, with: .color(.white.opacity(0.88)))
                }
                .allowsHitTesting(false)
            }
    }
}

struct StudioTitleBar: View {
    var title: String
    var symbol: String = "sparkle"
    var trailing: String = "NEAR"

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.system(size: 11, weight: .bold))
            Text(title).font(.studio(15, relativeTo: .caption)).lineLimit(1)
            Rectangle().fill(StudioPalette.ink.opacity(0.13)).frame(height: 1)
            Text(trailing).font(.studio(12, relativeTo: .caption2))
        }
        .foregroundStyle(StudioPalette.ink)
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(LinearGradient(colors: [StudioPalette.lilac, StudioPalette.pink],
                                   startPoint: .leading, endPoint: .trailing))
        .overlay(alignment: .bottom) { StudioPalette.ink.frame(height: 1) }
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
                .frame(width: 44, height: 44)
                .background(StudioPanel(fill: StudioPalette.white))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Original room illustration. The character and the browser remain live views above it.
struct StudioRoomBackdrop: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack(alignment: .topLeading) {
                Color(hex: 0xF4E5ED)
                // Wall panels and a curtain, composed at the available stage size.
                HStack(spacing: 0) {
                    ForEach(0..<7, id: \.self) { index in
                        Rectangle().fill(index.isMultiple(of: 2)
                                         ? StudioPalette.pink.opacity(0.42)
                                         : StudioPalette.white.opacity(0.25))
                    }
                }
                .frame(width: w * 0.19)
                Rectangle().fill(StudioPalette.lilac.opacity(0.55))
                    .frame(width: w, height: h * 0.18).offset(y: h * 0.82)
                Rectangle().fill(StudioPalette.ink.opacity(0.18))
                    .frame(height: 1).offset(y: h * 0.82)
                VStack(spacing: 5) {
                    Image(systemName: "moon.stars").font(.system(size: 27, weight: .ultraLight))
                    Text("stay near").font(.system(size: 8, design: .monospaced))
                }
                .foregroundStyle(StudioPalette.accent)
                .frame(width: w * 0.19, height: h * 0.32)
                .background(StudioPalette.white)
                .overlay(Rectangle().strokeBorder(StudioPalette.pink, lineWidth: 4))
                .rotationEffect(.degrees(-5))
                .offset(x: w * 0.22, y: h * 0.09)
                VStack(spacing: 0) {
                    HStack(alignment: .bottom, spacing: 7) {
                        Image(systemName: "heart.fill").foregroundStyle(StudioPalette.pink)
                        Image(systemName: "sparkles").foregroundStyle(StudioPalette.accent)
                        Image(systemName: "leaf.fill").foregroundStyle(StudioPalette.mint)
                    }
                    .font(.system(size: 18))
                    Rectangle().fill(StudioPalette.white).frame(height: 6)
                        .overlay(alignment: .bottom) { StudioPalette.ink.opacity(0.25).frame(height: 1) }
                }
                .frame(width: w * 0.28).offset(x: w * 0.65, y: h * 0.15)
                RoundedRectangle(cornerRadius: 2)
                    .fill(StudioPalette.mint.opacity(0.6))
                    .frame(width: w * 0.25, height: h * 0.26)
                    .overlay(Rectangle().inset(by: 5).stroke(StudioPalette.white, lineWidth: 3))
                    .offset(x: w * 0.68, y: h * 0.49)
                // A quiet desktop grid gives the scene depth without covering the model.
                Path { path in
                    for x in stride(from: CGFloat(0), through: w, by: 28) {
                        path.move(to: CGPoint(x: w * 0.5 + (x - w * 0.5) * 0.5, y: h * 0.82))
                        path.addLine(to: CGPoint(x: x, y: h))
                    }
                }
                .stroke(StudioPalette.white.opacity(0.55), lineWidth: 1)
            }
            .clipped()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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
    @State private var floatingOrigin = CGPoint(x: 0.34, y: 0.25)
    @GestureState private var translation = CGSize.zero
    @AppStorage("near.studio.activity") private var activity = true

    private var visible: Bool { browser.hasPage && browser.previewShown }
    private var floating: Bool { layout == "floating" }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "heart.fill").font(.system(size: 10))
                Button(action: rename) {
                    Text(store.sessionName).font(.studio(15, relativeTo: .caption)).lineLimit(1)
                }.buttonStyle(.plain).accessibilityHint("修改会话名")
                Spacer(minLength: 0)
                Text(store.busy ? "ON AIR" : "STAND BY")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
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
                        Button { browser.showPreview() } label: { Label("显示浏览器", systemImage: "globe") }
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 30)
                }
                .accessibilityLabel("直播间浏览器布局")
            }
            .font(.system(.caption, design: .monospaced, weight: .semibold))
            .foregroundStyle(StudioPalette.ink)
            .padding(.leading, 10)
            .frame(height: 32)
            .background(StudioPalette.lilac)

            GeometryReader { geo in
                let size = geo.size
                let paneW = min(max(0, size.width - 8), 260, max(132, size.width * (floating ? 0.57 : 0.44)))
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
                Rectangle().fill(store.busy ? StudioPalette.accent : StudioPalette.muted)
                    .frame(width: 5, height: 5)
                Text(status).font(.studio(13, relativeTo: .caption)).lineLimit(1)
                Spacer(minLength: 0)
                Text("♡ NEAR").font(.system(size: 9, design: .monospaced))
            }
            .font(.system(.caption2, design: .monospaced))
            .foregroundStyle(StudioPalette.ink)
            .padding(.horizontal, 10)
            .frame(height: 27)
            .background(StudioPalette.white)
        }
        .background(StudioPalette.paper)
        .overlay(Rectangle().strokeBorder(StudioPalette.ink, lineWidth: 1).allowsHitTesting(false))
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
                    StudioShortcut(icon: "globe", title: "浏览器", fill: StudioPalette.mint, action: openBrowser)
                    StudioShortcut(icon: "folder.fill", title: "会话", fill: StudioPalette.pink) {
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
                    if pane.width >= 152 {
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
                Button { layout = floating ? "docked" : "floating" } label: {
                    Image(systemName: floating ? "sidebar.right" : "macwindow")
                        .frame(width: 32, height: 36)
                }
                .accessibilityLabel(floating ? "切换到右侧投屏" : "切换到可拖动浮窗")
                Button { browser.dismissPreview() } label: {
                    Image(systemName: "xmark").frame(width: 32, height: 36)
                }
                .accessibilityLabel("隐藏浏览器，保留页面")
            }
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(StudioPalette.ink)
            .padding(.leading, 7)
            .background(StudioPalette.mint)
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
        .buttonStyle(.plain)
        .background(StudioPanel(fill: StudioPalette.white))
        .overlay(Rectangle().strokeBorder(StudioPalette.ink, lineWidth: 1).allowsHitTesting(false))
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
                                    Text(theme == .studio ? "复古窗口 · 奶油粉彩 · 实时投屏" : "轻盈留白 · 原生玻璃")
                                        .font(.system(.caption)).foregroundStyle(Palette.dim)
                                }
                                Spacer()
                                Image(systemName: selection == theme.rawValue ? "checkmark.circle.fill" : "circle")
                                    .font(.system(.title3))
                            }
                        }
                        .foregroundStyle(Palette.ink)
                        .padding(14)
                        .background(StudioPalette.white)
                        .overlay(Rectangle().strokeBorder(selection == theme.rawValue ? Palette.blue : Palette.line,
                                                          lineWidth: selection == theme.rawValue ? 2 : 1))
                    }
                    .buttonStyle(.plain)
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
                HStack { Rectangle().fill(studio ? StudioPalette.lilac : Color(hex: 0xE4E6EB))
                    .frame(width: 112, height: 8); Spacer() }
                HStack { Spacer(); Rectangle().fill(studio ? StudioPalette.pink : Color(hex: 0x34363B))
                    .frame(width: 85, height: 15) }
                HStack { Rectangle().fill(studio ? StudioPalette.mint : Color.white).frame(height: 17) }
            }
            .padding(12)
        }
        .accessibilityHidden(true)
    }
}
