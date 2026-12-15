import Foundation
import MachO

// MARK: - 沙盒扩展可行性探针
//
// 这一层只回答一个问题：**这台机器上，`worse_query` 那套路走不走得通**。
//
// **先纠一个我自己判错的地方。** 第一版探针拿
// `containerURL(forSecurityApplicationGroupIdentifier:)` 当硬门 —— 返回 nil 就判死。
// 那是错的，WQManager 自己（`WorseQuerySwift.swift:41-51`）写得很清楚：
//
//     for candidate in candidates {
//         if fm.containerURL(forSecurityApplicationGroupIdentifier: candidate) != nil {
//             return candidate          // 能打开最好
//         }
//     }
//     if let first = candidates.first { return first }   // 打不开也照样往下走
//
// 容器**可以根本不存在** —— `worse_query` 里头会
// `createSymbolicLinkAtPath(caches, withDestinationPath: target)` 现场给
// App Group 的 `Library/Caches` 建一个符号链接，不靠系统先建好容器。
// 所以「能打开」只是省的，不是必须的。
//
// 真正必须的是**签名里到底写了哪个 group**：
//   · `SecTaskCopyValueForEntitlement` 读得到 → 正常路径
//   · 读不到但 Mach-O 里有 → 全能签那类第三方重签，entitlements 埋在签名段里
//   · 两处都没有 → 那才是真没带，做什么都没用
//
// 这一步**只探测，不利用**：一次 `container_query_create` 都不调。
enum NearSandboxProbe {

    /// 我们申请的那个 group 名（跟 `Near.entitlements` 里必须一模一样）
    static let groupID = "group.com.near.app.WQ"

    /// `worse_query` 依赖的那条 dylib
    private static let managerPath = "/usr/lib/system/libsystem_containermanager.dylib"

    /// `worse_query` 用到的八个符号，缺一个都跑不起来
    private static let neededSymbols = [
        "container_query_create",
        "container_query_set_class",
        "container_query_set_group_identifiers",
        "container_query_operation_set_part",
        "container_query_operation_set_flags",
        "container_query_get_single_result",
        "container_query_free",
        "container_copy_sandbox_token"
    ]

    /// `Sendable`：这份报告要能从后台线程交回界面。
    ///
    /// **量一次很贵**：`measure()` 里 `dlopen(managerPath, RTLD_NOW)` 会把
    /// containermanager 那份私有 dylib 真加载一遍、解析全部符号，收尾再 `dlclose`
    /// 卸掉。原来 `SandboxPage.prereqCard` 在 body 里直接调它 ——
    /// 而那个页面订阅着扫描单例，**扫描期间每秒都要重算一次 body**，
    /// 等于每秒在主线程重载/卸载一次 dylib。主人说的「卡卡的」有一份是它
    struct Report: Sendable {
        /// 签名里到底有哪些 App Group。**空数组 = 真没带，这条路彻底不通**
        var signedGroups: [String] = []
        /// 这些 group 的容器路径；打不开的给 nil（不影响，worse_query 会自己建）
        var groupContainers: [String: String] = [:]
        /// 是从 SecTask 读到的（false = 从 Mach-O 签名段扫出来的，走的是重签回退）
        var fromSecTask = false
        /// ② dylib 句柄拿没拿到
        var dylibLoaded = false
        /// ③ 缺了哪几个符号
        var missingSymbols: [String] = []
        /// `sandbox_extension_consume` 在不在主程序里（它在 RTLD_DEFAULT 里找）
        var canConsume = false
        /// 这个系统版本上 worse_query 是不是已经被封了
        var osPatched = false
        /// 当前系统版本串（「iOS 27.2.1 (24C…)」），给界面显示
        var osLabel = ""

        /// 能不能往下走：**前提齐了，而且系统版本没封**
        ///
        /// 以前这里只判「签名 / 符号 / consume 齐全」，**不看系统版本** ——
        /// 于是在已被封堵的 build 上它会全绿，然后告诉主人「前提都在」。
        /// 那是假绿，比红叉更误事：人会照着这个结论去排错，方向从第一步就错了
        var looksViable: Bool {
            !signedGroups.isEmpty && dylibLoaded && missingSymbols.isEmpty
                && canConsume && !osPatched
        }

        /// 为什么不能往下走。空串 = 能走
        ///
        /// 逐条按依赖顺序说，**只说第一条断掉的** —— 一次给人一个能动手的事，
        /// 列五条红叉只会让人不知道该先修哪个
        var blocker: String {
            if signedGroups.isEmpty {
                return "签名里一个 App Group 都没有 —— 重签把 entitlements 剥掉了"
            }
            // **这里不再要求「必须是我们那个名字」。**
            //
            // 原来的判据是 `signedGroups.contains(groupID)` —— 于是主人自签的
            // 5 个 group（里面没有 `group.com.near.app.WQ`）会被判成「走不通」，
            // 而实际上 WQManager 自己就是从签名里**挑第一个能打开容器的**
            // （`WQAccess.m:93-101`），名字根本不重要。
            // 有任何一个 group 就够做 Caches 交换
            if !hasAnyGroup {
                return "签名里没有任何可用的 App Group"
            }
            if !dylibLoaded {
                return "containermanager 拉不起来 —— 这个系统版本可能已经没有这个 dylib"
            }
            if !missingSymbols.isEmpty {
                return "缺私有符号：\(missingSymbols.joined(separator: "、"))"
            }
            if !canConsume {
                return "取不到 sandbox_extension_consume"
            }
            if osPatched {
                return "这套办法在 \(osLabel) 上已被苹果封堵（建议停在 iOS 27.2.1 并关自动更新）"
            }
            return ""
        }

        /// 我们**首选**的那个 group 在不在签名名单里。
        /// 不在也不影响能用（换成名单里别的），只用来提示
        var hasOurGroup: Bool { signedGroups.contains(NearSandboxProbe.groupID) }

        /// 签名里**至少有一个** group —— 这才是能不能往下走的判据
        var hasAnyGroup: Bool { !signedGroups.isEmpty }

        /// 实际会拿来用的那个 group（首选是我们那个，其次挑容器能打开的）
        var effectiveGroup: String? {
            if signedGroups.contains(NearSandboxProbe.groupID) {
                return NearSandboxProbe.groupID
            }
            let fm = FileManager.default
            for g in signedGroups where fm.containerURL(forSecurityApplicationGroupIdentifier: g) != nil {
                return g
            }
            return signedGroups.first
        }
    }

    /// 量一遍。**同步、极快**，几十毫秒，可以直接在界面里调
    static func measure() -> Report {
        var r = Report()

        // ⓪ 先量系统版本。**这一步以前漏了，是最大的误导源** ——
        // 封堵的 build 上它也全绿，人照着结论去排签名，方向一开始就错
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let build = buildNumber()
        r.osPatched = isPatched(version: v, build: build)
        r.osLabel = "iOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
            + (build.isEmpty ? "" : "（\(build)）")

        // ① 签名里的 App Group。**这才是硬门**
        //
        // SecTask 读的是审计令牌里那份（系统真认的）；
        // 全能签这类重签工具会把 entitlements 埋进 Mach-O 签名段，SecTask 读不到，
        // 得自己扫（WQManager 的 `readMachOAppGroups` 就是干这个的）
        if let groups = secTaskAppGroups(), !groups.isEmpty {
            r.signedGroups = groups
            r.fromSecTask = true
        } else if let groups = machOAppGroups(), !groups.isEmpty {
            r.signedGroups = groups
        }

        // 容器路径：能打开就记下来，打不开就算了（空的照样能做，worse_query 自己建）
        let fm = FileManager.default
        for g in r.signedGroups {
            if let url = fm.containerURL(forSecurityApplicationGroupIdentifier: g) {
                r.groupContainers[g] = url.path
            }
        }

        // ② dylib。**只 dlopen，不调里面的东西**
        if let h = dlopen(managerPath, RTLD_NOW | RTLD_LOCAL) {
            r.dylibLoaded = true
            for s in neededSymbols where dlsym(h, s) == nil {
                r.missingSymbols.append(s)
            }
            dlclose(h)
        }

        // `sandbox_extension_consume` / `release` 是系统导出（SDK 里没头文件，
        // 但符号在 libsystem_sandbox 里），`worse_query` 从 `RTLD_DEFAULT` 取。
        //
        // Swift 里没有 `RTLD_DEFAULT` 这个常量，`dlopen(nil, ...)` 拿的就是
        // 主程序 + 全局符号表的那个句柄 —— **别用数值强转**，
        // 那是实现细节，换个平台/版本就变
        if let selfHandle = dlopen(nil, RTLD_LAZY) {
            r.canConsume = dlsym(selfHandle, "sandbox_extension_consume") != nil
            dlclose(selfHandle)
        }
        return r
    }

    // MARK: - 系统版本封堵判定
    //
    // 口径照 Erosion-CN 的 `DeviceInfoHelpers.swift:44-71`（那份是实测过的，
    // 不是猜的）。**读代码的人不要自己改这里的边界**：
    //
    //   iOS 26.x   ：26.7.3 起封堵（只能到「单个容器」，枚举已经不行了）
    //   iOS 27.0–27.2.1 / 27.3 beta 1（build 24C503*）：可用
    //   iOS 27.3 beta 2（24C5049d）起、27.4+、28+：已封堵
    //
    // 苹果在 27.3 beta 2 正式封了这个洞，所以「停在 27.2.1 关自动更新」
    // 不是保守，是唯一能用的姿势

    /// 当前系统上 `worse_query` 那套是不是已经失效
    private static func isPatched(version: OperatingSystemVersion, build: String) -> Bool {
        // iOS 26 那个机制完全不同，我们这套（set_class(7) + App Group）在 26 上
        // 只能打已知路径、不能枚举。**26.7.3 起连这个也不行**
        if version.majorVersion == 26 {
            return version.minorVersion > 7
                || (version.minorVersion == 7 && version.patchVersion >= 3)
        }
        if version.majorVersion < 26 {
            // 16–25：符号形状没验证过，**当作不可用**（不是「大概能用」）
            return true
        }
        // 27+
        if version.majorVersion > 27 { return true }
        if version.minorVersion > 3 { return true }
        if version.minorVersion == 3 {
            if version.patchVersion > 0 { return true }
            let b = build.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            // 27.3 beta 1 还是通的，beta 2 起封
            if b.hasPrefix("24C503") { return false }
            if b.hasPrefix("24C") { return true }
            return false
        }
        return false        // 27.0 / 27.1 / 27.2.x
    }

    /// `kern.osversion`，例如 `24C5049d`。取不到给空串
    private static func buildNumber() -> String {
        var buf = [CChar](repeating: 0, count: 16)
        var len = size_t(buf.count - 1)
        let ok = sysctlbyname("kern.osversion", &buf, &len, nil, 0)
        guard ok == 0, let s = String(validatingUTF8: buf) else { return "" }
        return s
    }

    // MARK: - SecTask 读 entitlements
    //
    // **`SecTaskCreateFromSelf` / `SecTaskCopyValueForEntitlement` 是私有 API**，
    // SDK 里没有声明 —— 直接调会报 `cannot find ... in scope`（编挂过一次）。
    // 这里用 `dlsym` 从 `Security` 框架里取函数指针，自己声明签名。
    //
    // 拿到了就说明重签保留了 entitlements；拿不到就退回扫 Mach-O（下面那段）

    private typealias SecTaskRef = CFTypeRef

    private static func secTaskAppGroups() -> [String]? {
        guard let sec = dlopen("/System/Library/Frameworks/Security.framework/Security",
                               RTLD_NOW | RTLD_LOCAL) else { return nil }
        defer { dlclose(sec) }

        typealias CreateFromSelfFn = @convention(c) (UnsafeMutableRawPointer?) -> SecTaskRef?
        typealias CopyValueFn = @convention(c) (SecTaskRef?, CFString, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> CFTypeRef?

        guard let createPtr = dlsym(sec, "SecTaskCreateFromSelf"),
              let copyPtr = dlsym(sec, "SecTaskCopyValueForEntitlement") else { return nil }
        let create = unsafeBitCast(createPtr, to: CreateFromSelfFn.self)
        let copyValue = unsafeBitCast(copyPtr, to: CopyValueFn.self)

        guard let task = create(nil) else { return nil }
        // **不要 CFRelease。** Swift 里 Core Foundation 对象是自动内存管理的
        // （`'CFRelease' is unavailable: Core Foundation objects are automatically
        // memory managed` —— 编挂过一次）。`SecTaskRef` 用 CFTypeRef 接过来，
        // 离开作用域自己就放了

        let key = "com.apple.security.application-groups" as CFString
        // 出错分支不关心：拿不到就是 nil，跟「没有」一样处理
        guard let value = copyValue(task, key, nil) else { return nil }
        return value as? [String]
    }

    // MARK: - 从 Mach-O 扫 entitlements
    //
    // 第三方重签工具签出来的包，`SecTaskCopyValueForEntitlement` 常常读不到
    // （系统只认它自己那套令牌）。但 entitlements 确实被写进了 Mach-O 的
    // 代码签名段里 —— 直接扫二进制能扫出来。
    //
    // 这段逻辑跟 WQManager 的 `readMachOAppGroups` 同一思路：
    // 找到 `__LINKEDIT` 段里的签名 blob，里面 `Entitlements` 那一项就是。

    private static func machOAppGroups() -> [String]? {
        let execPath: String?
        if let cPath = _dyld_get_image_name(0) {
            execPath = String(cString: cPath)
        } else {
            execPath = Bundle.main.executablePath
        }
        guard let path = execPath,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
        else { return nil }
        return parseEntitlements(in: data)?["com.apple.security.application-groups"] as? [String]
    }

    private static func parseEntitlements(in data: Data) -> [String: Any]? {
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> [String: Any]? in
            if let thin = parseThinMachO(buf) { return thin }
            // 胖二进制（fat）：按当前加载的那一架构挑一片
            guard buf.count >= MemoryLayout<fat_header>.size,
                  let magicBE = readU32(buf, 0),
                  let nfatBE = readU32(buf, 4),
                  let base = buf.baseAddress else { return nil }
            let magic = UInt32(bigEndian: magicBE)
            let isFat64 = (magic == FAT_MAGIC_64)
            guard isFat64 || magic == FAT_MAGIC else { return nil }
            let archCount = Int(UInt32(bigEndian: nfatBE))
            let stride = isFat64 ? MemoryLayout<fat_arch_64>.size : MemoryLayout<fat_arch>.size
            guard archCount >= 0,
                  archCount <= (buf.count - MemoryLayout<fat_header>.size) / stride else { return nil }

            let loaded = _dyld_get_image_header(0)
            for i in 0..<archCount {
                let item = MemoryLayout<fat_header>.size + i * stride
                guard let cpuBE = readU32(buf, item), let subBE = readU32(buf, item + 4) else { continue }
                let cpu = cpu_type_t(Int32(bitPattern: UInt32(bigEndian: cpuBE)))
                let sub = cpu_subtype_t(Int32(bitPattern: UInt32(bigEndian: subBE)))
                if let loaded {
                    let subMasked = UInt32(bitPattern: sub) & ~CPU_SUBTYPE_MASK
                    let loadedSub = UInt32(bitPattern: loaded.pointee.cpusubtype) & ~CPU_SUBTYPE_MASK
                    if cpu != loaded.pointee.cputype || subMasked != loadedSub { continue }
                }
                let sliceOff: Int, sliceLen: Int
                if isFat64 {
                    guard let offBE = readU64(buf, item + 8), let lenBE = readU64(buf, item + 16),
                          let o = Int(exactly: UInt64(bigEndian: offBE)),
                          let l = Int(exactly: UInt64(bigEndian: lenBE)) else { continue }
                    sliceOff = o; sliceLen = l
                } else {
                    guard let offBE = readU32(buf, item + 8), let lenBE = readU32(buf, item + 12) else { continue }
                    sliceOff = Int(UInt32(bigEndian: offBE)); sliceLen = Int(UInt32(bigEndian: lenBE))
                }
                guard inRange(sliceOff, sliceLen, buf.count) else { continue }
                let slice = UnsafeRawBufferPointer(start: base.advanced(by: sliceOff), count: sliceLen)
                if let parsed = parseThinMachO(slice) { return parsed }
            }
            return nil
        }
    }

    private static func parseThinMachO(_ buf: UnsafeRawBufferPointer) -> [String: Any]? {
        guard buf.count >= MemoryLayout<mach_header_64>.size,
              let base = buf.baseAddress else { return nil }
        let header = base.assumingMemoryBound(to: mach_header_64.self).pointee
        guard header.magic == MH_MAGIC_64 else { return nil }

        // 沿着 load commands 找 LC_CODE_SIGNATURE 和 __LINKEDIT 段
        var offset = MemoryLayout<mach_header_64>.size
        var codeSignOffset: UInt32 = 0
        var codeSignSize: UInt32 = 0
        var linkeditOffset: UInt64 = 0

        for _ in 0..<header.ncmds {
            guard offset + MemoryLayout<load_command>.size <= buf.count else { break }
            let cmd = base.advanced(by: offset).assumingMemoryBound(to: load_command.self).pointee
            if cmd.cmd == LC_CODE_SIGNATURE {
                let sc = base.advanced(by: offset)
                    .assumingMemoryBound(to: linkedit_data_command.self).pointee
                codeSignOffset = sc.dataoff
                codeSignSize = sc.datasize
            } else if cmd.cmd == LC_SEGMENT_64 {
                let seg = base.advanced(by: offset)
                    .assumingMemoryBound(to: segment_command_64.self).pointee
                // 段名是 16 字节定长 C 串
                let name = withUnsafeBytes(of: seg.segname) { raw -> String in
                    String(cString: raw.baseAddress!.assumingMemoryBound(to: CChar.self))
                }
                if name == "__LINKEDIT" { linkeditOffset = seg.fileoff }
            }
            offset += Int(cmd.cmdsize)
        }
        guard codeSignSize > 0,
              inRange(Int(codeSignOffset), Int(codeSignSize), buf.count) else { return nil }

        // 签名 blob 的偏移是相对 __LINKEDIT 的
        let blobStart = Int(linkeditOffset) + Int(codeSignOffset)
        guard inRange(blobStart, Int(codeSignSize), buf.count) else { return nil }
        let blob = UnsafeRawBufferPointer(
            start: base.advanced(by: blobStart), count: Int(codeSignSize))
        return parseCSBlob(blob)
    }

    /// 在代码签名 blob 里找 `Entitlements` 那一项。
    ///
    /// blob 结构：`CS_SuperBlob`（magic 0xfade0cc0）→ 若干 `CS_BlobIndex`
    /// （type/offset）→ 各自的 `CS_GenericBlob`。我们只要类型
    /// `CSSLOT_ENTITLEMENTS`(0x5) 那一条，内容是 XML 或 DER。
    private static func parseCSBlob(_ blob: UnsafeRawBufferPointer) -> [String: Any]? {
        guard blob.count >= 12, let base = blob.baseAddress else { return nil }
        let magic = UInt32(bigEndian: base.load(as: UInt32.self))
        guard magic == 0xfade0cc0 else { return nil }
        let count = Int(UInt32(bigEndian: base.load(fromByteOffset: 8, as: UInt32.self)))
        guard count > 0, count < 64 else { return nil }

        for i in 0..<count {
            let idx = 12 + i * 8
            guard idx + 8 <= blob.count else { break }
            let type = UInt32(bigEndian: base.load(fromByteOffset: idx, as: UInt32.self))
            let off = Int(UInt32(bigEndian: base.load(fromByteOffset: idx + 4, as: UInt32.self)))
            guard type == 0x5, inRange(off, 8, blob.count) else { continue }
            let len = Int(UInt32(bigEndian: base.load(fromByteOffset: off + 4, as: UInt32.self)))
            guard len > 8, inRange(off + 8, len - 8, blob.count) else { continue }
            let body = Data(bytes: base.advanced(by: off + 8), count: len - 8)
            // 新版系统可能是 DER 编码（0x70 开头），老的是 XML（"<?xml" 开头）。
            // XML 直接解；DER 这一支不硬解 —— 解不出来就返回 nil，
            // 界面上会说「签名段里也没扫到」，不会假装看见了
            if let plist = try? PropertyListSerialization.propertyList(
                from: body, options: [], format: nil),
               let dict = plist as? [String: Any] {
                return dict
            }
        }
        return nil
    }

    private static func inRange(_ offset: Int, _ length: Int, _ total: Int) -> Bool {
        offset >= 0 && length >= 0 && offset <= total && total - offset >= length
    }

    private static func readU32(_ buf: UnsafeRawBufferPointer, _ at: Int) -> UInt32? {
        guard inRange(at, 4, buf.count) else { return nil }
        return buf.baseAddress!.load(fromByteOffset: at, as: UInt32.self)
    }

    private static func readU64(_ buf: UnsafeRawBufferPointer, _ at: Int) -> UInt64? {
        guard inRange(at, 8, buf.count) else { return nil }
        return buf.baseAddress!.load(fromByteOffset: at, as: UInt64.self)
    }
}
