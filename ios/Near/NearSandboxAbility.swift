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
        [containerList, containerLs, containerRead]
    }

    /// 关着的时候统一回这一句。**别让它以为「工具坏了」**
    private static func disabled(_ done: NearReply) {
        done("沙盒读写开关没打开。让主人去「设置 → 能力 → 读写别的 App 容器」里打开，"
            + "那个页面会先显示风险。", true)
    }

    // MARK: 列清单

    static let containerList = NearAbility(
        name: "container_list",
        summary: "列出这台手机上已安装 App 的容器目录（只给路径，不读内容）。"
            + "要读某个 App 的文件之前先用这条找路径。",
        params: [
            NearParam("contains", summary: "只看路径里含这个词的（可省）", required: false),
            NearParam("limit", summary: "最多返回几个（默认 40，最多 200）", required: false)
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
        // **不在主线程枚举**：它内部有文件系统调用
        Task.detached(priority: .userInitiated) {
            let result = NearWorseQuery.currentContainers()
            // 结果在主线程一次交回去 —— `done` 也只能在主线程调
            await MainActor.run {
                switch result {
                case .no(let why):
                    done("列不出清单：\(why)", true)
                case .ok(let snap):
                    var list = snap.list
                    if !needle.isEmpty {
                        list = list.filter { $0.path.lowercased().contains(needle) }
                    }
                    let shown = Array(list.prefix(limit))
                    let rows: [[String: Any]] = shown.map {
                        ["path": $0.path, "class": $0.cls]
                    }
                    let payload: [String: Any] = [
                        "count": list.count,
                        "shown": rows.count,
                        // **显式写类型名，不用 `Self`。**
                        // 这是 `static let` 的初始化闭包内部 —— 那里引用 `Self`
                        // 在某些 Swift 版本上会撞「在自身初始化期间使用」，
                        // 写全名没有歧义
                        "scanned_at": NearSandboxAbilities.stamp(snap.at),
                        "items": rows
                    ]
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
        summary: "读一个容器里的文本文件（UTF-8，上限 256 KB）。只读。"
            + "读完要跟主人说清读了哪个路径 —— 内容会随对话发出去。",
        params: [
            NearParam("path", summary: "文件完整路径", required: true)
        ]
    ) { a, done in
        guard isEnabled else { disabled(done); return }
        guard let p = a.str("path") else { done("缺少参数 path", true); return }
        Task.detached(priority: .userInitiated) {
            let result = NearWorseQuery.readFile(p)
            await MainActor.run {
                switch result {
                case .no(let why):
                    done("读不出 \(p)：\(why)", true)
                case .ok(let text):
                    done("【读自 \(p)】\n\(text)", false)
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
