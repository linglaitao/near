import SwiftUI

struct SessionsView: View {

    @ObservedObject var store: AppStore
    /// 会话列表改成读引擎 —— 引擎是唯一事实源，本地那份不再当账本
    @EnvironmentObject private var engine: EngineState
    /// 置顶表。按**引擎 sessionId**存，写完自己通知视图重排
    @ObservedObject private var pins = PinStore.shared
    var openSettings: (String) -> Void
    var close: () -> Void

    @State private var showMenu = false
    @State private var showNew = false
    /// 0 = 按时间，1 = 按名称
    @State private var sortBy = 0
    @State private var search = ""
    /// 新会话用哪个工作区 / 哪套模式（agent preset）。
    ///
    /// 两个初值都不再是写死的文案：工作区引擎没给清单（空就是空），
    /// 模式从引擎 `agentPresets/list` 里取默认那套 —— **引擎给几套就是几套**
    @State private var pickedWS = "引擎没给"
    @State private var pickedPreset = ""
    @State private var newModel = "flash"
    @State private var wsExpanded = false
    @State private var modeExpanded = false
    /// 列表先只露前几条，剩下的靠这个开关展开
    @State private var showAll = false

    private static let collapsedCount = 8

    /// 引擎给的 preset 清单。**给几套就几套**，不编。
    /// 经 `store` 读（它已经订阅了 `EnginePresets`，视图直接读 sink 不会刷新）
    private var presets: [AgentPreset] { store.agentPresets }

    /// 这一栏显示的当前模式名。没选过就显示引擎默认那套的名字
    private var pickedPresetName: String {
        if let hit = presets.first(where: { $0.id == pickedPreset }) { return hit.name }
        if !pickedPreset.isEmpty { return pickedPreset }   // 清单里没有但选了：照 id 显示
        if let def = presets.first(where: { $0.isDefault }) { return def.name }
        return presets.first?.name ?? "预设未读到"
    }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.dateFormat = "HH:mm"; return f
    }()
    private static let dateFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.dateFormat = "MM-dd"; return f
    }()

    private static func timeText(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return (Calendar.current.isDateInToday(d) ? timeFmt : dateFmt).string(from: d)
    }

    /// 引擎的行 → 列表用的 Session。只映射字段，不自己造名字：
    /// 引擎没标题就显示「（无标题会话）」，别编一个「新会话」出来
    ///
    /// 摘要（`preview`）来自 `EngineState.summaries`：`session/list` 里
    /// **没有**最后一条消息的内容（实测整条 item 只有 updatedAt / projections），
    /// 那一句是另外用 `session/page` 拉 2 条消息捞出来的。
    /// 置顶按引擎 id 查 `PinStore` —— 以前按本地 uuid 存，永远对不上
    private var engineSessions: [Session] {
        engine.sessions.map { row in
            var s = Session(name: row.displayTitle,
                            time: Self.timeText(row.updatedDate))
            s.sid = row.id
            s.updatedAt = row.updatedDate ?? .distantPast
            s.pinned = pins.isPinned(row.id)
            // **正在跑的那条要看得出来。**
            // `row.running` 是 `EngineState` 收下来的：`api-session/status`
            // 的活判决优先，其次 `session/list` 的写盘快照。
            // **快照要看两个字段** —— `running` 是落盘记录（工具执行中常是 false），
            // `agentAvailable` 才是「现在有没有活 Agent」，用 `looksRunning` 合看
            s.running = row.looksRunning
            // 当前这一屏直接用本地 items 算预览（发完消息立刻变，不用等请求）；
            // 其余会话用 `refreshSummaries` 拉回来的那份
            if row.id == store.sessionId, let local = store.lastMessagePreview {
                s.preview = local
            } else {
                s.preview = engine.summaries[row.id]?.text ?? ""
            }
            return s
        }
    }

    /// 搜过的、排过序的列表。
    /// 数据源换成引擎了 —— 以前读的是本地 SessionStore，跟引擎各记各的账，
    /// 所以列表里全叫「新会话」，引擎那边明明有标题
    private var visibleSessions: [Session] {
        var out = engineSessions
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            out = out.filter {
                $0.name.lowercased().contains(q) || $0.preview.lowercased().contains(q)
            }
        }
        if sortBy == 1 {
            out.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        // sortBy == 0 不排 —— 引擎那头已经按 previewStamp（最后说话时间）从新到旧给了
        //
        // 置顶永远在最上面。用两次 filter 而不是 sort：filter 是稳定的，
        // 置顶组和其余组内部的相对顺序都保持不变（引擎给的时间序不会被打乱）
        return out.filter { $0.pinned } + out.filter { !$0.pinned }
    }

    private var shownSessions: [Session] {
        let all = visibleSessions
        if showAll || all.count <= Self.collapsedCount { return all }
        return Array(all.prefix(Self.collapsedCount))
    }

    var body: some View {
        ZStack(alignment: .top) {
            AppBackground()

            VStack(spacing: 0) {
                navBar
                list
            }

            if showMenu { menu }

            if showNew {
                newSessionSheet
            }
        }
        .ignoresSafeArea()
        // 每次打开都刷一遍，并且**看着的时候跟着引擎自己动**：
        //   ① 列表：`session/list` + `$events` 的 `api-session/*` 通知（事件驱动）
        //   ② 摘要：`session/page` 只拉列表上露头那几条（默认 8 条）
        // 另外留一条 20 秒的低频兜底：`session/rename` 改标题引擎**不推** emit
        // （实测 0 帧），只靠事件会漏。页面一走 `.task` 就取消，不会空转
        .task {
            await refreshList()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                if Task.isCancelled { break }
                await refreshList()
            }
        }
    }

    /// 拉一次列表 + 露头那几条的摘要。
    ///
    /// 摘要为什么要单独拉：`session/list` 里没有「最后一条消息」这个字段
    /// （实测整条 item 只有 updatedAt / projections.sessionListMetadata.lastPromptAt），
    /// 那一句只能从 `session/page` 里取。限定只拉 8 条，避免会话一多就打十几条请求
    @MainActor
    private func refreshList() async {
        await engine.refreshSessions()
        let ids = Array(shownSessions.map { $0.sid }.prefix(Self.collapsedCount))
        await engine.refreshSummaries(ids: ids)
        PinStore.shared.prune(keeping: Set(engine.sessions.map { $0.id }))
    }

    private var navBar: some View {
        ZStack {
            Text("会话")
                .font(.system(.body, weight: .semibold))
                .foregroundStyle(Palette.ink)

            HStack {
                Button {
                    close()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(.callout, weight: .medium))
                        .foregroundStyle(Palette.dotGray)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(RowPressStyle())
                .padding(.leading, 14)

                Spacer()

                HStack(spacing: 2) {
                    Button {
                        withAnimation(.spring(response: 0.16, dampingFraction: 0.86)) { showMenu.toggle() }
                    } label: {
                        Image(systemName: Icon.filter)
                            .font(.system(.callout, weight: .medium))
                            .foregroundStyle(Palette.inkSoft)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(RowPressStyle())

                    Button {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) { showNew = true }
                    } label: {
                        Image(systemName: Icon.newChat)
                            .font(.system(.callout, weight: .medium))
                            .foregroundStyle(Palette.inkSoft)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(RowPressStyle())
                }
                .padding(4)
                .background(GlassSurface(radius: 22, strength: 0.9))
                .padding(.trailing, 14)
            }
        }
        .frame(height: 56)
        .padding(.top, Screen.top + 6)
    }

    private var list: some View {
        ScrollView(.vertical, showsIndicators: false) {
            // 用 Lazy：会话攒到几百个的时候，VStack 会把每一行连同 contextMenu
            // 的手势识别器一次性建出来，第一帧就要几百毫秒
            LazyVStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    Image(systemName: "folder")
                        .font(.system(.callout))
                        .foregroundStyle(Palette.iconGray)
                    Text(store.currentWorkspace)
                        .font(.system(.callout))
                        .foregroundStyle(Palette.inkSoft)
                    Spacer()
                }
                .padding(.horizontal, 22)
                .padding(.top, 14)
                .padding(.bottom, 10)

                searchBar

                // 引擎列表拉不到的时候别装没事 —— 空列表本身说明不了是"真没有会话"
                // 还是"根本没连上"。这里把原因摆出来，点一下重试
                if let err = engine.lastError {
                    errorBanner(err)
                }

                if visibleSessions.isEmpty {
                    Text(search.isEmpty ? "还没有会话，点右上角那个笔新建一个" : "没有匹配的会话")
                        .font(.system(.subheadline))
                        .foregroundStyle(Palette.faint)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                } else {
                    ForEach(shownSessions) { s in
                        Button {
                            Haptics.select()
                            // 点进去 = 钉住引擎那条会话 + 把历史拉回来。
                            // 以前只写了 `store.sessionId = s.sid` 就完事，
                            // 历史一个字都看不到 —— 那正是「前后端不搭」的根
                            if let row = engine.sessions.first(where: { $0.id == s.sid }) {
                                store.openEngineSession(row)
                            } else {
                                // 引擎那一行刚好被刷掉了：至少把 id 钉住，别乱跳
                                store.sessionId = s.sid
                                store.showSessions = false
                            }
                        } label: {
                            HStack(spacing: 10) {
                                // **在跑的那条，名字前面挂个转圈。**
                                //
                                // 引擎推 `api-session/status` 时就知道它跑没跑，
                                // 以前这个字段收下来了但没画 —— 列表里看不出哪条在跑，
                                // 得点进去才发现。转圈跟聊天页那颗同一个尺寸感
                                if s.running {
                                    ProgressView()
                                        .scaleEffect(0.5)
                                        .frame(width: 12, height: 12)
                                }
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(s.name)
                                        .font(.system(.callout))
                                        .foregroundStyle(Palette.ink)
                                        .lineLimit(1)
                                    if !s.preview.isEmpty {
                                        Text(s.preview)
                                            .font(.system(.caption))
                                            .foregroundStyle(Palette.dim)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                if s.pinned {
                                    Image(systemName: Icon.pin)
                                        .font(.system(.caption2))
                                        .foregroundStyle(Palette.blue.opacity(0.7))
                                }
                                Text(s.time)
                                    .font(.system(.footnote))
                                    .foregroundStyle(Palette.faint)
                                    .frame(minWidth: 44, alignment: .trailing)
                            }
                            .padding(.horizontal, 22)
                            .padding(.vertical, 13)
                            .frame(minHeight: 56)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(RowPressStyle())
                        .contextMenu {
                            Button {
                                store.togglePin(s)
                            } label: {
                                Label(s.pinned ? "取消置顶" : "置顶",
                                      systemImage: s.pinned ? "pin.slash" : "pin")
                            }
                            Button(role: .destructive) {
                                store.deleteSession(s)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }

                    if visibleSessions.count > Self.collapsedCount {
                        Button {
                            Haptics.select()
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                                showAll.toggle()
                            }
                        } label: {
                            Text(showAll ? "收起" : "展开其余 \(visibleSessions.count - Self.collapsedCount) 个")
                                .font(.system(.callout))
                                .foregroundStyle(Palette.dim)
                                .padding(.horizontal, 22)
                                .padding(.vertical, 16)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(RowPressStyle())
                    }
                }
            }
            .padding(.bottom, 190 + Screen.bottom)
        }
    }

    /// 列表拉不到时的提示条 + 重试
    private func errorBanner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(.footnote))
                .foregroundStyle(Palette.failSoft)

            Text(text)
                .font(.system(.caption))
                .foregroundStyle(Palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                Haptics.select()
                Task { @MainActor in await refreshList() }
            } label: {
                Text("重试")
                    .font(.system(.caption, weight: .medium))
                    .foregroundStyle(Palette.blue)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(RowPressStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Palette.cardSoft.opacity(0.9))
        )
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
    }

    /// 会话多了光靠翻找不着，给个搜索框。搜名字和预览都算
    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(.footnote, weight: .medium))
                .foregroundStyle(Palette.placeholder)

            TextField("搜会话", text: $search)
                .font(.system(.callout))
                .foregroundStyle(Palette.ink)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)

            if !search.isEmpty {
                Button {
                    Haptics.select()
                    search = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(.footnote))
                        .foregroundStyle(Palette.faint)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(RowPressStyle())
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, search.isEmpty ? 12 : 4)
        .frame(height: 38)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Palette.cardSoft.opacity(0.9))
        )
        .padding(.horizontal, 18)
        .padding(.bottom, 8)
    }

    private var menu: some View {
        VStack {
            Spacer().frame(height: Screen.top + 96)
            HStack {
                Spacer()
                VStack(spacing: 0) {
                    menuItem(icon: "clock", title: "按时间", checked: sortBy == 0) { sortBy = 0 }
                    menuItem(icon: "textformat", title: "按名称", checked: sortBy == 1) { sortBy = 1 }

                    Rectangle()
                        .fill(Palette.hairline.opacity(0.18))
                        .frame(height: 1)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 2)

                    menuItem(icon: "folder.badge.plus", title: "添加工作区", checked: false) {
                        openSettings("home")
                    }
                }
                .frame(width: 220)
                .padding(.vertical, 4)
                .background(GlassSurface(radius: 22, strength: 1.25))
                .padding(.trailing, 14)
            }
            Spacer()
        }
        .background(Color.black.opacity(0.001).onTapGesture { showMenu = false })
    }

    private func menuItem(icon: String, title: String, checked: Bool,
                          action: @escaping () -> Void) -> some View {
        Button {
            action()
            withAnimation(.spring(response: 0.16, dampingFraction: 0.86)) { showMenu = false }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: checked ? "checkmark" : "square.dashed")
                    .font(.system(.caption2, weight: .bold))
                    .foregroundStyle(checked ? Palette.ink : .clear)
                    .frame(width: 16)
                Image(systemName: icon)
                    .font(.system(.body))
                    .foregroundStyle(Palette.inkSoft)
                Text(title)
                    .font(.system(.callout))
                    .foregroundStyle(Palette.ink)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 15)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
    }

    // MARK: - 新会话

    private var newSessionSheet: some View {
        ZStack(alignment: .bottom) {
            Palette.knob.opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) { showNew = false }
                }

            VStack(spacing: 12) {
                Capsule()
                    .fill(Palette.knobOff)
                    .frame(width: 38, height: 5)
                    .padding(.top, 10)

                Text("新会话")
                    .font(.system(.callout, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                    .padding(.bottom, 2)

                VStack(spacing: 0) {
                    modelRow("DeepSeek V4.1 Flash", sub: "快，日常够用", id: "flash")
                    Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
                    modelRow("DeepSeek V4", sub: "想得更久，写长东西用", id: "v4")
                    Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
                    Button {
                        openSettings("model")
                    } label: {
                        HStack {
                            Text("自定义渠道")
                                .font(.system(.callout))
                                .foregroundStyle(Palette.inkSoft)
                            Spacer()
                            Text("未配置")
                                .font(.system(.subheadline))
                                .foregroundStyle(Palette.dim)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RowPressStyle())
                }
                .background(cardBG)

                VStack(spacing: 0) {
                    expandRow(icon: "folder", title: "工作区", value: pickedWS, expanded: $wsExpanded)
                    if wsExpanded {
                        VStack(spacing: 0) {
                            // **不再是写死的 ["DS Bot", "默认工作区"]**：
                            // 引擎这一轮没给工作区清单（`workspace` 命名空间只有
                            // workspaceController / directoryPickerController，
                            // 没验到列举 / 切换接口），所以列表就是空的，照实说
                            ForEach(store.workspaces.map { $0.name }, id: \.self) { name in
                                optionLine(name, on: pickedWS == name) {
                                    pickedWS = name
                                    wsExpanded = false
                                }
                            }
                            if store.workspaces.isEmpty {
                                HStack {
                                    Text("引擎没给工作区清单，这一项暂时选不了")
                                        .font(.system(.footnote))
                                        .foregroundStyle(Palette.inkSoft)
                                    Spacer()
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                            }
                            optionLine("＋ 添加工作区", on: false) {
                                openSettings("home")
                            }
                        }
                        .background(Palette.cardSoft.opacity(0.6))
                    }

                    Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)

                    expandRow(icon: "cpu", title: "模式",
                              value: pickedPresetName,
                              expanded: $modeExpanded)
                    if modeExpanded {
                        VStack(spacing: 0) {
                            // **引擎给几套 preset 就摆几套**
                            // （`agentPresets/list`：id / name / description / isDefault / broken）。
                            // 以前这里是 `AgentMode.all` —— 那是权限档（只有三档），
                            // 不是「模式」。引擎没给清单时就明说，不摆假选项
                            if presets.isEmpty {
                                HStack {
                                    Text(store.agentPresetError ?? "引擎没给预设清单")
                                        .font(.system(.footnote))
                                        .foregroundStyle(Palette.inkSoft)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer()
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                            } else {
                                ForEach(presets) { p in
                                    optionLine(p.broken == nil ? p.name : "\(p.name)（不可用）",
                                               on: pickedPreset == p.id) {
                                        guard p.isUsable else { return }
                                        pickedPreset = p.id
                                        modeExpanded = false
                                    }
                                }
                            }
                        }
                        .background(Palette.cardSoft.opacity(0.6))
                    }
                }
                .background(cardBG)

                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Image(systemName: "shield")
                            .font(.system(.body))
                            .foregroundStyle(Palette.inkSoft)
                        Text("完全权限")
                            .font(.system(.callout))
                            .foregroundStyle(Palette.inkSoft)
                        Spacer()
                        Image(systemName: "checkmark")
                            .font(.system(.footnote, weight: .bold))
                            .foregroundStyle(Palette.ink)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
                .background(cardBG)

                Button {
                    // **模式要带到 session/create 那一趟里。**
                    //
                    // 引擎的 `agentPresets/select` 是按会话切的，而且会话开过第一轮
                    // 就 `agent-preset/locked` —— 所以只能在建会话时给。
                    // `EnginePresets.choose` 只记「下一轮用哪个」，
                    // `ensureSession` 建会话时读它
                    if !pickedPreset.isEmpty { store.chooseAgentPreset(pickedPreset) }
                    store.requestWorkspace(pickedWS)
                    store.startNewSession()
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) { showNew = false }
                    close()
                } label: {
                    Text("开始")
                        .font(.system(.callout, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Capsule().fill(Palette.iconDeep))
                }
                .buttonStyle(RowPressStyle())
                .padding(.top, 4)

                Spacer().frame(height: 24 + Screen.bottom)
            }
            .padding(.horizontal, 16)
            .background(GlassSurface(radius: 26, strength: 1.15))
            .transition(.move(edge: .bottom))
        }
    }

    /// 面板里的卡片属于内容层，按规矩不上玻璃（玻璃只贴浮在内容上的控件）
    private var cardBG: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(.regularMaterial)
    }

    private func modelRow(_ title: String, sub: String, id: String) -> some View {
        Button {
            newModel = id
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(.callout))
                        .foregroundStyle(newModel == id ? Palette.blue : Palette.inkSoft)
                    Text(sub)
                        .font(.system(.caption))
                        .foregroundStyle(Palette.tagText)
                }
                Spacer()
                if newModel == id {
                    Image(systemName: "checkmark")
                        .font(.system(.footnote, weight: .bold))
                        .foregroundStyle(Palette.blue)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
    }

    private func expandRow(icon: String, title: String, value: String,
                           expanded: Binding<Bool>) -> some View {
        Button {
            withAnimation(.spring(response: 0.2, dampingFraction: 0.82)) { expanded.wrappedValue.toggle() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(.body))
                    .foregroundStyle(Palette.inkSoft)
                Text(title)
                    .font(.system(.callout))
                    .foregroundStyle(Palette.inkSoft)
                Spacer()
                Text(value)
                    .font(.system(.subheadline))
                    .foregroundStyle(Palette.dim)
                Image(systemName: "chevron.right")
                    .font(.system(.caption, weight: .semibold))
                    .foregroundStyle(Palette.chevron)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
    }

    private func optionLine(_ name: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if on {
                    Image(systemName: "checkmark")
                        .font(.system(.caption2, weight: .bold))
                        .foregroundStyle(Palette.blue)
                }
                Text(name)
                    .font(.system(.subheadline, weight: on ? .medium : .regular))
                    .foregroundStyle(on ? Palette.blue : Palette.inkSoft)
                Spacer()
            }
            .padding(.leading, 48)
            .padding(.trailing, 16)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
    }
}
