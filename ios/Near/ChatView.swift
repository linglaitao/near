import SwiftUI
import UIKit
import Combine

/// 屏幕尺寸与安全区。灵动岛机型顶部是 59，刘海是 47，
/// 拿到的值明显偏小（有些窗口的 safeAreaInsets 是半成品）就按 59 兜底，宁可往下一点也别被岛压住
enum Screen {
    static var window: UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for s in scenes {
            if let w = s.windows.first(where: { $0.isKeyWindow }) { return w }
        }
        return scenes.first?.windows.first
    }

    static var bounds: CGRect {
        window?.bounds ?? UIScreen.main.bounds
    }

    static var insets: UIEdgeInsets {
        if let i = window?.safeAreaInsets, i.top >= 44 {
            return i
        }
        return UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
    }

    static var width: CGFloat { bounds.width }
    static var height: CGFloat { bounds.height }
    static var top: CGFloat { insets.top }
    static var bottom: CGFloat { max(insets.bottom, 20) }
}

struct ChatView: View {

    @ObservedObject var store: AppStore
    var openSettings: (String) -> Void

    @State private var showPlus = false
    @State private var showModePanel = false
    @State private var showWorkspacePop = false
    @State private var kbHeight: CGFloat = 0
    @StateObject private var bridge = Live2DBridge()
    @FocusState private var inputFocused: Bool

    private var H: CGFloat { Screen.height }
    private var stageH: CGFloat { H * (store.isEmptySession ? 0.40 : 0.46) }

    /// 键盘弹起时输入条浮在键盘上，收起时落在胶囊上方
    private var composerBottom: CGFloat {
        kbHeight > 0
            ? kbHeight + 10
            : 16 + Metrics.dockH + 14 + Screen.bottom
    }

    var body: some View {
        ZStack(alignment: .top) {
            AppBackground()

            // 消息在下，角色在上：字从她身后穿过去，她本人那块也才收得到触摸
            messageLayer

            if store.isEmptySession {
                emptyHero
            }

            characterLayer

            topBar

            composer
            dock
                .opacity(kbHeight > 0 ? 0 : 1)
                .allowsHitTesting(kbHeight == 0)

            Group {
                if showPlus {
                    plusSheet
                }
                if showModePanel {
                    modePanel
                }
                if showWorkspacePop {
                    workspacePop
                }
            }
        }
        .ignoresSafeArea()
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    bridge.gaze(value.location,
                                in: CGSize(width: Screen.width, height: Screen.height))
                }
        )
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            let h = max(0, Screen.height - frame.origin.y)
            withAnimation(.easeOut(duration: 0.22)) {
                kbHeight = h > 40 ? h : 0
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            withAnimation(.easeOut(duration: 0.22)) {
                kbHeight = 0
            }
        }
    }

    // MARK: - 角色

    private var characterLayer: some View {
        Group {
            if store.faceMode {
                // 小形态：132 的圆，压在内容上
                VStack(spacing: 6) {
                    Live2DView(
                        character: store.role.character,
                        settings: store.role,
                        command: store.command,
                        faceMode: true,
                        bridge: bridge,
                        onReady: { _ in store.characterReady = true },
                        onTap: { _, _ in },
                        onError: { store.characterError = $0 }
                    )
                    .frame(width: Metrics.faceSize, height: Metrics.faceSize)
                    .clipShape(Circle())
                    .overlay(
                        // 圆脸那圈玻璃边：外亮内冷，纯白底上才立得起来
                        Circle().strokeBorder(
                            LinearGradient(
                                stops: [
                                    .init(color: Color.white, location: 0),
                                    .init(color: Color(hex: 0xE1EAF5), location: 0.45),
                                    .init(color: Color.white, location: 1)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 2.5
                        )
                    )
                    .background(
                        Circle().fill(Color(hex: 0xEAF0F6))
                    )
                    .shadow(color: Palette.shadow.opacity(0.12), radius: 12, x: 0, y: 6)

                    NamePill(text: store.stateText, working: store.busy)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, Screen.top + 18)
            } else {
                Live2DView(
                    character: store.role.character,
                    settings: store.role,
                    command: store.command,
                    faceMode: false,
                    bridge: bridge,
                    onReady: { _ in store.characterReady = true },
                    onTap: { _, _ in },
                    onError: { store.characterError = $0 }
                )
                .frame(width: Screen.width, height: stageH)
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black.opacity(0.96), location: 0.38),
                            .init(color: .black.opacity(0.55), location: 0.66),
                            .init(color: .clear, location: 0.98)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .allowsHitTesting(!showPlus)
    }

    // MARK: - 消息流

    private var messageLayer: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 14) {
                    Color.clear.frame(height: 1).id("top")

                    ForEach(store.items) { item in
                        switch item {
                        case .msg(let m):
                            bubble(m)
                        case .tool(let t):
                            toolRow(t)
                        }
                    }

                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 18)
                .padding(.top, (store.faceMode ? Screen.top + 190 : stageH * 0.76 + Screen.top * 0.3))
                .padding(.bottom, 216 + Screen.bottom)
            }
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.14),
                        .init(color: .black, location: 0.96),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .onChange(of: store.items.count) { _ in
                withAnimation(.easeOut(duration: 0.24)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onTapGesture {
                inputFocused = false
            }
        }
        .frame(maxHeight: .infinity)
        .allowsHitTesting(!showPlus)
    }

    private func bubble(_ m: ChatMessage) -> some View {
        HStack(alignment: .bottom, spacing: 0) {
            if m.role == .me { Spacer(minLength: 48) }

            Text(m.text)
                .font(.system(size: 16))
                .lineSpacing(5.6)
                .foregroundColor(m.role == .me ? .white : Palette.inkSoft)
                .padding(.horizontal, 17)
                .padding(.vertical, 13)
                .background(
                    Group {
                        if m.role == .me {
                            LinearGradient(
                                colors: [Palette.meTop, Palette.meBottom],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        } else {
                            Palette.card
                        }
                    }
                )
                .clipShape(BubbleShape(mine: m.role == .me))
                .overlay(
                    BubbleShape(mine: m.role == .me)
                        .stroke(m.role == .me ? Color.clear : Color(hex: 0xEDEFF2),
                                lineWidth: 1)
                )
                .shadow(
                    color: m.role == .me
                        ? Color(hex: 0x58A8F0).opacity(0.18)
                        : Color(hex: 0x183050).opacity(0.05),
                    radius: 9, x: 0, y: 5
                )

            if m.role == .her { Spacer(minLength: 48) }
        }
        .frame(maxWidth: .infinity)
    }

    private func toolRow(_ t: ToolLine) -> some View {
        HStack(spacing: 6) {
            Text(t.text)
                .font(.system(size: 12))
                .foregroundColor(Palette.dimFaint)
                .lineLimit(1)
                .truncationMode(.tail)

            if t.style == .failed {
                Text("失败")
                    .font(.system(size: 12))
                    .foregroundColor(Palette.failSoft)
            }
        }
        .frame(maxWidth: .infinity)
        .opacity(t.style == .done ? 0.7 : 1)
        .padding(.vertical, 1)
    }

    // MARK: - 空会话

    private var emptyHero: some View {
        VStack(spacing: 26) {
            Color.clear.frame(height: H * 0.40)

            Text("探索未至之境")
                .font(.system(size: 31, weight: .bold))
                .foregroundColor(Color(hex: 0x111418))
                .tracking(0.6)

            HStack(spacing: 10) {
                Button {
                    openSettings("model")
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(.white)
                        Text("导入 DeepSeek 会话")
                            .font(.system(size: 14))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 15)
                    .padding(.vertical, 11)
                    .background(Capsule().fill(Color(hex: 0x111418)))
                    .shadow(color: Color(hex: 0x0A1423).opacity(0.22), radius: 9, x: 0, y: 6)
                }
                .buttonStyle(GlassPressStyle())

                Button {
                    store.input = "看看我今天有什么安排"
                    inputFocused = true
                } label: {
                    Text("看看我今天有什么安排")
                        .font(.system(size: 14))
                        .foregroundColor(Palette.inkSoft)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 11)
                        .background(Capsule().fill(Color.white.opacity(0.92)))
                        .shadow(color: Palette.shadow.opacity(0.08), radius: 7, x: 0, y: 4)
                }
                .buttonStyle(GlassPressStyle())
            }
            .padding(.top, 2)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 顶栏

    private var topBar: some View {
        ZStack {
            if !store.faceMode {
                VStack(spacing: 1) {
                    HStack(spacing: 5) {
                        Text(store.modelTitle)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Palette.inkNav)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(Color(hex: 0x8B939E))
                    }
                    Text("High")
                        .font(.system(size: 11.5))
                        .foregroundColor(Color(hex: 0x8B939E))
                        .tracking(0.4)
                }
            }

            HStack {
                Button {
                    store.showSessions = true
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(Color(hex: 0x9AA3AE))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    openSettings("home")
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.72))
                            .frame(width: 30, height: 30)
                            .shadow(color: Palette.shadow.opacity(0.07), radius: 5, x: 0, y: 2)
                        HStack(spacing: 2.5) {
                            ForEach(0..<3, id: \.self) { _ in
                                Circle()
                                    .fill(Color(hex: 0x9AA3AE))
                                    .frame(width: 3, height: 3)
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
                .offset(y: 3)
            }
            .padding(.horizontal, 18)
        }
        .padding(.top, Screen.top)
        .frame(height: 46, alignment: .center)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    // MARK: - 输入条

    private var statusLine: String? {
        if store.busy {
            return "\(store.stateText)，用时 \(store.elapsed / 60) 分 \(store.elapsed % 60) 秒"
        }
        if store.stateKey == "success" || store.stateKey == "fail" {
            return store.stateText
        }
        return nil
    }

    private var composer: some View {
        VStack(spacing: 7) {
            if let line = statusLine {
                Text(line)
                    .font(.system(size: 11.5))
                    .foregroundColor(Palette.dimFaint)
                    .lineLimit(1)
                    .transition(.opacity)
            }

            HStack(spacing: 10) {
                Button {
                    showWorkspacePop = false
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                        showPlus = true
                    }
                } label: {
                    ZStack {
                        Circle().fill(Color.white.opacity(0.60))
                            .frame(width: 30, height: 30)
                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(Color(hex: 0x6E7885))
                    }
                }
                .buttonStyle(.plain)

                TextField("和她说点什么", text: $store.input)
                    .font(.system(size: 16))
                    .foregroundColor(Palette.ink)
                    .focused($inputFocused)
                    .submitLabel(.send)
                    .onSubmit { store.send() }
                    .frame(height: 34)

                Button {
                    if store.busy {
                        store.cancel()
                    } else {
                        store.send()
                    }
                } label: {
                    ZStack {
                        Circle()
                            .fill(store.busy ? Palette.fail : Color(hex: 0x111418))
                            .frame(width: 34, height: 34)
                            .shadow(
                                color: (store.busy ? Palette.fail : Color(hex: 0x0A1423)).opacity(0.25),
                                radius: 6, x: 0, y: 4
                            )
                        Image(systemName: store.busy ? Icon.stop : Icon.send)
                            .font(.system(size: store.busy ? 11 : 12, weight: .bold))
                            .foregroundColor(.white)
                    }
                }
                .buttonStyle(.plain)
            }
            .padding(.leading, 20)
            .padding(.trailing, 10)
            .padding(.vertical, 8)
            .frame(height: 50)
            .background(
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .fill(Color.clear)
                    .background(GlassSurface(radius: 30, strength: 1.0))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .strokeBorder(Color(hex: 0xE6EAEF), lineWidth: 1)
            )
        }
        .animation(.easeOut(duration: 0.2), value: store.busy)
        .padding(.horizontal, Metrics.dockInset)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, composerBottom)
    }

    // MARK: - 底部胶囊

    private var dock: some View {
        DockBar(
            store: store,
            active: store.faceMode ? .her : .chat,
            onChat: { store.showSessions = false },
            openSettings: openSettings
        )
        .frame(maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 16 + Screen.bottom)
    }

    // MARK: - 加号面板

    private var plusSheet: some View {
        ZStack(alignment: .bottom) {
            Color(hex: 0x141E2D).opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.24)) { showPlus = false }
                }

            VStack(spacing: 14) {
                Capsule()
                    .fill(Color(hex: 0xCDD3DB))
                    .frame(width: 38, height: 5)
                    .padding(.top, 10)

                HStack(spacing: 10) {
                    sheetTile(icon: Icon.camera, name: "相机")
                    sheetTile(icon: Icon.photo, name: "照片")
                    sheetTile(icon: Icon.file, name: "文件")
                }
                .padding(.horizontal, 16)

                VStack(spacing: 0) {
                    sheetRow(icon: Icon.quote, title: "引用文件或对话")
                    Divider().overlay(Color(hex: 0x8C9BAF).opacity(0.12)).padding(.leading, 16)
                    sheetRow(icon: Icon.command, title: "指令")
                    Divider().overlay(Color(hex: 0x8C9BAF).opacity(0.12)).padding(.leading, 16)
                    sheetRow(icon: Icon.model, title: "模型", value: "DeepSeek V4.1",
                             action: { openSettings("model") })
                }
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white))
                .shadow(color: Palette.shadow.opacity(0.05), radius: 5, x: 0, y: 2)
                .padding(.horizontal, 16)

                VStack(spacing: 0) {
                    switchRow(icon: Icon.plan, title: "计划模式", key: "plan", on: false)
                    Divider().overlay(Color(hex: 0x8C9BAF).opacity(0.12)).padding(.leading, 16)
                    switchRow(icon: Icon.think, title: "思考", key: "think", on: true)
                    Divider().overlay(Color(hex: 0x8C9BAF).opacity(0.12)).padding(.leading, 16)
                    switchRow(icon: Icon.team, title: "智能体团队协作",
                              subtitle: "用共享任务板协调多个智能体的分工，复杂任务表现更好",
                              key: "team", on: false)
                }
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white))
                .shadow(color: Palette.shadow.opacity(0.05), radius: 5, x: 0, y: 2)
                .padding(.horizontal, 16)

                VStack(spacing: 0) {
                    sheetRow(icon: Icon.shield, title: "访问模式", value: "完全权限",
                             action: { openSettings("perm") })
                }
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white))
                .shadow(color: Palette.shadow.opacity(0.05), radius: 5, x: 0, y: 2)
                .padding(.horizontal, 16)

                Spacer().frame(height: 28 + Screen.bottom)
            }
            .background(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(Color(hex: 0xF8FAFD).opacity(0.97))
                    .background(BlurLayer(style: .systemThickMaterialLight).clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous)))
                    .shadow(color: Palette.shadow.opacity(0.14), radius: 20, x: 0, y: -6)
            )
            .transition(.move(edge: .bottom))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sheetTile(icon: String, name: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 24, weight: .light))
                .foregroundColor(Palette.inkSoft)
            Text(name)
                .font(.system(size: 12.5))
                .foregroundColor(Palette.inkSoft)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 84)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.white))
        .shadow(color: Palette.shadow.opacity(0.05), radius: 5, x: 0, y: 2)
    }

    private func sheetRow(icon: String, title: String, value: String? = nil,
                          action: (() -> Void)? = nil) -> some View {
        Button {
            action?()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .regular))
                    .foregroundColor(Palette.inkSoft)
                    .frame(width: 21)
                Text(title)
                    .font(.system(size: 15.5))
                    .foregroundColor(Palette.inkSoft)
                Spacer()
                if let v = value {
                    Text(v)
                        .font(.system(size: 14))
                        .foregroundColor(Color(hex: 0x8B939E))
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color(hex: 0xC9CFD8))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func switchRow(icon: String, title: String, subtitle: String? = nil,
                           key: String, on: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .regular))
                .foregroundColor(Palette.inkSoft)
                .frame(width: 21)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 15.5))
                    .foregroundColor(Palette.inkSoft)
                if let s = subtitle {
                    Text(s)
                        .font(.system(size: 12))
                        .foregroundColor(Color(hex: 0x98A2AE))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            NearSwitch(on: store.binding(toggle: key, fallback: on))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    // MARK: - 模式面板

    private var modePanel: some View {
        VStack(spacing: 0) {
            ZStack {
                Text("模式")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(Palette.ink)

                HStack {
                    Spacer()
                    Button {
                        withAnimation(.easeOut(duration: 0.26)) { showModePanel = false }
                    } label: {
                        ZStack {
                            Circle().fill(Color.white).frame(width: 38, height: 38)
                                .shadow(color: Palette.shadow.opacity(0.08), radius: 6, x: 0, y: 2)
                            Image(systemName: "xmark")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(Palette.inkSoft)
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 16)
                }
            }
            .frame(height: 64)
            .padding(.top, Screen.top)

            ScrollView {
                VStack(spacing: 12) {
                    ForEach(AgentMode.all) { mode in
                        Button {
                            store.currentMode = mode
                            withAnimation(.easeOut(duration: 0.26)) { showModePanel = false }
                        } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                Text(mode.name)
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundColor(Palette.ink)
                                Text(mode.desc)
                                    .font(.system(size: 14))
                                    .foregroundColor(Color(hex: 0x5F6873))
                                    .lineSpacing(3)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 18)
                            .padding(.top, 18)
                            .padding(.bottom, 20)
                            .background(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .fill(Color.white)
                            )
                            .overlay(alignment: .bottomTrailing) {
                                if mode.name == store.currentMode.name {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundColor(Color(hex: 0x111418))
                                        .padding(.trailing, 18)
                                        .padding(.bottom, 16)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 40)
            }
        }
        .background(Color(hex: 0xF2F4F7).ignoresSafeArea())
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .transition(.move(edge: .bottom))
    }

    // MARK: - 工作区弹窗

    private var workspacePop: some View {
        VStack {
            Spacer().frame(height: Screen.top + 130)
            HStack {
                Spacer()
                VStack(alignment: .leading, spacing: 0) {
                    Text("工作区")
                        .font(.system(size: 12.5))
                        .foregroundColor(Color(hex: 0x98A2AE))
                        .padding(.horizontal, 18)
                        .padding(.top, 8)
                        .padding(.bottom, 10)

                    ForEach(store.workspaces) { ws in
                        HStack(spacing: 8) {
                            if ws.selected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(Palette.ink)
                                    .frame(width: 16)
                            } else {
                                Color.clear.frame(width: 16)
                            }
                            Text(ws.name)
                                .font(.system(size: 16))
                                .foregroundColor(Palette.ink)
                            Spacer()
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 13)
                    }

                    Rectangle()
                        .fill(Color(hex: 0x8C9BAF).opacity(0.18))
                        .frame(height: 1)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 6)

                    Text("＋ 添加工作区")
                        .font(.system(size: 16))
                        .foregroundColor(Palette.inkSoft)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 13)
                }
                .frame(width: 250, alignment: .leading)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color.white.opacity(0.98))
                        .shadow(color: Palette.shadow.opacity(0.18), radius: 22, x: 0, y: 12)
                )
                .padding(.trailing, 16)
            }
            Spacer()
        }
        .onTapGesture { showWorkspacePop = false }
    }
}

// MARK: - 气泡形状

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
