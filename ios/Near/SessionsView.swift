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
    @State private var showArchived = false
    @State private var deleteTarget: Session?
    @State private var actionError: String?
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
    /// 新会话面板选中的模型（`EngineModelEntry.id`，也就是 `provider/model`）。
    ///
    /// **空串 = 还没定**，面板一打开就跟着引擎清单的默认项补上（见 `newSessionSheet`
    /// 的 `onAppear`）。以前这里写死 `"flash"`，而清单是引擎给的 ——
    /// 两边对不上就一条都不高亮，看着像「没选」
    @State private var newModel = ""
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
        .ignoresSafeArea(.container)
        .alert("永久删除会话？", isPresented: Binding(
            get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }
        ), presenting: deleteTarget) { target in
            Button("取消", role: .cancel) {}
            Button("永久删除", role: .destructive) { change(target, .delete) }
        } message: { target in
            Text("将从引擎删除「\(target.name)」及其子代理记录。此操作无法撤销。")
        }
        .alert("会话操作失败", isPresented: Binding(
            get: { actionError != nil }, set: { if !$0 { actionError = nil } }
        )) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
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
        async let archive: Void = engine.refreshArchives()
        await engine.refreshSessions()
        await archive
        guard !Task.isCancelled else { return }
        let ids = visibleSessions.filter { showArchived || engine.archivedSessionIDs?.contains($0.sid) != true }
            .prefix(Self.collapsedCount).map(\.sid)
        await engine.refreshSummaries(ids: ids)
    }

    private var navBar: some View {
        ZStack {
            Text("会话")
                .font(VisualTheme.isStudio ? .studio() : .system(.body, weight: .semibold))
                .foregroundStyle(Palette.ink)

            HStack {
                Button {
                    close()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(VisualTheme.isStudio ? .studio() : .system(.callout, weight: .medium))
                        .foregroundStyle(Palette.dotGray)
                        .glassCircle(44)
                }
                .buttonStyle(GlassPressStyle())
                .accessibilityLabel("返回聊天")
                .padding(.leading, 14)

                Spacer()

                HStack(spacing: 2) {
                    Button {
                        withAnimation(Motion.spring(response: 0.16, dampingFraction: 0.86)) { showMenu.toggle() }
                    } label: {
                        Image(systemName: Icon.filter)
                            .font(VisualTheme.isStudio ? .studio() : .system(.callout, weight: .medium))
                            .foregroundStyle(Palette.inkSoft)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(RowPressStyle())
                    .accessibilityLabel("筛选会话")

                    Button {
                        withAnimation(Motion.spring(response: 0.34, dampingFraction: 0.88)) { showNew = true }
                    } label: {
                        Image(systemName: Icon.newChat)
                            .font(VisualTheme.isStudio ? .studio() : .system(.callout, weight: .medium))
                            .foregroundStyle(Palette.inkSoft)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(RowPressStyle())
                    .accessibilityLabel("新会话")
                }
                .padding(.horizontal, 3)
                .background(GlassSurface(radius: 22))
                .padding(.trailing, 14)
            }
        }
        // minHeight 而不是 height：大号字下顶栏那两行会被 56 挤扁
        .frame(minHeight: 56)
        .padding(.top, Screen.top + 6)
    }

    private var list: some View {
        // 本轮渲染的空态、列表和展开计数共用一次映射、搜索和排序。
        let matched = visibleSessions
        let archiveIDs = engine.archivedSessionIDs ?? []
        let sessions = matched.filter { !archiveIDs.contains($0.sid) }
        let archived = matched.filter { archiveIDs.contains($0.sid) }
        let rows = sessions.prefix(showAll ? sessions.count : Self.collapsedCount)
        return ScrollView(.vertical, showsIndicators: false) {
            // 用 Lazy：会话攒到几百个的时候，VStack 会把每一行连同 contextMenu
            // 的手势识别器一次性建出来，第一帧就要几百毫秒
            LazyVStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    Image(systemName: "folder")
                        .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                        .foregroundStyle(Palette.iconGray)
                    Text(store.currentWorkspace)
                        .font(VisualTheme.isStudio ? .studio() : .system(.callout))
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

                if let err = engine.archiveError { errorBanner(err) }
                if engine.archivedSessionIDs == nil && engine.archiveError == nil && engine.lastError == nil {
                    ProgressView("正在加载会话…").frame(maxWidth: .infinity).padding(.top, 48)
                } else if matched.isEmpty {
                    if engine.loading && engine.sessions.isEmpty {
                        ProgressView("正在加载会话…")
                            .frame(maxWidth: .infinity)
                            .padding(.top, 48)
                    } else if engine.lastError == nil || !engine.sessions.isEmpty {
                        let searching = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        VStack(spacing: 8) {
                            Image(systemName: searching ? "magnifyingglass" : "bubble.left.and.bubble.right")
                                .font(.title)
                                .foregroundStyle(Palette.dim)
                                .accessibilityHidden(true)
                            Text(searching ? "没有匹配的会话" : "还没有会话")
                                .font(VisualTheme.isStudio ? .studio() : .headline)
                                .foregroundStyle(Palette.ink)
                            Text(searching ? "试试其他关键词，或清空搜索。" : "轻点右上角的写作按钮开始对话。")
                                .font(VisualTheme.isStudio ? .studio() : .subheadline)
                                .foregroundStyle(Palette.dim)
                        }
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 48)
                        .accessibilityElement(children: .combine)
                    }
                } else {
                    ForEach(rows) { s in sessionRow(s, archived: false) }

                    if sessions.count > Self.collapsedCount {
                        Button {
                            Haptics.select()
                            withAnimation(Motion.spring(response: 0.24, dampingFraction: 0.86)) {
                                showAll.toggle()
                            }
                        } label: {
                            Text(showAll ? "收起" : "展开其余 \(sessions.count - Self.collapsedCount) 个")
                                .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                                .foregroundStyle(Palette.dim)
                                .padding(.horizontal, 22)
                                .padding(.vertical, 16)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(RowPressStyle())
                    }
                    if !archived.isEmpty {
                        Button {
                            showArchived.toggle()
                        } label: {
                            HStack {
                                Label("已归档（\(archived.count)）", systemImage: "archivebox")
                                Spacer()
                                Image(systemName: showArchived ? "chevron.up" : "chevron.down")
                            }
                            .font(VisualTheme.isStudio ? .studio() : .subheadline)
                            .foregroundStyle(Palette.inkSoft)
                            .padding(.horizontal, 22)
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(RowPressStyle())
                        if showArchived {
                            ForEach(archived) { s in sessionRow(s, archived: true) }
                        }
                    }
                }
            }
            .padding(.bottom, 190 + Screen.bottom)
        }
        .scrollDismissesKeyboard(VisualTheme.isStudio ? .automatic : .interactively)
    }

    private func sessionRow(_ s: Session, archived: Bool) -> some View {
        let current = s.sid == store.sessionId
        return HStack(spacing: 0) {
            Button {
                Haptics.select()
                // 点进去 = 钉住引擎那条会话 + 把历史拉回来。
                // 以前只写了 `store.sessionId = s.sid` 就完事，
                // 历史一个字都看不到 —— 那正是「前后端不搭」的根
                if let row = engine.sessions.first(where: { $0.id == s.sid }) {
                    store.openEngineSession(row)
                } else {
                    // 刷新时条目已被移除，不能只改 ID 而保留旧会话内容。
                    Task { await refreshList() }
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
                    if current {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.body).foregroundStyle(Palette.blue)
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(s.name)
                            .font(VisualTheme.isStudio ? .studio() : .system(.callout, weight: current ? .semibold : .regular))
                            .foregroundStyle(Palette.ink)
                            .lineLimit(1)
                        if !s.preview.isEmpty {
                            Text(s.preview)
                                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                                .foregroundStyle(Palette.dim)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    if s.pinned && !archived {
                        Image(systemName: Icon.pin)
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                            .foregroundStyle(Palette.blue.opacity(0.7))
                            .accessibilityLabel("已置顶")
                    }
                    Text(s.time)
                        .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
                        .foregroundStyle(Palette.faint)
                        .frame(minWidth: 44, alignment: .trailing)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 13)
                .frame(minHeight: 56)
                .background {
                    if current {
                        if VisualTheme.isStudio { StudioPanel(fill: StudioPalette.ocean, recessed: true) }
                        else { RoundedRectangle(cornerRadius: 14).fill(Palette.ink.opacity(0.06)) }
                    }
                }
                .padding(.leading, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(RowPressStyle())
            .accessibilityAddTraits(current ? .isSelected : [])
            .studioContext { sessionActions(s, archived: archived) }
            if engine.changingSessionID == s.sid {
                ProgressView().frame(width: 44, height: 44)
            } else {
                Menu { sessionActions(s, archived: archived) } label: {
                    Image(systemName: "ellipsis").foregroundStyle(Palette.dim)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("\(s.name)的会话操作")
            }
        }
        .padding(.trailing, 6)
        .disabled(engine.changingSessionID != nil)
    }

    @ViewBuilder
    private func sessionActions(_ s: Session, archived: Bool) -> some View {
        if !archived {
            Button { store.togglePin(s) } label: {
                Label(s.pinned ? "取消置顶" : "置顶", systemImage: s.pinned ? "pin.slash" : "pin")
            }
        }
        if engine.archivedSessionIDs != nil {
            Button { change(s, .archive(!archived)) } label: {
                Label(archived ? "取消归档" : "归档", systemImage: archived ? "tray.and.arrow.up" : "archivebox")
            }
        }
        Button(role: .destructive) { deleteTarget = s } label: {
            Label("删除", systemImage: "trash")
        }
    }

    @MainActor
    private func change(_ s: Session, _ change: EngineState.SessionChange) {
        Task { @MainActor in
            do {
                switch change {
                case .delete:
                    try await store.deleteSession(s)
                case .archive(let archived):
                    try await engine.changeSession(s.sid, .archive(archived))
                }
            } catch {
                guard !Task.isCancelled else { return }
                if store.showSessions { actionError = error.localizedDescription }
                else { store.approvalNotice = error.localizedDescription }
            }
        }
    }

    /// 列表拉不到时的提示条 + 重试
    private func errorBanner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
                .foregroundStyle(Palette.failSoft)

            Text(text)
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .foregroundStyle(Palette.inkSoft)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                Haptics.select()
                Task { @MainActor in await refreshList() }
            } label: {
                Text("重试")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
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
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 14, style: .continuous)
                .fill(Palette.cardSoft.opacity(0.9))
        )
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
    }

    /// 会话多了光靠翻找不着，给个搜索框。搜名字和预览都算
    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .accessibilityHidden(true)
                .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .medium))
                .foregroundStyle(Palette.placeholder)

            TextField("搜会话", text: $search)
                .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                .foregroundStyle(Palette.ink)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)

            if !search.isEmpty {
                Button {
                    search = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
                        .foregroundStyle(Palette.faint)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(RowPressStyle())
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, search.isEmpty ? 12 : 0)
        .frame(minHeight: 44)
        .background {
            if VisualTheme.isStudio {
                Palette.cardSoft.opacity(0.9)
            } else {
                GlassSurface(radius: 22, veil: 0.14)
            }
        }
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
            withAnimation(Motion.spring(response: 0.16, dampingFraction: 0.86)) { showMenu = false }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: checked ? "checkmark" : "square.dashed")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .bold))
                    .foregroundStyle(checked ? Palette.ink : .clear)
                    .frame(width: 16)
                Image(systemName: icon)
                    .font(VisualTheme.isStudio ? .studio() : .system(.body))
                    .foregroundStyle(Palette.inkSoft)
                Text(title)
                    .font(VisualTheme.isStudio ? .studio() : .system(.callout))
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
                    withAnimation(Motion.spring(response: 0.24, dampingFraction: 0.86)) { showNew = false }
                }

            VStack(spacing: 12) {
                NearPill()
                    .fill(Palette.knobOff)
                    .frame(width: 38, height: 5)
                    .padding(.top, 10)

                Text("新会话")
                    .font(VisualTheme.isStudio ? .studio() : .system(.callout, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                    .padding(.bottom, 2)

                VStack(spacing: 0) {
                    // **模型行按引擎的真清单画，不再写死两条。**
                    //
                    // 以前这里是硬编码的 "DeepSeek V4.1 Flash" / "DeepSeek V4"，
                    // `newModel` 只在 `643/649` 用来画选中态，`开始` 按钮压根没把它
                    // 传出去 —— **看着能选、选了没用**。跟权限档那一类同一个毛病。
                    //
                    // 现在：清单来自 `store.modelCatalog`（引擎 `session/modelCatalog`），
                    // 空就照实说；选中项跟着 `开始` 一起落到 `settings/update`
                    if store.modelCatalog.isEmpty {
                        HStack {
                            Text("引擎没给模型清单，这一项暂时选不了")
                                .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
                                .foregroundStyle(Palette.inkSoft)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                    } else {
                        ForEach(Array(store.modelCatalog.prefix(4).enumerated()),
                                id: \.element.id) { i, m in
                            if i > 0 {
                                Divider().overlay(Palette.hairline.opacity(0.12))
                                    .padding(.leading, 16)
                            }
                            modelRow(m.name,
                                     sub: m.description ?? (m.groupName.isEmpty
                                                            ? m.provider : m.groupName),
                                     entry: m)
                        }
                    }
                    Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
                    Button {
                        openSettings("model")
                    } label: {
                        HStack {
                            Text("自定义渠道")
                                .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                                .foregroundStyle(Palette.inkSoft)
                            Spacer()
                            Text("未配置")
                                .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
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
                                        .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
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
                                        .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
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
                    // **这一行以前是写死的「完全权限 + 勾」。**
                    //
                    // 问题有两个：① 它是个静态文字，不是选择器，看着像定死了；
                    // ② 它跟引擎的真值无关 —— 引擎的 `defaultPreset` 是「只读」时
                    // 这儿照样写「完全权限」。**假信息比空着更糟**。
                    //
                    // 现在读 `store.currentMode.shortName`（空会话页读的是引擎的
                    // `defaultPreset`，见 `refreshPermissionMode`），读到什么写什么；
                    // 读不到就照实说「档位未读到」，不冒充
                    HStack(spacing: 12) {
                        Image(systemName: "shield")
                            .font(VisualTheme.isStudio ? .studio() : .system(.body))
                            .foregroundStyle(Palette.inkSoft)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(store.currentMode.shortName)
                                .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                                .foregroundStyle(Palette.inkSoft)
                            Text("新会话的权限档 · 跟引擎默认走")
                                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                                .foregroundStyle(Palette.tagText)
                        }
                        Spacer()
                        Image(systemName: "checkmark")
                            .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .bold))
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
                    // **模型也得真的落下去。**
                    //
                    // 以前这一行不存在：`newModel` 只用来画选中态，选了等于没选
                    // （假选择器）。现在照聊天页那条路走 `selectModel` ——
                    // 它写的是 `settings/update("agent-default-model", {provider, model})`，
                    // 也就是「新会话默认用哪个模型」，跟这个面板的语义正好对上
                    let picked = store.modelCatalog.first { $0.id == newModel }
                    store.requestWorkspace(pickedWS)
                    store.startNewSession()
                    if let picked {
                        Task { @MainActor in await store.selectModel(picked) }
                    }
                    withAnimation(Motion.spring(response: 0.24, dampingFraction: 0.86)) { showNew = false }
                    close()
                } label: {
                    Text("开始")
                        .font(VisualTheme.isStudio ? .studio() : .system(.callout, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        // 固定 52 在超大字号下会裁掉「开始」两个字的下半截
                        .frame(minHeight: 52)
                        .background(NearPill().fill(Palette.iconDeep))
                }
                .buttonStyle(RowPressStyle())
                .padding(.top, 4)

                Spacer().frame(height: 24 + Screen.bottom)
            }
            .padding(.horizontal, 16)
            .background(GlassSurface(radius: 26, strength: 1.15))
            .transition(.move(edge: .bottom))
            // **选中项一打开就跟引擎清单对齐。**
            //
            // `newModel` 初值是空串，第一次打开面板时清单可能已经有了。
            // 不补这一句就一条都不高亮 —— 看着像「没选模型」，
            // 而主人一点「开始」又会用上个会话的默认模型
            .onAppear {
                guard newModel.isEmpty else { return }
                newModel = store.modelCatalog.first { $0.modelId == store.currentModelId
                                                       && $0.provider == store.currentProvider }?.id
                    ?? store.modelCatalog.first?.id ?? ""
            }
        }
    }

    /// 面板里的卡片属于内容层，按规矩不上玻璃（玻璃只贴浮在内容上的控件）
    @ViewBuilder
    private var cardBG: some View {
        NearCardBackground(radius: 18)
    }

    private func modelRow(_ title: String, sub: String, entry: EngineModelEntry) -> some View {
        let on = newModel == entry.id
        return Button {
            Haptics.select()
            newModel = entry.id
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                        .foregroundStyle(on ? Palette.blue : Palette.inkSoft)
                    Text(sub)
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                        .foregroundStyle(Palette.tagText)
                }
                Spacer()
                if on {
                    Image(systemName: "checkmark")
                        .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .bold))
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
            withAnimation(Motion.spring(response: 0.2, dampingFraction: 0.82)) { expanded.wrappedValue.toggle() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(VisualTheme.isStudio ? .studio() : .system(.body))
                    .foregroundStyle(Palette.inkSoft)
                Text(title)
                    .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                    .foregroundStyle(Palette.inkSoft)
                Spacer()
                Text(value)
                    .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                    .foregroundStyle(Palette.dim)
                Image(systemName: VisualTheme.isStudio ? "square" : "chevron.right")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .semibold))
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
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .bold))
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
