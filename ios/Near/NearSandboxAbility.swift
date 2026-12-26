import Foundation

// MARK: - 沙盒越界能力（读写别的 App 容器）
//
// 这三条给模型用，**必须先在设置里打开那个开关**（`near.sandbox.enabled`）。
// 关着的时候它们**不接活** —— 回一句「没打开，去设置里开」，
// 而不是假装调用失败或者静默什么都不做。
//
// **为什么单独一个文件**：它们的许可、风险、失效条件跟 `NearSystemAbilities`
// 那批（日历/定位/相册，全是公开 API）完全不是一回事。
// 混在一起会让人以为「打开相册权限就能读别人文件」——
// 那是两件风马牛不相及的事。
//
// **为什么每条回来都要带「读到了什么」**：模型拿到路径就去读内容，
// 读到的字会直接进对话上下文发出去。所以每条都要求它说清读了哪个路径，
// 主人能从对话记录里看出「这次把什么给发出去了」。
//
// **不标 `@available`** —— 跟 `NearWorseQuery` 同一条理由：
// 用的都是老 API，标了只会让 `NearAbilityRegistry.builtins` 那儿漏包一处
// 就编不过。能不能跑交给运行时（`versionIssue` / `availability`）。
enum NearSandboxAbilities {

    /// 开关。**这是本机许可，不是引擎值** —— 不放引擎
    /// （架构规矩：App 偏好留本地；而且引擎那边根本没有这个概念）
    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: "near.sandbox.enabled")
    }

    static var all: [NearAbility] {
        [containerList, containerLs, containerRead, containerWrite, containerDelete, containerStat]
    }

    /// 关着的时候统一回这一句。**别让它以为「工具坏了」**
    private static func disabled(_ done: NearReply) {
        done("沙盒读写开关没打开。让主人去「设置 → 能力 → 读写别的 App 容器」里打开，"
            + "那个页面会先显示风险。", true)
    }

    // MARK: 列清单

    static let containerList = NearAbility(
        name: "container_list",
        summary: "列出容器索引（可能含历史路径，数量不代表可读数或已安装 App 数）。当前 Near 只认 current=true。"
            + "contains 可以按路径 / bundle id / App 名搜"
            + "（例如 contains=\"Safari\" 或 contains=\"com.apple.mobilesafari\"）。"
            + "结果是分页的（offset/limit），返回 total / nextOffset；"
            + "refresh=true 强制重扫；full=true 走真正的全量重扫（从 1 扫到卷尾，"
            + "分几次续扫，清空缓存后用它）。",
        params: [
            NearParam("contains", summary: "只看路径 / bundle id / App 名里含这个词的（可省）", required: false),
            NearParam("limit", summary: "最多返回几个（默认 40，最多 200）", required: false),
            NearParam("offset", kind: .integer, summary: "从第几个开始（分页，默认 0）", required: false),
            NearParam("refresh", kind: .boolean, summary: "true = 强制重扫，不用 30 分钟缓存", required: false),
            NearParam("full", kind: .boolean,
                      summary: "true = 全量重扫（清掉游标从 1 扫到卷尾，分次续扫；清空缓存后用）",
                      required: false)
        ]
    ) { a, done in
        guard isEnabled else { disabled(done); return }
        // **参数在主线程先取成纯值。**
        //
        // 不能在 `Task.detached` 里再调 `a.str(...)` —— `NearArgs` 是从主线程
        // 传进去的，跨隔离域读它的字典会撞「非 Sendable 捕获」。
        // 取成 String / Int 就没有这个问题（那些是值类型）
        let needle = (a.str("contains") ?? "").lowercased()
        let limit = min(max(a.int("limit") ?? 40, 1), 200)
        let offset = max(0, a.int("offset") ?? 0)
        let refresh = a.flag("refresh") ?? false
        let full = a.flag("full") ?? false
        // **不在主线程枚举**：它内部有文件系统调用
        Task.detached(priority: .userInitiated) {
            let result = NearWorseQuery.currentContainers(forceRefresh: refresh || full,
                                                          full: full)
            // 结果在主线程一次交回去 —— `done` 也只能在主线程调
            await MainActor.run {
                switch result {
                case .no(let why):
                    done("列不出清单：\(why)", true)
                case .ok(let snap):
                    guard isEnabled else { disabled(done); return }
                    NearSandboxScan.shared.accept(snap)
                    var list = snap.list
                    if !needle.isEmpty {
                        list = list.filter {
                            $0.path.lowercased().contains(needle)
                                || $0.bundleID.lowercased().contains(needle)
                                || $0.appName.lowercased().contains(needle)
                        }
                    }
                    let total = list.count
                    let start = min(offset, total)
                    let shown = Array(list[start..<min(total, start + limit)])
                    let rows: [[String: Any]] = shown.map { c in
                        var r: [String: Any] = ["path": c.path, "class": c.cls]
                        if !c.bundleID.isEmpty { r["bundle_id"] = c.bundleID }
                        if !c.appName.isEmpty { r["app_name"] = c.appName }
                        // **当前这个 App 自己的容器标出来**（排在第一条）——
                        // 重装过的机器上会有几十个 com.near.app 旧容器，
                        // AI 取第一条时得认得出哪个是现在活的
                        if !c.bundleID.isEmpty, c.bundleID == NearWorseQuery.currentBundleID { r["current"] = false }
                        if NearWorseQuery.isCurrentContainer(c.path) { r["current"] = true }
                        return r
                    }
                    let next = start + rows.count
                    var payload: [String: Any] = [
                        "indexed_total": snap.list.count,
                        "count_note": "indexed_total 为索引条数，last_batch 为最近一批返回数，total 为筛选命中数，shown 为当页条数。可能含历史路径，未验证读权限。",
                        "current_path": NearWorseQuery.currentContainerPath,
                        "total": total,
                        "offset": start,
                        "limit": limit,
                        "shown": rows.count,
                        "nextOffset": next < total ? next : NSNull(),
                        // **显式写类型名，不用 `Self`。**
                        // 这是 `static let` 的初始化闭包内部 —— 那里引用 `Self`
                        // 在某些 Swift 版本上会撞「在自身初始化期间使用」，
                        // 写全名没有歧义
                        "scanned_at": NearSandboxAbilities.stamp(snap.at),
                        "age_seconds": Int(max(0, Date().timeIntervalSince(snap.at))),
                        // 这次扫描从哪扫到哪 / 有没有重置游标 / 断点接着扫
                        "scan_note": NearWorseQuery.lastScanNote,
                        "inode_pending": NearWorseQuery.inodePending,
                        "inode_cursor": NearWorseQuery.inodeCursor,
                        "items": rows
                    ]
                    if let batch = snap.batchCount { payload["last_batch"] = batch }
                    done(NearSupport.jsonText(payload), false)
                }
            }
        }
    }

    // MARK: 列某个容器的目录

    static let containerLs = NearAbility(
        name: "container_ls",
        summary: "列一个容器目录下的文件（名字、是否目录、大小）。只读，不写不改。",
        params: [
            NearParam("path", summary: "容器里的目录路径，例如 /var/mobile/Containers/Data/Application/<uuid>/Documents",
                      required: true)
        ]
    ) { a, done in
        guard isEnabled else { disabled(done); return }
        guard let p = a.str("path") else { done("缺少参数 path", true); return }
        Task.detached(priority: .userInitiated) {
            let result = NearWorseQuery.listDirectory(p)
            await MainActor.run {
                switch result {
                case .no(let why):
                    done("列不出 \(p)：\(why)", true)
                case .ok(let entries):
                    let rows: [[String: Any]] = entries.map {
                        ["name": $0.name, "dir": $0.isDir, "size": $0.size]
                    }
                    done(NearSupport.jsonText([
                        "path": p,
                        "count": rows.count,
                        "entries": rows
                    ]), false)
                }
            }
        }
    }

    // MARK: 读一个文件

    static let containerRead = NearAbility(
        name: "container_read",
        summary: "读一个容器里的文件。文本（UTF-8）直接回正文；"
            + "二进制（plist/sqlite 这类）回 base64。默认从第一个字节读，"
            + "可用 offset/limit 分块读（limit 最多 1 MB）。"
            + "读完要跟主人说清读了哪个路径 —— 内容会随对话发出去。",
        params: [
            NearParam("path", summary: "文件完整路径", required: true),
            NearParam("offset", kind: .integer, summary: "从第几个字节开始（默认 0）", required: false),
            NearParam("limit", kind: .integer, summary: "最多读多少字节（默认 262144，最大 1048576）", required: false),
            NearParam("encoding", summary: "utf8（自动判断）| base64（强制按字节）", required: false)
        ]
    ) { a, done in
        guard isEnabled else { disabled(done); return }
        guard let p = a.str("path") else { done("缺少参数 path", true); return }
        let offset = max(0, a.int("offset") ?? 0)
        let limit = min(max(a.int("limit") ?? 262144, 1), 1048576)
        let forceB64 = (a.str("encoding") ?? "").lowercased() == "base64"
        Task.detached(priority: .userInitiated) {
            // **二进制也能读**：先按字节读（必成功），再决定怎么呈现
            switch NearWorseQuery.readBytes(p, offset: offset, maxBytes: limit) {
            case .no(let why):
                await MainActor.run { done("读不出 \(p)：\(why)", true) }
            case .ok(let r):
                let data = r.data
                let isBinary: Bool = {
                    if forceB64 { return true }
                    if data.prefix(64).contains(0) { return true }
                    return String(data: data, encoding: .utf8) == nil
                }()
                if isBinary {
                    let b64 = data.base64EncodedString()
                    let tail = r.truncated
                        ? "\n（还有更多，offset=\((offset + data.count)) 继续读）" : ""
                    await MainActor.run {
                        done("【读自 \(p) · base64 · \(data.count) 字节】\n" + b64 + tail, false)
                    }
                } else {
                    let text = String(data: data, encoding: .utf8) ?? ""
                    let tail = r.truncated ? "\n（还有更多，offset=\((offset + data.count)) 继续读）" : ""
                    await MainActor.run {
                        done("【读自 \(p)】\n" + text + tail, false)
                    }
                }
            }
        }
    }

    // MARK: 写文件

    static let containerWrite = NearAbility(
        name: "container_write",
        summary: "往容器里写文件（覆盖或追加）。content 是文本；"
            + "要写二进制先用 base64 编码并带 encoding=base64。"
            + "写完要跟主人说清写了哪个路径 —— 这是在改别的 App 的东西。",
        params: [
            NearParam("path", summary: "目标文件路径", required: true),
            NearParam("content", summary: "文件内容（文本，或 base64 字串）", required: true),
            NearParam("encoding", summary: "utf8（默认）| base64", required: false),
            NearParam("append", kind: .boolean, summary: "true = 追加到末尾", required: false)
        ]
    ) { a, done in
        guard isEnabled else { disabled(done); return }
        guard let p = a.str("path") else { done("缺少参数 path", true); return }
        guard let content = a.str("content") else { done("缺少参数 content", true); return }
        let append = a.flag("append") ?? false
        let b64 = (a.str("encoding") ?? "").lowercased() == "base64"
        let data: Data? = b64 ? Data(base64Encoded: content) : content.data(using: .utf8)
        guard let data else {
            done("content 不是合法的 base64（encoding=base64 时必填）", true)
            return
        }
        Task.detached(priority: .userInitiated) {
            let result = NearWorseQuery.writeFile(p, data: data, append: append)
            await MainActor.run {
                switch result {
                case .no(let why):
                    done("写不进 \(p)：\(why)", true)
                case .ok(let n):
                    done(NearSupport.jsonText([
                        "path": p,
                        "wrote_bytes": n,
                        "append": append
                    ]), false)
                }
            }
        }
    }

    // MARK: 删文件 / 目录

    static let containerDelete = NearAbility(
        name: "container_delete",
        summary: "删掉容器里的一个文件或目录。删目录要显式带 recursive=true。"
            + "**不可逆** —— 删之前先跟主人确认删的是哪个。",
        params: [
            NearParam("path", summary: "要删的路径", required: true),
            NearParam("recursive", kind: .boolean, summary: "true = 递归删目录", required: false)
        ]
    ) { a, done in
        guard isEnabled else { disabled(done); return }
        guard let p = a.str("path") else { done("缺少参数 path", true); return }
        let recursive = a.flag("recursive") ?? false
        Task.detached(priority: .userInitiated) {
            let result = NearWorseQuery.deletePath(p, recursive: recursive)
            await MainActor.run {
                switch result {
                case .no(let why):
                    done("删不掉 \(p)：\(why)", true)
                case .ok(let msg):
                    done(msg, false)
                }
            }
        }
    }

    // MARK: stat

    static let containerStat = NearAbility(
        name: "container_stat",
        summary: "看一个容器路径的元信息：存不存在、是不是目录、大小、权限、修改时间。",
        params: [
            NearParam("path", summary: "路径", required: true)
        ]
    ) { a, done in
        guard isEnabled else { disabled(done); return }
        guard let p = a.str("path") else { done("缺少参数 path", true); return }
        Task.detached(priority: .userInitiated) {
            let result = NearWorseQuery.statPath(p)
            await MainActor.run {
                switch result {
                case .no(let why):
                    done("stat 失败 \(p)：\(why)", true)
                case .ok(let info):
                    done(NearSupport.jsonText(info), false)
                }
            }
        }
    }

    private static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: d)
    }
}
