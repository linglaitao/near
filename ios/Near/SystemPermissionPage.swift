import SwiftUI
import UIKit
import EventKit
import Photos
import CoreLocation
import AVFoundation
import MediaPlayer

// MARK: - 系统权限页
//
// 这一页解决的问题：那 16 条系统能力**第一次被调用时才弹授权框**，而且弹在
// 引擎正等着的时候 —— 主人根本不知道发生了什么。更糟的是他要是那次点了
// 「不允许」，以后这条能力就一直失败，还得自己去系统设置里一层层翻
// （隐私与安全性 → 日历 / 照片 / 定位…）。
//
// 所以这一页做两件事：
//   1. **提前把每一项的状态摆出来**，没问过的能当场申请
//   2. **已拒绝的给一个直达入口** —— `UIApplication.openSettingsURLString`
//      跳的是这个 App 自己的那一页，不用他一层层翻
//
// 一条必须守住的规矩：**只报系统给的答案，不猜。** 拒了就是拒了，
// 没问过就是没问过，不写「应该可以」。

struct SystemPermissionPage: View {

    var toast: (String) -> Void

    /// 系统权限状态没有观察机制，改一次逼 SwiftUI 重读整页
    @State private var nonce = 0
    @State private var asking: String?
    /// 通知的授权是异步查的，只能自己存一份；`nil` = 还没查出来
    @State private var notifyAllowed: Bool?
    @State private var notifyChecked = false
    /// 实测一次的结果。`nil` = 还没测过
    @State private var probeResult: String?
    /// 实测用的路径（主人可改）。
    ///
    /// **默认空着，不是填 `/var/mobile/Containers/Data/Application`。**
    /// 那个目录本身是能打开的（沙盒允许列自己的），拿它测会一路报「通了」——
    /// 假绿。默认空着 → 点按钮时先提示「填别的 App 的容器路径」
    @State private var probePath: String = ""

    var body: some View {
        VStack(spacing: 18) {
            Color.clear.frame(height: 8)

            group("日历与提醒", items: [
                Item(key: "calendar", title: "日历",
                     detail: "calendar_today / calendar_search / calendar_add 要用",
                     state: calendarState),
                Item(key: "reminder", title: "提醒事项",
                     detail: "reminder_list / reminder_add 要用",
                     state: reminderState)
            ])

            group("照片与媒体", items: [
                Item(key: "photo", title: "照片",
                     detail: "photo_latest 要读最近那张",
                     state: photoState),
                Item(key: "music", title: "媒体与 Apple Music",
                     detail: "查询、播放系统音乐，往 Apple Music 资料库加歌和创建播放列表需要授权。Near 本地曲库无需此权限",
                     state: musicState)
            ])

            group("定位", items: [
                Item(key: "location", title: "使用期间定位",
                     detail: "location_current 要用",
                     state: locationState)
            ])

            group("通知与语音", items: [
                Item(key: "notify", title: "通知",
                     detail: "她说完了、这轮没弄成的时候推一条",
                     state: notifyState),
                Item(key: "speak", title: "朗读",
                     detail: "speak 走系统语音，不用授权，列在这儿是为了对照",
                     state: .free)
            ])

            Text("没给的那几项，对应的工具会如实回「没权限」——不会假装做成了。")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .foregroundStyle(Palette.dimFaint)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.top, 2)

            sandboxCard
        }
        .task {
            // 进页面就把通知那一项查出来（其余的都能同步读）
            await readNotificationStatus()
        }
    }

    // MARK: 沙盒扩展可行性
    //
    // 这一块**不是权限**，是「往后做读写别的 App 容器，这条路还通不通」。
    // 它读的是 `NearSandboxProbe` 量出来的三个硬条件：App Group 容器、
    // dylib 能不能 dlopen、那九个私有符号在不在。
    //
    // 摆在这页是因为主人在这一页看权限；沙盒扩展能不能做，取决于
    // **自签有没有剥掉 App Group** —— 这跟前几项一样，都是「系统给没给」。

    private struct SandboxRow {
        let ok: Bool
        let title: String
        let detail: String
    }

    private var sandboxCard: some View {
        let r = NearSandboxProbe.measure()
        let rows: [SandboxRow] = [
            // **系统版本排第一。** 它是「前提」，比签名更前置：
            // 封掉的 build 上后面五项全绿也没用，而以前这页不显示版本，
            // 人会照着全绿去查签名 —— 方向从第一步就错
            SandboxRow(ok: !r.osPatched,
                       title: "系统版本",
                       detail: r.osPatched
                           ? "\(r.osLabel) —— 这套办法在这个版本上已被苹果封堵"
                           : "\(r.osLabel) —— 这个版本还能用"),
            // **硬门是「签名里有没有 group」，不是「容器能不能打开」。**
            // 这一点我第一版判错过：容器可以根本不存在，
            // worse_query 会自己给 Library/Caches 建符号链接
            SandboxRow(ok: !r.signedGroups.isEmpty,
                       title: "签名里的 App Group",
                       detail: r.signedGroups.isEmpty
                           ? "一个都没有 —— 重签把 entitlements 剥掉了"
                           : "\(r.signedGroups.count) 个（\(r.fromSecTask ? "SecTask 读到" : "从 Mach-O 签名段扫出")）："
                             + r.signedGroups.joined(separator: "、")),
            // **这一行判「有没有任何一个 group」，不判「有没有我们那个名字」。**
            //
            // WQManager 自己就是从签名里挑**第一个能打开容器的**（`WQAccess.m:93-101`），
            // 名字根本不重要。主人自签的 5 个 group 里没有 `group.com.near.app.WQ` ——
            // 按老判据这行会红、整页判「不可行」，而实际上这条路是通的。
            // `NearWorseQuery.resolvedGroupID` 也用同一套顺序挑
            SandboxRow(ok: r.hasAnyGroup,
                       title: "实际会用的那个 group",
                       detail: r.hasAnyGroup
                           ? "\(r.effectiveGroup ?? "—")"
                             + (r.hasOurGroup ? "（就是首选那个）" : "（首选那个不在名单里，用这个）")
                           : "签名里一个 group 都没有"),
            SandboxRow(ok: r.dylibLoaded,
                       title: "containermanager",
                       detail: r.dylibLoaded ? "能 dlopen" : "dlopen 失败"),
            SandboxRow(ok: r.missingSymbols.isEmpty,
                       title: "私有符号",
                       detail: r.missingSymbols.isEmpty
                           ? "八个都在"
                           : "缺 \(r.missingSymbols.count) 个：\(r.missingSymbols.joined(separator: "、"))"),
            SandboxRow(ok: r.canConsume,
                       title: "sandbox_extension_consume",
                       detail: r.canConsume ? "在" : "找不到")
        ]
        // 容器能不能直接打开只是「省一步」：
        // 打不开不影响做，`worse_query` 自己会建那个符号链接
        let containerNote: String = {
            guard !r.signedGroups.isEmpty else { return "" }
            let open = r.groupContainers.count
            return open > 0
                ? "其中 \(open) 个容器能直接打开（省一步；打不开也不要紧）。"
                : "容器现在都打不开 —— **这不要紧**，worse_query 会自己给 Library/Caches 建符号链接。"
        }()
        return VStack(alignment: .leading, spacing: 8) {
            Text("读写别的 App 容器（实验性）")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .tracking(0.6)
                .foregroundStyle(Palette.dim)
                .padding(.horizontal, 6)

            VStack(spacing: 0) {
                ForEach(Array(rows.indices), id: \.self) { i in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: rows[i].ok
                              ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                            .foregroundStyle(rows[i].ok ? Palette.okText : Palette.failDeep)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rows[i].title)
                                .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                                .foregroundStyle(Palette.ink)
                            Text(rows[i].detail)
                                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                                .foregroundStyle(Palette.dimFaint)
                                .fixedSize(horizontal: false, vertical: true)
                                .multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)

                    if i < rows.count - 1 {
                        Divider()
                            .overlay(Palette.hairline.opacity(0.14))
                            .padding(.leading, 16)
                    }
                }
            }
            .contentCard(radius: 20)
            .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 20, style: .continuous))

            Text(containerNote)
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dimFaint)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 22)

            // **红的时候说清「第一条断在哪儿」**，不要泛泛说「有红叉就不可行」。
            // 六项红叉并列，人不知道先修哪个；按依赖顺序只报第一条断掉的，
            // 那才是一件当场能动手的事
            Text(r.looksViable
                 ? "前提都在。点下面的「实测一次」才知道到底通不通 —— 它会真申请一次扩展，"
                    + "并在申请前后各 open 一次目标路径做对比（只看打不打得开，不读不写）。"
                 : "走不通，卡在：\(r.blocker)")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(r.looksViable ? Palette.okText : Palette.dimFaint)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 22)

            // **实测一次。**
            //
            // 这一整块以前只「量前提」，唯一能回答「到底行不行」的动作根本不存在 ——
            // 主人只能靠猜。这个按钮会真申请一次扩展，并在**申请前后各 open 一次**
            // 目标路径做对比。
            //
            // **为什么要基线**：交换前就打得开的路径（自己容器、公开目录），
            // 拿到 token 之后再打开**什么也证明不了** ——
            // 「本来就能开」和「破开沙盒了」在 fd 上长得一模一样。
            // 所以这里必须填**别的 App 的容器**，不能填 near 自己的东西
            //
            // **只读**：只 `open(O_RDONLY|O_NOFOLLOW)`，不往里写、不删文件。
            // 但它会临时把自己的 `Library/Caches` 换成软链再换回来（改名，不删内容），
            // 中途被杀的话下次启动会自动收拾
            //
            // 不需要 `if #available(iOS 16.0, *)` 了：`NearWorseQuery` 自己不再标
            // @available（它用的都是老 API）。这层壳以前是因为两边标注不一致才要的
            VStack(alignment: .leading, spacing: 6) {
                TextField("当前 Near 或已获授权的别的 App 的容器路径", text: $probePath)
                    .font(.system(.caption2, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 8)
                        .fill(Palette.wash))
                HStack(spacing: 10) {
                    Button {
                        Haptics.select()
                        // **空路径直接说清楚，别让它进去报个看不懂的错。**
                        // 默认故意空着（填 `/var/mobile/Containers/Data/Application`
                        // 会一路假绿），所以「没填」是常见状态
                        let p = probePath.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !p.isEmpty else {
                            probeResult = "请输入一个已获授权的目录路径。"
                            return
                        }
                        if NearWorseQuery.belongsToCurrentHome(p) {
                            probeResult = "当前 Near 容器使用系统文件权限，无需额外 token。可在容器页点「检查目录」查看文稿读取结果。"
                            return
                        }
                        probeResult = NearWorseQuery.grantAccess(path: p).text
                    } label: {
                        Text("实测一次")
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .medium))
                            .foregroundStyle(Palette.ink)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(NearPill().fill(Palette.wash))
                    }
                    .buttonStyle(.plain)
                    if let probeResult {
                        Text(probeResult)
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                            .foregroundStyle(Palette.dim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 4)
        }
        .padding(.top, 4)
    }

    // MARK: 一项

    /// 一行需要的东西。做成 struct 是为了能放进 `[Item]` 循环 ——
    /// 用 `AnyView` 省力，但会让 SwiftUI 每次 diff 丢掉类型信息，这页不值得省
    private struct Item: Identifiable {
        let key: String
        let title: String
        let detail: String
        let state: RowState
        var id: String { key }
    }

    private enum RowState {
        case free       // 不需要授权
        case unknown    // 还没问过
        case ok         // 给了
        case limited    // 只给了一部分（相册选了几张）
        case writeOnly  // 只能写不能读（日历那一档）
        case denied     // 拒了
    }

    private func group(_ title: String, items: [Item]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .tracking(0.6)
                .foregroundStyle(Palette.dim)
                .padding(.horizontal, 6)

            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { i, it in
                    row(it)
                    if i < items.count - 1 {
                        Divider()
                            .overlay(Palette.hairline.opacity(0.14))
                            .padding(.leading, 16)
                    }
                }
            }
            .contentCard(radius: 20)
            .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 20, style: .continuous))
        }
        .padding(.horizontal, 16)
    }

    private func row(_ it: Item) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(it.title)
                    .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                    .foregroundStyle(Palette.ink)
                Text(it.detail)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dimFaint)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            trailing(it)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    @ViewBuilder
    private func trailing(_ it: Item) -> some View {
        switch it.state {
        case .free:
            Text("不需授权")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .foregroundStyle(Palette.dimFaint)

        case .ok:
            Text("已允许")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                .foregroundStyle(Palette.okText)

        case .limited, .writeOnly:
            // 相册那一档：只挑了几张给 near 看。日历那一档：能加不能读。
            // 说成"已允许"会让他以为 near 能翻，说成"被拒"又让他白跑趟设置
            Button {
                openSystemSettings()
            } label: {
                Text(it.state == .writeOnly ? "只能加不能读" : "仅部分照片")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                    .foregroundStyle(Palette.warn)
            }
            .buttonStyle(.plain)
            .disabled(asking != nil)

        case .unknown:
            Button {
                ask(it.key)
            } label: {
                HStack(spacing: 5) {
                    if asking == it.key {
                        ProgressView().scaleEffect(0.5).frame(width: 12, height: 12)
                    }
                    Text(asking == it.key ? "等系统" : "去申请")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .semibold))
                }
                .foregroundStyle(Palette.ink)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(NearPill().fill(Color.white.opacity(0.9)))
                .overlay(NearPill().strokeBorder(Palette.hairline.opacity(0.3), lineWidth: 1))
            }
            .buttonStyle(RowPressStyle())
            // 一次只问一项：连点会同时弹两个框，系统只处理第一个，第二个静默消失
            .disabled(asking != nil)

        case .denied:
            Button {
                openSystemSettings()
            } label: {
                Text("去设置开")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .semibold))
                    .foregroundStyle(Palette.failDeep)
            }
            .buttonStyle(.plain)
            .disabled(asking != nil)
        }
    }

    // MARK: 系统状态

    private var calendarState: RowState {
        // 用 `==` 比而不是 switch 列 case：`.fullAccess` / `.writeOnly` 带
        // iOS 17 可用性标注，列进 switch 会让 iOS 16.0 部署目标编不过
        let s = EKEventStore.authorizationStatus(for: .event)
        if s == .authorized { return .ok }
        if s == .denied || s == .restricted { return .denied }
        if s == .notDetermined { return .unknown }
        if #available(iOS 17.0, *), s == .fullAccess { return .ok }
        // 只剩 writeOnly：能加不能读。报"已允许"会让模型去读日历然后失败
        return .writeOnly
    }

    private var reminderState: RowState {
        let s = EKEventStore.authorizationStatus(for: .reminder)
        if s == .authorized { return .ok }
        if s == .denied || s == .restricted { return .denied }
        if s == .notDetermined { return .unknown }
        if #available(iOS 17.0, *), s == .fullAccess { return .ok }
        return .denied
    }

    private var photoState: RowState {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: return .ok
        case .limited: return .limited
        case .denied, .restricted: return .denied
        case .notDetermined: return .unknown
        @unknown default: return .denied
        }
    }

    private var musicState: RowState {
        switch MPMediaLibrary.authorizationStatus() {
        case .authorized: return .ok
        case .denied, .restricted: return .denied
        case .notDetermined: return .unknown
        @unknown default: return .denied
        }
    }

    private var locationState: RowState {
        // 走单例读，别新建 manager：`CLLocationManager` 一建就绑当前线程的
        // runloop，这页只是看一眼状态，不该顺手把探针的线程绑错
        let s = NearLocationProbe.shared.authStatus
        if s == .authorizedWhenInUse || s == .authorizedAlways { return .ok }
        if s == .denied || s == .restricted { return .denied }
        if s == .notDetermined { return .unknown }
        return .denied
    }

    private var notifyState: RowState {
        guard notifyChecked else { return .unknown }
        guard let ok = notifyAllowed else { return .denied }
        return ok ? .ok : .denied
    }

    // MARK: 申请

    private func ask(_ key: String) {
        asking = key
        Task { @MainActor in
            switch key {
            case "calendar":  _ = await NearEventStore.ensureEventAccess()
            case "reminder":  _ = await NearEventStore.ensureReminderAccess()
            case "photo":     _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            case "music":     _ = await NearMusicLibrary.ensureAccess()
            case "location":
                // 弹一次框就够了。读不读得到坐标是 location_current 的事，
                // 这页只负责把授权这一步提前做掉
                _ = try? await NearLocationProbe.shared.current()
            case "notify":    await Notifier.shared.requestAuthorizationNow()
            default:          break
            }
            asking = nil
            await readNotificationStatus()
            // 系统状态不是可观察的，不给个 re-render 的理由界面就不会变
            nonce += 1
            toast("问过系统了，结果看右边")
        }
    }

    private func readNotificationStatus() async {
        let ok = await Notifier.shared.checkAuthorization()
        notifyAllowed = ok
        notifyChecked = true
    }

    private func openSystemSettings() {
        // **这是 App 自己的那一页**，不是设置首页。少让他翻四层
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
        toast("跳到系统设置了，回来点一下就知道有没有生效")
    }
}
