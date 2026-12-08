import SwiftUI

struct SettingsView: View {

    @ObservedObject var store: AppStore
    var entry: String
    var close: () -> Void
    /// 层级变了通知外面：一级页面保留常亮底栏，进了二级页面就收起来
    var onDepthChange: (Int) -> Void = { _ in }

    @State private var stack: [String]

    init(store: AppStore, entry: String = "home", close: @escaping () -> Void,
         onDepthChange: @escaping (Int) -> Void = { _ in }) {
        self.store = store
        self.entry = entry
        self.close = close
        self.onDepthChange = onDepthChange
        _stack = State(initialValue: [entry])
    }
    @State private var editingRow: SettingRow?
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
                navBar
                content
            }
        }
        .ignoresSafeArea()
        .alert("修改", isPresented: $showEditor) {
            TextField("值", text: $editText)
            Button("取消", role: .cancel) {}
            Button("好") {
                let v = editText.trimmingCharacters(in: .whitespacesAndNewlines)
                if editingRow?.label == "更换 Key" {
                    Keychain.shared.set(v, forKey: "near.apikey")
                    showToast(v.isEmpty ? "Key 清空了" : "Key 存进钥匙串了，下一条就生效")
                    return
                }
                if editingRow?.label == "接口地址" {
                    // 留空就回到默认的官方地址
                    Keychain.shared.set(v, forKey: "near.baseurl")
                    showToast(v.isEmpty ? "回官方地址了" : "地址存好了，下一条就生效")
                    return
                }
                if editingRow?.label == "模型名" {
                    Keychain.shared.set(v, forKey: "near.model")
                    showToast(v.isEmpty ? "回默认模型了" : "模型名存好了，下一条就生效")
                    return
                }
                if let row = editingRow {
                    store.texts[row.label] = editText
                    if case .input(let key, _) = row.kind {
                        store.texts[key] = editText
                    }
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let t = toast {
                Text(t)
                    .font(.system(.footnote))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.black.opacity(0.78)))
                    .padding(.bottom, 120)
                    .transition(.opacity)
            }
        }
        .onAppear { onDepthChange(stack.count) }
        .onChange(of: stack.count) { n in onDepthChange(n) }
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
            showToast("内置浏览器还没接上，没有可清的数据")
        case "删除该模型":
            showToast("只删本地这条记录，模型文件还在包里")
        default:
            showToast("\(r.label)：这个功能还没接上")
        }
    }

    // MARK: - 顶栏

    private var navBar: some View {
        ZStack {
            Text(SettingsData.page(current).title)
                .font(.system(.body, weight: .semibold))
                .foregroundStyle(Palette.ink)

            HStack {
                Button {
                    if stack.count > 1 {
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.82)) {
                            _ = stack.removeLast()
                        }
                    } else {
                        close()
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(.callout, weight: .semibold))
                        .foregroundStyle(Palette.inkMuted)
                        // 玻璃必须长在 label 里才收得到按压；垫在背后再 allowsHitTesting(false)
                        // 那种写法点下去一点反应没有，等于死在屏幕上
                        .glassCircle(44)
                }
                .buttonStyle(GlassPressStyle())
                .padding(.leading, 14)

                Spacer()
            }
        }
        .frame(height: 52)
        .padding(.top, Screen.top + 6)
        .background(
            GlassSurface(radius: 0, strength: 0.8, showsHighlight: false)
                .ignoresSafeArea(edges: .top)
        )
    }

    // MARK: - 内容

    private var content: some View {
        Group {
            if current == "character" {
                // 这一页自己管滚动：预览钉在顶上不跟着走
                CharacterSettingsPage(store: store, push: push, toast: showToast)
            } else if current == "engine" {
                // 引擎这页要实时状态，走不了 SettingsData 那套静态行
                ScrollView(.vertical, showsIndicators: false) {
                    EnginePage(push: push, toast: showToast)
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
    }

    private func pageBody(_ page: SettingPage) -> some View {
        VStack(spacing: 18) {
            if let ov = page.overview {
                overviewCard(ov)
                    .padding(.top, 14)
            }

            if let hero = page.hero {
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
                    Circle()
                        .fill(LinearGradient(colors: [Palette.orbTop, Palette.orbBottom],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 56, height: 56)
                    Text("🐋").font(.system(.title2))
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(ov.name)
                        .font(.system(.body, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                    Text(ov.balance)
                        .font(.system(.caption))
                        .foregroundStyle(Palette.dim)
                    HStack(spacing: 6) {
                        Circle().fill(Palette.green).frame(width: 6, height: 6)
                        Text(ov.go == "engine" ? engineSummary : ov.engine)
                            .font(.system(.caption))
                            .foregroundStyle(Palette.okText)
                    }
                    .padding(.top, 2)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.system(.footnote, weight: .semibold))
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

    private func heroCard(_ hero: HeroCard) -> some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [Palette.orbTop, Palette.orbBottom],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 150, height: 150)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.8), lineWidth: 1))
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
                    .font(.system(.caption))
                    .foregroundStyle(Palette.dim)
                    .tracking(0.6)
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
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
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
                                Circle()
                                    .fill(LinearGradient(colors: [Palette.orbTop, Palette.orbBottom],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                                    .frame(width: 64, height: 64)
                                Text(m.add ? "＋" : (m.name == "大鱼" ? "🐟" : "🐠"))
                                    .font(.system(size: 26))
                            }
                            Text(m.name)
                                .font(.system(.footnote, weight: .medium))
                                .foregroundStyle(Palette.ink)
                            Text(m.desc)
                                .font(.system(.caption2))
                                .foregroundStyle(Palette.dim)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                        }
                        .frame(width: 108)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(m.on ? Palette.blue.opacity(0.05) : Color.white.opacity(0.6))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(m.on ? Palette.blue : Palette.hairline.opacity(0.18),
                                              lineWidth: 1.5)
                        )
                        .overlay(alignment: .topTrailing) {
                            if m.on {
                                ZStack {
                                    Circle().fill(Palette.blue).frame(width: 18, height: 18)
                                    Image(systemName: "checkmark")
                                        .font(.system(.caption2, weight: .bold))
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
                    Text(r.value)
                        .font(.system(.subheadline))
                        .foregroundStyle(Palette.dim)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(.caption, weight: .semibold))
                        .foregroundStyle(Palette.chevron)
                }
            }
            .buttonStyle(RowPressStyle())

        case .toggle(let key, let on):
            rowShell(r) {
                NearSwitch(on: store.binding(toggle: key, fallback: on))
            }

        case .segment(let key, let options, let pick):
            rowShell(r) {
                NearSegment(options: options, pick: store.binding(pick: key, fallback: pick))
            }

        case .input(let key, let value):
            Button {
                editingRow = r
                editText = store.texts[key] ?? value
                showEditor = true
            } label: {
                rowShell(r) {
                    Text(store.texts[key] ?? value)
                        .font(.system(.subheadline))
                        .foregroundStyle(Palette.dim)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(.caption, weight: .semibold))
                        .foregroundStyle(Palette.chevron)
                }
            }
            .buttonStyle(RowPressStyle())

        case .readonly(let value):
            rowShell(r) {
                Text(liveValue(r) ?? store.texts[r.label] ?? value)
                    .font(.system(.subheadline))
                    .foregroundStyle(Palette.dim)
                    .lineLimit(1)
                    .multilineTextAlignment(.trailing)
            }

        case .action(let cta, let go):
            Button {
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
                if let go = go { push(go) } else { showToast("\(r.label)还没接上") }
            } label: {
                rowShell(r) {
                    Text(cta)
                        .font(.system(.subheadline))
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
                withAnimation(.spring(response: 0.2, dampingFraction: 0.86)) { armedDanger = r.id }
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
                            .font(.system(.subheadline))
                            .foregroundStyle(Palette.fail)
                    }
                }
            }
            .buttonStyle(RowPressStyle())
        }
    }

    /// 有些行该显示真实值，不能拿常量糊过去
    private func liveValue(_ r: SettingRow) -> String? {
        switch r.label {
        case "Base URL": return ChatService.shared.baseURL
        case "API Key": return ChatService.shared.maskedKey
        case "版本": return "v" + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0")
        default: return nil
        }
    }

    private func rowShell<Content: View>(_ r: SettingRow,
                                         @ViewBuilder trailing: () -> Content) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(r.label)
                    .font(.system(.callout))
                    .foregroundStyle(r.isDanger ? Palette.fail : Palette.ink)
                if let d = r.desc {
                    Text(d)
                        .font(.system(.caption))
                        .foregroundStyle(Palette.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(minHeight: 52)
        .contentShape(Rectangle())
    }

    // MARK: - 导航

    private func push(_ key: String) {
        withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
            stack.append(key)
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.spring(response: 0.18, dampingFraction: 0.86)) { toast = text }
        toastTask?.cancel()
        toastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) { toast = nil }
        }
    }
}

extension SettingRow {
    var isDanger: Bool {
        if case .danger = kind { return true }
        return false
    }
}
