import Foundation

// MARK: - 沙盒扩展可行性探针
//
// 这一层只回答一个问题：**这台机器上，`worse_query` 那套路走不走得通**。
//
// 它不是在判断「我该不该做」，而是先量出三个硬条件，缺一个就别往下写代码：
//
//   ① **App Group 容器拿不拿得到。** `worse_query` 第一步就是
//      `containerURLForSecurityApplicationGroupIdentifier(group)` ——
//      自签工具重签时会把 entitlements 静默剥掉，ipa 里写着、装上去没了，
//      运行时不报错、只是返回 nil。这一条不过，后面全是空谈。
//   ② **能不能 dlopen 到 `libsystem_containermanager.dylib`。** 那几个
//      `container_query_*` 全在这条 dylib 里。
//   ③ **那几个符号能不能 dlsym 到。** 系统版本一变，符号可能还在改不了名。
//
// **只探测，不利用。** 这里一次 `container_query_create` 都不调 ——
// 探测阶段就去捅私有 API，等于在还不知道路通不通的时候先动手。
// 拿 token、consume extension 那些，等主人点头再做。
enum NearSandboxProbe {

    /// 我们申请的那个 group 名（跟 `Near.entitlements` 里必须一模一样）
    static let groupID = "group.com.near.app.WQ"

    /// `worse_query` 依赖的那条 dylib
    private static let managerPath = "/usr/lib/system/libsystem_containermanager.dylib"

    /// `worse_query` 用到的九个符号，缺一个都跑不起来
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

    struct Report {
        /// ① App Group 容器路径；nil = 拿不到（权限被剥了）
        var groupContainer: String? = nil
        /// ② dylib 句柄拿没拿到
        var dylibLoaded = false
        /// ③ 缺了哪几个符号
        var missingSymbols: [String] = []
        /// `sandbox_extension_consume` 在不在主程序里（它在 RTLD_DEFAULT 里找）
        var canConsume = false

        /// 三步都过 = 路可能通（只是可能，真跑还要实测 token）
        var looksViable: Bool {
            groupContainer != nil && dylibLoaded && missingSymbols.isEmpty && canConsume
        }
    }

    /// 量一遍。**同步、极快**，几十毫秒，可以直接在界面里调
    static func measure() -> Report {
        var r = Report()

        // ① App Group。**这是唯一的硬门**：拿不到就什么都别提
        //
        // Swift 里这个 API 叫 `containerURL(forSecurityApplicationGroupIdentifier:)`，
        // 不是 ObjC 那个 `containerURLForSecurityApplicationGroupIdentifier`
        // （直接写 ObjC 名会编挂：has been renamed to ...）
        let fm = FileManager.default
        if let url = fm.containerURL(forSecurityApplicationGroupIdentifier: groupID) {
            r.groupContainer = url.path
        }

        // ② dylib。**只 dlopen，不调里面的东西**
        if let h = dlopen(managerPath, RTLD_NOW | RTLD_LOCAL) {
            r.dylibLoaded = true
            // ③ 逐个查符号
            for s in neededSymbols where dlsym(h, s) == nil {
                r.missingSymbols.append(s)
            }
            dlclose(h)
        }

        // `sandbox_extension_consume` / `release` 是系统导出（SDK 里没头文件，
        // 但符号在 libsystem_sandbox 里），`worse_query` 从 `RTLD_DEFAULT` 取。
        //
        // Swift 里没有 `RTLD_DEFAULT` 这个常量，`dlopen(nil, ...)` 拿的就是
        // 主程序 + 全局符号表的那个句柄 —— **别用
        // `UnsafeMutableRawPointer(bitPattern: -2)`** 那种强转，
        // 那个数值是实现细节，换个平台/版本就变
        if let selfHandle = dlopen(nil, RTLD_LAZY) {
            r.canConsume = dlsym(selfHandle, "sandbox_extension_consume") != nil
            dlclose(selfHandle)
        }
        return r
    }
}
