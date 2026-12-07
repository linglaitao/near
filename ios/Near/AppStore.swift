import SwiftUI
import Combine

/// 给 WebView 下的一条指令。每次带新 id，保证「同一句也会再发一次」
struct CharacterCommand: Equatable {
    var id = UUID()
    var js: String

    static func emotion(_ tag: String) -> CharacterCommand {
        CharacterCommand(js: "dshNear.emotion('\(tag)')")
    }
    static func state(_ key: String) -> CharacterCommand {
        CharacterCommand(js: "dshNear.state('\(key)')")
    }
    static func expression(_ name: String?) -> CharacterCommand {
        if let name = name {
            return CharacterCommand(js: "dshNear.expression('\(name)')")
        }
        return CharacterCommand(js: "dshNear.expression(null)")
    }
    static func motion(_ name: String) -> CharacterCommand {
        CharacterCommand(js: "dshNear.motion('\(name)')")
    }
    static func config(_ s: CharacterSettings) -> CharacterCommand {
        let parts = s.hideNose ? "['Part10','Part46']" : "[]"
        let js = """
        dshNear.setConfig({scale:\(Int(s.scale)),offsetY:\(Int(s.offsetY)),opacity:\(Int(s.opacity)),followFinger:\(s.followFinger),idleAnim:\(s.idleAnim),hideParts:\(parts)});
        """
        return CharacterCommand(js: js)
    }
}

final class AppStore: ObservableObject {
    // MARK: 导航
    @Published var tab: AppTab = .chat
    @Published var faceMode: Bool = false          // true = 小形态（圆脸）
    @Published var showSessions: Bool = false

    // MARK: 聊天
    @Published var items: [ChatItem] = []
    @Published var input: String = ""
    @Published var busy: Bool = false
    @Published var stateKey: String = "idle"
    @Published var stateText: String = "在呢"
    @Published var backgroundTasks: Int = 0
    @Published var elapsed: Int = 0
    @Published var isEmptySession: Bool = true

    // MARK: 角色
    @Published var role: CharacterSettings = .default {
        didSet { persistRole() }
    }
    @Published var characterReady: Bool = false
    @Published var characterError: String? = nil
    @Published var command: CharacterCommand? = nil

    // MARK: 会话 / 设置
    @Published var sessions: [Session] = Session.samples
    @Published var currentMode: AgentMode = AgentMode.all[6]
    @Published var workspaces: [Workspace] = Workspace.samples
    @Published var currentWorkspace: String = "默认工作区"
    @Published var modelTitle: String = "DeepSeek-V4.1-Flash"

    // 通用设置值（摆设页用，存了就行）
    @Published var toggles: [String: Bool] = [:]
    @Published var picks: [String: Int] = [:]
    @Published var numbers: [String: Double] = [:]
    @Published var texts: [String: String] = [:]

    private var history: [[String: String]] = []
    private var streamTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?

    private let roleKey = "near.role.settings"

    init() {
        loadRole()
        faceMode = !role.fullBody
        loadDemo()
    }

    // MARK: - 演示会话（第一次打开就有内容可看，UI 不至于空着）

    private func loadDemo() {
        guard UserDefaults.standard.bool(forKey: "near.demo.seeded") == false else { return }
        UserDefaults.standard.set(true, forKey: "near.demo.seeded")
        items = [
            .tool(ToolLine(text: "读了 4 个文件", style: .done)),
            .tool(ToolLine(text: "解析仓库文件清单", style: .failed)),
            .msg(ChatMessage(role: .her, text: "主人，那三个页面都排好了。先看聊天这屏。")),
            .msg(ChatMessage(role: .me, text: "先用浅色那种")),
            .msg(ChatMessage(role: .her, text: "好，照着鱼袋这套来，白底、卡片、工具一行一条。"))
        ]
        isEmptySession = false
    }

    func startNewSession() {
        items = []
        history = []
        isEmptySession = true
        stateKey = "idle"
        stateText = "在呢"
        showSessions = false
        pump(.state("idle"))
    }

    // MARK: - 发送

    func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy else { return }
        input = ""
        isEmptySession = false
        items.append(.msg(ChatMessage(role: .me, text: text)))
        history.append(["role": "user", "content": text])

        busy = true
        elapsed = 0
        startTimer()
        setState("incoming")
        pump(.state("incoming"))

        guard ChatService.shared.isConfigured else {
            // 没 key：老实说，不装成能聊
            let notice = ChatMessage(role: .her, text: "还没配 Key 呢，主人。把 Info.plist 里的 DSKey 填上我就能真说话了。")
            items.append(.msg(notice))
            finish(busy: false, state: "fail")
            return
        }

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard busy else { return }
            setState("thinking")
            pump(.state("thinking"))

            var placeholder = ChatMessage(role: .her, text: "")
            items.append(.msg(placeholder))
            setState("writing")
            pump(.state("writing"))

            var collected = ""
            var firstToken = true
            do {
                let stream = ChatService.shared.stream(history: history)
                for try await chunk in stream {
                    if firstToken {
                        firstToken = false
                        pump(CharacterCommand(js: "dshNear.word()"))
                    }
                    collected += chunk
                    placeholder.text = collected
                    replace(placeholder)
                }
            } catch {
                let msg = (error as? ChatService.ChatError)?.errorDescription ?? error.localizedDescription
                placeholder.text = collected.isEmpty ? "断了：\(msg)" : collected
                replace(placeholder)
                finish(busy: false, state: "fail")
                return
            }

            // 末尾的情绪词剥出来给角色，气泡里不显示
            let moods = ["happy", "shy", "annoyed", "love", "sad", "sleepy", "thinking", "surprised"]
            var shown = collected
            let lines = collected.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            if let last = lines.last?.lowercased(), moods.contains(last) {
                shown = collected.replacingOccurrences(
                    of: "\n?\\s*[a-zA-Z]+\\s*$",
                    with: "",
                    options: .regularExpression
                ).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            placeholder.text = shown
            replace(placeholder)
            if !shown.isEmpty {
                history.append(["role": "assistant", "content": shown])
            }

            finish(busy: false, state: "success")

            if let last = lines.last?.lowercased(), moods.contains(last) {
                try? await Task.sleep(nanoseconds: 60_000_000)
                pump(.emotion(last))
            }
        }
    }

    func cancel() {
        streamTask?.cancel()
        streamTask = nil
        tickTask?.cancel()
        tickTask = nil
        busy = false
        setState("idle")
        pump(.state("idle"))
    }

    private func replace(_ msg: ChatMessage) {
        if let idx = items.firstIndex(where: {
            if case .msg(let m) = $0 { return m.id == msg.id }
            return false
        }) {
            items[idx] = .msg(msg)
        }
    }

    private func finish(busy flag: Bool, state: String) {
        busy = flag
        tickTask?.cancel()
        tickTask = nil
        setState(state)
        pump(.state(state))
    }

    private func startTimer() {
        tickTask?.cancel()
        tickTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { break }
                elapsed += 1
            }
        }
    }

    private func setState(_ key: String) {
        stateKey = key
        switch key {
        case "idle": stateText = "在呢"
        case "thinking": stateText = "正在想…"
        case "writing": stateText = "写着呢…"
        case "success": stateText = "办好了"
        case "fail": stateText = "没弄成"
        case "incoming": stateText = "来消息了"
        case "idleLong": stateText = "睡着了…"
        default: stateText = "在呢"
        }
        if key == "idle" || key == "success" || key == "fail" {
            elapsed = 0
        }
    }

    /// 往角色那头发一条指令
    func pump(_ cmd: CharacterCommand) {
        command = cmd
    }

    // MARK: - 角色

    func pushRoleConfig() {
        pump(.config(role))
    }

    func switchCharacter(_ id: CharacterID) {
        guard role.character != id else { return }
        role.character = id
        characterReady = false
        pump(.config(role))
    }

    func toggleFaceMode() {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            faceMode.toggle()
        }
        // 记住上次：设置页的「默认形态」跟这里同步
        role.fullBody = !faceMode
    }

    /// 设置页选「圆圈 / 全身」时走这里，两个状态永远一致
    func setFullBody(_ v: Bool) {
        role.fullBody = v
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            faceMode = !v
        }
    }

    private func loadRole() {
        guard let data = UserDefaults.standard.data(forKey: roleKey),
              let decoded = try? JSONDecoder().decode(CharacterSettings.self, from: data) else {
            role = .default
            return
        }
        role = decoded
    }

    private func persistRole() {
        guard let data = try? JSONEncoder().encode(role) else { return }
        UserDefaults.standard.set(data, forKey: roleKey)
    }

    // MARK: - 设置值（摆设页）

    func binding(toggle key: String, fallback: Bool) -> Binding<Bool> {
        Binding(
            get: { [weak self] in self?.toggles[key] ?? fallback },
            set: { [weak self] v in self?.toggles[key] = v }
        )
    }

    func binding(pick key: String, fallback: Int) -> Binding<Int> {
        Binding(
            get: { [weak self] in self?.picks[key] ?? fallback },
            set: { [weak self] v in self?.picks[key] = v }
        )
    }
}
