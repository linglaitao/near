import SwiftUI
import UIKit

struct SettingsView: View {

    @ObservedObject var store: AppStore
    @Environment(\.dynamicTypeSize) private var typeSize
    /// 引擎设置的镜像。这一层只读引擎，不存任何副本 ——
    /// 界面上凡是跟引擎有关的行，值都从这儿取
    @ObservedObject private var engineSettings = EngineSettings.shared
    @ObservedObject private var engine = NearEngine.shared
    var entry: String
    var close: () -> Void

    @State private var stack: [String]

    init(store: AppStore, entry: String = "home", close: @escaping () -> Void) {
        self.store = store
        self.entry = entry
        self.close = close
        // **从子页直接进来时，返回键要先回到设置首页。**
        //
        // 主人报：「点左上角就退到聊天页，退不出来」。原因是根上只有
        // `[entry]` 一层 —— 从外部（会话列表的「自定义渠道」、深链）
        // 直接进 `model` 这类子页时 `stack.count == 1`，左箭头走的那条
        // 分支是 `close()`（切回聊天 tab），根本回不到设置首页。
        // 现在垫一层 `home`：首页入口进来还是 `[home]`，子页入口是 `[home, 子页]`。
        // `character` 是「角色」这个 tab 自己的根页，不垫（左箭头直接回聊天，跟以前一样）
        _stack = State(initialValue: (entry == "home" || entry == "character")
                       ? [entry] : ["home", entry])
    }
    @State private var editingRow: SettingRow?
    /// **订阅沙盒扫描状态。**
    ///
    /// 设置页主列表那行「读写别的 App 容器」要显示实时进度，
    /// 而扫描状态住在进程级单例里。不订阅的话值变了这页不会重算 ——
    /// 主人看到的是一个冻住的百分比，比不显示还糟
    @ObservedObject private var sandboxScan = NearSandboxScan.shared
    /// **订阅余额。** 首页那张卡上的钱是异步拉回来的，
    /// 不订阅的话拉到了这页也不重算 —— 会一直显示「读不到」
    @ObservedObject private var balanceReader = NearBalanceReader.shared
    @State private var editText: String = ""
    @State private var showEditor = false
    /// 红色行需要点两次才生效。不用 alert 是有原因的：
    /// 同一视图链上挂两个 .alert，iOS 16 只让最后一个生效，
    /// 编辑 Key 那个就永远弹不出来。改成「先点亮、再点一次」
    @State private var armedDanger: UUID?
    @State private var toast: String?
    @State private var toastTask: Task<Void, Never>?

    private var current: String { stack.last ?? "home" }

    var body: some View {
        ZStack(alignment: .top) {
            AppBackground()

            VStack(spacing: 0) {
                if VisualTheme.isStudio {
                    StudioTitleBar(title: SettingsData.page(current).title, trailing: "设置", close: {
                        if stack.count > 1 { stack.removeLast() } else { close() }
                    }).padding(.top, Screen.top + 4)
                } else { navBar }
                content
            }
        }
        .ignoresSafeArea(.container)
        .onDisappear {
            toastTask?.cancel()
            toast = nil
            armedDanger = nil
        }
        .modifier(StudioEditWindow(title: "修改", prompt: "值", presented: $showEditor,
                                   value: $editText, secret: editingRow?.label == "更换 Key") {
                let v = editText.trimmingCharacters(in: .whitespacesAndNewlines)
                // 权限默认档位：这是引擎的字段，改完立刻发回去
                if editingRow?.label == "改档位" {
                    Task { @MainActor in
                        let error = await engineSettings.updateRecoveringLock(ns: "permission",
                                                               patch: ["defaultPreset": v])
                        if let error = error {
                            showToast(error)
                        } else {
                            showToast("默认档位写成 \(v) 了")
                        }
                    }
                    return
                }
                if editingRow?.label == "更换 Key" {
                    guard Keychain.shared.set(v, for: "near.apikey") else {
                        showToast("钥匙串写入失败，Key 未更改")
                        return
                    }
                    showToast(v.isEmpty ? "Key 清空了" : "Key 存进钥匙串了，下一条就生效")
                    return
                }
                if editingRow?.label == "接口地址" {
                    // 留空就回到默认的官方地址
                    guard Keychain.shared.set(v, for: "near.baseurl") else {
                        showToast("钥匙串写入失败，地址未更改")
                        return
                    }
                    showToast(v.isEmpty ? "回官方地址了" : "地址存好了，下一条就生效")
                    return
                }
                if editingRow?.label == "模型名" {
                    guard Keychain.shared.set(v, for: "near.model") else {
                        showToast("钥匙串写入失败，模型名未更改")
                        return
                    }
                    showToast(v.isEmpty ? "回默认模型了" : "模型名存好了，下一条就生效")
                    return
                }
                if let row = editingRow {
                    store.texts[row.label] = editText
                    if case .input(let key, _) = row.kind {
                        store.texts[key] = editText
                    }
                }
        })
        .overlay(alignment: .bottom) {
            if let t = toast {
                Text(t)
                    .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background {
                        if VisualTheme.isStudio { StudioPanel(fill: StudioPalette.edge) }
                        else { NearPill().fill(Color.black.opacity(0.78)) }
                    }
                    .padding(.bottom, 120)
                    .transition(.opacity)
            }
        }
    }

    /// 红色行点下去到底干了什么。还没做的就说还没做，不装作删干净了
    private func performDanger(_ r: SettingRow) {
        Haptics.warn()
        switch r.label {
        case "重置运行环境":
            NearEngine.shared.resetRuntime()
            showToast("运行时重置了，去引擎页看进度")
        case "清空全部":
            showToast("记忆层还没接上，这一步清不掉东西")
        case "删除渠道":
            showToast("渠道管理还没接上，删了也不影响聊天")
        case "清理数据":
            // **现在真有东西可清了。** 浏览器有登录态和缓存，
            // 不清的话主人以为删干净了，其实网站那边还记着他
            Task { @MainActor in
                let line = await NearBrowser.shared.clearData()
                showToast(line)
            }
        case "删除该模型":
            showToast("只删本地这条记录，模型文件还在包里")
        default:
            showToast("\(r.label)：这个功能还没接上")
        }
    }

    // MARK: - 顶栏

    private func navigateBack() {
        if stack.count > 1 {
            withAnimation(Motion.close) { stack.removeLast() }
        } else {
            close()
        }
    }

    private var navBar: some View {
        ZStack {
            Text(SettingsData.page(current).title)
                .font(VisualTheme.isStudio ? .studio(19) : .system(.body, weight: .semibold))
                .foregroundStyle(Palette.ink)
                .lineLimit(1)
                .padding(.horizontal, 64)

            HStack {
                Button(action: navigateBack) {
                    Image(systemName: "chevron.left")
                        .font(VisualTheme.isStudio ? .studio() : .system(.callout, weight: .semibold))
                        .foregroundStyle(Palette.inkMuted)
                        // 玻璃必须长在 label 里才收得到按压；垫在背后再 allowsHitTesting(false)
                        // 那种写法点下去一点反应没有，等于死在屏幕上
                        .glassCircle(44)
                }
                .buttonStyle(GlassPressStyle())
                .accessibilityLabel("返回")
                .padding(.leading, 14)

                Spacer()
            }
        }
        // minHeight：大号字下标题行不该被 52 挤扁
        .frame(minHeight: 52)
        .background {
            if VisualTheme.isStudio {
                StudioPalette.title
                    .overlay(alignment: .bottom) { StudioPalette.ink.frame(height: 1) }
            }
        }
        .padding(.top, Screen.top + 6)
        // 这条横带以前是一块 radius: 0 的方角玻璃，压在纯色背景上什么都采不到，
        // 只剩一道 20% 白的糊痕 —— 就是标题底下那条谁都说不清是什么的横线。
        // 删掉之后内容直接滚到标题下面，靠页面自己的留白隔开就够
    }

    // MARK: - 内容

    private var content: some View {
        Group {
            if current == "theme" {
                ThemeSettingsPage()
            } else if current == "character" {
                // 这一页自己管滚动：预览钉在顶上不跟着走
                CharacterSettingsPage(store: store, push: push, toast: showToast)
            } else if current == "engine" {
                // 引擎这页要实时状态，走不了 SettingsData 那套静态行
                ScrollView(.vertical, showsIndicators: false) {
                    EnginePage(store: store, push: push, toast: showToast)
                        .padding(.bottom, 190 + Screen.bottom)
                }
            } else if current == "model" {
                // 模型这一页整页由引擎驱动：清单来自 llm-deepseek.value.models，
                // 切换写 agent-default-model
                ScrollView(.vertical, showsIndicators: false) {
                    EngineModelPage(toast: showToast, push: push)
                        .padding(.bottom, 190 + Screen.bottom)
                }
            } else if current == "engineconfig" {
                // 22 个配置域照 schema 自动渲染
                ScrollView(.vertical, showsIndicators: false) {
                    EngineSettingsPage(toast: showToast)
                        .padding(.bottom, 190 + Screen.bottom)
                }
            } else if current == "system" {
                // 系统权限：实时读授权状态，静态行装不下
                ScrollView(.vertical, showsIndicators: false) {
                    SystemPermissionPage(toast: showToast)
                        .padding(.bottom, 190 + Screen.bottom)
                }
            } else if current == "tools" {
                // 工具清单：直接读能力表，跟引擎看到的是同一份
                ScrollView(.vertical, showsIndicators: false) {
                    ToolListPage(toast: showToast)
                        .padding(.bottom, 190 + Screen.bottom)
                }
            } else if current == "plugins" {
                // **插件清单。** 以前这页是几条写死的「引擎不支持」，
                // 但 `pluginManager/listPlugins` 一直在 —— 装不了是真的，
                // 看不见是假的。启停也能改，所以这页得自己拉实时状态
                ScrollView(.vertical, showsIndicators: false) {
                    PluginPage(toast: showToast)
                        .padding(.bottom, 190 + Screen.bottom)
                }
            } else if current == "phone" {
                // **操控手机（iCTRL 配对）。**
                // 协议层早写好了，缺的一直是「怎么把钥匙换回来」这一步 ——
                // 没有它四个 phone_* 全是摆设
                ScrollView(.vertical, showsIndicators: false) {
                    PhoneControlPage(toast: showToast)
                        .padding(.bottom, 190 + Screen.bottom)
                }
            } else if current == "browser" {
                // **内置浏览器。** 以前这页两行「App 未实现」，
                // 现在 `NearBrowser` 真做了（常驻 WebView + 元素编号），
                // 这页把「她看到的元素清单」摆出来，跟模型看到的是同一份
                ScrollView(.vertical, showsIndicators: false) {
                    BrowserPage(toast: showToast)
                        .padding(.bottom, 190 + Screen.bottom)
                }
            } else if current == "voice" {
                // **音色页。** 以前一行「App 未实现」，但系统的
                // `AVSpeechSynthesisVoice.speechVoices()` 一直都在 ——
                // 中文那几条拿出来就能选、能试听
                ScrollView(.vertical, showsIndicators: false) {
                    VoicePage(toast: showToast)
                        .padding(.bottom, 190 + Screen.bottom)
                }
            } else if current == "shortcut" {
                // **快捷指令会话**：挑一条会话给 Ask Near 快捷指令 / Siri 用
                ScrollView(.vertical, showsIndicators: false) {
                    ShortcutSessionPage(toast: showToast)
                        .padding(.bottom, 190 + Screen.bottom)
                }
            } else if current == "sandbox" {
                // **读写别的 App 容器。** 这页必须自己管状态：
                // 开关是本地 UserDefaults（是个「允许」而不是引擎值），
                // 扫描结果和实测结果都是实时算的，静态行装不下
                ScrollView(.vertical, showsIndicators: false) {
                    SandboxPage(toast: showToast)
                        .padding(.bottom, 190 + Screen.bottom)
                }
            } else if current == "schedule" {
                // **定时任务。** 清单 / 新建 / 暂停 / 删都走引擎 dsh-schedule
                ScrollView(.vertical, showsIndicators: false) {
                    SchedulePage(store: store, toast: showToast)
                        .padding(.bottom, 190 + Screen.bottom)
                }
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    pageBody(SettingsData.page(current))
                        .padding(.bottom, 190 + Screen.bottom)
                }
            }
        }
        .frame(maxHeight: .infinity)
        .task {
            // 进设置就顺手把引擎那边的值读一遍（拉过就不再拉，页面里还有「重读」）
            if engineSettings.namespaces.isEmpty { await engineSettings.refresh() }
            // **余额也顺手拉一次。** 它不在 settings 里，是账户平台那条
            // （`account/getBalance`），所以不能靠上面那次 refresh 带出来。
            // 读不到会写 `lastError`，界面照实说「读不到」，不摆 ¥0.00
            await balanceReader.refresh()
            // **iCTRL 也探一次。** 首页「操控手机」那一行读的是配对状态，
            // 不探就永远是「服务没起」—— 而实际可能早配好了。
            // `probe` 只打一次 `/whoami`，不换钥匙，很轻
            await NearICTRLPairing.shared.probe()
        }
    }

    private func pageBody(_ page: SettingPage) -> some View {
        VStack(spacing: VisualTheme.isStudio ? 5 : 18) {
            if VisualTheme.isStudio, let ov = page.overview {
                Button { push(ov.go) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(ov.name)
                        Text(balanceLine(fallback: ov.balance))
                        Text(ov.go == "engine" ? engineSummary : ov.engine)
                    }.font(.studio()).foregroundStyle(StudioPalette.ink).padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading).background(StudioPanel(fill: StudioPalette.ocean))
                }.buttonStyle(StudioPress())
            } else if let ov = page.overview {
                overviewCard(ov)
                    .padding(.top, 14)
            }

            if !VisualTheme.isStudio, let hero = page.hero {
                heroCard(hero)
                    .padding(.top, 8)
            }

            if page.overview == nil && page.hero == nil {
                Color.clear.frame(height: 8)
            }

            ForEach(page.groups) { group in
                groupView(group)
            }
        }
        .padding(.horizontal, 16)
    }

    private func overviewCard(_ ov: OverviewCard) -> some View {
        Button {
            push(ov.go)
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    NearPill(round: true)
                        .fill(LinearGradient(colors: [Palette.orbTop, Palette.orbBottom],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 56, height: 56)
                    Text("🐋").font(VisualTheme.isStudio ? .studio() : .system(.title2))
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(ov.name)
                        .font(VisualTheme.isStudio ? .studio() : .system(.body, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                    // **余额那一行现在是真账。**
                    //
                    // 以前写死「本机引擎 · 不记账」—— 半对：token 确实是引擎报的，
                    // 但钱在账户平台那边有真数（`account/getBalance`）。
                    // 读不到就照实说读不到，**不摆 ¥0.00**（那会让人以为钱没了）
                    Text(balanceLine(fallback: ov.balance))
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                        .foregroundStyle(Palette.dim)
                    HStack(spacing: 6) {
                        NearPill(round: true).fill(Palette.green).frame(width: 6, height: 6)
                        Text(ov.go == "engine" ? engineSummary : ov.engine)
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                            .foregroundStyle(Palette.okText)
                    }
                    .padding(.top, 2)
                }

                Spacer()

                Image(systemName: VisualTheme.isStudio ? "square" : "chevron.right")
                    .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .semibold))
                    .foregroundStyle(Palette.chevron)
            }
            .padding(18)
            // 这是内容卡片，不是浮在内容上的控件，按规矩不上玻璃
            .contentCard(radius: 24, material: .regularMaterial)
        }
        .buttonStyle(RowPressStyle())
    }

    /// 首页那张卡上的引擎一行：以前写死「本机 · 运行中」，现在照实说
    private var engineSummary: String {
        let e = NearEngine.shared
        var s = "本机 · " + e.phase.label
        if let v = e.installedVersion, !v.isEmpty { s += " · " + v }
        return s
    }

    /// 首页那张卡上的余额一行。**三档，一档都不编**：
    ///   读到了 → 真账（赠送单独标出来）
    ///   读失败 → 「余额读不到 · 原因」
    ///   还没读 → 兜底那句（`ov.balance`）
    ///
    /// 为什么不像别处那样「失败就留旧值」：余额是**会变**的，
    /// 显示一个过期的数字比显示「读不到」更误导
    private func balanceLine(fallback: String) -> String {
        let r = NearBalanceReader.shared
        if let b = r.balance, !b.isEmpty { return b.summaryLine }
        if let err = r.lastError { return "余额读不到 · " + err }
        return fallback
    }

    private func heroCard(_ hero: HeroCard) -> some View {
        VStack(spacing: 14) {
            ZStack {
                NearPill(round: true)
                    .fill(LinearGradient(colors: [Palette.orbTop, Palette.orbBottom],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 150, height: 150)
                    .overlay(NearPill(round: true).strokeBorder(Color.white.opacity(0.8), lineWidth: 1))
                    .shadow(color: Palette.shadow.opacity(0.12), radius: 17, x: 0, y: 12)
                Text(hero.emoji).font(.system(size: 62))
            }
            NearSegment(options: hero.options, pick: .constant(hero.pick))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
    }

    private func groupView(_ g: SettingGroup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = g.title {
                Text(title)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                    .tracking(0.6)
                    .foregroundStyle(Palette.dim)
                    .padding(.horizontal, 6)
            }

            VStack(spacing: 0) {
                if let models = g.models {
                    modelStrip(models)
                    Divider().overlay(Palette.hairline.opacity(0.14)).padding(.horizontal, 16)
                }

                ForEach(g.rows) { row in
                    rowView(row)
                    if row.id != g.rows.last?.id {
                        Divider()
                            .overlay(Palette.hairline.opacity(0.14))
                            .padding(.leading, 16)
                    }
                }
            }
            // 设置组属于内容层，按规矩不上玻璃，用标准材质
            .contentCard(radius: 20)
            .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 20, style: .continuous))
        }
    }

    private func modelStrip(_ models: [ModelCard]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(models) { m in
                    Button {
                        if m.add { push("live2dAdd"); return }
                        if let id = CharacterID(rawValue: m.name == "大鱼" ? "big" : "small") {
                            store.switchCharacter(id)
                        }
                    } label: {
                        VStack(spacing: 6) {
                            ZStack {
                                NearPill(round: true)
                                    .fill(LinearGradient(colors: [Palette.orbTop, Palette.orbBottom],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .frame(width: 64, height: 64)
                                Text(m.add ? "＋" : (m.name == "大鱼" ? "🐟" : "🐠"))
                                    .font(.system(size: 26))
                            }
                            Text(m.name)
                                .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .medium))
                                .foregroundStyle(Palette.ink)
                            Text(m.desc)
                                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                                .foregroundStyle(Palette.dim)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                        }
                        .frame(width: 108)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                                .fill(m.on ? Palette.blue.opacity(0.05) : Color.white.opacity(0.6))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous)
                                .strokeBorder(m.on ? Palette.blue : Palette.hairline.opacity(0.18),
                                              lineWidth: 1.5)
                        )
                        .overlay(alignment: .topTrailing) {
                            if m.on {
                                ZStack {
                                    NearPill(round: true).fill(Palette.blue).frame(width: 18, height: 18)
                                    Image(systemName: "checkmark")
                                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .bold))
                                        .foregroundStyle(.white)
                                }
                                .padding(6)
                            }
                        }
                    }
                    .buttonStyle(RowPressStyle())
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    // MARK: - 行

    @ViewBuilder
    private func rowView(_ r: SettingRow) -> some View {
        switch r.kind {

        case .sub(let go):
            Button {
                if let go = go { push(go) } else { showToast("\(r.label)还没接上") }
            } label: {
                rowShell(r) {
                    Text(rowValue(r))
                        .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                        .foregroundStyle(Palette.dim)
                        .lineLimit(1)
                    if VisualTheme.isStudio { StudioIcon(glyph: .folder, size: 12) }
                    else { Image(systemName: VisualTheme.isStudio ? "square" : "chevron.right").foregroundStyle(Palette.chevron) }
                }
            }
            .buttonStyle(RowPressStyle())

        case .toggle(let key, let on):
            rowShell(r) {
                NearSwitch(on: store.binding(toggle: key, fallback: on))
                    .accessibilityLabel(Text(r.label))
            }

        case .segment(let key, let options, let pick):
            rowShell(r) {
                NearSegment(options: options, pick: store.binding(pick: key, fallback: pick))
                    .accessibilityLabel(Text(r.label))
            }

        case .radio(let key, let options, let pick):
            // **竖排单选。** 标题和说明在上面，选项一条一行，右边打勾。
            // 横排那个 `NearSegment` 塞不下「简洁 / 标准 / 详细 / 完全展开」
            // 这种四个中文长词 —— 会挤成一行看不清
            radioRow(r, key: key, options: options, fallback: pick)

        case .input(let key, let value):
            Button {
                editingRow = r
                editText = store.texts[key] ?? value
                showEditor = true
            } label: {
                rowShell(r) {
                    Text(store.texts[key] ?? value)
                        .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                        .foregroundStyle(Palette.dim)
                        .lineLimit(1)
                    if VisualTheme.isStudio { StudioIcon(glyph: .folder, size: 12) }
                    else { Image(systemName: VisualTheme.isStudio ? "square" : "chevron.right").foregroundStyle(Palette.chevron) }
                }
            }
            .buttonStyle(RowPressStyle())

        case .readonly(let value):
            rowShell(r) {
                Text(liveValue(r) ?? (store.texts[r.label] ?? (value.isEmpty ? "—" : value)))
                    .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                    .foregroundStyle(Palette.dim)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
            }

        case .action(let cta, let go):
            Button {
                // 权限默认档位：引擎侧就是 permission.defaultPreset 一个自由字符串
                if r.label == "改档位" {
                    editingRow = r
                    editText = engineSettings.string("permission", "defaultPreset") ?? ""
                    showEditor = true
                    return
                }
                if r.label == "更换 Key" {
                    editingRow = r
                    editText = ChatService.shared.apiKey
                    showEditor = true
                    return
                }
                if r.label == "接口地址" {
                    editingRow = r
                    editText = ChatService.shared.baseURL
                    showEditor = true
                    return
                }
                if r.label == "模型名" {
                    editingRow = r
                    editText = ChatService.shared.modelName
                    showEditor = true
                    return
                }
                // **通知权限没给时的引导。** 以前这行是「App 未实现」——
                // 现在跳 App 自己的设置页（比跳设置首页少翻四层）
                if r.label == "跳系统设置" {
                    if let u = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(u)
                        showToast("跳到系统设置了，回来点一下就知道有没有生效")
                    } else {
                        showToast("跳不过去（系统没给这个地址）")
                    }
                    return
                }
                if let go = go { push(go) } else { showToast("\(r.label)还没接上") }
            } label: {
                rowShell(r) {
                    Text(cta)
                        .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                        .foregroundStyle(Palette.blue)
                }
            }
            .buttonStyle(RowPressStyle())

        case .danger:
            Button {
                if armedDanger == r.id {
                    armedDanger = nil
                    performDanger(r)
                    return
                }
                Haptics.warn()
                withAnimation(Motion.spring(response: 0.2, dampingFraction: 0.86)) { armedDanger = r.id }
                // 三秒没再点就自己收回去，别一直亮着像坏了
                let armed = r.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    guard armedDanger == armed else { return }
                    withAnimation(.easeOut(duration: 0.2)) { armedDanger = nil }
                }
            } label: {
                rowShell(r) {
                    if armedDanger == r.id {
                        Text("再点一次")
                            .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                            .foregroundStyle(Palette.fail)
                    }
                }
            }
            .buttonStyle(RowPressStyle())
        }
    }

    /// 有些行该显示真实值，不能拿常量糊过去。
    ///
    /// 引擎相关的行 → 一律从 `EngineSettings` 读（它是引擎那边的镜像，本地不留副本）；
    /// App 自己的 → 读本地。**没有第三种来源**，也不许在这里编值
    /// **标 `@MainActor`。** 下面会读 `NearSandboxScan.shared.summary`，
    /// 而那是 `@MainActor` 隔离的类型 —— 从非隔离函数里直接读是**编译错**
    /// （`swift-actor` 那条判据抓到的就是这个）。
    /// `body` 本身是 `@MainActor`，所以加这层完全不影响调用点
    @MainActor
    private func liveValue(_ r: SettingRow) -> String? {
        if r.label == "后台运行" {
            return BackgroundKeeper.alwaysOn ? "包括空闲时" : "仅执行任务时"
        }
        if let value = engineValue(r.label) { return value }
        switch r.label {
        case "主题": return VisualTheme.current.title
        case "版本": return "v" + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0")
        case "Key 环境变量": return engineSettings.string("llm-deepseek", "apiKeyEnv")
        // **音色那行读系统的真值。** 没选过就说「系统默认」，
        // 不假装挑过一条（`NearSpeaker.currentVoiceName` 里判的）
        case "当前音色": return NearSpeaker.currentVoiceName
        // **构建 commit** 是打包时注入 Info.plist 的短 hash。
        // 主人说「还是不行」时，先看这一行就能知道装上的是不是刚改的那版
        case "构建 commit":
            let c = Bundle.main.infoDictionary?["NearBuildCommit"] as? String ?? ""
            return c.isEmpty ? "没注入（本地编的？）" : c
        // TTS 页那一行「音色」显示现在用哪个
        case "音色": return NearSpeaker.currentVoiceName
        // **沙盒扫描的进度要在「别的地方」也看得见。**
        //
        // 主人原话：「你加个在别的地方也能看见进度」——
        // 全盘扫要跑几分钟，他不可能一直守在那个页面上。
        // 这一行读的是 `NearSandboxScan.shared`（进程级单例），
        // 所以不管他在哪一页，这行的字都会跟着变
        case "读写别的 App 容器":
            let s = NearSandboxScan.shared.summary
            return s.isEmpty ? nil : s
        // **操控手机那一行也该说实话。** 以前写「App 未实现」，
        // 现在配对功能真的有了 —— 显示「已配对 · 设备名」/「没配对」/「服务没起」
        case "操控手机":
            switch NearICTRLPairing.shared.phase {
            case .paired(let device, _):
                return device.map { "已配对 · " + $0 } ?? "已配对"
            case .ready: return "没配对"
            case .pairing: return "正在配对…"
            case .failed: return "配对失败"
            case .unreachable: return "服务没起"
            }
        // **内置浏览器也照实说**：开着哪个页面就写哪个
        case "内置浏览器":
            let b = NearBrowser.shared
            if b.url.isEmpty { return "还没打开" }
            return b.title.isEmpty ? b.url : b.title
        // **定时任务那一行照实说有几个**（来自引擎 schedule/list，不是本地记的）
        case "定时任务":
            let s = NearSchedule.shared
            if let e = s.lastError, !e.isEmpty { return "读不到" }
            if s.tasks.isEmpty { return "没有" }
            return "\(s.total) 个"
        // **用量那几行。** 全部来自 `EnginePermission.shared.usage`
        // （`session/projections` 一次回的三个投影），本地一个字都不算
        case "输入": return NearTokenUsage.num(EnginePermission.shared.usage.uncachedInputTokens)
        case "输出": return NearTokenUsage.num(EnginePermission.shared.usage.outputTokens)
        case "命中缓存": return NearTokenUsage.num(EnginePermission.shared.usage.cacheReadTokens)
        case "系统提示": return NearTokenUsage.num(EnginePermission.shared.usage.systemTokens)
        case "工具定义": return NearTokenUsage.num(EnginePermission.shared.usage.toolsTokens)
        case "对话正文": return NearTokenUsage.num(EnginePermission.shared.usage.messageTokens)
        case "窗口": return NearTokenUsage.num(EnginePermission.shared.usage.contextWindow)
        default: return nil
        }
    }

    /// 行上显示什么：真值 → 常量 → 破折号
    private func rowValue(_ r: SettingRow) -> String {
        if let live = liveValue(r) { return live }
        if !r.value.isEmpty { return r.value }
        return "—"
    }

    /// 引擎里那个字段现在是什么。名字对不上就返回 nil，让别人去兜底
    private func engineValue(_ label: String) -> String? {
        let s = engineSettings
        let noEngine = s.namespaces.isEmpty

        switch label {
        case "模型":
            if let entry = s.currentModelEntry { return entry.name }
            if let id = s.currentModelId { return id }
            return noEngine ? "引擎没跑 · 读不到" : "引擎没给模型"

        case "权限", "档位", "当前值":
            let preset = s.string("permission", "defaultPreset")
            if let preset = preset, !preset.isEmpty { return preset }
            return noEngine ? "引擎没跑 · 读不到" : "没设置（引擎用默认）"

        case "记忆":
            return "引擎没有这一域"

        case "插件", "MCP 服务":
            // **引擎里没有 `mcp-manager` 这个 settings 域。** 0.2.2-rc.1 的 MCP
            // 登记走 `$DSH_HOME/cordis.patch.yml`（home 级），所以这一行要读
            // 那个文件里登记的端口，而不是去问一个不存在的 settings 域
            if let port = NearMCPPatch.registeredPort() {
                return "near-local → :\(port)"
            }
            return "没登记（patch 里没有 near-local）"

        case "联网搜索":
            let set = s.namespace("web-search-deepseek")?.secretState("apiKey")
            let model = s.string("web-search-deepseek", "model") ?? ""
            var text = (set == true) ? "Key 已配" : "Key 没配"
            if !model.isEmpty { text += " · " + model }
            return text

        case "引擎设置":
            return noEngine ? "没读到" : "\(s.namespaces.count) 个配置域"

        case "引擎进程":
            return engine.phase.label

        case "DeepSeek 官方":
            let count = s.modelCatalog.count
            return count == 0 ? "清单还没读到" : "\(count) 个模型"

        case "第三方服务商":
            let providers = s.namespace("llm-pi-ai")?.value["providers"] as? [String: Any]
            return "\(providers?.count ?? 0) 个（只读）"

        case "添加渠道":
            return "引擎不支持 · 去网页端"

        case "Base URL":
            let base = s.string("llm-deepseek", "baseURL") ?? ""
            return base.isEmpty ? "默认（引擎自己填）" : base

        case "API Key":
            // 引擎那侧只有「Key 从哪个环境变量来」，Key 本体在钥匙串里
            let env = s.string("llm-deepseek", "apiKeyEnv")
            let masked = ChatService.shared.maskedKey
            if let env = env, !env.isEmpty {
                return masked + "（引擎读 $" + env + "）"
            }
            return masked

        case "测试连接":
            return "引擎不支持"

        case "搜索模型":
            return s.string("web-search-deepseek", "model") ?? "—"

        case "服务地址":
            let base = s.string("web-search-deepseek", "baseURL") ?? ""
            return base.isEmpty ? "默认" : base

        case "接口版本":
            return s.string("web-search-deepseek", "apiVersion") ?? "—"

        case "Key 状态":
            guard let set = s.namespace("web-search-deepseek")?.secretState("apiKey") else {
                return noEngine ? "读不到" : "引擎没给这个字段"
            }
            return set ? "已设置（值读不回来）" : "未设置"

        case "每次最多 token":
            return SettingsJSON.number(s.namespace("web-search-deepseek")?.value["maxTokens"])
                .map { SettingsJSON.shortNumber($0) } ?? "—"

        case "最多用几次":
            return SettingsJSON.number(s.namespace("web-search-deepseek")?.value["maxUses"])
                .map { SettingsJSON.shortNumber($0) } ?? "—"

        case "引擎语言":
            return s.string("locale", "preference") ?? "未设置"

        default:
            return nil
        }
    }

    private func rowShell<Content: View>(_ r: SettingRow,
                                         @ViewBuilder trailing: () -> Content) -> some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                             : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            VStack(alignment: .leading, spacing: 3) {
                Text(r.label)
                    .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                    .foregroundStyle(r.isDanger ? Palette.fail : Palette.ink)
                if let d = r.desc {
                    Text(d)
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                        .foregroundStyle(Palette.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !stacked { Spacer(minLength: 4) }
            HStack(spacing: 8) { trailing() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, VisualTheme.isStudio ? 4 : 13)
        .frame(minHeight: VisualTheme.isStudio ? 44 : 52)
        .contentShape(Rectangle())
    }

    // MARK: - 导航

    /// 竖排单选那一行。标题 + 说明在上，选项一条一行。
    ///
    /// 为什么不用 `NearSegment`：那是横着一行排的小胶囊，四个中文字
    /// （完全展开）横排放不下，整行会被压成一坨 —— 主人截图里就是这个。
    /// 现在每条独占一行，右边打勾，跟系统设置里那种单选列表一样
    private func radioRow(_ r: SettingRow, key: String,
                          options: [String], fallback: Int) -> some View {
        let binding = store.binding(pick: key, fallback: fallback)
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(r.label)
                    .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                    .foregroundStyle(Palette.ink)
                if let d = r.desc {
                    Text(d)
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                        .foregroundStyle(Palette.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 13)
            .padding(.bottom, 6)

            VStack(spacing: 0) {
                ForEach(Array(options.enumerated()), id: \.offset) { idx, name in
                    Button {
                        Haptics.select()
                        withAnimation(Motion.spring(response: 0.2, dampingFraction: 0.86)) {
                            binding.wrappedValue = idx
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Text(name)
                                .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                                .foregroundStyle(binding.wrappedValue == idx
                                                 ? Palette.ink : Palette.inkMuted)
                            Spacer(minLength: 8)
                            Image(systemName: "checkmark")
                                .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .bold))
                                .foregroundStyle(Palette.blue)
                                .opacity(binding.wrappedValue == idx ? 1 : 0)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RowPressStyle())
                }
            }
            .padding(.bottom, 6)
        }
    }

    private func push(_ key: String) {
        withAnimation(Motion.spring(response: 0.24, dampingFraction: 0.82)) {
            stack.append(key)
        }
    }

    private func showToast(_ text: String) {
        withAnimation(Motion.spring(response: 0.18, dampingFraction: 0.86)) { toast = text }
        toastTask?.cancel()
        toastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(Motion.spring(response: 0.3, dampingFraction: 0.86)) { toast = nil }
        }
    }
}

extension SettingRow {
    var isDanger: Bool {
        if case .danger = kind { return true }
        return false
    }
}
