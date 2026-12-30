import SwiftUI
import Combine
import UIKit

/// iPhone 用系统底栏，iPad 复用 TabView 的页面状态，单独约束底栏的位置和宽度。
struct RootView: View {

    @StateObject private var store = AppStore.shared ?? AppStore()
    @State private var tab: AppTab = .chat
    @State private var padChatZoom = false
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    @State private var projectionExpanded = false
    @State private var showStudioBoot = VisualTheme.isStudio
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(VisualTheme.storageKey) private var visualTheme = VisualTheme.near.rawValue
    @Environment(\.scenePhase) private var phase
    /// 上一次真正在后台过（`inactive` 不算）。下拉通知中心、来电、切 App 过程中
    /// 都会先 `.inactive` 再 `.active`，那不是「回前台」，不该触发重连
    @State private var wasBackground = false
    @State private var newSessionBlocked = false
    /// 回前台那趟对齐（connect + restoreRunningState）的句柄。连续抖动只留最后一次
    @State private var foregroundTask: Task<Void, Never>?
    @State private var activityRoute: Task<Void, Never>?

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
        .alert("已保留当前会话", isPresented: $newSessionBlocked) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("请先处理未发送的文字和附件，或等待当前任务和会话加载结束，再新建会话。")
        }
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
            if p != .active { NearTunnelCheck.shared.leaveForeground() }
            if store.busy || NearSpeaker.shared.isSpeaking {
                store.refreshLiveActivity()
            } else {
                NearLiveActivity.shared.reconcile()
            }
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
                    if store.engineConnection == .offline {
                        NearEngine.shared.recheck()
                        EngineChatService.shared.connect()
                    } else {
                        EngineChatService.shared.checkConnection()
                    }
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
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            NearTunnelCheck.shared.cancel(reason: "设备即将锁定")
        }
        .onReceive(NearSpeaker.shared.$playbackPhase.removeDuplicates()) { value in
            NearLiveActivity.shared.reading(value, sessionId: store.sessionId, name: store.sessionName)
        }
        .onOpenURL { url in
            activityRoute?.cancel()
            handle(url)
        }
        // 意图在后台递话进来：不用等回前台，立刻就接
        .onReceive(NotificationCenter.default.publisher(for: .nearAskQueued)) { _ in
            drainBus()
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

    @MainActor
    private func openActivity(_ url: URL) {
        tab = .chat
        projectionExpanded = false
        store.showJobsSheet = false
        store.showSessions = false
        guard let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name == "session" })?.value,
              !id.isEmpty, id != store.sessionId else { return }
        let generation = store.sessionGeneration
        activityRoute = Task { @MainActor in
            defer { if !Task.isCancelled { activityRoute = nil } }
            guard !Task.isCancelled else { return }
            if !EngineState.shared.sessions.contains(where: { $0.id == id }) {
                let ready = await ShortcutEntry.shared.waitForEngine()
                guard !Task.isCancelled, generation == store.sessionGeneration else { return }
                guard ready else { store.approvalNotice = "引擎尚未连接，暂时无法恢复会话。"; return }
                await EngineState.shared.refreshSessions(force: true)
            }
            guard !Task.isCancelled, generation == store.sessionGeneration, tab == .chat,
                  id != store.sessionId else { return }
            guard !store.hasExternalEntryDraft, !store.busy, store.openingSession == nil else {
                store.approvalNotice = "已保留当前任务和草稿，请稍后再切换会话。"
                return
            }
            guard let row = EngineState.shared.sessions.first(where: { $0.id == id }) else {
                store.approvalNotice = "当前引擎未找到这条会话。"
                return
            }
            store.openEngineSession(row)
        }
    }

    /// near://new              开新会话
    /// near://engine           进引擎界面
    /// near://settings/model   落到设置里某一页
    @MainActor
    private func handle(_ url: URL) {
        guard url.scheme == "near" else { return }
        let host = (url.host ?? "").lowercased()
        switch host {
        case "chat": openActivity(url)
        case "new":
            AppBus.shared.pendingNewSession = true
            drainBus()
        case "tasks":
            AppBus.shared.pendingTasks = true
            drainBus()
        case "engine":
            AppBus.shared.pendingOpenEngine = true
            drainBus()
        case "settings":
            let key = url.pathComponents.dropFirst().first ?? "home"
            openSettings(key)
        default:
            tab = .chat
        }
    }

    @MainActor
    private func drainBus() {
        let bus = AppBus.shared.drain()
        if bus.tasks || bus.newSession {
            projectionExpanded = false
            store.showSessions = false
            tab = .chat
            store.showJobsSheet = bus.tasks
        }
        if bus.newSession {
            if store.hasExternalEntryDraft || store.busy || store.openingSession != nil {
                newSessionBlocked = true
            } else {
                store.startNewSession()
            }
        }
        // **意图递过来的话有两个入口，都得看。**
        //
        // `AppBus.pendingAsk` 是深链 / 老路径；`AskBridge.takeQuestion()`
        // 是 Siri 意图那条（它还要在同一处等回复）。以前只读前者，
        // 从 Siri 说的那句话到这儿就丢了
        let fromIntent = AskBridge.shared.takeQuestion()
        let ask = fromIntent?.text ?? bus.ask ?? ""
        if !ask.isEmpty {
            tab = .chat
            ShortcutEntry.shared.submit(ask, ticket: fromIntent?.ticket)
        }
        if bus.openEngine { openSettings("engine") }
        if let s = bus.settings { openSettings(s) }
    }
}

@MainActor
final class ShortcutEntry {
    static let shared = ShortcutEntry()
    private var askTask: Task<Void, Never>?
    private var pendingTicket: Int?
    private var startingVoice = false
    struct ForegroundRequired: LocalizedError {
        let message: String
        let request: UUID
        let generation: Int
        var errorDescription: String? { message }
    }
    private var voiceStartError: Error?
    private var requestID = UUID()

    func resume(_ pending: ForegroundRequired) async throws {
        try Task.checkCancellation()
        guard pending.request == requestID, pending.generation == AppStore.shared?.sessionGeneration,
              !NearEar.shared.isListening else { throw CancellationError() }
        try await start()
    }

    func stop(finishSentence: Bool = false) {
        requestID = UUID()
        if startingVoice {
            askTask?.cancel()
            askTask = nil
            startingVoice = false
        }
        if finishSentence && NearEar.shared.continuous { NearEar.shared.finishContinuous() }
        else { AppStore.shared?.stopContinuousVoice() }
    }

    func start() async throws {
        if NearEar.shared.continuous {
            if NearEar.shared.capturing && NearEar.shared.receivedInput { return }
            guard !startingVoice else { throw failure("连续语音正在启动。") }
            AppStore.shared?.stopContinuousVoice()
        }
        guard NearEar.canRecord else { throw failure("请先在 near 内授权麦克风，使用系统连发时还需授权语音识别。") }
        guard askTask == nil, !NearEar.shared.isListening else {
            throw failure("正在处理其他语音或快捷指令，请稍后重试。")
        }
        voiceStartError = nil
        submit("", ticket: nil)
        if let task = askTask {
            await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
            if task.isCancelled {
                if askTask == task { stop() }
                throw CancellationError()
            }
        }
        if let error = voiceStartError { throw error }
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "Near.Voice", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    // 冷启动时 NearApp 在首帧之后才安装、启动引擎。此时直接刷新会话会因
    // baseUrl 尚未生成而失败，直接开麦则可能丢掉第一句。
    @MainActor
    fileprivate func waitForEngine() async -> Bool {
        let engine = NearEngine.shared
        let chat = EngineChatService.shared
        if engine.phase == .running, chat.connection == .offline { chat.connect() }
        let states = engine.$phase.combineLatest(chat.$connection)
            .filter { phase, link in phase == .error || (phase == .running && link.isUsable) }
            .timeout(.seconds(60), scheduler: RunLoop.main)
        for await (phase, _) in states.values {
            return phase == .running && chat.isAvailable
        }
        return false
    }

    func submit(_ ask: String, ticket: Int?) {
        requestID = UUID()
        let store = AppStore.shared ?? AppStore()
        let startVoice = ask.isEmpty
        askTask?.cancel()
        if let previous = pendingTicket {
            AskBridge.shared.deliver("请求已被新消息替换。", for: previous)
        }
        pendingTicket = ticket
        startingVoice = startVoice
        let target = ticket != nil || startVoice ? ShortcutSessionStore.target : ""
        let generation = store.sessionGeneration
        askTask = Task { @MainActor [self] in
            guard !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled {
                    pendingTicket = nil
                    startingVoice = false
                    askTask = nil
                }
            }
            @MainActor func reject(_ reason: String) {
                if let ticket { AskBridge.shared.deliver(reason, for: ticket) }
                else if startVoice { voiceStartError = failure(reason) }
                else { store.approvalNotice = reason }
            }
            let changed = startVoice ? "会话已切换，请重新开启连续语音。" : "会话已切换，问题没有发送。"
            let draftWarning = "输入框里有未发送的草稿，请处理后再试。"
            if startVoice {
                guard !store.hasExternalEntryDraft else { reject(draftWarning); return }
                let ready = await waitForEngine()
                guard !Task.isCancelled else { return }
                guard ready else {
                    reject("本机引擎尚未连接，请到设置检查引擎状态。")
                    return
                }
            }
            guard !store.hasExternalEntryDraft else {
                reject(draftWarning)
                return
            }
            guard store.sessionGeneration == generation else {
                reject(changed)
                return
            }
            if let ticket, !AskBridge.shared.isWaiting(for: ticket) { return }
            if !target.isEmpty, target != store.sessionId {
                if !EngineState.shared.sessions.contains(where: { $0.id == target }) {
                    await EngineState.shared.refreshSessions(force: true)
                    guard !Task.isCancelled else { return }
                    if let ticket, !AskBridge.shared.isWaiting(for: ticket) { return }
                    guard store.sessionGeneration == generation else {
                        reject(changed)
                        return
                    }
                    guard !store.hasExternalEntryDraft else { reject(draftWarning); return }
                }
                guard !store.busy else {
                    reject("当前任务还在执行，未切换到快捷指令会话。")
                    return
                }
                guard let row = EngineState.shared.sessions.first(where: { $0.id == target }) else {
                    if EngineState.shared.lastError != nil {
                        reject("暂时无法读取会话列表，请检查引擎连接后再试。")
                        return
                    }
                    reject("找不到指定的快捷指令会话，请刷新会话列表或重新选择。")
                    return
                }
                store.openEngineSession(row)
            }
            // 切换开始时 ID 就已写入，即使 ID 相同也要等加载完成。
            let openedGeneration = store.sessionGeneration
            let opening = store.openingSession
            await opening?.value
            guard !Task.isCancelled else { return }
            if let ticket, !AskBridge.shared.isWaiting(for: ticket) { return }
            guard opening?.isCancelled != true, store.sessionGeneration == openedGeneration,
                  target.isEmpty || store.sessionId == target else {
                reject(changed)
                return
            }
            if let error = store.historyError, opening != nil || !target.isEmpty {
                reject("会话加载失败：\(error)")
                return
            }
            guard !store.hasExternalEntryDraft else {
                reject(draftWarning)
                return
            }
            if startVoice {
                guard !NearEar.shared.isListening else {
                    if !NearEar.shared.continuous { reject("请先结束当前的单次语音输入。") }
                    return
                }
                do {
                    try Task.checkCancellation()
                    guard store.sessionGeneration == openedGeneration, !store.hasExternalEntryDraft,
                          !NearEar.shared.isListening else { reject(changed); return }
                    // 前台录音不依赖实时活动。后台无法展示录音状态时，沿用系统的前台确认流程。
                    if AppVisibility.isForeground {
                        try? VoiceActivity.begin(foreground: true)
                    } else {
                        do { try VoiceActivity.begin() }
                        catch {
                            voiceStartError = ForegroundRequired(message: error.localizedDescription,
                                                                 request: requestID, generation: openedGeneration)
                            return
                        }
                    }
                    let ear = NearEar.shared
                    ear.shortcutStarting = true
                    defer { ear.shortcutStarting = false }
                    store.startContinuousVoice()
                    guard ear.capturing else {
                        store.stopContinuousVoice()
                        VoiceActivity.end()
                        let message = ear.notice ?? "无法启动录音"
                        if ear.needsForeground {
                            voiceStartError = ForegroundRequired(message: message, request: requestID, generation: openedGeneration)
                        } else {
                            reject(message)
                        }
                        return
                    }
                    // 后台不等场景激活。音频引擎启动成功也可能没有输入，等到首个非空缓冲才确认。
                    let recording = ear.recordingID
                    for _ in 0..<40 {
                        if Task.isCancelled || recording != ear.recordingID || ear.receivedInput { break }
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                    guard recording == ear.recordingID, ear.continuous else {
                        reject(ear.notice ?? "连续语音已停止")
                        return
                    }
                    guard !Task.isCancelled, ear.capturing, ear.receivedInput else {
                        store.stopContinuousVoice()
                        reject("麦克风没有返回音频，请检查通话或其他录音占用")
                        return
                    }
                    NearLog.log("asr", "快捷指令录音已收到音频")
                } catch { reject(error.localizedDescription) }
            } else {
                store.input = ask
                store.send(siriTicket: ticket)
            }
        }
    }
}

extension RootView {

    // 设备类型在窗口生命周期内不变。不要把两份 TabView、平板底栏和
    // GeometryReader 一起编进手机首屏的 _ConditionalContent 类型。
    private var tabs: AnyView {
        if isPad { return AnyView(padTabs) }
        if visualTheme == VisualTheme.studio.rawValue { return AnyView(studioTabs) }
        return AnyView(baseTabs)
    }

    private var padTabs: some View {
        Group {
            if visualTheme == VisualTheme.studio.rawValue {
                studioTabs
            } else {
                VStack(spacing: 0) {
                    baseTabs
                    if tab != .chat { padTabBar }
                }
                .background { AppBackground() }
            }
        }
        .onChange(of: visualTheme) { _ in padChatZoom = false }
    }

    private var chatPage: AnyView {
        if !isPad {
            return AnyView(PhoneChat(store: store, openSettings: openSettings,
                                     expandProjection: { projectionExpanded = true }))
        }
        return AnyView(GeometryReader { window in
            ChatView(store: store, openSettings: openSettings, chatZoom: $padChatZoom,
                     expandProjection: { projectionExpanded = true },
                     padLayout: PadChatLayout(size: window.size), padNavigation: padTabBar)
        })
    }

    // 手机的最大化状态只影响聊天页，不重算根视图和底栏。
    private struct PhoneChat: View {
        let store: AppStore
        let openSettings: (String) -> Void
        let expandProjection: () -> Void
        @State private var zoom = false

        var body: some View {
            ChatView(store: store, openSettings: openSettings, chatZoom: $zoom,
                     expandProjection: expandProjection)
        }
    }

    // iPadOS 18 的系统标签栏会移到顶部，与聊天工具栏争用同一位置。
    private var padTabBar: PadTabBar { PadTabBar(store: store, tab: $tab) }

    struct PadTabBar: View {
        @ObservedObject var store: AppStore
        @Binding var tab: AppTab

        var body: some View {
            HStack(spacing: 0) {
                padTab(.chat, "会话", "bubble.left")
                padTab(.look, "角色", "slider.horizontal.3")
                padTab(.more, "设置", "gearshape")
                padTab(.her, "形态", store.faceMode
                       ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .padding(4)
            .glassCapsule()
            .frame(maxWidth: 480)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
        }

        private func padTab(_ target: AppTab, _ title: String, _ symbol: String) -> some View {
            Button {
                if target == .her {
                    store.toggleFaceMode()
                    tab = .chat
                } else {
                    tab = target
                }
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: symbol).font(.body)
                    Text(title).font(.caption2).lineLimit(1)
                }
                .foregroundStyle(tab == target ? Palette.ink : Palette.dim)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background {
                    if tab == target { Capsule().fill(Palette.ink.opacity(0.09)) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(tab == target ? .isSelected : [])
        }
    }

    private func settingsPage(_ target: AppTab) -> AnyView {
        let page = SettingsView(store: store, entry: store.settingsEntry[target] ?? (target == .look ? "character" : "home"),
                                close: { tab = .chat })
            .id(store.settingsNonce[target] ?? 0)
        guard isPad else { return AnyView(page) }
        return AnyView(page.frame(maxWidth: 820).toolbar(.hidden, for: .tabBar))
    }

    private var studioTabs: some View {
        VStack(spacing: 0) {
            Group {
                switch tab {
                case .chat, .her:
                    chatPage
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
        }
        .fullScreenCover(isPresented: $projectionExpanded) {
            BrowserFullView(close: { projectionExpanded = false })
        }
        .background(StudioWallpaper().ignoresSafeArea())
        .tint(StudioPalette.cyan)
        .font(.studio())
    }

    private var baseTabs: some View {
        Group {
            if #available(iOS 18.0, *) {
                TabView(selection: $tab) {
                    Tab("会话", systemImage: "bubble.left", value: AppTab.chat) {
                        chatPage
                    }
                    Tab("角色", systemImage: "slider.horizontal.3", value: AppTab.look) {
                        settingsPage(.look)
                    }
                    Tab("设置", systemImage: "gearshape", value: AppTab.more) {
                        settingsPage(.more)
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
                    chatPage
                        .tabItem { Label("会话", systemImage: "bubble.left") }
                        .tag(AppTab.chat)

                    settingsPage(.look)
                        .tabItem { Label("角色", systemImage: "slider.horizontal.3") }
                        .tag(AppTab.look)

                    settingsPage(.more)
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
        .tint(Palette.ink)
    }

    private func openSettings(_ key: String) {
        projectionExpanded = false
        store.showJobsSheet = false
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
