import SwiftUI
import Combine
import UIKit

/// 页面骨架。底栏交给系统的 TabView —— iOS 26 会给它铺成浮动胶囊，
/// 按下变成玻璃透镜、能把下面的图标放大，扔着滑也能跟手，松手才换页；
/// 往下滚还会自己收起来。这些都不用我们画。
struct RootView: View {

    @StateObject private var store = AppStore()
    @State private var tab: AppTab = .chat
    @State private var projectionMinimized = false
    @State private var projectionExpanded = false
    @State private var showStudioBoot = VisualTheme.isStudio
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(VisualTheme.storageKey) private var visualTheme = VisualTheme.near.rawValue
    @Environment(\.scenePhase) private var phase
    /// 上一次真正在后台过（`inactive` 不算）。下拉通知中心、来电、切 App 过程中
    /// 都会先 `.inactive` 再 `.active`，那不是「回前台」，不该触发重连
    @State private var wasBackground = false
    /// 回前台那趟对齐（connect + restoreRunningState）的句柄。连续抖动只留最后一次
    @State private var foregroundTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            tabs
            if showStudioBoot && visualTheme == VisualTheme.studio.rawValue {
                StudioBoot().zIndex(4)
                    .onTapGesture { showStudioBoot = false }
                    .task {
                        try? await Task.sleep(nanoseconds: 560_000_000)
                        guard !Task.isCancelled else { return }
                        withAnimation(reduceMotion ? nil : Motion.spring(response: 0.26, dampingFraction: 0.9)) {
                            showStudioBoot = false
                        }
                    }
            }

            // 会话列表还是全屏盖上来，它不属于任何一个 tab
            if store.showSessions {
                SessionsView(store: store, openSettings: openSettings, close: closeSessions)
                    .environmentObject(EngineState.shared)
                    .transition(.move(edge: .leading))
                    .zIndex(5)
            }
        }
        .animation(Motion.spring(response: 0.26, dampingFraction: 0.82), value: store.showSessions)
        .preferredColorScheme(.light)
        // 形态那个 tab 只是块跳板：一落到它身上就切形态，然后立刻弹回会话
        .onChange(of: tab) { newValue in
            guard newValue == .her else { return }
            store.toggleFaceMode()
            // 在同一轮里改 tab 本身，SwiftUI 会报 "Modifying state during view update"，
            // 那次更新还可能被整个丢掉。挪到下一轮再弹回去
            DispatchQueue.main.async { tab = .chat }
        }
        // 前后台要记着：只有真在后台才发通知，人在看着屏幕就别吵
        .onChange(of: phase) { p in
            AppVisibility.isForeground = (p == .active)
            NearLog.log("scene", "phase -> \(Self.phaseName(p)) wasBackground=\(wasBackground)")
            switch p {
            case .background:
                wasBackground = true
                foregroundTask?.cancel()
                foregroundTask = nil
                // 争取几十秒把会话写完，别让写入卡在被挂起的半路
                BackgroundKeeper.shared.enterBackground()
                // 切后台那一刻记一笔链路状态：回来卡死时对照用
                NearLog.log("scene", "background: ws=\(EngineChatService.shared.linkReport) engine=\(NearEngine.shared.phase.rawValue)")
            default:
                BackgroundKeeper.shared.enterForeground()
                // **只有「真从后台回来」才做那趟对齐。**
                //
                // `default` 以前把 `.inactive` 也包进来：下拉通知中心、来电、
                // 切 App 的一瞬间都会 `.active → .inactive → .active`，每次都
                // 开一个 Task 去 `connect()` + `restoreRunningState()` ——
                // 几个 Task 叠着排队，`refreshSessions(force: true)` 串行等
                // 15 秒超时，界面上就是主人说的「切个后台回来直接卡住，
                // 只有加载圈在转」。现在只认 `.active` 且之前真进过后台
                guard p == .active, wasBackground else { return }
                wasBackground = false

                // 先取消上一趟没跑完的，只留最后一次（连抖几下不堆任务）
                foregroundTask?.cancel()
                // **回到前台先看一眼信箱。**
                //
                // 从 Siri / 快捷指令进来时 App 可能是"已经活着、被拉到前台"，
                // 而不是冷启动 —— 那样 `.task` 早就跑完了，不会再调一次 `drainBus`。
                // 不在这儿补一手，那句话就一直躺在信箱里
                foregroundTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    guard !Task.isCancelled else { return }
                    drainBus()
                // **回前台还要把「跟引擎的连接」重新对齐。**
                //
                // 后台期间 iOS 会把进程挂起、socket 被系统或引擎单方面 FIN 掉，
                // 而挂起时那条重连 Task 也跟着停了。回前台如果什么都不做：
                //   · 通道是死的，但 `connection` 还写着「已连接」
                //   · 引擎那边可能已经跑完一轮，界面还停在「思考中」
                // 表现就是主人说的：切出去回个微信，回来她就不说话了。
                //
                // 两件事按顺序做：**先连（它自己会重开订阅），再问状态**。
                // 反过来的话问状态用的是死通道，问了也白问（栽过一次）
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard !Task.isCancelled else { return }
                    NearLog.log("scene", "foreground: connect (ws=\(EngineChatService.shared.linkReport))")
                    EngineChatService.shared.connect()
                    if !store.sessionId.isEmpty {
                        NearLog.log("scene", "foreground: restoreRunningState begin")
                        await store.restoreRunningState(store.sessionId)
                        NearLog.log("scene", "foreground: restoreRunningState done cancelled=\(Task.isCancelled)")
                    } else {
                        NearLog.log("scene", "foreground: no sessionId")
                    }
                }
            }
        }
        .onAppear {
            AppVisibility.isForeground = (phase == .active)
            BackgroundKeeper.shared.enterForeground()
        }
        // 深链与快捷指令都落在这儿：near://settings/model、near://new、near://engine
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                await TaskDesk.shared.refreshAll()
                do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
            }
        }
        .onOpenURL { url in
            handle(url)
        }
        // 从快捷指令进来时 App 可能刚起，信箱里的东西得接一下
        .task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            drainBus()
        }
        // 这里不能再 ignoresSafeArea：要让 TabView 自己算安全区，底栏位置才对
    }

    /// 日志里用的 phase 名字（`ScenePhase` 不打印）
    private static func phaseName(_ p: ScenePhase) -> String {
        switch p {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }

    /// near://new              开新会话
    /// near://engine           进引擎界面
    /// near://settings/model   落到设置里某一页
    private func handle(_ url: URL) {
        guard url.scheme == "near" else { return }
        let host = (url.host ?? "").lowercased()
        switch host {
        case "new":
            store.startNewSession()
            tab = .chat
        case "engine":
            AppBus.shared.pendingOpenEngine = true
            drainBus()
        case "settings":
            let key = url.pathComponents.dropFirst().first ?? "home"
            store.settingsEntry[.more] = key
            store.settingsNonce[.more, default: 0] += 1
            tab = .more
            store.showSessions = false
        default:
            tab = .chat
        }
    }

    private func drainBus() {
        let bus = AppBus.shared.drain()
        if bus.newSession { store.startNewSession(); tab = .chat }
        // **意图递过来的话有两个入口，都得看。**
        //
        // `AppBus.pendingAsk` 是深链 / 老路径；`AskBridge.takeQuestion()`
        // 是 Siri 意图那条（它还要在同一处等回复）。以前只读前者，
        // 从 Siri 说的那句话到这儿就丢了
        let fromIntent = AskBridge.shared.takeQuestion()
        if let ask = fromIntent ?? bus.ask, !ask.isEmpty {
            store.input = ask
            store.send()
            tab = .chat
        }
        if bus.openEngine { AppBus.shared.pendingOpenEngine = false; tab = .chat }
        if let s = bus.settings {
            store.settingsEntry[.more] = s
            store.settingsNonce[.more, default: 0] += 1
            tab = .more
        }
    }

    private var tabs: some View {
        Group {
            if visualTheme == VisualTheme.studio.rawValue {
                studioTabs
            } else if #available(iOS 26.0, *) {
                // 往下滚就把底栏收起来，对应之前手写的 chromeHidden
                baseTabs.tabBarMinimizeBehavior(.onScrollDown)
            } else {
                baseTabs
            }
        }
    }

    private var studioTabs: some View {
        VStack(spacing: 0) {
            Group {
                switch tab {
                case .chat, .her:
                    ChatView(store: store, openSettings: openSettings, projectionMinimized: $projectionMinimized,
                             expandProjection: { projectionExpanded = true })
                case .look:
                    SettingsView(store: store, entry: store.settingsEntry[.look] ?? "character",
                                 close: { tab = .chat })
                        .id(store.settingsNonce[.look] ?? 0)
                case .more:
                    SettingsView(store: store, entry: store.settingsEntry[.more] ?? "home",
                                 close: { tab = .chat })
                        .id(store.settingsNonce[.more] ?? 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 4) {
                StudioMenu {
                    Button("JINE") { tab = .chat }
                    Button("会话列表") { tab = .chat; store.showSessions = true }
                    Button("角色设置") { tab = .look }
                    Button("控制面板") { tab = .more }
                } label: {
                    Text("开始").font(.studio()).foregroundStyle(StudioPalette.ink)
                        .frame(width: 46, height: 34).background(StudioPanel(fill: StudioPalette.silver))
                }
                studioTab("JINE", glyph: .chat, target: .chat)
                studioTab("角色", glyph: .heart, target: .look)
                studioTab("设置", glyph: .gear, target: .more)
                TimelineView(.everyMinute) { tick in
                    Text(tick.date, style: .time).font(.studio(12)).foregroundStyle(StudioPalette.ink)
                }
                    .padding(.horizontal, 6).frame(height: 34).background(StudioPanel(recessed: true))
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(StudioPalette.silver)
            .overlay(alignment: .top) { StudioPalette.pink.frame(height: 2) }
        }
        .overlayPreferenceValue(StudioDock.self) { anchor in
            StudioProjection(dock: anchor, minimized: $projectionMinimized, expanded: $projectionExpanded)
        }
        .fullScreenCover(isPresented: $projectionExpanded) {
            BrowserFullView(close: { projectionExpanded = false })
        }
        .background(StudioWallpaper().ignoresSafeArea())
        .tint(StudioPalette.cyan)
        .font(.studio())
    }

    private func studioTab(_ title: String, glyph: StudioGlyph, target: AppTab) -> some View {
        Button {
            Haptics.select()
            tab = target
        } label: {
            HStack(spacing: 2) {
                StudioIcon(glyph: glyph, size: 12)
                Text(title).font(.studio(12))
            }
            .foregroundStyle(StudioPalette.ink)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(StudioPanel(fill: tab == target ? StudioPalette.paper : StudioPalette.silver,
                                    recessed: tab == target))
        }
        .buttonStyle(StudioPress())
        .accessibilityAddTraits(tab == target ? .isSelected : [])
    }

    private var baseTabs: some View {
        Group {
            if #available(iOS 18.0, *) {
                // 用新版 Tab 语法：给形态键一个 search role，系统会把它单独摆成右边一颗圆，
                // 主胶囊自动靠左 —— 就是抖音那种「左胶囊 + 右圆」的排法
                TabView(selection: $tab) {
                    Tab("会话", systemImage: "bubble.left", value: AppTab.chat) {
                        ChatView(store: store, openSettings: openSettings)
                    }
                    Tab("角色", systemImage: "slider.horizontal.3", value: AppTab.look) {
                        SettingsView(store: store,
                                     entry: store.settingsEntry[.look] ?? "character",
                                     close: { tab = .chat })
                            .id(store.settingsNonce[.look] ?? 0)
                    }
                    Tab("设置", systemImage: "gearshape", value: AppTab.more) {
                        SettingsView(store: store,
                                     entry: store.settingsEntry[.more] ?? "home",
                                     close: { tab = .chat })
                            .id(store.settingsNonce[.more] ?? 0)
                    }
                    Tab("形态",
                        systemImage: store.faceMode
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right",
                        value: AppTab.her) {
                        // 它不是一个页面：落上来就切形态，然后立刻回会话
                        Color.clear
                    }
                }
            } else {
                TabView(selection: $tab) {
                    ChatView(store: store, openSettings: openSettings)
                        .tabItem { Label("会话", systemImage: "bubble.left") }
                        .tag(AppTab.chat)

                    SettingsView(store: store,
                                 entry: store.settingsEntry[.look] ?? "character",
                                 close: { tab = .chat })
                        .id(store.settingsNonce[.look] ?? 0)
                        .tabItem { Label("角色", systemImage: "slider.horizontal.3") }
                        .tag(AppTab.look)

                    SettingsView(store: store,
                                 entry: store.settingsEntry[.more] ?? "home",
                                 close: { tab = .chat })
                        .id(store.settingsNonce[.more] ?? 0)
                        .tabItem { Label("设置", systemImage: "gearshape") }
                        .tag(AppTab.more)

                    Color.clear
                        .tabItem {
                            Label("形态", systemImage: store.faceMode
                                    ? "arrow.down.right.and.arrow.up.left"
                                    : "arrow.up.left.and.arrow.down.right")
                        }
                        .tag(AppTab.her)
                }
            }
        }
    }

    private func openSettings(_ key: String) {
        // 角色那页归「角色」这个 tab，其余都进设置。
        // 以前这里把 key 直接丢了，所以不管点什么都是首页 —— 点「模型」永远到不了模型页
        let target: AppTab = (key == "character") ? .look : .more
        store.settingsEntry[target] = key
        store.settingsNonce[target, default: 0] += 1
        tab = target
        store.showSessions = false
    }

    private func closeSessions() {
        withAnimation(Motion.spring(response: 0.26, dampingFraction: 0.82)) {
            store.showSessions = false
        }
    }
}
