import SwiftUI

struct TaskAlertBadge: View {
    @ObservedObject private var desk = TaskDesk.shared
    var body: some View {
        if desk.unread > 0 {
            Text(String(desk.unread)).font(.studio()).foregroundStyle(Color.white)
                .padding(3).background(StudioPalette.down)
                .accessibilityLabel("未读任务提醒 " + String(desk.unread))
        }
    }
}

struct TaskDeskView: View {
    @ObservedObject var store: AppStore
    let hasAttachments: Bool
    let close: () -> Void
    @ObservedObject private var desk = TaskDesk.shared
    @State private var next = ""
    @State private var keyword = ""
    @State private var brief = ""
    @State private var role = "审查"
    @State private var note = ""
    @State private var notice = ""
    @State private var confirm = false
    private let roles = ["开发", "审查", "测试", "研究", "设计", "长期任务"]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("睡醒验收")
                Spacer()
                Button("刷新") { Task { await desk.refreshAll() } }
            }
            Text("仅跟踪已选会话。前台检查，回到应用时补读历史。")
            if !desk.warning.isEmpty { Text(desk.warning).foregroundStyle(Color.red) }
            if !notice.isEmpty { Text(notice) }
            if store.sessionId.isEmpty {
                Text("发送第一条消息后即可跟踪本会话。")
            } else {
                TextField("断点、文件和下一步", text: $next, axis: .vertical)
                TextField("提醒关键词（选填）", text: $keyword)
                Button("保存当前会话断点并跟踪") {
                    desk.track(store.sessionId, next: next, keyword: keyword)
                }
                if desk.bookmarks.contains(where: { $0.id == store.sessionId }) { delegation }
            }
            ForEach(desk.bookmarks) { item in card(item) }
            if !desk.lessons.isEmpty { Text("本机经验库") }
            ForEach(desk.lessons) { lesson in
                Text(lesson.title + " · " + lesson.body)
                HStack {
                    Button("放入草稿") { draft(lesson.body) }
                    if lesson.title == "技能步骤" {
                        ShareLink(item: lesson.markdown) { Text("分享技能文本") }
                    }
                    Button("删除经验") { desk.forget(lesson.id) }
                }
            }
        }
        .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
        .foregroundStyle(VisualTheme.isStudio ? StudioPalette.ink : Palette.ink)
        .buttonStyle(DeskActionStyle())
        .textFieldStyle(.plain)
        .padding(9)
        .background { if VisualTheme.isStudio { StudioPanel(recessed: true) } }
        .task(id: store.sessionId) {
            note = ""
            brief = ""
            let item = desk.bookmarks.first { $0.id == store.sessionId }
            next = item?.next ?? ""
            keyword = item?.keyword ?? ""
            await desk.refreshAll()
        }
    }

    private var delegation: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(roles, id: \.self) { name in
                        Button((role == name ? "✓ " : "") + name) { role = name }
                    }
                }
            }
            TextField("只发给分身的任务说明", text: $brief, axis: .vertical)
            Button(desk.dispatching ? "派发中…" : "派给\(role)分身") { confirm = true }
                .disabled(desk.dispatching || brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .confirmationDialog("新会话使用同一工作区和引擎默认权限，可能产生费用。", isPresented: $confirm, titleVisibility: .visible) {
                    Button("确认新建并发送") {
                        let parent = store.sessionId, selected = role, text = brief
                        Task { await desk.delegate(parent: parent, role: selected, brief: text) }
                    }
                    Button("取消", role: .cancel) {}
                }
        }
    }

    @MainActor
    private func card(_ item: TaskDesk.Bookmark) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Divider()
            Text(item.role + " · " + String(item.id.prefix(12)))
            if let parent = item.parent {
                Button("返回主会话 " + String(parent.prefix(12))) { restore(parent) }
                    .disabled(parent == store.sessionId)
            }
            if !item.next.isEmpty { Text(item.next) }
            if !item.alert.isEmpty {
                Button(item.alert + " · 已读") { desk.acknowledge(item.id) }
            }
            if let report = desk.reports[item.id] {
                Text(report.summary)
                if !report.latestTool.isEmpty { Text("最近工具 " + report.latestTool) }
                ForEach(report.proofs, id: \.stage) { proof in
                    Text([proof.stage, proof.revision, proof.device ?? "", proof.artifact].joined(separator: " "))
                }
                if !report.answer.isEmpty {
                    Text(report.answer).lineLimit(6).textSelection(.enabled)
                    if item.parent == store.sessionId && report.outcome == "completed" {
                        Button("把分身结论带回主会话草稿") {
                            draft("以下为\(item.role)分身的意见，请核对后整合。\n" + report.answer)
                        }
                    }
                }
                if item.id == store.sessionId && (report.accepted || !report.problem.isEmpty) {
                    Button("从本轮结果提取草稿") {
                        note = String(report.answer.prefix(1200))
                    }.disabled(!note.isEmpty || report.answer.isEmpty)
                    TextField(report.accepted ? "可复用的步骤" : "原因和修法", text: $note, axis: .vertical)
                    Button("保存到本机经验库") {
                        desk.remember(item.id, note: note)
                        note = ""
                    }.disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else { Text("未读到历史，请检查引擎后刷新") }
            HStack {
                Button(item.id == store.sessionId ? "续做草稿" : "恢复会话") {
                    if item.id == store.sessionId {
                        draft("先核对已有进度和证据，跳过已完成的操作。下一步：" + item.next)
                    } else { restore(item.id) }
                }
                Button("取消跟踪") { desk.remove(item.id) }
            }
        }
    }

    private func draft(_ text: String) {
        guard store.input.isEmpty else { notice = "请先处理现有草稿"; return }
        store.input = text
        close()
    }

    private func restore(_ id: String) {
        guard !store.busy, store.input.isEmpty, !hasAttachments, store.pendingImages.isEmpty else {
            notice = "请先处理当前任务和草稿"; return
        }
        let current = store.sessionId
        Task { @MainActor in
            await EngineState.shared.refreshSessions(force: true)
            guard current == store.sessionId, !store.busy, store.input.isEmpty, store.pendingImages.isEmpty,
                  EngineState.shared.lastError == nil,
                  let row = EngineState.shared.sessions.first(where: { $0.id == id }) else {
                notice = "无法安全切换，请检查会话列表"; return
            }
            store.openEngineSession(row)
            close()
        }
    }
}

private struct DeskActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.padding(7).background {
            if VisualTheme.isStudio {
                StudioPanel(fill: StudioPalette.ocean, recessed: configuration.isPressed)
            } else { Palette.cardSoft }
        }.opacity(configuration.isPressed ? 0.7 : 1)
    }
}
