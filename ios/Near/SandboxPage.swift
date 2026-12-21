import SwiftUI
import UIKit

// MARK: - 读写别的 App 容器（沙盒越界）
//
// 主人原话：「我想要模型能调用的单独做个设置页，然后打开功能有风险提示，
// 打开之后会自动扫描软件，之后 ai 能调用」。
//
// 这一页的职责就四件事，顺序不能换：
//   ① **先把风险摆出来** —— 打开之前必须让人知道自己签的是什么
//   ② 一个开关（本地 UserDefaults，是个「许可」不是引擎值）
//   ③ 打开后**自动扫一遍**已装的 App 容器
//   ④ 把结果列出来，并告诉人「AI 现在能看到/能读什么」
//
// **为什么开关默认关、而且要说这么重的话**：
//   · 它用的是私有 API（`container_query_*` / `sandbox_extension_consume`），
//     上架 App Store 必被拒；系统一升级就可能封（iOS 27.3 beta 2 已封）
//   · 打开后 AI 能**读到别的 App 容器里的文件内容** —— 微信的库、相册缓存、
//     各种 App 的 Documents 都在射程内。这是真·越界，不是「多读点数据」
//   · 做法是临时把自己的 `Library/Caches` 换成软链，崩溃时可能留下烂摊子
//     （虽然启动会自动收拾，但仍然是风险）
//
// 所以这页的文案不许写成「高级功能」「开启更多能力」那种轻飘飘的话。
// 说清代价，让人自己按。
//
// **这个 struct 不标 `@available(iOS 16.0, *)`。**
// 项目部署目标就是 16.0（`project.yml:5`），标了等于白标；更要紧的是
// 引用它的 `SettingsView` 没标 `@available` —— 两边不一致就是**编不过**
// （`'SandboxPage' is only available in iOS 16.0 or newer`，而这正是
// 这一版第一次云端构建挂掉的直接原因）。
// 里面用到的 `NearWorseQuery` 自己确实有 @available，所以在函数体里用
// `if #available` 保护，不是靠外层 struct 保护。
struct SandboxPage: View {

    var toast: (String) -> Void

    /// 开关：本地存。「允许 AI 读别的 App 容器」这件事本身是本机许可，
    //   不该发往引擎（架构规矩：App 偏好留在本地）
    @AppStorage("near.sandbox.enabled") private var enabled = false

    /// **扫描状态住在进程级单例里，不在这个视图里。**
    ///
    /// 主人报：「我退出那个页面扫描直接断了」——
    /// 原来是 `@State` + `.task`，而 `.task` 在视图消失时会**取消整个 Task**。
    /// 搬到 `NearSandboxScan` 之后，退出页面照扫，回来接着看进度；
    /// 设置页主列表那一行也能显示同一份进度
    @ObservedObject private var scanState = NearSandboxScan.shared

    /// 打开开关前的二次确认
    @State private var confirmOn = false

    /// **量好的前提，只量一次。**
    ///
    /// 原来 `prereqCard` 直接在 body 里调 `NearSandboxProbe.measure()`。
    /// 那个函数里是 `dlopen(…, RTLD_NOW)` + 八个 `dlsym` + `dlclose` ——
    /// 真把一份私有 dylib 加载一遍再卸掉。而这个页面订阅着 `scanState`，
    /// **扫描期间每秒重算一次 body**，也就是每秒在主线程上重载/卸载一次 dylib。
    /// 现在只在进来时量一次（还挪到后台线程），结果存这儿
    @State private var probe: NearSandboxProbe.Report?

    private var containers: [NearWorseQuery.Container] { scanState.containers }
    private var scanError: String? { scanState.scanError }
    private var trail: [String] { scanState.trail }
    private var scanning: Bool { scanState.scanning }
    private var inodeProgress: Double? { scanState.inodeProgress }
    private var scannedAt: Date? { scanState.scannedAt }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Color.clear.frame(height: 8)

            riskCard
            prereqCard
            toggleCard
            if enabled {
                scanCard
                listCard
            }
            Color.clear.frame(height: 8)
        }
        .padding(.horizontal, 16)
        // **进来时接着看，不重开一趟。**
        //
        // 原来这里是 `.task { if enabled { await scan() } }` —— 两处都错：
        //   ① 视图一消失 `.task` 就取消，扫描被打断（主人报的「退出去就断了」）
        //   ② 每次进来都重扫一遍，明明上一趟还没跑完
        // 现在只在「还没结果、也没在跑」时才起一次
        .task {
            if enabled && !scanState.scanning && scanState.containers.isEmpty {
                scanState.start()
            }
            // 前提只量一次。**放后台**：dlopen + 八个 dlsym + dlclose
            // 会抢主线程几十毫秒，扫描期间这个页面每秒都会被重算
            if probe == nil {
                let measured = await Task.detached(priority: .utility) {
                    NearSandboxProbe.measure()
                }.value
                probe = measured
            }
        }
        .onChange(of: enabled) { on in
            if on {
                scanState.start()
            } else {
                // 关掉就清空结果：留着会让人以为还能用
                scanState.clear()
            }
        }
        .confirmationDialog("确认打开？", isPresented: $confirmOn, titleVisibility: .visible) {
            Button("我明白，打开", role: .destructive) {
                enabled = true
                toast("打开了。AI 现在能读别的 App 的容器了。")
            }
            Button("算了", role: .cancel) {}
        } message: {
            Text("打开后，AI 能读到你手机上其它 App 的数据（聊天记录库、缓存、文档）。"
                 + "这些数据会进入对话上下文，跟问 AI 的话一起发出去。")
        }
    }

    // MARK: 风险提示

    private var riskCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                    .foregroundStyle(Palette.failDeep)
                Text("打开之前请看清代价")
                    .font(VisualTheme.isStudio ? .studio() : .system(.subheadline, weight: .semibold))
                    .foregroundStyle(Palette.ink)
	                    Spacer(minLength: 0)
            }
            // **每一条都是真代价，不是免责声明式的凑数**
            bullet("AI 能读到别的 App 里的文件内容。",
                   "微信/QQ 的聊天库、相册缓存、备忘录、各 App 的 Documents —— 只要路径对，都读得到。")
            bullet("读到的内容会进对话上下文。",
                   "也就是跟你的问题一起发给模型服务商。你把什么路径给它，它就发什么。")
            bullet("这是私有 API，App Store 必被拒。",
                   "自签自用没问题；想上架这条路走不通。")
            bullet("系统升级可能直接封掉。",
                   "iOS 27.3 beta 2 起苹果已封堵。封了之后这个开关会自动显示不可用。")
            bullet("会临时动 near 自己的缓存目录。",
                   "用完立刻换回来；万一中途被杀，下次启动会自动收拾。")
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 16, style: .continuous)
            .fill(Palette.failWash))
        .overlay(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 16, style: .continuous)
            .strokeBorder(Palette.failSoft.opacity(0.25), lineWidth: 1))
    }

    private func bullet(_ head: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Text("·")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .foregroundStyle(Palette.failMuted)
            VStack(alignment: .leading, spacing: 2) {
                Text(head)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                    .foregroundStyle(Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: 前提（**扫描之前先看这个**）

    /// 这套办法的六条硬门，按依赖顺序摆，第一条红的才是要修的东西。
    ///
    /// **为什么要有这一块。** 主人扫完只看到「0 App / 0 FE / 0 daemon (class none)」，
    /// 而那句话说明不了任何事：可能是签名里没 group、可能是 dylib 拉不起来、
    /// 也可能是系统封了。前提不摆出来，他就得一次一次截给我、我一次一次猜。
    ///
    /// 这一块的数据来自 `NearSandboxProbe`（只 dlsym 查符号，**不调任何私有 API**），
    /// 跟「系统权限」页那份是同一套口径
    private var prereqCard: some View {
        Group {
            if let probe {
                prereqRows(probe)
            } else {
                // 量着的那一瞬别摆一屏红叉 —— 会让人以为「前提全断了」
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.7)
                    Text("正在量前提…")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                        .foregroundStyle(Palette.dim)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 10)
            }
        }
    }

    private func prereqRows(_ r: NearSandboxProbe.Report) -> some View {
        let rows: [(ok: Bool, title: String, detail: String)] = [
            // **系统版本排第一。** 它是前提，比签名更前置：
            // 封掉的版本上后面几项全绿也没用
            (ok: !r.osPatched,
             title: "系统版本",
             detail: r.osPatched
                ? "\(r.osLabel) —— 已被苹果封堵，后面全绿也没用"
                : "\(r.osLabel) —— 这个版本还能用"),
            // **判据是「有没有任何一个 group」，不是「有没有我们那个名字」。**
            //
            // WQManager 自己就是从签名里挑第一个能打开容器的（`WQAccess.m:93-101`），
            // 名字不重要。主人自签的 5 个 group 里没有 `group.com.near.app.WQ`，
            // 按老判据会被判成「走不通」，而实际上这条能走
            (ok: r.hasAnyGroup,
             title: "签名里的 App Group",
             detail: r.hasAnyGroup
                ? (r.hasOurGroup
                    ? "有 \(NearSandboxProbe.groupID)"
                    : "\(r.signedGroups.count) 个，没有 \(NearSandboxProbe.groupID)，"
                      + "用名单里第一个能打开的：\(r.effectiveGroup ?? "—")")
                : "一个都没有 —— 重签把 entitlements 剥掉了"),
            (ok: r.dylibLoaded,
             title: "containermanager",
             detail: r.dylibLoaded ? "能 dlopen" : "dlopen 失败（这版对不上）"),
            (ok: r.missingSymbols.isEmpty,
             title: "私有符号",
             detail: r.missingSymbols.isEmpty
                ? "八个都在"
                : "缺 \(r.missingSymbols.count) 个：\(r.missingSymbols.joined(separator: "、"))"),
            (ok: r.canConsume,
             title: "sandbox_extension_consume",
             detail: r.canConsume ? "在" : "找不到")
        ]
        return VStack(alignment: .leading, spacing: 8) {
            Text("前提")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .tracking(0.6)
                .foregroundStyle(Palette.dim)
                .padding(.horizontal, 6)

            VStack(spacing: 0) {
                ForEach(Array(rows.indices), id: \.self) { i in
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: rows[i].ok
                              ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                            .foregroundStyle(rows[i].ok ? Palette.okText : Palette.failDeep)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rows[i].title)
                                .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                                .foregroundStyle(Palette.ink)
                            Text(rows[i].detail)
                                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                                .foregroundStyle(Palette.dimFaint)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    if i < rows.count - 1 {
                        Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 14)
                    }
                }
            }
            .contentCard(radius: 16)

            // **只报第一条断掉的。** 五条红叉并列，人不知道先修哪个
            Text(r.looksViable
                 ? "前提都在。下面扫不到东西就说明是 iOS 版本层的问题，不是签名。"
                 : "走不通，第一条断在：\(r.blocker)")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(r.looksViable ? Palette.okText : Palette.failDeep)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 6)
        }
    }

    // MARK: 开关

    private var toggleCard: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "folder.badge.gearshape")
                    .font(VisualTheme.isStudio ? .studio() : .system(.body))
                    .foregroundStyle(enabled ? Palette.ink : Palette.iconGray)
                VStack(alignment: .leading, spacing: 3) {
                    Text("允许 AI 读写别的 App 容器")
                        .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                        .foregroundStyle(Palette.ink)
                    Text(enabled ? "已打开 · AI 能看到下面这些" : "关着 · AI 只能碰 near 自己的东西")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                        .foregroundStyle(Palette.tagText)
                }
                Spacer()
                // **不直接用 Binding 到 enabled**：打开要走二次确认。
                // 关掉直接关 —— 收紧权限不该再拦一道
                NearSwitch(on: Binding(
                    get: { enabled },
                    set: { want in
                        if want {
                            confirmOn = true
                        } else {
                            enabled = false
                            toast("关掉了。AI 不能再读别的 App 了。")
                        }
                    }
                ))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            // 前提不齐时把「为什么开不了」说清楚，别让人点了没反应
            //
            // **`availability()` 返回的是非可选 String**（空的 = 能用）——
            // 所以不能 `if let why = ...`。这里先算成局部常量再判空。
            // （上一版就是 `if let` 写法，`initializer for conditional binding
            // must have Optional type, not 'String'`，第三次构建挂在这儿）
            let blockReason = NearWorseQuery.availability()
            if !blockReason.isEmpty {
                Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
                HStack(spacing: 8) {
                    Image(systemName: "xmark.circle.fill")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                        .foregroundStyle(Palette.failDeep)
                    Text("这台机器上用不了：\(blockReason)")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            if let patched = NearWorseQuery.versionIssue() {
                Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                        .foregroundStyle(Palette.warn)
                    Text(patched)
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
        .contentCard(radius: 18)
    }

    // MARK: 扫描

    private var scanCard: some View {
        VStack(spacing: 0) {
            Button {
                Haptics.select()
                scanState.start()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: scanning ? "arrow.triangle.2.circlepath" : "magnifyingglass")
                        .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .semibold))
                        .foregroundStyle(Palette.inkSoft)
                    Text(scanning ? "正在扫…" : "重新扫一遍")
                        .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                        .foregroundStyle(Palette.inkSoft)
                    Spacer()
                    if let scannedAt, !scanning {
                        Text(Self.stamp(scannedAt))
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                            .foregroundStyle(Palette.dim)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(RowPressStyle())
            .disabled(scanning)

            // **第三条路：重建索引（全盘扫）。** 前两条注册式路线都空时才值得按。
            //
            // 2026-12-17：主人报「refresh 不重置游标、游标卡在 132.8M 扫 0 个」。
            // 这个按钮现在就是「重建索引」：清掉 inode 高水位、从当前容器 inode 锚点
            // 重扫（不再从旧游标往后）
            Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
            Button {
                Haptics.select()
                scanState.start(allowInode: true, fullReset: true)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 10) {
                        Image(systemName: "externaldrive.badge.magnifyingglass")
                            .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .semibold))
                            .foregroundStyle(Palette.inkSoft)
                        Text(scanning && inodeProgress != nil
                             ? "重建索引：\(Int(((inodeProgress ?? 0) * 100).rounded()))%"
                             : "重建索引（清掉旧游标，从当前容器附近重扫）")
                            .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                            .foregroundStyle(Palette.inkSoft)
                        Spacer()
                    }
                    Text("给 inode 号问路径，不走容器注册表。慢：千万级 id，"
                         + "几十分钟，手机会热。另外两条都没结果时再按。")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(RowPressStyle())
            .disabled(scanning)

            Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)

            HStack(alignment: .top, spacing: 8) {
                Text(statusText)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(scanError == nil ? Palette.inkMuted : Palette.failDeep)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            // **过程记录。** 扫到 0 个或者失败时，光一句「不生效」没法排查；
            // 这里把每一路分别回了什么原样摆出来（class 分布、非三根丢了几个、
            // 断在哪一路），主人截图一发就知道下一步该修哪儿
            if !trail.isEmpty {
                Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(trail.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(Palette.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
        .contentCard(radius: 18)
    }

    private var statusText: String {
        if let scanError { return scanError }
        if scanning { return "正在问系统容器表…" }
        guard !containers.isEmpty else {
            return "没扫到容器。看下面那段过程记录，红的就是卡住的地方。"
        }
        return NearWorseQuery.summarize(containers) + "。"
            + "AI 现在能用 container_list / container_ls / container_read 三个工具读它们。"
    }

    // MARK: 清单

    private var listCard: some View {
        // 分堆显示：class 1 是用户 App（最有用），其余折叠
        let grouped = Dictionary(grouping: containers, by: { $0.cls })
        let keys = grouped.keys.sorted()
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(keys, id: \.self) { cls in
                let items = grouped[cls] ?? []
                HStack(spacing: 8) {
                    Text(cls == 1 ? "用户 App" : "class \(cls)")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                        .foregroundStyle(Palette.ink)
                    Text("\(items.count)")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.dim)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 6)

                ForEach(items.prefix(20)) { c in
                    HStack(spacing: 8) {
                        Image(systemName: "shippingbox")
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                            .foregroundStyle(Palette.iconGray)
                        // **有 App 名就显示名字**（2026-12-18：以前只显示 uuid，认不出人）
                        Text(c.appName.isEmpty ? c.name : c.appName)
                            .font(.system(.caption2, design: c.appName.isEmpty ? .monospaced : .default))
                            .foregroundStyle(Palette.inkSoft)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                }
                if items.count > 20 {
                    Text("还有 \(items.count - 20) 个没列出来（AI 照样能读到全部）")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.dim)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                }
            }
        }
        .padding(.bottom, 8)
        .contentCard(radius: 18)
    }

    // MARK: 动作
    //
    // **没有本地 scan() 了。** 扫描逻辑住在 `NearSandboxScan`（进程级单例）——
    // 放这儿会被 SwiftUI 的 `.task` 生命周期绑住：视图一消失就取消，
    // 而全盘扫要跑几分钟。主人原话：「我退出那个页面扫描直接断了」

    private static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: d)
    }
}
