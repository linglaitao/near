import Foundation
import Combine

// MARK: - 沙盒扫描的**全局**状态
//
// 主人报：「我退出那个页面扫描直接断了」——
// 因为扫描原来是 `SandboxPage` 自己的 `@State` + `.task`：
// SwiftUI 的 `.task` 在视图消失时**取消整个 Task**，扫到一半就被掐了。
//
// 现在把状态和任务搬到一个进程级单例：
//   · 退出页面不影响扫描（Task 不属于任何视图）
//   · 回到页面能把进度接着看（读的是同一份状态）
//   · **设置页主列表那一行也能显示进度**（主人要的「别的地方也能看见」）
//
// 只有 `@MainActor` 上的状态可读；真正扫的那一趟在后台线程。
@MainActor
final class NearSandboxScan: ObservableObject {

    static let shared = NearSandboxScan()

    /// 扫描结果
    @Published private(set) var containers: [NearWorseQuery.Container] = []
    @Published private(set) var scanError: String?
    /// 每一路枚举分别回了什么。**扫不到东西时这一层才是关键**
    @Published private(set) var trail: [String] = []
    @Published private(set) var scanning = false
    /// 全盘扫的进度（0…1）。nil = 没在跑那一路
    @Published private(set) var inodeProgress: Double?
    @Published private(set) var scannedAt: Date?
    @Published private(set) var lastBatch: Int?

    /// 正在跑的那一趟。**存下来是为了「不许重入」和「取消」两件事**
    private var job: Task<Void, Never>?
    /// 进度搬运的那条轮询
    private var pump: Task<Void, Never>?

    private init() {
        // **冷启动把上次的落盘结果读回来。**
        //
        // 主人报过两回：一回是「每次重新进软件端口都会换，ai 还要扫描才行」，
        // 一回是「每次都要我引导」。落盘那一步早就有了
        // （`persistSnapshot` 在扫完之后写 `near-containers.json`），
        // 可**只有读的地方是 MCP 工具，界面这一侧从来不读** ——
        // 于是重进 App 后这一页永远是「0 个容器，扫一遍吧」，
        // 看着像什么都没存下来。
        //
        // 读回来之后：`container_list` 本来就走 `currentContainers()` 先读盘、
        // 没有再现扫，现在界面跟提示词走的是同一份数据。
        // **注意不设 `scanning`**：这只是「上次的结果」，不是「正在扫」
        if let snap = NearWorseQuery.loadSnapshot(), !snap.list.isEmpty {
            containers = snap.list
            scannedAt = snap.at
            lastBatch = snap.batchCount
        }
    }

    /// 一句话进度。**给别的地方（设置页主列表）显示用**
    ///
    /// 空串 = 没什么可说的（没在跑、也没结果）
    var summary: String {
        if scanning {
            if let p = inodeProgress {
                return "全盘扫 \(Int((p * 100).rounded()))%"
            }
            return "正在扫容器…"
        }
        guard NearSandboxAbilities.isEnabled else { return "" }
        if containers.isEmpty { return "" }
        return "索引 \(containers.count) 条" + (NearWorseQuery.inodePending ? " · 未完成" : "")
    }

    // 工具、后台进度和页面显示同一条已保存快照。忽略晚到的旧轮次。
    private var deferredSnapshot: NearWorseQuery.Snapshot?
    func accept(_ snapshot: NearWorseQuery.Snapshot) {
        guard NearSandboxAbilities.isEnabled, !snapshot.list.isEmpty,
              snapshot.at > (scannedAt ?? .distantPast) else { return }
        if scanning {
            if snapshot.at > (deferredSnapshot?.at ?? .distantPast) { deferredSnapshot = snapshot }
            return
        }
        containers = snapshot.list
        scannedAt = snapshot.at
        lastBatch = snapshot.batchCount
        trail = []
        scanError = nil
    }

    // 启动检查只扫描本机文稿与用户在「文件」中授权的目录，并重载索引。
    // 不改变原索引时间，不把快速检查当作一次全盘扫描。
    func start() {
        NearBackupLibrary.shared.scan()
        Task.detached(priority: .utility) {
            guard let snapshot = NearWorseQuery.loadSnapshot() else { return }
            await NearSandboxScan.shared.accept(snapshot)
        }
    }

    /// 扫一次（`allowInode` = 走那条慢的全盘扫）
    ///
    /// **跑着的这趟代号。** 取消时 +1，收尾时对不上就什么都不写。
    ///
    /// `Task.detached` 里的 `DispatchQueue.concurrentPerform` 是**同步阻塞**的 ——
    /// `job.cancel()` 打断不了它，那一趟还会在后台继续跑到完。而原来的
    /// `cancel()` 立刻把 `job = nil`，于是再按一次「全盘扫」就又起一趟：
    /// **两趟 concurrentPerform 同时抢满核**，手机发烫、界面卡死、内存翻倍。
    /// 代号让「那一趟虽然还在跑，但它已经不是当前这一趟了」——
    /// 收尾不写状态、不落盘、不覆盖新一趟的结果
    private var runId = 0

    func start(allowInode: Bool) {
        // **上次没扫完就续扫，否则重整份** —— 按「全盘扫」不该每次都从锚点重来
        start(allowInode: allowInode, fullReset: allowInode && !NearWorseQuery.inodePending)
    }

    /// `fullReset` = 清掉 inode 高水位、从当前容器 inode 锚点重扫（「重建索引」入口）。
    /// 默认跟 `allowInode` 一起走：按「全盘扫」就是要一份新索引
    func start(allowInode: Bool, fullReset: Bool) {
        guard job == nil else { return }
        runId &+= 1
        let myRun = runId
        let baseline = containers
        scanning = true
        scanError = nil
        inodeProgress = allowInode ? 0 : nil
        NearWorseQuery.scanProgress = nil
        NearWorseQuery.scanPartial = []

        // 进度搬运：主线程轮询。后台 worker 写带锁静态值，这里搬进 @Published
        //
        // **时间预算（25s）到点后 inodeList 会返回半截** —— 这是要的：
        // 工具调用 / 界面不能干等 20 分钟。剩下的靠「再按一次」接着扫
        //
        // **别 250ms 一次。** `inodeProgress` 是 `@Published`，而 `SettingsView`
        // 和 `SandboxPage` 都是整个订阅这个对象的 —— 每次写都会让整页 body
        // 重算（`SandboxPage.prereqCard` 还会再跑一遍 `NearSandboxProbe.measure()`）。
        // 扫描几十分钟期间每秒 4 次整页重算 = 主人说的「运行起来卡卡的」。
        // 现在 1 秒一次、而且只在**整数百分比**变化时才写
        //
        // **顺手把半路找到的容器并进来**（`scanPartial`）：全盘扫要千万次
        // `fsgetpath`，头几秒列表空着，主人看到的就是「慢」。并进来之后
        // 是边扫边长 —— 就算总时间没变，也不再像卡死
        pump = Task { @MainActor [weak self] in
            var lastPct = -1
            while !Task.isCancelled {
                guard let self else { return }
                if let v = NearWorseQuery.scanProgress {
                    let pct = Int((v * 100).rounded())
                    if pct != lastPct {
                        lastPct = pct
                        let r = Double(pct) / 100
                        if self.inodeProgress != r { self.inodeProgress = r }
                    }
                }
                // 半路成果：去重合并，不覆盖扫完的结论（那条在 job 里）
                let partial = NearWorseQuery.scanPartial
                if !partial.isEmpty {
                    // 每 1 秒拉一次，只在真的有新的时候才写 @Published
                    var have = Set(self.containers.map(\.path))
                    var fresh: [NearWorseQuery.Container] = []
                    for c in partial where have.insert(c.path).inserted {
                        fresh.append(c)
                    }
                    if !fresh.isEmpty {
                        self.containers = (self.containers + fresh).sorted { $0.path < $1.path }
                    }
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }

        job = Task { [weak self] in
            // **只传纯值进后台**：这里没有视图，也不该捕获视图
            let allow = allowInode
            let reset = fullReset
            guard let self else { return }
            // **不许 `await Task.detached { … }.value`。**
            // 本类是 @MainActor —— `Task { }` 也继承主 actor，而 `await task.value`
            // 是**占着当前线程干等**的（崩溃日志里主线程就卡在 swift_task_future_waitImpl）。
            // 全盘扫动辄十几秒 → 主线程一直不回去 → 10 秒后 0x8BADF00D watchdog 打死
            // （12-16 那份 Near-…-125501.ips 就是它，线程 1 还在 fsgetpath）。
            // 走 scanReport 里的 continuation —— 真挂起、让出主线程
            let result = await self.scanReport(allow: allow, reset: reset)
            // **这一趟过气了就别写。** 取消后 `concurrentPerform` 还在后台跑，
            // 跑完回来要是照写，就会把「新一趟」的进度/结果盖掉
            guard myRun == self.runId else { return }
            // 收口在主线程
            self.trail = result.trail
            switch result.list {
            case .ok(let list):
                // **inode 增量扫只回"新增"那一截，必须跟旧结果合并。**
                //
                // `inodeList` 现在从上次的上界往后扫（`inodeHighWater`），
                // 所以它给的列表**不含**以前扫到的那些容器。
                // 直接 `containers = list` 等于把老的扔了 ——
                // 主人会看到「第一次扫出 30 个，第二次只剩 2 个」。
                //
                // 判据：这一次真的走了 inode 那一路（trail 里有 "inode:" 开头的那条）。
                // 其它两路（MCM / LaunchServices）给的本来就是完整清单，直接换
                let usedInode = result.trail.contains { $0.hasPrefix("inode:") }
                if usedInode, !self.containers.isEmpty {
                    var merged = self.containers
                    var have = Set(merged.map(\.path))
                    for c in list where have.insert(c.path).inserted {
                        merged.append(c)
                    }
                    merged.sort { $0.path < $1.path }
                    self.containers = merged
                } else {
                    self.containers = list
                }
                // **时间预算到点没扫完：界面上说清还差多少、游标在哪**
                let pending = NearWorseQuery.inodePending
                let cur = NearWorseQuery.inodeCursor
                let note = NearWorseQuery.lastScanNote
                if pending, cur > 0 {
                    self.scanError = "这趟没扫完（到点收手）—— 已扫到 inode \(cur)，"
                        + "再按一次「全盘扫」会从这儿接着扫。" + (note.isEmpty ? "" : "\n" + note)
                } else {
                    self.scanError = self.containers.isEmpty
                        ? "系统没回任何容器。下面是每一路分别回了什么：" : nil
                }
                if list.isEmpty { self.containers = baseline }
            case .no(let why):
                // **失败也别把上一次的结果抹掉。**
                //
                // 这次没扫到不代表上次扫到的不存在（比如刚好 inode 那一路探不到上界）。
                // 全部清空等于「用一次失败换掉一份可用的数据」，
                // 主人回头看到空列表，会以为东西被删了。
                //
                // **但失败要说出来** —— 内存里还有旧结果时也不能装没事：
                // trail 已经在上面写进去了（`self.trail = result.trail`），
                // 界面上能看到每一路分别回了什么
                self.containers = baseline
                if self.containers.isEmpty {
                    self.scanError = why
                } else {
                    // 有旧结果：列表留着，但状态说清「这次没扫到新的」
                    self.scanError = "这次没扫到（\(why)）—— 上面还是上一次的结果"
                }
            }
            self.scanning = false
            self.inodeProgress = nil
            self.pump?.cancel()
            self.pump = nil
            self.job = nil
            NearWorseQuery.scanProgress = nil
            NearWorseQuery.scanPartial = []
            // 失败和空结果都不能给旧数据盖上新的时间。期间工具发布了更新时以磁盘为准。
            if let latest = self.deferredSnapshot {
                self.deferredSnapshot = nil
                self.accept(latest)
            } else if case .ok(let found) = result.list, !found.isEmpty {
                if let saved = NearWorseQuery.persistSnapshot(self.containers, batchCount: found.count) {
                    self.containers = saved.list
                    self.scannedAt = saved.at
                    self.lastBatch = saved.batchCount
                } else {
                    self.containers = baseline
                    self.scanError = "没有保存本次索引，请检查可用空间和权限。"
                }
            }
            // 工具表变了：把 patch 对齐到当前端口，并如实说「要重启引擎才生效」
            // （见 `reannounceTools` —— 它不再假装能推动引擎热重拉）
            _ = await NearMCPRegister.reannounceTools()
        }
    }

    /// **整趟扫描扔给后台、主线程真挂起等**（别用 `Task.detached { }.value` —— 那是占着主线程干等）。
    private func scanReport(allow: Bool, reset: Bool) async
        -> (list: NearWorseQuery.Fallible<[NearWorseQuery.Container]>, trail: [String]) {
        return await withCheckedContinuation { (cont: CheckedContinuation<(list: NearWorseQuery.Fallible<[NearWorseQuery.Container]>, trail: [String]), Never>) in
            Task.detached(priority: .userInitiated) {
                cont.resume(returning: NearWorseQuery.listContainersReport(allowInode: allow,
                                                                           inodeFullReset: reset))
            }
        }
    }

    /// 取消（主人中途想停）
    func cancel() {
        // **取消 = 让那一趟过气。** `concurrentPerform` 打断不了，它会继续跑完，
        // 但那个 runId 已作废：不再写进度、不再落盘、收尾也不动状态。
        // 这样再按一次「全盘扫」不会跟还在跑的老一趟叠成两趟
        runId &+= 1
        NearWorseQuery.cancelScan()
        job?.cancel()
        pump?.cancel()
        job = nil
        pump = nil
        scanning = false
        deferredSnapshot = nil
        inodeProgress = nil
        NearWorseQuery.scanProgress = nil
        NearWorseQuery.scanPartial = []
    }

    /// 开关关掉时清结果 —— 留着会让人以为还能用
    func clear() {
        cancel()
        containers = []
        trail = []
        scanError = nil
        scannedAt = nil
        lastBatch = nil
        NearWorseQuery.persistSnapshot([])
        // **顺手把 inode 增量扫的上界也清掉。**
        //
        // 不清的话下次重新打开开关，inode 那一路会从「上次扫到哪」往后扫，
        // 只回几个新增容器 —— 而这时内存是空的、盘上也被 `persistSnapshot([])`
        // 清过了，于是主人以为「一打开就只有两个 App」。
        // 清掉标记 = 下次从头全扫，跟第一次打开的行为一致
        NearWorseQuery.resetInodeHighWater()
    }

    static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: d)
    }
}
