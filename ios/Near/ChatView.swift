import SwiftUI
import WebKit
import UIKit
import Combine
import AVFoundation
import PhotosUI
import UniformTypeIdentifiers

/// 屏幕尺寸与安全区。灵动岛机型顶部是 59，刘海是 47，
/// 拿到的值明显偏小（有些窗口的 safeAreaInsets 是半成品）就按 59 兜底，宁可往下一点也别被岛压住
///
/// **要缓存。** 这几个值原来每次访问都扫一遍 `connectedScenes` 再挑 keyWindow ——
/// 而 `bubbleMaxWidth` 是**每渲染一个气泡**都要读一次 `Screen.width`：
/// 一屏二三十条气泡就是二三十次场景遍历，全是同一帧里的重复劳动。
/// 只上 iPhone、竖屏不变，所以一次算好就够；真要变（旋转 / 分屏）调 `refresh()`
enum Screen {
    private static var cachedWindow: UIWindow?

    static var window: UIWindow? {
        if let w = cachedWindow, w.windowScene != nil { return w }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for s in scenes {
            if let w = s.windows.first(where: { $0.isKeyWindow }) {
                cachedWindow = w
                return w
            }
        }
        let fallback = scenes.first?.windows.first
        if let fallback { cachedWindow = fallback }
        return fallback
    }

    /// 缓存作废（窗口换了 / 旋转了 / 安全区变了时调）
    static func refresh() { cachedWindow = nil }

    static var bounds: CGRect {
        window?.bounds ?? UIScreen.main.bounds
    }

    static var insets: UIEdgeInsets {
        // iPad 分屏和浮动窗口的顶部可能只有 24pt，甚至为零。
        if UIDevice.current.userInterfaceIdiom == .pad { return window?.safeAreaInsets ?? .zero }
        if let i = window?.safeAreaInsets, i.top >= 44 {
            return i
        }
        // 拿不到就按灵动岛最狠的那档兜底，宁可底下多让一点也不顶着岛
        return UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)
    }

    static var width: CGFloat { bounds.width }
    static var height: CGFloat { bounds.height }
    static var top: CGFloat { insets.top }
    static var bottom: CGFloat { max(insets.bottom, 20) }
}

struct ChatView: View {

    @ObservedObject var store: AppStore
    @Environment(\.displayScale) private var displayScale
    var openSettings: (String) -> Void
    @Binding var chatZoom: Bool
    var expandProjection: () -> Void = {}
    var padLayout: PadChatLayout? = nil
    var padNavigation: RootView.PadTabBar? = nil

    /// 引擎状态得盯着，起来了顶栏才长那颗入口
    @ObservedObject private var engine = NearEngine.shared
    /// 后台任务名单（`job/list` 流推来的整份）。状态行那颗胶囊和任务页都读它
    @ObservedObject private var jobs = NearJobs.shared
    /// 语音输入（麦克风）
    @ObservedObject private var ear = NearEar.shared
    /// 点小窗 → 展开内置浏览器那一页。
    ///
    /// **不再在这里观察 `NearBrowser`**：小窗每 2 秒拍一张页面快照、写一次
    /// `@Published thumbnail`，ChatView 观察它就会让整张聊天页每 2 秒全量
    /// 重算（`rows` 是 O(items) 计算属性，长会话直接卡）。观察和快照循环
    /// 都搬进 `BrowserThumbView` 自己了
    @State private var showBrowser = false
    @AppStorage(VisualTheme.storageKey) private var visualTheme = VisualTheme.near.rawValue
    private var studioTheme: Bool { visualTheme == VisualTheme.studio.rawValue }
    @State private var showEngineUI = false

    private var engineReady: Bool {
        engine.phase == .running && engine.baseUrl != nil
    }

    @State private var showPlus = false
    @GestureState(resetTransaction: Transaction(animation: Motion.close)) private var sheetPull: CGFloat = 0
    /// 上下文用量明细那张 sheet（顶栏胶囊点开）
    @State private var showUsageSheet = false
    @State private var showWorkbench = false
    @State private var pendingContext = false
    /// 后台任务名单那一页（点状态行胶囊打开）
    private var showJobsSheet: Bool {
        get { store.showJobsSheet }
        nonmutating set { store.showJobsSheet = newValue }
    }
    @State private var showModePanel = false
    @State private var showWorkspacePicker = false
    /// 加号面板里「模型」「访问模式」就地展开，不跳设置页
    @State private var expandModels = false
    /// 思考程度那一栏展没展开
    @State private var expandEffort = false

    /// 思考程度四档。引擎侧 `reasoningEffort` 是自由字符串，空串 = 交给它自己挑
    static let effortOptions = ["", "low", "medium", "high"]

    /// 档位 → 人话
    static func effortLabel(_ value: String?) -> String {
        switch value ?? "" {
        case "low": return "低"
        case "medium": return "中"
        case "high": return "高"
        default: return "不指定"
        }
    }

    @State private var expandModes = false
    @State private var kbHeight: CGFloat = 0
    @State private var phoneLandscape = UIDevice.current.orientation.isLandscape
    // 只有手机直播间的横屏才切换到纯桌面。iPad 始终按分配到的窗口排版。
    private var isLandscape: Bool { padLayout == nil && phoneLandscape }
    // 只在跟随意图变化时更新视图，滚动增量留在引用里。
    @State private var following = true
    private final class ScrollYRef {
        var value: CGFloat = 0
        var viewportSize = CGSize.zero
        /// 18+ 读滚动阶段，旧系统用拖动手势。
        var userDriving = false
        var atBottom = true
        /// 点了「一键到底」、程序正在滚：中途那一串距离不许把 followBottom 反写掉
        var jumpingToBottom = false
    }
    @State private var scrollYRef = ScrollYRef()
    /// 离底就显示悬浮箭头，翻远后菜单也提供同一操作。
    @State private var showJumpArrow = false
    @State private var showJumpBottom = false
    /// 两个入口共用 messageLayer 的 ScrollViewProxy。
    @State private var jumpBottomTick = 0

    /// 「选择文本」页要摊开的那一段。
    ///
    /// **用 `sheet(item:)`，不用 `@State String` + `isPresented`。**
    /// 后者是「先赋值、再置 true」两步，真机上出现过 sheet 拿到空串的情况
    /// （截图上就是「这条没有正文可选」，可气泡明明有字）。
    /// 把内容本身当成 item 传，赋值和呈现是同一件事，没有先后
    @State private var selectingText: SelectingText?
    /// 点了思考那一行之后要摊开的全文
    @State private var inspectThinking: ThinkingSheetText?
    /// 点了「分享为图片」之后要交给系统分享面板的那张图
    @State private var sharePNG: SharedPNG?
    /// 哪些工具组被点开了。默认全折叠成一行标题
    @State private var openToolGroups: Set<UUID> = []
    /// 哪些「轮」被点开过。轮内所有步骤共享一个展开状态 ——
    /// 不记的话每来一片正文整块都会重折回去
    @State private var openTurns: Set<UUID> = []
    /// 主人**手动点过**的轮，记下他想要的开/关。
    /// 自动行为（跑着摊开、跑完折起）只在没被主人碰过时才动手 ——
    /// 否则手动一收、下一帧引擎又推一行进来就又被撑开，主人点了也白点
    @State private var userToggled: [UUID: Bool] = [:]
    /// 点开某一条工具：弹一张独立面板看全文。
    ///
    /// 为什么不做成内联摊开：命令可以几十行，摊在消息流里会把整页挤变形，
    /// 而且上下文的阅读节奏全断了。独立面板关掉就回去，谁也不打扰谁
    @State private var inspectTool: ToolLine? = nil
    /// 改会话名
    @State private var showRename = false
    @State private var renameDraft = ""
    /// 一句轻提示，两秒自己消失
    @State private var toastText: String? = nil
    /// 排队等显示的提示。现在有十几处直接给 `toastText` 赋值的老代码，
    /// 它们各起一个定时器会互相清掉；队列让"多条一起来"变成"一句一句放"
    @State private var toastQueue: [String] = []
    /// 选文件 / 选照片
    @State private var showFilePicker = false
    @State private var showPhotoPicker = false
    @State private var showCamera = false
    @State private var photoItem: [PhotosPickerItem] = []
    /// 已经挂上来、还没发出去的东西
    private var attachments: [Attachment] {
        get { store.draftAttachments }
        nonmutating set { store.draftAttachments = newValue }
    }
    @Namespace private var plusNS
    @StateObject private var bridge = Live2DBridge()
    @FocusState private var inputFocused: Bool

    private var chatLeading: CGFloat {
        guard let padLayout, !chatZoom else { return 0 }
        if studioTheme {
            if jineHidden || jineMinimized { return 0 }
        } else if !store.showCharacter { return 0 }
        return padLayout.stageColumn
    }

    private var pageWidth: CGFloat {
        guard let padLayout else { return .infinity }
        if chatLeading > 0 || (studioTheme && (jineHidden || jineMinimized)) { return padLayout.width }
        return min(padLayout.width, 760)
    }

    @State private var tightStage = false
    private var compactStage: Bool { chatZoom || isLandscape || !store.showCharacter || stageH < 60 || tightStage }

    private func fitStage(_ height: CGFloat) {
        // 键盘和附件卡片同时出现时优先保留可滚动的消息区。测量输入栏以上的可用高度，
        // 不读消息内容高度，避免角色收起后又立刻展开。
        let expanded = stageTop + (store.faceMode ? faceSize + 38 : stageH + 58)
        let compact = padLayout == nil && height > 0 && height < expanded + 135
        if tightStage != compact { tightStage = compact }
    }
    private var stageH: CGFloat {
        padLayout?.stageHeight(inColumn: chatLeading > 0) ?? min(232, max(128, Screen.height * 0.235))
    }
    private var faceSize: CGFloat {
        let preferred = CGFloat(store.role.faceSize)
        return padLayout == nil ? preferred : min(preferred, stageH)
    }
    private var stageTop: CGFloat {
        let offset = store.faceMode ? max(10, CGFloat(store.role.faceTop)) : 8
        if padLayout != nil { return chatLeading > 0 ? min(42, offset) : 54 }
        return Screen.top + offset
    }
    private var stageBottom: CGFloat {
        if padLayout != nil {
            if compactStage || chatLeading > 0 { return 54 }
            return stageTop + (store.faceMode ? faceSize : stageH) + 12
        }
        if compactStage { return Screen.top + 52 }
        return stageTop + (store.faceMode ? faceSize + 38 : stageH + 58)
    }
    @State private var attachmentHint: String?

    private var composerBottom: CGFloat { studioTheme ? 4 : 12 }
    /// 现在这一句到底走哪儿。三个条件跟 AppStore.send() 里那条判断保持一致
    private var engineMode: Bool {
        store.useLocalEngine && EngineChatService.shared.isAvailable && NearEngine.shared.phase == .running
    }

    /// 模型那一行显示什么。
    ///
    /// 走引擎时显示引擎真正在用的那个模型名（`agent-default-model.model`），
    /// 不是笼统写「本机引擎」—— 那样主人根本看不出现在是哪个模型，
    /// 也没法判断点进去该选哪个
    private var modelLine: String {
        engineMode ? store.modelTitle : ChatService.shared.displayName
    }

    /// 模型清单要画几行。空清单也算一行（那一行是「引擎没给清单」的说明字）。
    ///
    /// **为什么需要它**：`ScrollView` 竖直方向没有固有高度 —— 只给
    /// `.frame(maxHeight: 320)` 它会被上界压住、又没有被内容撑起，最后塌成 0，
    /// 一行都不显示。所以高度必须自己算成确定值（见 `plusSheet`）
    private var modelRowCount: Int {
        engineMode ? max(store.modelCatalog.count, 1) : ModelChoice.all.count
    }

    /// 权限档清单要画几行。空清单也是一行（「档位未读到」）
    private var modeRowCount: Int {
        max(AgentMode.all.count, 1)
    }

    // 首次打开时，外层修饰符的临时值还在栈上，内层又要实例化整棵视图的
    // 泛型元数据。这里让 SwiftUI 分开求各层的 body。只用于固定的页面层，
    // 不包消息行，保留 LazyVStack 的身份与复用。
    // 闭包只捕获当前快照，不把整份 ChatView 内联到每一层修饰符的值里。
    private struct ChatPanels: View {
        let owner: () -> ChatView
        var body: some View { owner().chatPanels }
    }

    // 浮层只提供锚点。列表在自己的坐标系里解析它们，不把量到的高度回写给浮层。
    private struct MessageChrome: PreferenceKey {
        struct Value {
            var headers: [Anchor<CGPoint>] = []
            var input: Anchor<CGPoint>?
            var reading: Anchor<CGRect>?
        }

        static var defaultValue: Value { Value() }

        static func reduce(value: inout Value, nextValue: () -> Value) {
            let next = nextValue()
            value.headers.append(contentsOf: next.headers)
            value.input = next.input ?? value.input
            value.reading = next.reading ?? value.reading
        }
    }

    private struct MessageLayout {
        let size: CGSize
        let top: CGFloat
        let bottom: CGFloat

        var visibleSize: CGSize {
            CGSize(width: size.width, height: max(0, size.height - top - bottom))
        }

        // 17 起顶部交给系统滚动边距，16 把同一段距离放在首行前。
        var topMargin: CGFloat {
            if #available(iOS 17.0, *) { return top }
            return 0
        }

        var contentHeight: CGFloat { max(0, size.height - topMargin) }

        init(_ viewport: GeometryProxy, chrome: MessageChrome.Value) {
            size = viewport.size
            let header = chrome.headers.map { viewport[$0].y }.max()
            top = header.map { max(0, $0 + 8) } ?? 0
            // 输入区本身已避让 tab 栏和键盘。朗读按钮不显示时可能仍有一个零高的锚点。
            var edge = chrome.input.map { viewport[$0].y } ?? size.height
            if let reading = chrome.reading.map({ viewport[$0] }), reading.height > 0 {
                edge = min(edge, reading.minY)
            }
            bottom = max(0, size.height - edge)
        }
    }

    private struct ChatPage: View {
        let owner: () -> ChatView
        var body: some View {
            let chat = owner()
            ZStack {
                if chat.padLayout == nil { chat.phoneContent } else { PadPage(owner: owner) }
            }
            .backgroundPreferenceValue(MessageChrome.self) { chrome in
                if !chat.studioTheme {
                    // 滚动视口延伸到控件背后，只有键盘会缩短视口。
                    chat.messageLayer(under: chrome)
                        .padding(.leading, chat.chatLeading)
                        .frame(maxWidth: chat.pageWidth)
                        .ignoresSafeArea(.container, edges: .vertical)
                }
            }
            .background { AppBackground() }
        }
    }

    // 让手机布局的条件类型只引用 PadPage，不包含另一整套输入栏。
    private struct PadPage: View {
        let owner: () -> ChatView
        var body: some View { owner().padContent }
    }

    private struct ChatStage: View {
        let owner: () -> ChatView
        var body: some View {
            let chat = owner()
            if chat.studioTheme {
                chat.studioPageContent
            } else {
                GeometryReader { bounds in
                    chat.standardPageContent
                        .frame(width: bounds.size.width, height: bounds.size.height)
                        .onAppear { chat.fitStage(bounds.size.height) }
                        .onChange(of: bounds.size) { chat.fitStage($0.height) }
                }
            }
        }
    }

    private struct StageControls: View {
        let owner: () -> ChatView
        var body: some View { owner().stageControls }
    }

    private var chatPanels: some View {
        // 手机顶栏自己按 Screen.top 定位，输入条仍遵守系统底栏和键盘安全区。
        ChatPage { self }
            .ignoresSafeArea(.container, edges: padLayout == nil ? .top : [])
            // 面板在输入条和消息列表外面，遮罩才能覆盖两者。
            .overlay {
                ZStack {
                    if showPlus {
                        plusSheet
                    }
                    if showModePanel {
                        modePanel
                    }
                    if showWorkspacePicker {
                        workspacePicker
                    }
                }
                .ignoresSafeArea()
            }
            // 跟手走这一条：simultaneousGesture 是「和别人的手势一起识别」，
            // 不会把滚动抢走（.gesture 才会抢，以前踩的就是那个坑）。
            // GazeTracker 那套挂在 window 上的 pan 留着当后备，
            // 但它是 UIKit 手势 + 场景查找，绕了一圈反而最可能拿不到手指
            .simultaneousGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { v in
                        guard !studioTheme else { return }
                        bridge.gaze(v.location,
                                    in: CGSize(width: Screen.width, height: Screen.height))
                    }
            )
        .onAppear {
            Task { @MainActor in SpeechModelDownload.shared.prepare() }
            let t = GazeTracker.shared
            t.install()
            t.onMove = { p in
                guard !studioTheme else { return }
                bridge.gaze(p, in: CGSize(width: Screen.width, height: Screen.height))
            }
            t.onTap = { p in
                guard !studioTheme else { return }
                bridge.gaze(p, in: CGSize(width: Screen.width, height: Screen.height))
                // **圆脸模式别再发 pat。**
                //
                // 圆脸时 `Live2DView` 是 `allowsHitTesting(true)`，手指能直接进到
                // WebView，网页那边的 `bindInput` 自己判得出「按在脸上」。
                // 这里再发一次就是同一个动作走两遍：bumpTouch 连加两次，
                // 戳两下就跳到「别摸啦」，看着像她莫名其妙发脾气。
                // （`Live2DScript.face` 那边会同步把 `nativeTap` 关掉，让网页接管）
                if store.faceMode || studioTheme || chatZoom { return }
                // 全身模式下 WebView 不接触摸（`allowsHitTesting(isFace)`），
                // 摸她这条只能由原生补 —— 判据跟网页 `stampPart` 保持一致
                // 用当前角色视图换算坐标，分屏缩放后点右栏消息不会触发摸头。
                guard let web = bridge.web, let window = web.window else { return }
                let hit = web.convert(p, from: window)
                guard web.bounds.contains(hit), hit.y < web.bounds.height * 0.62 else { return }
                if padLayout == nil && p.y <= Screen.top + 56 { return }
                let head = hit.y < web.bounds.height * 0.30
                bridge.send("window.dshNear && dshNear.pat('\(head ? "head" : "body")')")
            }
        }
        .sheet(item: $inspectTool) { line in
            ToolInspector(line: line, cwd: store.currentWorkspace)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $selectingText) { sel in
            NavigationStack {
                // 之前桥的是 UITextView + isScrollEnabled = true。
                // 那条路在真机上必死：UITextView 开着滚动就拿不到固有高度，
                // SwiftUI 给它算出来的是 0 —— 整页只剩白底和顶上一条线。
                // 「让它自己滚」正是病因，不是解法。
                //
                // 现在退回纯 SwiftUI：这一页是独立页面，没有 contextMenu 抢长按，
                // Text + textSelection 就是系统原生选择，还自动跟动态字体走。
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if sel.text.isEmpty {
                            Text("这条没有正文可选")
                                .font(.footnote)
                                .foregroundStyle(Palette.dimFaint)
                                .padding(.top, 24)
                        } else {
                            SelectionText(text: sel.text)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 48)
                }
                .navigationTitle("选择文本")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("完成") { selectingText = nil }
                    }
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("全选复制") {
                            UIPasteboard.general.string = sel.text
                            selectingText = nil
                        }
                    }
                }
            }
        }
        .sheet(item: $sharePNG) { s in
            ActivityView(items: [UIImage(data: s.data) ?? UIImage()])
        }
        // 思考全文：一行摘要点开，摊在这张 sheet 里（照 fish-pocket）
        .sheet(item: $inspectThinking) { t in
            thinkingSheet(t)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        // **上下文用量明细**（顶栏那个百分比胶囊点开）。
        // 全部照 `EnginePermission.shared.usage` 的引擎真值 ——
        // 本地一个字不算：没读到的字段显示「—」，不写 0
        .sheet(isPresented: $showWorkbench, onDismiss: {
            if pendingContext {
                pendingContext = false
                showUsageSheet = true
            }
        }) {
            WorkbenchView(store: store) {
                pendingContext = true
                showWorkbench = false
            }
        }
        .sheet(isPresented: $showUsageSheet) {
            usageSheet(store.usageDetail)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        // **后台任务名单**（状态行那颗「N 个后台任务运行中」点开）。
        // 整份来自引擎 `job/list` 的 rows 帧 —— 状态只报引擎给的，不自己推
        .sheet(isPresented: Binding(get: { !studioTheme && showJobsSheet }, set: { showJobsSheet = $0 })) {
            standardJobsSheet
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    var body: some View {
        ChatPanels { self }
        .onChange(of: store.sessionGeneration) { _ in
            if ear.isListening && !ear.continuous { ear.stop() }
            // 旧会话停在历史中间时，新会话仍应从最新消息开始。
            scrollYRef = ScrollYRef()
            following = true
            showJumpArrow = false
            showJumpBottom = false
            attachmentHint = nil
            toastQueue.removeAll()
            toastText = nil
        }
        // 审批怎么收场的（超时 / 送不回去）要当场说出来 ——
        // 卡片一收就没下文的话，用户只会觉得「刚那下点了没用」
        //
        // **清理动作要挪出视图更新周期。** 直接在 `onChange` 里改 `store` 的
        // `@Published` 就是「在视图更新期间发布变更」，SwiftUI 会警告，
        // 而且这一轮 body 可能被丢弃再重算一遍 —— 弹一下、抖一下，
        // 后面接的又是两次 WebView 的 updateUIView
        // 三条提示（审批 / 提问卡 / 插话）都进同一个 toast 通道。
        //
        // **不能各写各的 `toastText`。** 三条 onChange 各设一个"两秒后清空"的
        // 定时器，撞在一起就是：后一条把前一条顶掉，而前一条的定时器照样在跑，
        // 两秒后把后一条也清了 —— 屏幕上那句闪一下就没了，谁也不知道出了什么事。
        // `pushToast` 统一管队列和定时器：排队、一次只显示一条
        .onChange(of: store.approvalNotice) { v in
            guard let v, !v.isEmpty else { return }
            // **清空必须挪到下一拍。** 这些 onChange 是在视图更新周期里跑的，
            // 原地 `store.approvalNotice = nil` 会再发一次 ObservableObjectPublisher，
            // 把这一轮更新又打回去 —— 一层套一层的栈就是这个（崩溃日志：
            // `Published.subscript.setter` → `ObservableObjectPublisher.send` →
            // `AttributeInvalidatingSubscriber` → `GraphHost.flushTransactions`，
            // 最后 `Thread stack size exceeded due to excessive recursion`）
            Task { @MainActor in
                if store.approvalNotice != nil { store.approvalNotice = nil }
            }
            pushToast(v)
        }
        // 提问卡的收场同理：撤回了 / 超时了 / 没送回去，都要说一声
        .onChange(of: store.userQuestionNotice) { v in
            guard let v, !v.isEmpty else { return }
            Task { @MainActor in
                if store.userQuestionNotice != nil { store.userQuestionNotice = nil }
            }
            pushToast(v)
        }
        // 插话成功：同一通道，内容轻 —— 它不是"出事了"，
        // 只是告诉主人这句塞进当前轮了
        .onChange(of: store.steerNotice) { v in
            guard let v, !v.isEmpty else { return }
            Task { @MainActor in
                if store.steerNotice != nil { store.steerNotice = nil }
            }
            pushToast(v)
        }
        // 离开聊天页就把 window 上那两条手势摘掉：不摘的话在设置页、会话列表
        // 点一下还会往 Live2D 发 pat，闭包也把 bridge / store 钉在内存里
        .onDisappear {
            if ear.isListening && !ear.continuous { ear.stop() }
            GazeTracker.shared.uninstall()
        }
        .fullScreenCover(isPresented: $showEngineUI) {
            EngineWebPage(engine: engine, close: { showEngineUI = false })
        }
        // **内置浏览器（全屏网页）** —— 小窗点开、AI 打开页面都走这里。
        // 以前这里包的是 `BrowserPage`（设置风格那张卡片检视页），
        // 主人说「在小窗点开别直接进设置」—— 换成只显示网页本身的 `BrowserFullView`
        .fullScreenCover(isPresented: $showBrowser) {
            BrowserFullView(close: { showBrowser = false })
        }
        // **AI 打开浏览器：只出右下角小窗，不弹全屏**。
        // 2026-12-18 主人：「ai用浏览器自动出来小窗不要一整个页面糊上来」。
        // 小窗本来就是 `hasPage` 驱动（`BrowserThumbView`），这里不再把
        // `showBrowser` 置 true —— 全屏留给主人自己点小窗进去
        .fileImporter(isPresented: $showFilePicker, documentTypes: [.data, .content]) { result in
            handleFileResult(result)
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem,
                      maxSelectionCount: nil, selectionBehavior: .ordered, matching: .images)
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { img in
                if let data = img.jpegData(compressionQuality: 0.82) {
                    attachments.append(Attachment(name: "拍照", imageData: data))
                    attachmentHint = nil
                }
            }
            .ignoresSafeArea()
        }
        .onChange(of: photoItem) { _ in
            loadPickedPhoto()
        }
        .modifier(StudioEditWindow(title: "会话名", prompt: "新会话", presented: $showRename,
                        value: $renameDraft, message: "轻点会话名也能改，空白就当没填。") {
            store.renameSession(renameDraft)
        })
        // 一句消失后接着放队列里的下一句。放在这儿而不是在 pushToast 里起定时器：
        // 老的十几处直接给 `toastText` 赋值的地方也能自动接上队，不用一处一处改
        .onChange(of: toastText) { v in
            guard v == nil, !toastQueue.isEmpty else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                showNextToast()
            }
        }
        .animation(Motion.spring(response: 0.32, dampingFraction: 0.85), value: toastText)
        .onReceive(NearSpeaker.shared.automaticFailure) { message in
            if AppVisibility.isForeground { pushToast(message) }
        }
        // 通知只切换输入条装饰间隙。失焦、键盘帧和安全区不再各发一次滚动。
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            guard let window = Screen.window else { return }
            let screen = (note.object as? UIScreen) ?? window.screen
            guard screen === window.screen else { return }
            let local = window.convert(frame, from: screen.coordinateSpace)
            let overlap = local.maxY >= window.bounds.maxY ? window.bounds.intersection(local).height : 0
            if (kbHeight > 0) != (overlap > 0) { kbHeight = overlap }
        }
    }

    // MARK: - 轻提示

    /// 把提示塞进队列。**忙碌时不抢屏**：当前那句显示完，`onChange` 会叫下一句。
    ///
    /// 为什么不在这个函数里起定时器：老的十几处直接给 `toastText` 赋值，
    /// 它们各自带一个 `onAppear` 的 1.8 秒定时器。两边都管定时器就会互相清掉 ——
    /// 后一句刚显示就被前一句的定时器抹掉，屏幕上闪一下什么都不剩。
    /// 现在只有一条规则：**谁写进 `toastText` 谁负责显示 1.8 秒，
    /// 队列只负责「下一句什么时候轮到」**
    @MainActor
    private func pushToast(_ text: String) {
        if toastText == nil && toastQueue.isEmpty {
            withAnimation(Motion.spring(response: 0.28, dampingFraction: 0.86)) { toastText = text }
        } else {
            toastQueue.append(text)
        }
    }

    /// 从队里取下一句放出来
    @MainActor
    private func showNextToast() {
        guard toastText == nil, !toastQueue.isEmpty else { return }
        let next = toastQueue.removeFirst()
        withAnimation(Motion.spring(response: 0.28, dampingFraction: 0.86)) { toastText = next }
    }

    // MARK: - 聊天布局

    private var readingControl: some View {
        StopReadingButton()
            .anchorPreference(key: MessageChrome.self, value: .bounds) { .init(reading: $0) }
    }

    // 舞台与输入条只分配浮层的空间，避免审批面板、投屏小窗盖到输入框上。
    private var phoneContent: some View {
        VStack(spacing: 0) {
            ChatStage { self }
            readingControl
            if !isLandscape || !studioTheme { composer }
        }
    }

    private var padContent: some View {
        VStack(spacing: 0) {
            ChatStage { self }
            VStack(spacing: 0) {
                readingControl
                composer
            }
            .padding(.leading, chatLeading)
            .layoutPriority(1)
            // 平板自绘底栏仅参与浮层排版，与消息列表没有父子布局关系。
            if !studioTheme && !chatZoom { padNavigation }
        }
        .frame(maxWidth: pageWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @State private var jineHidden = false
    @State private var jineMinimized = false

    private var studioPageContent: some View {
        GeometryReader { desktop in
            let desktopOnly = isLandscape && studioTheme
            let top: CGFloat = padLayout == nil ? Screen.top : 0
            let available = max(0, desktop.size.height - top)
            let fill = desktopOnly || jineHidden || jineMinimized
            let normal = padLayout == nil
                ? min(desktop.size.width * 3 / 5, max(0, available - 75))
                : min(400, available * 0.46)
            let layout = chatLeading > 0
                ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            let desktopHeight = desktopOnly || chatLeading > 0 ? available :
                fill ? max(0, available - 32) : chatZoom ? 0 : normal
            ZStack {
                layout {
                    StudioDesktop(store: store, showTasks: Binding(
                        get: { store.showJobsSheet },
                        set: { value in
                            if store.showJobsSheet && !value { chatZoom = false }
                            store.showJobsSheet = value
                        }), settings: openSettings,
                                  rename: { renameDraft = store.sessionName; showRename = true },
                                  browse: expandProjection) { id in
                        studioTasks(id)
                    }
                    .frame(width: chatLeading > 0 ? chatLeading : nil, height: desktopHeight)
                    .clipped()
                    if desktopOnly {
                        Spacer(minLength: 0)
                    } else if jineHidden {
                        Button("恢复 JINE") { jineHidden = false }
                            .font(.studio()).foregroundStyle(StudioPalette.ink)
                            .padding(8).background(StudioPanel(fill: StudioPalette.ocean))
                    } else {
                        jineWindow
                        if jineMinimized { Spacer(minLength: 0) }
                    }
                }
                .padding(.top, top)
                if !desktopOnly {
                    approvalLayer.padding(.leading, chatLeading).zIndex(30)
                    questionLayer.padding(.leading, chatLeading).zIndex(31)
                }
            }
        }
        .onChange(of: inputFocused) { focused in
            if focused { jineHidden = false; jineMinimized = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            guard padLayout == nil else { return }
            let orientation = UIDevice.current.orientation
            guard orientation.isPortrait || orientation.isLandscape else { return }
            let landscape = orientation.isLandscape
            guard landscape != isLandscape else { return }
            Screen.refresh()
            phoneLandscape = landscape
            if landscape && studioTheme {
                inputFocused = false
                showPlus = false
                showJobsSheet = false
                showModePanel = false
                showWorkspacePicker = false
            }
        }
    }

    private var jineWindow: some View {
        VStack(spacing: 0) {
            jineBar
            if !jineMinimized && store.isEmptySession {
                HStack(alignment: .top, spacing: 6) {
                    StudioArt.ame.frame(width: 28, height: 29)
                    Text("今天想一起做什么？")
                        .font(.studio(12)).foregroundStyle(StudioPalette.ink)
                        .padding(9).background(StudioBubble(mine: false))
                }.padding(9).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else if !jineMinimized {
                messageLayer
            }
        }
        .clipped().modifier(StudioWindow(animateOpening: false))
        .overlay {
            if chatZoom && store.showCharacter {
                StudioStage(store: store, characterOnly: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, 26)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private var jineBar: some View {
        HStack(spacing: 4) {
            StudioIcon(glyph: .chat, size: 12).padding(.leading, 7)
            if showJumpBottom && !jineMinimized {
                Menu { jumpBottomButton } label: { Text("JINE ▾") }
            } else {
                Text("JINE")
            }
            Spacer(minLength: 0)
            Button { showUsageSheet = true } label: {
                Text(store.usageFraction.map { "CTX \(Int(($0 * 100).rounded()))%" } ?? "CTX —")
                    .frame(minWidth: 58, minHeight: 26)
                    .background(StudioPanel(fill: StudioPalette.ocean))
            }.accessibilityLabel("查看上下文用量")
            Button { inputFocused = false; chatZoom = false; jineMinimized.toggle() } label: { StudioKey(glyph: .minus) }
                .accessibilityLabel(jineMinimized ? "恢复聊天" : "最小化聊天")
            Button { chatZoom.toggle(); jineMinimized = false } label: { StudioKey(glyph: .zoom) }
                .accessibilityLabel(chatZoom ? "还原聊天" : "最大化聊天")
            Button { chatZoom = false; jineHidden = true; jineMinimized = false; inputFocused = false } label: { StudioKey(glyph: .close) }
                .accessibilityLabel("关闭聊天窗口")
        }
        .buttonStyle(StudioPress()).font(.studio(12)).foregroundStyle(StudioPalette.ink)
        .frame(height: 26).background(StudioPalette.title)
    }

    private var standardPageContent: some View {
        ZStack(alignment: .top) {
            if store.isEmptySession && kbHeight == 0 && !isLandscape {
                emptyHero
                    .padding(.leading, chatLeading)
                    .padding(.top, stageBottom + 26)
                    .zIndex(2)
            }

            if store.showCharacter {
                // 全屏沿用同一份 Live2D，取景铺满聊天区，不占用列表高度。
                characterLayer
                    .padding(.trailing, chatLeading > 0 ? pageWidth - chatLeading : 0)
                    .opacity(compactStage && !chatZoom ? 0 : 1)
                    .allowsHitTesting(!compactStage)
                    .accessibilityHidden(compactStage)
                    .zIndex(3)
            }

            roleStatus
                .frame(minHeight: compactStage || padLayout != nil ? 48 : 54)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, chatLeading)
                .padding(.top, padLayout != nil ? 0 : compactStage ? Screen.top : stageBottom - 54)
                .anchorPreference(key: MessageChrome.self, value: .bottom) { .init(headers: [$0]) }
                .zIndex(4)

            // 模型没加载出来的时候以前是一片空背景，没有任何字 ——
            // 用户只会以为「就是这样设计的」。characterError 这个字段一直没人读
            if let err = store.characterError, !err.isEmpty, !compactStage {
                VStack(spacing: 8) {
                    Image(systemName: "person.crop.circle.badge.exclamationmark")
                        .font(.system(.title2, weight: .light))
                        .foregroundStyle(Palette.chevron)
                    Text("角色没加载出来")
                        .font(.system(.callout, weight: .medium))
                        .foregroundStyle(Palette.inkSoft)
                    Text(err)
                        .font(.system(.caption2))
                        .foregroundStyle(Palette.dim)
                        .lineLimit(3)
                        .multilineTextAlignment(.center)
                    Button("重试") {
                        Haptics.select()
                        store.characterError = nil
                        store.characterReady = false
                        bridge.ready = false
                        bridge.web?.reload()
                    }
                    .font(.system(.footnote, weight: .medium))
                    .foregroundStyle(Palette.blue)
                    .padding(.top, 2)
                }
                .padding(18)
                .contentCard(radius: 18)
                .padding(.horizontal, 44)
                .padding(.top, padLayout == nil ? Screen.top + 52 : stageTop)
                .padding(.trailing, chatLeading > 0 ? pageWidth - chatLeading : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .zIndex(5)
            }

            StageControls { self }
                .zIndex(6)
        }
        .toolbarBackground(.hidden, for: .tabBar)
        .toolbar(padLayout != nil || chatZoom ? .hidden : .visible, for: .tabBar)
        .animation(Motion.spring(response: 0.3, dampingFraction: 0.86), value: store.approval)
        .animation(Motion.spring(response: 0.3, dampingFraction: 0.86), value: store.userQuestion)
    }

    private var stageControls: some View {
        ZStack(alignment: .top) {
            topBar
                .padding(.leading, chatLeading)
                .anchorPreference(key: MessageChrome.self, value: .bottom) { .init(headers: [$0]) }
                .zIndex(10)

            // **浏览器小窗（右下角，照鱼袋的 BrowserThumbnail）。**
            //
            // 主人原话：「内置浏览器参考鱼袋的，ai 操控的时候显示个鼠标，
            // 打开网页右下角有小窗和鱼袋一样」。
            //
            // 小窗只在**有页面开着**时出现；点它摊开浏览器那一页。
            // 层级放在 topBar(10) 之下、消息层(2) 之上 → zIndex 6：
            // 它压消息（不然看不见），但不压顶栏和面板。
            //
            // **这里不再读 `browser`** —— 它自己是 `@ObservedObject`，
            // 读一下就等于把整张聊天页挂到那 2 秒一次的快照上（body 每 2 秒
            // 重算一遍，`rows` 又是个 O(items) 的计算属性）。可见性和快照
            // 都住在 `BrowserThumbView` 里，只有它自己重算
            browserThumb
                .zIndex(6)

            // 引擎在等一句「行不行」。不弹出来它就永远卡着，界面上看着像死机
            approvalLayer
                .padding(.leading, chatLeading)
                .zIndex(30)

            // 引擎的 `ask_user_question` 在等人答。优先级比审批再高一点：
            // 不答它，引擎连审批都走不到
            questionLayer
                .padding(.leading, chatLeading)
                .zIndex(31)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: - 浏览器小窗（右下角）

    /// **小窗 = 一张页面快照**（照鱼袋 `BrowserThumbnail`）。
    ///
    /// 112×140 的快照，轻点全屏，长按收纳或关闭预览。
    ///
    /// **只在有页面开着时才有**（`browser.hasPage`）—— 空 WebView 摆个小窗
    /// 只会让主人以为浏览器在跑
    private var browserThumb: some View {
        // **小窗抽成独立 View：它自己观察 NearBrowser。**
        //
        // 以前 `ChatView` 自己 `@ObservedObject browser`，而小窗每 2 秒拍一张
        // 快照写 `@Published thumbnail` → **整张聊天页的 body 每 2 秒重算一遍**
        // （rows 是 O(items) 的计算属性，一重算就全量扫）。现在快照只重算这个小窗
        BrowserThumbView(onTap: { showBrowser = true })
    }

    // MARK: - 角色

    private var characterLayer: some View {
        // 全屏临时用全身取景，还原时保留原来的圆脸或卡片偏好。
        let isFace = store.faceMode && !chatZoom
        let faceSide = faceSize
        // **大形态 = 上半屏一张圆角方块卡片**（主人 12-21：照 Muse 那种，跟苹果半屏 sheet 一样）
        let space = chatLeading > 0 ? chatLeading : (padLayout?.width ?? Screen.width)
        let cardW: CGFloat = min(max(0, space - 24), stageH * 1.75)
        let cardH: CGFloat = stageH
        let cardRadius: CGFloat = 22
        let side = isFace ? faceSide : cardW
        let boxH = isFace ? faceSide : cardH

        // 圆脸就老老实实用 Circle，别拿 RoundedRectangle 凑——半径算歪一点就露方角
        let shape: AnyShape = isFace
            ? AnyShape(Circle())
            : AnyShape(RoundedRectangle(cornerRadius: chatZoom ? 0 : cardRadius, style: .continuous))

        // 一个 WebView 从头用到尾，切形态只改 frame：不重建、不重新加载模型，所以能顺着动画变过去
        return ZStack(alignment: .top) {
            // 圆脸底下先垫一层渐变圆，跟设置页那个预览一模一样。
            // Live2D 的 canvas 是透明底，之前聊天页光秃秃一个圆浮在白背景上，
            // 脸边上什么都没有；设置页那圈浅蓝底 + 投影才是看着"精致"的原因
            if isFace && (store.isEmptySession || chatLeading > 0) {
                Circle()
                    .fill(LinearGradient(colors: [Palette.orbTop, Palette.orbBottom],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: side, height: side)
                    .shadow(color: Palette.shadow.opacity(0.14), radius: 17, x: 0, y: 12)
            } else if !isFace && !chatZoom && (store.isEmptySession || chatLeading > 0) {
                // **大形态那块「方块」**：上半屏一张圆角卡片，角色就住在这块里。
                // 以前是全屏透明立绘、下沿渐变淡出；现在收进方形卡片里（像 Muse /
                // 苹果的半屏 sheet）：24 边距 + 30 圆角 + 底下一点投影
                RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : cardRadius, style: .continuous)
                    .fill(LinearGradient(colors: [Palette.orbTop, Palette.orbBottom],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: cardW, height: cardH)
                    .shadow(color: Palette.shadow.opacity(0.14), radius: 18, x: 0, y: 10)
            }

            Live2DView(
                character: store.role.character,
                settings: store.role,
                command: store.command,
                faceMode: isFace,
                bridge: bridge,
                onReady: { _ in
                    store.characterReady = true
                    // 画出来了：把之前那条报错清掉
                    if store.characterError != nil { store.characterError = nil }
                },
                onTap: { _, _ in },
                onError: { store.characterError = $0 },
                onRecovered: { store.characterError = nil },
                onMeta: { m, e in
                    store.motions = m
                    store.expressions = e
                }
            )
            .frame(width: chatZoom ? nil : side, height: chatZoom ? nil : boxH)
            .frame(maxWidth: chatZoom ? .infinity : nil, maxHeight: chatZoom ? .infinity : nil)
            .overlay(
                shape.stroke(isFace ? Palette.borderCool : Palette.hairline.opacity(0.45),
                             lineWidth: chatZoom ? 0 : (isFace ? 2.5 : 1))
                    // 这层描边盖在 WebView 上面，Shape 的默认命中区是整块 path 内部 ——
                    // 不关掉的话手指全被它吃掉，WebView 一条触摸都收不到。
                    // 表现和「跟手坏了」一模一样，特别容易误判
                    .allowsHitTesting(false)
            )
            .shadow(color: Palette.shadow.opacity(isFace ? 0.12 : 0),
                    radius: isFace ? 12 : 0, x: 0, y: isFace ? 6 : 0)
            .mask(shape)
            // 圆脸形态得让她自己收触摸：live2d.js 里本来就绑着 pointermove /
            // pointerdown，触摸能进到那个 WebView，跟手和摸头就都由网页自己处理，
            // 原生一条都不用发。外面再挡一层的话手指永远到不了她身上
            // （之前「完全不跟手指」就卡在这里）。她只占中间一个小圆，挡不住多少滚动
            .allowsHitTesting(isFace)

        }
        .anchorPreference(key: MessageChrome.self, value: .bottom) { edge in
            // 分栏时角色在左侧，全屏时角色是背景，两者都不占消息列的顶部。
            .init(headers: compactStage || chatLeading > 0 ? [] : [edge])
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: chatZoom || chatLeading > 0 ? .center : .top)
        .padding(.top, chatZoom ? 0 : stageTop)
    }

    @ViewBuilder
    private var roleStatus: some View {
        if padLayout != nil || compactStage || store.faceMode {
            Button {
                renameDraft = store.sessionName
                showRename = true
            } label: {
                NamePill(title: store.sessionName,
                         status: faceStatus.isEmpty ? readiness : faceStatus, working: store.busy)
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("重命名会话")
            .padding(.horizontal, padLayout != nil || compactStage ? 114 : 20)
        } else {
            VStack(spacing: 3) {
                HStack(spacing: 6) {
                    Circle().fill(store.characterError != nil ? Palette.fail : store.characterReady ? Palette.ink : Palette.dim)
                        .frame(width: 7, height: 7)
                    Button {
                        renameDraft = store.sessionName
                        showRename = true
                    } label: {
                        Text(store.sessionName.isEmpty ? "新会话" : store.sessionName)
                            .font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("重命名会话")
                    if !store.busy {
                        Text(readiness)
                            .font(.caption).foregroundStyle(Palette.dim)
                    }
                }
                Text(faceStatus.isEmpty ? "待命中" : faceStatus)
                    .font(.caption).foregroundStyle(Palette.dim).lineLimit(1)
            }
            .foregroundStyle(Palette.ink)
            .glassCapsule()
            .padding(.horizontal, 16)
        }
    }

    /// 圆脸那行小字：她**正在干什么**。
    ///
    /// 只有真的在跑才有字，平时返回空串 —— 主人要的是「平时不显示下面那一行」。
    ///
    /// 两档，照他说的：
    ///   · 在想（`characterPhase == "thinking"`，或还没有工具在跑）→ 「思考中」
    ///   · 有工具在跑（`characterPhase == "tool"`）→ 「工作中」
    ///
    /// **秒数也挪到这儿了。** 以前它在底部 `statusDock` 那行「正在跑，用时 12 秒」，
    /// 而底部那一行跟输入条挤在一起、跑起来还一直跳 —— 主人说的
    /// 「正在跑跳秒」就是这个。现在只在这儿显示一次，底部那行不再写正在跑
    private var readiness: String {
        if !store.showCharacter { return "待命中" }
        return store.characterError != nil ? "加载失败" : store.characterReady ? "已就绪" : "加载中"
    }

    private var faceStatus: String {
        if !store.busy, let status = ear.recognitionStatus { return status }
        if store.stateKey == "waiting" || store.stateKey == "fail" { return store.stateText }
        guard store.busy else { return "" }
        let head: String
        switch store.characterPhase {
        case "tool": head = "工作中"
        case "writing": head = "正在回复"
        default: head = "思考中"
        }
        // 用时只在引擎真给了时间戳时才写（`elapsedKnown`）；不给就不写，
        // 免得摆个不动的死数字看着像卡死
        guard store.elapsedKnown, store.elapsed > 0 else { return head }
        // **尾巴上挂一句上下文占用。** 主人问过「余额」「token 用量」——
        // 这条路不占额外高度，正好挂在已经在显示的那行后面。
        //
        // 只在引擎真给了 `contextWindow` 才写：没有分母就算不出百分比，
        // 硬写「上下文 12,000」是个没有参照的数字，看着还不如不写
        var tail = " · " + Self.durationText(store.elapsed)
        if let frac = store.usageFraction {
            tail += " · 上下文 \(Int((frac * 100).rounded()))%"
        }
        return head + tail
    }

    /// 朗读：再点一次就停
    private func speak(_ text: String) {
        let speaker = NearSpeaker.shared
        if speaker.isSpeaking { speaker.stop() }
        else { speaker.say(text, manual: true, notice: { toastText = $0 }) }
    }

    // MARK: - 滚动联动

    private func handleScroll(_ sample: ScrollOffsetKey.Sample) {
        // 输入栏收起、工具卡折叠会缩短行程。新旧位置按同一边界比较，
        // 避免系统把内容夹回底部的位移反过来弹出输入栏。
        let y = max(sample.minY, sample.y)
        let delta = y - max(sample.minY, scrollYRef.value)
        scrollYRef.value = y
        // 「还在不在底部」「一键到底显不显示」**不在这儿判**。
        //
        // 上面这个 y 是「离顶多远」：滚到最下面它最小，拿它当离底距离正好是反的
        // （滚到底按钮一直挂着、短内容又永远够不着）。现在搬去
        // `handleBottomDistance(_:)`（按真·离底距离判），这里只管增量与顶栏折叠
        guard !store.isEmptySession, scrollYRef.userDriving, !inputFocused else { return }
        // 往下翻：收起来；往上翻：浮回来。都用弹簧，别硬切
        //
        // **`chromeHidden` 只在真的翻转时才写。** 它一写就是整个页面重排，
        // 状态没变的时候写一遍等于白抖一帧
        if delta < -6, y < -60, !store.chromeHidden {
            withAnimation(Motion.spring(response: 0.42, dampingFraction: 0.82)) {
                store.chromeHidden = true
            }
        } else if delta > 6, store.chromeHidden {
            withAnimation(Motion.spring(response: 0.45, dampingFraction: 0.72)) {
                store.chromeHidden = false
            }
        }
    }

    // 只有手势可改变跟随意图。收键盘使历史页面恰好触底也不能重新开启跟随。
    private func handleBottomDistance(_ distance: CGFloat, legacyFallback _: Bool = false) {
        let atBottom = (distance * displayScale).rounded() <= 0
        scrollYRef.atBottom = atBottom
        if scrollYRef.jumpingToBottom {
            if atBottom { scrollYRef.jumpingToBottom = false }
        } else if scrollYRef.userDriving {
            // 减速、回弹期间短暂碰到底边不能抢回控制权。松手停稳后再恢复跟随。
            if !atBottom && following { following = atBottom }
        }
        updateJumpButton(distance)
    }

    private func updateJumpButton(_ distance: CGFloat) {
        let arrow = !scrollYRef.atBottom && !store.isEmptySession
        if arrow != showJumpArrow { showJumpArrow = arrow }
        let wantJump = distance > 160 && !store.isEmptySession
        if wantJump != showJumpBottom {
            withAnimation(Motion.spring(response: 0.24, dampingFraction: 0.86)) {
                showJumpBottom = wantJump
            }
        }
    }

    /// 主人拖动和手动跳转期间由当前手势或跳转动画接管。
    private var followBottom: Bool { following && !scrollYRef.userDriving && !scrollYRef.jumpingToBottom }

    // MARK: - 消息流

    /// 一组工具调用。
    ///
    /// 为什么要收组：引擎一次能连着调七八个工具，以前一条一行平铺，
    /// 一屏全是「bash · pwd && echo … 失败」这种原始命令行，又长又吵。
    /// 现在连续的 `.tool` 收成一组，默认折成**一行**标题，点开才是明细。
    ///
    /// `id` 取组内第一条的 id：流式过程中新增的工具只会追加到组尾，
    /// 首条不变 → 组身份稳定，展开状态不会被重启掉
    private struct ToolGroup: Identifiable {
        let id: UUID
        let lines: [ToolLine]

        var running: Int { lines.filter { $0.style == .running }.count }
        var failed: Int { lines.filter { $0.style == .failed }.count }
        var isRunning: Bool { running > 0 }
    }

    /// 渲染用的一行：消息一条一行，连续的工具调用合成一组
    ///
    /// **id 必须是 `String`，而且三种行必须互相不撞。**
    ///
    /// 以前 `ChatRow.id` 是裸 `UUID`：`.msg(m)` 给 `m.id`、`.turn(t)` 给 `t.id`，
    /// 而 `WorkTurn.id` 取的正是**触发这一轮的那条用户消息 id** ——
    /// 于是「我：测试」那一条和它下面的整轮工作**共用一个 id**。
    /// `ForEach` 遇到重复 id 不会崩、不报错，只往控制台塞一行 warning
    /// 然后**跳过其中一个不渲染**。表现就是：引擎说跑完了，
    /// 屏幕上什么都没有；退出会话重进（走 `session/page` 重放，
    /// rows 结构不一样）又显示了 —— 就是主人说的那个「UI bug」。
    private enum ChatRow: Identifiable {
        case msg(ChatMessage)
        case tools(ToolGroup)
        /// 系统提示行（上下文压缩等）—— 居中一行小字
        case note(ChatNote)
        /// **一整轮的「工作」收成一行**（照 fish-pocket 的 `AssistantTurnView`）。
        ///
        /// 一轮 = 一条用户消息之后、下一条用户消息之前的所有东西：
        /// 当时的思考、工具调用、中间的正文。跑着的时候这一行显示
        /// 「正在跑 · 当前那个工具」，跑完折成「已完成，用时 N 秒 ›」，
        /// 点开才摊出里面所有步骤。
        ///
        /// 以前是「每条消息挂一条思考 + 一串工具组」，一轮里她想七八次、
        /// 调十几个工具，屏幕上就是一长条灰字，正文被埋了 ——
        /// 主人说的「太长太乱」。
        case turn(WorkTurn)

        var id: String {
            switch self {
            // 三个分支各带自己的后缀：`t.id` 跟触发它的那条用户消息 id 同值，
            // 不加后缀就撞（见上面那段）
            case .msg(let m): return m.id.uuidString + "-m"
            case .tools(let g): return g.id.uuidString + "-g"
            case .turn(let t): return t.id.uuidString + "-t"
            case .note(let n): return n.id.uuidString + "-n"
            }
        }
    }

    /// 一轮的工作内容（思考 + 工具 + 中间正文），折成一行展示
    private struct WorkTurn: Identifiable {
        /// 这一轮的稳定键。取这一轮**触发它的那条用户消息** id ——
        /// 轮内追加不影响身份，展开状态不会每帧被重置
        let id: UUID
        /// 这一轮里她的最终回答（最后一条非空的 her 消息）
        let answer: ChatMessage?
        /// 中间那些东西，按原顺序：思考和工具都在这儿
        let steps: [WorkStep]
        /// 这一轮是不是还在跑
        let running: Bool
        /// 从开始到最后一条事件，引擎口径的秒数。
        /// **只有"正在跑"或"最后一轮"才有值** —— 历史轮拿不到自己的耗,
        /// 给 nil 就不写用时，别拿本轮的秒表冒充（审计第 7 条）
        let seconds: Int?
    }

    /// 一轮里的一步：思考、工具调用、或者中间的过渡正文。
    ///
    /// **id 必须唯一。** 以前 `.thought` 直接用消息 id 当 id，
    /// 而一条她的消息可能同时有 thinking 和 text —— 那会连抛两个
    /// 同一个 id 的 step，`ForEach` 拿到重复 id 会复用错视图、展开状态乱跳
    /// （审计第 5 条）。现在三种分支各自带后缀
    private enum WorkStep: Identifiable {
        case thought(UUID, String)
        case text(UUID, ChatMessage)
        case tool(ToolLine)

        var id: String {
            switch self {
            case .thought(let id, _): return id.uuidString + "-t"
            case .text(let id, _): return id.uuidString + "-x"
            case .tool(let t): return t.id.uuidString
            }
        }
    }

    /// `store.items` 是扁平的事件流（`.msg` / `.tool` 交替），这里按**轮**切开。
    ///
    /// 一轮的边界是「用户消息」：一条 `.me` 之后、下一条 `.me` 之前，
    /// 都算同一轮的工作内容。这一轮里：
    ///   · 所有 `.tool` → `WorkStep.tool`
    ///   · 所有她的思考 → `WorkStep.thought`
    ///   · **最后一条**她的正文 → 这一轮的答案，单独画成气泡
    ///   · 中间那些她的正文（调完工具又说的过渡话）→ 也算步骤，收进那一行里
    ///
    /// 为什么要这么切：以前是「每条消息挂一条思考 + 一串工具组」，
    /// 一轮里她想七八次、调十几个工具就是一大条灰字，答案被埋在里面。
    private var rows: [ChatRow] {
        // Keep public messages and inspectable tool events in chronological order.
        if studioTheme {
            return Self.plainRows(store.items.filter { item in
                if case .msg(let m) = item { return !m.text.isEmpty || !m.images.isEmpty || !m.replyFiles.isEmpty }
                return true
            }, processing: store.runState.isRunning)
        }
        var out: [ChatRow] = []

        // 按用户消息切段。首屏可能从某一轮的中间开始。
        var segments: [[ChatItem]] = []
        var cur: [ChatItem] = []
        for item in store.items {
            // 压缩提示不是轮次边界，否则后面的工具会脱离正在执行的卡片。
            if case .msg(let m) = item, m.role == .me {
                if !cur.isEmpty { segments.append(cur) }
                cur = []
            }
            cur.append(item)
        }
        if !cur.isEmpty { segments.append(cur) }

        for seg in segments {
            // 长轮次的首屏可能只剩工具记录。仅当前仍在跑的尾段允许缺少用户消息。
            let running = store.busy && (seg.last?.id == store.items.last?.id)
            let hasMe = seg.contains { item in
                if case .msg(let m) = item { return m.role == .me }
                return false
            }
            guard hasMe || (running && seg.contains(where: {
                if case .tool = $0 { return true }
                if case .msg(let m) = $0 { return m.role == .her }
                return false
            })) else {
                out.append(contentsOf: Self.plainRows(seg))
                continue
            }

            // 这一轮里她的所有 `.msg`，最后一条非空的当答案
            let hers: [ChatMessage] = seg.compactMap { item in
                guard case .msg(let m) = item, m.role == .her else { return nil }
                return m
            }
            let replies = hers.filter { !$0.text.isEmpty || !$0.images.isEmpty || !$0.replyFiles.isEmpty }
            let answer = replies.last
            // 进入运行态就建立同一张卡，后续过程和正文按到达顺序补入。
            let hasWork = running || seg.contains { item in
                switch item {
                case .tool: return true
                case .msg(let m): return m.role == .her && !m.thinking.isEmpty
                case .note: return false
                }
            }

            guard hasWork else {
                for item in seg {
                    switch item {
                    case .msg(let m) where m.role != .her || !m.text.isEmpty || !m.images.isEmpty || !m.replyFiles.isEmpty:
                        out.append(.msg(m))
                    case .note(let n): out.append(.note(n))
                    default: break
                    }
                }
                continue
            }
            if let me = seg.first(where: { item in
                if case .msg(let m) = item { return m.role == .me }
                return false
            }), case .msg(let mm) = me {
                out.append(.msg(mm))
            }

            // 攒这一轮的步骤
            var steps: [WorkStep] = []
            var bucket: [ToolLine] = []
            func flushTools() {
                for t in bucket { steps.append(.tool(t)) }
                bucket = []
            }
            for item in seg {
                switch item {
                case .tool(let t):
                    bucket.append(t)
                case .msg(let m):
                    guard m.role == .her else { continue }
                    if !m.thinking.isEmpty {
                        flushTools()
                        steps.append(.thought(m.id, m.thinking))
                    }
                    // 保留原消息和附件，过程收起时正文仍要完整可读。
                    if let answer, m.id != answer.id, !m.text.isEmpty {
                        flushTools()
                        steps.append(.text(m.id, m))
                    } else if m.id != answer?.id, !m.images.isEmpty || !m.replyFiles.isEmpty {
                        flushTools()
                        steps.append(.text(m.id, m))
                    }
                case .note:
                    continue
                }
            }
            flushTools()

            // 以用户消息或当前页的首条记录作稳定键，提示行始终可见。
            guard let meID = seg.first?.id else { continue }
            for case .note(let note) in seg { out.append(.note(note)) }
            out.append(.turn(WorkTurn(id: meID,
                                      answer: answer,
                                      steps: steps,
                                      running: running,
                                      // **只有真在跑的那一轮才给用时**：
                                      // 历史轮拿不到自己的耗时，给 nil 就不显示，
                                      // 别拿本轮的秒表冒充（审计第 7 条）。
                                      // 这里以前是 `running || isLastSeg` —— 重进一个旧会话、
                                      // 引擎没在跑时，最后一段仍会拿到 `store.elapsed`
                                      // （那是这次进 App 后最近一轮的用时，可能是几分钟前
                                      // 另一轮的），摘要写着「用时 41 秒」而数字是假的
                                      seconds: running ? store.elapsed : nil)))
        }
        return out
    }

    /// 不套轮的那些条目：连续工具收组，消息单独一行
    private static func plainRows(_ seg: [ChatItem], processing: Bool = false) -> [ChatRow] {
        // 直播间仍按时间展示工具，不展开原始推理。运行中的记录放在本轮第一条回复前。
        let current = processing ? seg.last(where: {
            if case .msg(let m) = $0 { return m.role == .me }
            return false
        })?.id : nil
        var out: [ChatRow] = []
        var bucket: [ToolLine] = []
        func flush() {
            guard let first = bucket.first else { return }
            out.append(.tools(ToolGroup(id: first.id, lines: bucket)))
            bucket = []
        }
        for item in seg {
            switch item {
            case .msg(let m):
                flush()
                out.append(.msg(m))
                if m.id == current {
                    out.append(.turn(WorkTurn(id: m.id, answer: nil, steps: [], running: true, seconds: nil)))
                }
            case .tool(let t):
                bucket.append(t)
            case .note(let n):
                flush()
                out.append(.note(n))
            }
        }
        flush()
        return out
    }

    /// 系统提示行（上下文压缩等）：居中一行小字，挂在消息下面
    private func noteRowView(_ n: ChatNote) -> some View {
        HStack(spacing: 8) {
            Rectangle().fill(Palette.hairline).frame(height: 1)
            Text(n.text)
                .font(.system(.caption2))
                .foregroundStyle(Palette.dim)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Rectangle().fill(Palette.hairline).frame(height: 1)
        }
        .padding(.vertical, 4)
        .accessibilityLabel(n.text)
    }

    /// 两条之间留多大空：同一个人连着发的靠紧，换人拉开，
    /// 工具组跟消息之间给一个「半口气」的距离（它是旁注，不是新的一段）
    private func gap(at index: Int, in rows: [ChatRow]) -> CGFloat {
        guard index > 0, index < rows.count else { return studioTheme ? 4 : 0 }
        let prev = rows[index - 1]
        let cur = rows[index]
        if case .msg(let a) = prev, case .msg(let b) = cur {
            return studioTheme ? (a.role == b.role ? 3 : 7) : (a.role == b.role ? 5 : 16)
        }
        switch (prev, cur) {
        case (.tools(_), .tools(_)), (.msg(_), .tools(_)), (.tools(_), .msg(_)):
            return 10
        default:
            return 16
        }
    }

    // 501 在实例化整棵消息树的泛型元数据时耗尽主线程栈。
    // 在列表、滚动观察和跟随逻辑之间截断类型，保留每一行的具体类型和稳定 ID。
    private var messageLayer: some View {
        // 直播间的 JINE 窗口已有自己的标题栏和边界。
        messageLayer(under: .init())
    }

    private func messageLayer(under chrome: MessageChrome.Value) -> some View {
        ScrollViewReader { proxy in
            GeometryReader { viewport in
                MessageViewport(chat: self, store: store, proxy: proxy,
                                viewport: MessageLayout(viewport, chrome: chrome))
            }
        }
        // 换会话丢弃旧 scrollPosition、减速和懒加载缓存。
        .id(store.sessionGeneration)
        .frame(maxHeight: .infinity)
        .allowsHitTesting(!showPlus)
    }

    private struct MessageViewport: View {
        let chat: ChatView
        @ObservedObject var store: AppStore
        let proxy: ScrollViewProxy
        let viewport: MessageLayout

        var body: some View {
            chat.messageViewport(proxy: proxy, viewport: viewport)
        }
    }

    private func messageViewport(proxy: ScrollViewProxy, viewport: MessageLayout) -> some View {
        ObservedMessages(chat: self, store: store, viewport: viewport)
            // 本机发送后用栈外的稳定终点校准一次，不等执行卡或第一片正文到达。
            .onChange(of: streamTailLength) { _ in
                // 翻历史时不抢位置。手指一旦离底就暂停，停稳贴底或点回底才恢复。
                // 这也覆盖了旧的判据用滚动位置：离底部超过一屏就不跟（`followBottom`）
                guard followBottom else { return }
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            // 键盘一起来就得贴回底部。首次出现、切换会话和视口缩小时也按跟随状态贴底。
            // 视口变大时系统自然夹到合法底边，不从旧偏移再减键盘高度。
            .onAppear {
                scrollYRef.viewportSize = viewport.visibleSize
                if followBottom { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: store.latestHistoryRevision) { _ in
                // 第一页回包后再定位。向上加载旧页不会触发。
                guard followBottom else { return }
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: viewport.visibleSize) { size in
                if #available(iOS 17.0, *) { return } // ChatResizeAnchor 随系统布局更新。
                let previous = scrollYRef.viewportSize
                scrollYRef.viewportSize = size
                // 输入框长高和底栏切换也会压缩可读空间。读历史时不发滚动命令。
                if padLayout != nil, size.width > 0, size.width != previous.width {
                    guard followBottom else { return }
                } else {
                    let height = size.height
                    let old = previous.height
                    guard height > 0, height < old, followBottom else { return }
                }
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onTapGesture {
                inputFocused = false
            }
            .onChange(of: jumpBottomTick) { _ in
                guard followBottom || scrollYRef.jumpingToBottom else { return }
                withAnimation(Motion.spring(response: 0.28, dampingFraction: 0.86)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            // ScrollView 在 ZStack 里也得撑满 —— 不然它可能只按内容量高
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // 放在滚动容器外，避开输入区、朗读控件及右侧浏览器小窗。
            .overlay(alignment: .bottom) {
                if showJumpArrow && !store.isEmptySession {
                    Button(action: jumpToBottom) {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Palette.ink)
                            .glassCircle(36)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("回到最新消息")
                    .padding(.bottom, viewport.bottom + 6)
                }
            }
    }

    private struct MessageEdges: ViewModifier {
        let topMargin: CGFloat

        @ViewBuilder func body(content: Content) -> some View {
            if #available(iOS 26.0, *) {
                content.contentMargins(.top, topMargin, for: .scrollContent)
                    .scrollEdgeEffectHidden(true, for: .vertical)
            } else if #available(iOS 17.0, *) {
                content.contentMargins(.top, topMargin, for: .scrollContent)
            } else {
                content
            }
        }
    }

    private struct ObservedMessages: View {
        let chat: ChatView
        @ObservedObject var store: AppStore
        let viewport: MessageLayout

        var body: some View {
            chat.observedMessages(viewport: viewport)
        }
    }

    private func observedMessages(viewport: MessageLayout) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 0) {
                MessageRows(chat: self, store: store)
                    .padding(.top, viewport.top - viewport.topMargin)
                    // 底部内边距要在 bottom 锚点和测距探针之前，滚到底、跟随和手拖共用同一终点。
                    .padding(.bottom, viewport.bottom)
                Color.clear.frame(height: 1).padding(.vertical, studioTheme ? 11 : 0).id("bottom")
            }
            // 短会话从顶栏下沿起排，系统已加的顶部边距不能再撑高内容。
            .frame(minHeight: studioTheme ? nil : viewport.contentHeight, alignment: .top)
            // 量整个栈，首尾行离屏、尚未实例化时也有有效的几何信息。
            .background {
                GeometryReader { geo in
                    let frame = geo.frame(in: .named("msgScroll"))
                    let limit = min(0, viewport.contentHeight - frame.height)
                    Color.clear
                        .preference(key: ScrollOffsetKey.self,
                                    value: .init(y: frame.minY - viewport.topMargin, minY: limit))
                        .preference(key: MessageBottomYKey.self,
                                    value: max(0, frame.maxY - viewport.size.height))
                }
            }
        }
        .modifier(MessageEdges(topMargin: viewport.topMargin))
        .coordinateSpace(name: "msgScroll")
        .modifier(ChatResizeAnchor(following: following))
        .scrollDismissesKeyboard(studioTheme ? .automatic : .interactively)
        .onPreferenceChange(ScrollOffsetKey.self) { sample in
            handleScroll(sample)
        }
        // 离底距离：iOS 18+ 走系统的滚动几何（准），低版本走上面那根探针
        .modifier(BottomDistanceObserver { d, legacy in
            handleBottomDistance(d, legacyFallback: legacy)
        })
        // 滚动阶段（iOS 18+）：分清「主人的手在拖」和「程序在滚 / 内容变长」。
        // 只有手在拖才算他要翻历史（见 handleBottomDistance 的注释）
        .modifier(ScrollDriverWatcher { phase in
            switch phase {
            case .user:
                scrollYRef.jumpingToBottom = false
                scrollYRef.userDriving = true
                if following { following = false }
            case .idle:
                if scrollYRef.userDriving && scrollYRef.atBottom { following = true }
                scrollYRef.userDriving = false
                scrollYRef.jumpingToBottom = false
            case .animating, .other:
                scrollYRef.userDriving = false
            }
        })
    }

    private struct MessageRows: View {
        let chat: ChatView
        @ObservedObject var store: AppStore

        var body: some View { chat.messageRows }
    }

    private var messageRows: some View {
        // 长表格和执行卡高度悬殊，懒栈在插入时只能估算未出现的行高。
        // 让上轮尾行、本轮输入和执行卡与 bottom 同步实测，旧历史仍按需加载。
        let renderRows = rows
        let split = max(0, renderRows.count - 3)
        return VStack(alignment: .leading, spacing: 0) {
            historyRows(renderRows, end: split)
            VStack(alignment: .leading, spacing: 0) {
                chatRows(renderRows, in: split..<renderRows.count)
            }
            .modifier(ChatRowTargets(reading: !following))
        }
        .padding(.horizontal, 18)
        .padding(.top, studioTheme ? 5 : 0)
    }

    private func historyRows(_ renderRows: [ChatRow], end: Int) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            // 滚到最顶上就自动往更早翻一页。
            // 挂在 LazyVStack 里是为了"出现才加载"：一页不够铺满屏幕时
            // 它会连着再出现几次，直到填满或引擎说没有更早的了
            if store.viewingEngineHistory, store.historyHasMore,
               !store.historyLoading, store.historyError == nil {
                Color.clear
                    .frame(height: 1)
                    .onAppear {
                        // **节流再翻页。** 这个 onAppear 会在
                        // `historyLoading` 翻转、视图重建时反复触发；
                        // 不节流就是一页接一页自激（12-10 那批
                        // `Thread stack size exceeded` 就是它）
                        Task { @MainActor in
                            guard store.takeAutoOlderSlot() else { return }
                            await store.loadHistoryPage()
                        }
                    }
            }

            if store.viewingEngineHistory {
                historyHeader
            }

            chatRows(renderRows, in: 0..<end)
        }
        .modifier(ChatRowTargets(reading: !following))
    }

    private func chatRows(_ renderRows: [ChatRow], in range: Range<Int>) -> some View {
        ForEach(Array(renderRows[range].enumerated()), id: \.element.id) { offset, row in
            VStack(alignment: .leading, spacing: 0) {
                switch row {
                case .msg(let m): bubble(m)
                case .tools(let g): toolGroupView(g)
                case .turn(let t): turnView(t)
                case .note(let n): noteRowView(n)
                }
            }
            .padding(.top, gap(at: range.lowerBound + offset, in: renderRows))
        }
    }

    private var jumpBottomButton: some View {
        Button("回到最新消息", action: jumpToBottom)
    }

    private func jumpToBottom() {
        Haptics.tap()
        following = true
        scrollYRef.userDriving = false
        scrollYRef.jumpingToBottom = true
        store.chromeHidden = false
        jumpBottomTick &+= 1
    }

    // MARK: - 历史的上边界（加载中 / 到底了 / 拉不到）

    /// 历史那一屏的顶部状态条。
    ///
    /// 三种状态都要有，缺一种就是"空白"：**加载中**说在拉、
    /// **到底了**说没有更早的了、**失败**说清为什么并给一个重试。
    /// 尤其断开时 —— 引擎掉线拉不到历史，界面必须说出来，不能一片空白
    @ViewBuilder
    private var historyHeader: some View {
        if let err = store.historyError {
            VStack(spacing: 6) {
                Text("没连上，拉不到历史")
                    .font(.system(.caption, weight: .medium))
                    .foregroundStyle(Palette.inkSoft)

                Text(err)
                    .font(.system(.caption2))
                    .foregroundStyle(Palette.dim)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    Haptics.select()
                    store.retryHistory()
                } label: {
                    Text("重试")
                        .font(.system(.caption, weight: .medium))
                        .foregroundStyle(Palette.blue)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(GlassPressStyle())
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        } else if store.historyLoading {
            HStack(spacing: 8) {
                ProgressView().scaleEffect(0.6).frame(width: 14, height: 14)
                Text("正在加载更早的消息…")
                    .font(.system(.caption2))
                    .foregroundStyle(Palette.dimFaint)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
        } else if store.historyHasMore {
            Button("加载更早的消息") {
                Task { @MainActor in await store.loadHistoryPage() }
            }
                .font(.system(.caption2))
                .foregroundStyle(Palette.dimFaint)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
        } else if !store.items.isEmpty {
            Text("已经到最开始了")
                .font(.system(.caption2))
                .foregroundStyle(Palette.dimFaint)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
        }
    }

    /// 气泡最大宽度。
    /// 以前是「屏宽减 48」：一句长回答直接顶到屏幕两边，一屏塞不下两条。
    private var bubbleMaxWidth: CGFloat {
        if let padLayout { return padLayout.bubbleWidth(leading: chatLeading) }
        // 70% 太窄：一行只放得下十来个字，看着一直在断行。放到 82%，
        // 长回答仍然留得出一指宽的空，短回答照样按内容收
        return min(Screen.width * 0.82, 360)
    }

    /// 旧系统没有尺寸锚点，同一帧条数与正文同时变化时只触发一次跟随。
    ///
    /// 流式回复时 `items.count` 不变，涨的只有这一条的字 —— 自动滚动要盯它。
    /// 从后往前找第一条 `msg`：工具行可能插在末尾，直接取 `items.last` 会拿错
    private var streamTailLength: [Int] {
        if #available(iOS 17, *) { return [store.sentMessageRevision] }
        // 16 没有尺寸锚点。执行卡展开、完成收起时，正文长度可能完全没变。
        let layout = [store.items.count, openTurns.count, openToolGroups.count]
        for item in store.items.reversed() {
            if case .msg(let m) = item, m.role == .her {
                return layout + [m.text.count, m.replyFiles.count, m.thinking.isEmpty ? 0 : 1]
            }
        }
        return layout
    }
    /// 折叠判定：callout 一行大约 18~20 个汉字

    private func bubble(_ original: ChatMessage) -> some View {
        let m = original.forDisplay
        return VStack(alignment: m.role == .me ? .trailing : .leading, spacing: studioTheme ? 2 : 7) {
        if studioTheme {
            HStack(spacing: 6) {
                if m.role != .me { StudioArt.ame.frame(width: 19, height: 20) }
                Text(m.role == .me ? "YOU" : "NEAR")
                    .font(.studio(12)).foregroundStyle(StudioPalette.ink)
                if m.origin == .local {
                    Text(m.createdAt, style: .time)
                        .font(.studio(12, relativeTo: .caption2)).foregroundStyle(StudioPalette.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: m.role == .me ? .trailing : .leading)
        }
        // 思考块不在这儿了，挪到正文下面（见本函数末尾）
        // 带图的消息：图单独一排，画在气泡上方。
        // 只发了图没打字时，下面那个 HStack 整个不渲染 ——
        // 以前「文字空 + 没地方放图」等于一个纯渐变的空壳
        if !m.images.isEmpty {
            pictureRow(m)
        }
        ForEach(m.replyFiles) { file in
            ReplyFileCard(file: file)
        }
        // **只画正文。** 图片走上面那个 `pictureRow`。
        // 以前这里是 `!m.text.isEmpty || !m.images.isEmpty` —— 正文为空、只有图时
        // 也照样画一个空壳：空 `VStack` 加上下 padding、背景、clipShape，还挂一整套
        // 对空字符串的菜单（复制/选择文本/朗读全是空操作）。约 8pt 高一截，白占
        if !m.text.isEmpty {
        HStack(alignment: .bottom, spacing: 0) {
            if m.role == .me { Spacer(minLength: 18) }

            // **正文不折叠。**
            //
            // 以前超过 12 行就裁掉、底下给一个「展开全部」。可这是聊天记录，
            // 她一条回复说了什么，本来就该完整摆在那儿 —— 读一半还得点一下，
            // 而且折叠之后复制/选择文本都对不上眼睛看到的。长就长，滚动就是了
            VStack(alignment: .leading, spacing: 0) {
                ChatMessageText(text: m.text, role: m.role, font: studioTheme ? .studio(12, relativeTo: .callout) : nil)
            }
                .lineSpacing(studioTheme ? 1 : 5.6)
                .foregroundStyle(m.role == .me ? Palette.onMe : Palette.inkSoft)
                .padding(.horizontal, studioTheme ? 10 : (m.role == .me ? 17 : 2))
                .padding(.vertical, studioTheme ? 7 : (m.role == .me ? 13 : 4))
                .background(
                    Group {
                        if studioTheme {
                            StudioBubble(mine: m.role == .me)
                        } else if m.role == .me {
                            LinearGradient(
                                colors: [Palette.meTop, Palette.meBottom],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            .clipShape(BubbleShape(mine: true))
                        } else {
                            // 她的回复**不套卡片**：主人要的是「她说的话」，不是
                            // 一张张堆起来的白框。markdown / 表格 / 代码块那些
                            // 特殊排版照旧（那些在 RichText 里，跟这层背景无关）
                            Color.clear
                        }
                    }
                )
                .shadow(
                    // 黑色气泡不该配蓝光。中性一层压深，让它像块黑玻璃；
                    // 带蓝的 glow 在黑底周围会泛出一圈怪色
                    color: studioTheme ? StudioPalette.edge.opacity(0.38)
                        : Color.clear,
                    radius: studioTheme ? 0 : 9, x: studioTheme ? 2 : 0, y: studioTheme ? 2 : 5
                )
                // 气泡自己封顶：长回答不顶到屏幕两边，短回答按内容
                .frame(maxWidth: bubbleMaxWidth, alignment: m.role == .me ? .trailing : .leading)
                .studioContext {
                    Button {
                        UIPasteboard.general.string = m.text
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } label: {
                        Label("复制", systemImage: "doc.on.doc")
                    }

                    Button {
                        // 不再玩「临时打开 textSelection」那一套了。
                        // textSelection 一开，长按会被系统抢走；可 contextMenu 还挂在同一个
                        // 气泡上，长按永远是自定义菜单先弹 —— 两件事同一个手势，本来就排不开。
                        // 改成把这段话单独摊到一个可选的页面里，用 UITextView，
                        // 拖选、拷贝、查询全是系统原生那一套，不跟菜单抢
                        selectingText = SelectingText(text: m.text)
                    } label: {
                        Label("选择文本", systemImage: "text.cursor")
                    }

                    Button {
                        let head = String(m.text.prefix(40)).replacingOccurrences(of: "\n", with: " ")
                        store.input = "「\(head)」\n"
                        inputFocused = true
                    } label: {
                        Label("引用", systemImage: "quote.opening")
                    }

                    if m.engineSeq != nil && !store.sessionId.isEmpty {
                        Button { store.fork(from: m.id) } label: {
                            Label("从这里分叉", systemImage: "arrow.triangle.branch")
                        }
                        .disabled(store.busy || store.forkingSession)
                    }

                    Button {
                        speak(m.text)
                    } label: {
                        Label("朗读", systemImage: "speaker.wave.2")
                    }

                    // 分享的是**渲染成图的那条气泡**，不是一段纯文本。
                    // 纯文本那个跟「复制」重复，删过一次；这条不一样 ——
                    // 排版、表格、气泡底色一起带走，发给谁都还是原样
                    Button {
                        if let data = renderMessagePNG(m) {
                            sharePNG = SharedPNG(data: data)
                        } else {
                            toastText = "无法生成完整长图，请复制正文分享"
                        }
                    } label: {
                        Label("分享为图片", systemImage: "photo")
                    }

                    if m.origin == .local {
                        Divider()

                        Button(role: .destructive) {
                            withAnimation(Motion.spring(response: 0.2, dampingFraction: 0.86)) {
                                store.deleteMessage(m.id)
                            }
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                } preview: {
                    // **不指定 preview 的话，长按那条会被压成一根竖条。**
                    //
                    // SwiftUI 拿原视图的「理想尺寸」去做预览快照 —— 而气泡本身是
                    // `frame(maxWidth:)`，没有固有宽度，预览容器一收，整段正文
                    // 就按几十 pt 的宽度重排，变成一列挤在一起的字（截图那样）。
                    // 显式给一个正常气泡的宽度，它才按原样摊开
                    bubblePreview(m)
                }

            if m.role == .her { Spacer(minLength: 18) }
        }
        // 气泡宽度上限：单条消息不占满整屏宽
        .frame(maxWidth: .infinity)
        }
        // **思考块不挂在这儿了。**
        //
        // 现在它归「轮」管（`turnView` 里 `WorkStep.thought`）——
        // 一轮收一行，点开才看到里面所有思考和工具。
        // 挂在这儿就是一份显示两遍
        }
    }

    /// 思考全文那张 sheet（照 fish-pocket 的 `ReasoningSheet`）。
    ///
    /// 结构照搬它的：导航栏标题「思考」、左上角复制、右上角关掉、正文能选。
    /// 区别只在排版引擎：它用 `MarkdownView`，这边用 `RichText`（项目里现成的）
    @ViewBuilder
    private func thinkingSheet(_ t: ThinkingSheetText) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if t.text.isEmpty {
                        Text("这一条没有思考内容")
                            .font(.system(.footnote))
                            .foregroundStyle(Palette.dimFaint)
                            .padding(.top, 24)
                    } else {
                        // 走项目现成的 RichText：跟正文一个解析器，markdown 不会露星号
                        RichText(text: t.text,
                                 font: .system(.callout),
                                 color: Palette.inkSoft)
                            .lineSpacing(5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .padding(16)
            }
            .background(Palette.wash)
            .navigationTitle(t.live ? "思考中" : "思考")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        UIPasteboard.general.string = t.text
                        withAnimation(Motion.spring(response: 0.28, dampingFraction: 0.86)) {
                            toastText = "复制了"
                        }
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .accessibilityLabel("复制")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { inspectThinking = nil }
                }
            }
        }
    }

    // MARK: - 上下文用量明细（顶栏胶囊点开）

    // MARK: - 后台任务名单（状态行胶囊点开）

    /// **全部来自引擎 `job/list` 的 rows 帧。** 状态、进度、原因都是引擎给的；
    /// 这里只摆出来，外加一个「停掉」（转手 `job/kill`）。没读到名单就照实说
    private var taskDesk: some View {
        TaskDeskView(store: store, hasAttachments: !attachments.isEmpty, close: { showJobsSheet = false })
    }

    private func studioTasks(_ id: String?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                if let id {
                    if let job = jobs.jobs.first(where: { $0.id == id }) { jobRow(job) }
                    else { Text("当前会话已没有这项任务") }
                } else {
                    taskDesk
                    if jobs.jobs.isEmpty { Text(jobs.streamNote.isEmpty ? "当前会话没有后台任务" : jobs.streamNote) }
                    ForEach(jobs.jobs) { job in jobRow(job) }
                }
            }.padding(8)
        }
    }

    private var standardJobsSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    taskDesk
                    if jobs.jobs.isEmpty {
                        Text(jobs.streamNote.isEmpty
                             ? "当前会话没有后台任务"
                             : "后台任务名单还没读到：\(jobs.streamNote)")
                            .font(.system(.footnote))
                            .foregroundStyle(Palette.dimFaint)
                            .padding(.top, 24)
                    } else {
                        ForEach(jobs.jobs) { j in
                            jobRow(j)
                        }
                    }
                }
                .padding(16)
            }
            .background(Palette.wash)
            .navigationTitle("后台任务")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { showJobsSheet = false }
                }
            }
        }
    }

    private func jobRow(_ j: NearJob) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if studioTheme {
                    Text(j.statusLine).font(.studio()).padding(4).background(StudioPanel(fill: StudioPalette.ocean))
                } else { Circle()
                    .fill(j.isLive ? Palette.warn
                          : (j.status == "failed" ? Palette.failDeep : Palette.dotGray))
                    .frame(width: 7, height: 7) }
                Text(j.label)
                    .font(.system(.footnote, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                    .lineLimit(2)
                Spacer(minLength: 8)
                if j.isLive {
                    ProgressView().scaleEffect(0.5).frame(width: 14, height: 14)
                } else if !studioTheme {
                    Text(j.statusLine)
                        .font(.system(.caption2, weight: .medium))
                        .foregroundStyle(j.status == "failed" ? Palette.failDeep : Palette.dim)
                }
            }

            HStack(spacing: 6) {
                Text(j.kind.isEmpty ? "任务" : j.kind)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(Palette.dimFaint)
                if !j.detail.isEmpty {
                    Text("· " + EngineChatService.oneLine(j.detail, limit: 60))
                        .font(.system(.caption2))
                        .foregroundStyle(Palette.dim)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if j.isLive {
                    Button {
                        Haptics.warn()
                            let session = store.sessionId
                            let generation = store.sessionGeneration
                            Task { @MainActor in
                                guard generation == store.sessionGeneration else { return }
                                let error = await jobs.kill(j.id, sessionId: session)
                                guard !Task.isCancelled, generation == store.sessionGeneration,
                                      session == store.sessionId else { return }
                                pushToast(error.map { "没停掉：\($0)" } ?? "已经让引擎停它了")
                            }
                    } label: {
                        Text("停掉")
                            .font(.system(.caption, weight: .medium))
                            .foregroundStyle(Palette.failDeep)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(NearPill().fill(Palette.failWash))
                            .contentShape(NearPill())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("停掉 \(j.label)")
                }
            }
            if !j.progress.isEmpty {
                Text(j.progress)
                    .font(.system(.caption2))
                    .foregroundStyle(Palette.dimSoft)
                    .lineLimit(1)
            }
        }
        .padding(14)
        .contentCard(radius: 18)
    }

    /// **明细页 —— 全部照引擎的 `tokenUsage` / `contextBreakdown` / `contextPressure`。**
    ///
    /// 规矩跟别处一样：**没读到写「—」，不写 0。** 引擎没给 `contextWindow`
    /// 就整块不显示百分比（猫腻在这儿：没有分母算出来的百分比是编的）。
    private func usageSheet(_ u: NearTokenUsage) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if u.isEmpty {
                        Text("引擎还没报用量 —— 等这一轮跑完就有了")
                            .font(.system(.footnote))
                            .foregroundStyle(Palette.dimFaint)
                            .padding(.top, 24)
                    } else {
                        // 占了多少：有窗口才给百分比
                        if let frac = u.windowFraction, let w = u.contextWindow {
                            let used = u.projectedTokens ?? u.pressureTokens ?? u.surfaceTokens ?? 0
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text("上下文已用")
                                        .font(.system(.footnote, weight: .medium))
                                        .foregroundStyle(Palette.ink)
                                    Spacer()
                                    Text("\(Int((frac * 100).rounded()))%")
                                        .font(.system(.title3, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(frac >= 0.85 ? Palette.warn : Palette.ink)
                                }
                                ProgressView(value: frac)
                                    .tint(frac >= 0.85 ? Palette.warn : Palette.ink)
                                Text("\(NearTokenUsage.num(used)) / \(NearTokenUsage.num(w)) token")
                                    .font(.system(.caption2))
                                    .monospacedDigit()
                                    .foregroundStyle(Palette.dim)
                            }
                            .padding(14)
                            .contentCard(radius: 18)
                        }

                        // 累计
                        VStack(alignment: .leading, spacing: 0) {
                            Text("这一轮累计")
                                .font(.system(.caption))
                                .foregroundStyle(Palette.dim)
                                .padding(.bottom, 6)
                            row("输入", NearTokenUsage.num(u.inputTotal))
                            row("输出", NearTokenUsage.num(u.outputTokens))
                            row("命中缓存", NearTokenUsage.num(u.cacheReadTokens))
                            row("写缓存", NearTokenUsage.num(u.cacheWriteTokens))
                        }
                        .padding(14)
                        .contentCard(radius: 18)

                        // 留存上下文按性质拆开
                        VStack(alignment: .leading, spacing: 0) {
                            Text("当前上下文按性质拆开")
                                .font(.system(.caption))
                                .foregroundStyle(Palette.dim)
                                .padding(.bottom, 6)
                            row("系统提示", NearTokenUsage.num(u.systemTokens))
                            row("工具定义", NearTokenUsage.num(u.toolsTokens))
                            row("对话正文", NearTokenUsage.num(u.messageTokens))
                            row("合计", NearTokenUsage.num(u.surfaceTokens))
                        }
                        .padding(14)
                        .contentCard(radius: 18)

                        Text("全部数字来自引擎的 session/projections（tokenUsage / contextBreakdown / contextPressure）。"
                             + "本地一个字不算 —— 没读到的显示「—」。")
                            .font(.system(.caption2))
                            .foregroundStyle(Palette.dimFaint)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 4)
                    }

                    // **手动压缩**（引擎自带的 `/compact`，走 commands/execute）。
                    // 以前只有事件推过来才知道压了 —— 现在主人想压就能压
                    Button {
                        Haptics.select()
                        showUsageSheet = false
                        let session = store.sessionId
                        let generation = store.sessionGeneration
                        Task { @MainActor in
                            guard generation == store.sessionGeneration else { return }
                            let r = await EngineChatService.shared.runCommand("/compact", forSession: session)
                            guard !Task.isCancelled, generation == store.sessionGeneration,
                                  session == store.sessionId else { return }
                            pushToast(r.ok ? "压缩好了：\(r.text)" : "没压成：\(r.text)")
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                                .font(.system(.caption2, weight: .semibold))
                            Text("压缩一下上下文（/compact）")
                                .font(.system(.footnote, weight: .medium))
                        }
                        .foregroundStyle(Palette.ink)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(NearPill().fill(Palette.cardSoft))
                        .overlay(NearPill().stroke(Palette.line, lineWidth: 1))
                        .contentShape(NearPill())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.busy || store.sessionId.isEmpty)
                    .opacity(store.busy || store.sessionId.isEmpty ? 0.45 : 1)

                    Text("压缩是引擎做的（它说这轮在跑、或者没有可压的历史时会回一句原因）。"
                         + "压完会照引擎给的数字告诉你删了多少、哪一段")
                        .font(.system(.caption2))
                        .foregroundStyle(Palette.dimFaint)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                }
                .padding(16)
            }
            .background(Palette.wash)
            .navigationTitle("上下文用量")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { showUsageSheet = false }
                }
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(.footnote))
                .foregroundStyle(Palette.dim)
            Spacer()
            Text(value)
                .font(.system(.footnote, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(Palette.ink)
        }
        .frame(minHeight: 30)
    }

    /// 长按预览用的那一份。
    ///
    /// 只画正文和图片数，不画思考块、不画工具行 —— 预览是「你按的是哪条」，
    /// 不需要把整条消息再摊一遍。**关键是有固定宽度**：
    /// 不给宽度的话它以理想尺寸去排，窄到几十 pt，字全挤成一列
    private func bubblePreview(_ m: ChatMessage, menu: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !m.text.isEmpty {
                Text(m.text)
                    .font(.system(.callout))
                    .lineSpacing(5.6)
                    .foregroundStyle(m.role == .me ? Palette.onMe : Palette.inkSoft)
                    .lineLimit(menu ? 14 : nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !m.images.isEmpty {
                Text("（\(m.images.count) 张图）")
                    .font(.system(.caption))
                    .foregroundStyle(Palette.dim)
            }
        }
        .frame(width: bubbleMaxWidth, alignment: .leading)
        .padding(.horizontal, m.role == .me ? 17 : 2)
        .padding(.vertical, m.role == .me ? 13 : 4)
        .background(
            Group {
                if m.role == .me {
                    LinearGradient(colors: [Palette.meTop, Palette.meBottom],
                                   startPoint: .topLeading,
                                   endPoint: .bottomTrailing)
                        .clipShape(BubbleShape(mine: true))
                } else {
                    Color.clear
                }
            }
        )
    }

    /// 把一条气泡画成 PNG。
    ///
    /// `ImageRenderer` 是 SwiftUI 自己的离屏渲染（iOS 16 起），
    /// 比手工拿 `UIGraphicsImageRenderer` 重画一遍省事，排版跟屏幕上一模一样。
    /// 菜单预览可以限行，分享时必须渲染完整正文。长图降低倍率，限制位图内存。
    @MainActor
    private func renderMessagePNG(_ m: ChatMessage) -> Data? {
        let content = bubblePreview(m, menu: false).padding(18).background(Color.white)
        let size = UIHostingController(rootView: content).sizeThatFits(
            in: CGSize(width: bubbleMaxWidth + 72, height: .greatestFiniteMagnitude))
        guard size.height > 0, size.height <= 12000 else { return nil }
        let renderer = ImageRenderer(content: content)
        renderer.scale = min(3, 12000 / size.height, sqrt(10_000_000 / max(1, size.width * size.height)))
        return renderer.uiImage?.pngData()
    }

    /// 她/主人发出去的图。按比例缩进一个上限尺寸里，不裁不溢出。
    /// `scaledToFit` 而不是 `scaledToFill`：fill 会撑出帧外，
    /// 在 ScrollView 里就是横向滚动的怪味
    private func pictureRow(_ m: ChatMessage) -> some View {
        MessagePictures(message: m)
    }

    /// 她的思考过程。**照 dsh 那套摆法**（`ReasoningRow.tsx`）。
    ///
    /// 一行是这么排的：
    ///
    ///     💡 思考  · <摘要……>
    ///
    /// 「思考」两个字是固定的标题，摘要跟在后面、由那个 2pt 小点隔开。
    /// 以前我把摘要直接顶掉「思考」当标题 —— 读的人反而不知道这一行是什么。
    ///
    /// 摘要的取舍跟 dsh 一致：
    ///   · 想完了 → 正文第一行（首行是结论）
    ///   · 还在想 → 上一个**写完的段落**的首行，不是最新那半句。
    ///     最新那半句还在往外吐字，一截一截跳，看着像抽筋
    ///
    /// 点开是**弹一张 sheet 看全文**，不在消息流里就地摊开。
    ///
    /// 这是照 `imsai-sh/fish-pocket` 的做法搬的
    /// （`ConversationView.swift` 的 `ReasoningView` / `ReasoningSheet`）：
    ///
    ///   · 消息流里永远只有一行：灯泡 + 摘要 + 用时，跟工具行同一个样子
    ///   · 点它 → `actions.present(.reasoning(...))` → 一张 sheet 摊全文
    ///   · 长按能复制；还在流的时候不给「引用」（没定下来）
    ///
    /// 为什么不在流里就地摊：思考一段几百上千字，一轮里她可能想七八次，
    /// 全摊开之后满屏灰字，正经回答被埋了 —— 主人说的「太长太乱」。
    /// 摊在 sheet 里还有个好处：正文一直跟着长，sheet 自己能滚。
    // 一轮一张卡。工具结果决定步数，思考和过渡文字不参与计数。
    @ViewBuilder
    private func turnView(_ t: WorkTurn) -> some View {
        let open = openTurns.contains(t.id)
        let calls = t.steps.compactMap { step -> ToolLine? in
            if case .tool(let line) = step { return line }
            return nil
        }
        let summary = Self.turnSummary(t, calls: calls)
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                Button {
                    Haptics.tap()
                    withAnimation(.easeInOut(duration: 0.18)) {
                        if open { openTurns.remove(t.id) }
                        else { openTurns.insert(t.id) }
                        userToggled[t.id] = !open
                    }
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        executionHeader(summary, running: t.running)
                        Spacer(minLength: 0)
                        if !t.steps.isEmpty {
                            Image(systemName: studioTheme ? "square" : "chevron.right")
                                .font(.caption)
                                .foregroundStyle(Palette.dim)
                                .rotationEffect(.degrees(open ? 90 : 0))
                        }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(t.steps.isEmpty)
                .accessibilityHint(open ? "收起步骤" : "展开步骤")
                if open && !t.steps.isEmpty {
                    Divider()
                    ForEach(t.steps) { step in
                        executionStep(step, turn: t, current: summary.current)
                    }
                }
            }
            .padding(studioTheme ? 8 : 13)
            .background {
                if studioTheme { StudioPanel(fill: StudioPalette.ocean) }
                else { RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(hex: 0xE7EFFB)) }
            }
            if !open {
                ForEach(t.steps) { step in
                    if case .text(_, let message) = step { bubble(message) }
                }
            }
            if let answer = t.answer {
                bubble(answer)
            }
        }
        .onAppear { autoOpenIfRunning(t) }
        .onChange(of: t.running) { running in
            if running {
                autoOpenIfRunning(t)
            } else {
                // 跑完自动折回，主人手动展开过的不动
                if userToggled[t.id] == nil {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        openTurns.remove(t.id)
                    }
                }
            }
        }
    }

    /// 开跑那一刻自动摊开一次。主人手动点过这一轮就听他的
    private func autoOpenIfRunning(_ t: WorkTurn) {
        guard t.running else { return }
        guard userToggled[t.id] == nil, !openTurns.contains(t.id) else { return }
        openTurns.insert(t.id)
    }

    private struct TurnSummary {
        let title: String
        let progress: String
        let detail: String
        let icon: String
        let warning: Bool
        let current: String?
    }

    private static func operationName(_ line: ToolLine) -> String {
        let parts = splitToolText(line.text)
        let raw = rawToolName(line.text).lowercased()
        // device(name, args) 的摘要通常就是实际操作名。不要把原始参数搬上卡片。
        if raw == "device" || raw.hasSuffix("__device"),
           !parts.detail.isEmpty, parts.detail.count <= 64,
           parts.detail.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) {
            return humanToolName(parts.detail)
        }
        return parts.name
    }

    private static func turnSummary(_ t: WorkTurn, calls: [ToolLine]) -> TurnSummary {
        let done = calls.filter { $0.style == .done }.count
        let failed = calls.filter { $0.style == .failed }.count
        let pending = calls.count - done - failed
        let active = t.running ? calls.last(where: { $0.style == .running }) : nil
        let warning = failed > 0 || (!t.running && pending > 0)
        let title: String
        var detail = ""
        var icon = "checkmark.circle"
        if let active {
            let name = rawToolName(active.text).lowercased()
            // device 也是文件等通用工具的入口，按实际操作名判断手机操作。
            let operation = name == "device" || name.hasSuffix("__device")
                ? splitToolText(active.text).detail.lowercased() : name
            let phone = ["ictrl", "phone_", "device_", "mobile_"].contains { operation.hasPrefix($0) }
            title = phone ? "正在执行手机操作" : "正在执行任务"
            icon = phone ? "iphone" : "bolt.circle"
            detail = "工作中 · " + oneLine(operationName(active), limit: 34)
        } else if t.running {
            title = "正在执行任务"
            if !calls.isEmpty { detail = "正在整理结果" }
            icon = "ellipsis.bubble"
        } else if warning {
            title = failed > 0 ? "有步骤失败" : "部分步骤未确认"
            icon = "exclamationmark.triangle"
        } else {
            title = calls.isEmpty ? "思考记录" : "操作已完成"
        }
        var progress = "已完成 \(done) / \(calls.count) 步"
        if calls.isEmpty {
            let phase = t.answer == nil ? "分析请求" : "组织回复"
            progress = t.running ? "思考中 · " + phase : "查看过程"
        }
        if failed > 0 { progress += " · \(failed) 步失败" }
        if pending > 0 { progress += t.running ? " · \(pending) 步进行中" : " · \(pending) 步未确认" }
        if !t.running, !warning, !calls.isEmpty {
            if let secs = t.seconds, secs >= 1 {
                detail = "已完成，用时 " + durationText(secs)
            }
        }
        if !t.running, let line = calls.last(where: { $0.style == .failed }) ?? calls.last {
            let label = operationName(line)
            let status = line.style == .failed ? "失败" : (line.style == .done ? "完成" : "未确认")
            detail = oneLine(label, limit: 32) + " · " + (detail.isEmpty ? status : detail)
        }
        var current = active?.id.uuidString
        if t.running, current == nil, let last = t.steps.last {
            if case .thought = last { current = last.id }
            if case .text = last { current = last.id }
        }
        return TurnSummary(title: title, progress: progress, detail: detail,
                           icon: icon, warning: warning, current: current)
    }

    private func executionHeader(_ info: TurnSummary, running: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: info.icon)
                Text(info.title)
                if running { ProgressView().controlSize(.small) }
            }
            .font(studioTheme ? .studio(14) : .system(.subheadline, weight: .semibold))
            .foregroundStyle(info.warning ? Palette.failDeep : Palette.ink)
            Text(info.progress)
                .font(studioTheme ? .studio() : .system(.caption))
                .monospacedDigit()
                .foregroundStyle(Palette.inkMuted)
            if !info.detail.isEmpty {
                Text(info.detail)
                    .font(studioTheme ? .studio() : .system(.footnote))
                    .foregroundStyle(Palette.inkSoft)
                    .lineLimit(2)
            }
        }
        .multilineTextAlignment(.leading)
    }

    private func executionStep(_ step: WorkStep, turn: WorkTurn, current: String?) -> some View {
        let live = step.id == current
        return HStack(spacing: 6) {
            if live {
                Image(systemName: "arrow.right.circle.fill")
                    .foregroundStyle(studioTheme ? StudioPalette.cyan : Color.blue)
                    .accessibilityLabel("当前步骤")
            }
            if case .tool(let line) = step, !turn.running, line.style == .running {
                toolDetailRow(line, unconfirmed: true)
            } else {
                workStepView(step)
            }
        }
        .padding(.horizontal, 5)
        .background {
            if live {
                if studioTheme { StudioPanel(fill: StudioPalette.accent, recessed: true) }
                else { RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.82)) }
            }
        }
    }

    private static func oneLine(_ s: String, limit: Int) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count <= limit ? flat : String(flat.prefix(limit)) + "…"
    }

    /// 一步：思考或工具。`switch` 不能写在 `ForEach` 的 ViewBuilder 里，
    /// 得封成一个函数
    @ViewBuilder
    private func workStepView(_ step: WorkStep) -> some View {
        switch step {
        case .thought(_, let text):
            thoughtStep(text)
        case .text(_, let message):
            bubble(message)
        case .tool(let line):
            toolDetailRow(line)
        }
    }

    /// 摊开的一步思考：一行摘要，点开弹 sheet 看全文
    private func thoughtStep(_ text: String) -> some View {
        let summary = Self.cleanThinkingSummary(Self.firstThinkingLine(text))
        return Button {
            Haptics.tap()
            inspectThinking = ThinkingSheetText(text: text, live: false)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "lightbulb")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.dimFaint)
                    .frame(width: 20)
                Text(summary.isEmpty ? "思考" : summary)
                    .font(.system(.caption2))
                    .foregroundStyle(Palette.dimSoft)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                Image(systemName: VisualTheme.isStudio ? "square" : "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(Palette.faint)
            }
            // **不撑到 44。** 主人说「思考过程每条间隔太宽」——
            // 那一行只有 16pt 的字，撑 44 之后上下各空 14pt，十步就是一屏空白。
            // 改成 30：视觉上紧一半，整行宽度照样很大（contentShape 是整行），
            // 手指还是点得中。**这低于 HIG 的 44** —— 是主人明确要求的取舍
            .frame(minHeight: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 工具调用（默认折叠；只有一条就不折）

    /// 一组工具调用。
    ///
    /// **一条就直接铺开**，不套那层「跑了 1 个命令 »」的标题 ——
    /// 那一条本身就是完整信息（工具名 + 参数 + 状态），点开才看见它纯属绕远。
    ///
    /// 多条才收成一行标题：
    ///   · 还在跑 —— 「正在跑命令 · <最能代表这一批的那个>」+ 转圈
    ///   · 跑完了 —— 「跑了 8 个命令」；有失败的补「· 5 个失败」
    /// 点开才逐条列明细；明细里工具名说人话、参数摘要一行截断（中间截，保住头和尾）
    ///
    /// 用 `@ViewBuilder` 而不是 `AnyView`：后者每帧都擦除类型，
    /// 消息流长起来之后是一笔白花的开销（skill 也要求尽量不用）
    @ViewBuilder
    private func toolGroupView(_ g: ToolGroup) -> some View {
        // **按「工作步骤展示」的等级决定摆多少。**
        //
        // 四档照 dsh 的 `settings.transcript.*`：
        //   简洁     参数、结果全不要，只留一行「跑了 N 个命令」
        //   标准     工具名 + 参数摘要（现在这个样）
        //   详细     再多给一截结果
        //   完全展开 参数和结果全摊，不折
        let level = store.transcriptLevel
        if level == .compact {
            // 简洁：一行，不折也不点开
            Text(Self.groupTitle(g))
                .font(.system(.caption2))
                .foregroundStyle(Palette.dimFaint)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
        } else if level == .verbose {
            // 完全展开：全部铺开，没有折叠标题
            VStack(alignment: .leading, spacing: 5) {
                ForEach(g.lines) { line in
                    toolDetailRow(line)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if g.lines.count == 1, let only = g.lines.first {
            toolDetailRow(only)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            toolGroupStack(g)
        }
    }

    /// 多条时的折叠组
    ///
    /// **默认折叠成一行，点开才展开。** 照鱼袋的 `FoldRow`：
    ///   一行 = 状态图标 + 「跑了 N 个命令」+ 右箭头（展开时转 90°）
    ///   点开 = 逐条列明细
    ///
    /// 以前这里是「手动 > 自动」三态判断（`openToolGroups` / `closedToolGroups` /
    /// `collapsedRounds`），越叠越乱、怎么都判不对。现在只留一个 `open`，
    /// 默认 false，点一下翻转 —— 跟思考那一行同一个路子
    private func toolGroupStack(_ g: ToolGroup) -> some View {
        let open = openToolGroups.contains(g.id)

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                Haptics.tap()
                withAnimation(Motion.spring(response: 0.24, dampingFraction: 0.86)) {
                    // 点一下就是翻转。**读实时的值，不用闭包捕获的 `open`** ——
                    // 捕获的是这一帧的快照，连点两下时第二下还按旧值判断，
                    // 表现就是"点两下才收得起来"
                    if openToolGroups.contains(g.id) {
                        openToolGroups.remove(g.id)
                    } else {
                        openToolGroups.insert(g.id)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if g.isRunning {
                        ProgressView()
                            .scaleEffect(0.45)
                            .frame(width: 11, height: 11)
                    } else {
                        Image(systemName: g.failed > 0 ? "exclamationmark.circle" : "checkmark.circle")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(g.failed > 0 ? Palette.failSoft : Palette.dimFaint)
                    }

                    Text(Self.groupTitle(g))
                        .font(.system(.caption2, weight: .medium))
                        .foregroundStyle(g.isRunning ? Palette.dimSoft : Palette.dimFaint)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    // 照着鱼袋：右箭头，展开时转 90° 朝下。比上下箭头更轻
                    Image(systemName: VisualTheme.isStudio ? "square" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Palette.faint)
                        .rotationEffect(.degrees(open ? 90 : 0))

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if open {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(g.lines) { line in
                        toolDetailRow(line)
                    }
                }
                .padding(.leading, 4)
                .padding(.top, 6)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 明细里的一行。工具名说人话，摘要一行截断 ——
    /// 以前是把整条命令行原样铺出来，一屏全是 `pwd && echo "--" && ls -la | head -20`
    ///
    /// 摘要被截断是故意的，但**点一下能摊开看全文**：完整命令 + 引擎回来的输出。
    /// 不然主人只能看见「跑命令 pwd && echo …」，它到底跑了什么、回了什么全看不到
    private func toolDetailRow(_ line: ToolLine, unconfirmed: Bool = false) -> some View {
        let parts = Self.splitToolText(line.text)
        // 能不能点开，看的是「有没有东西可看」，不是「detail 非空」。
        //
        // 以前这里只判 `line.detail`，结果**工具失败的那一行点不动**：
        // 失败的报错落在 `line.result` 里（`finishTool` 从 message.content 填的），
        // 而 `detail` 是空的 —— 按钮在那儿，按下去 `guard hasDetail` 直接 return，
        // 界面上就是"点了没反应"。主人想看 `EACCES: 工作目录不在授权工作区内`
        // 的完整报错，只能看到一个截断的摘要。
        func nonEmpty(_ s: String) -> Bool {
            !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let hasDetail = nonEmpty(line.detail) || nonEmpty(line.command) || nonEmpty(line.result)

        return VStack(alignment: .leading, spacing: 5) {
            Button {
                guard hasDetail else { return }
                Haptics.tap()
                inspectTool = line
            } label: {
                HStack(spacing: 6) {
                    switch line.style {
                    case .running where unconfirmed:
                        Text("未确认").font(.caption2).foregroundStyle(Palette.failDeep)
                    case .running:
                        ProgressView()
                            .scaleEffect(0.4)
                            .frame(width: 9, height: 9)
                    case .done:
                        Image(systemName: "checkmark")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(Palette.dimFaint)
                    case .failed:
                        Image(systemName: "exclamationmark")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(Palette.failSoft)
                    }

                    Text(parts.name)
                        .font(.system(.caption2, weight: .medium))
                        .foregroundStyle(line.style == .failed ? Palette.failSoft : Palette.dimSoft)
                        .lineLimit(1)

                    if !parts.detail.isEmpty {
                        Text(parts.detail)
                            .font(.system(.caption2))
                            .foregroundStyle(Palette.dimFaint)
                            .lineLimit(1)
                            // 中间截断：命令的尾巴（目标文件名、参数）往往比开头更有信息
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 0)

                    if hasDetail {
                        Image(systemName: VisualTheme.isStudio ? "square" : "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(Palette.faint)
                    }
                }
                // **命中区补到 44。**
                //
                // 视觉上这行只有 caption2 那么高（约 16-20pt），
                // 而它是**工具失败后唯一能点开看报错的地方** ——
                // 手指点不中就等于看不到失败原因
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel({
                let state = unconfirmed ? "未确认" : (line.style == .failed ? "失败" : (line.style == .running ? "在跑" : "完成"))
                let detail = parts.detail.isEmpty ? "" : "，\(parts.detail)"
                return "工具 \(parts.name) \(state)\(detail)"
            }())
            .accessibilityHint(hasDetail ? "点两下看完整输出" : "")
        }
        .opacity(line.style == .done ? 0.8 : 1)
    }

    // MARK: 思考那一行

    /// 想完了取**第一行**。dsh 就是这么取的（`ReasoningRow.firstLine`）：
    /// 首行是结论，后面的都是论证。
    static func firstThinkingLine(_ text: String) -> String {
        let head = text.prefix(while: { $0 != "\n" })
        return cleanThinkingSummary(String(head))
    }

    /// 还在想的时候取**上一个已写完段落的首行**（对齐 dsh 的
    /// `latestCompletedParagraphFirstLine`）。
    ///
    /// 为什么不取"最新一行"：最后那段还在往外吐字，一行能一截一截地变，
    /// 摘要在那儿跳，看着像抽筋。取上一个真正写完的段落，字是稳的。
    /// 只有一段的时候退回它的首行 —— 那是这时候唯一确定的东西
    static func lastThinkingLine(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        func blank(_ i: Int) -> Bool {
            lines[i].trimmingCharacters(in: .whitespaces).isEmpty
        }

        // 末尾的空行先跳过（正在吐字时常常尾巴上挂半截空行）
        var idx = lines.count - 1
        while idx >= 0 && blank(idx) { idx -= 1 }
        guard idx >= 0 else { return "" }

        // 当前段的起点
        var curStart = idx
        while curStart > 0 && !blank(curStart - 1) { curStart -= 1 }

        // 往前找上一段
        var prev = curStart - 1
        while prev >= 0 && blank(prev) { prev -= 1 }
        guard prev >= 0 else {
            return cleanThinkingSummary(lines[curStart])
        }
        var prevStart = prev
        while prevStart > 0 && !blank(prevStart - 1) { prevStart -= 1 }
        return cleanThinkingSummary(lines[prevStart])
    }

    /// 摘要那行的清洗。**只剥 `**`，别多做。**
    ///
    /// 这一版跟 dsh 一致（它只有一句 `replaceAll('**','')`）。
    /// 我上一版顺手把列表符、标题号、引用号全剥了，那是"当标题用"的思路 ——
    /// 现在摘要跟「思考」两个字并排放，剥太多反而剥出空壳
    static func cleanThinkingSummary(_ raw: String) -> String {
        raw.replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    /// 组标题。三种形状：
    ///   「正在跑命令 · 找他的原生工程」「跑了 8 个命令」「跑了 8 个命令 · 5 个失败」
    private static func groupTitle(_ g: ToolGroup) -> String {
        if g.isRunning {
            // 代表这一批的那个：取最后一个还在跑的——最新的那步最能说明"现在在干嘛"
            let rep = g.lines.last(where: { $0.style == .running })
                .map { splitToolText($0.text).detail } ?? ""
            let phrase = runningPhrase(g.lines)
            if let phrase {
                return rep.isEmpty ? phrase : "\(phrase) · \(rep)"
            }
            // 混着好几种工具：「正在跑 · xxx」读着最顺，别硬塞量词
            return rep.isEmpty ? "正在跑 \(g.lines.count) 个工具" : "正在跑 · \(rep)"
        }
        var text = "跑了 \(g.lines.count) \(toolUnit(g.lines))"
        if g.failed > 0 { text += " · \(g.failed) 个失败" }
        return text
    }

    /// 「正在跑」那一档的动词短语：整组同类才给得出（「正在跑命令」「正在搜文件」），
    /// 混着就返回 nil —— 否则会拼出「正在跑个命令」这种病句
    private static func runningPhrase(_ lines: [ToolLine]) -> String? {
        let phrases = Set(lines.map { phraseOf(rawToolName($0.text)) })
        guard phrases.count == 1, let p = phrases.first, p != "正在跑" else { return nil }
        return p
    }

    private static func phraseOf(_ raw: String) -> String {
        let n = raw.lowercased()
        if n.contains("bash") || n.contains("pwsh") || n.contains("shell") || n.contains("terminal") {
            return "正在跑命令"
        }
        if n.contains("glob") || n.contains("grep") || n.contains("search") { return "正在搜文件" }
        if n.contains("read") { return "正在读文件" }
        if n.contains("write") || n.contains("edit") || n.contains("replace") { return "正在改文件" }
        if n.contains("todo") { return "正在列计划" }
        return "正在跑"
    }

    /// 数量单位。整组都是同一类工具时说「个命令」「次搜索」，混着就说「个工具」。
    /// 注意这里必须看**原始**工具名 —— `splitToolText` 已经把名字翻成人话了，
    /// 拿它去 `contains("bash")` 永远不中
    private static func toolUnit(_ lines: [ToolLine]) -> String {
        let units = Set(lines.map { unitOf(rawToolName($0.text)) })
        return units.count == 1 ? (units.first ?? "个工具") : "个工具"
    }

    private static func unitOf(_ raw: String) -> String {
        let n = raw.lowercased()
        if n.contains("bash") || n.contains("pwsh") || n.contains("shell") || n.contains("terminal") {
            return "个命令"
        }
        if n.contains("glob") || n.contains("grep") || n.contains("search") { return "次搜索" }
        if n.contains("read") { return "次读取" }
        // todo 要排在 write 前面：`todo_write` 里含 "write"
        if n.contains("todo") { return "个计划" }
        if n.contains("write") || n.contains("edit") || n.contains("replace") { return "次改动" }
        return "个工具"
    }

    /// `名字 · 摘要` 里的**原始**名字（不翻译），判类别用
    private static func rawToolName(_ text: String) -> String {
        guard let r = text.range(of: " · ") else { return text }
        return String(text[text.startIndex..<r.lowerBound])
    }

    /// `ToolLine.text` 是 `名字 · 参数摘要`（失败时尾部再拼一个原因）。
    /// 只按**第一个**分隔符切开，摘要原样保留（它自己已经是一行截断过的）
    static func splitToolText(_ text: String) -> (name: String, detail: String) {
        guard let r = text.range(of: " · ") else {
            return (humanToolName(text), "")
        }
        let name = String(text[text.startIndex..<r.lowerBound])
        let detail = String(text[r.upperBound...])
        return (humanToolName(name), detail)
    }

    /// 工具名 → 人话。认不出来的原样显示（宁可生面孔，也别编一个错的）
    static func humanToolName(_ raw: String) -> String {
        let n = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if n.isEmpty { return "工具" }
        // 顺序有讲究：web_search 里也含 "search"，必须先认网页那一族
        if n.contains("web_search") { return "搜网页" }
        if n.contains("web_fetch") || n.contains("fetch") { return "抓网页" }
        if n.contains("ask_user") { return "问你" }
        if n.contains("bash") || n.contains("pwsh") || n.contains("terminal") || n.contains("shell") {
            return "跑命令"
        }
        if n.contains("glob") || n.contains("grep") || n.contains("fs_search") { return "搜文件" }
        if n.contains("read") { return "读文件" }
        // todo 排在 write 前面：`todo_write` 里含 "write"
        if n.contains("todo") { return "列计划" }
        if n.contains("write") || n.contains("edit") || n.contains("replace") { return "改文件" }
        if n.contains("subagent") { return "派分身" }
        if n.contains("job") { return "后台任务" }
        if n.contains("skill") { return "看技能" }
        if n.contains("office") { return "处理文档" }
        return raw
    }

    // MARK: - 空会话

    private var emptyHero: some View {
        VStack(spacing: 14) {
            Text("今天想做什么？")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Palette.ink)

            HStack(spacing: 10) {
                // 工作目录没读到的时候别写「引擎没给」—— 那不像人话，
                // 而且让人以为引擎坏了。写「默认工作区」，它本来就是这个意思
                pill(icon: "folder",
                     text: store.currentWorkspace.isEmpty ? "默认工作区" : store.currentWorkspace) {
                    showWorkspacePicker = true
                }
                // **这颗胶囊显示「模式」= agent preset，不是权限档。**
                //
                // 它是「新会话对话框里选的那个」的镜像 —— 主人在那里挑
                // `standard` / `minimal` / `ptc` / `cordis`，选完点「开始」，
                // 那颗胶囊就该写着它选的那个。
                //
                // 以前这里写的是 `currentMode.shortName`（权限档：
                // read-only / workspace-write / danger-full-access）——
                // 两个完全不同的东西：preset 是 YAML 声明的一整套插件组合，
                // 权限档只是沙箱 × 审批的两旋钮。主人原话：
                // 「新会话那个右边的玻璃胶囊应该显示展开里选择的内容，
                //   不是跟随加号里的显示」
                //
                // 点它打开 `modePanel`（那里列 preset 清单，和对话框同一个来源
                // `store.agentPresets`）
                pill(icon: "square.grid.2x2", text: store.agentPresetName) {
                    withAnimation(Motion.spring(response: 0.26, dampingFraction: 0.86)) { showModePanel = true }
                }
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }

    private func pill(icon: String, text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(.footnote, weight: .medium))
                    .foregroundStyle(Palette.iconDeep)
                Text(text)
                    .font(.system(.subheadline))
                    .foregroundStyle(Palette.inkSoft)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(.caption2, weight: .semibold))
                    .foregroundStyle(Palette.faint)
            }
            .frame(minWidth: 44, minHeight: 32)
            .padding(.horizontal, 6)
        }
        .nearPillButton()
        .frame(minHeight: 44)
        .accessibilityLabel(text)
    }

    // MARK: - 顶栏

    private var topBar: some View {
        HStack(spacing: 6) {
            Button { store.showSessions = true } label: {
                Image(systemName: "sidebar.left").glassCircle(36)
            }.accessibilityLabel("会话列表")
            Button {
                store.chromeHidden = false
                chatZoom.toggle()
            } label: {
                Image(systemName: chatZoom ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .glassCircle(36)
            }.accessibilityLabel(chatZoom ? "还原会话" : "全屏消息")
            Spacer()
            Button {
                NearBrowser.shared.showPreview()
                showBrowser = true
            } label: {
                Image(systemName: "globe").glassCircle(36)
            }.accessibilityLabel("浏览器")
            Menu {
                Text(store.sessionName)
                if showJumpBottom { jumpBottomButton }
                Button { store.newSession() } label: { Label("新会话", systemImage: "square.and.pencil") }
                if !store.sessionId.isEmpty {
                    Button { store.fork(from: nil) } label: {
                        Label(store.forkingSession ? "正在分叉…" : "从最近完成的对话分叉", systemImage: "arrow.triangle.branch")
                    }
                    .disabled(store.busy || store.forkingSession)
                }
                Button { renameDraft = store.sessionName; showRename = true } label: { Label("重命名", systemImage: "pencil") }
                Button { UIPasteboard.general.string = store.sessionId; toastText = "会话 ID 已复制" } label: {
                    Label("复制会话 ID", systemImage: "doc.on.doc")
                }
                Button { showWorkbench = true } label: { Label("工作台", systemImage: "rectangle.3.group") }
                Button { showJobsSheet = true } label: { Label("任务", systemImage: "checklist") }
                Button { showUsageSheet = true } label: { Label(store.usageFraction.map { "上下文用量 \(Int(($0 * 100).rounded()))%" } ?? "上下文用量", systemImage: "chart.pie") }
                if engineReady {
                    Button { showEngineUI = true } label: { Label("引擎界面", systemImage: "bolt") }
                }
            } label: {
                Image(systemName: "ellipsis").glassCircle(36)
            }.accessibilityLabel("会话选项")
        }
        .font(.system(size: 18, weight: .medium))
        .buttonStyle(GlassPressStyle()).foregroundStyle(Palette.ink)
        .padding(.horizontal, 14).padding(.top, padLayout == nil ? Screen.top + 4 : 4)
    }

    // MARK: - 输入条

    private var composer: some View {
        let hidden = !studioTheme && store.chromeHidden
        return VStack(spacing: 0) {
            if let t = toastText {
                Text(t)
                    .font(.system(.caption, weight: .medium))
                    .foregroundStyle(Palette.inkMuted)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 4)
                    .id(t)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                            // 只有还是这一句才清：期间来了新的就别把新的吃掉
                            guard toastText == t else { return }
                            withAnimation(Motion.spring(response: 0.2, dampingFraction: 0.86)) {
                                toastText = nil
                            }
                        }
                    }
            }
            if let attachmentHint {
                Text(attachmentHint).font(.caption2).foregroundStyle(Palette.inkMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .onTapGesture { self.attachmentHint = nil }
            }
            attachmentStrip
            // **「状态条」那个开关真生效。**
            //
            // 它以前是个没人读的 toggle（`SettingsData` 里摆了 `key: "statusBar"`，
            // 全仓没有一处读 `near.statusBar`）—— 主人关掉它什么也不变。
            // 现在挂在渲染这一行上：关掉就不画「等你回一句 / 引擎在重试」那条。
            //
            // 走 UserDefaults 而不是 `store.toggles`：这个 View 里读 `@Published`
            // 字典要跟 `AppStore` 在同一个隔离域，读 UserDefaults 更省事
            if let hint = ear.inputHint {
                Label(hint, systemImage: "waveform")
                    .font(.caption)
                    .foregroundStyle(Palette.ink)
                    .lineLimit(2)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 5)
            } else if Self.statusBarOn { statusDock }
            connectionHint
            inputBar
                .padding(.horizontal, studioTheme ? 5 : 12)
        }
        .padding(.top, 8)
        // 输入条自身只留装饰间距。键盘、安全区和底栏由父容器处理。
        .padding(.bottom, kbHeight > 0 ? 0 : composerBottom)
        .layoutPriority(1)
        .offset(y: hidden ? 140 : 0)
        .opacity(hidden ? 0 : 1)
        // 量外层布局边界，避开收起动画的位移。收起后只保留底栏和安全区。
        .anchorPreference(key: MessageChrome.self, value: hidden ? .bottom : .top) { .init(input: $0) }
        .allowsHitTesting(!hidden)
        .animation(Motion.spring(response: 0.32, dampingFraction: 0.86), value: hidden)
    }

    /// 状态统一到底部这一条小字。
    ///
    /// 以前状态只挂在角色名牌下面（`NamePill`），一轮里「正在想 / 正在写」还会
    /// 跟消息流里的工具行混在一起看。现在：**这里一条**，小字、淡色、单独一行；
    /// 后台任务收成一枚小胶囊贴在右边，不再一行行列。
    /// 跑完就整条收掉 —— 空闲时不该在输入条上多一行字
    @ViewBuilder
    private var statusDock: some View {
        // **重试中要单独说一句。**
        //
        // 引擎在 provider 出错时会自己重试（`llm-retry`：发一个 kind=error 的
        // finish 分片 → 等一会儿 → 再发一次）。这期间这一轮还在跑，
        // 界面上什么都没变 —— 看着像卡住。把那次失败的原因摆出来，
        // 主人就知道「它在重试，不是断了」
        let retryNote = EngineChatService.shared.lastAttemptFailure
        // 底部这条现在只剩一件事：**等你回答**。正在跑、用时那些都搬到
        // 圆脸下面那行（`faceStatus`）了 —— 这儿再写一遍就是双份，还会每帧跳
        let line: String? = (store.busy && store.stateKey == "waiting") ? "等你回一句" : nil
        // 后台任务：真数来自引擎 `job/list` 那份名单（`NearJobs`）。
        // 以前这里是 `store.backgroundTasks` —— 从没被赋过值，恒 0：
        // 所以「N 个后台任务运行中」那枚胶囊一直没出现过
        let tasks = max(store.backgroundTasks, jobs.runningCount)

        if line != nil || tasks > 0 || (retryNote != nil && store.busy) {
            HStack(spacing: 8) {
                if let line {
                    HStack(spacing: 5) {
                        ProgressView()
                            .scaleEffect(0.45)
                            .frame(width: 10, height: 10)
                        Text(line)
                            .font(.system(.caption2))
                            .foregroundStyle(Palette.dimFaint)
                            .lineLimit(1)
                    }
                }

                if let retryNote, store.busy {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 9, weight: .semibold))
                        // 原因只取一行、截短：输入条上放不下整段 provider 原文，
                        // 完整那句在「设置 → 引擎 → 诊断」里能看到
                        Text("引擎在重试 · \(EngineChatService.oneLine(retryNote, limit: 28))")
                            .font(.system(.caption2, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .foregroundStyle(Palette.warn)
                }

                Spacer(minLength: 0)

                if tasks > 0 {
                    Button {
                        Haptics.tap()
                        showJobsSheet = true
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Palette.warn)
                                .frame(width: 5, height: 5)
                            Text("\(tasks) 个后台任务运行中")
                                .font(.system(.caption2, weight: .medium))
                                .foregroundStyle(Palette.dimSoft)
                                .lineLimit(1)
                            Image(systemName: VisualTheme.isStudio ? "square" : "chevron.right")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(Palette.faint)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .frame(minHeight: 28)
                        .background(NearPill().fill(Palette.cardSoft))
                        .overlay(NearPill().stroke(Palette.line, lineWidth: 1))
                        .contentShape(NearPill())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("查看 \(tasks) 个后台任务")
                }
            }
            .padding(.horizontal, 21)
            .padding(.bottom, 6)
            .transition(.opacity)
        }
    }

    /// 一段用时 → 人话。**照鱼袋 `TimelineFormat.duration` 的写法**：
    ///   45 秒 · 1分2秒 · 1小时0分0秒
    ///
    /// 以前这里只会写「N 秒」—— 跑到两三分钟就是「用时 180 秒」，
    /// 读的人还得自己除。鱼袋那边直接用分秒、时分秒两档
    static func durationText(_ seconds: Int) -> String {
        let total = max(0, seconds)
        if total < 60 { return "\(total) 秒" }
        if total < 3600 { return "\(total / 60) 分 \(total % 60) 秒" }
        return "\(total / 3600) 小时 \(total / 60 % 60) 分 \(total % 60) 秒"
    }

    /// 通道状态条。**只有不正常的时候才占位置** —— 通着的时候不该在输入条上多一行字。
    /// 以前没有这一层：断线了输入条照样一副能用的样子，点发送静默失败，看着像她不理人
    @ViewBuilder
    private var connectionHint: some View {
        let link = store.engineConnection
        let issue = engine.lastError ?? store.engineConnectionIssue
        // **「停止没送出去」也要说出来。**
        //
        // 那条以前是 `_ = try?`，失败一个字不留：界面显示已停，引擎还在跑工具
        // 改文件 —— 主人以为停了，实际没有。现在 `EngineChatService` 会把原因
        // 写进 `lastCancelFailure`，这里跟断线提示同一条位置摆出来
        let cancelFail = store.cancelFailure
        if link.blocksSending || cancelFail != nil {
            HStack(spacing: 6) {
                Image(systemName: link.blocksSending
                      ? (link == .offline ? "bolt.horizontal.circle"
                                          : "arrow.triangle.2.circlepath")
                      : "exclamationmark.circle")
                    .font(.system(.caption2, weight: .semibold))

                Text(link.blocksSending
                     ? (issue.map { "\(link.label) · \($0)" } ?? link.detail)
                     : "停止没送出去：\(cancelFail ?? "")。引擎那边可能还在跑。")
                    .font(.system(.caption2))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

                if link == .offline || store.engineConnectionIssue != nil {
                    Button("重连") {
                        Haptics.select()
                        if engine.phase == .error || engine.phase == .installed {
                            engine.start { _ in }
                        } else {
                            store.reconnectEngineChannel()
                        }
                    }
                    .font(.system(.caption2, weight: .semibold))
                    .foregroundStyle(Palette.blue)
                    .buttonStyle(.plain)
                    // 命中区补到 44：`.caption2` 只有 17pt 高，
                    // 而这是断线之后唯一能自救的按钮
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(link.blocksSending
                             ? (link == .offline ? Palette.failDeep : Palette.warn)
                             : Palette.failDeep)
            .padding(.horizontal, 17)
            .padding(.bottom, 6)
            .transition(.opacity)
        }
    }

    // MARK: - 审批

    /// 引擎卡在审批上时弹的那张卡。两个按钮都是**真发回引擎**的
    /// （一元 `POST /api/$events/result`，见 `EngineChatService.answerApproval`），
    /// 不是只在界面上把卡片收起来
    @ViewBuilder
    private var approvalLayer: some View {
        if let a = store.approval {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "hand.raised.fill")
                        .font(.system(.caption, weight: .semibold))
                        .foregroundStyle(Palette.warn)
                    Text("要我动手吗")
                        .font(.system(.callout, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                    Spacer(minLength: 6)
                    Text(a.toolName)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(Palette.dim)
                        .lineLimit(1)
                }

                if !a.reason.isEmpty {
                    Text(a.reason)
                        .font(.system(.footnote))
                        .foregroundStyle(Palette.ink.opacity(0.72))
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    Button {
                        Haptics.select()
                        store.respondApproval(allow: false)
                    } label: {
                        Text("拒绝")
                            .font(.system(.footnote, weight: .medium))
                            .foregroundStyle(Palette.failDeep)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(NearPill().fill(Palette.failWash))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // **发送中就锁住，防连点。**
                    // 应答是一条一元 RPC，连点就会重复提交同一个 eventId；
                    // 引擎那边重复提交是不是幂等没验过（要真机），先别给它这个机会
                    .disabled(store.approvalSending)
                    .opacity(store.approvalSending ? 0.45 : 1)

                    Button {
                        Haptics.select()
                        store.respondApproval(allow: true)
                    } label: {
                        HStack(spacing: 6) {
                            // 发送中给一个转圈：卡片还留着（可能失败要重试），
                            // 但主人得看得出「已经点到了、正在送」
                            if store.approvalSending {
                                ProgressView().scaleEffect(0.6).tint(.white)
                            }
                            Text("同意")
                                .font(.system(.footnote, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(NearPill().fill(Palette.inkDeep))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.approvalSending)
                    .opacity(store.approvalSending ? 0.45 : 1)
                }
            }
            .padding(16)
            .background {
                if VisualTheme.isStudio { StudioPanel() }
                else {
                    RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 20, style: .continuous)
                        .fill(Color.white)
                        .shadow(color: Palette.shadow.opacity(0.16), radius: 20, x: 0, y: 8)
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    // MARK: - 提问（ask_user_question）

    /// 引擎的 `ask_user_question` 在等人答。
    ///
    /// 以前这条事件没人接：界面上只剩一行孤零零的 `ask_user_question`，
    /// 引擎就一直等在那儿，点什么都没用。现在弹一张卡，答完把
    /// `{answers:[{id, selected:[label 原文…]}]}` 真发回 `$events/result`
    @ViewBuilder
    private var questionLayer: some View {
        if let q = store.userQuestion {
            QuestionCard(
                question: q,
                answer: { answers in store.answerUserQuestion(answers) },
                dismiss: { store.dismissUserQuestion() }
            )
            .padding(.horizontal, 18)
            // 自填答案时键盘会起来，整张卡跟着抬上去，别被压住
            .padding(.bottom, 8)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .id(q.id)
        }
    }

    /// 通道断着的时候发送键按不动。忙的时候它是「停止」，不受影响
    private var sendBlocked: Bool {
        !store.busy && store.engineConnection.blocksSending
    }

    private var inputBar: some View {
        // 选择器先写入 attachments，按发送时图片才转入 pendingImages。
        let hasDraft = !store.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !attachments.isEmpty || !store.pendingImages.isEmpty
        return HStack(alignment: .center, spacing: studioTheme ? 2 : 4) {
            Button {
                // **这个是开关，不是「只开」。**
                //
                // 以前这里无条件 `showPlus = true`，而图标是跟着 state 变的
                // （开了就显示 xmark）—— 于是点那个 ✕ 等于又把它设成 true，
                // 面板永远关不掉。这就是「点加号不能收起」。
                // 顺手把展开的子面板一起收：下次点开是干净的
                Haptics.select()
                withAnimation(Motion.spring(response: 0.32, dampingFraction: 0.82)) {
                    if showPlus {
                        showPlus = false
                        expandModels = false
                        expandModes = false
                        // **「思考程度」那块也得收。**
                        // 漏了这一句的后果：上次展开着「思考程度」关掉面板，
                        // 下次打开它一上来就是展开的，而模型/权限是折的 ——
                        // 跟「一次只调一样」的互斥设计自相矛盾，看着像面板记错了状态
                        expandEffort = false
                    } else {
                        // 开面板先收键盘：不然面板被键盘顶着，一半在屏幕外
                        inputFocused = false
                        showPlus = true
                    }
                }
            } label: {
                ZStack {
                    // 由按钮统一处理按压，切换面板时只触发一次选择反馈。
                    if studioTheme {
                        StudioIcon(glyph: showPlus ? .close : .plus)
                            .frame(width: 40, height: 40).background(StudioPanel(fill: StudioPalette.title))
                    } else {
                        Image(systemName: "plus")
                            .font(.system(.callout, weight: .medium))
                            .foregroundStyle(showPlus ? Palette.iconDeep : Palette.ink)
                            .rotationEffect(.degrees(showPlus ? 45 : 0))
                            .animation(Motion.reduceMotion || !Motion.animEnabled ? nil : Motion.open, value: showPlus)
                            .background(Circle().fill(Palette.iconDeep.opacity(showPlus ? 0.15 : 0.07)).frame(width: 36, height: 36))
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(GlassPressStyle(feedback: false))
            .contentShape(Rectangle())
            .accessibilityLabel(showPlus ? "关闭附件面板" : "附件和会话选项")

            // 多行自适应：最多五行，再多就在里面滚。
            //
            // **占位文字跟着忙不忙变。** 一轮在跑的时候回车不再是"发新消息"，
            // 而是插进当前那一轮 —— 不写出来的话，主人会以为发送框坏了
            TextField(ear.continuous ? ear.continuousHint : (store.busy ? "插一句进去（回车）" : "和她说点什么"),
                      text: $store.input, axis: .vertical)
                .font(studioTheme ? .studio(12) : .system(.callout))
                .foregroundStyle(Palette.ink)
                .lineLimit(1...5)
                .fixedSize(horizontal: false, vertical: true)
                .focused($inputFocused)
                .submitLabel(.send)
                .onSubmit { sendWithAttachments() }
                .padding(.vertical, studioTheme ? 9 : 4)
                .padding(.horizontal, studioTheme ? 7 : 0)
                .background { if studioTheme { StudioPanel(recessed: true) } }

            // 单发第二次点击只结束录音，再次点击可取消推理。
            // 连发模式下再点是停掉
            Button {
                Haptics.select()
                if ear.isListening {
                    if ear.continuous { ear.finishContinuous() } else { ear.endUtterance() }
                } else {
                    // 单发只改本会话的原草稿。识别完成后由用户确认文字、附件并发送。
                    let generation = store.sessionGeneration
                    let draft = store.input
                    var lastWritten = draft
                    ear.listen(onPartial: { t in
                        guard generation == store.sessionGeneration else { return }
                        guard store.input == lastWritten else {
                            ear.stop()
                            pushToast("输入框已编辑，已停止听写并保留修改")
                            return
                        }
                        let t = draft + t
                        lastWritten = t
                        if store.input != t { store.input = t }
                    }, onDone: { text in
                        guard generation == store.sessionGeneration else { return }
                        guard store.input == lastWritten else {
                            pushToast("输入框已编辑，已保留修改")
                            return
                        }
                        let text = draft + text
                        store.input = text
                        let recording = ear.recordingID
                        DispatchQueue.main.async {
                            guard recording == ear.recordingID, generation == store.sessionGeneration else { return }
                            guard store.input == text else { return }
                            pushToast("听写已填入，可编辑后发送")
                        }
                    })
                }
            } label: {
                Image(systemName: ear.finishing && !ear.continuous ? "xmark.circle.fill" : (ear.isListening ? "mic.fill" : "mic"))
                    .font(.system(.callout, weight: .medium))
                    .foregroundStyle(ear.isListening ? Palette.fail : Palette.iconGray)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(GlassPressStyle(feedback: false))
            .contextMenu {
                if !ear.isListening {
                    Button("连续语音输入 · 停顿后自动发送") {
                        let ids = Set(attachments.map(\.id))
                        store.startContinuousVoice { prepareAttachments(only: ids) }
                    }
                }
            }
            .accessibilityLabel(ear.continuous ? "停止连续语音输入" : (ear.finishing ? "取消识别" : (ear.isListening ? "结束录音并填入文字" : "离线语音输入")))

            TaskPiPButton(busy: store.busy) { store.approvalNotice = $0 }

            Button {
                // **忙的时候这颗按钮一分为二。**
                //
                // 以前 `busy` 一律变成「停止」—— 于是想插话的人只能先掐掉整轮
                // 再重说。现在：框里有字就是「插话」，框里空着才是「停止」。
                if store.busy {
                    if hasDraft { sendWithAttachments() } else { store.cancel() }
                } else {
                    sendWithAttachments()
                }
            } label: {
                // 忙、且框里有字：这颗键是「插一句」，换成箭头；忙且空着才是停止
                let showsSend = !store.busy || hasDraft
                ZStack {
                    if studioTheme {
                        Text(showsSend ? (store.busy ? "插话" : "发送") : "停止")
                            .font(.studio(12)).foregroundStyle(StudioPalette.ink)
                            .frame(width: 44, height: 40)
                            .background(StudioPanel(fill: showsSend ? StudioPalette.accent : StudioPalette.title))
                            .opacity(sendBlocked ? 0.55 : 1)
                    } else {
                        Circle()
                            .fill(showsSend
                                  ? (sendBlocked ? Palette.dotGray : Palette.iconDeep)
                                  : Palette.fail)
                            .frame(width: 36, height: 36)
                            .shadow(
                                color: (showsSend ? Palette.iconDeep : Palette.fail).opacity(sendBlocked ? 0 : 0.22),
                                radius: 6, x: 0, y: 4
                            )
                        Image(systemName: showsSend ? Icon.send : Icon.stop)
                            .font(.system(.footnote, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(GlassPressStyle())
            // 通道断着就按不动 —— 按了也发不出去
            .disabled(sendBlocked)
            // **这颗按钮的 label 必须跟着实况走。**
            //
            // 它是全项目唯一「点下去会做什么是变的」按钮（发新消息 / 插话 / 停止），
            // 而 VoiceOver 不认识那三个 SF Symbol 名 —— 会念成
            // "arrow.up" 或者干脆什么都不念。变化的东西不给标签，
            // 盲操作就是纯猜
            .accessibilityLabel({
                if !store.busy { return "发送" }
                return hasDraft ? "插一句进当前这轮" : "停止这一轮"
            }())
        }
        .padding(.leading, studioTheme ? 2 : 6)
        .padding(.trailing, 6)
        .padding(.vertical, studioTheme ? 2 : 6)
        .frame(minHeight: studioTheme ? 48 : 50)
        .animation(Motion.spring(response: 0.2, dampingFraction: 0.86), value: store.busy)
        // 椭圆胶囊，跟底栏一个厚度
        .background {
            if studioTheme { StudioPanel(fill: StudioPalette.raised) }
            else {
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(Palette.wash.opacity(inputFocused ? 0.72 : 0.38))
                    .overlay {
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .strokeBorder(Palette.iconDeep.opacity(inputFocused ? 0.38 : 0.07), lineWidth: 1)
                    }
                    .shadow(color: Palette.iconDeep.opacity(inputFocused ? 0.12 : 0.05), radius: 10, y: 3)
                    .animation(Motion.select, value: inputFocused)
            }
        }
        // 语音那边出的错（没授权 / 开不了麦克风）弹一句 toast
        .onChange(of: ear.notice) { v in
            if let v { pushToast(v); ear.notice = nil }
        }
    }

    // MARK: - 工作区选择

    private var workspacePicker: some View {
        ZStack {
            Color.black.opacity(0.22)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(Motion.spring(response: 0.2, dampingFraction: 0.86)) { showWorkspacePicker = false }
                }

            VStack(spacing: 0) {
                Text("工作区")
                    .font(.system(.footnote, weight: .medium))
                    .foregroundStyle(Palette.dim)
                    .padding(.top, 14)
                    .padding(.bottom, 8)

                ForEach(store.workspaces) { ws in
                    Button {
                        store.requestWorkspace(ws.name)
                        withAnimation(Motion.spring(response: 0.2, dampingFraction: 0.86)) { showWorkspacePicker = false }
                    } label: {
                        HStack(spacing: 10) {
                            Text(ws.name)
                                .font(.system(.callout))
                                .foregroundStyle(Palette.ink)
                            Spacer()
                            if ws.name == store.currentWorkspace {
                                Image(systemName: "checkmark")
                                    .font(.system(.footnote, weight: .semibold))
                                    .foregroundStyle(Palette.ink)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(GlassPressStyle())
                }

                Button {
                    openSettings("home")
                    withAnimation(Motion.spring(response: 0.2, dampingFraction: 0.86)) { showWorkspacePicker = false }
                } label: {
                    Text("＋ 添加工作区")
                        .font(.system(.callout))
                        .foregroundStyle(Palette.inkSoft)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(GlassPressStyle())
            }
            .padding(.bottom, 6)
            .frame(width: 262)
            .background(GlassSurface(radius: 26, strength: 1.25))
            .transition(.scale(scale: 0.94).combined(with: .opacity))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 附件

    /// 连发只带上开麦时已经选中、发出前没有移除的附件。
    private func prepareAttachments(only ids: Set<UUID>? = nil) {
        let selected = attachments.filter { ids?.contains($0.id) ?? true }
        if !selected.isEmpty {
            // 图片真发：读成 base64 塞进 session/prompt 的 image content part。
            // 以前是往文本里拼一句「【图片：name】」——引擎只能看到一个占位符，
            // 所以她回「我只收到一串字符，看不到画面」
            let pics = selected.filter { $0.isImage }
            let docs = selected.filter { !$0.isImage }
            store.pendingImages = pics.compactMap { a in
                guard let raw = a.imageData else { return nil }
                // **发之前先压**。手机截图原图动辄三四兆，base64 之后还要再涨三成：
                //   · 塞进 prompt → 引擎/模型那头直接拒（「服务器发出错误的响应」）
                //   · 留在消息里 → 一条消息几兆，发几条内存就爆（闪退）
                // 压到长边 1280、JPEG 0.72，一张截图通常落到两三百 KB，肉眼看不出
                let d = Self.shrink(raw)
                return EngineChatService.EngineImage.from(data: d, name: a.name)
            }
            if !docs.isEmpty {
                let blocks = docs.map { $0.promptBlock }.joined(separator: "\n\n")
                let base = store.input.trimmingCharacters(in: .whitespacesAndNewlines)
                store.input = base.isEmpty ? blocks : base + "\n\n" + blocks
            }
            attachments.removeAll { ids?.contains($0.id) ?? true }
        }
    }

    private func sendWithAttachments() {
        if ear.isListening && !ear.continuous { ear.stop() }
        prepareAttachments()
        store.send()
    }

    /// 发图前把尺寸和体积压下来。
    ///
    /// 两头的账都在这一个函数里：
    ///   · 上游 —— 原图 base64 之后动辄四五兆，`session/prompt` 送过去
    ///     引擎或模型那边会拒，界面上就是「断了：服务器发出错误的响应」
    ///   · 本地 —— `ChatMessage.images` 存的是原始字节，一条消息几兆，
    ///     发几张内存就顶到系统上限，App 被直接杀掉（闪退）
    ///
    /// 本来就小的图不动它（免得白白掉画质）
    private static func shrink(_ data: Data,
                               maxSide: CGFloat = 1280,
                               quality: CGFloat = 0.72) -> Data {
        guard data.count > 400_000 else { return data }
        guard let img = UIImage(data: data), img.size.width > 0, img.size.height > 0 else {
            return data
        }
        let w = img.size.width
        let h = img.size.height
        let scale = min(1, maxSide / max(w, h))
        let target = CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())

        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = 1
        fmt.opaque = true                     // 截图没有透明通道，opaque 能再省一截
        let redrawn = UIGraphicsImageRenderer(size: target, format: fmt).image { _ in
            img.draw(in: CGRect(origin: .zero, size: target))
        }
        return redrawn.jpegData(compressionQuality: quality) ?? data
    }

    private func handleFileResult(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, !urls.isEmpty else { return }
        let workspace = URL(fileURLWithPath: NearEngine.shared.workspacePath, isDirectory: true)
        importBatch(urls) { url in
            try await NearFileImport.read(url, workspace: workspace)
        }
    }

    private func loadPickedPhoto() {
        let items = photoItem
        guard !items.isEmpty else { return }
        photoItem.removeAll()
        importBatch(items) { item in
            guard let data = try await item.loadTransferable(type: Data.self),
                  UIImage(data: data) != nil else { throw CocoaError(.fileReadCorruptFile) }
            return Attachment(name: "照片", imageData: Self.shrink(data))
        }
    }

    private func importBatch<T>(_ items: [T], read: @escaping (T) async throws -> Attachment) {
        let session = store.sessionId
        let generation = store.sessionGeneration
        attachmentHint = "正在读取 \(items.count) 个附件"
        Task { @MainActor in
            var added = 0
            for item in items {
                guard !Task.isCancelled, generation == store.sessionGeneration, session == store.sessionId else { return }
                let attachment = try? await read(item)
                guard !Task.isCancelled, generation == store.sessionGeneration, session == store.sessionId else { return }
                if let attachment { attachments.append(attachment); added += 1 }
            }
            let failed = items.count - added
            attachmentHint = failed == 0 ? nil : "\(failed) 个附件读取失败，点按收起"
        }
    }

    /// 「状态条」开关（`设置 → 外观 → 状态条`）。
    ///
    /// 默认开。走 UserDefaults：`AppStore.binding(toggle:)` 把 `statusBar`
    /// 同步写进 `near.statusBar`，这里读。
    static var statusBarOn: Bool {
        let d = UserDefaults.standard
        if d.object(forKey: "near.statusBar") == nil { return true }
        return d.bool(forKey: "near.statusBar")
    }

    /// 输入框上面那一排小卡片，显示挂上来的附件
    @ViewBuilder
    private var attachmentStrip: some View {
        if !attachments.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(attachments) { a in
                        HStack(spacing: 6) {
                            if let d = a.imageData, let img = UIImage(data: d) {
                                Image(uiImage: img)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 30, height: 30)
                                    .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 7, style: .continuous))
                            } else {
                                Image(systemName: "doc.text")
                                    .font(.system(.footnote))
                                    .foregroundStyle(Palette.link)
                            }
                            Text(a.name)
                                .font(.system(.caption2))
                                .foregroundStyle(Palette.inkMuted)
                                .lineLimit(1)
                            Button {
                                attachments.removeAll { $0.id == a.id }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(.caption2, weight: .bold))
                                    .foregroundStyle(Palette.placeholder)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(GlassPressStyle())
                            .accessibilityLabel("移除附件 " + a.name)
                        }
                        .padding(.leading, 10)
                        .padding(.trailing, 2)
                        .background(NearPill().fill(Palette.cardSoft))
                        .overlay(NearPill().strokeBorder(Palette.line, lineWidth: 0.8))
                    }
                }
                .padding(.horizontal, 18)
            }
            .frame(height: 44)
            .padding(.bottom, 4)
        }
    }

    // MARK: - 加号面板

    private func dismissOptions() {
        withAnimation(Motion.close) {
            showPlus = false
            expandModels = false
            expandModes = false
            expandEffort = false
        }
    }

    private var optionsHandle: some View {
        Capsule()
            .fill(Palette.iconGray.opacity(0.48))
            .frame(width: 38, height: 5)
            .frame(maxWidth: .infinity, minHeight: 30)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 5, coordinateSpace: .global)
                    .updating($sheetPull) { value, pull, _ in
                        pull = max(0, value.translation.height)
                    }
                    .onEnded { value in
                        let distance = value.translation.height
                        guard distance > 80 || (distance > 16 && value.predictedEndTranslation.height > 150) else { return }
                        Haptics.soft()
                        dismissOptions()
                    }
            )
            .accessibilityLabel("下拉关闭附件面板")
            .accessibilityAction { dismissOptions() }
    }

    private var plusSheet: some View {
        ZStack(alignment: .bottom) {
            Palette.knob.opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture { dismissOptions() }

            VStack(spacing: 14) {
                if studioTheme {
                    StudioTitleBar(title: "附件和会话选项", trailing: "TOOLS")
                } else {
                    optionsHandle
                }

                HStack(spacing: 10) {
                    sheetTile(icon: "rectangle.3.group", name: "工作台") {
                        showPlus = false
                        inputFocused = false
                        showWorkbench = true
                    }
                    sheetTile(icon: Icon.camera, name: "相机") {
                        showPlus = false
                        if UIImagePickerController.isSourceTypeAvailable(.camera) {
                            showCamera = true
                        } else {
                            showPhotoPicker = true
                        }
                    }
                    sheetTile(icon: Icon.photo, name: "照片") {
                        showPlus = false
                        DispatchQueue.main.async { showPhotoPicker = true }
                    }
                    sheetTile(icon: Icon.file, name: "文件") {
                        showPlus = false
                        DispatchQueue.main.async { showFilePicker = true }
                    }
                }
                .padding(.horizontal, 16)

                Text("云端文件变灰时，在「文件」中长按 → 立即下载。飞书可先分享 → 存储到「文件」→ 我的 iPhone。二进制文件会复制到工作区。")
                    .font(.caption).foregroundStyle(Palette.dim).padding(.horizontal, 16)
                    .fixedSize(horizontal: false, vertical: true)

                // 连发语音指令：一直听着，一句说完就发给 AI 去执行，接着听下一句
                Button {
                    showPlus = false
                    if ear.isListening {
                        ear.finishContinuous()
                    } else {
                        let ids = Set(attachments.map(\.id))
                        store.startContinuousVoice { prepareAttachments(only: ids) }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: (ear.isListening && ear.continuous) ? "mic.fill" : "waveform")
                        Text((ear.isListening && ear.continuous) ? "连发语音指令 · 正在听（点一下停）"
                                                                 : "连发语音指令（常听，说完就执行）")
                    }
                    .frame(maxWidth: .infinity, minHeight: 32)
                }

                Button {
                    showPlus = false
                    inputFocused = false
                    showJobsSheet = true
                } label: {
                    HStack { Text("任务管理器 · 睡醒验收"); TaskAlertBadge() }
                }.frame(maxWidth: .infinity, minHeight: 32)

                // 模型：点一下就地展开选，不往设置页跳。
                // 以前点它直接切到「设置 → 模型」—— 一个浮层里的行把人送去别的页面，
                // 而且模型这一栏本来就是个选择器，不是入口
                VStack(spacing: 0) {
                    Button {
                        Haptics.select()
                        withAnimation(Motion.spring(response: 0.26, dampingFraction: 0.86)) {
                            expandModels.toggle()
                            // **三块展开互斥。**
                            //
                            // 每块限高 320pt，三个同时展开就是 960pt ——
                            // 小屏、横屏、键盘弹起时一定把面板撑出屏幕。
                            // 主人一次只调一样，开一个新的就收掉旧的
                            if expandModels { expandModes = false; expandEffort = false }
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: Icon.model)
                                .font(.system(.body))
                                .foregroundStyle(Palette.inkSoft)
                                .frame(width: 21)
                            Text("模型")
                                .font(.system(.callout))
                                .foregroundStyle(Palette.inkSoft)
                            Spacer()
                            Text(modelLine)
                                .font(.system(.subheadline))
                                .foregroundStyle(Palette.dim)
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(.caption, weight: .semibold))
                                .foregroundStyle(Palette.chevron)
                                .rotationEffect(.degrees(expandModels ? 180 : 0))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RowPressStyle())

                    if expandModels {
                        // **走引擎时列引擎的真清单**（跨 provider 收集）。
                        // 点了真发 `settings/update("agent-default-model", {provider, model})`。
                        //
                        // **必须限高 + 能滚。** 引擎有 16 个以上模型，一次全摊开
                        // 会把整块面板撑到屏幕外，什么都点不着（主人报的
                        // 「选择模型直接全部打开了把屏幕全挡住了」）。
                        //
                        // **但只写 `.frame(maxHeight: 320)` 就把列表写没了。**
                        // ScrollView 在竖直方向没有固有高度：给它一个「上限」
                        // 不等于给了高度，父容器（VStack 里那个 `if`）又是
                        // 按内容定高的循环 —— 于是它塌成 0，一行都不画。
                        // 主人原话：「改了就不显示了」。必须是**确定高度**
                        ScrollView {
                            VStack(spacing: 0) {
                                if engineMode {
                                    let catalog = store.modelCatalog
                                    if catalog.isEmpty {
                                        // 原来这里只有一句「引擎没给模型清单」，
                                        // 而 RPC 被拒（我照 `session/list` 抄了个
                                        // 多余的 `_request`）和引擎真没模型
                                        // 显示成同一句话 —— 主人看到的就是
                                        // 「前端显示模型 引擎没报」，无从下手
                                        VStack(alignment: .leading, spacing: 8) {
                                            Text(store.modelCatalogError
                                                 ?? "引擎没给模型清单（清单读不到）")
                                                .font(.system(.caption))
                                                .foregroundStyle(Palette.dim)
                                                .fixedSize(horizontal: false, vertical: true)
                                            // **给一条自救的路。**
                                            //
                                            // 清单原来只在引擎变 `.running` 时拉一次
                                            // （`AppStore.swift:1240`）；那一次要是失败，
                                            // 之后整个生命周期都没有第二次机会，
                                            // 主人还看不出「再点一下能救回来」
                                            Button {
                                                Haptics.tap()
                                                Task { @MainActor in await store.reloadModelCatalog() }
                                            } label: {
                                                Text("重新拉一次清单")
                                                    .font(.system(.caption, weight: .medium))
                                                    .foregroundStyle(Palette.link)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                        .padding(.horizontal, 18)
                                        .padding(.vertical, 12)
                                    } else {
                                        ForEach(catalog) { m in
                                            // **「现在用它」和选中态必须同一个判据。**
                                            // 以前副标题只比 modelId、选中态比 id+provider，
                                            // 两家有同名模型时未选中的行也会写「现在用它」
                                            let isCurrent = m.modelId == store.currentModelId
                                                && m.provider == store.currentProvider
                                            Button {
                                                Haptics.select()
                                                Task { @MainActor in await store.selectModel(m) }
                                                withAnimation(Motion.spring(response: 0.24, dampingFraction: 0.86)) {
                                                    expandModels = false
                                                }
                                            } label: {
                                                plusOption(name: m.name,
                                                           sub: m.description
                                                                ?? (isCurrent
                                                                    ? "现在用它" : m.groupName.isEmpty
                                                                        ? m.provider : m.groupName),
                                                           on: isCurrent)
                                            }
                                            .buttonStyle(RowPressStyle())
                                        }
                                    }
                                } else {
                                    ForEach(ModelChoice.all) { m in
                                        Button {
                                            Haptics.select()
                                            ChatService.shared.setModel(m.id)
                                            withAnimation(Motion.spring(response: 0.24, dampingFraction: 0.86)) {
                                                expandModels = false
                                            }
                                        } label: {
                                            plusOption(name: m.name, sub: m.desc,
                                                       on: ChatService.shared.modelName == m.id)
                                        }
                                        .buttonStyle(RowPressStyle())
                                    }
                                }
                            }
                            .padding(.bottom, 6)
                        }
                        // **高度按行数算，不是「上限 320」。**
                        //
                        // 一行 `plusOption` 是 `minHeight 48`，加 6pt 收尾。
                        // 三行以内就按实际行数给高度，再多封顶 320 交给滚动 ——
                        // `ScrollView` 在竖直方向没有固有高度，只给 `maxHeight`
                        // 它会被压在两者之间塌成 0（主人：「改了就不显示了」）
                        .frame(height: min(CGFloat(max(modelRowCount, 1)) * 48 + 6, 320))
                    }
                }
                .contentCard(radius: 18)
                .padding(.horizontal, 16)

                // **思考程度（`agent-default-model.reasoningEffort`）。**
                //
                // 主人说的「模型思考程度不能调节」就是这儿。以前它只在
                // 「设置 → 引擎」里，加号面板没有 —— 而这里才是聊天时随手要改的地方。
                //
                // 原来这个位置放的是个假的「思考」开关，绑本地 UserDefaults 的
                // `think` 键，引擎根本不认识，点了什么都不会发生。现在换成真的：
                // 四档落在 `reasoningEffort` 上，引擎自己认
                VStack(spacing: 0) {
                    Button {
                        Haptics.tap()
                        withAnimation(Motion.spring(response: 0.26, dampingFraction: 0.86)) {
                            expandEffort.toggle()
                            // 同 `expandModels`：互斥，只留一块展开
                            if expandEffort { expandModels = false; expandModes = false }
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: Icon.think)
                                .font(.system(.body))
                                .foregroundStyle(Palette.inkSoft)
                                .frame(width: 21)
                            Text("思考程度")
                                .font(.system(.callout))
                                .foregroundStyle(Palette.inkSoft)
                            Spacer()
                            Text(Self.effortLabel(store.currentReasoningEffort))
                                .font(.system(.subheadline))
                                .foregroundStyle(Palette.dim)
                            Image(systemName: "chevron.down")
                                .font(.system(.caption, weight: .semibold))
                                .foregroundStyle(Palette.chevron)
                                .rotationEffect(.degrees(expandEffort ? 180 : 0))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RowPressStyle())

                    if expandEffort {
                        // 引擎侧是自由字符串（不是枚举），界面给这四档；
                        // 空串 = 交给引擎自己挑
                        VStack(spacing: 0) {
                            ForEach(Array(Self.effortOptions.enumerated()), id: \.offset) { _, opt in
                                Button {
                                    Haptics.select()
                                    Task { @MainActor in await store.setReasoningEffort(opt) }
                                    withAnimation(Motion.spring(response: 0.24, dampingFraction: 0.86)) {
                                        expandEffort = false
                                    }
                                } label: {
                                    plusOption(name: Self.effortLabel(opt),
                                               sub: opt.isEmpty ? "交给引擎自己挑" : opt,
                                               on: store.currentReasoningEffort == opt)
                                }
                                .buttonStyle(RowPressStyle())
                            }
                        }
                        .padding(.bottom, 6)
                    }
                }
                .contentCard(radius: 18)
                .padding(.horizontal, 16)

                // **加号里这一行是「权限设置」，不是 agent preset。**
                //
                // 主人 12-13 明确纠正过两次：
                //   「加号里面还是，权限设置别改成预设」
                //
                // 两个不同的东西，别再搞混：
                //   · **权限档**（`permissionPresets/catalog`）—— 沙箱 × 审批两个旋钮，
                //     read-only / workspace-write / danger-full-access。
                //     **加号面板这一行就是它**
                //   · **agent preset**（`agentPresets/list`）—— YAML 声明的一整套插件组合，
                //     standard / minimal / ptc / cordis。
                //     那个只用在「新会话对话框」和「空会话页那颗胶囊」
                //
                VStack(spacing: 0) {
                    Button {
                        Haptics.select()
                        withAnimation(Motion.spring(response: 0.26, dampingFraction: 0.86)) {
                            expandModes.toggle()
                            // 同 `expandModels`：互斥，只留一块展开
                            if expandModes { expandModels = false; expandEffort = false }
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: Icon.shield)
                                .font(.system(.body))
                                .foregroundStyle(Palette.inkSoft)
                                .frame(width: 21)
                            Text("权限设置")
                                .font(.system(.callout))
                                .foregroundStyle(Palette.inkSoft)
                            Spacer()
                            Text(store.currentMode.shortName)
                                .font(.system(.subheadline))
                                .foregroundStyle(Palette.dim)
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(.caption, weight: .semibold))
                                .foregroundStyle(Palette.chevron)
                                .rotationEffect(.degrees(expandModes ? 180 : 0))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RowPressStyle())

                    if expandModes {
                        // 引擎给几档就列几档，名字是它给的（`shortName` 只做翻译）
                        ScrollView {
                            VStack(spacing: 0) {
                                if AgentMode.all.isEmpty {
                                    plusOption(name: "档位未读到",
                                               sub: "引擎没给 permissionPresets/catalog",
                                               on: false)
                                } else {
                                    ForEach(AgentMode.all) { m in
                                        Button {
                                            Haptics.select()
                                            store.currentMode = m
                                            withAnimation(Motion.spring(response: 0.24, dampingFraction: 0.86)) {
                                                expandModes = false
                                            }
                                        } label: {
                                            plusOption(name: m.shortName,
                                                       sub: Self.modeSubtitle(m, current: store.currentMode, empty: store.sessionId.isEmpty),
                                                       on: store.currentMode.value == m.value)
                                        }
                                        .buttonStyle(RowPressStyle())
                                    }
                                }
                            }
                            .padding(.bottom, 6)
                        }
                        // 同模型那块：`ScrollView` 必须给确定高度，不能只给上限。
                        // 权限档的副标题是两行，所以一行按 70 算
                        .frame(height: min(CGFloat(max(modeRowCount, 1)) * 70 + 6, 320))
                    }
                }
                .contentCard(radius: 18)
                .padding(.horizontal, 16)
            }
            // 全屏消息已隐藏系统底栏，只保留安全区。
            .padding(.bottom, studioTheme ? 14 : (chatZoom ? 0 : Metrics.dockH) + Screen.bottom + 8)
            .background(
                // 同一块玻璃：从加号那个小圆长成整面板
                GlassSurface(radius: 34, thin: false, veil: 0, border: true,
                             glassID: "plusMorph", glassNS: plusNS)
            )
            .glassMorph()
            .frame(maxWidth: padLayout == nil ? .infinity : 600)
            .offset(y: Motion.reduceMotion || !Motion.animEnabled ? 0 : sheetPull)
            .accessibilityAction(.escape) { dismissOptions() }
            .transition(studioTheme || Motion.reduceMotion || !Motion.animEnabled
                        ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // **这一层要压掉输入条占掉的那截 inset**，否则「贴底」只贴到输入条上沿
        .ignoresSafeArea(.container, edges: .bottom)
    }

    private static func modeSubtitle(_ m: AgentMode, current: AgentMode, empty: Bool) -> String {
        let base = m.desc ?? ""
        if m.value == current.value {
            return base.isEmpty ? "这一屏现在就是这档" : "\(base) · 这一屏现在就是这档"
        }
        let scope = empty ? "设为新会话默认档" : "只修改本会话"
        return base.isEmpty ? scope : scope + " · " + base
    }

    private func sheetTile(icon: String, name: String,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(.title2, weight: .light))
                    .foregroundStyle(Palette.inkSoft)
                Text(name)
                    .font(.system(.caption))
                    .foregroundStyle(Palette.inkSoft)
            }
            .frame(maxWidth: .infinity)
            // **用 minHeight 不用 height。** 固定 84 在大号字（辅助功能里
            // 把字体调到最大）下会把「相机 / 照片 / 文件」这两行字裁掉 ——
            // 图标 + 两行 caption 撑不到 84，但字一大就超。
            // minHeight 保留原来的观感，又让它能长
            .frame(minHeight: 84)
            .contentCard(radius: 18)
        }
        .buttonStyle(GlassPressStyle())
    }

    /// 展开后的一行选项：左边缩进对齐上面的图标，选中打勾
    private func plusOption(name: String, sub: String, on: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark")
                .font(.system(.caption, weight: .bold))
                .foregroundStyle(Palette.blue)
                .frame(width: 21)
                .opacity(on ? 1 : 0)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.system(.callout))
                    .foregroundStyle(on ? Palette.blue : Palette.ink)
                Text(sub)
                    .font(.system(.caption))
                    .foregroundStyle(Palette.tagText)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
        }
        .padding(.leading, 16)
        .padding(.trailing, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
    }

    // `tip(_:)` 和 `sheetRow(...)` 都删了。
    //
    // `tip` 是「点了还没接上的东西：关面板 + 说一句」—— 现在加号面板里每一项
    // 都真的接上了（模型走 `session/modelCatalog`、权限走 `settings/update`、
    // 工作区走引擎的 listing），没有「还没接上」的项了，零调用。
    // `sheetRow` 是那一版的配套行样式，同样零调用。
    // 两个都留着只会让下一个人以为还有一条活的路径

    // switchRow 也删了。
    //
    // 它原来只服务加号面板里那个假的「思考」开关：绑本地 UserDefaults 的
    // `think` 键，没人读、引擎也不认识，点了什么都不会发生

    // MARK: - 模式面板

    private var modePanel: some View {
        VStack(spacing: 0) {
            ZStack {
                Text("模式")
                    .font(.system(.body, weight: .semibold))
                    .foregroundStyle(Palette.ink)

                HStack {
                    Spacer()
                    Button {
                        withAnimation(Motion.spring(response: 0.26, dampingFraction: 0.86)) { showModePanel = false }
                    } label: {
                        ZStack {
                            Circle().fill(Color.white).frame(width: 38, height: 38)
                                .shadow(color: Palette.shadow.opacity(0.08), radius: 6, x: 0, y: 2)
                            Image(systemName: "xmark")
                                .font(.system(.subheadline, weight: .semibold))
                                .foregroundStyle(Palette.inkSoft)
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(GlassPressStyle())
                    .padding(.trailing, 16)
                }
            }
            // 同上：64 固定高在超大字号下会把「模式」标题挤扁
            .frame(minHeight: 64)
            .padding(.top, Screen.top + 6)

            ScrollView {
                VStack(spacing: 12) {
                    // **引擎给几套 preset 就摆几套**（同上面那颗 inline selector）。
                    // 名字和说明都是引擎的 `agentPresets/list` 给的，不编。
                    // 同样不能在 ViewBuilder 里写 `let` 再接 if/else
                    if store.agentPresets.isEmpty {
                        VStack(alignment: .leading, spacing: 7) {
                            Text("预设未读到")
                                .font(.system(.body, weight: .semibold))
                                .foregroundStyle(Palette.ink)
                            Text(store.agentPresetError ?? "引擎没给清单")
                                .font(.system(.subheadline))
                                .foregroundStyle(Palette.inkMuted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(18)
                        .contentCard(radius: 20)
                    } else {
                        ForEach(store.agentPresets) { preset in
                            Button {
                                store.chooseAgentPreset(preset.id)
                                withAnimation(Motion.spring(response: 0.26, dampingFraction: 0.86)) {
                                    showModePanel = false
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 7) {
                                    Text(preset.name)
                                        .font(.system(.body, weight: .semibold))
                                        .foregroundStyle(Palette.ink)
                                    if let sub = preset.broken ?? preset.desc, !sub.isEmpty {
                                        Text(sub)
                                            .font(.system(.subheadline))
                                            .lineSpacing(3)
                                            .foregroundStyle(preset.broken == nil
                                                             ? Palette.inkMuted : Palette.failSoft)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 18)
                                .padding(.top, 18)
                                .padding(.bottom, 20)
                                .contentCard(radius: 20)
                                .overlay(alignment: .bottomTrailing) {
                                    if preset.name == store.agentPresetName {
                                        Image(systemName: "checkmark")
                                            .font(.system(.callout, weight: .semibold))
                                            .foregroundStyle(Palette.iconDeep)
                                            .padding(.trailing, 18)
                                            .padding(.bottom, 16)
                                    }
                                }
                            }
                            .buttonStyle(GlassPressStyle())
                            .disabled(!preset.isUsable)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 40)
            }
        }
        .background {
            if studioTheme { StudioWallpaper().ignoresSafeArea() }
            else { Palette.wash.ignoresSafeArea() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .transition(.move(edge: .bottom))
    }
}

// MARK: - 引擎提问卡

/// 引擎提问的卡（`ask_user_question`）。
///
/// 两种形态，**答案编码一样**：
///   · `intent.kind == "approval"` —— 审批形态，动作竖排。
///     文案优先 `intent.display.question` 的本地化串；
///     答案值仍然是 `approve` / `reject` / `always` 这几个 label 原文
///   · 其余 —— 选项列表（`multiSelect` 可多选）；没有选项时给一个自填框
///
/// 多题一次列完、逐题选，最后一起提交 —— host 那边要求答案批**每题恰好一条**
/// （`dsh-user-questions/src/index.ts` 的 `answer()`）。
struct QuestionCard: View {
    let question: EngineChatService.UserQuestion
    let answer: ([EngineChatService.Answer]) -> Void
    let dismiss: () -> Void

    private typealias Q = EngineChatService.UserQuestion

    /// 题 id → 已选 label 原文
    @State private var picked: [String: Set<String>] = [:]
    /// 题 id → 自填的答案
    @State private var typed: [String: String] = [:]

    private var approval: Q.Intent? { question.approvalIntent }

    private func filled(_ item: Q.Item) -> Bool {
        if !(picked[item.id] ?? []).isEmpty { return true }
        return !(typed[item.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var unanswered: Int { question.items.filter { !filled($0) }.count }

    private var canSubmit: Bool { unanswered < question.items.count }

    private var submitTitle: String {
        unanswered == 0 ? "提交回答" : "提交（\(unanswered) 题留空）"
    }

    private var subtitle: String? {
        if let a = approval {
            return (a.subject?.isEmpty == false) ? a.subject : nil
        }
        if question.items.count > 1 { return "\(question.items.count) 个问题" }
        return question.items.first?.header
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            topLine

            if approval != nil {
                approvalBody
                dismissButton
            } else {
                listBody
                footer
            }
        }
        .padding(16)
        .background {
            if VisualTheme.isStudio { StudioPanel() }
            else {
                RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 20, style: .continuous)
                    .fill(Color.white)
                    .shadow(color: Palette.shadow.opacity(0.16), radius: 20, x: 0, y: 8)
            }
        }
    }

    private var topLine: some View {
        HStack(spacing: 8) {
            Image(systemName: approval == nil ? "questionmark.bubble.fill" : "hand.raised.fill")
                .font(.system(.caption, weight: .semibold))
                .foregroundStyle(approval == nil ? Palette.blue : Palette.warn)
            Text(approval == nil ? "她在问你" : "要我动手吗")
                .font(.system(.callout, weight: .semibold))
                .foregroundStyle(Palette.ink)
            Spacer(minLength: 6)
            if let s = subtitle {
                Text(s)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(Palette.dim)
                    .lineLimit(1)
            }
        }
    }

    // MARK: 审批形态

    @ViewBuilder
    private var approvalBody: some View {
        // `items` 是引擎给的数组，**不能假设非空**：
        // 以前这里直接写 `question.items[0]`，数组一空就是下标越界、
        // Process 直接被杀 —— 表现就是"点一下就闪退"
        if let item = question.items.first {
            let intent = approval
            let title = (intent?.question?.isEmpty == false) ? intent!.question! : item.question
            let detail = (intent?.detail?.isEmpty == false) ? intent!.detail : item.detail

            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.system(.callout))
                    .foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)

                if let d = detail, !d.isEmpty {
                    Text(d)
                        .font(.system(.footnote))
                        .foregroundStyle(Palette.ink.opacity(0.72))
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: 8) {
                    actionButton(intent?.approveText ?? "同意",
                                 value: intent?.approve ?? "同意",
                                 questionId: item.id,
                                 style: .strong)
                    if let always = intent?.always, !always.isEmpty {
                        actionButton("永久允许", value: always, questionId: item.id, style: .plain)
                    }
                    actionButton("拒绝",
                                 value: intent?.reject ?? "拒绝",
                                 questionId: item.id,
                                 style: .danger)
                }
            }
        } else {
            Text("这条提问没带内容，引擎那头可能已经撤回了")
                .font(.system(.footnote))
                .foregroundStyle(Palette.dimFaint)
        }
    }

    private enum ActionStyle { case strong, plain, danger }

    private func actionButton(_ title: String,
                              value: String,
                              questionId: String,
                              style: ActionStyle) -> some View {
        Button {
            Haptics.select()
            answer([EngineChatService.Answer(id: questionId,
                                             selected: [value],
                                             custom: nil)])
        } label: {
            Text(title)
                .font(.system(.footnote, weight: style == .strong ? .semibold : .medium))
                .foregroundStyle(style == .strong ? Color.white
                                 : (style == .danger ? Palette.failDeep : Palette.inkSoft))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(
                    NearPill().fill(style == .strong ? Palette.inkDeep
                                     : (style == .danger ? Palette.failWash : Palette.cardSoft))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var dismissButton: some View {
        Button {
            Haptics.select()
            dismiss()
        } label: {
            Text("撤回")
                .font(.system(.footnote, weight: .medium))
                .foregroundStyle(Palette.failDeep)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(NearPill().fill(Palette.failWash))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: 普通形态

    /// 题目区。单题不套 ScrollView —— `ScrollView` 在竖直方向没有固有高度，
    /// 一题也要占满限高，短问题会变成一张空荡荡的大卡。多题才限高自己滚
    @ViewBuilder
    private var listBody: some View {
        if question.items.count <= 1 {
            if let item = question.items.first {
                itemBlock(item)
            }
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(question.items) { item in
                        itemBlock(item)
                    }
                }
                .padding(.trailing, 2)
            }
            // 题多的时候在卡里自己滚，不能把消息区顶到半屏
            .frame(maxHeight: 250)
        }
    }

    private func itemBlock(_ item: Q.Item) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let h = item.header, !h.isEmpty {
                Text(h)
                    .font(.system(.caption2, weight: .semibold))
                    .foregroundStyle(Palette.tagText)
            }

            Text(item.question)
                .font(.system(.callout, weight: .semibold))
                .foregroundStyle(Palette.ink)
                .fixedSize(horizontal: false, vertical: true)

            if let d = item.detail, !d.isEmpty {
                Text(d)
                    .font(.system(.footnote))
                    .foregroundStyle(Palette.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 8) {
                if !item.options.isEmpty {
                    ForEach(item.options) { opt in
                        optionRow(item: item, option: opt)
                    }
                }

                if item.multiSelect {
                    Text("可以多选")
                        .font(.system(.caption2))
                        .foregroundStyle(Palette.dimFaint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                // **选项之外永远留一条自填。**
                //
                // 以前只在「一个选项都没有」时才给输入框 —— 于是给了三四个选项的题
                // 就变成了硬选一：主人想说的那句不在列表里，就只能选个最接近的，
                // 或者干脆撤回整张卡。模型拿到的答案就是错的，而它不知道。
                //
                // 引擎协议本身就是 `{selected: [...], custom?: "..."}` 两个字段并存
                // （见 `引擎接口地图.md` 4.3），所以这不是"额外功能"，是本来就有的一半。
                selfFillField(item)
            }
        }
    }

    /// 自填框。`selected` 和 `custom` 在协议里是两个独立字段，
    /// 所以可以既选了选项、又补一句自己的话
    private func selfFillField(_ item: Q.Item) -> some View {
        let hasOptions = !item.options.isEmpty
        return VStack(alignment: .leading, spacing: 4) {
            Text(hasOptions ? "或者自己写一句" : "答案")
                .font(.system(.caption2))
                .foregroundStyle(Palette.dimFaint)

            TextField(hasOptions ? "想说的不在上面？写在这儿" : "自己写一个答案",
                      text: binding(for: item.id), axis: .vertical)
                .font(.system(.footnote))
                .foregroundStyle(Palette.ink)
                .lineLimit(1...3)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 12, style: .continuous)
                        .fill(Palette.cardSoft)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 12, style: .continuous)
                        .stroke(Palette.line, lineWidth: 1)
                )
        }
        .padding(.top, hasOptions ? 2 : 0)
    }

    private func optionRow(item: Q.Item, option: Q.Option) -> some View {
        let on = (picked[item.id] ?? []).contains(option.label)

        return Button {
            Haptics.select()
            var set = picked[item.id] ?? []
            if item.multiSelect {
                if on { set.remove(option.label) } else { set.insert(option.label) }
            } else {
                set = on ? [] : [option.label]
            }
            picked[item.id] = set
        } label: {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: mark(on: on, multi: item.multiSelect))
                    .font(.system(.footnote, weight: .semibold))
                    .foregroundStyle(on ? Palette.blue : Palette.chevron)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label)
                        .font(.system(.footnote, weight: on ? .semibold : .regular))
                        .foregroundStyle(Palette.ink)
                        .multilineTextAlignment(.leading)

                    if let d = option.description, !d.isEmpty {
                        Text(d)
                            .font(.system(.caption))
                            .foregroundStyle(Palette.dim)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 12, style: .continuous)
                    .fill(on ? Palette.meTop.opacity(0.16) : Palette.cardSoft)
            )
            .overlay(
                RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 12, style: .continuous)
                    .stroke(on ? Palette.blue.opacity(0.55) : Palette.line, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func mark(on: Bool, multi: Bool) -> String {
        if multi { return on ? "checkmark.square.fill" : "square" }
        return on ? "largecircle.fill.circle" : "circle"
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                Haptics.select()
                dismiss()
            } label: {
                Text("撤回")
                    .font(.system(.footnote, weight: .medium))
                    .foregroundStyle(Palette.failDeep)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(NearPill().fill(Palette.failWash))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                Haptics.select()
                submit()
            } label: {
                Text(submitTitle)
                    .font(.system(.footnote, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(NearPill().fill(canSubmit ? Palette.inkDeep : Palette.knobOff))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
        }
    }

    private func binding(for id: String) -> Binding<String> {
        Binding(get: { typed[id] ?? "" }, set: { typed[id] = $0 })
    }

    /// 逐题组装，**每题都给一条**（没答的就是空 selected，等于跳过）。
    /// `selected` 按选项原本的顺序排，不按点击顺序 —— 同一套答案发两次字节要一样
    private func submit() {
        var out: [EngineChatService.Answer] = []
        for item in question.items {
            let set = picked[item.id] ?? []
            let text = (typed[item.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(EngineChatService.Answer(
                id: item.id,
                selected: item.options.map(\.label).filter { set.contains($0) },
                custom: text.isEmpty ? nil : text
            ))
        }
        answer(out)
    }
}

struct BubbleShape: Shape {
    var mine: Bool
    var big: CGFloat = 24
    var small: CGFloat = 8

    func path(in rect: CGRect) -> Path {
        let tl = big
        let tr = big
        let br = mine ? small : big
        let bl = mine ? big : small

        return Path { p in
            p.move(to: CGPoint(x: rect.minX + tl, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.minY))
            p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + tr),
                           control: CGPoint(x: rect.maxX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - br))
            p.addQuadCurve(to: CGPoint(x: rect.maxX - br, y: rect.maxY),
                           control: CGPoint(x: rect.maxX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX + bl, y: rect.maxY))
            p.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - bl),
                           control: CGPoint(x: rect.minX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tl))
            p.addQuadCurve(to: CGPoint(x: rect.minX + tl, y: rect.minY),
                           control: CGPoint(x: rect.minX, y: rect.minY))
            p.closeSubpath()
        }
    }
}

/// 可选正文（独立页面专用）。
///
/// markdown 先转成富文本，转不了就原样显示 —— 只走行内语法并保留空白，
/// 块级（标题、表格竖线）留给正文那边，这一页只要「能读、能选」。
///
/// 用纯 SwiftUI 的 `.textSelection(.enabled)`：这一页没有 `contextMenu`，
/// 长按不会被谁抢走，也就没必要再桥 UITextView。
/// 要分享出去的那张图。`sheet(item:)` 用
struct SharedPNG: Identifiable {
    let id = UUID()
    let data: Data
}

/// 系统分享面板。
///
/// 没用 `ShareLink`：它的 item 在 **body 求值的时候**就要给定，
/// 等于每条消息都得先渲染一张图 —— 一屏十几条就是十几次离屏绘制。
/// 走 `Button` + `UIActivityViewController`，点了才画
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

/// 「选择文本」页的内容载体。
///
/// 用 `Identifiable` 是为了走 `sheet(item:)` —— 内容一给出来就呈现，
/// 不依赖「先把字符串赋进 `@State`、再把布尔置 true」那两步的先后。
/// 那两步在真机上让 sheet 拿到过空串
struct SelectingText: Identifiable {
    let id = UUID()
    let text: String
}

/// 一条思考的全文，摊在 sheet 里看（照 fish-pocket 的 `ReasoningSheet`）。
///
/// `live` = 还在流。流着的时候标题写「思考中」，收尾了写「思考」；
/// 流着的时候不给「引用」（那段话没定下来）
struct ThinkingSheetText: Identifiable {
    let id = UUID()
    let text: String
    let live: Bool
}

struct SelectionText: View {
    let text: String

    var body: some View {
        NativeSelectableText(text: text)
    }
}

/// 真·可选文本：`UITextView` 关滚动，高度按内容算（`sizeThatFits`）。
///
/// SwiftUI `Text` 的 `.textSelection(.enabled)` 在真机上长按选不动（主人 12-23），
/// 换成系统原生 UITextView 的选择菜单（长按 → 选择 / 全选 / 拷贝）
struct NativeSelectableText: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.font = UIFont.preferredFont(forTextStyle: .body)
        tv.adjustsFontForContentSizeCategory = true
        tv.textColor = UIColor(Palette.ink)
        tv.text = text
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        if tv.text != text {
            tv.text = text
            tv.invalidateIntrinsicContentSize()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let w = proposal.width, w.isFinite, w > 0 else { return nil }
        let size = uiView.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude))
        return CGSize(width: w, height: ceil(size.height))
    }
}

/// ⚠️ 已弃用，别再往这条路上走。
///
/// 原来「选择文本」页用它，理由是 `Text.textSelection` 会跟 `contextMenu`
/// 抢长按。但那是个独立页面，压根没有 contextMenu —— 前提本身就不成立。
/// 真正的问题是：`isScrollEnabled = true` 的 `UITextView` 没有固有高度，
/// 在 SwiftUI 里会被算成 0，真机上就是整页空白 + 顶上一条细线。
/// 现在那一页用 `SelectionText`（纯 SwiftUI），这个类型只留着不删。
struct SelectableTextView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = true
        tv.backgroundColor = .clear
        tv.textContainerInset = .init(top: 8, left: 0, bottom: 24, right: 0)
        tv.textContainer.lineFragmentPadding = 0
        tv.font = UIFont.preferredFont(forTextStyle: .body)
        tv.adjustsFontForContentSizeCategory = true
        tv.text = text
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        if tv.text != text { tv.text = text }
    }
}

/// 气泡正文的**进程级**缓存（切块 + markdown 解析）。
///
/// **为什么必须离开视图。** 上一版它是 `RichText` 里的三个 `@State`，
/// 两个后果叠在一起：
///   ① `RichText` 在 `LazyVStack` 的行里 —— 行滚出视口就连缓存一起被回收，
///      滚回来从零重算。长会话越翻越卡
///   ② 在 `body` 里写 `@State` 是渲染期改状态 —— 每片正文都触发下一帧整树重算
///
/// 放成进程级单例之后，两个问题同时消失：缓存不随行回收，
/// 视图也不再持有任何可写状态（`body` 里没有任何写动作可写）。
///
/// **必须有容量上限。** 无上限的文本缓存就是内存泄漏：
/// 长会话里每轮都是新文本，几十轮下来能到几十兆
final class RichTextCache {

    static let shared = RichTextCache()

    /// 整个缓存最多留几段正文。超了按「最久没被用到」丢
    private static let capacity = 160

    private var blocksCache: [String: [(table: Bool, body: String)]] = [:]
    private var renderCache: [String: [MessageBlock]] = [:]
    private var textCache: [String: AttributedString] = [:]
    /// 访问顺序。末尾是最近用过的 —— 淘汰从头部开始
    private var order: [String] = []

    private let lock = NSLock()

    private init() {}

    /// 这一段文本切好的块
    func blocks(for text: String) -> [(table: Bool, body: String)] {
        lock.lock()
        if let hit = blocksCache[text] {
            touch(text)
            lock.unlock()
            return hit
        }
        lock.unlock()

        // **算的时候不持锁。** 切块是纯函数，几十微秒到几毫秒；
        // 持锁算会把其它行的读取全堵住，而那些正是要在同一帧里画的
        let fresh = RichText.splitBlocks(text)

        lock.lock()
        // 双检：算的时候可能已经有别人填好了
        let result = blocksCache[text] ?? fresh
        if blocksCache[text] == nil {
            blocksCache[text] = fresh
            touch(text)
            evict()
        }
        lock.unlock()
        return result
    }

    func rendered(_ source: String) -> [MessageBlock] {
        lock.lock()
        if let hit = renderCache[source] {
            touch(source)
            lock.unlock()
            return hit
        }
        lock.unlock()
        let parsed = MessageMarkdown.parse(source)
        lock.lock()
        renderCache[source] = parsed
        touch(source)
        evict()
        lock.unlock()
        return parsed
    }

    /// 一个块解析好的富文本
    func attributed(for s: String) -> AttributedString {
        lock.lock()
        if let hit = textCache[s] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        let fresh = RichText.parse(s)
        lock.lock()
        let result = textCache[s] ?? fresh
        textCache[s] = result
        touch(s)
        evict()
        lock.unlock()
        return result
    }

    /// 收到新会话 / 清屏时清掉，别把上一条会话的几兆正文留着
    func clear() {
        lock.lock()
        renderCache.removeAll()
        blocksCache.removeAll()
        textCache.removeAll()
        order.removeAll()
        lock.unlock()
    }

    // MARK: 内部

    private func touch(_ key: String) {
        if let i = order.firstIndex(of: key) { order.remove(at: i) }
        order.append(key)
    }

    /// 超出容量就丢最久没用的那几段。
    ///
    /// **`blocksCache` 和 `textCache` 分开淘汰会打架**：一段正文被丢了块、
    /// 却还留着解析好的富文本，下一次命中不到块又要重切 —— 白算。
    /// 所以淘汰只按 `order` 走，两边一起丢
    private func evict() {
        guard order.count > Self.capacity else { return }
        let dropCount = order.count - Self.capacity
        let victims = order.prefix(dropCount)
        for v in victims {
            renderCache.removeValue(forKey: v)
            blocksCache.removeValue(forKey: v)
            textCache.removeValue(forKey: v)
        }
        order.removeFirst(dropCount)
    }
}

/// 所有模型、历史消息和流式增量共用同一套正文排版。
// 主聊天页和直播间独立会话共用入口。用户粘贴的公式、链接和围栏也只显示原文。
struct ChatMessageText: View {
    let text: String
    let role: ChatMessage.Role
    let font: Font?

    var body: some View {
        if role == .me {
            Text(verbatim: text)
                .font(font ?? .body)
                .foregroundStyle(Palette.onMe)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            RichText(text: text, font: font)
        }
    }
}

struct RichText: View {
    let text: String
    /// 字号与颜色。默认使用回复正文的样式。
    ///
    /// 为什么要有这两个：思考正文要「小一号、淡一档」。以前外面挂
    /// `.font(.caption)` —— **不生效**，因为 `Text` 里自己写死了 `.callout`。
    /// 视图修饰符比局部字体弱，必须在源头给
    var font: Font? = nil
    var color: Color? = nil

    static func splitBlocks(_ text: String) -> [(table: Bool, body: String)] {
        MessageMarkdown.sections(text)
    }

    private var blocks: [(table: Bool, body: String)] {
        RichTextCache.shared.blocks(for: text)
    }

    /// 纯函数，不碰状态。`RichTextCache` 用它
    static func parse(_ s: String) -> AttributedString {
        (try? AttributedString(
            markdown: s,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(s)
    }

    var body: some View {
        let content = blocks.flatMap { section -> [MessageBlock] in
            if section.table, let model = MarkdownTableModel.parse(section.body) {
                return [.table(model)]
            }
            return RichTextCache.shared.rendered(section.body)
        }
        return MessageBlocks(blocks: content,
                      font: font ?? .body,
                      ink: color ?? Palette.ink)
    }
}

// MARK: - Markdown 表格

/// 列的对齐标记：`---` / `---:` / `:---` / `:---:`
enum TableAlign {
    case leading, center, trailing
}

/// 一张解析好的表。
///
/// 解析的边界情况都在这一个地方收拾：
///   · 首尾竖线可有可无（`| a | b |` 和 `a | b` 都认）
///   · `\|` 是单元格里的字面竖线，不当分隔符；只把 `\|` 还原成 `|`，
///     其它反斜杠转义（`\*`、`\_`）原样留给行内 markdown 去还原
///   · 行尾的 `|` 如果是 `\|` 结尾就不剥（那是内容）
///   · 短行按最长列数补空串，不补的话各行的均分宽度会各算各的，竖线对不齐
struct MarkdownTableModel {
    let header: [String]
    let rows: [[String]]
    let aligns: [TableAlign]
    let columnCount: Int

    func align(_ i: Int) -> TableAlign {
        i < aligns.count ? aligns[i] : .leading
    }

    /// 这一行像不像表格行。有前导 `|` 直接算；
    /// 没前导的（GFM 允许 `a | b`）要求至少出现**两个**未转义的竖线。
    ///
    /// 以前是「一个就行」—— 于是正文里出现单个 `|`（命令行管道、「原因 | 结果」
    /// 这种分隔）整行就被当表格切进格子，中间那段字被列间距吃掉，
    /// 看着像原文「凭空少了几个字」。真表格一行至少三个单元格，也就是两个竖线
    static func looksLikeRow(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return false }
        if t.hasPrefix("|") { return true }
        var bars = 0
        var escaped = false
        for ch in t {
            if escaped { escaped = false; continue }
            if ch == "\\" { escaped = true; continue }
            if ch == "|" { bars += 1 }
        }
        return bars >= 1
    }

    static func parse(_ raw: String) -> MarkdownTableModel? {
        let lines = raw
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0) }
            // 范围已经由 Markdown 的 Table 节点确定，短行也要显示。
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !lines.isEmpty else { return nil }

        let split = lines.map { splitRow($0) }
        var header: [String]
        var body: [[String]]
        var aligns: [TableAlign] = []

        if split.count >= 2, split[1].allSatisfy(isSeparator) {
            // 标准写法：表头 + `|---|---|` + 数据
            aligns = split[1].map(alignOf)
            header = split[0]
            body = Array(split.dropFirst(2))
        } else if split[0].allSatisfy(isSeparator) {
            // 有人直接从分隔行开始写：表头留空，别把 `---` 当数据
            aligns = split[0].map(alignOf)
            header = split[0].map { _ in "" }
            body = Array(split.dropFirst())
        } else {
            // 引擎偶尔漏掉分隔行：首行按表头处理，至少不丢结构。
            // 但「A | B」两行两列这种，正文里本来就常见，宁可当句子 ——
            // 要求多一行数据、或者至少三列，才认成表
            guard split.count >= 3 || split[0].count >= 3 else { return nil }
            header = split[0]
            body = Array(split.dropFirst())
        }

        // 只有一行、又没有分隔行 —— 更像正文里带竖线的一句话，不当表
        guard !(body.isEmpty && aligns.isEmpty) else { return nil }

        let cols = ([header.count] + body.map { $0.count }).max() ?? 0
        // 单列只在写了分隔行时才认 —— 否则正文里「一行一个竖线」的句子会被塞进表
        guard cols >= 2 || !aligns.isEmpty else { return nil }

        func pad(_ arr: [String], _ n: Int) -> [String] {
            n > arr.count ? arr + Array(repeating: "", count: n - arr.count) : arr
        }

        return MarkdownTableModel(
            header: pad(header, cols),
            rows: body.map { pad($0, cols) },
            aligns: aligns,
            columnCount: cols
        )
    }

    /// 按未转义的 `|` 切格子
    private static func splitRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        // 行尾竖线可有可无；但 `\|` 结尾是内容里的竖线，不能当边界剥掉
        if s.hasSuffix("|") && !s.hasSuffix("\\|") { s.removeLast() }

        var cells: [String] = []
        var cur = ""
        var escaped = false
        for ch in s {
            if escaped {
                if ch == "|" {
                    cur.append("|")
                } else {
                    // 其它转义原样留着，交给行内 markdown
                    cur.append("\\")
                    cur.append(ch)
                }
                escaped = false
                continue
            }
            if ch == "\\" { escaped = true; continue }
            if ch == "|" {
                cells.append(cur)
                cur = ""
                continue
            }
            cur.append(ch)
        }
        if escaped { cur.append("\\") }
        cells.append(cur)
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// 分隔格：`---` / `:--` / `--:` / `:-:`，对齐标记剥掉后必须剩下纯横线
    private static func isSeparator(_ cell: String) -> Bool {
        var s = cell.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return false }
        if s.hasPrefix(":") { s.removeFirst() }
        if s.hasSuffix(":") { s.removeLast() }
        guard !s.isEmpty else { return false }
        return s.allSatisfy { $0 == "-" }
    }

    private static func alignOf(_ cell: String) -> TableAlign {
        let s = cell.trimmingCharacters(in: .whitespaces)
        let left = s.hasPrefix(":")
        let right = s.hasSuffix(":")
        if left && right { return .center }
        if right { return .trailing }
        return .leading
    }
}

/// 一张真的表。
///
/// 宽度靠「每格 `.frame(maxWidth: .infinity)` 均分」对齐：所有格子是同一种
/// flexible 尺寸，HStack 就会平分成等宽列，各行之间自然竖着对齐 —— 不用
/// `Grid`（它的列宽由内容撑，内容一长照样溢出屏），也就不要横向滚动了。
/// 列太多时（≥4）每列被压得太窄，退回「一行一条」的字段列表。
struct MarkdownTable: View {
    let model: MarkdownTableModel

    private let radius: CGFloat = 12

    /// 表头整行都空（`|---|---|` 直接开头的畸形表）就不画那一行，
    /// 不然顶上会多一条没字的淡色横条
    private var showsHeader: Bool {
        !model.header.allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    var body: some View {
        if useStacked {
            stacked
        } else {
            gridded
        }
    }

    /// 什么时候不按格子排。两条：
    ///   · 列数 ≥ 4 —— 手机上一屏三等分都嫌窄，四列只剩不到 60pt
    ///   · 三列但格子偏长 —— 均分后每格只有六七个字，中文会一字一行，
    ///     不如直接摊成「一行一条」，仍然不横滚
    private var useStacked: Bool {
        if model.rows.isEmpty { return false }
        if model.columnCount >= 4 { return true }
        return model.columnCount == 3 && longestCell > 12
    }

    private var longestCell: Int {
        (model.header + model.rows.flatMap { $0 }).map(\.count).max() ?? 0
    }

    // MARK: 常规表（≤3 列）

    private var gridded: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsHeader { row(model.header, isHeader: true) }
            ForEach(Array(model.rows.enumerated()), id: \.offset) { idx, cells in
                if showsHeader || idx > 0 { divider }
                row(cells, isHeader: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : radius, style: .continuous)
                .fill(Palette.cardSoft)
        )
        .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : radius, style: .continuous)
                .strokeBorder(Palette.hairline.opacity(0.12), lineWidth: 0.8)
        )
    }

    private func row(_ cells: [String], isHeader: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ForEach(0..<model.columnCount, id: \.self) { i in
                cell(i < cells.count ? cells[i] : "",
                     isHeader: isHeader,
                     align: model.align(i))
                    .frame(maxWidth: .infinity, alignment: swiftAlign(model.align(i)))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        // 表头淡底。压在 cardSoft 上面，只借一点灰蓝，不抢正文
        .background(isHeader ? Palette.hairline.opacity(0.10) : Color.clear)
    }

    // MARK: 列多时的紧凑排法（一行一条）

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(model.rows.enumerated()), id: \.offset) { idx, cells in
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(0..<model.columnCount, id: \.self) { i in
                        field(i < cells.count ? cells[i] : "",
                              label: i < model.header.count ? model.header[i] : "")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)

                if idx < model.rows.count - 1 { divider }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : radius, style: .continuous)
                .fill(Palette.cardSoft)
        )
        .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : radius, style: .continuous)
                .strokeBorder(Palette.hairline.opacity(0.12), lineWidth: 0.8)
        )
    }

    /// 一条「表头小字 + 值」
    private func field(_ value: String, label: String) -> some View {
        let l = label.trimmingCharacters(in: .whitespaces)
        let v = value.trimmingCharacters(in: .whitespaces)
        return VStack(alignment: .leading, spacing: 1.5) {
            if !l.isEmpty {
                Text(inline(l))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Palette.dim)
            }
            if v.isEmpty {
                Text(verbatim: "—")
                    .font(.system(.footnote))
                    .foregroundStyle(Palette.dim)
            } else {
                Text(inline(v))
                    .font(.system(.footnote))
                    .foregroundStyle(Palette.inkSoft)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 零件

    /// 单个格子。字号比正文（callout）小一档，行内 markdown 照常渲染
    private func cell(_ raw: String, isHeader: Bool, align: TableAlign) -> some View {
        let s = raw.trimmingCharacters(in: .whitespaces)
        return Group {
            if s.isEmpty {
                // 空单元格补一个破折号，行高才不会塌，也看得出这里是空的
                Text(verbatim: "—")
                    .foregroundStyle(Palette.dim)
            } else {
                Text(inline(s))
                    .foregroundStyle(isHeader ? Palette.ink : Palette.inkSoft)
            }
        }
        .font(.system(.footnote, weight: isHeader ? .semibold : .regular))
        .multilineTextAlignment(textAlign(align))
        .fixedSize(horizontal: false, vertical: true)
    }

    private var divider: some View {
        Rectangle()
            .fill(Palette.hairline.opacity(0.12))
            .frame(height: 0.8)
    }

    private func inline(_ s: String) -> AttributedString {
        RichTextCache.shared.attributed(for: s)
    }

    private func swiftAlign(_ a: TableAlign) -> Alignment {
        switch a {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    private func textAlign(_ a: TableAlign) -> TextAlignment {
        switch a {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

// MARK: - 相机

/// 系统相机包一层。UIImagePickerController 还是最稳的，SwiftUI 到现在也没有原生相机
struct CameraPicker: UIViewControllerRepresentable {
    var onShot: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coord { Coord(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        // 模拟器没摄像头，退回相册，别直接白屏
        p.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        p.delegate = context.coordinator
        return p
    }

    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}

    final class Coord: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let img = info[.originalImage] as? UIImage { parent.onShot(img) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}

// MARK: - 单条工具的详情面板

/// 点开某一条工具时弹的面板。
///
/// 为什么不内联摊开：命令能几十行，摊在消息流里会把整页挤变形，
/// 上下文的阅读节奏也全断了。独立面板关掉就回去，谁也不打扰谁。
struct ToolInspector: View {
    let line: ToolLine
    let cwd: String

    @Environment(\.dismiss) private var dismiss

    /// 长参数默认收起来。`schedule` / `todo_write` 这类工具的参数就是
    /// 一大坨 JSON，全铺出来主人只会看见满屏括号
    @State private var showAllCommand = false
    @State private var showAllResult = false

    private var title: String {
        ChatView.humanToolName(Self.toolName(from: line.text))
    }

    /// 摘要那一行是「工具名 · 参数」，取第一段当名字
    private static func toolName(from text: String) -> String {
        text.components(separatedBy: " · ").first ?? text
    }

    private var failed: Bool { line.style == .failed }

    /// 路径太长就把容器前缀缩成 `~`（参考图里就是这么写的），
    /// 别把中间那几十层 UUID 全铺出来
    private func abbreviate(_ path: String) -> String {
        if let r = path.range(of: "/Documents/") {
            return "~" + path[r.lowerBound...]
        }
        return path
    }

    @ViewBuilder
    private func section(title: String,
                         text: String,
                         danger: Bool,
                         expanded: Binding<Bool>) -> some View {
        let rows = text.components(separatedBy: "\n")
        let folded = rows.count > 8 && !expanded.wrappedValue
        let shown = folded ? rows.prefix(8).joined(separator: "\n") : text

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(.caption2, weight: .medium))
                    .foregroundStyle(danger ? Palette.failSoft : Palette.dimFaint)
                if rows.count > 8 {
                    Text("\(rows.count) 行")
                        .font(.system(.caption2))
                        .foregroundStyle(Palette.faint)
                }
                Spacer(minLength: 0)
            }

            Text(shown)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(danger ? Palette.failSoft : Palette.inkSoft)
                .lineSpacing(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(danger ? Palette.failSoft.opacity(0.07) : Palette.wash)
                .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 12, style: .continuous))

            if rows.count > 8 {
                Button {
                    withAnimation(Motion.spring(response: 0.26, dampingFraction: 0.86)) {
                        expanded.wrappedValue.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(expanded.wrappedValue ? "收起" : "展开全部")
                        Image(systemName: expanded.wrappedValue ? "chevron.up" : "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .font(.system(.caption2, weight: .medium))
                    .foregroundStyle(Palette.blue)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    // ① 工作目录：先说"这条命令在哪儿跑的"
                    if !cwd.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "folder")
                                .font(.system(size: 11))
                            Text(abbreviate(cwd))
                                .font(.system(size: 11, design: .monospaced))
                                .lineLimit(2)
                        }
                        .foregroundStyle(Palette.dimFaint)
                    }

                    // ② 跑的是什么
                    if !line.command.isEmpty {
                        section(title: "命令",
                                text: line.command,
                                danger: false,
                                expanded: $showAllCommand)
                    }

                    // ③ 回了什么。失败单独一块、换颜色 ——
                    // 跟参考里「Error: …」那块一个意思：别让错误藏在输出末尾
                    if !line.result.isEmpty {
                        section(title: failed ? "错误" : "结果",
                                text: line.result,
                                danger: failed,
                                expanded: $showAllResult)
                    }

                    // 老路径兜底：两个新字段都空、只有 detail 的时候
                    if line.command.isEmpty, line.result.isEmpty, !line.detail.isEmpty {
                        section(title: "原文",
                                text: line.detail,
                                danger: failed,
                                expanded: $showAllResult)
                    }

                    if line.command.isEmpty, line.result.isEmpty, line.detail.isEmpty {
                        Text("这条没留下原文")
                            .font(.system(.footnote))
                            .foregroundStyle(Palette.dimFaint)
                    }
                }
                .padding(18)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(Palette.dimSoft)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Palette.wash))
                    }
                }
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        UIPasteboard.general.string = line.detail
                        Haptics.tap()
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Palette.dimSoft)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Palette.wash))
                    }
                }
            }
        }
    }
}
