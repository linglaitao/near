import Foundation

// MARK: - 把 App 的 MCP 端点登记进引擎的 profile patch
//
// 0.2.2-rc.1 的引擎里**没有 `mcp-manager` 这个 settings 域**（整包搜 0 命中），
// 那条 `settings.update(ns: "mcp-manager", …)` 永远失败 —— 于是近端工具
// 从来没被引擎拉到过，模型手上一个 `mcp__near-local__*` 都没有。
//
// 引擎认的登记处只有一个：`cordis.patch.yml` —— 顶层 YAML 数组，一条
// `insert` 把 `@deepseek-ai/dsh-mcp-client` 插件实例挂进来。
//
// **落在 home 级**（`$DSH_HOME/cordis.patch.yml`）而不是 profile 级：
// 宿主启动带 `--from-default-profile web`，`initializeProfileFromDefault`
// 会把整个 profile 目录删掉重建（含用户 patch）—— 写 profile 级活不过
// 一次重启。home 级在 `readProfilePatches` 里排在 profile 层之后、`--patch`
// 之前，而且不在被重建的那个目录里。
//
// **不是热加载**：`readProfilePatches` 只在 boot 时读一次。写完必须重启引擎
// 才生效 —— 这里只负责把文件写对，不假装当场生效。
enum NearMCPPatch {

    static let serverName = "near-local"
    /// 插件包的 npm 名（0.2.2-rc.1 里真实存在的那一个）
    static let pluginName = "@deepseek-ai/dsh-mcp-client"
    /// patch 条目的 id。engine 用 id 做插入项定位，必须稳定
    static let entryId = "mcp-near-local"

    /// 那块我们管得着的区间（用注释当眉批：合并时整块换掉，绝不吞用户别的条目）
    private static let beginMark = "# >>> near-local mcp (near app managed) >>>"
    private static let endMark = "# <<< near-local mcp <<<"

    /// **写文件要互斥。** ensure / remove 有三个调用来源（启动 Task、后台
    /// prepareDirs、MCP listener ready 回调），并发进来会互相读-改-写覆盖
    /// （WorkBuddy 审查 建议 5）。读-改-写在锁内整体做完，不做细粒度分段
    private static let fileLock = NSLock()
    /// 备份文件名的序号（见 ensure 里的备份那一段）
    private static var fileSeq: Int64 = 0

    /// `$DSH_HOME/cordis.patch.yml`（home 级）
    static var patchURL: URL? {
        let base = NearEngine.shared.dshHomePath
        guard !base.isEmpty else { return nil }
        return URL(fileURLWithPath: base).appendingPathComponent("cordis.patch.yml")
    }

    private static func block(port: UInt16) -> String {
        """
        \(beginMark)
        - insert:
            - id: \(entryId)
              name: '\(pluginName)'
              config:
                serverName: \(serverName)
                transport: streamable-http
                url: http://127.0.0.1:\(port)/mcp
        \(endMark)
        """
    }

    /// 把 patch 文件写到跟 port 一致。
    ///
    /// - Returns: true = 文件真的改了（调用方据此提示「要重启引擎才生效」）
    @discardableResult
    static func ensure(port: UInt16) -> Bool {
        guard port > 0, let url = patchURL else { return false }
        fileLock.lock(); defer { fileLock.unlock() }
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let want = block(port: port)
        let old: String
        do {
            old = try String(contentsOf: url, encoding: .utf8)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            old = ""
        } catch {
            NSLog("[near-mcp] 不能读取原配置，跳过更新")
            return false
        }

        var next: String
        if let a = old.range(of: beginMark),
           let b = old.range(of: endMark, range: a.upperBound..<old.endIndex) {
            // 已有我们的块 → 整块换掉（只换这一块，别的条目原样）
            next = old.replacingCharacters(in: a.lowerBound..<b.upperBound, with: want)
        } else {
            // **没有标记块**：把原内容留着，往后追一块。
            //
            //   · 文件不存在 / 空 / 是 `[]` → 直接就是这一块
            //     （`[]` 后面追数组元素是语法错）
            //   · 有内容 → 原样保留，末尾补换行再追（顶层数组追加元素合法）
            // **判空要剥注释**：引擎初始模板是 `[]` 带几行 `#` 说明，
            // 手改过的还可能写成 `[]  # …`。只看 `trimmed == "[]"` 时
            // 带注释的那种会被当成「有内容」→ 往 `[]` 后面追 `- insert:`，
            // 那是 YAML 语法错（flow sequence 后不能跟 block 项）
            let stripped = old
                .split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let isEmptyArray = stripped.isEmpty || stripped.hasPrefix("[]")
            if isEmptyArray {
                next = want + "\n"
            } else {
                var head = old
                if !head.hasSuffix("\n") { head += "\n" }
                next = head + want + "\n"
            }
        }
        if next == old { return false }

        // **改之前先留一份原件**：解析错了还能人工捞回来
        if !old.isEmpty {
            // **备份名带毫秒 + 序号**：以前只到秒，同秒改两次（端口变 → 又改）
            // 会互相覆盖，丢了一份原件（WorkBuddy 审查 建议 5）
            let ms = Int(Date().timeIntervalSince1970 * 1000)
            fileSeq &+= 1
            let backup = dir.appendingPathComponent("cordis.patch.yml.near-\(ms)-\(fileSeq).bak")
            do {
                try old.write(to: backup, atomically: true, encoding: .utf8)
            } catch {
                NSLog("[near-mcp] 备份失败，保留原配置")
                return false
            }
        }
        do {
            try next.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            NSLog("[near-mcp] 写 patch 失败：\(error.localizedDescription)")
            return false
        }
        return true
    }

    /// 当前文件里登记的那个端口（没有就 nil）。
    /// 用来判「引擎 boot 时读到的」跟「现在该用」的一不一样
    static func registeredPort() -> UInt16? {
        guard let url = patchURL,
              let text = try? String(contentsOf: url, encoding: .utf8),
              let a = text.range(of: beginMark),
              let b = text.range(of: endMark, range: a.upperBound..<text.endIndex) else { return nil }
        let seg = String(text[a.upperBound..<b.lowerBound])
        guard let r = seg.range(of: "127.0.0.1:"),
              let r2 = seg.range(of: "/mcp", range: r.upperBound..<seg.endIndex) else { return nil }
        return UInt16(seg[r.upperBound..<r2.lowerBound])
    }

    /// 把我们的块从文件里摘掉（撤掉登记用）
    @discardableResult
    static func remove() -> Bool {
        guard let url = patchURL else { return false }
        fileLock.lock(); defer { fileLock.unlock() }
        guard let old = try? String(contentsOf: url, encoding: .utf8),
              let a = old.range(of: beginMark),
              let b = old.range(of: endMark, range: a.upperBound..<old.endIndex) else { return false }
        var next = old.replacingCharacters(in: a.lowerBound..<b.upperBound, with: "")
        // **只剩注释也要补回 `[]`。** YAML 里全是注释的文件 load 出来是 nil，
        // `parsePatchList` 会报「must be a top-level YAML array」→ 整个 profile 起不来
        let rest = next
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.isEmpty { next = "[]\n" }
        do {
            try next.write(to: url, atomically: true, encoding: .utf8)
            return true
        } catch {
            NSLog("[near-mcp] 撤登记失败：\(error.localizedDescription)")
            return false
        }
    }
}
