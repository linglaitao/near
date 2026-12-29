import Foundation
import Darwin

/// near 里的本机引擎。
///
/// 跟 dsh-Go 那套比，这里是精简过的：不碰 Linux 环境（iOS 上也用不上）、
/// 不做手机操控、不搞安全模式。就干三件事：
///   1. 把随包的 runtime.zip 解到沙盒里
///   2. dlopen DshNodeHost，调 dsh_host_start 把 Node 拉起来
///   3. 轮询 dsh_host_state，等它报 running，把 baseUrl / token 拿出去
///
/// 引擎起来之后会自己开一个 HTTP 服务，对话、插件、工具全走那个口。
final class NearEngine: ObservableObject {

    static let shared = NearEngine()

    enum Phase: String {
        case idle
        case notInstalled
        case installing
        case installed
        case starting
        case running
        case stopping
        case error

        var label: String {
            switch self {
            case .idle: return "没动"
            case .notInstalled: return "没装"
            case .installing: return "正在解压"
            case .installed: return "装好了"
            case .starting: return "正在启动"
            case .running: return "跑着"
            case .stopping: return "正在停"
            case .error: return "出错了"
            }
        }
    }

    // MARK: - 对外状态（全部 @Published，界面直接吃）

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var baseUrl: String?
    @Published private(set) var token: String?
    @Published private(set) var lastError: String?
    @Published private(set) var installedVersion: String?
    @Published private(set) var nodeVersion: String?
    @Published private(set) var installProgress: Double = 0
    @Published private(set) var installNote: String = ""

    var onChange: (() -> Void)?

    // MARK: - 内部

    private let queue = DispatchQueue(label: "near.engine")
    private var native: NativeEngine?
    private var installer: RuntimeInstaller?
    private var archive: RuntimeArchive?
    private var pollTimer: Timer?
    /// 轮询了几轮。到 120（≈60 秒）还没 running 就在界面上说一句，
    /// 别让「正在启动」无限转下去
    private var pollCount = 0
    private var requestedStop = false
    // 只重启已确认退出的宿主。限制短时间内的崩溃重启次数，手动停止不触发。
    private var restarts: [Date] = []
    private var lastHeapRetry: Date?
    private var retryID = UUID()

    private let fm = FileManager.default

    // MARK: - 路径

    private var support: URL {
        let u = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("near-engine", isDirectory: true)
        try? fm.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    private var engineBase: URL { support.appendingPathComponent("runtime", isDirectory: true) }
    private var cacheDir: URL { support.appendingPathComponent("cache", isDirectory: true) }

    /// guest 必须是 DshNodeHost 认的那套固定布局，它一进来就检查：
    ///
    ///   guest/root/            ← HOME 必须以 /root 结尾
    ///   guest/root/.dsh/       ← DSH_HOME 必须正好等于 $HOME/.dsh
    ///   guest/root/workspace/  ← 工作区必须以 /root/workspace 结尾
    ///
    /// 这三条写死在 runtime/ios/storage/relocate.mjs 的 migrateContainerPaths() 里：
    ///   !userHome.endsWith('/root') ||
    ///   home !== join(userHome, '.dsh') ||
    ///   !directory.endsWith('/root/workspace')
    /// 任何一条不满足就 refuse('untrusted native home layout')，
    /// 由 DshNodeHost 翻成那句 "Relocation requires the fixed iOS guest layout"。
    ///
    /// 之前把 home / workspace 各自摊在 support 底下，等于三条全踩，
    /// 所以真机上永远是这一句 —— 不是内存布局问题，是目录结构问题
    private var guestDir: URL { support.appendingPathComponent("guest", isDirectory: true) }
    private var guestRoot: URL { guestDir.appendingPathComponent("root", isDirectory: true) }
    private var dshHome: URL { guestRoot.appendingPathComponent(".dsh", isDirectory: true) }
    /// **给 MCP 登记用：DSH_HOME 的绝对路径（realpath 过）。**
    ///
    /// 0.2.2-rc.1 的引擎里没有 `mcp-manager` 这个 settings 域，MCP server 的
    /// 唯一登记处是 profile / home 的 `cordis.patch.yml`。home 级那份落在这里：
    /// `$DSH_HOME/cordis.patch.yml`（引擎 `readProfilePatches` 会读它，
    /// 而且它不在 `--from-default-profile` 会重建的 profile 目录里，重启不丢）
    var dshHomePath: String { real(dshHome).path }
    private var workspace: URL { guestRoot.appendingPathComponent("workspace", isDirectory: true) }

    /// **会话的工作目录必须是这个**，不是 iOS 的 Documents。
    ///
    /// 引擎里的虚拟 shell 有一份「授权工作区」白名单，构造的时候就把
    /// `guest/root/workspace` 写进去了；App 这边却把 `session/create` 的 cwd
    /// 传成 Documents —— 两个路径不在同一个空间，于是不管换成哪个目录，
    /// bash 都回 `EACCES: 工作目录不在授权工作区内`。
    /// 文件读写之所以不受影响，是因为它们走的是另一条 fs 链路。
    ///
    /// 用 realpath 后的路径（`/private/var/…`）：引擎那边比较前也会 realpath，
    /// 不归一化就会误判
    var workspacePath: String { real(workspace).path }

    // 仅迁移版的宿主授权窗口，随首次启动计时。更新或重启不续期，
    // 不改会话目录、引擎 profile、DSH 文件策略或 Linux 挂载点。
    private func addMigrationWindow(to env: inout [String: String]) {
        let key = "near.guestMigration30.expires"
        let defaults = UserDefaults.standard
        let deadline: Date
        if let existing = defaults.object(forKey: key) as? Date {
            deadline = existing
        } else {
            deadline = Date().addingTimeInterval(7 * 24 * 3600)
            defaults.set(deadline, forKey: key)
        }
        // 即使迁移窗口已过，也要提供可信根路径。shell 逐次检查引擎实际批给当前命令的模式。
        env["NEAR_GUEST_MIGRATION_ROOT"] = real(guestRoot).path
        env["NEAR_GUEST_MIGRATION_UNTIL"] = String(Int64(deadline.timeIntervalSince1970 * 1000))
    }

    /// 宿主除了 .dsh 和 workspace，还硬性要求 $HOME/.agents 存在（host_core.cpp 的
    /// `expected_agents = user_home + "/.agents"`，四条 layout 路径都得真实存在且不是符号链接）。
    /// 以前放在 support/agents，等于这一条也没满足
    private var agentsHome: URL { guestRoot.appendingPathComponent(".agents", isDirectory: true) }
    /// linux 数据目录不能落进 guest 里。host_core.cpp 的检查是三条同时成立才行：
    ///
    ///   linux != root && !linux.hasPrefix(root + '/') && !root.hasPrefix(linux + '/')
    ///   （root 依次取 runtime_root 和 guest_root）
    ///
    /// 也就是说它必须和 runtime、guest **互不包含**。上一版放在 guest/root/linux，
    /// 落在 guest_root 底下，正好踩第一条，报 ERR_OHOS_LINUX_DIRECTORY
    /// 「Linux data must be separate from the runtime and host workspace」
    private var linuxTools: URL { support.appendingPathComponent("linux", isDirectory: true) }

    /// relocate.mjs 里有 `await fs.realpath(home) !== home` 这道检查，
    /// iOS 沙盒的 /var 是个指向 /private/var 的符号链接，不解析过去就会被判
    /// "untrusted native home layout"
    ///
    /// 这里用 POSIX realpath 而不是 URL.resolvingSymlinksInPath()：
    /// 后者在路径不存在、或者只有中间某一段是链接时，经常原样返回，
    /// 等于没解析 —— native 层照样说「被符号链接重定向了」
    private func real(_ u: URL) -> URL {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        if realpath(u.path, &buf) != nil {
            return URL(fileURLWithPath: String(cString: buf))
        }
        return u.resolvingSymlinksInPath()
    }

    /// 随包的那份 runtime.zip
    private var payloadURL: URL? {
        if let u = Bundle.main.url(forResource: "engine-runtime", withExtension: "zip") { return u }
        // 有的 build 阶段会把它留在 Frameworks 里
        if let fw = Bundle.main.privateFrameworksPath {
            let u = URL(fileURLWithPath: fw).appendingPathComponent("runtime.zip")
            if fm.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    private init() {}

    // MARK: - 安装

    private func loadArchive() throws -> RuntimeArchive {
        if let a = archive { return a }
        guard let url = payloadURL else {
            throw EngineFailure("ios_payload_missing", "App 里没有运行时载荷（engine-runtime.zip）。")
        }
        let a = try RuntimeArchive(url: url)
        archive = a
        return a
    }

    /// 装到沙盒。已经装过同版本的会直接跳过（RuntimeInstaller 自己会比对 sha256）
    func install(completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self = self else { return }
            do {
                try self.prepareDirs()
                let arc = try self.loadArchive()
                self.setPhase(.installing)
                let inst = RuntimeInstaller(base: self.engineBase)
                self.installer = inst
                self.onMain { self.installProgress = 0; self.installNote = "读清单" }
                try inst.install(arc) { step, done, total in
                    let p = total == 0 ? 1 : Double(done) / Double(total)
                    self.onMain {
                        self.installProgress = p
                        self.installNote = step
                    }
                }
                self.onMain {
                    self.installedVersion = arc.manifest.runtimeVersion
                    self.nodeVersion = arc.manifest.nodeVersion
                }
                self.setPhase(.installed)
                DispatchQueue.main.async { completion(.success(())) }
            } catch {
                self.fail(error)
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    /// **给 NearMCPPatch 提前建目录用。**
    ///
    /// patch 落在 `$DSH_HOME/cordis.patch.yml`，而 `dshHomePath` 走的是 realpath ——
    /// 目录不存在时 realpath 会退回「未解析」那条路径，写进去的位置就跟引擎
    /// 真正读的不是同一个（iOS 沙盒里 /var 是 /private/var 的软链）。
    /// 所以「写 patch」之前必须先把这个目录树建出来
    func prepareForMCPPatch() {
        try? prepareDirs()
    }

    private func prepareDirs() throws {
        for d in [engineBase, guestDir, guestRoot, dshHome, workspace,
                  agentsHome, cacheDir, linuxTools] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        var v = URLResourceValues()
        v.isExcludedFromBackup = true
        var base = engineBase
        try? base.setResourceValues(v)

        // **不要再往 workspace/AGENTS.md 里写东西。**
        //
        // 试过一次：把「攻击可视化协议」写进那个文件，想让模型知道要吐 `@@EV`。
        // 结果它是**全局**的 —— 所有会话都吃到了，普通聊天上来也让你「提目标」、
        // 说「锁死在本机」。把日常对话污染了。
        //
        // 只保留清理：之前写进去的那一份得删掉，不然手机上会一直脏着
        removeLegacyInstructions()

        // **把 MCP 登记写进 home patch。**
        //
        // 0.2.2-rc.1 的引擎没有 `mcp-manager` settings 域，MCP 客户端只能从
        // `$DSH_HOME/cordis.patch.yml` 来。这一笔必须在 native.begin 之前落盘——
        // 引擎只在 boot 时读一次，晚一步就得等下一次重启。
        // 端口还没定（0）就跳过：MCP 服务 ready 时会再写一遍
        let port = NearMCPServer.shared.port
        if port > 0 {
            _ = NearMCPPatch.ensure(port: port)
        }
    }

    /// 删掉以前误写进工作区的 `AGENTS.md`。
    ///
    /// 只删**我们写的那一份**（开头有 marker），用户自己写的原样留着。
    /// 这个函数留着长期有效：老用户手机上那份不会自己消失
    private func removeLegacyInstructions() {
        let target = workspace.appendingPathComponent("AGENTS.md")
        guard let text = try? String(contentsOf: target, encoding: .utf8) else { return }
        guard text.contains("自动生成，别手改") || text.contains("攻击控制台") else { return }
        try? fm.removeItem(at: target)
        NSLog("near-engine: 已清理以前误写进 workspace 的 AGENTS.md")
    }

    /// 重置运行环境：停引擎 → 把 runtime 目录整个删掉 → 重新解包 → 重新起。
    /// 设置里那个红色「重置运行环境」走这里，以前它点了没反应
    func resetRuntime() {
        stop()
        queue.async { [weak self] in
            guard let self = self else { return }
            try? self.fm.removeItem(at: self.engineBase)
            self.onMain {
                self.installedVersion = nil
                self.nodeVersion = nil
                self.installProgress = 0
                self.installNote = ""
            }
            self.setPhase(.idle)
            DispatchQueue.main.async {
                self.install { result in
                    guard case .success = result else { return }
                    self.start { _ in }
                }
            }
        }
    }

    // MARK: - 启动

    func start(completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self = self else { return }
            do {
                try self.prepareDirs()
                // 没装过就先装
                let inst = RuntimeInstaller(base: self.engineBase)
                self.installer = inst
                if (try? inst.installed()) == nil || inst.interrupted {
                    let arc = try self.loadArchive()
                    self.setPhase(.installing)
                    try inst.install(arc) { step, done, total in
                        let p = total == 0 ? 1 : Double(done) / Double(total)
                        self.onMain {
                            self.installProgress = p
                            self.installNote = step
                        }
                    }
                    self.onMain {
                        self.installedVersion = arc.manifest.runtimeVersion
                        self.nodeVersion = arc.manifest.nodeVersion
                    }
                }

                guard let installed = try inst.installed() else {
                    throw EngineFailure("ios_install_required", "运行时没装全，请重试。")
                }
                self.onMain {
                    self.installedVersion = installed.runtimeVersion
                    self.nodeVersion = installed.nodeVersion
                }

                self.onMain {
                    self.retryID = UUID()
                    self.lastError = nil
                    self.pollCount = 0
                    self.setPhase(.starting)
                }
                self.requestedStop = false
                if self.native == nil {
                    self.native = try NativeEngine()
                }

                // 已存活的进程可能正写插件清单。先确认它已退出，再清上一次的残留锁。
                let hostPhase = self.native?.currentState()["phase"] as? String
                if hostPhase == "running" || hostPhase == "starting" {
                    self.beginPolling()
                    DispatchQueue.main.async { completion(.success(())) }
                    return
                }
                if hostPhase == "stopping" {
                    throw EngineFailure("ios_host_stopping", "引擎还在停止，请稍后再启动。")
                }
                let cleared = NearEngineLocks.clearAll(dshHome: self.real(self.dshHome).path)
                if cleared > 0 { NSLog("near-engine: 清掉 \(cleared) 个残留的 profile 写锁") }
                var env: [String: String] = [:]
                // HOME / TMPDIR / DSH_HOME / DSH_AGENTS_HOME 都不能自己传。
                // host_core.cpp 的 ProtectedEnv() 把它们列成保护项，传进来直接抛
                // ERR_OHOS_HOST_ENV「Environment cannot override host startup inputs」。
                // 这四样宿主会用 guest_root 和 cache_dir 自己算好再塞给 Node，
                // 我们只要把目录建对，别在这插一手
                env["TZ"] = TimeZone.current.identifier
                self.addMigrationWindow(to: &env)
                // 引擎自己也要一把 key —— 不然一轮对话直接 MISSING_CREDENTIAL。
                // 跟云端共用钥匙串里那把。名字带 KEY，宿主会把它记进 secrets_，
                // 日志里出现时自动打码
                let key = ChatService.shared.apiKey
                if !key.isEmpty, !key.hasPrefix("__") {
                    env["DEEPSEEK_API_KEY"] = key
                }

                try self.native?.begin(
                    runtime: self.real(inst.root).path,
                    guest: self.real(self.guestDir).path,
                    home: self.real(self.dshHome).path,
                    cache: self.real(self.cacheDir).path,
                    linuxDirectory: self.real(self.linuxTools).path,
                    workspace: self.real(self.workspace).path,
                    env: env
                )

                self.beginPolling()
                DispatchQueue.main.async { completion(.success(())) }
            } catch let failure as EngineFailure where Self.isAlreadyRunning(failure) {
                // **引擎还活着不算失败。** 宿主抱怨「已经有引擎在跑」的时候，
                // 正确反应是「接上它」，不是把界面打成 error。
                // 先把 state 读一遍拿 baseUrl / token；拿不到就一直轮询等它给
                NSLog("near-engine: 宿主说引擎还在跑（\(failure.code)），改为接手")
                self.requestedStop = false
                self.onMain { self.lastError = nil }
                self.setPhase(.starting)
                self.beginPolling()
                DispatchQueue.main.async { completion(.success(())) }
            } catch {
                self.fail(error)
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    /// 这条错是不是「宿主里已经有引擎在跑」。
    ///
    /// 宿主拿 `ERR_IOS_HOST_START` + `The engine is still running` 报这件事
    /// （字符串编在 DshNodeHost.framework 里）。两种都认，别只看 code ——
    /// 万一以后 code 改了，那句话还在
    private static func isAlreadyRunning(_ failure: EngineFailure) -> Bool {
        if failure.code == "ERR_IOS_HOST_START" && failure.message.contains("still running") {
            return true
        }
        return failure.message.contains("engine is still running")
    }

    func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.requestedStop = true
            self.setPhase(.stopping)
            self.native?.stop()
            self.onMain {
                self.retryID = UUID()
                self.stopPolling()
                self.baseUrl = nil
                self.token = nil
            }
            self.setPhase(.installed)
        }
    }

    // stop 是异步请求。确认旧宿主退出后才可备份 profile 或重新启动。
    func restartWhenStopped(backupName: String? = nil, completion: @escaping (Result<Void, Error>) -> Void) {
        stop()
        queue.async { [weak self] in
            guard let self else { return }
            for _ in 0..<50 {
                let phase = self.native?.currentState()["phase"] as? String
                if let phase, ["idle", "exited", "stopped", "error"].contains(phase) {
                    if let backupName {
                        do {
                            let destination = self.support.appendingPathComponent("backups", isDirectory: true)
                            try self.fm.createDirectory(at: destination, withIntermediateDirectories: true)
                            guard self.real(destination).path == self.real(self.support).appendingPathComponent("backups").path,
                                  try self.dshHome.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                                throw EngineStateFailure("备份目录或 .dsh 是链接，已取消导入")
                            }
                            let name = (backupName as NSString).lastPathComponent
                            let copy = destination.appendingPathComponent(name, isDirectory: true)
                            let temporary = destination.appendingPathComponent(name + ".partial", isDirectory: true)
                            try self.fm.copyItem(at: self.dshHome, to: temporary)
                            try self.fm.moveItem(at: temporary, to: copy)
                            NearLog.log("migration", "已备份当前 .dsh · \(name)")
                        } catch {
                            self.start { _ in completion(.failure(error)) }
                            return
                        }
                    }
                    self.start(completion: completion)
                    return
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
            self.onMain { completion(.failure(EngineFailure("ios_host_stopping", "引擎尚未退出，请稍后重试"))) }
        }
    }

    // MARK: - 轮询 state

    private func beginPolling() {
        DispatchQueue.main.async { [weak self] in
            self?.stopPolling()
            let t = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                self?.tick()
            }
            self?.pollTimer = t
        }
    }

    /// Timer.invalidate() 只在自己所属的 runloop 线程上有效。
    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// 通道失败、切网、回前台时重新读取宿主，不能把首次 ready 当成永久有效。
    func recheck() {
        onMain {
            if self.phase == .running || self.phase == .starting { self.tick() }
        }
    }

    private func tick() {
        queue.async { [weak self] in
            guard let self, !self.requestedStop, let native = self.native else { return }
            let state = native.currentState()
            let raw = state["phase"] as? String ?? ""
            let message = (state["errorMessage"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            // dsh_host_drain 消费宿主的有界队列。必须在下一次 begin 替换宿主前读取。
            let tail = (raw == "error" || raw == "exited" || raw == "idle") ? native.outputTail() : []
            self.onMain {
                guard self.phase == .running || self.phase == .starting else { return }
                if raw == "running", let base = state["baseUrl"] as? String,
                   let token = state["token"] as? String, !token.isEmpty,
                   let port = URLComponents(string: base)?.port, (1...65535).contains(port) {
                    self.stopPolling()
                    self.pollCount = 0
                    guard self.phase != .running || self.baseUrl != base || self.token != token else { return }
                    if self.phase == .running { EngineChatService.shared.disconnect() }
                    self.baseUrl = base
                    self.token = token
                    self.lastError = nil
                    self.setPhase(.running)
                    return
                }
                if raw == "error" || raw == "exited" || (raw == "idle" && self.phase == .running) {
                    self.stopPolling()
                    let exit = state["exitCode"] as? Int
                    let hitLimit = tail.contains { $0.contains("ERR_IOS_HOST_HEAP_LIMIT") }
                    let heap = exit == 70 || hitLimit
                    NearLog.log("engine", "宿主 \(raw) · exit=\(exit.map { String($0) } ?? "-") · 退出前 \(tail.count) 行")
                    for line in tail { NearLog.log("engine.tail", line) }
                    self.baseUrl = nil
                    self.token = nil
                    let code = exit.map { "（退出码 \($0)）" } ?? ""
                    let now = Date()
                    let repeated = heap && (self.lastHeapRetry.map { now.timeIntervalSince($0) < 120 } ?? false)
                    if heap {
                        let explanation = hitLimit ? "本机引擎已达到内存上限" : "本机引擎疑似达到内存上限"
                        self.lastError = explanation + code + (repeated ? "，已暂停自动重启，可手动重连" : "")
                    } else {
                        self.lastError = message ?? "本机引擎已退出" + code
                    }
                    self.setPhase(.error)
                    self.restarts.removeAll { now.timeIntervalSince($0) > 60 }
                    guard !repeated, self.restarts.count < 2 else {
                        NearLog.log("engine", "连续退出，暂停自动重启")
                        return
                    }
                    if heap { self.lastHeapRetry = now }
                    self.restarts.append(now)
                    let delay = self.restarts.count * 2
                    let id = self.retryID
                    NearLog.log("engine", "\(delay) 秒后尝试自动重启")
                    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self] in
                        guard let self, self.phase == .error, self.retryID == id else { return }
                        self.start { _ in }
                    }
                    return
                }
                if self.phase == .running, !raw.isEmpty {
                    self.baseUrl = nil
                    self.token = nil
                    self.setPhase(.starting)
                    self.beginPolling()
                }
                if self.phase == .starting {
                    self.pollCount += 1
                    if self.pollCount == 120 {
                        self.lastError = "启动超时，60 秒内未取得有效的本机端口和凭证（\(raw)）"
                    }
                }
            }
        }
    }

    // MARK: - 状态变更
    /// @Published 只能在主线程赋值，后台一改就崩
    private func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread { block() }
        else { DispatchQueue.main.async(execute: block) }
    }

    private func setPhase(_ p: Phase) {
        onMain {
            self.phase = p
            NearLog.log("engine", "phase -> \(p.rawValue) base=\(self.baseUrl ?? "-") err=\(self.lastError ?? "-")")
            self.onChange?()
        }
    }

    private func fail(_ e: Error) {
        let msg = (e as? EngineFailure)?.message ?? e.localizedDescription
        onMain { self.lastError = msg }
        setPhase(.error)
    }

    private func notify() {
        onMain { self.onChange?() }
    }

    /// 引擎给的 HTTP 头，比如 ["Authorization": "Bearer xxx"]
    var authHeaders: [String: String] {
        guard let t = token else { return [:] }
        return ["Authorization": "Bearer \(t)"]
    }
}

// MARK: - 原生入口

/// dsh_host_* 那几个 C 符号。名字和签名跟 DshNodeHost.framework 导出的一致。
private final class NativeEngine {

    private typealias Start = @convention(c) (
        UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>,
        UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>, Int32,
        UnsafePointer<UnsafePointer<CChar>?>?, UnsafePointer<UnsafePointer<CChar>?>?,
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
    ) -> Int32

    private typealias Stop = @convention(c) () -> Void
    private typealias ObserveLifecycle = @convention(c) (Int32, Int32) -> Void
    private typealias Text = @convention(c) () -> UnsafeMutablePointer<CChar>?
    private typealias Free = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void

    let frameworks: String
    private let library: UnsafeMutableRawPointer
    private let start: Start
    private let stopEngine: Stop
    private let observeLifecycle: ObserveLifecycle
    private let state: Text
    private let drain: Text?
    private let free: Free

    init() throws {
        guard let fw = Bundle.main.privateFrameworksPath else {
            throw EngineFailure("ios_native_unavailable", "App 里没有 Frameworks 目录。")
        }
        frameworks = fw

        // NodeMobile 得先全局进去：DshNodeHost 靠它解析 node:: 那堆符号
        let nodePath = fw + "/NodeMobile.framework/NodeMobile"
        if dlopen(nodePath, RTLD_NOW | RTLD_GLOBAL) == nil {
            let d = dlerror().map { String(cString: $0) } ?? ""
            throw EngineFailure("ios_native_unavailable", "NodeMobile 加载失败：\(d)")
        }

        let hostPath = fw + "/DshNodeHost.framework/DshNodeHost"
        guard let lib = dlopen(hostPath, RTLD_NOW | RTLD_GLOBAL) else {
            let d = dlerror().map { String(cString: $0) } ?? ""
            throw EngineFailure("ios_native_unavailable", "DshNodeHost 加载失败：\(d)")
        }
        library = lib

        func sym<T>(_ name: String, _ type: T.Type) throws -> T {
            guard let p = dlsym(lib, name) else {
                throw EngineFailure("ios_native_unavailable", "引擎缺少符号 \(name)。")
            }
            return unsafeBitCast(p, to: type)
        }

        start = try sym("dsh_host_start", Start.self)
        stopEngine = try sym("dsh_host_stop", Stop.self)
        observeLifecycle = try sym("dsh_host_set_lifecycle", ObserveLifecycle.self)
        state = try sym("dsh_host_state", Text.self)
        drain = try? sym("dsh_host_drain", Text.self)
        free = try sym("dsh_host_free", Free.self)
    }

    func begin(runtime: String, guest: String, home: String, cache: String,
               linuxDirectory: String, workspace: String, env: [String: String]) throws {
        let keys = env.keys.map { strdup($0) }
        let values = env.keys.map { strdup(env[$0] ?? "") }
        defer {
            keys.forEach { Foundation.free($0) }
            values.forEach { Foundation.free($0) }
        }

        var code: UnsafeMutablePointer<CChar>?
        var message: UnsafeMutablePointer<CChar>?
        let keyPtr = keys.map { UnsafePointer<CChar>($0) }
        let valPtr = values.map { UnsafePointer<CChar>($0) }

        let rc = keyPtr.withUnsafeBufferPointer { kb in
            valPtr.withUnsafeBufferPointer { vb in
                start(runtime, guest, home, cache, frameworks, linuxDirectory, workspace,
                      Int32(env.count), kb.baseAddress, vb.baseAddress, &code, &message)
            }
        }

        if rc != 0 {
            let msg = message.map { String(cString: $0) } ?? "引擎启动失败"
            let c = code.map { String(cString: $0) } ?? "ios_native_start"
            free(code)
            free(message)
            throw EngineFailure(c, msg)
        }
        // 生命周期先报「前台」，不然后台策略会把刚起来的引擎当成挂起
        observeLifecycle(1, 0)
    }

    func stop() { stopEngine() }

    // 与 dsh_host_state 相同的无参、返回宿主分配的 JSON 字符串的 ABI。
    // 不能重定向进程级 stderr，否则 UIKit 和其他 SDK 的日志也会进入导出文件。
    func outputTail() -> [String] {
        guard let drain, let p = drain() else { return [] }
        defer { free(p) }
        let data = Data(bytes: p, count: strlen(p))
        return EngineOutputTail.decode(data)
    }

    func currentState() -> [String: Any] {
        guard let p = state() else { return [:] }
        defer { free(p) }
        let s = String(cString: p)
        guard let d = s.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }
}
