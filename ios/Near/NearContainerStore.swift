import Foundation

// MARK: - 从 lsd 的 CSStore（magic `bdsl`）里读「bundle id ↔ 容器路径」
//
// 2026-12-17 主人实测（iOS 27.2.1）：
//   `container_list` 回 `containermanager 0 App / 0 扩展 / 0 daemon；
//    LaunchServices allInstalledApplications 回了个空数组`
// —— 两条注册式路线都被系统掐了。剩下两条：fsgetpath inode 全盘扫（慢），
// 以及**解析 lsd 的数据库**（快）。
//
// lsd 把 LaunchServices 的数据库放在
//   `/private/var/mobile/Containers/Data/InternalDaemon/<uuid>/Library/Caches/com.apple.LaunchServices-*.csstore`
// 这是个 CSStore2 文件（开头 4 字节 `bdsl`）。里面的 Bundle 记录是定长结构，
// 按 iOS 版本不同长度/字段偏移不同；每条记录里 bundle id 和 container path
// 都是**字符串引用**（`id << 2`，低位是标记位），字符串在 `[u32 id][u32 len][utf8][NUL]` 里。
//
// 这里只做一件事：**把 store 里「bundle id → data container 路径」的对应关系读出来**。
// 不读 App 名（那要处理本地化/inline 短串，收益小、风险大）。
//
// 不抄 WQManager 的代码（GPL），按同样的公开格式事实自己写一份有界的解析器：
//   · 文件上限 64 MB，记录上限 100000 条，字符串上限 20 万条
//   · 只认「长得像 bundle id」和「长得像 data container 路径」的字符串
//   · 任何一步不合预期就整份放弃，回一句话说明 —— 不猜

enum NearContainerStore {

    /// 库文件大小夹取
    private static let minBytes = 0x1000
    private static let maxBytes = 64 * 1024 * 1024

    /// 一个 ios 版本上 Bundle 记录的布局（长度 + 字段偏移）
    private struct Layout {
        let label: String
        let bundleSize: UInt32
        let bundleID: UInt32
        let container: UInt32
    }

    /// 已知布局。来自 WQManager 在真机上的实测表（iOS 26 / 27 / 27.2 几档）。
    private static let layouts: [Layout] = [
        Layout(label: "27.0", bundleSize: 0x250, bundleID: 0x0c, container: 0x68),
        Layout(label: "26", bundleSize: 0x23c, bundleID: 0x0c, container: 0x64),
        Layout(label: "26.5", bundleSize: 0x23c, bundleID: 0x0c, container: 0x60),
        Layout(label: "27.2", bundleSize: 0x25c, bundleID: 0x0c, container: 0x6c),
        Layout(label: "27.2b", bundleSize: 0x25c, bundleID: 0x10, container: 0x6c),
        Layout(label: "27.2c", bundleSize: 0x25c, bundleID: 0x0c, container: 0x6c),
        Layout(label: "27.2d", bundleSize: 0x25c, bundleID: 0x10, container: 0x6c)
    ]

    /// 从一堆 daemon 容器里找 LaunchServices 的 store 文件
    /// - Returns: 找到的最新那个路径（不存在 → nil）
    static func findStore(inDaemonContainers containers: [String]) -> String? {
        let fm = FileManager.default
        var best: (path: String, mtime: Date)?
        for c in containers {
            let caches = c + "/Library/Caches"
            guard let names = try? fm.contentsOfDirectory(atPath: caches) else { continue }
            for n in names {
                guard n.hasPrefix("com.apple.LaunchServices-"), n.hasSuffix(".csstore") else { continue }
                let p = caches + "/" + n
                guard let attrs = try? fm.attributesOfItem(atPath: p),
                      let size = (attrs[.size] as? NSNumber)?.intValue,
                      size >= minBytes, size <= maxBytes else { continue }
                // 头 4 字节必须是 bdsl
                guard let fh = FileHandle(forReadingAtPath: p),
                      let head = try? fh.read(upToCount: 4),
                      head.count == 4, head == Data("bdsl".utf8) else { continue }
                try? fh.close()
                let m = (attrs[.modificationDate] as? Date) ?? Date.distantPast
                if best == nil || m > best!.mtime { best = (p, m) }
            }
        }
        return best?.path
    }

    /// 解析 store，返回 `[容器路径: bundle id]` 与一句话说明。
    static func loadStore(_ path: String) -> (pairs: [String: String], note: String) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size >= minBytes, size <= maxBytes else {
            return ([:], "store 文件大小不合预期")
        }
        guard let fh = FileHandle(forReadingAtPath: path),
              let data = try? fh.readToEnd(), data.count >= minBytes else {
            return ([:], "读不到 store 文件")
        }
        try? fh.close()
        return parse(data)
    }

    /// 解析一份 bdsl 数据。**纯函数**，好测
    static func parse(_ data: Data) -> (pairs: [String: String], note: String) {
        guard data.count >= minBytes, data.prefix(4) == Data("bdsl".utf8) else {
            return ([:], "不是 bdsl store（magic 不对）")
        }

        // ---- 第一趟：按已知布局扫记录 ----
        var records: [Int: [(bundleRef: UInt32, containerRef: UInt32)]] = [:]  // layout 下标 → 记录
        let n = data.count
        // 先做一张 size → 布局下标的表：16M 次循环里别每次去扫 7 个布局
        var sizeToLayouts: [UInt32: [Int]] = [:]
        for (idx, L) in layouts.enumerated() { sizeToLayouts[L.bundleSize, default: []].append(idx) }
        var i = 0
        while i + 8 <= n {
            let size = readU32(data, i + 4)
            guard let hit = sizeToLayouts[size] else { i += 4; continue }
            for idx in hit {
                let L = layouts[idx]
                let body = i + 8
                guard body + Int(L.bundleSize) <= n else { continue }
                let bid = readU32(data, body + Int(L.bundleID))
                let cont = readU32(data, body + Int(L.container))
                // 低位为 0 = 字符串引用（走表）；这里只认这种
                guard bid != 0, bid & 3 == 0, cont != 0, cont & 3 == 0 else { continue }
                var arr = records[idx] ?? []
                guard arr.count < 100000 else { break }
                arr.append((bid, cont))
                records[idx] = arr
            }
            i += 4
        }
        guard !records.isEmpty else {
            return ([:], "store 里没扫到已知布局的 Bundle 记录（\(n) 字节）")
        }

        // ---- 第二趟：解字符串（只解记录引用到的那些 id）----
        // 表里的字符串是 `[u32 id][u32 len][utf8][NUL]`。这里不按 offset 索引找，
        // 而是全表扫一遍：凡是 `id` 命中「被引用」集合的，就当一条字符串来试。
        var needed = Set<UInt32>()
        for (_, arr) in records {
            for r in arr {
                needed.insert(r.bundleRef >> 2)
                needed.insert(r.containerRef >> 2)
            }
        }
        var strings: [UInt32: String] = [:]
        var j = 0
        while j + 8 <= n {
            let sid = readU32(data, j)
            if needed.contains(sid), strings[sid] == nil {
                let len = Int(readU32(data, j + 4))
                if len > 0, len < 0x800, j + 8 + len <= n {
                    let lo = data.startIndex + j + 8
                    let raw = data[lo..<(lo + len)]
                    if !raw.contains(0), let s = String(data: raw, encoding: .utf8) {
                        strings[sid] = s
                    }
                }
            }
            j += 4
        }

        // ---- 第三趟：每个布局算「映射到容器路径」的条数，选最多的那个 ----
        var best: (layout: Layout, map: [String: String])?
        for (idx, arr) in records {
            let L = layouts[idx]
            var map: [String: String] = [:]
            for r in arr {
                guard let bid = strings[r.bundleRef >> 2],
                      let rawPath = strings[r.containerRef >> 2] else { continue }
                guard looksLikeBundleID(bid), looksLikeContainerPath(rawPath) else { continue }
                var p = rawPath
                if p.hasSuffix("/") { p.removeLast() }
                if p.hasPrefix("/var/") { p = "/private" + p }
                if let old = map[p], old != bid { map.removeValue(forKey: p); continue }
                map[p] = bid
            }
            if map.isEmpty { continue }
            if best == nil || map.count > best!.map.count {
                best = (L, map)
            }
        }
        guard let chosen = best else {
            return ([:], "store 有记录但没映射出容器路径")
        }
        return (chosen.map, "bdsl store: 布局 \(chosen.layout.label) → \(chosen.map.count) 个容器带 bundle id")
    }

    // MARK: 小工具

    private static func readU32(_ d: Data, _ at: Int) -> UInt32 {
        guard at + 4 <= d.count else { return 0 }
        // Data 的索引是 Int 且从 0 开始（subdata 后也不会变），但保险起见用 startIndex 偏移
        let base = d.startIndex + at
        return UInt32(d[base])
            | (UInt32(d[base + 1]) << 8)
            | (UInt32(d[base + 2]) << 16)
            | (UInt32(d[base + 3]) << 24)
    }

    private static func looksLikeBundleID(_ s: String) -> Bool {
        guard s.count > 2, s.contains("."), !s.hasPrefix(".") else { return false }
        let ok = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        return s.allSatisfy { ok.contains($0) }
    }

    private static func looksLikeContainerPath(_ s: String) -> Bool {
        guard s.count > 30 else { return false }
        return s.hasPrefix("/private/var/mobile/Containers/Data/Application/")
            || s.hasPrefix("/var/mobile/Containers/Data/Application/")
            || s.hasPrefix("/private/var/mobile/Containers/Data/PluginKitPlugin/")
            || s.hasPrefix("/var/mobile/Containers/Data/PluginKitPlugin/")
    }
}
