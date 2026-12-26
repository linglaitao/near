import SwiftUI

enum StudioApp: Hashable {
    case live, jine, tasks, web, sessions, music
    case job(String), session(String)

    static let icons: [Self] = [.live, .jine, .tasks, .web, .sessions, .music]
    var glyph: StudioGlyph {
        switch self {
        case .live: return .heart
        case .web: return .web
        case .sessions: return .folder
        case .tasks, .job: return .menu
        case .music: return .note
        default: return .chat
        }
    }
}

private struct StudioPane: Identifiable {
    let id: StudioApp
    var minimized = false
    var zoomed = false
    var rect: CGRect?
    var cascade = 0

    func frame(in area: CGSize, move: CGSize = .zero, resize: CGSize = .zero) -> CGRect {
        if zoomed { return CGRect(origin: .zero, size: area) }
        let w = area.width, h = area.height
        let d = CGFloat(cascade % 4) * 12
        let base: CGRect
        if let rect { base = rect }
        else if id == .live {
            base = CGRect(x: 51, y: 4, width: w - 102, height: h - 8)
        } else if id == .web {
            base = CGRect(x: w * 0.46, y: 3, width: w * 0.53, height: h - 6)
        } else {
            base = CGRect(x: 20 + d, y: 3 + d, width: min(340, w * 0.72), height: min(270, h * 0.81))
        }
        let x = min(max(0, w - 156), max(0, base.minX))
        let y = min(max(0, h - 98), max(0, base.minY))
        let width = min(w - x, max(156, base.width + resize.width))
        let height = min(h - y, max(98, base.height + resize.height))
        return CGRect(x: min(w - width, max(0, x + move.width)),
                      y: min(h - height, max(0, y + move.height)), width: width, height: height)
    }
}

struct StudioDesktop<Tasks: View>: View {
    @ObservedObject var store: AppStore
    @Binding var showTasks: Bool
    let settings: (String) -> Void
    let rename: () -> Void
    let browse: () -> Void
    @ViewBuilder var tasks: (String?) -> Tasks
    @ObservedObject private var jobs = NearJobs.shared
    @ObservedObject private var desk = TaskDesk.shared
    @ObservedObject private var engine = EngineState.shared
    @ObservedObject private var browser = NearBrowser.shared
    @AppStorage("near.studio.activity") private var activity = true
    @State private var stack = [StudioPane(id: .live)]
    @State private var selected: StudioApp?
    @State private var menu = false

    private var active: StudioApp? { stack.last(where: { !$0.minimized })?.id }
    private var processes: [StudioApp] {
        let open = stack.map(\.id)
        let background = jobs.jobs.filter(\.isLive).map { StudioApp.job($0.id) }
        let agents = desk.bookmarks.filter { $0.parent != nil }.map { StudioApp.session($0.id) }
        return open + (background + agents).filter { !open.contains($0) }
    }

    private func title(_ app: StudioApp) -> String {
        switch app {
        case .live: return "LIVE · " + store.sessionName
        case .jine: return "JINE"
        case .tasks: return "任务管理器"
        case .web: return "浏览器"
        case .sessions: return "会话"
        case .music: return "Apple Music"
        case .job(let id): return jobs.jobs.first { $0.id == id }?.label ?? "后台任务"
        case .session(let id):
            if let agent = desk.bookmarks.first(where: { $0.id == id && $0.parent != nil }) {
                return agent.role + "分身"
            }
            return engine.sessions.first { $0.id == id }?.displayTitle ?? String(id.prefix(12))
        }
    }

    private func open(_ app: StudioApp) {
        menu = false
        if app == .web {
            browser.folded = false
            if !browser.previewShown { browser.showPreview() }
        }
        if active == app { return }
        var pane = StudioPane(id: app, cascade: stack.count)
        if let i = stack.firstIndex(where: { $0.id == app }) { pane = stack.remove(at: i) }
        pane.minimized = false
        stack.append(pane)
    }

    private func update(_ app: StudioApp, _ change: (inout StudioPane) -> Void) {
        guard let i = stack.firstIndex(where: { $0.id == app }) else { return }
        change(&stack[i])
    }

    private func close(_ app: StudioApp) {
        stack.removeAll { $0.id == app }
        if app == .web { browser.dismissPreview() }
        if app == .tasks { showTasks = false }
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    StudioWallpaper()
                    Color.clear.contentShape(Rectangle()).onTapGesture { selected = nil }
                    shortcuts
                    ForEach(stack) { pane in
                        if !pane.minimized {
                            window(pane, size: geo.size)
                        }
                    }
                    if browser.folded && browser.previewShown && browser.hasPage {
                        Button { browser.folded = false; open(.web) } label: {
                            Image(systemName: "globe").font(.title2).frame(width: 44, height: 44)
                                .background(StudioPalette.raised, in: Circle())
                        }.accessibilityLabel("展开浏览器")
                        .studioContext {
                            Button("展开浏览器") { browser.folded = false; open(.web) }
                            Button("关闭小窗") { close(.web) }
                        }
                        .padding(8).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    }
                    if menu {
                        Color.black.opacity(0.001).onTapGesture { menu = false }.zIndex(10000)
                        start.frame(maxHeight: .infinity, alignment: .bottom).zIndex(10001)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .clipped()
            }
            taskbar
        }
        .font(.studio(12)).foregroundStyle(StudioPalette.ink).buttonStyle(StudioPress())
        .onAppear {
            if showTasks { open(.tasks); showTasks = false }
        }
        .onChange(of: showTasks) { value in
            if value { open(.tasks); showTasks = false }
        }
        .onChange(of: browser.pageOpenTick) { _ in
            if browser.previewShown && !browser.folded { open(.web) }
        }
        .onChange(of: browser.previewShown) { if !$0 { stack.removeAll { $0.id == .web } } }
    }

    private var shortcuts: some View {
        HStack(spacing: 0) {
            ForEach(0..<2, id: \.self) { column in
                if column == 1 { Spacer(minLength: 0) }
                VStack(spacing: 0) {
                    ForEach(StudioApp.icons.dropFirst(column * 3).prefix(3), id: \.self) { app in
                        VStack(spacing: 2) {
                            StudioIcon(glyph: app.glyph, size: 18, color: .white)
                                .padding(3).background(app == .live ? Color(hex: 0xD91B79) : StudioPalette.cyan)
                                .overlay(Rectangle().strokeBorder(StudioPalette.edge))
                                .shadow(color: StudioPalette.muted.opacity(0.4), radius: 0, x: 2, y: 2)
                            Text(app == .live ? "直播" : app == .music ? "音乐" : title(app))
                                .lineLimit(1).minimumScaleFactor(0.7)
                                .foregroundStyle(selected == app ? Color.white : StudioPalette.ink)
                                .background(selected == app ? StudioPalette.cyan : Color.clear)
                        }
                        .frame(width: 49).frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { open(app) }
                        .onTapGesture { selected = app }
                        .accessibilityElement(children: .combine)
                        .accessibilityAction { open(app) }
                    }
                }.frame(maxHeight: 195)
            }
        }
    }

    private var start: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(StudioApp.icons, id: \.self) { app in
                    Button { open(app) } label: {
                        HStack { StudioIcon(glyph: app.glyph); Text(title(app)).lineLimit(1) }
                            .frame(maxWidth: .infinity, minHeight: 29, alignment: .leading)
                    }
                }
                Divider()
                Button(activity ? "隐藏工作弹幕" : "显示工作弹幕") { activity.toggle(); menu = false }.padding(.vertical, 7)
                Button("修改会话名") { menu = false; rename() }.padding(.vertical, 7)
                Button("角色设置") { menu = false; settings("character") }.padding(.vertical, 7)
                Button("控制面板") { menu = false; settings("home") }.padding(.vertical, 7)
            }.padding(7)
        }.frame(width: 158).frame(maxHeight: 318).background(StudioPanel(fill: StudioPalette.raised))
    }

    private var taskbar: some View {
        HStack(spacing: 3) {
            Button { menu.toggle() } label: {
                HStack(spacing: 3) { StudioIcon(glyph: .star, size: 11); Text("开始") }
                    .frame(width: 52, height: 27).background(StudioPanel(fill: StudioPalette.title, recessed: menu))
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(processes, id: \.self) { app in
                        Button {
                            if active == app { update(app) { $0.minimized = true } }
                            else { open(app) }
                        } label: {
                            HStack(spacing: 4) {
                                StudioIcon(glyph: app.glyph, size: 12)
                                Text(title(app)).lineLimit(1)
                            }.padding(.horizontal, 6).frame(maxWidth: 105, minHeight: 27)
                                .background(StudioPanel(fill: active == app ? StudioPalette.ocean : StudioPalette.title,
                                                        recessed: active == app))
                        }
                    }
                }
            }
            TimelineView(.everyMinute) { tick in
                Text(tick.date, style: .time).lineLimit(1).fixedSize()
            }.padding(.horizontal, 6).frame(height: 27).background(StudioPanel(recessed: true))
        }.padding(2).frame(height: 31).background(Color(hex: 0xDCCFE8))
    }


    private func window(_ pane: StudioPane, size: CGSize) -> some View {
        let app = pane.id
        return StudioFrame(pane: pane, size: size, title: title(app), focused: app == active,
                           focus: { open(app) },
                           minimize: {
                               if app == .web { browser.folded = true }
                               update(app) { $0.minimized = true }
                           },
                           zoom: { open(app); update(app) { $0.zoomed.toggle() } },
                           close: { close(app) },
                           save: { rect in update(app) { $0.rect = rect } }) {
            switch app {
            case .live: StudioStage(store: store)
            case .web: StudioWeb(browse: browse)
            case .music: StudioMusic()
            case .tasks: tasks(nil)
            case .job(let id): tasks(id)
            case .sessions:
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        Button("管理会话…") { store.showSessions = true }.padding(6)
                        ForEach(engine.sessions) { row in
                            Button { open(.session(row.id)) } label: {
                                HStack { StudioIcon(glyph: .chat, size: 12); Text(row.displayTitle).lineLimit(2) }
                                    .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(StudioPanel(fill: StudioPalette.ocean))
                            }
                        }
                    }.padding(5)
                }.task { await engine.refreshSessions() }
            case .jine:
                StudioConversation(store: store, id: store.sessionId).id(store.sessionId)
            case .session(let id):
                StudioConversation(store: store, id: id)
            }
        }
        .zIndex(Double((stack.firstIndex { $0.id == app } ?? 0) + 1))
    }
}

private struct StudioFrame<Content: View>: View {
    let pane: StudioPane
    let size: CGSize
    let title: String
    let focused: Bool
    let focus: () -> Void
    let minimize: () -> Void
    let zoom: () -> Void
    let close: () -> Void
    let save: (CGRect) -> Void
    @ViewBuilder var content: () -> Content
    @GestureState private var translation = CGSize.zero
    @GestureState private var resize = CGSize.zero

    var body: some View {
        let rect = pane.frame(in: size, move: translation, resize: resize)
        // 调整窗口时只改变外框，在松手后一次性更新 WKWebView 的视口。
        let webSize = pane.frame(in: size).size
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 4) {
                    StudioIcon(glyph: pane.id.glyph, size: 11, color: .white)
                    Text(title).lineLimit(1)
                }.padding(.leading, 5).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                        .updating($translation) { value, state, _ in state = value.translation }
                        .onEnded { if !pane.zoomed { save(pane.frame(in: size, move: $0.translation)) } })
                    .onTapGesture(count: 2, perform: zoom)
                Button(action: minimize) { StudioKey(glyph: .minus) }.accessibilityLabel("最小化")
                Button(action: zoom) { StudioKey(glyph: pane.zoomed ? .restore : .zoom) }
                    .accessibilityLabel(pane.zoomed ? "还原" : "最大化")
                Button(action: close) { StudioKey(glyph: .close) }.accessibilityLabel("关闭")
            }.frame(height: 26)
                .background(focused ? Color(hex: 0x323299) : Color(hex: 0x766A92))
            content()
                .frame(width: pane.id == .web ? max(1, webSize.width - 4) : nil,
                       height: pane.id == .web ? max(1, webSize.height - 30) : nil)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).clipped()
        }
        .frame(width: max(0, rect.width - 4), height: max(0, rect.height - 4))
        .modifier(StudioWindow(animateOpening: false))
        .overlay(alignment: .bottomTrailing) {
            if !pane.zoomed {
                Image(systemName: "arrow.down.right").font(.system(size: 10, weight: .bold))
                    .frame(width: 14, height: 14).background(StudioPalette.rim)
                    .frame(width: 27, height: 27, alignment: .bottomTrailing)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .updating($resize) { value, state, _ in state = value.translation }
                        .onEnded { save(pane.frame(in: size, resize: $0.translation)) })
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in if !focused { focus() } })
        .position(x: rect.midX, y: rect.midY)
    }
}

private struct StudioWeb: View {
    let browse: () -> Void
    @ObservedObject private var browser = NearBrowser.shared
    @State private var address = ""
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                TextField("网址", text: $address).textInputAutocapitalization(.never)
                    .keyboardType(.URL).onSubmit(navigate)
                Button("转到", action: navigate)
                Button("全屏", action: browse)
            }.padding(5)
            GeometryReader { box in
                let scale = min(1, max(0.01, box.size.width / 390))
                NearBrowserSurface(previewScale: scale)
                    .frame(width: max(1, box.size.width / scale), height: max(1, box.size.height / scale))
                    .scaleEffect(scale, anchor: .topLeading)
            }.clipped()
        }
        .onAppear { address = browser.url }
        .onChange(of: browser.url) { address = $0 }
    }

    private func navigate() {
        let url = address
        Task { _ = await browser.open(url) }
    }
}
