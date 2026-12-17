import Foundation

// MARK: - 清掉引擎留下的「profile 写锁」残留
//
// 真机报（2026-12-17）：
//   `引擎拒收：atomic-write: timed out waiting for the writer lock at
//    .../near-engine/guest/root/.dsh/profiles/web/package.json.lock`
// 这之后所有设置写入都失败 —— 引擎的 `dsh-config-editor` 每次改配置都要
// `withFileLock(profile/package.json)`，而锁文件是盘上的 ``<file>.lock``（`wx` 独占创建）。
//
// 为什么它会一直卡着：引擎的 `withFileLock` 只有在「锁里记的 pid 已经不存在」
// 才会接管旧锁（`holderExited` 判 `process.kill(pid, 0)` 抛 **ESRCH**）。
// iOS 沙盒里 `kill(pid, 0)` 对别的进程可能回 EPERM（不是 ESRCH）、
// 或者旧 pid 被另一个进程复用 —— 两种都会被当成「持有者还活着」→ 永远等。
//
// App 同一时刻只有一个引擎进程，所以「引擎没跑的时候」把 profiles/*/ 下的
// 锁文件删掉是安全的（没有任何写者会来 release 它）。
enum NearEngineLocks {

    /// 扫 `$DSH_HOME/profiles/*/` 删掉 `*.lock` 与 `*.lock.takeover-*` 认领文件。
    /// **只许在引擎没跑的时候调**（否则会删掉正在用的锁）
    /// - Returns: 删掉的文件个数
    @discardableResult
    static func clearAll(dshHome: String) -> Int {
        guard !dshHome.isEmpty else { return 0 }
        let fm = FileManager.default
        let profiles = URL(fileURLWithPath: dshHome).appendingPathComponent("profiles")
        guard let dirs = try? fm.contentsOfDirectory(atPath: profiles.path) else { return 0 }
        var n = 0
        for d in dirs {
            let dir = profiles.appendingPathComponent(d)
            guard let files = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for f in files where f.hasSuffix(".lock") || f.contains(".lock.takeover-") {
                if fm.fileExists(atPath: dir.appendingPathComponent(f).path) {
                    try? fm.removeItem(at: dir.appendingPathComponent(f))
                    n += 1
                }
            }
        }
        return n
    }

    /// 从引擎的报错文案里抠出锁路径并删掉它（`... writer lock at <path>`）。
    /// 返回 true = 真的删掉了一个锁文件
    @discardableResult
    static func clearLock(namedIn message: String) -> Bool {
        guard let r = message.range(of: "timed out waiting for the writer lock at ") else { return false }
        let p = String(message[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard p.hasSuffix(".lock") else { return false }
        let fm = FileManager.default
        var removed = false
        if fm.fileExists(atPath: p) {
            try? fm.removeItem(atPath: p)
            removed = true
        }
        // 认领文件（`<lock>.takeover-<hash>`）也顺手清掉，免得下轮还挡着
        let dir = (p as NSString).deletingLastPathComponent
        let base = (p as NSString).lastPathComponent
        if let files = try? fm.contentsOfDirectory(atPath: dir) {
            for f in files where f.hasPrefix(base + ".takeover-") {
                try? fm.removeItem(atPath: dir + "/" + f)
            }
        }
        return removed
    }
}
