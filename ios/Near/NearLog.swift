import Foundation

// MARK: - 落盘日志（2026-12-19）
//
// 主人报「切后台再回来卡死」反复出现，而 iOS 的系统日志（Console / ips）
// 我们这边拿不到。所以在 App 自己的沙盒里留一份**可导出**的文件日志：
//   · 只记状态变化和失败（前后台切换 / 连接与重连 / HTTP 失败 / 引擎阶段 /
//     压缩 / 定时任务 / 后台任务），**不记聊天正文、不记 Key**
//   · 512 KB 封顶，超了留后一半（一次复现够用，不会把磁盘吃满）
//   · 设置 → 引擎 → 运行日志 → 导出，交给系统分享面板
//
// **写盘绝不占主线程**：`log` 只往内存环形缓冲里塞一行（一把锁），
// 落盘在一条串行队列上做 —— 追「主线程卡死」的时候，日志本身不能变成
// 新的卡点。
enum NearLog {

    private static let lock = NSLock()
    private static let maxBytes = 512 * 1024
    private static let fileName = "near-log.txt"
    /// 内存里最近几千行（导出没人等磁盘）
    private static var ring: [String] = []
    private static let ringLimit = 4000

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()

    private static let ioQueue = DispatchQueue(label: "near.log.io", qos: .utility)

    /// 日志文件路径（Application Support 下，覆盖安装不清、系统也不清）
    static var fileURL: URL? {
        guard let dir = try? FileManager.default.url(for: .applicationSupportDirectory,
                                                     in: .userDomainMask,
                                                     appropriateFor: nil,
                                                     create: true) else { return nil }
        return dir.appendingPathComponent(fileName)
    }

    /// 记一行。`tag` 短一点（scene / conn / http …），消息里别塞正文和密钥
    static func log(_ tag: String, _ message: String) {
        // DateFormatter 不是线程安全的 —— 时间串也在锁里格式化，
        // 不然两个线程一起 log 就可能撞出一个错的 / 花的行
        lock.lock()
        let line = stamp.string(from: Date()) + " [" + tag + "] " + message
        ring.append(line)
        if ring.count > ringLimit { ring.removeFirst(ring.count - ringLimit) }
        lock.unlock()
        // 落盘走串行队列，不占调用线程
        ioQueue.async { appendLineToDisk(line) }
    }

    private static func appendLineToDisk(_ line: String) {
        guard let url = fileURL else { return }
        guard let data = (line + "\n").data(using: .utf8) else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        guard let fh = try? FileHandle(forWritingTo: url) else { return }
        defer { try? fh.close() }
        _ = try? fh.seekToEnd()
        try? fh.write(contentsOf: data)
        // 太大就砍掉前半段（保留最近一半），不删文件本身
        if let size = try? fh.offset(), size > UInt64(maxBytes),
           let all = try? Data(contentsOf: url), all.count > maxBytes / 2 {
            let tail = all.suffix(maxBytes / 2)
            try? tail.write(to: url)
        }
    }

    /// 读最近若干行（导出用）：先看内存环，环空（冷启动）再看磁盘
    static func recent(_ maxLines: Int = 400) -> String {
        lock.lock()
        let mem = ring
        lock.unlock()
        if !mem.isEmpty {
            return mem.suffix(maxLines).joined(separator: "\n")
        }
        guard let url = fileURL,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    static func clear() {
        lock.lock()
        ring.removeAll()
        lock.unlock()
        ioQueue.async {
            if let url = fileURL { try? FileManager.default.removeItem(at: url) }
            #if os(iOS)
            NearTunnelTrace.clear()
            #endif
        }
    }

    /// 导出一份快照到临时目录，返回文件 URL（给系统分享面板用）
    static func exportSnapshot(header: String) -> URL? {
        let body = recent(800)
        var text = header + "\n\n===== near-log =====\n" + (body.isEmpty ? "（日志还是空的）" : body) + "\n"
        #if os(iOS)
        text += "\n===== NearTunnel · 按编号与 [vpn] 对照 =====\n" + NearTunnelTrace.snapshot() + "\n"
        #endif
        let stamp = Int(Date().timeIntervalSince1970)
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("near-log-\(stamp).txt")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }
}
