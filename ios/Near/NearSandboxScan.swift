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

    /// 正在跑的那一趟。**存下来是为了「不许重入」和「取消」两件事**
    private var job: Task<Void, Never>?
    /// 进度搬运的那条轮询
    private var pump: Task<Void, Never>?

    private init() {}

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
        if let scanError, !containers.isEmpty { return scanError }
        if containers.isEmpty { return "" }
        return "\(containers.count) 个容器"
    }

    /// 扫一次（`allowInode` = 走那条慢的全盘扫）
    ///
    /// **重入保护**：已经在跑就直接返回，不叠第二趟
    func start(allowInode: Bool = false) {
        guard job == nil else { return }
        scanning = true
        scanError = nil
        inodeProgress = allowInode ? 0 : nil
        NearWorseQuery.scanProgress = nil

        // 进度搬运：主线程轮询。后台 worker 写带锁静态值，这里搬进 @Published
        pump = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if let v = NearWorseQuery.scanProgress {
                    let r = (v * 100).rounded() / 100
                    if self.inodeProgress != r { self.inodeProgress = r }
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }

        job = Task { [weak self] in
            // **只传纯值进后台**：这里没有视图，也不该捕获视图
            let allow = allowInode
            let result = await Task.detached(priority: .userInitiated) {
                NearWorseQuery.listContainersReport(allowInode: allow)
            }.value
            guard let self else { return }
            // 收口在主线程
            self.trail = result.trail
            switch result.list {
            case .ok(let list):
                self.containers = list
                self.scannedAt = Date()
                if list.isEmpty {
                    self.scanError = "系统没回任何容器。下面是每一路分别回了什么："
                }
            case .no(let why):
                self.containers = []
                self.scanError = why
            }
            self.scanning = false
            self.inodeProgress = nil
            self.pump?.cancel()
            self.pump = nil
            self.job = nil
            NearWorseQuery.scanProgress = nil
            // **落盘**：AI 通过 MCP 那三个工具要读它
            NearWorseQuery.persistSnapshot(self.containers)
            // 工具表变了要推引擎重拉（见 `reannounceTools`）
            await NearMCPRegister.reannounceTools()
        }
    }

    /// 取消（主人中途想停）
    func cancel() {
        job?.cancel()
        pump?.cancel()
        job = nil
        pump = nil
        scanning = false
        inodeProgress = nil
        NearWorseQuery.scanProgress = nil
    }

    /// 开关关掉时清结果 —— 留着会让人以为还能用
    func clear() {
        cancel()
        containers = []
        trail = []
        scanError = nil
        scannedAt = nil
        NearWorseQuery.persistSnapshot([])
    }

    static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: d)
    }
}
