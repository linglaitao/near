import SwiftUI
import Foundation

struct WorkbenchTerminal: View {
    let owner: String
    @StateObject private var terminal = UserTerminal()
    @State private var input = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if owner.isEmpty {
                Text("请先在会话中发送一条消息。")
            } else if !terminal.running {
                Text("这是独立的用户终端，命令直接在引擎中运行，不经过会话的审批。离开此页会关闭终端。")
                    .font(.footnote)
                Button("启动终端") { terminal.start(owner) }.buttonStyle(.bordered)
            }
            Text(terminal.status).font(.caption)
            ScrollViewReader { proxy in
                ScrollView([.horizontal, .vertical]) {
                    VStack(alignment: .leading) {
                        Text(terminal.output).font(.system(.caption, design: .monospaced))
                            .fixedSize().textSelection(.enabled)
                        Color.clear.frame(width: 1, height: 1).id("tail")
                    }
                    .padding(10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.black).foregroundStyle(.white)
                .onChange(of: terminal.output) { _ in proxy.scrollTo("tail", anchor: .bottomLeading) }
            }
            HStack {
                TextField("输入命令", text: $input)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .textFieldStyle(.roundedBorder).onSubmit { submit() }
                Button("发送") { submit() }
                Button("中断") { terminal.write("\u{3}") }
            }.disabled(!terminal.ready)
        }
        .padding()
        .navigationTitle("终端")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { terminal.stop() }
    }

    private func submit() {
        guard terminal.ready else { return }
        terminal.write(input + "\r")
        input = ""
    }
}

@MainActor
private final class UserTerminal: ObservableObject {
    @Published var output = ""
    @Published var status = ""
    @Published var running = false
    @Published var ready = false
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var sequence = 0
    private var writable = false
    private var waiting = false

    func start(_ owner: String) {
        guard !running else { return }
        running = true
        output = ""
        status = "正在连接…"
        sequence = 0
        waiting = false
        writable = false
        let id = UUID().uuidString
        reader = Task { @MainActor in
            let service = EngineChatService.shared
            do {
                let ws = try await service.openUserTerminal(owner: owner, id: id)
                socket = ws
                try Task.checkCancellation()
                try await send(["type": "open", "streamId": "terminal", "endpoint": "terminal/attach",
                                "payload": ["args": ["agentId": owner, "id": id]]], on: ws)
                while !Task.isCancelled {
                    let data: Data
                    switch try await ws.receive() {
                    case .string(let value): data = Data(value.utf8)
                    case .data(let value): data = value
                    @unknown default: throw URLError(.cannotParseResponse)
                    }
                    guard let frame = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        throw URLError(.cannotParseResponse)
                    }
                    if frame["type"] as? String == "end" { status = "终端已退出"; break }
                    if let error = frame["error"] as? [String: Any] {
                        status = error["message"] as? String ?? "引擎未提供终端"
                        break
                    }
                    guard let value = frame["value"] as? [String: Any] else { continue }
                    receive(value)
                }
            } catch {
                if !Task.isCancelled { status = "终端连接失败，" + error.localizedDescription }
            }
            ready = false
            socket?.cancel(with: .goingAway, reason: nil)
            socket = nil
            let cleanup = Task { try await service.closeUserTerminal(owner: owner, id: id) }
            do { try await cleanup.value }
            catch { status += " · 未确认终端关闭" }
            running = false
            reader = nil
        }
    }

    func stop() {
        ready = false
        reader?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
    }

    private func receive(_ value: [String: Any]) {
        if let flag = value["writable"] as? Bool {
            writable = flag
            status = flag ? "已连接" : "只读"
        }
        if let info = value["info"] as? [String: Any], let state = info["state"] as? String, state != "running" {
            writable = false
            status = info["error"] as? String ?? "进程已结束"
        }
        if value["type"] as? String == "ack" {
            waiting = false
            if let refusal = value["refusal"] as? String { status = "输入被拒绝，" + refusal }
        }
        ready = writable && !waiting
        guard let chunk = (value["screen"] ?? value["data"]) as? String else { return }
        let plain = chunk.replacingOccurrences(of: #"\x1B\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        output = String((output + plain).suffix(48000))
    }

    func write(_ text: String) {
        guard ready, let ws = socket else { return }
        ready = false
        waiting = true
        sequence += 1
        let item: [String: Any] = ["type": "write", "sequence": sequence, "data": text]
        Task { @MainActor in
            do {
                try await send(["type": "item", "streamId": "terminal", "value": item], on: ws)
            } catch {
                status = "发送结果未知，已断开"
                ws.cancel(with: .goingAway, reason: nil)
            }
        }
    }

    private func send(_ frame: [String: Any], on ws: URLSessionWebSocketTask) async throws {
        let data = try JSONSerialization.data(withJSONObject: frame)
        try await ws.send(.string(String(decoding: data, as: UTF8.self)))
    }
}
