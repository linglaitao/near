import Foundation

/// 会话存盘。一个会话一个 JSON 文件，扔在 Application Support 里。
///
/// 之前会话全在内存里，`items` 是个数组，App 一关就归零 —— 聊了一晚上
/// 第二天打开干干净净。这条不补，上面做什么都白搭。
///
/// 不上 SwiftData 是有意的：会话结构还在改，先按文件来最简单，将来要迁也有据可依。
final class SessionStore {

    static let shared = SessionStore()

    private let fm = FileManager.default
    private let queue = DispatchQueue(label: "near.sessions", qos: .utility)

    private var root: URL {
        let u = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("near-sessions", isDirectory: true)
        if !fm.fileExists(atPath: u.path) {
            try? fm.createDirectory(at: u, withIntermediateDirectories: true)
        }
        return u
    }

    private func url(for id: String) -> URL {
        root.appendingPathComponent("\(id).json")
    }

    // MARK: 写

    /// 对话有变化就落一次盘。异步写，不卡界面
    func save(_ session: StoredSession) {
        let target = url(for: session.id)
        // 别用 weak self：这个闭包里压根没用 self，捕获它只是为了自己先死就跳过写入，
        // 而 SessionStore 是单例，那层保护没意义，编译器还会念
        queue.async {
            let enc = JSONEncoder()
            enc.outputFormatting = [.withoutEscapingSlashes]
            enc.dateEncodingStrategy = .iso8601
            guard let data = try? enc.encode(session) else { return }
            try? data.write(to: target, options: .atomic)
        }
    }

    func delete(_ id: String) {
        let target = url(for: id)
        queue.async { try? self.fm.removeItem(at: target) }
    }

    /// 置顶 / 取消置顶。活动时间不动 —— 置顶是个标记，不算聊过一轮
    func setPinned(_ id: String, _ pinned: Bool) {
        guard var s = load(id), s.pinned != pinned else { return }
        s.pinned = pinned
        save(s)
    }

    // MARK: 读

    /// 全部会话，按最后活动时间倒序，置顶的排最前
    func all() -> [StoredSession] {
        guard let list = try? fm.contentsOfDirectory(at: root,
                                                    includingPropertiesForKeys: nil) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601

        var out: [StoredSession] = []
        for u in list where u.pathExtension == "json" {
            guard let data = try? Data(contentsOf: u),
                  let s = try? dec.decode(StoredSession.self, from: data) else { continue }
            out.append(s)
        }
        out.sort { a, b in
            if a.pinned != b.pinned { return a.pinned }
            return a.updatedAt > b.updatedAt
        }
        return out
    }

    func load(_ id: String) -> StoredSession? {
        let u = url(for: id)
        guard let data = try? Data(contentsOf: u) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(StoredSession.self, from: data)
    }

    var count: Int {
        (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "json" }.count ?? 0
    }
}
