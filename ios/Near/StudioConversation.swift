import SwiftUI

/// Each window addresses its own engine session. Only the main conversation uses the shared reducer.
struct StudioConversation: View {
    @ObservedObject var store: AppStore
    let id: String
    @State private var history: [ChatItem] = []
    @State private var draft = ""
    @State private var sending = false
    @State private var error = ""
    @State private var refresh = 0
    @Environment(\.scenePhase) private var phase
    private var current: Bool { store.sessionId == id }
    private var rows: [ChatItem] { current ? store.items : history }

    var body: some View {
        VStack(spacing: 3) {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(rows) { row in
                            switch row {
                            case .msg(let original):
                                let message = original.forDisplay
                                VStack(alignment: message.role == .me ? .trailing : .leading, spacing: 5) {
                                    if !message.images.isEmpty { MessagePictures(message: message) }
                                    ForEach(message.replyFiles) { file in ReplyFileCard(file: file) }
                                    if !message.text.isEmpty {
                                        ChatMessageText(text: message.text, role: message.role,
                                                        font: .studio(12, relativeTo: .callout))
                                            .textSelection(.enabled).padding(7)
                                            .background(StudioBubble(mine: message.role == .me))
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: message.role == .me ? .trailing : .leading)
                            case .tool(let tool):
                                DisclosureGroup(tool.text) {
                                    Text([tool.command, tool.result, tool.detail].filter { !$0.isEmpty }.joined(separator: "\n"))
                                        .textSelection(.enabled)
                                }
                            case .note(let note):
                                Text(note.text).font(.caption).foregroundStyle(StudioPalette.muted)
                            }
                        }
                        Color.clear.frame(height: 1).id("end")
                    }.padding(5)
                }
                .onAppear { reader.scrollTo("end") }
                .onChange(of: rows.count) { _ in reader.scrollTo("end") }
            }
            if !error.isEmpty { Text(error).foregroundStyle(StudioPalette.down) }
            HStack(spacing: 4) {
                TextField("消息", text: $draft).onSubmit(send).padding(5)
                    .background(StudioPanel(recessed: true)).disabled(sending)
                Button(sending ? "…" : "发送", action: send)
                    .disabled(sending || draft.isEmpty)
            }.padding(.trailing, 15)
        }.padding(4)
        .task(id: "\(phase == .active)-\(current)-\(refresh)") {
            guard phase == .active, !current, !id.isEmpty else { return }
            while !Task.isCancelled {
                do {
                    let page = try await EngineHistory.shared.load(sessionId: id, beforeSeq: nil, limit: 40)
                    try Task.checkCancellation()
                    history = page.items
                    if error == "读取失败，正在重试" { error = "" }
                } catch {
                    if !Task.isCancelled && self.error.isEmpty { self.error = "读取失败，正在重试" }
                }
                do { try await Task.sleep(nanoseconds: 6_000_000_000) } catch { return }
            }
        }
    }

    private func send() {
        guard !sending, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        error = ""
        if current {
            guard store.input.isEmpty, store.pendingImages.isEmpty else {
                error = "请先处理主聊天框的草稿"; return
            }
            store.input = draft
            draft = ""
            store.send()
            return
        }
        guard !id.isEmpty, let base = NearEngine.shared.baseUrl, let token = NearEngine.shared.token else {
            error = "引擎未连接"; return
        }
        sending = true
        let text = draft
        Task { @MainActor in
            defer { sending = false }
            do {
                let request: [String: Any] = ["kind": "user", "sessionId": id, "mode": "queue",
                    "requestId": UUID().uuidString, "content": EngineChatService.promptContent(text: text, images: [])]
                _ = try await EngineState.shared.httpClient.call(base: base, token: token,
                    endpoint: "session/prompt", args: ["request": request])
                draft = ""
                refresh += 1
            } catch { self.error = "发送结果未确认，请核对后再试" }
        }
    }
}
