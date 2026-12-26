import Foundation

// MARK: - worse_query 那套（纯 Swift 版）
//
// **为什么从零写，而不是把 `_erosion/Erosion/Exploits/worse_query.m` 搬进来**：
// 那份是 **GPL-3.0-or-later**（`worse_query.m:12-15` 的版权头）。near 要开源，
// 把 GPL 的 .m 链进来等于**整个 near 变 GPL**，不是「这个文件 GPL」。
// 而这里用到的只是 **Apple 的私有 API 名字和参数** —— 接口不是谁的版权物，
// 照着签名表自己写一遍，许可自由度就保住了。
//
// 签名与常量值**逐字照抄自实测过的两份实现**（不是猜的）：
//   · `_wq/WQManager/WQManager/WQAccess.m:135-145`（typedef 与 dlsym）
//   · `_wq/WQManager/WQManager/WQAccess.m:178-182`（常量）
//   · `_erosion/Erosion/Exploits/worse_query.m:96-153`（调用顺序）
//
// **机制的第③步是命门：必须把 Caches 换成指向目标路径的软链。**
//
// 不换的话，`get_single_result` 拿到的是 near **自己**容器，`copy_sandbox_token`
// 发出来的也是自己容器的访问权 —— 那本来就不需要私有 API，整条路白走。
// 我第一版跳过了这一步（怕弄坏自己的 Caches），结果就是「看着有 token、
// 其实什么都没破开」，比不写更糟。
//
// 现在真做了，但**加了三层保险**（`worse_query.m` 原版只是删了重建，
// 原 Caches 内容直接丢）：
//   ① 交换前把 Caches 整个**改名**成 `.wq-caches-preserved`，不删
//   ② 交换过程写在 marker 文件里（带 inode），下次启动能判出「上次没换回来」
//   ③ `defer` 保证**无论怎么退**都要换回来；换不回来就把路径报给界面
//
// **仍然不做**：枚举别人的容器、写/删别人的文件、给模型开门。
// 那三样要先有许可结论和完整崩溃安全层（WQManager 那套 35KB），不在这轮。
// **这个 enum 不标 `@available(iOS 16.0, *)`。**
//
// 里面用的全是 iOS 16 就有的东西（dlopen / dlsym / FileManager / NSLock），
// 标了不会有任何收益，只会让每个引用它的地方都得包一层 `if #available` ——
// 而漏包一处就是编不过。这一版第一次云端构建就栽在这儿：
// `SandboxPage` 标了 @available、引用它的 `SettingsView` 没标。
//
// **能不能跑由运行时判断**（`versionIssue()` / `availability()`），
// 不是靠编译期可用性标注 —— 因为这两件事本来就不是一回事：
// 符号在不在、系统版本封没封，都是运行时才知道的。
enum NearWorseQuery {

    /// **期望的 group 名**（`Near.entitlements` 里写的那个，仅供参考）。
    ///
    /// **真正的 group 必须从签名里现读，不能用这个常量。**
    ///
    /// 栽过：主人自签的 p12 里带了 5 个 group，**没有** `group.com.near.app.WQ`
    /// —— 因为那个名字得在描述文件的 App Groups 白名单里、且签名时被保留。
    /// 我们写死这个常量，`containerURL(forSecurityApplicationGroupIdentifier:)`
    /// 就必然返回 nil，整条路在第一行断掉：扫不到容器、也读不了任何文件。
    ///
    /// WQManager 自己就是现读的（`WQAccess.m:86-101`）：
    ///   · `SecTaskCopyValueForEntitlement` 取出**签名里全部** app group
    ///   · 逐个 `containerURL(...)` 试，**第一个能打开的**就是它要用的那个
    /// 所以这里照它做：`resolvedGroupID` 现算，`groupID` 只当「首选」提示
    static let groupID = "group.com.near.app.WQ"

    /// 签名里声明了的全部 app group（`SecTask` 读不到时退回扫 Mach-O 签名段）
    ///
    /// **缓存住。** 这一串进程生命周期里不会变，而 `grantAccess`（每次
    /// `container_ls` / `container_read` 都走它）→ `resolvedGroupID` → 这里
    /// → `NearSandboxProbe.measure()` 里有 `dlopen(RTLD_NOW)` + 8 个 `dlsym`
    /// + `dlclose`：模型每读一个文件就重载再卸载一次一份私有 dylib。
    /// 主线程上这一下是几十毫秒，连着读几个文件就是肉眼可见的顿
    private static let signedGroupsCache: [String] = NearSandboxProbe.measure().signedGroups
    static var signedGroupIDs: [String] { signedGroupsCache }

    /// 真正拿来申请扩展的那个 group：**先在签名名单里挑，再挑容器能打开的**。
    ///
    /// 顺序照 `WQAccess.m:93-101`：
    ///   ① 签名白名单里有 `group.com.near.app.WQ` → 优先用它
    ///   ② 否则用「容器能打开」的第一个（交换 Caches 那条路必须能打开）
    ///   ③ 都不能打开就退第一个名字 —— 容器可能根本不存在，
    ///      `swap` 会当场给 `Library/Caches` 建符号链接，不靠系统先建好
    ///
    /// - Returns: nil = 签名里一个 group 都没有，这条路彻底不通
    static var resolvedGroupID: String? {
        let signed = signedGroupIDs
        if signed.isEmpty { return nil }
        if signed.contains(groupID) { return groupID }
        let fm = FileManager.default
        // ② 能打开容器的优先（省一步，也说明这个 group 真被系统认了）
        for g in signed where fm.containerURL(forSecurityApplicationGroupIdentifier: g) != nil {
            return g
        }
        // ③ 都打不开：容器可能压根没建，`swap` 会自己建链
        return signed.first
    }

    private static let managerPath = "/usr/lib/system/libsystem_containermanager.dylib"

    // MARK: 私有符号的 C 签名
    //
    // 全部照 `WQAccess.m:135-145` 的 typedef 一一对齐。
    // **Swift 里没有这些声明**（SDK 里没有头文件），只能 dlsym + unsafeBitCast
    //
    // `xpc_object_t` **不能用那个名字**：iOS SDK 里没有 `XPC` module，
    // `import XPC` 直接 `no such module` —— 编挂。这里一律用
    // `UnsafeMutableRawPointer?` 接，反正我们只把指针原样传回去，不解引用

    private typealias CQCreate = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias CQSetU64 = @convention(c) (UnsafeMutableRawPointer?, UInt64) -> Void
    private typealias CQSetIDs = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
    private typealias CQResult = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?
    private typealias CQFree = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias CQToken = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?
    private typealias ExtConsume = @convention(c) (UnsafePointer<CChar>?) -> Int64
    private typealias ExtRelease = @convention(c) (Int64) -> Int32
    /// `xpc_string_create(const char *) -> xpc_object_t`
    private typealias XPCStringCreate = @convention(c) (UnsafePointer<CChar>?) -> UnsafeMutableRawPointer?
    /// `container_query_iterate_results_sync(query, bool(^)(xpc_object_t))`
    ///
    /// 块参数在 Swift 里用 `@convention(block)` 接。**必须返回 true** ——
    /// 返回 false 是「提前停止枚举」，WQManager 那边 `WQAccess.m:1039` 一律
    /// `return true`
    private typealias CQIterate = @convention(c) (UnsafeMutableRawPointer?, @convention(block) (UnsafeMutableRawPointer?) -> Bool) -> Void
    /// `container_object_get_path(xpc_object_t) -> const char *`
    private typealias COGetPath = @convention(c) (UnsafeMutableRawPointer?) -> UnsafePointer<CChar>?

    /// 一组取到的函数指针。缺一个就是 nil
    private struct Symbols {
        let create: CQCreate
        let setClass: CQSetU64
        let setGroups: CQSetIDs
        let setFlags: CQSetU64
        let setPart: CQSetU64
        let single: CQResult
        let free: CQFree
        let copyToken: CQToken
        let consume: ExtConsume
        let release: ExtRelease
        let xpcString: XPCStringCreate
        /// 枚举那两个。**分开判**：只做「申请一次」时不需要它们，
        /// 所以缺了也不算整套不可用（见 `symbols` 的取法）
        let iterate: CQIterate?
        let getPath: COGetPath?
    }

    /// containermanager 的句柄。
    ///
    /// **故意只取一次、不 dlclose**：每次 grant 都要用，反复 dlopen/dlclose
    /// 会让之前取到的函数指针失效
    private static let handle: UnsafeMutableRawPointer? = dlopen(managerPath, RTLD_NOW | RTLD_LOCAL)

    private static let symbols: Symbols? = {
        guard let h = handle else { return nil }
        func sym<T>(_ name: String, _ type: T.Type) -> T? {
            guard let p = dlsym(h, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }
        // `sandbox_extension_consume` / `release` 不在这个 dylib 里，走全局符号表
        guard let selfHandle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(selfHandle) }
        func global<T>(_ name: String, _ type: T.Type) -> T? {
            guard let p = dlsym(selfHandle, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }
        guard let c = sym("container_query_create", CQCreate.self),
              let sc = sym("container_query_set_class", CQSetU64.self),
              let sg = sym("container_query_set_group_identifiers", CQSetIDs.self),
              let sf = sym("container_query_operation_set_flags", CQSetU64.self),
              let sp = sym("container_query_operation_set_part", CQSetU64.self),
              let si = sym("container_query_get_single_result", CQResult.self),
              let fr = sym("container_query_free", CQFree.self),
              let ct = sym("container_copy_sandbox_token", CQToken.self),
              let con = global("sandbox_extension_consume", ExtConsume.self),
              let rel = global("sandbox_extension_release", ExtRelease.self)
        else { return nil }
        // `xpc_string_create` 也在全局符号表里（libxpc 已链进所有 App）
        guard let xs = global("xpc_string_create", XPCStringCreate.self) else { return nil }
        return Symbols(create: c, setClass: sc, setGroups: sg, setFlags: sf,
                       setPart: sp, single: si, free: fr, copyToken: ct,
                       consume: con, release: rel, xpcString: xs,
                       // **枚举这两个是可选**：不给它俩也能做「申请一次」，
                       // 只是不能列清单。缺了就在 `listContainers()` 里如实说
                       iterate: sym("container_query_iterate_results_sync", CQIterate.self),
                       getPath: sym("container_object_get_path", COGetPath.self))
    }()

    // MARK: 常量
    //
    // **抄错一位就废**，尤其是两组 flags 只差一个 0 的位置

    /// container class：7 = App Group
    private static let classAppGroup: UInt64 = 7
    /// part：3 = Library/Caches
    private static let partLibraryCaches: UInt64 = 3
    /// flags 标准组
    private static let flagsStandard: UInt64 = 0x0000008000000000
    /// flags 备用组（**比上面多一个 0 在前面**）
    private static let flagsAlternate: UInt64 = 0x0000000800000000

    // MARK: 结果

    /// 一次申请的结果。**如实分档，不许含糊**
    enum Outcome {
        /// 拿到 token，而且 `open()` 回读也通了
        case granted(handle: Int64)
        /// 拿到 token，但 open 还是 EPERM —— token 是真的、这条路没通
        case tokenButDenied(handle: Int64)
        /// 符号缺了 / dylib 拉不起来
        case unavailable(String)
        /// 其它失败（返回码含义见 `describe`）
        case failed(code: Int64, why: String)

        var ok: Bool { if case .granted = self { return true }; return false }

        /// 给人看的一句话
        var text: String {
            switch self {
            case .granted(let h):
                return "通了：拿到 handle \(h)，open() 回读也成功"
            case .tokenButDenied(let h):
                return "拿到 token（handle \(h)）但 open 回读 EPERM —— 这条路在这台机器上没通"
            case .unavailable(let why):
                return "这套办法在这台机器上不可用：\(why)"
            case .failed(0, let why):
                return why
            case .failed(let code, let why):
                return "失败（返回码 \(code)）：\(why)"
            }
        }
    }

    /// 返回码 → 人话。对照 `WorseQuerySwift.swift:233-250`
    static func describe(_ code: Int64) -> String {
        switch code {
        case -1: return "签名里没有这个 App Group"
        case -2: return "私有符号缺失"
        case -3: return "container_query 建不出来"
        case -4: return "给 Library/Caches 建符号链接失败"
        case -5: return "拿不到 query 结果"
        case -6: return "拿不到 sandbox token"
        case -255: return "路径不存在"
        default: return "未知返回码"
        }
    }

    // MARK: 申请一次
    //
    // **只读、只申请一个已知路径。** 不给模型开门之前，这条只由设置页的
    // 「实测一次」按钮触发
    //
    // - Parameter path: 要访问的容器路径，例如
    //   `/var/mobile/Containers/Data/Application/<uuid>/Documents`
    static func grantAccess(path: String) -> Outcome {
        guard let s = symbols else {
            return .unavailable(handle == nil
                ? "containermanager 拉不起来（这个系统版本可能没有这个 dylib）"
                : "私有符号缺了（系统版本对不上）")
        }
        // group 容器拿不到就是真不可用：后面换软链要靠它
        //
        // **必须用 `resolvedGroupID`（签名里现读的），不能写死常量。**
        // 主人自签的 5 个 group 里没有 `group.com.near.app.WQ` ——
        // 写死就是这一步必挂（`describe(-1)` 那句「签名里没有这个 App Group」）
        guard let gid = resolvedGroupID else {
            return .failed(code: -1, why: "签名里一个 App Group 都没有 —— "
                + "重签把 entitlements 剥掉了；描述文件里得先勾上 App Groups")
        }
        guard let groupRoot = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: gid) else {
            // 走到这儿说明签名里有 gid，但系统没给容器 ——
            // 可以继续（`swap` 会自己建链），但要把这句话带出去
            return .failed(code: -1, why: "签名里有 \(gid)，但系统不给它容器")
        }
        let caches = groupRoot.appendingPathComponent("Library/Caches")
        let preserved = groupRoot.appendingPathComponent(".wq-caches-preserved")

        // **串行**：换 Caches 是全局状态，两个并发调用会互相踩
        // （原版用 pthread_mutex，这里用同一把锁）
        gate.lock()
        defer { gate.unlock() }

        // 上一轮要是有东西没换回来，先收拾干净再动
        let hadLeftovers = recoverIfNeeded(caches: caches, preserved: preserved)

        // **基线：交换之前先打一次目标路径。**
        //
        // 打不开（EPERM）是正常情况 —— 那正是我们要破的那道墙。
        // 要是这会儿就打得开，说明这条路径本来就允许访问（自己容器 / 公开目录），
        // 那么后面「拿到 token 后打开成功」**什么也证明不了**。
        // 这一步就是为了不让假绿混过去
        let baseline = opens(path)

        // 两组 flags 互试。**先标准、再备用** —— WQManager 是 iOS<27 先试备用，
        // 这里跟它反过来是因为主人的机器在 27.x，标准组在那头命中率更高；
        // 两组都失败才是真失败
        //
        // **`lastDenied` 只在末尾用，循环里不许清它。**
        // 我第一版在 `.tokenButDenied` 分支里 `lastToken = h` 紧接着 `lastToken = 0`，
        // 于是末尾那句 `if lastToken > 0` **永远不成立** —— 写了一行永远走不到的路，
        // 而两组都拿到 token 却打不开时，函数会报「没拿到能用的 token」，
        // 把真正的原因（token 有、权限没有）盖掉了
        var lastDenied: Int64 = 0
        var tried = 0
        // **把每一次尝试的失败原因记下来。** 原来这里只有一句「两组 flags 都试过」，
        // 看不出是 token 被拒、open 被拒、还是查不到 —— 主人报了「错误信息粒度不够」
        var attemptNotes: [String] = []
        for flags in [flagsStandard, flagsAlternate] {
            tried += 1
            // ① 交换：把 Caches 改名留存，再建一条指向目标的软链
            let swapped = swap(caches: caches, preserved: preserved, target: path)
            guard swapped.ok else {
                // **没好，也得先试着换回来**，然后如实报「连交换都没成」
                let back = restore(caches: caches, preserved: preserved)
                return .failed(code: -4, why: "[阶段=swap] " + swapped.why
                    + (back.ok ? "" : "；而且换回来也失败了：\(back.why)，重启 App 会收拾"))
            }
            // ② 申请
            let outcome = applyOnce(s, flags: flags, path: path, baseline: baseline)
            // ③ **先换回来，再看结果** —— 顺序不能反。
            // 反了的话「拿到了但换不回来」会先 return，那条 handle 就漏在外面没人 release
            let back = restore(caches: caches, preserved: preserved)
            if case .tokenButDenied(let h) = outcome, back.ok { _ = s.release(h) }
            if !back.ok {
                // 换不回来比拿不到权限更严重：near 自己的 Caches 现在是坏的。
                // 已 consume 的 handle 也在这儿一起放掉，别漏
                if case .granted(let h) = outcome { _ = s.release(h) }
                if case .tokenButDenied(let h) = outcome { _ = s.release(h) }
                return .failed(code: -7, why: "[阶段=restore] Caches 没换回来：\(back.why)。"
                    + "重启 App 会自动收拾"
                    + (hadLeftovers ? "；这一轮之前还有上一轮的残留" : ""))
            }
            switch outcome {
            case .granted(let h):
                return .granted(handle: h)
            case .tokenButDenied(let h):
                lastDenied = h
                attemptNotes.append("flags=\(flags == flagsStandard ? "标准" : "备用"): [阶段=open] 拿到 token 但 open 被拒")
            case .failed(let code, let why):
                attemptNotes.append("flags=\(flags == flagsStandard ? "标准" : "备用"): [阶段=query] code=\(code) \(why)")
            case .unavailable(let why):
                attemptNotes.append("flags=\(flags == flagsStandard ? "标准" : "备用"): [阶段=symbol] \(why)")
            }
        }
        if lastDenied > 0 { return .tokenButDenied(handle: lastDenied) }
        return .failed(code: 0,
                       why: "两组 flags 都试过（\(tried) 次），没拿到能用的 token"
                        + (attemptNotes.isEmpty ? "" : "；" + attemptNotes.joined(separator: "｜")))
    }

    /// 一把锁。换 Caches 期间它是全局独占状态
    private static let gate = NSLock()

    /// 交换 + 申请 + 判真假的单次动作。**不含换回** —— 换回由调用处统一 defer
    ///
    /// **`baseline` 是一道防假绿的证据**：交换前先 open 一次目标路径。
    /// 交换前就打得开，说明这条路径本来就允许访问（自己容器、公开目录），
    /// 那么拿到 token 之后再打开**什么也证明不了** ——
    /// 「本来就能开」和「破开沙盒了」在 fd 上长得一模一样。
    ///
    /// 所以我第一版那个 `if opens(path) { granted }` 是**假的**：
    /// 拿自己容器的路径去测，它会一路报「通了」。这条由自检守着
    private static func applyOnce(_ s: Symbols, flags: UInt64,
                                  path: String, baseline: Bool) -> Outcome {
        guard let query = s.create() else { return .failed(code: -3, why: describe(-3)) }
        defer { s.free(query) }
        s.setClass(query, classAppGroup)
        // group 名要包成 xpc string 交进去。**只借指针，不用解引用**
        //
        // **这里也必须是签名里现读的那个。** 写死常量时 query 会拿一个
        // 签名里不存在的 group 去查 —— 结果是「拿不到 token」，
        // 而真正的原因是名字错了，看起来却像「这套办法失效了」
        guard let gid = resolvedGroupID else {
            return .failed(code: -1, why: "签名里一个 App Group 都没有")
        }
        let ids = gid.withCString { s.xpcString($0) }
        s.setGroups(query, ids)
        s.setPart(query, partLibraryCaches)
        s.setFlags(query, flags)
        guard let result = s.single(query) else { return .failed(code: -5, why: describe(-5)) }
        guard let rawToken = s.copyToken(result) else { return .failed(code: -6, why: describe(-6)) }
        let token = s.consume(rawToken)
        guard token >= 0 else { return .failed(code: -6, why: "consume 回了负数 \(token)") }
        // **取到 token 不等于拿到了权限。**
        // WQManager `WQAccess.m:369-385` 的原话：「A token can also be
        // issued and consumed yet not open the target」——
        // 所以必须紧跟一次 open 判 errno。
        //
        // **只有 EPERM 才算「token 没起作用」**（同 `wq_grant_opens`）：
        // ENOENT（新文件还不存在）/ EACCES（普通权限）都不是沙盒墙，
        // 不能算 denied —— 否则「给新建文件授权」永远失败。
        let e = openErrno(path)
        let opened = (e != EPERM)
        if e == 0 && baseline {
            // **交换前就打得开 → 这次 open 什么也没证明。**
            // 不能报 granted —— 那是在骗人（很可能只是选了个自己本来就有的路径）
            _ = s.release(token)
            return .failed(code: 0, why: "路径原本即可打开，不能据此判断额外授权。请直接检查文稿读取结果。"
                + "如需对照已授权的共享目录，可在「文件」里换一个别的 App 的容器路径再试。")
        }
        if opened { return .granted(handle: token) }
        return .tokenButDenied(handle: token)
    }

    // MARK: 换 Caches 三件套（换 / 换回 / 崩溃后收拾）
    //
    // 名字可能让人以为在搬运数据 —— **其实只是改名**。
    // `Library/Caches` → `.wq-caches-preserved`，然后原位置建一条软链。
    // 换回就是删软链、把那个目录名改回去。全程不复制、不删除内容

    private struct Step {
        var ok: Bool
        var why: String = ""
        static let done = Step(ok: true)
        static func bad(_ w: String) -> Step { Step(ok: false, why: w) }
    }

    /// 把 Caches 换成指向 target 的软链
    private static func swap(caches: URL, preserved: URL, target: String) -> Step {
        let fm = FileManager.default
        // 上一轮的残留还没清掉就别动，不然会把留存的那份覆盖掉
        if fm.fileExists(atPath: preserved.path) {
            return .bad("上一轮的备份还在（\(preserved.lastPathComponent)），先收拾它")
        }
        // ① 先把现有的 Caches 改名留存。**不删** —— 删了内容就真没了
        if isSymlink(caches) {
            // 已经是软链（上一轮没换回）→ 摘掉那条链，别把链当目录改名
            try? fm.removeItem(at: caches)
        } else if fm.fileExists(atPath: caches.path) {
            do {
                try fm.moveItem(at: caches, to: preserved)
            } catch {
                return .bad("留存旧 Caches 失败：\(error.localizedDescription)")
            }
        }
        // ② 建软链。父目录（Library）得先在
        let library = caches.deletingLastPathComponent()
        if !fm.fileExists(atPath: library.path) {
            try? fm.createDirectory(at: library, withIntermediateDirectories: true)
        }
        do {
            try fm.createSymbolicLink(atPath: caches.path, withDestinationPath: target)
        } catch {
            // 建链失败要把留存的那份改回来，别让 Caches 凭空消失
            _ = restore(caches: caches, preserved: preserved)
            return .bad("建软链失败：\(error.localizedDescription)")
        }
        // ③ 落 marker：记「现在是换出去的状态」。进程被杀时下次启动靠它判断
        writeMarker(caches: caches, target: target)
        return .done
    }

    /// 这个路径是不是符号链接。
    ///
    /// **两条路一起判**：`attributesOfItem` 的类型是常规写法；
    /// `destinationOfSymbolicLink` 是兜底 —— 它只在真是链接时成功。
    /// 单靠前者在某些系统版本/文件系统上对悬空链接会返回 nil，
    /// 那时会被当成「不是链接」而去 `moveItem`，把一条链接当目录改名
    private static func isSymlink(_ url: URL) -> Bool {
        let fm = FileManager.default
        if (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil { return true }
        if let a = try? fm.attributesOfItem(atPath: url.path),
           (a[.type] as? FileAttributeType) == .typeSymbolicLink { return true }
        return false
    }

    /// 换回来：删软链 → 把留存的目录改回 `Library/Caches`
    @discardableResult
    private static func restore(caches: URL, preserved: URL) -> Step {
        let fm = FileManager.default
        // 软链先摘掉（不管它指向哪）
        if isSymlink(caches) {
            try? fm.removeItem(at: caches)
        }
        // 留存的改回去
        if fm.fileExists(atPath: preserved.path) {
            // **原位置还有东西时必须挪开，绝不能删。**
            //
            // 这个状态说明账对不上：既有一份「留存」，又有个真实 Caches。
            // 原版这里会直接 remove —— 一旦那份留存是半截的（比如上次在
            // moveItem 中间被杀），主人原本的缓存就**永久没了**。
            // 挪到旁边带时间戳的位置，最坏情况数据还在，他自己能捞
            if fm.fileExists(atPath: caches.path) {
                let side = caches.deletingLastPathComponent()
                    .appendingPathComponent(".wq-caches-conflict-\(Int(Date().timeIntervalSince1970))")
                do {
                    try fm.moveItem(at: caches, to: side)
                } catch {
                    // 连挪都挪不开，那就别拿留存去覆盖了 —— 保持现状并如实说
                    return .bad("原位置有东西挪不开（\(error.localizedDescription)），"
                        + "留存那份没动，需要手工看一眼 \(preserved.path)")
                }
            }
            do {
                try fm.moveItem(at: preserved, to: caches)
            } catch {
                return .bad("改回 Caches 失败：\(error.localizedDescription)")
            }
        }
        clearMarker()
        return .done
    }

    /// **启动时收拾上一轮的残留。**
    ///
    /// 为什么必须有：换出去之后进程被杀（iOS 说杀就杀），下次启动 Caches
    /// 还是条指向别人路径的软链 —— near 自己的缓存写入全落到别人容器上，
    /// 这比崩一次严重得多。marker 在就说明「上次没换回来」
    @discardableResult
    static func recoverIfNeeded() -> String? {
        // 用现读的 group（写死常量在自签机上必然 nil，残留永远收拾不了）
        guard let gid = resolvedGroupID,
              let groupRoot = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: gid) else { return nil }
        let caches = groupRoot.appendingPathComponent("Library/Caches")
        let preserved = groupRoot.appendingPathComponent(".wq-caches-preserved")
        gate.lock()
        defer { gate.unlock() }
        let had = recoverIfNeeded(caches: caches, preserved: preserved)
        return had ? "收拾了上一轮没换回来的 Caches" : nil
    }

    /// 内部版：有残留就收拾，返回有没有动过
    private static func recoverIfNeeded(caches: URL, preserved: URL) -> Bool {
        let fm = FileManager.default
        let markerExists = fm.fileExists(atPath: markerURL(caches).path)
        let preservedExists = fm.fileExists(atPath: preserved.path)
        let isLink: Bool = {
            guard let a = try? fm.attributesOfItem(atPath: caches.path) else { return false }
            return (a[.type] as? FileAttributeType) == .typeSymbolicLink
        }()
        guard markerExists || preservedExists || isLink else { return false }
        _ = restore(caches: caches, preserved: preserved)
        return true
    }

    /// marker 放在 Caches 的**父目录**（Library）里，不放 Caches 内部 ——
    /// Caches 本身这会儿可能是一条指向别人路径的软链，写进去等于写到别人容器
    private static func markerURL(_ caches: URL) -> URL {
        caches.deletingLastPathComponent().appendingPathComponent(".wq-caches-swap.plist")
    }

    private static func writeMarker(caches: URL, target: String) {
        let dict: [String: Any] = ["target": target, "at": Date().timeIntervalSince1970]
        if let data = try? PropertyListSerialization.data(fromPropertyList: dict,
                                                          format: .xml, options: 0) {
            try? data.write(to: markerURL(caches))
        }
    }

    private static func clearMarker() {
        guard let gid = resolvedGroupID,
              let groupRoot = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: gid) else { return }
        let caches = groupRoot.appendingPathComponent("Library/Caches")
        try? FileManager.default.removeItem(at: markerURL(caches))
    }

    /// `open()` 到底开不开得了。
    ///
    /// **判据同 WQ 的 `wq_grant_opens`**：`EPERM` 才是「沙盒拦住、token 没起作用」；
    /// 其它 errno（ENOENT 不存在、EACCES 普通文件权限）说明**不是沙盒墙**，
    /// 不能算「token 没用」—— 原来一刀切 `fd < 0 → false`，于是「给不存在的新文件
    /// 申请 token」永远判成 tokenButDenied（主人 2026-12-17 报的写入失败）。
    private static func opens(_ path: String) -> Bool {
        openErrno(path) != EPERM
    }

    /// `open(O_RDONLY)` 的 errno（成功给 0）
    private static func openErrno(_ path: String) -> Int32 {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd >= 0 { close(fd); return 0 }
        return errno
    }

    /// errno → 人话（要给模型看的，别只给数字）
    static func errnoText(_ e: Int32) -> String {
        switch e {
        case 0: return "成功"
        case EPERM: return "EPERM(1) 沙盒拒绝"
        case ENOENT: return "ENOENT(2) 路径不存在"
        case EACCES: return "EACCES(13) 普通文件权限不够"
        case EEXIST: return "EEXIST(17) 已存在"
        case ENOTDIR: return "ENOTDIR(20) 父路径不是目录"
        case EISDIR: return "EISDIR(21) 这是一个目录"
        case EROFS: return "EROFS(30) 只读文件系统"
        default: return "errno \(e)"
        }
    }

    // MARK: - 统一的「成功 / 失败带原因」返回
    //
    // **不能用 `Result<T, String>`。** Swift 的 `Result` 要求失败类型符合
    // `Error` 协议，而 `String` 不符合 —— 这不是风格问题，是**编不过**
    // （`type 'String' does not conform to protocol 'Error'`）。
    // 这一版第二次云端构建就挂在这儿，四处全中。
    //
    // 也不用「包一层 struct MyError: Error」。这里的失败不是异常，
    // 是一句给人看的话 —— 一个二选一的枚举最贴，读代码的人不用 unpack error。
    enum Fallible<T: Sendable>: Sendable {
        case ok(T)
        case no(String)

        /// 取值，失败时给 nil
        var value: T? {
            if case .ok(let v) = self { return v }
            return nil
        }
        /// 失败原因，成功时 nil
        var why: String? {
            if case .no(let w) = self { return w }
            return nil
        }
    }

    // MARK: - 枚举容器清单（「自动扫描软件」）
    //
    // **这一步不需要换 Caches、不需要 token。**
    // 申请扩展是「要读某个路径的内容」才做的；而列清单只是问 containermanager
    // 「这台机器上都有哪些容器」，它直接把路径回给你 —— 不碰任何文件内容，
    // 也不改自己的 Caches。所以它比 `grantAccess` 安全得多，单独一条路。
    //
    // **三位一体的口径，缺一个就是 0 个容器。** 主人装上一版报了
    // 「系统没回任何容器」—— 根因不在私有符号（那些都取到了），而在这三处：
    //
    //   ① **class 要扫 1...14，不是 1、2。**
    //      WQManager 原话（`WQAccess.m:1012-1015`）："Classes are not relied on:
    //      every class is asked and paths are sorted by their parent."
    //      class 号会随系统版本漂移，能不能列到别人的容器取决于**签名权限**，
    //      跟 class 无关。只扫 1、2 拿到 0 或 1 个是必然
    //   ② **要按三个根分组。** 根见 `roots`（`WQAccess.m:850-855`）。
    //      不在三根里的路径（AppGroup 等）不算 App 容器，直接丢
    //   ③ **路径要 norm 到 `/private/var/...`。** `wq_norm`（`WQAccess.m:321-326`）
    //      干的就是这件事。不做的话拿到 `/private/var/...` 而根写 `/var/...`，
    //      `parent == root` 永远不成立 —— **每一条路都"成功"返回 0 个**，
    //      静默失败，最难查
    //
    // **还要一层降级。** WQ 的判据是 `[listed[roots[0]] count] > 1`
    // （`WQAccess.m:1298`，注意是 `>` 不是 `>=`）：只回本 App 自己那一个容器
    // 等于没放开，必须降级到 LaunchServices API。iOS 26+ 上这条极常见

    /// 三个容器根。顺序有意义（`roots[0]` 是 App，判据只看它）
    static let rootApplication = "/private/var/mobile/Containers/Data/Application"
    static let rootPluginKit = "/private/var/mobile/Containers/Data/PluginKitPlugin"
    static let rootDaemon = "/private/var/mobile/Containers/Data/InternalDaemon"
    static let roots: [String] = [rootApplication, rootPluginKit, rootDaemon]

    /// 一个容器。给界面和模型都能读的扁平结构
    struct Container: Identifiable, Equatable, Sendable {
        var id: String { path }
        /// 容器根目录，**已 norm 成 `/private/var/...`**
        var path: String
        /// 枚举时它属于哪个 class（1 通常是 App；走 LaunchServices 来的填 0）
        var cls: UInt64
        /// bundle id（从 lsd 的 bdsl store 或 metadata plist 解出来的；没有就空串）
        var bundleID: String = ""
        /// App 显示名（LSApplicationProxy 的 localizedName；拿不到就空串）。
        /// 2026-12-18 主人报：按名字搜 Safari 命中不了 —— 只有 path 没法认人
        var appName: String = ""
        /// 路径末尾那一段（`<uuid>` 或 bundle 目录名）
        var name: String { (path as NSString).lastPathComponent }
        /// 上级目录 —— 用来分堆
        var parent: String { (path as NSString).deletingLastPathComponent }
    }

    /// 当前这个 App 自己的容器路径。重装 / 覆盖安装换容器 UUID 之后，
    /// 旧清单里还躺着以前那一堆（主人 12-19 实测：搜 com.near.app 回 28 个）。
    /// 标出来、排最前 —— 取第一条时就不会先拿到旧目录
    static var currentContainerPath: String { norm(NSHomeDirectory()) }

    /// 自己的 bundle id / 显示名：current 那个容器缺 app_name 时用它补上
    /// （bdsl 只收录系统装的 App，自己这个经常查不到名字）
    static var currentBundleID: String { Bundle.main.bundleIdentifier ?? "" }
    static var currentAppName: String {
        let info = Bundle.main.infoDictionary ?? [:]
        if let n = info["CFBundleDisplayName"] as? String, !n.isEmpty { return n }
        if let n = info["CFBundleName"] as? String, !n.isEmpty { return n }
        return ""
    }

    /// 路径归一。**必须跟 `roots` 用同一个函数**，否则两边写法一不一致就全军覆没。
    ///
    /// 等价 `wq_norm`（`WQAccess.m:321-326`）：`standardizingPath` + `/var` → `/private/var`。
    /// 双向幂等 —— 传进来已经是 `/private/var` 的原样返回
    static func norm(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        var p = (raw as NSString).standardizingPath
        if p == "/var" { p = "/private/var" }
        else if p.hasPrefix("/var/") { p = "/private" + p }
        return p
    }

    /// 枚举一次。
    ///
    /// - Returns: 成功给清单；失败给一句话。
    ///   **`trail` 带上每一路分别回了什么** —— 主人再报「0 个」时，
    ///   界面上直接能看出断在第几路，不用再猜一轮
    static func listContainers() -> Fallible<[Container]> {
        let report = listContainersReport()
        return report.list
    }

    /// 带过程记录的版本（`SandboxPage` 用它显示「断了在哪一步」）
    ///
    /// - Parameter allowInode: 前两条注册式路线都空时，要不要跑 inode 全盘扫。
    ///   **默认关**：那一路是千万级 id、几十分钟，不能悄悄替主人决定烧这个时间
    /// - Parameter inodeProgress: 全盘扫的进度回调 `(已完成, 总数)`。
    ///   **它在后台线程被调**，传进来的闭包自己负责跳主线程
    static func listContainersReport(allowInode: Bool = false,
                                     inodeProgress: ((Int64, Int64) -> Void)? = nil,
                                     inodeFullReset: Bool = false,
                                     inodeFullScan: Bool = false)
        -> (list: Fallible<[Container]>, trail: [String]) {
        var trail: [String] = []
        let v = ProcessInfo.processInfo.operatingSystemVersion
        trail.append("iOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
            + " \(osBuildNumber())")

        // ① containermanager，扫 1...14
        let m = mcmList()
        trail.append(m.note)
        let mcmApps = m.list.filter { $0.parent == rootApplication }.count
        // 判据同 `WQAccess.m:1298`：**> 1** 才采信。
        // 只有自己那一个容器 = 没放开，必须降级
        if mcmApps > 1 {
            trail.append("采用 containermanager（App 容器 \(mcmApps) 个）")
            return (.ok(m.list), trail)
        }
        trail.append("containermanager 只给了 \(mcmApps) 个 App 容器（> 1 才采信），降级")

        // ② LaunchServices 路线
        let l = lsapiList()
        trail.append(l.note)
        // **②b 目录枚举：拿到一个 sandbox 扩展之后直接列三个根。**
        //
        // 这是最快的一条路（几个毫秒）：`contentsOfDirectory` 一次读完
        // `/private/var/mobile/Containers/Data/Application` 的所有条目，
        // 不需要扫 inode。能不能成取决于这台 iOS 上 `grantAccess` 拿到的
        // token 是否真的放行那个父目录 —— 不行就落回后面几条
        if let d = dirListViaToken() {
            trail.append(d.note)
            if !d.list.isEmpty { return (.ok(d.list), trail) }
        }
        let lsApps = l.list.filter { $0.parent == rootApplication }.count
        // **判据同 `WQAccess.m:1304`**：`!systemAreasReachable && lsApps > 1` 才采信。
        // iOS 27 上系统域可达性变了，lsapi 给的"清单"不再等于"能用的清单"，
        // 但那一条只影响「要不要继续降级」，**数据本身仍然是我们手上最多的**
        if lsApps > 1 {
            if systemAreasReachable {
                trail.append("LaunchServices 给了 \(lsApps) 个 App 容器 —— "
                    + "但 iOS 27 上系统域可达性变了，这份清单只能当参考"
                    + "（WQAccess.m:1304 的短路条件不成立）")
            } else {
                trail.append("采用 LaunchServices（App 容器 \(lsApps) 个）")
            }
            return (.ok(l.list), trail)
        }
        trail.append("LaunchServices 也没给到（App 容器 \(lsApps) 个）")

        // ③ **lsd 的 CSStore（bdsl）**：读 LaunchServices 数据库文件，里面有
        //   「bundle id ↔ data container 路径」的映射。
        //
        //   2026-12-17 主人实测：MCM 回 0、LaunchServices 的
        //   allInstalledApplications 回空数组 —— 两条注册式路线都死了。
        //   但 lsd 写的那个库还在盘上，只要读得到（走 grantAccess 拿到
        //   InternalDaemon 容器的 token）就能把清单挖出来，**毫秒级**，
        //   不用扫 inode。
        //
        //   只读三样东西：容器目录（找 store 文件）、store 文件本身、
        //   从中解析出的 bundle id / 路径。不读 App 名、不读内容。
        let csStore = csStoreList()
        trail.append(csStore.note)
        if !csStore.list.isEmpty {
            trail.append("采用 lsd bdsl store（\(csStore.list.count) 个容器）")
            return (.ok(csStore.list), trail)
        }

        // ④ **inode 全盘扫。** 前三条都空时这是最后一条路。
        //
        // 主人 27.2.1 实测：MCM 回 `class none`、LaunchServices 回空数组 ——
        // 两条注册式路线都被系统掐了。而 `fsgetpath` 是**文件系统层**的，
        // 不经过容器注册表，所以它还有可能看见别人的容器。
        //
        // 照 `WQAccess.m:705-744`（探上界）+ `753-825`（扫区间）。
        // **代价是真的**：一台用久了的机器是千万级 id，几十分钟。
        // 所以这一路默认不自动跑，由调用方显式要（`allowInode`）
        //
        // **重扫要两种。** 2026-12-17 主人实测：inode 高水位已经推到 132.8M，
        // 而当前容器在 131.0M —— 增量扫从 132.8M 起永远扫不到它，返回 0 个。
        // `refresh=true` 必须能把游标清掉（`fullInode`），从 1 重扫，而不是「接着上次」
        if allowInode {
            // **后台全量扫在跑时，同步这一趟不要去抢趟号** —— 两趟 inodeList
            // 会互相 `beginScan()` 把对方的趟号顶掉，谁都不出结果
            if bgFullScanRunning {
                trail.append("inode: 后台全量扫在跑（等它扫完，或再调 container_list 看进度）")
            } else {
                let d = inodeList(progress: inodeProgress, fullReset: inodeFullReset,
                                  fullScan: inodeFullScan)
                trail.append(d.note)
                if !d.list.isEmpty {
                    trail.append("采用 inode 全盘扫（\(d.list.count) 个）")
                    return (.ok(d.list), trail)
                }
            }
        } else {
            trail.append("inode 全盘扫可用，但慢（千万级 id，几十分钟）—— "
                + "要它跑一次就说一声")
        }

        let best = [m.list, l.list].max { $0.count < $1.count } ?? []
        if !best.isEmpty {
            trail.append("返回手上最多的那份（\(best.count) 个），不完整")
            return (.ok(best), trail)
        }
        let why = "containermanager → \(m.note)；LaunchServices → \(l.note)"
        return (.no(why), trail)
    }

    // MARK: - inode 全盘扫（第三条路）
    //
    // **两条注册式路线都空时的最后一条。**
    //
    // MCM 和 LaunchServices 都是「问系统要容器清单」，系统可以直接不给。
    // 而 `fsgetpath(fsid, inode)` 是**反着来**的：给一个 inode 号，
    // 问它对应的路径是什么。它走文件系统层，不经过容器注册表 ——
    // 所以只要内核还肯解析 inode，就能自己把
    // `/private/var/mobile/Containers/Data/Application/*` 全找出来。
    //
    // 代价照 `WQAccess.m:746-750` 的说法：用久了的机器是千万级 id，
    // 那次全扫跑几分钟到几十分钟。**只在主人明说要的时候跑**

    private typealias FSGetPath = @convention(c) (UnsafeMutablePointer<CChar>, Int,
                                                  UnsafeMutablePointer<fsid_t>, UInt64) -> Int
    /// `int statfs(const char *, struct statfs *)`
    ///
    /// **必须走 dlsym，不能直接写 `statfs(path, &sfs)`。**
    /// Swift 里 `statfs` 同时是结构体名和函数名，直接调用会被解析成
    /// 「用参数构造一个 statfs 结构体」，报的是：
    ///   `argument passed to call that takes no arguments`
    ///   `referencing operator function '==' on 'BinaryInteger' requires that
    ///    'statfs' conform to 'BinaryInteger'`
    /// 限定 `Darwin.statfs` 也救不了 —— 它指的仍是类型
    private typealias StatFSFn = @convention(c) (UnsafePointer<CChar>,
                                                 UnsafeMutablePointer<statfs>) -> Int32

    private static let statfsFn: StatFSFn? = {
        guard let h = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(h) }
        guard let p = dlsym(h, "statfs") else { return nil }
        return unsafeBitCast(p, to: StatFSFn.self)
    }()

    private static let fsgetpathFn: FSGetPath? = {
        guard let h = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(h) }
        guard let p = dlsym(h, "fsgetpath") else { return nil }
        return unsafeBitCast(p, to: FSGetPath.self)
    }()

    /// 卷的 inode 上界。照 `WQAccess.m:705-744`：**在自己的临时目录里建一个文件，
    /// 拿它的 inode 当上界** —— inode 是递增分配的，自己新建的这个必然接近当前最大值，
    /// 再加 10 万当余量。
    ///
    /// 这跟「本轮不碰文件」的约束冲突，所以它**只在 inode 这一路里**做，
    /// 而且建完立刻 unlink（只为了让 inode 号落地）
    private static func volumeMaxInode(_ fsid: inout fsid_t) -> Int64 {
        let dirs = [NSTemporaryDirectory(),
                    (NSHomeDirectory() as NSString).appendingPathComponent("Documents"),
                    (NSSearchPathForDirectoriesInDomains(.cachesDirectory, .userDomainMask, true).first ?? "")]
        for dir in dirs where !dir.isEmpty {
            let probe = (dir as NSString).appendingPathComponent("wq-inode-\(arc4random())")
            let fd = open(probe, O_CREAT | O_EXCL | O_WRONLY, 0o600)
            guard fd >= 0 else { continue }
            var st = stat()
            var sfs = statfs()
            let ok = fstat(fd, &st) == 0 && fstatfs(fd, &sfs) == 0
            close(fd)
            unlink(probe)
            guard ok else { continue }
            // 必须跟目标同一个卷，否则 inode 号对不上
            guard memcmp(&sfs.f_fsid, &fsid, MemoryLayout<fsid_t>.size) == 0 else { continue }
            let ino = Int64(st.st_ino)
            let margin: Int64 = 100_000
            if ino > Int64.max - margin { return 0 }
            return ino + margin
        }
        return 0
    }

    /// 全盘扫的进度（0…1）。**跨线程用：后台 worker 写，主线程读**。
    ///
    /// 为什么放成静态而不是传闭包：`inodeList` 里是
    /// `DispatchQueue.concurrentPerform` 开的多线程，闭包捕获的 `@State`
    /// 在那儿既拿不到也不该写。给一个带锁的静态值最省事，
    /// 界面那边 300ms 轮询一次就够（不需要每块都刷）
    private static let progressLock = NSLock()
    private static var progressValue: Double?
    static var scanProgress: Double? {
        get { progressLock.lock(); defer { progressLock.unlock() }; return progressValue }
        set { progressLock.lock(); progressValue = newValue; progressLock.unlock() }
    }

    /// **扫到一半就先交给界面的那一份。**（主人第三次报「扫描还是好慢」之后加的）
    ///
    /// 全盘扫是千万次 `fsgetpath`，头几秒界面上一行容器都没有 —— 主人看到的
    /// 就是「慢」，哪怕进度条在动。这里让 worker 每次整数百分比变化时
    /// 把「到目前找到的容器」摊出来，主线程那台 1 秒一次的水泵顺手并进列表：
    /// **变成边扫边长**，而不是「转半天圈然后一次性刷出来」。
    ///
    /// 跟 `scanProgress` 一样是带锁静态值 —— 跨线程写、主线程读，
    /// 不碰任何 `@Published`（那是主线程的东西）
    private static let partialLock = NSLock()
    private static var partialValue: [Container] = []
    static var scanPartial: [Container] {
        get { partialLock.lock(); defer { partialLock.unlock() }; return partialValue }
        set { partialLock.lock(); partialValue = newValue; partialLock.unlock() }
    }

    /// **取消按「趟」记，不是一个全局 bool。**
    ///
    /// `DispatchQueue.concurrentPerform` 是同步阻塞的，`Task.cancel()` 打不断它 ——
    /// 用户按了「停」，那趟全盘扫还在后台照跑几十分钟。
    ///
    /// 以前是一个静态 `scanCancelled` 布尔：`cancel()` 置 true，下一趟 `inodeList`
    /// 开头又把它清回 false。可老趟的 `concurrentPerform` 还在跑着 ——
    /// 它读到 false 就不退出了，收尾还把没扫完的区间写进上界 → **永久漏扫**
    /// （WorkBuddy 审查 ①）。
    ///
    /// 现在每趟一个趟号：开趟 +1 并清旗标（只有新趟有权清），worker 认**自己那个趟号**，
    /// 「被按停」或者「自己已经不是当前趟了」就退出；收尾同样只有
    /// 「自己还是当前趟且没被按停」才写高水位
    private static let cancelLock = NSLock()
    private static var cancelValue = false
    private static var genValue: Int64 = 0

    /// 开一趟新的：趟号 +1，顺手把取消旗标清掉
    static func beginScan() -> Int64 {
        cancelLock.lock(); defer { cancelLock.unlock() }
        genValue &+= 1
        cancelValue = false
        return genValue
    }

    /// 按停当前趟（`NearSandboxScan.cancel()` 调）
    static func cancelScan() {
        cancelLock.lock(); cancelValue = true; cancelLock.unlock()
    }

    /// 这一趟还该不该继续 / 能不能收尾。
    /// 既看「有没有人按停」，也看「自己是不是还是当前趟」
    static func scanLive(_ gen: Int64) -> Bool {
        cancelLock.lock(); defer { cancelLock.unlock() }
        return !cancelValue && gen == genValue
    }

    /// **增量扫的下界。** 上次全盘扫扫到的最大 inode 存在这里。
    ///
    /// 主人报的「还是好慢」：千万级 id 全扫一遍就是几十秒起。
    /// 但 inode 是**只增不减**的 —— 上次扫到 8,000,000，这次从 1 重扫毫无意义，
    /// 新装的 App 只会落在 8,000,000 之后。
    ///
    /// 所以记住「上次扫到哪」，这次从那儿往后再扫，扫完把新的上界写回去。
    /// 代价是「上次扫完之后被删掉的容器」不会再被列出来 —— 那正是要的：
    /// 它已经不存在了。
    ///
    /// **只在同一个 fsid 上复用**：换卷（重装系统 / 换设备）inode 空间重新算，
    /// 拿旧的下界去扫会漏掉一整段
    private static let inodeHighWaterKey = "near.wq.inodeHighWater"
    private static let inodeHighWaterFsidKey = "near.wq.inodeHighWaterFsid"
    /// 增量扫往回多看多少（inode 会复用，见 `inodeList` 里 resumeFrom 那一段）
    private static let inodeOverlook: Int64 = 100_000

    /// 上次扫到的上界（同一个卷才有意义）。nil = 没扫过 / 换了卷，要全扫
    private static func inodeHighWater(fsid: fsid_t) -> Int64? {
        let d = UserDefaults.standard
        guard let saved = d.string(forKey: inodeHighWaterFsidKey),
              saved == fsidString(fsid) else { return nil }
        let v = d.object(forKey: inodeHighWaterKey) as? NSNumber
        guard let n = v?.int64Value, n > 0 else { return nil }
        return n
    }

    private static func saveInodeHighWater(_ value: Int64, fsid: fsid_t) {
        guard value > 0 else { return }
        UserDefaults.standard.set(NSNumber(value: value), forKey: inodeHighWaterKey)
        UserDefaults.standard.set(fsidString(fsid), forKey: inodeHighWaterFsidKey)
    }

    /// 清掉增量扫的上界（关开关 / 重置运行环境时）。
    ///
    /// 不清的话「关掉再打开」会从旧上界往后扫，只回几个新增容器 ——
    /// 而内存和盘上都已经清空了，看起来就像「只剩两个 App」
    static func resetInodeHighWater() {
        UserDefaults.standard.removeObject(forKey: inodeHighWaterKey)
        UserDefaults.standard.removeObject(forKey: inodeHighWaterFsidKey)
        UserDefaults.standard.removeObject(forKey: inodePendingKey)
    }

    /// **这趟没扫完**（时间预算到点）。没扫完时下次调用要接着扫，
    /// 不能因为快照还没过期就不动 —— 否则永远停在 20%
    private static let inodePendingKey = "near.wq.inodePending"

    static var inodePending: Bool {
        UserDefaults.standard.bool(forKey: inodePendingKey)
    }

    private static func setInodePending(_ v: Bool) {
        UserDefaults.standard.set(v, forKey: inodePendingKey)
    }

    /// 上次没扫完的断点游标（给界面 / 工具回显）
    static var inodeCursor: Int64 {
        (UserDefaults.standard.object(forKey: inodeHighWaterKey) as? NSNumber)?.int64Value ?? 0
    }

    /// fsid 转成一个能存 UserDefaults 的短串（两个 32 位字段）
    private static func fsidString(_ f: fsid_t) -> String {
        var copy = f
        return withUnsafeBytes(of: &copy) { raw in
            raw.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// 扫一遍 inode 区间，收三个根的直接子目录。
    ///
    /// **只收直接子目录**：`/private/var/mobile/Containers/Data/Application/<uuid>`。
    /// 再深一层是 App 自己的文件，不是容器
    ///
    /// **必须多线程。** 上一版我写成单循环 `for ino in 1...max`，主人实测
    /// 「跟卡住了一样」—— 而 WQManager 一分钟扫完（`WQAccess.m:774-818`）：
    ///   · 按 32768 个 id 切块
    ///   · `dispatch_apply` 最多 8 个 worker（全盘扫用 `cores - 2`，省两颗核不烤手）
    /// 单线程扫千万级 id 就是几十倍时间。这里照它的分块 + 并发
    ///
    /// - Parameter progress: 给了就每块报一次进度（**在后台线程调**）
    /// - Parameter fullReset: true = 从当前容器 inode 锚点窗口重扫（`refresh` 用）
    /// - Parameter fullScan: true = 从 1 扫到卷尾（真正的全量重扫，清空缓存后用）
    static func inodeList(progress: ((Int64, Int64) -> Void)? = nil,
                          fullReset: Bool = false,
                          fullScan: Bool = false) -> (list: [Container], note: String) {
        lastScanNote = ""
        guard let fsgetpath = fsgetpathFn else {
            return ([], "inode: 取不到 fsgetpath 符号")
        }
        // 开一趟新的：趟号 +1、清掉上一趟的取消旗标。
        // **只有这一趟自己认这个号** —— 老趟还在 concurrentPerform 里跑着，
        // 它拿的是旧号，scanLive(旧号) 立刻为 false，自己就退出了
        let scanGen = beginScan()
        // 卷 fsid 从根目录 statfs 拿（statfs 不是 open，不碰任何文件内容）。
        // **用 dlsym 取来的函数指针**，直接写 `statfs(...)` 会被当成构造结构体
        guard let statfsCall = statfsFn else {
            return ([], "inode: 取不到 statfs 符号")
        }
        var sfs = statfs()
        let ok = rootApplication.withCString { statfsCall($0, &sfs) }
        guard ok == 0 else {
            return ([], "inode: statfs(\(rootApplication)) 失败，errno=\(errno)")
        }
        var fsid = sfs.f_fsid
        let maxInode = volumeMaxInode(&fsid)
        guard maxInode > 0 else {
            return ([], "inode: 探不到卷的 inode 上界（建临时文件失败，或者不在同一个卷）")
        }

        // **先花 ~1 秒采样，别一头扎进几十分钟。** 照 WQ 的 `wq_fsgetpath_sees_others`：
        // 抽 20000 个点，看有多少条路径落在自己家外面。
        //   · 一条都没有 → 这台 iOS 的 fsgetpath 只解析自己的文件，
        //     扫到底也是空 —— **当场收工**，不烧那几十分钟
        //   · 有 → 顺手把 ids/s 估出来，写进 trail（界面能看 ETA）
        let sample = sampleFsgetpath(fsgetpath: fsgetpath, fsid: fsid, maxInode: maxInode)
        if !sample.seesOthers {
            return ([], "inode: 采样 \(sample.sampled) 个 id，没有一条解到自己容器外面 —— "
                + "这台 iOS 上 fsgetpath 只解析自己的文件，全盘扫也不会有结果"
                + "（\(sample.millis) ms）")
        }
        let etaNote = sample.idsPerSecond > 0
            ? String(format: "约 %.0f id/s", sample.idsPerSecond) : "速度没测出来"

        // **增量扫的下界。** inode 只增不减，上次扫到哪这次就从哪开始，
        // 新装的 App 只会落在后面。没有记录 / 换了卷就从 1 开始全扫
        //
        // **往回多看 10 万个**（WorkBuddy 审查 建议 3）：inode 号在删除后会被
        // 系统复用 —— 上次扫完之后新建的容器可能落在高水位以内，从高水位往后扫
        // 就永远看不到它。往回收一段（~0.2 秒的额外扫描）把它兜回来
        //
        // **`fullReset` = 清掉高水位重扫。** 2026-12-17 主人实测：高水位在 132.8M
        // 而当前容器 inode 是 131.0M —— 从 132.8M 起扫永远看不到它，返回 0 个。
        // refresh=true 走这条
        if fullReset { resetInodeHighWater() }
        let highWater = inodeHighWater(fsid: fsid) ?? 0
        // **当前 App 容器的 inode 当锚点。** 容器 inode 都聚在这一带：
        // 自己的容器在 131.0M，别人也在附近。**只有「高水位 > 上界」才回卷** ——
        // 判定依据是上界（换容器/重装后 inode 空间会回退）。以前我在这儿加了
        // 「高水位 > 锚点」的判据，于是扫过一次之后高水位就永远 > 锚点，
        // 每趟都白扫 25 秒（自己造的地狱，这次删掉）
        var ownSt = stat()
        var ownInode: Int64 = 0
        let ownHome = NSHomeDirectory()
        if ownHome.withCString({ lstat($0, &ownSt) }) == 0 { ownInode = Int64(ownSt.st_ino) }
        let resetByWater = highWater > maxInode
        // **三种扫法（2026-12-18 主人报「清掉旧缓存后 refresh 只剩附近十几个」）：**
        //   · fullScan  = 从 1 扫到卷尾（**真正的全量**），断点续扫，清空缓存后用
        //   · fullReset = 从当前容器 inode 前 5 万起扫到卷尾（窗口快刷），有底子时用
        //   · 都不是    = 接着高水位往前（增量）
        // 「从 1 扫到卷尾」一次 14 秒预算只扫得完 ~35 万——**会分十几次续扫完**，
        // 每次 container_list 回来一段，最后自然凑齐 1700+。
        let anchorBack: Int64 = 50_000
        let rebuilding = fullReset || highWater == 0 || resetByWater
        let scanFrom: Int64
        let scanTo: Int64 = maxInode
        if fullScan {
            // 断点在高水位：上次没扫完就从那儿接着扫（resume 由高水位决定）。
            // 高水位 > 上界（换了 inode 空间）→ 从 1 重来
            let hw = inodeHighWater(fsid: fsid) ?? 0
            scanFrom = (hw > 0 && hw <= maxInode && !fullReset) ? max(1, hw) : 1
        } else if rebuilding {
            scanFrom = ownInode > 0 ? max(1, min(ownInode - anchorBack, maxInode)) : 1
        } else {
            scanFrom = max(1, min(max(1, highWater - Self.inodeOverlook), maxInode))
        }
        let spanNote: String
        if fullScan {
            spanNote = "（全量重扫：1...\(scanTo) 分次扫，这次从 \(scanFrom) 起）"
        } else if fullReset {
            spanNote = "（重建索引：从当前容器 inode \(ownInode) 前 \(anchorBack) 起，"
                + "\(scanFrom)...\(scanTo) 一段一段扫）"
        } else if resetByWater {
            spanNote = "（高水位 \(highWater) > 上界 \(maxInode)，已回卷重扫）"
        } else if highWater > 0 {
            spanNote = "（接着上次断点 \(highWater)）"
        } else {
            spanNote = ""
        }
        // **`total` 可能是 0。** 上次已经扫到 `scanTo`（或更远）时
        // `scanTo - scanFrom + 1` 会算成 0 甚至负数，而下面进度是
        // `Double(d) / Double(total)` —— 除以 0 得到 NaN，界面上是个
        // 永远填不满的进度条。夹到至少 1，同时 `chunks` 那头也会自然变 0（不扫）
        let total = max(1, scanTo - scanFrom + 1)

        // 前缀按 C 字符串备好：每块要频繁比对，不能每行都造 String
        let prefixes: [String] = roots
        let prefixBytes: [[UInt8]] = prefixes.map { Array($0.utf8) }

        // **公共前缀 + 分支首字母分流。**（主人第二次报「扫描还是好慢」时加的）
        //
        // 三个根是：
        //   `/private/var/mobile/Containers/Data/` + `Application`
        //   `/private/var/mobile/Containers/Data/` + `PluginKitPlugin`
        //   `/private/var/mobile/Containers/Data/` + `InternalDaemon`
        // 前面那 36 个字节完全一样，而三个分支的**首字母互不相同**（A / P / I）。
        //
        // 旧代码对每个 inode 都跑一遍「三个前缀 × 逐字节循环」，而且每层循环
        // 还套一次 `buf.withUnsafeBufferPointer`（闭包构造 + 唯一性检查）。
        // 千万级 inode 上这是纯用户态烧 CPU：**绝大多数的 inode 连公共前缀都过不了**，
        // 却要为它们走完三次分支比对。
        //
        // 现在：① 一次整数比较（长度）→ ② 一次 `memcmp`（36 字节，走 SIMD）
        //      → ③ 才按第 37 字节一跳选分支。前两关把 99.9% 砍在门外
        var commonLen = prefixBytes.map(\.count).min() ?? 0
        if commonLen > 0, let firstPrefix = prefixBytes.first {
            while commonLen > 0 {
                var same = true
                for k in 1..<prefixBytes.count where prefixBytes[k][commonLen - 1] != firstPrefix[commonLen - 1] {
                    same = false
                    break
                }
                if same { break }
                commonLen -= 1
            }
        }
        /// 一个根在公共前缀之后长什么样
        struct Needle {
            /// 公共前缀后的第一个字节 —— 三个根在这一位上互不相同，可以一跳分流
            var first: UInt8
            /// 分支名剩下的字节
            var rest: [UInt8]
            /// 分支名之后那个 `/` 的下标（= 根的完整长度）
            var sep: Int
        }
        var needles: [Needle] = []
        for b in prefixBytes where b.count > commonLen {
            let tail = Array(b[commonLen...])
            guard let head = tail.first else { continue }
            needles.append(Needle(first: head, rest: Array(tail.dropFirst()), sep: b.count))
        }
        // 公共前缀的字节单独备一份 —— `prefixBytes` 是 `[[UInt8]]`，
        // 它的 buffer 里放的是 `Array` 结构体，不是连续字节，不能直接拿去 memcmp
        let commonPrefixBytes: [UInt8] = commonLen > 0 && !prefixBytes.isEmpty
            ? Array(prefixBytes[0][0..<commonLen]) : []
        // **长度预筛。** 容器路径最短也得是「根 + `/` + 至少一个字符」；
        // 上限给到「最长根 + `/` + 128」（名字是 UUID 36 位，给足余量）。
        // 这一步是纯整数比较，最便宜，放在最前面
        let minPathLen = (prefixBytes.map(\.count).min() ?? 0) + 2
        let maxPathLen = (prefixBytes.map(\.count).max() ?? 0) + 1 + 128

        // **分块并发。** 块大小是`WQAccess.m:774` 的 4 倍
        //
        // 原来 32768 一块：千万级区间切成三百多块，每块收尾都要抢两次锁
        // （合并结果 + 写进度），还要让主线程重算一次进度条。
        // 锁本身不贵，但**抢锁会让 worker 排队** —— 4~5 个 worker 抢同一把
        // NSLock，每块一次碰撞，累起来就是白白等在那儿。
        // 131072 一块：块数降到四分之一，锁碰撞和进度写同步降四分之三，
        // 进度条仍然够细（千万级区间也有七八十段）
        let chunk: Int64 = 131072
        let chunks = (total + chunk - 1) / chunk
        // **真没得扫就直接收工。**
        //
        // 增量扫的下界已经越过 `maxInode` 时（上次扫完到现在没新装东西），
        // `scanFrom > maxInode` —— 这时候跑一块也是空转，而且
        // `first...last` 那个区间是反的（last < first），
        // 内层 while 一次都不进。显式返回比让它白跑一块干净
        if scanFrom > scanTo {
            return ([], "inode: 上次已扫到 \(scanTo)，这次没有新增区间（没装新 App 就不用重扫）")
        }
        let cores = ProcessInfo.processInfo.activeProcessorCount
        // **用满核，但留一颗。**
        //
        // 原来固定 `cores - 2`（6 核机器只开 4 个 worker）。`fsgetpath` 的时间
        // 几乎全花在内核路径查找上 —— 能效核一样跑得动，不占 GPU、不吃内存带宽。
        // 主人要的是快，不是省电：放到 `cores - 1`，下限 2（单核机器也得两条线），
        // 上限 8（再多内核调度收益就没了）
        let workers = max(2, min(8, cores > 1 ? cores - 1 : 2))

        // **共享结果要加锁。** 多个 worker 同时往里写
        let lock = NSLock()
        var out: [Container] = []
        var seen = Set<String>()
        var doneCount: Int64 = 0
        // **时间预算：跑太久不返回，工具调用（MCP）就挂了。**
        // 主人报「container_list 直接报错」—— MCP 那边 `callTimeout = 20` 秒，
        // 25 秒的预算必超时。给一趟 14 秒（留 6 秒余量）：到点收手，
        // 把「扫到哪」写成断点游标，下次接着扫
        let deadline = Date().addingTimeInterval(14)
        var unfinished = false
        // **断点取「连续完成的块数」** —— 多 worker 是乱序领块、乱序完成的，
        // 用最大已扫位置当断点会跳过中间还没扫完的块；用一个 Bool 数组
        // 记每块完成，收尾时从 0 往前数连续完成了几块
        var doneBlocks = [Bool](repeating: false, count: Int(chunks))
        // **领块的游标必须是共享的。**
        //
        // 原来这个 `c` 写在 `concurrentPerform` 闭包**里面** —— 每个 worker
        // 各有一份、各自从 0 开始领块，于是**每个 worker 都把全部 chunks 扫了一遍**：
        //   · 工作量翻成 workers 倍（四核 = 4 倍时间，等于白多线程）
        //   · `doneCount` 也跟着翻倍，进度条跑到 102%（主人看到的）
        // 照 `WQAccess.m:774` 的 `dispatch_apply`，计数是闭包外共享的。
        // 现在挪出来，跟 `out` / `doneCount` 同一把锁
        var nextChunk: Int64 = 0

        // `DispatchQueue.concurrentPerform` 就是 Swift 里 `dispatch_apply` 的等价物：
        // 它同步等所有 worker 跑完，所以函数返回时结果一定齐
        DispatchQueue.concurrentPerform(iterations: Int(workers)) { _ in
            var localOut: [Container] = []
            var localSeen = Set<String>()
            var localFid = fsid
            var lastPct = -1
            // **缓冲区用裸指针，不用 `withUnsafeMutableBufferPointer`。**
            //
            // 旧代码把 `buf.withUnsafe…` 放在**每个 inode** 里面 —— 千万次
            // 闭包构造 + 唯一性检查 + 析构，全是纯用户态开销，一次系统调用的钱
            // 花在包装上。现在一个 worker 分配一块，借到底
            let raw = UnsafeMutablePointer<CChar>.allocate(capacity: 1200)
            let cp = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, commonLen))
            cp.update(from: commonPrefixBytes, count: commonLen)
            defer {
                raw.deallocate()
                cp.deallocate()
            }
            let cap = 1200
            worker: while true {
                // 领块：同一个下标只能被一个 worker 拿到
                lock.lock()
                let mine = nextChunk
                nextChunk += 1
                lock.unlock()
                guard mine < chunks else { break worker }
                let first = scanFrom + mine * chunk
                let last = min(first + chunk - 1, scanTo)
                // **时间预算到点就收手**：把这一块之后的都放弃
                if Date() > deadline {
                    lock.lock()
                    unfinished = true
                    lock.unlock()
                    break worker
                }
                var ino = first
                while ino <= last {
                    // **每 128 个看一眼取消旗标 / 时间预算。** 不检查的话用户按「停」，
                    // 这趟 concurrentPerform 还会跑到几十分钟之后
                    if (ino & 127) == 0 {
                        if !Self.scanLive(scanGen) { break worker }
                        if Date() > deadline {
                            lock.lock()
                            unfinished = true
                            lock.unlock()
                            break worker
                        }
                    }
                    let n = fsgetpath(raw, cap, &localFid, UInt64(ino))
                    ino += 1
                    // ① 长度预筛：一次整数比较，最便宜的一关
                    guard n >= minPathLen, n <= maxPathLen else { continue }
                    // ② 公共前缀：一次 memcmp（36 字节，走 SIMD）
                    guard memcmp(raw, cp, commonLen) == 0 else { continue }
                    // ③ 分支：三个根的首字母互不相同，一跳选中，不用轮三个
                    let head = UInt8(bitPattern: raw[commonLen])
                    var hitRoot = false
                    for nd in needles where nd.first == head {
                        var ok = n > nd.sep
                        var k = 0
                        while ok, k < nd.rest.count {
                            if UInt8(bitPattern: raw[commonLen + 1 + k]) != nd.rest[k] {
                                ok = false
                                break
                            }
                            k += 1
                        }
                        // 分支名后面必须是 `/`，而且之后不能再有 `/`（只收直接子目录）
                        if ok, UInt8(bitPattern: raw[nd.sep]) != UInt8(ascii: "/") { ok = false }
                        if ok {
                            var j = nd.sep + 1
                            while j < n {
                                if UInt8(bitPattern: raw[j]) == UInt8(ascii: "/") {
                                    ok = false
                                    break
                                }
                                j += 1
                            }
                        }
                        if ok { hitRoot = true }
                        break
                    }
                    guard hitRoot else { continue }
                    let p = norm(String(cString: raw))
                    if localSeen.insert(p).inserted {
                        localOut.append(Container(path: p, cls: 0))
                    }
                }
                // 这一块扫完：把局部的并进共享，顺便报进度
                lock.lock()
                for c0 in localOut where seen.insert(c0.path).inserted {
                    out.append(c0)
                }
                localOut.removeAll(keepingCapacity: true)
                localSeen.removeAll(keepingCapacity: true)
                doneCount += last - first + 1
                if Int(mine) < doneBlocks.count { doneBlocks[Int(mine)] = true }
                let d = doneCount
                lock.unlock()
                // **进度写进静态值**（见 `scanProgress`）。不在这里调闭包 ——
                // 这个块在 worker 线程上跑，闭包捕获什么都麻烦。
                //
                // 只在**整数百分比**变化时才写：那个 setter 要抢一把 NSLock，
                // 而主线程每秒读一次就够，中间那些小数位没人看得见
                let frac = Double(d) / Double(total)
                let pct = Int(frac * 100)
                // **老趟不许再写进度。** 它已经被按停 / 被新一趟顶掉了，
                // 再写就会盖掉新一趟的进度条和半路结果
                if pct != lastPct, Self.scanLive(scanGen) {
                    lastPct = pct
                    Self.scanProgress = frac
                    // 顺手交一份「到目前找到的」—— 界面边扫边长，不是转圈等
                    lock.lock()
                    let snap = out
                    lock.unlock()
                    if !snap.isEmpty { Self.scanPartial = snap }
                }
                progress?(d, total)
            }
        }

        out.sort { $0.path < $1.path }
        // **扫完把新的上界写回去。** 下次就从这儿往后扫，不再从头来一遍
        //
        // **只有这趟真扫完（没被取消、也还是当前趟）才写上界。**
        // 取消时 worker 已经在 `break worker` 退出，但 `concurrentPerform`
        // 同步等所有 worker 返回，函数照走下来 —— 这时候把 `maxInode` 写上去，
        // 下一趟就从 `maxInode` 起扫：没扫到的那段（30% 就停，剩 70%）被永久跳过，
        // 秒回 0 个容器。被取消就不动上界，下一趟从上次的老上界接着扫，把漏掉的补上
        //
        // **判「还活着」而不只是「没被按停」**：老趟（已经被新一趟顶掉）就算
        // 旗标是新趟清过的，它的趟号也对不上 —— 照样不许写上界
        // **断点 = 从头连续做完的块数**（多 worker 乱序完成，取连续前缀才不漏）
        var contiguous = 0
        while contiguous < doneBlocks.count, doneBlocks[contiguous] { contiguous += 1 }
        let resume = min(scanTo, scanFrom + Int64(contiguous) * chunk)
        if unfinished, Self.scanLive(scanGen) {
            saveInodeHighWater(resume, fsid: fsid)
            setInodePending(true)
        } else if Self.scanLive(scanGen) {
            saveInodeHighWater(scanTo, fsid: fsid)
            setInodePending(false)
        }
        let span = "\(scanFrom)...\(scanTo)\(spanNote)"
        let stopNote = unfinished
            ? "；时间预算到点收手，连续扫完到 \(resume)，再调一次会从这儿接着扫"
            : ""
        let note = "inode: 扫 \(span)（\(workers) 线程，\(etaNote)）得到 \(out.count) 个容器"
            + "（App \(out.filter { $0.parent == rootApplication }.count)"
            + " / 扩展 \(out.filter { $0.parent == rootPluginKit }.count)"
            + " / daemon \(out.filter { $0.parent == rootDaemon }.count)）"
            + stopNote
        lastScanNote = note
        lastScanWindowed = rebuilding
        return (out, note)
    }

    /// **最近一次 inode 扫是不是窗口扫**（锚点 ±30 万，不是全盘）
    private static let windowLock = NSLock()
    private static var windowValue = false
    static var lastScanWindowed: Bool {
        get { windowLock.lock(); defer { windowLock.unlock() }; return windowValue }
        set { windowLock.lock(); windowValue = newValue; windowLock.unlock() }
    }

    /// **最近一次 inode 扫描的起止/重置说明**（给 container_list 回显，日志可见）
    private static let noteLock = NSLock()
    private static var noteValue = ""
    static var lastScanNote: String {
        get { noteLock.lock(); defer { noteLock.unlock() }; return noteValue }
        set { noteLock.lock(); noteValue = newValue; noteLock.unlock() }
    }

    // MARK: - fsgetpath 采样探测（照 WQ 的 wq_fsgetpath_sees_others）
    //
    // 有的 iOS 版本上 `fsgetpath` 只解析调用方自己的文件 —— 那种机器上
    // 全盘扫几十分钟一条别人的容器也找不到。先花 ~1 秒抽 20000 个点：
    // 一条自己家外面的路径都没有 → 当场收工，不烧那几十分钟。
    private struct SampleResult {
        var sampled = 0
        var resolved = 0
        var foreign = 0
        var millis = 0
        var idsPerSecond: Double = 0
        var seesOthers: Bool { foreign > 0 }
    }

    private static func sampleFsgetpath(fsgetpath: FSGetPath, fsid: fsid_t,
                                        maxInode: Int64) -> SampleResult {
        var r = SampleResult()
        let own = [norm(NSHomeDirectory()), norm(Bundle.main.bundlePath)]
        let stride = max(1, maxInode / 20000)
        // 起点随机偏一下，免得每次都抽到同一批
        let start = 1 + Int64(arc4random_uniform(UInt32(min(stride, Int64(UInt32.max)))))
        let raw = UnsafeMutablePointer<CChar>.allocate(capacity: 1200)
        let cap = 1200
        var localFid = fsid
        let t0 = Date()
        defer { raw.deallocate() }
        var ino = start
        while ino <= maxInode {
            r.sampled += 1
            let n = fsgetpath(raw, cap, &localFid, UInt64(ino))
            if n > 0 {
                r.resolved += 1
                let path = String(cString: raw)
                if !own.contains(where: { path.hasPrefix($0) }) {
                    r.foreign += 1
                }
            }
            ino += stride
        }
        r.millis = Int(Date().timeIntervalSince(t0) * 1000)
        if r.millis > 0 {
            r.idsPerSecond = Double(r.sampled) / (Double(r.millis) / 1000)
        }
        return r
    }

    // MARK: - LaunchServices 路线
    //
    // 照 `WQAccess.m:967-1010`。**Swift 里三个硬约束：**
    //
    //   ① `objc_msgSend` 没有可引用的符号，必须 `dlsym` + `unsafeBitCast`。
    //      **每套签名一套函数指针** —— ARM64 上它是裸跳转 ABI，
    //      强转成错误签名等于栈错位，随机崩。这四个 selector 全无参，一套够
    //   ② 类不存在时 `NSClassFromString` 返回 nil。iOS 上这个类由
    //      MobileCoreServices 提供，系统进程通常已映进来；稳妥做法是先按名字找，
    //      nil 了再 dlopen 候选路径。**顺序不能反**
    //   ③ **Swift catch 不到 NSException**（源码 `:996-999` 的 `@catch` 没有等价物）。
    //      LS 一旦抛异常，Swift 侧直接进程崩，不是返回 nil。
    //      所以每个 selector 都先 `responds(to:)` 判一遍，能预判的全预判掉
    //
    // **为什么这一路在 iOS 27 上反而更要紧**：MCM 在 26+ 对第三方 App 往往只回
    // 它自己那一个容器（或干脆一个都不回 —— 主人这台 27.2.1 就是 `class none`），
    // 而 LaunchServices 走的是另一套查询路径，不受 MCM 那道限制

    /// `id (*)(id, SEL)`，四个 selector 都无参
    private typealias SendNoArg = @convention(c) (AnyObject, Selector) -> UnsafeMutableRawPointer?

    private static let sendNoArg: SendNoArg? = {
        guard let h = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(h) }
        guard let p = dlsym(h, "objc_msgSend") else { return nil }
        return unsafeBitCast(p, to: SendNoArg.self)
    }()

    private static func obj(_ p: UnsafeMutableRawPointer?) -> AnyObject? {
        guard let p else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(p)).takeUnretainedValue()
    }

    private static func workspaceClass() -> AnyClass? {
        if let c = NSClassFromString("LSApplicationWorkspace") { return c }
        for path in ["/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices",
                     "/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices"] {
            // **故意不 dlclose**：类被卸载会留下悬空 Class
            if let h = dlopen(path, RTLD_LAZY | RTLD_LOCAL) {
                _ = h
                if let c = NSClassFromString("LSApplicationWorkspace") { return c }
            }
        }
        return nil
    }

    /// LaunchServices 一路：查每个 App / 扩展的 `dataContainerURL`
    private static func lsapiList() -> (list: [Container], note: String) {
        guard let cls = workspaceClass() else {
            return ([], "lsapi: LSApplicationWorkspace 类不存在（候选路径都没命中）")
        }
        guard let send = sendNoArg else {
            return ([], "lsapi: objc_msgSend 取不到（dlopen(nil) + dlsym 失败）")
        }
        let selDefault = NSSelectorFromString("defaultWorkspace")
        let selApps = NSSelectorFromString("allInstalledApplications")
        let selURL = NSSelectorFromString("dataContainerURL")
        let selBID = NSSelectorFromString("bundleIdentifier")
        let selPlugins = NSSelectorFromString("plugInKitPlugins")

        // **每一跳都先判 responds 再调。** Swift 接不住 NSException，
        // 一次没有保护的调用就是一次崩溃
        guard (cls as? NSObject.Type)?.responds(to: selDefault) == true else {
            return ([], "lsapi: LSApplicationWorkspace 不响应 defaultWorkspace")
        }
        guard let workspace = obj(send(cls as AnyObject, selDefault)) else {
            return ([], "lsapi: defaultWorkspace 返回 nil")
        }
        guard let ws = workspace as? NSObject, ws.responds(to: selApps) else {
            return ([], "lsapi: workspace 不响应 allInstalledApplications")
        }
        guard let raw = obj(send(workspace, selApps)), let apps = raw as? [AnyObject] else {
            return ([], "lsapi: allInstalledApplications 没给数组（nil 或类型不符）")
        }
        if apps.isEmpty {
            return ([], "lsapi: allInstalledApplications 回了个空数组")
        }

        var picked: [String: UInt64] = [:]      // norm path -> 假 class（lsapi 不分 class）
        var proxies = 0, plugins = 0
        var noURL = 0, noBID = 0, notArray = 0, outside = 0

        func add(_ proxy: AnyObject) {
            guard let o = proxy as? NSObject else { noURL += 1; return }
            guard o.responds(to: selURL), o.responds(to: selBID) else { noURL += 1; return }
            guard let urlObj = obj(send(proxy, selURL)) else { noURL += 1; return }
            guard let bidObj = obj(send(proxy, selBID)) else { noBID += 1; return }
            var raw = ""
            if let u = urlObj as? URL { raw = u.path }
            else if let u = urlObj as? NSURL { raw = (u.path ?? "") }
            guard !raw.isEmpty else { noURL += 1; return }
            guard let bid = bidObj as? String, !bid.isEmpty else { noBID += 1; return }
            let p = norm(raw)
            let parent = (p as NSString).deletingLastPathComponent
            guard roots.contains(parent) else { outside += 1; return }
            if picked[p] == nil { picked[p] = 0 }
        }

        for app in apps {
            proxies += 1
            add(app)
            // **`plugInKitPlugins` 源码只认 `NSArray`**（`WQAccess.m:994` 两处
            // `isKindOfClass:NSArray.class`）。有的系统版本它回 `NSSet`，
            // 那种版本上 WQ 的扩展容器数是 0 且不报错 —— 我们两种都收，
            // 差别写进 note 里，不假装跟它一致
            guard let o = app as? NSObject, o.responds(to: selPlugins) else { continue }
            guard let coll = obj(send(app, selPlugins)) else { continue }
            var list: [AnyObject] = []
            if let a = coll as? [AnyObject] {
                list = a
            } else if let s = coll as? NSSet {
                // **必须走 `NSSet`，不能写 `Set<AnyObject>`。**
                // Swift 的 `Set` 要求 `Element: Hashable`，而 `AnyObject` 不满足 ——
                // 那是编译期错（`type 'AnyObject' does not conform to protocol 'Hashable'`）。
                //
                // **而且 `NSSet.allObjects` 的类型是 `[Any]`，不是 `[AnyObject]`** ——
                // 直接赋给 `[AnyObject]` 又是一条编不过（`cannot assign value of
                // type '[Any]' to type '[AnyObject]'`）。要再过一道 map。
                // 这两个错连着栽了两趟云端构建，都记在 swift-types 的判据里了
                list = s.allObjects.map { $0 as AnyObject }
                notArray += 1
            } else {
                continue
            }
            for p in list { plugins += 1; add(p) }
        }

        var out: [Container] = picked.keys.map { Container(path: $0, cls: 0) }
        out.sort { $0.path < $1.path }
        let appN = out.filter { $0.parent == rootApplication }.count
        let plugN = out.filter { $0.parent == rootPluginKit }.count
        var note = "LaunchServices: \(proxies) 个代理 / \(plugins) 个扩展 → "
            + "\(appN) App / \(plugN) 扩展容器"
        if noURL > 0 { note += "；\(noURL) 个没拿到 dataContainerURL" }
        if noBID > 0 { note += "；\(noBID) 个没拿到 bundleIdentifier" }
        if notArray > 0 { note += "；plugInKitPlugins 回了 NSSet（\(notArray) 次，WQ 那边会算 0）" }
        if outside > 0 { note += "；非三根的 \(outside) 个未计入" }
        return (out, note)
    }

    /// 系统域在 iOS 27 上可达性变了（`WQAccess.m:242-248` / `244-247`）
    private static var systemAreasReachable: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
    }

    /// containermanager 一路：class 扫 1...14，按三根过滤，路径 norm
    private static func mcmList() -> (list: [Container], note: String) {
        guard let s = symbols else {
            return ([], handle == nil
                ? "containermanager 拉不起来（这个系统版本可能没这个 dylib）"
                : "基础私有符号缺了（系统版本对不上）")
        }
        guard let iterate = s.iterate, let getPath = s.getPath else {
            return ([], "枚举用的两个符号取不到（container_query_iterate_results_sync "
                + "/ container_object_get_path）—— 这个系统版本上列不了清单")
        }
        var out: [Container] = []
        var seen = Set<String>()
        var perClass: [String] = []
        var createFailures: [UInt64] = []
        var outsideRoots = 0

        // **1...14 全问。** 见 `WQAccess.m:1033`
        for cls in UInt64(1)...UInt64(14) {
            guard let query = s.create() else {
                createFailures.append(cls)
                continue
            }
            s.setClass(query, cls)
            var count = 0
            // **块里只读路径字符串，不碰文件** —— 不 open、不 stat，
            // 所以这一步不存在「读到别人内容」的问题（同 `WQAccess.m:1039-1047`）
            iterate(query, { obj in
                guard let cstr = obj.flatMap({ getPath($0) }) else { return true }
                let raw = String(cString: cstr)
                guard !raw.isEmpty else { return true }
                count += 1
                let p = norm(raw)
                let parent = (p as NSString).deletingLastPathComponent
                // 不在三根里的（AppGroup、SystemData 那些）不是 App 容器
                guard roots.contains(parent) else {
                    outsideRoots += 1
                    return true
                }
                if seen.insert(p).inserted {
                    out.append(Container(path: p, cls: cls))
                }
                // **必须 true**：false 会让枚举提前停掉
                return true
            })
            s.free(query)
            if count > 0 { perClass.append("\(cls):\(count)") }
        }
        out.sort { $0.path < $1.path }
        let apps = out.filter { $0.parent == rootApplication }.count
        let plugs = out.filter { $0.parent == rootPluginKit }.count
        let daemons = out.filter { $0.parent == rootDaemon }.count
        var note = "containermanager: \(apps) App / \(plugs) 扩展 / \(daemons) daemon"
        note += "（按 class " + (perClass.isEmpty ? "none" : perClass.joined(separator: " ")) + "）"
        if !createFailures.isEmpty {
            note += "；create() 失败 class "
                + createFailures.map(String.init).joined(separator: ",")
        }
        if outsideRoots > 0 { note += "；非三根的 \(outsideRoots) 个未计入" }
        return (out, note)
    }

    /// 按 class 分堆计数，给界面一句话用
    static func summarize(_ list: [Container]) -> String {
        guard !list.isEmpty else { return "一个容器都没列到" }
        var byClass: [UInt64: Int] = [:]
        for c in list { byClass[c.cls, default: 0] += 1 }
        let parts = byClass.keys.sorted().map { "class \($0)：\(byClass[$0]!) 个" }
        return "共 \(list.count) 个容器（\(parts.joined(separator: "，"))）"
    }

    // MARK: - 读一个路径下的东西
    //
    // **这才是「碰到别人文件内容」的那一步**，所以要过申请闸门。
    // 仍然只读：只 `readDirectory` 和 `open(O_RDONLY)`，不写、不删、不改名

    /// 一个目录项
    struct Entry: Sendable {
        var name: String
        var isDir: Bool
        var size: Int64
    }

    // 当前安装以 home 为准。旧记录可能与本次安装的 bundle id 相同。
    // 本机分支只依赖正常文件权限，不给探测器伪造句柄，也不通过链接离开 home。
    static func belongsToCurrentHome(_ path: String) -> Bool {
        let home = currentContainerPath
        let target = norm(path)
        return target == home || target.hasPrefix(home + "/")
    }

    private static func readPermission(_ path: String) -> Outcome? {
        guard belongsToCurrentHome(path) else {
            return grantAccess(path: path)
        }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard belongsToCurrentHome(resolved) else {
            return .failed(code: -1, why: "链接指向当前 Near 容器之外。")
        }
        return nil
    }

    /// 列一个目录下的东西（名字 + 是否目录 + 大小）。**只读**
    ///
    /// - Returns: 成功给清单；失败给一句话
    static func listDirectory(_ path: String, limit: Int = 200) -> Fallible<[Entry]> {
        let granted = readPermission(path)
        // 用到的 handle 读完之后要 release —— 反复扫描/读文件不带 release 会
        // 累积内核句柄（WorkBuddy 审查 建议 4）
        var handle: Int64 = 0
        if case .granted(let h) = granted { handle = h }
        defer { if handle > 0 { _ = symbols?.release(handle) } }
        // **先把扩展放掉再读？不 —— 要读就得留着它。**
        // 但我们的 `grantAccess` 会在里面换回 Caches，而扩展是进程级的，
        // 换回来不影响已经 consume 的 handle。读操作在它返回之后仍然有效
        switch granted {
        case nil, .granted:
            break
        case .tokenButDenied:
            return .no("拿到 token 但打不开这个路径 —— 沙盒没放行")
        case .unavailable(let why):
            return .no("这套办法不可用：\(why)")
        case .failed(_, let why):
            return .no(why)
        }
        let url = URL(fileURLWithPath: path)
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: path)
        } catch {
            let e = error as NSError
            return .no("目录枚举失败：\(e.localizedDescription)（\(e.domain) \(e.code)）")
        }
        var out: [Entry] = []
        for name in names.prefix(limit) {
            let sub = url.appendingPathComponent(name)
            var isDir: ObjCBool = false
            _ = FileManager.default.fileExists(atPath: sub.path, isDirectory: &isDir)
            let size: Int64 = {
                guard let a = try? FileManager.default.attributesOfItem(atPath: sub.path) else { return 0 }
                return (a[.size] as? Int64) ?? 0
            }()
            out.append(Entry(name: name, isDir: isDir.boolValue, size: size))
        }
        return .ok(out)
    }

    /// 读一个文件的内容（**只读**，带大小上限）
    ///
    /// 上限是硬要求：不设的话模型读一个 2GB 的视频就把进程撑爆了。
    /// 256 KB 够读配置、日志、数据库导出这类文本
    static func readFile(_ path: String, maxBytes: Int = 256 * 1024) -> Fallible<String> {
        let granted = readPermission(path)
        // 读完（不管走哪个分支）都把 handle 放掉 —— 见 listDirectory 同样那一段
        var handle: Int64 = 0
        if case .granted(let h) = granted { handle = h }
        defer { if handle > 0 { _ = symbols?.release(handle) } }
        switch granted {
        case nil, .granted: break
        case .tokenButDenied:
            return .no("拿到 token 但打不开这个路径 —— 沙盒没放行")
        case .unavailable(let why):
            return .no("这套办法不可用：\(why)")
        case .failed(_, let why):
            return .no(why)
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return .no("这个路径读不到属性")
        }
        let size = (attrs[.size] as? Int64) ?? 0
        if size > Int64(maxBytes) {
            return .no("文件 \(size) 字节，超过上限 \(maxBytes) —— "
                + "太大了，不适合整段读回来")
        }
        guard let data = FileManager.default.contents(atPath: path) else {
            return .no("读不出来（可能不是普通文件，或者没有读权限）")
        }
        // 二进制直接说，别吐一堆乱码给模型
        if let text = String(data: data, encoding: .utf8) {
            return .ok(text)
        }
        return .no("这个文件不是 UTF-8 文本（\(data.count) 字节，看着是二进制）")
    }

    /// **按字节读**（二进制文件也读得动）。返回 `(data, truncated)`。
    ///
    /// 2026-12-17 主人报：`container_read` 读 AppGroup 的 metadata plist 直接报
    /// 「这个文件不是 UTF-8 文本（581 字节，看着是二进制）」—— 别的 App 的
    /// plist / sqlite / 缓存基本都是二进制。所以多开一条按字节读的路。
    ///
    /// - Parameters:
    ///   - path: 文件完整路径
    ///   - maxBytes: 最多读多少（默认 1 MB）
    ///   - offset: 从第几个字节开始（默认 0，分块读用）
    static func readBytes(_ path: String, offset: Int = 0,
                          maxBytes: Int = 1024 * 1024) -> Fallible<(data: Data, truncated: Bool)> {
        var handle: Int64 = 0
        let granted = readPermission(path)
        if case .granted(let h) = granted { handle = h }
        defer { if handle > 0 { _ = symbols?.release(handle) } }
        switch granted {
        case nil, .granted: break
        case .tokenButDenied:
            return .no("拿到 token 但打不开这个路径 —— 沙盒没放行")
        case .unavailable(let why):
            return .no("这套办法不可用：\(why)")
        case .failed(_, let why):
            return .no(why)
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return .no("这个路径读不到属性")
        }
        let size = (attrs[.size] as? Int64) ?? 0
        let start = max(0, offset)
        guard start < size || size == 0 else {
            return .no("offset \(start) 超出文件大小 \(size)")
        }
        guard let fh = FileHandle(forReadingAtPath: path) else {
            return .no("打不开文件（可能不是普通文件，或者没有读权限）")
        }
        defer { try? fh.close() }
        try? fh.seek(toOffset: UInt64(start))
        let data: Data
        do {
            data = try fh.read(upToCount: max(1, maxBytes)) ?? Data()
        } catch {
            return .no("读失败：\(error.localizedDescription)")
        }
        // 文件头 64 字节里有没有 NUL → 大概就是二进制
        let isBinary = data.prefix(64).contains(0)
        return .ok((data, isBinary || start + data.count < size))
    }

    /// **写文件（覆盖或追加）**。底层 token 是 read-write，能力层面补上这条。
    ///
    /// 2026-12-17 主人实测：写当前 App 的 workspace / tmp、写别的 App 容器的 tmp，
    /// 全部回「拿到 token 但打不开这个路径 —— 沙盒没放行」。两个根因：
    ///   ① `opens()` 把 ENOENT（新文件还不存在）也当成「沙盒拒绝」，于是给
    ///      「要新建的文件」申请 token 永远判成 tokenButDenied；
    ///   ② 申请 token 的目标应该是**父目录**（WQ 的 `wq_open` 就是这么做的：
    ///      先 `wq_grant(父目录)` 再 open 文件）—— 对新建文件本身没法申请。
    ///
    /// 现在：直接 open(O_WRONLY|O_CREAT) 试一次；EPERM 才申请（先父目录、再文件），
    /// 每次重试都把真实 errno 记下来 —— 报错能看出是 EPERM / EACCES / ENOENT。
    static func writeFile(_ path: String, data: Data, append: Bool = false) -> Fallible<Int> {
        guard !path.isEmpty else { return .no("路径是空的") }
        let fm = FileManager.default
        let parent = (path as NSString).deletingLastPathComponent
        var handles: [Int64] = []
        defer { for h in handles where h > 0 { _ = symbols?.release(h) } }

        // 父目录不存在就先建（自己容器里的目录可不申请就能建）
        if !parent.isEmpty, !fm.fileExists(atPath: parent) {
            try? fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }

        // ① 直接写（自己容器 / 本来就放行）
        func attemptOpen() -> (fd: Int32, err: Int32) {
            let flags: Int32 = O_WRONLY | O_CREAT | (append ? O_APPEND : O_TRUNC)
            let fd = open(path, flags, 0o644)
            if fd >= 0 { return (fd, 0) }
            return (-1, errno)
        }

        var fd: Int32 = -1
        var err: Int32 = 0
        (fd, err) = attemptOpen()
        if fd < 0, err == EPERM {
            // ② 申请：先父目录（新建文件时只有它能申请）
            var g = grantAccess(path: parent)
            if case .granted(let h) = g { handles.append(h) } else if case .tokenButDenied(let h) = g { handles.append(h) }
            (fd, err) = attemptOpen()
            if fd < 0, err == EPERM {
                // ③ 再文件本身（覆盖已有文件时）
                g = grantAccess(path: path)
                if case .granted(let h) = g { handles.append(h) } else if case .tokenButDenied(let h) = g { handles.append(h) }
                (fd, err) = attemptOpen()
            }
        }
        guard fd >= 0 else {
            return .no("写不进 \(path)：open 失败 \(errnoText(err))")
        }
        // 一次发整块；数据量可能大，循环写到完
        var offset = 0
        let total = data.count
        while offset < total {
            let n = data.withUnsafeBytes { raw -> Int in
                let base = raw.baseAddress!.advanced(by: offset)
                return write(fd, base, total - offset)
            }
            if n <= 0 {
                let e = errno
                close(fd)
                return .no("写 \(path) 中途失败（已写 \(offset)/\(total) 字节）：\(errnoText(e))")
            }
            offset += n
        }
        close(fd)
        return .ok(total)
    }

    /// **删文件 / 目录**（只删你给的那个路径，递归删除要多显式）
    static func deletePath(_ path: String, recursive: Bool = false) -> Fallible<String> {
        guard !path.isEmpty else { return .no("路径是空的") }
        // **先 lstat 看存不存在，再申请 token** —— 原来的顺序是「没授权就报
        // 沙盒没放行」，路径写错了也显示成权限问题（主人 2026-12-17 报的）
        var st = stat()
        let probe = path.withCString { lstat($0, &st) }
        if probe != 0 {
            let e = errno
            if e == ENOENT { return .no("路径不存在：\(path)（\(errnoText(e))）") }
            if e != EPERM { return .no("stat 不了 \(path)：\(errnoText(e))") }
            // EPERM → 要 token 才能 stat
        }
        var handle: Int64 = 0
        let granted = grantAccess(path: path)
        if case .granted(let h) = granted { handle = h }
        if case .tokenButDenied(let h) = granted { handle = h }
        defer { if handle > 0 { _ = symbols?.release(handle) } }
        if probe != 0 {
            switch granted {
            case .unavailable(let why): return .no("这套办法不可用：\(why)")
            case .failed(_, let why): return .no(why)
            default: break
            }
            let again = path.withCString { lstat($0, &st) }
            if again != 0 {
                return .no("拿不到 \(path) 的 stat：\(errnoText(errno))")
            }
        }
        let isDir = (st.st_mode & S_IFMT) == S_IFDIR
        if isDir && !recursive {
            return .no("这是个目录，要删它得带 recursive")
        }
        let r = path.withCString { recursive ? remove($0) : unlink($0) }
        if r != 0 {
            return .no("删不掉 \(path)：\(errnoText(errno))")
        }
        return .ok(isDir ? "删掉了目录：\(path)" : "删掉了文件：\(path)")
    }

    /// **看一个路径的元信息**（大小、类型、修改时间、权限）
    ///
    /// 2026-12-17 主人报：不存在的路径也报「拿到 token 但打不开」，
    /// 看不出是 ENOENT 还是权限问题。现在 lstat 先探，报错带 errno。
    static func statPath(_ path: String) -> Fallible<[String: Any]> {
        guard !path.isEmpty else { return .no("路径是空的") }
        var st = stat()
        var probe = path.withCString { lstat($0, &st) }
        var firstErr = probe == 0 ? 0 : errno
        var handle: Int64 = 0
        if probe != 0 {
            if firstErr == ENOENT {
                return .no("路径不存在：\(path)（\(errnoText(firstErr))）")
            }
            if firstErr == EPERM {
                let granted = grantAccess(path: path)
                if case .granted(let h) = granted { handle = h }
                if case .tokenButDenied(let h) = granted { handle = h }
                if case .unavailable(let why) = granted { return .no("这套办法不可用：\(why)") }
                if case .failed(_, let why) = granted { return .no(why) }
                probe = path.withCString { lstat($0, &st) }
                firstErr = probe == 0 ? 0 : errno
            }
        }
        defer { if handle > 0 { _ = symbols?.release(handle) } }
        guard probe == 0 else {
            return .no("stat 不到 \(path)：\(errnoText(firstErr))")
        }
        let isDir = (st.st_mode & S_IFMT) == S_IFDIR
        return .ok([
            "path": path,
            "exists": true,
            "is_dir": isDir,
            "size": Int64(st.st_size),
            "mode": Int(st.st_mode & 0o777),
            "uid": Int(st.st_uid),
            "modified": Int(st.st_mtimespec.tv_sec)
        ])
    }

    /// 这台机器上这套办法大概能不能用（只看符号层，不申请任何东西）
    static func availability() -> String {
        if handle == nil { return "containermanager 拉不起来" }
        if symbols == nil { return "私有符号缺了" }
        return ""
    }

    /// 系统版本上有没有问题。nil = 这个版本还能用
    ///
    /// **计算逻辑跟 `NearSandboxProbe` 里那份是同一套口径**
    /// （`26.7.3+ / 27.3 beta2+ / 27.4+ / 28+ 已封`），但那边是私有实现，
    /// 这页拿不到，所以在这儿再写一遍。
    /// **两处不许分家** —— `wq-check` 会同时核这两个文件里的边界值
    static func versionIssue() -> String? {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let b = osBuildNumber()
        guard osPatched(version: v, build: b) else { return nil }
        return "iOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
            + (b.isEmpty ? "" : "（\(b)）")
            + " 上苹果已封堵，这个开关打开了也不会生效"
    }

    /// 照 Erosion `DeviceInfoHelpers.swift:44-71` 的实测边界
    private static func osPatched(version v: OperatingSystemVersion, build: String) -> Bool {
        // iOS 26 上这套机制退化：只能到单个容器，26.7.3 起连这个也封
        if v.majorVersion == 26 {
            return v.minorVersion > 7 || (v.minorVersion == 7 && v.patchVersion >= 3)
        }
        // 16–25：符号形状没验证过，**当作不可用**（不是「大概能用」）
        if v.majorVersion < 26 { return true }
        if v.majorVersion > 27 { return true }
        if v.minorVersion > 3 { return true }
        if v.minorVersion == 3 {
            if v.patchVersion > 0 { return true }
            let n = build.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            // 27.3 beta 1 还通，beta 2 起封
            if n.hasPrefix("24C503") { return false }
            if n.hasPrefix("24C") { return true }
            return false
        }
        return false        // 27.0 / 27.1 / 27.2.x
    }

    /// **目录枚举路：拿一个 sandbox 扩展，然后直接列三个根。**
    ///
    /// 三个根（`/private/var/mobile/Containers/Data/Application` 等）里
    /// 每个条目就是一个容器。`contentsOfDirectory` 读一次目录项 = 几个毫秒，
    /// 跟逐个 inode 号问 `fsgetpath`（千万次）不是一个量级。
    ///
    /// 能不能成取决于这台 iOS 上 `grantAccess` 拿到的 token 是否真的放行
    /// 那个**父目录**（有的版本 token 只对具体容器内的路径有效）。
    /// 任一根成功就返回那一份；全失败就 nil —— 落回后面几条路
    private static func dirListViaToken() -> (list: [Container], note: String)? {
        var out: [Container] = []
        var tried = 0
        var granted = 0
        var firstWhy = ""
        for root in roots {
            tried += 1
            let outcome = grantAccess(path: root)
            var releaseHandle: Int64 = 0
            if case .granted(let h) = outcome { releaseHandle = h }
            // **读目录之前不许 release**（握着 handle 才有权限）—— defer 在
            // 这一轮循环体退出时（含 continue）才跑，所以读目录用的是活的 handle
            defer { if releaseHandle > 0 { _ = symbols?.release(releaseHandle) } }
            switch outcome {
            case .granted:
                granted += 1
            case .tokenButDenied:
                if firstWhy.isEmpty { firstWhy = "拿到 token 但父目录不放行" }
                continue
            case .unavailable(let why):
                if firstWhy.isEmpty { firstWhy = why }
                continue
            case .failed(_, let why):
                if firstWhy.isEmpty { firstWhy = why }
                continue
            }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: root) else {
                if firstWhy.isEmpty { firstWhy = "token 拿到了，contentsOfDirectory 还是失败" }
                continue
            }
            for name in names {
                // 直接子目录；跳过点开头的
                if name.hasPrefix(".") { continue }
                let p = norm(root + "/" + name)
                out.append(Container(path: p, cls: 0))
            }
        }
        let note = "目录枚举: 试 \(tried) 根，拿到 token \(granted) 根 → \(out.count) 个"
            + (out.isEmpty && !firstWhy.isEmpty ? "（\(firstWhy)）" : "")
        if out.isEmpty { return nil }
        out.sort { $0.path < $1.path }
        return (out, note)
    }

    /// **lsd 的 LaunchServices 数据库（bdsl CSStore）** 路线。
    ///
    /// 2026-12-17：MCM 与 LaunchServices 两条注册式路线在 iOS 27.2.1 上都被掐
    /// （前者回 0，后者 allInstalledApplications 回空数组）。但 lsd 写的库还在：
    /// `/private/var/mobile/Containers/Data/InternalDaemon/<uuid>/Library/Caches/
    ///  com.apple.LaunchServices-<hash>.csstore`
    ///
    /// 从它里能读出「bundle id + App 名 → data container 路径」。只要 grantAccess 能拿到
    /// InternalDaemon 容器的 token，就能把这个库读出来 —— **毫秒级**，
    /// 不用扫 inode。
    private static func csStoreList() -> (list: [Container], note: String) {
        let r = csStoreBundleMap()
        var list: [Container] = r.map.map {
            Container(path: $0.key, cls: 0, bundleID: $0.value, appName: r.names[$0.key] ?? "")
        }
        list.sort { $0.path < $1.path }
        return (list, r.note)
    }

    /// **只取 bdsl 的「容器路径 → bundle id / App 名」映射**
    ///
    /// 2026-12-18：`rootDaemon` 这个父目录拿不到 token（主人日志 code=-6）时
    /// 以前直接放弃；现在**对每个 daemon 容器路径单独 grantAccess** 再列
    /// `Library/Caches` 找 store —— 具体容器路径比父目录好拿（主人实测
    /// 对 00D7AAC7 那个容器读 metadata 是通的）
    ///
    /// **结果缓存 120 秒**：一次 `container_list` 里 `csStoreList()` 与
    /// `enrichBundleIDs()` 都会调它 —— 不缓存就要对 30 多个 daemon 容器
    /// 各做一遍 grantAccess（每次换 Caches + 还原）
    private static let storeCacheLock = NSLock()
    private static var storeCacheAt: Date = .distantPast
    private static var storeCacheValue: (map: [String: String], names: [String: String], note: String)?

    /// **本次清单里的 daemon 容器**（找 store 的候选，比翻旧快照准）
    private static let storeHintLock = NSLock()
    private static var storeHintDaemons: [String] = []

    private static func takeStoreHintDaemons() -> [String] {
        storeHintLock.lock(); defer { storeHintLock.unlock() }
        return storeHintDaemons
    }

    private static func csStoreBundleMap() -> (map: [String: String], names: [String: String], note: String) {
        storeCacheLock.lock()
        if let v = storeCacheValue, Date().timeIntervalSince(storeCacheAt) < 120 {
            storeCacheLock.unlock()
            return v
        }
        storeCacheLock.unlock()
        let fresh = csStoreBundleMapUncached()
        storeCacheLock.lock()
        storeCacheValue = fresh
        storeCacheAt = Date()
        storeCacheLock.unlock()
        return fresh
    }

    private static func csStoreBundleMapUncached() -> (map: [String: String], names: [String: String], note: String) {
        // ① 先试父目录
        let outcome = grantAccess(path: rootDaemon)
        var handle: Int64 = 0
        if case .granted(let h) = outcome { handle = h }
        var daemonDirs: [String] = []
        var why = ""
        if case .granted = outcome {
            if let names = try? FileManager.default.contentsOfDirectory(atPath: rootDaemon) {
                daemonDirs = names.filter { !$0.hasPrefix(".") }
                    .map { norm(rootDaemon + "/" + $0) }
            }
            if handle > 0 { _ = symbols?.release(handle); handle = 0 }
        } else {
            switch outcome {
            case .tokenButDenied: why = "拿到 token 但 InternalDaemon 不放行"
            case .unavailable(let s): why = s
            case .failed(_, let s): why = s
            default: break
            }
        }
        // ② 父目录不行 → 从快照 / 上次扫到的清单里找 daemon 容器
        if daemonDirs.isEmpty {
            daemonDirs = scanDaemonContainers()
        }
        if daemonDirs.isEmpty {
            daemonDirs = takeStoreHintDaemons()
        }
        let tried = daemonDirs.count
        guard !daemonDirs.isEmpty else {
            return ([:], [:], "lsd bdsl: " + (why.isEmpty
                ? "没有 daemon 容器可试（父目录列不出来，快照里也没有 InternalDaemon）"
                : "\(why)（0 个 daemon 容器）"))
        }
        // ③ **逐个容器试**：grantAccess(容器的 Library/Caches) 成功才能列目录
        let found = findStoreByGranting(daemonDirs)
        guard let path = found.path else {
            return ([:], [:], "lsd bdsl: 试了 \(tried) 个 daemon 容器（拿到 token \(found.granted) 个）"
                + "没找到 LaunchServices 的 .csstore")
        }
        // 读 store 文件本身也要 token —— 跟列它目录用的是同一把
        let outcome2 = grantAccess(path: path)
        var h2: Int64 = 0
        if case .granted(let x) = outcome2 { h2 = x }
        defer { if h2 > 0 { _ = symbols?.release(h2) } }
        if case .tokenButDenied = outcome2 {
            return ([:], [:], "lsd bdsl: 找到 store 但拿不到它的 token（\(path)）")
        }
        let parsed = NearContainerStore.loadStore(path)
        let n = parsed.pairs.count
        return (parsed.pairs, parsed.names,
                "lsd bdsl: " + (n > 0 ? "\(n) 个容器（\(parsed.note)）" : parsed.note))
    }

    /// **逐个 daemon 容器试着找 LaunchServices 的 .csstore。**
    ///
    /// 2026-12-18 主人报：`lsd bdsl` 0 个 daemon 容器、拿不到 query 的 token。
    /// 父目录的 token 拿不到，不代表具体容器路径的也拿不到 —— 每个容器
    /// 单独 `grantAccess(容器/Library/Caches)`，成功就列一遍找 store，
    /// 找不到就放掉 handle 试下一个。只读目录名，不读文件内容
    private static func findStoreByGranting(_ dirs: [String]) -> (path: String?, granted: Int) {
        var granted = 0
        var best: (path: String, mtime: Date)?
        let fm = FileManager.default
        for c in dirs {
            let caches = c + "/Library/Caches"
            let o = grantAccess(path: caches)
            var h: Int64 = 0
            if case .granted(let x) = o { h = x; granted += 1 }
            if case .tokenButDenied(let x) = o { h = x; granted += 1 }
            defer { if h > 0 { _ = symbols?.release(h) } }
            guard case .granted = o else { continue }
            guard let names = try? fm.contentsOfDirectory(atPath: caches) else { continue }
            for n in names where n.hasPrefix("com.apple.LaunchServices-") && n.hasSuffix(".csstore") {
                let p = caches + "/" + n
                guard let attrs = try? fm.attributesOfItem(atPath: p),
                      let size = (attrs[.size] as? NSNumber)?.intValue,
                      size >= 0x1000, size <= 64 * 1024 * 1024 else { continue }
                guard let fh = FileHandle(forReadingAtPath: p),
                      let head = try? fh.read(upToCount: 4),
                      head.count == 4, head == Data("bdsl".utf8) else { continue }
                try? fh.close()
                let m = (attrs[.modificationDate] as? Date) ?? Date.distantPast
                if best == nil || m > best!.mtime { best = (p, m) }
            }
        }
        return (best?.path, granted)
    }

    /// **去磁盘上翻 InternalDaemon 的容器路径**（lsd bdsl 兜底用）。
    ///
    /// 不靠 `grantAccess(rootDaemon)` 的 token —— 被拒时这条路还能走：
    /// 直接在 `/private/var/mobile/Containers/Data/InternalDaemon` 读目录项，
    /// 或从已扫到的容器清单里筛 parent == rootDaemon 的。
    /// **三处都找**：快照、上次 inode 扫的结果（scanPartial）、本次 inode 结果。
    private static func scanDaemonContainers() -> [String] {
        if let names = try? FileManager.default.contentsOfDirectory(atPath: rootDaemon) {
            let dirs = names.filter { !$0.hasPrefix(".") }
                .map { norm(rootDaemon + "/" + $0) }
            if !dirs.isEmpty { return dirs }
        }
        if let snap = loadSnapshot() {
            let ds = snap.list.filter { $0.parent == rootDaemon }.map(\.path)
            if !ds.isEmpty { return ds }
        }
        let partial = scanPartial
        if !partial.isEmpty {
            let ds = partial.filter { $0.parent == rootDaemon }.map(\.path)
            if !ds.isEmpty { return ds }
        }
        return []
    }

    /// `kern.osversion`，例如 `24C5049d`
    private static func osBuildNumber() -> String {
        var buf = [CChar](repeating: 0, count: 16)
        var len = size_t(buf.count - 1)
        guard sysctlbyname("kern.osversion", &buf, &len, nil, 0) == 0,
              let s = String(validatingUTF8: buf) else { return "" }
        return s
    }

    // MARK: - 扫描结果落盘（给 MCP 工具读）
    //
    // **为什么要存一份**：模型通过 `container_list` 那三个工具要读清单，
    // 每次调用都重扫一遍是几百毫秒 —— 而 MCP 工具是「一问一答」，
    // 慢一点模型就多等一轮推理。扫描结果变化很少，存一份 JSON 就够。
    //
    // 存在 App Group 的 Library 里（不放 Caches：Caches 可能被系统清），
    // 而且**只存路径字符串**，不存任何文件内容

    private static var snapshotURL: URL? {
        if let gid = resolvedGroupID,
           let groupRoot = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: gid) {
            let library = groupRoot.appendingPathComponent("Library")
            if !FileManager.default.fileExists(atPath: library.path) {
                try? FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            }
            return library.appendingPathComponent("near-containers.json")
        }
        // **App Group 没给（自签被剥 / 装到一半）也得有地方存** —— 退回 App 自己的 Library。
        // 以前这里 return nil：快照根本不落盘，每次调用都当「没底子」重扫
        if let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first {
            return lib.appendingPathComponent("near-containers.json")
        }
        return nil
    }

    /// 快照在钥匙串里的备份（**重装 / 换容器之后还活着**）。
    /// 主人 12-21：换容器 / 重装后 App Group 里的那份没了 → 只剩 37 个。
    /// 钥匙串不随 App 删除清掉，拿它兜底把 1735 那份捞回来
    private static let snapshotKeychainKey = "near.wq.snapshotBackup"

    // UI、工具与后台进度可能同时发布。文件和钥匙串按同一顺序更新，读者只见完整版本。
    private static let snapshotLock = NSLock()

    @discardableResult
    static func persistSnapshot(_ list: [Container], batchCount: Int? = nil) -> Snapshot? {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        guard list.isEmpty || NearSandboxAbilities.isEnabled, let url = snapshotURL else { return nil }
        let snapshot = Snapshot(at: Date(), list: preferCurrent(list), batchCount: batchCount)
        let rows: [[String: Any]] = snapshot.list.map { c -> [String: Any] in
            var row: [String: Any] = ["path": c.path, "cls": c.cls]
            if !c.bundleID.isEmpty { row["bid"] = c.bundleID }
            if !c.appName.isEmpty { row["name"] = c.appName }
            return row
        }
        // **只存视图需要的字段** —— 不存 name/parent（能算出来）
        var payload: [String: Any] = [
            "at": snapshot.at.timeIntervalSince1970,
            "complete": !list.isEmpty && snapshotComplete,
            "items": rows
        ]
        if let batchCount { payload["batchCount"] = batchCount }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        Keychain.shared.set(data.base64EncodedString(), for: snapshotKeychainKey)
        Task { @MainActor in NearSandboxScan.shared.accept(snapshot) }
        return snapshot
    }

    /// 落盘快照的显式类型（复审补的：tuple 不能显式 conform Sendable，
    /// 跨 `Fallible<T: Sendable>` 的约束在 Swift 6 会红。字段名保持 `at` / `list`，
    /// 调用处 `snap.at` / `snap.list` 一个字不用改）
    struct Snapshot: Sendable {
        var at: Date
        var list: [Container]
        var batchCount: Int? = nil
    }

    /// 把 JSON 数据解成快照；顺带把「complete」也告诉调用方
    private static func parseSnapshotData(_ data: Data) -> (Snapshot, Bool)? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["items"] as? [[String: Any]] else { return nil }
        let at = Date(timeIntervalSince1970: (obj["at"] as? Double) ?? 0)
        let list: [Container] = items.compactMap { row in
            guard let p = row["path"] as? String, !p.isEmpty else { return nil }
            let cls = UInt64((row["cls"] as? NSNumber)?.uint64Value ?? 1)
            let bid = (row["bid"] as? String) ?? ""
            let nm = (row["name"] as? String) ?? ""
            return Container(path: p, cls: cls, bundleID: bid, appName: nm)
        }
        let snap = Snapshot(at: at, list: preferCurrent(list), batchCount: obj["batchCount"] as? Int)
        return (snap, (obj["complete"] as? Bool) ?? false)
    }

    /// 读上次扫描的结果。没有就 nil（让工具自己决定「要不要现场扫一遍」）
    static func loadSnapshot() -> Snapshot? {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        if let url = snapshotURL, let data = try? Data(contentsOf: url),
           let (snap, complete) = parseSnapshotData(data) {
            if complete { setSnapshotComplete(true) }
            return snap
        }
        // 文件没了（重装 / 换容器）：从钥匙串的备份里捞回来，顺手把文件写回
        guard let b64 = Keychain.shared.get(snapshotKeychainKey),
              let data = Data(base64Encoded: b64),
              let (snap, complete) = parseSnapshotData(data) else { return nil }
        if let url = snapshotURL { try? data.write(to: url, options: .atomic) }
        if complete { setSnapshotComplete(true) }
        return snap
    }

    /// 快照多旧算旧（秒）。到点就重扫 —— 主人 2026-12-17 实测：`scanned_at` 是
    /// 18:18 的旧快照，到 23:16 还在用，旧容器 4CC4E71A 在、当前容器 A35CA46C 不在
    private static let snapshotTTL: TimeInterval = 30 * 60

    /// **这份清单是不是「扫全了」**（2026-12-18 主人报：resolve 清掉旧缓存后
    /// refresh 只找回附近十几个容器，1700+ 回不来）。
    ///
    /// 卡在 `refresh` 那条路上：当时 `inodeFullReset: forceRefresh` 让 inode 从
    /// **当前容器 inode 前 5 万**起扫 —— 只覆盖了附近那一带，老容器全靠跟旧
    /// 快照合并。旧快照一清，就只剩那十几个。
    ///
    /// 现在分两种：
    ///   · 快照还在（有旧底子）→ refresh = 快速刷新（锚点窗口 + 合并），快
    ///   · 快照没了 / 没有旧底子 → **必须走全量**（从 1 扫到卷尾，分多次续扫）
    private static let snapshotCompleteKey = "near.wq.snapshotComplete"

    static var snapshotComplete: Bool {
        let d = UserDefaults.standard
        // 没记过 = 老版本写的快照，当作不完整
        if d.object(forKey: snapshotCompleteKey) == nil { return false }
        return d.bool(forKey: snapshotCompleteKey)
    }

    private static func setSnapshotComplete(_ v: Bool) {
        UserDefaults.standard.set(v, forKey: snapshotCompleteKey)
    }

    /// 取清单：**先读落盘那份，新鲜就不重扫；过期 / 没有才现扫**。
    ///
    /// 给 MCP 工具用的入口 —— 模型调用时不该每次等一次完整枚举
    static func currentContainers(forceRefresh: Bool = false, full: Bool = false) -> Fallible<Snapshot> {
        // **上次没扫完（时间预算到点）：吃缓存别自动续扫。**
        // 续扫一次要十几秒，MCP 调用扛不住；让它直接回「已扫到的 + pending」，
        // 主人/模型想接着扫就 refresh=true
        if !forceRefresh, let snap = loadSnapshot(), !snap.list.isEmpty {
            let age = Date().timeIntervalSince(snap.at)
            if inodePending || (age >= 0 && age < snapshotTTL) { return .ok(snap) }
        }
        // **落盘那份先记住。** 扫描失败时不能把手里这份用过的清单一起丢掉 ——
        // 主人 2026-12-17 实测：refresh 一次 0 个，结果直接变成「整条工具报错」，
        // 连 18:18 那份 1735 个都没了。失败就回旧的那份，并在 why 里说清
        let previous = loadSnapshot()

        // **有没有旧底子。** 没有底子时 refresh 必须全量（见 snapshotComplete 注释）
        let haveBacking = (previous?.list.isEmpty == false) && snapshotComplete

        // **`allowInode: true`。** 2026-12-17 主人实测 iOS 27.2.1：
        //   container_list 回 `containermanager 0 App / 0 扩展 / 0 daemon；
        //   LaunchServices allInstalledApplications 回了个空数组`
        // —— 两条注册式路线都被系统掐了，只剩 fsgetpath 那一条能看见容器。
        //
        // **`full` / 没底子 → 全量扫（从 1 扫到卷尾，分次续扫）**
        // **有底子 → 窗口快刷（清游标，从当前容器附近扫）**
        //
        // 12-21 主人报「full=true 没变化，只剩 37」：旧代码只设了 inodeFullScan，
        // 高水位（上次扫到哪）还留着 → inodeList 的 fullScan 分支接着高水位往前，
        // 等于没重扫；没底子时也走「当前容器前 5 万」的窗口 → 只剩附近那几个。
        // 现在：**只要走全量，就先把游标清了从 1 开始**（bg 正在跑时不动它，续扫进度不能丢）
        let doFull = full || !haveBacking
        if doFull {
            if !bgFullScanRunning {
                resetInodeHighWater()
                setSnapshotComplete(false)
            }
            // 全量扫要跑很久（千万级 id）：扔到后台一路续扫，这次只回「已扫到的」
            kickBackgroundFullScan()
        }
        let report = listContainersReport(allowInode: true,
                                          inodeFullReset: forceRefresh && haveBacking,
                                          inodeFullScan: doFull)
        // **完整扫完一次就记上**（下次 refresh 才允许走窗口快刷）
        if !inodePending, case .ok(let scanned) = report.list, !scanned.isEmpty, !doFull {
            setSnapshotComplete(true)
        }
        switch report.list {
        case .ok(let list):
            if list.isEmpty, let previous, !previous.list.isEmpty { return .ok(previous) }
            let enriched = enrichBundleIDs(list)
            // **窗口扫 / 没扫完 / 全量在跑：跟旧清单并起来**，别把老的那批冲掉。
            let stillPending = inodePending
            let windowed = forceRefresh || stillPending || doFull
            if !enriched.isEmpty || (previous?.list.isEmpty == false) {
                var merged = previous?.list ?? []
                if windowed {
                    var have = Set(merged.map(\.path))
                    for c in enriched where have.insert(c.path).inserted { merged.append(c) }
                    merged.sort { $0.path < $1.path }
                } else {
                    merged = enriched
                }
                if !merged.isEmpty {
                    let ordered = preferCurrent(merged)
                    guard let saved = persistSnapshot(ordered, batchCount: list.count) else {
                        return .no("无法保存本次索引，请检查开关与可用空间。")
                    }
                    return .ok(saved)
                }
            }
            let trail = report.trail.isEmpty ? "" : "\n" + report.trail.joined(separator: "\n")
            if let previous, !previous.list.isEmpty {
                return .ok(Snapshot(at: previous.at, list: previous.list))
            }
            return .no("扫出来 0 个容器" + trail)
        case .no(let why):
            // 把 trail 也带上 —— 只说「列不出」看不出断在哪一路
            let trail = report.trail.isEmpty ? "" : "\n" + report.trail.joined(separator: "\n")
            if let previous, !previous.list.isEmpty {
                // 旧的那份还在：交回它，并把这次为什么没扫到写清楚
                return .ok(Snapshot(at: previous.at, list: previous.list))
            }
            return .no(why + trail)
        }
    }

    /// **自己那个容器排最前、名字补上。**（2026-12-19 主人反馈）
    ///
    /// 重装 / 覆盖安装换容器 UUID 之后，清单里会同时躺着一串旧的
    /// `com.near.app` 容器（实测 28 个）—— AI 取第一条时可能拿到旧的。
    /// 现在：当前容器（`NSHomeDirectory()`）排最前面，缺 `app_name` 的用
    /// App 的 `CFBundleDisplayName` 补（bdsl 只收系统装的 App，自己查不到）。
    private static func preferCurrent(_ list: [Container]) -> [Container] {
        let cur = currentContainerPath
        let bid = currentBundleID
        let app = currentAppName
        var seen = Set<String>()
        var out: [Container] = []
        for var item in list {
            if item.path.hasPrefix("/var/") { item.path = "/private" + item.path }
            if seen.insert(item.path).inserted { out.append(item) }
        }
        if let i = out.firstIndex(where: { $0.path == cur }) {
            if !bid.isEmpty { out[i].bundleID = bid }
            if !app.isEmpty { out[i].appName = app }
            let c = out.remove(at: i)
            out.insert(c, at: 0)
        }
        return out
    }

    /// 某个容器是不是「当前这个 App 自己的当前容器」（给工具输出标出来）
    static func isCurrentContainer(_ path: String) -> Bool {
        norm(path) == currentContainerPath
    }

    /// **后台全量续扫**：一路扫到 inodePending == false。
    ///
    /// 2026-12-18 主人报：清掉旧缓存后 refresh 只剩附近十几个容器（1700+ 回不来）。
    /// 全量扫从 1 扫到卷尾要几十分钟，MCP 工具调用等不了（20 秒超时）——
    /// 所以扔后台跑，每 14 秒一轮（`inodeList` 自带时间预算 + 断点），
    /// 每轮把新扫到的并进快照。container_list 每次都读快照，自然越长越多
    private static let bgFullLock = NSLock()
    private static var bgFullRunning = false

    static var bgFullScanRunning: Bool {
        bgFullLock.lock(); defer { bgFullLock.unlock() }
        return bgFullRunning
    }

    /// 起一趟后台全量续扫（幂等：已经在跑就不重复起）
    static func kickBackgroundFullScan() {
        bgFullLock.lock()
        if bgFullRunning { bgFullLock.unlock(); return }
        bgFullRunning = true
        bgFullLock.unlock()
        Task.detached(priority: .utility) {
            defer {
                bgFullLock.lock(); bgFullRunning = false; bgFullLock.unlock()
            }
            var rounds = 0
            while !Task.isCancelled, rounds < 400 {
                rounds += 1
                let d = inodeList(fullScan: true)
                if !d.list.isEmpty {
                    // 并进快照（不覆盖已有的）
                    let prev = loadSnapshot()
                    var merged = prev?.list ?? []
                    var have = Set(merged.map(\.path))
                    for c in d.list where have.insert(c.path).inserted { merged.append(c) }
                    merged.sort { $0.path < $1.path }
                    let enriched = enrichBundleIDs(merged)
                    persistSnapshot(enriched, batchCount: d.list.count)
                }
                if !inodePending { break }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
            if !inodePending { setSnapshotComplete(true) }
        }
    }

    /// 给容器补上 bundle id / App 名。
    ///
    /// 2026-12-18 主人报：清单没有 `bundle_id`、按名字搜 Safari 命中 0。
    /// 三条来源依次填（**只读元数据，不碰 App 内容**）：
    ///   ① lsd bdsl store 的「容器路径 → bundle id + name/displayName」
    ///   ② 容器自己的 `.com.apple.mobile_container_manager.metadata.plist`
    ///      （`MCMMetadataIdentifier`，主人实测能读出来；比 store 旧的时候靠它）
    ///   ③ `getxattr("com.apple.containermanager.identifier")`（WQ 的 fast path）
    /// 名字的来源：bdsl 的 name/displayName；读不到就留空（不编）
    private static func enrichBundleIDs(_ list: [Container]) -> [Container] {
        guard !list.isEmpty else { return list }
        // 把本次清单里的 daemon 容器当「找 store 的候选」留给 csStoreBundleMap ——
        // 刚扫完时快照还没写，`scanDaemonContainers()` 只能看到旧的
        let daemons = list.filter { $0.parent == rootDaemon }.map(\.path)
        if !daemons.isEmpty {
            storeHintLock.lock()
            storeHintDaemons = daemons
            storeHintLock.unlock()
        }
        let store = csStoreBundleMap()
        let map = store.map
        let names = store.names
        // **metadata 兜底最多补 120 个** —— 每个都要 grantAccess（换 Caches + 还原），
        // 上千个容器逐个试就是几十秒。bdsl 命中后剩下的零星几个才值得补
        var fallbackBudget = 120
        var out: [Container] = []
        out.reserveCapacity(list.count)
        for c in list {
            var item = c
            if item.bundleID.isEmpty, let bid = map[item.path] { item.bundleID = bid }
            if item.appName.isEmpty, let nm = names[item.path] { item.appName = nm }
            if item.bundleID.isEmpty, fallbackBudget > 0 {
                fallbackBudget -= 1
                let bid = metadataBundleID(item.path)
                if !bid.isEmpty { item.bundleID = bid }
            }
            out.append(item)
        }
        return out
    }

    /// 读容器自己的 metadata plist 拿 bundle id（备用方案）。
    ///
    /// 文件是 `.com.apple.mobile_container_manager.metadata.plist`，bplist 或 xml，
    /// 用 `PropertyListSerialization` 解，取 `MCMMetadataIdentifier`。
    /// 读不到（沙盒 / 权限 / 格式）就回空串
    private static func metadataBundleID(_ container: String) -> String {
        let p = container + "/.com.apple.mobile_container_manager.metadata.plist"
        var h: Int64 = 0
        let o = grantAccess(path: p)
        if case .granted(let x) = o { h = x }
        if case .tokenButDenied(let x) = o { h = x }
        defer { if h > 0 { _ = symbols?.release(h) } }
        guard case .granted = o else { return "" }
        guard let data = FileManager.default.contents(atPath: p),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = plist as? [String: Any],
              let ident = dict["MCMMetadataIdentifier"] as? String else { return "" }
        return ident
    }
}
