import SwiftUI

@MainActor
final class TaskDesk: ObservableObject {
    static let shared = TaskDesk()

    struct Bookmark: Codable, Identifiable {
        let id: String
        let parent: String?
        let role: String
        var next: String
        var keyword: String
        var cursor = -1
        var alert = ""
        var key = UUID()
    }

    struct Lesson: Codable, Identifiable {
        let id: UUID
        let source: String
        let title: String
        let body: String

        var markdown: String {
            let name = "near-" + id.uuidString.lowercased()
            return "---\nname: " + name + "\ndescription: 复用已验收任务的操作步骤，使用前确认适用范围。\n---\n\n# 操作步骤\n\n" + body
        }
    }

    private struct Archive: Codable {
        var bookmarks: [Bookmark] = []
        var lessons: [Lesson] = []
    }

    private let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("NearTaskDesk-v1.json")
    @Published private var archive = Archive()
    @Published private(set) var reports: [String: TaskReport] = [:]
    @Published private(set) var warning = ""
    @Published private(set) var dispatching = false
    private var reading = Set<UUID>()
    private var writable = true
    var bookmarks: [Bookmark] { archive.bookmarks }
    var lessons: [Lesson] { archive.lessons }
    var unread: Int { bookmarks.filter { !$0.alert.isEmpty }.count }

    private init() {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do { archive = try JSONDecoder().decode(Archive.self, from: Data(contentsOf: file)) }
        catch {
            writable = false
            warning = "任务记录无法读取，已保留原文件。解锁后重启再试。"
        }
    }

    @discardableResult
    private func save(_ value: Archive) -> Bool {
        guard writable else { return false }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(value).write(to: file, options: [.atomic, .completeFileProtection])
            archive = value
            warning = ""
            return true
        } catch { warning = "任务记录未保存，请检查可用空间和设备锁定状态"; return false }
    }

    func track(_ id: String, next: String, keyword: String) {
        guard !id.isEmpty else { return }
        var copy = archive
        if let i = copy.bookmarks.firstIndex(where: { $0.id == id }) {
            copy.bookmarks[i].next = String(next.prefix(1200))
            copy.bookmarks[i].keyword = String(keyword.prefix(80))
            copy.bookmarks[i].key = UUID()
        } else {
            copy.bookmarks.insert(Bookmark(id: id, parent: nil, role: "主任务",
                next: String(next.prefix(1200)), keyword: String(keyword.prefix(80))), at: 0)
        }
        if save(copy) {
            reports[id] = nil
            Task { await refresh(id) }
        }
    }

    func remove(_ id: String) {
        var copy = archive
        copy.bookmarks.removeAll { $0.id == id }
        if save(copy) { reports[id] = nil }
    }

    func acknowledge(_ id: String) {
        var copy = archive
        guard let i = copy.bookmarks.firstIndex(where: { $0.id == id }) else { return }
        copy.bookmarks[i].alert = ""
        save(copy)
    }

    func remember(_ id: String, note: String) {
        guard let report = reports[id], !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let title: String
        if report.accepted { title = "技能步骤" }
        else if !report.problem.isEmpty { title = "失败复盘" }
        else { return }
        let stages = report.proofs.enumerated().map { index, proof in
            "\(index + 1). \(proof.stage) · 核对 \(proof.artifact)"
        }.joined(separator: "\n")
        let body = report.accepted
            ? note + "\n\n## 验证步骤\n\n" + stages
            : report.problem + "\n原因和修法：" + note
        var copy = archive
        copy.lessons.insert(Lesson(id: UUID(), source: id, title: title, body: String(body.prefix(2000))), at: 0)
        save(copy)
    }

    func forget(_ id: UUID) {
        var copy = archive
        copy.lessons.removeAll { $0.id == id }
        save(copy)
    }

    func refreshAll() async {
        for item in bookmarks {
            guard !Task.isCancelled else { return }
            await refresh(item.id)
        }
    }

    func refresh(_ id: String) async {
        // 编辑会生成新 key。旧请求仍在读时，新版本也应能刷新。
        guard let item = bookmarks.first(where: { $0.id == id }), reading.insert(item.key).inserted else { return }
        defer { reading.remove(item.key) }
        do {
            var events: [EngineSessionEvent] = []
            var before: Int?
            for _ in 0..<6 {
                let page = try await EngineHistory.shared.load(sessionId: id, beforeSeq: before, limit: 50)
                try Task.checkCancellation()
                guard bookmarks.contains(where: { $0.key == item.key }) else { return }
                events += page.records.compactMap { EngineSessionEvent(record: $0) }
                if before == nil, reports[id]?.sequence == item.cursor,
                   events.compactMap(\.seq).max() == item.cursor { return }
                guard page.hasMore, let oldest = page.oldestSeq, oldest < (before ?? Int.max) else { break }
                if events.contains(where: { $0.type == "turn/start" }) && (item.cursor < 0 || oldest <= item.cursor) { break }
                before = oldest
            }
            guard let i = bookmarks.firstIndex(where: { $0.key == item.key }) else { return }
            var report = TaskReport()
            for event in events.sorted(by: { ($0.seq ?? -1) < ($1.seq ?? -1) }) {
                report.consume(event, keyword: item.keyword)
            }
            guard report.sequence >= 0, report.sequence >= item.cursor else { reports[id] = nil; return }
            reports[id] = report
            guard report.sequence > item.cursor else { return }
            var copy = archive
            var triggers: [String] = []
            if item.cursor >= 0 {
                if (report.failureSequence ?? -1) > item.cursor { triggers.append("任务失败") }
                if (report.buildSequence ?? -1) > item.cursor { triggers.append("编译结果到达") }
                if (report.matchSequence ?? -1) > item.cursor { triggers.append("指定消息到达") }
            }
            if !triggers.isEmpty {
                // 等历史回包时可能已标为已读。只合并当前仍未读的提醒。
                let prior = copy.bookmarks[i].alert.components(separatedBy: " · ").filter { !$0.isEmpty }
                copy.bookmarks[i].alert = (prior + triggers.filter { !prior.contains($0) }).joined(separator: " · ")
            }
            copy.bookmarks[i].cursor = report.sequence
            save(copy)
        } catch {
            if !Task.isCancelled, bookmarks.contains(where: { $0.key == item.key }) {
                reports[id] = nil
            }
        }
    }

    // Create a separate engine session. Never rebind or silently retry the parent's prompt.
    @MainActor
    func delegate(parent: String, role: String, brief: String) async {
        guard !dispatching, writable, !brief.isEmpty, brief.count <= 1200, bookmarks.contains(where: { $0.id == parent }),
              let base = NearEngine.shared.baseUrl, let token = NearEngine.shared.token else {
            warning = "请先跟踪当前会话，检查引擎和任务说明（最多 1200 字）"; return
        }
        dispatching = true
        defer { dispatching = false }
        await EngineSettings.shared.prepareDefaultModelForNewSession()
        let client = EngineState.shared.httpClient
        do {
            let creation = try await client.call(base: base, token: token, endpoint: "session/create",
                args: ["request": ["cwd": NearEngine.shared.workspacePath]])
            guard let obj = creation.value as? [String: Any], let id = obj["sessionId"] as? String,
                  !id.isEmpty, id != parent, !bookmarks.contains(where: { $0.id == id }) else {
                warning = "分身会话未确认，未发任务"; return
            }
            var copy = archive
            copy.bookmarks.insert(Bookmark(id: id, parent: parent, role: role, next: String(brief.prefix(1200)), keyword: "", cursor: 0), at: 0)
            guard save(copy) else { return }
            let prompt = "你的职责是\(role)。只处理下列范围，返回结论、证据和未解决问题，涉及修改先征得确认。\n" + brief
            let request: [String: Any] = ["kind": "user", "sessionId": id, "mode": "queue",
                "requestId": UUID().uuidString, "content": EngineChatService.promptContent(text: prompt, images: [])]
            _ = try await client.call(base: base, token: token, endpoint: "session/prompt", args: ["request": request])
            await refresh(id)
        } catch { warning = "派发结果未确认，请先核对会话，避免重复派发" }
    }
}
