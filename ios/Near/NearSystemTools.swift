import Foundation
import UIKit
import EventKit
import Photos
import CoreLocation

// MARK: - 系统开放能力的声明
//
// 这一批补的全是**不用越狱、不用私有 API** 的东西：日历、提醒事项、
// 剪贴板、朗读、定位、电量网络、相册、本地通知。
//
// 声明（这张表）+ 实现（`NearSystemAbility.swift`）分两个文件，规矩还是
// 那一条：**表里没有的能力，模型根本看不见** —— 不是「调用失败」，
// 是「这事它不会」。加一条能力的成本 = 这儿加一个 `static let`。

enum NearSystemAbilities {

    /// 全部，顺序就是给模型看的顺序。
    ///
    /// 分四组：**时间**（日历、提醒）→ **设备**（剪贴板、朗读、定位、状态）
    /// → **内容**（照片、音乐）→ **反馈**（通知）。同一组里动次打次相近的
    /// 放一起，模型选起来不容易串。
    ///
    /// 音乐那四条在 `NearMusicAbility.swift` 里单独一个 enum（它们要
    /// MediaPlayer，权限模型跟 EventKit 那批不一样；**也不能用 extension
    /// 挂** —— extension 不许放 `static let`），这里只做拼接
    static var all: [NearAbility] {
        [
            calendarToday, calendarSearch, calendarAdd,
            reminderList, reminderAdd,
            clipboardRead, clipboardWrite,
            speak,
            locationCurrent,
            deviceStatus,
            photoLatest,
            notify,
            openURL, runShortcut,
            vision
        ] + NearMusicAbilities.all
    }

    // MARK: 日历

    static let calendarToday = NearAbility(
        name: "calendar_today",
        summary: "读今天（到今晚 24 点）的日历事件。需要日历权限。"
    ) { _, done in
        let start = Calendar.current.startOfDay(for: Date())
        let end = Calendar.current.date(byAdding: .day, value: 1, to: start) ?? start
        NearCalendar.fetch(from: start, to: end, done: { done($0, $1) })
    }

    static let calendarSearch = NearAbility(
        name: "calendar_search",
        summary: "按时间段查日历事件，时间给 ISO8601（例如 2026-12-14T00:00:00+08:00）或 yyyy-MM-dd HH:mm。",
        params: [
            NearParam("from", summary: "开始时间", required: true),
            NearParam("to", summary: "结束时间", required: true),
            NearParam("keyword", summary: "只在标题/备注里含这个词的事件", required: false)
        ]
    ) { a, done in
        guard let fs = a.str("from"), let ts = a.str("to") else {
            done("缺少参数 from 或 to", true); return
        }
        guard let from = NearEventStore.parse(fs) else {
            done("from 这个时间没读懂：\(fs)", true); return
        }
        guard let to = NearEventStore.parse(ts) else {
            done("to 这个时间没读懂：\(ts)", true); return
        }
        guard from <= to else {
            done("开始时间比结束时间晚", true); return
        }
        NearCalendar.fetch(from: from, to: to, keyword: a.str("keyword"),
                           done: { done($0, $1) })
    }

    static let calendarAdd = NearAbility(
        name: "calendar_add",
        summary: "往日历里加一条事件。时间格式同 calendar_search；不写结束时间就按开始后 1 小时。",
        params: [
            NearParam("title", summary: "标题", required: true),
            NearParam("start", summary: "开始时间", required: true),
            NearParam("end", summary: "结束时间，可不填", required: false),
            NearParam("notes", summary: "备注", required: false),
            NearParam("all_day", kind: .boolean, summary: "是不是全天事件", required: false)
        ]
    ) { a, done in
        guard let title = a.str("title") else { done("缺少参数 title", true); return }
        guard let ss = a.str("start") else { done("缺少参数 start", true); return }
        guard let start = NearEventStore.parse(ss) else {
            done("start 这个时间没读懂：\(ss)", true); return
        }
        // 结束时间不填就给 1 小时。只给了日期（0 点）也按 1 小时算 ——
        // 结束时间等于开始会是一条零长度事件，日历里根本看不见
        var end = start.addingTimeInterval(3600)
        if let es = a.str("end") {
            guard let parsed = NearEventStore.parse(es) else {
                done("end 这个时间没读懂：\(es)", true); return
            }
            end = parsed
        }
        guard end > start else {
            done("结束时间不比开始晚，日历不收这种事件", true); return
        }
        NearCalendar.add(title: title,
                         start: start,
                         end: end,
                         notes: a.str("notes"),
                         allDay: a.flag("all_day") ?? false,
                         done: { done($0, $1) })
    }

    // MARK: 提醒事项

    static let reminderList = NearAbility(
        name: "reminder_list",
        summary: "读还没做完的提醒事项。需要提醒事项权限。",
        params: [NearParam("limit", kind: .integer, summary: "最多几条，默认 30", required: false)]
    ) { a, done in
        // limit 夹到 1…200：模型给个 1e6，`prefix()` 会拼出一份超长 JSON 塞回上下文
        let limit = max(1, min(200, a.int("limit") ?? 30))
        NearReminder.list(limit: limit, done: { done($0, $1) })
    }

    static let reminderAdd = NearAbility(
        name: "reminder_add",
        summary: "加一条提醒事项。due 是截止时间，可不填（不填就是没有时间的提醒）。",
        params: [
            NearParam("title", summary: "要提醒什么", required: true),
            NearParam("due", summary: "截止时间，格式同 calendar_search", required: false),
            NearParam("notes", summary: "备注", required: false)
        ]
    ) { a, done in
        guard let title = a.str("title") else { done("缺少参数 title", true); return }
        var due: Date? = nil
        if let ds = a.str("due") {
            guard let d = NearEventStore.parse(ds) else {
                done("due 这个时间没读懂：\(ds)", true); return
            }
            due = d
        }
        NearReminder.add(title: title, due: due, notes: a.str("notes"),
                         done: { done($0, $1) })
    }

    // MARK: 剪贴板

    static let clipboardRead = NearAbility(
        name: "clipboard_read",
        summary: "读剪贴板里现在的文字。"
    ) { _, done in
        guard let s = UIPasteboard.general.string, !s.isEmpty else {
            done("剪贴板里没有文字", false); return
        }
        // 太长的截断：整篇代码贴回来会把这轮上下文挤满
        let cap = 8000
        if s.count > cap {
            done(String(s.prefix(cap)) + "\n…（剪贴板里共 \(s.count) 字，这里只给前 \(cap) 字）", false)
        } else {
            done(s, false)
        }
    }

    static let clipboardWrite = NearAbility(
        name: "clipboard_write",
        summary: "把一段文字放进剪贴板。",
        params: [NearParam("text", summary: "要放进去的文字", required: true)]
    ) { a, done in
        guard let t = a.str("text") else { done("缺少参数 text", true); return }
        UIPasteboard.general.string = t
        done("放好了，\(t.count) 字", false)
    }

    // MARK: 朗读

    static let speak = NearAbility(
        name: "speak",
        summary: "用系统语音把一段话念出来（中文）。",
        params: [NearParam("text", summary: "要念的话", required: true)]
    ) { a, done in
        guard let t = a.str("text") else { done("缺少参数 text", true); return }
        // **关了就说没念。** 原来是无条件 `done("开始念了")` ——
        // 而朗读开关关着的时候一声不出，模型却以为念了
        if NearSpeaker.shared.say(t) {
            done("开始念了，\(t.count) 字", false)
        } else {
            done("朗读开关关着，没念（设置 → 通用 → 朗读）", true)
        }
    }

    // MARK: 定位

    static let locationCurrent = NearAbility(
        name: "location_current",
        summary: "读这台 iPhone 现在的位置（经纬度、精度、时间）。需要定位权限。"
    ) { _, done in
        Task { @MainActor in
            do {
                let loc = try await NearLocationProbe.shared.current()
                // 逆地理编码要联网、要额外授权、还挺慢 —— 这里只给坐标，
                // 想知道"这是哪儿"让模型自己去查
                done(NearSupport.jsonText([
                    "latitude": loc.coordinate.latitude,
                    "longitude": loc.coordinate.longitude,
                    "accuracy_m": loc.horizontalAccuracy,
                    "altitude_m": loc.altitude,
                    "at": NearEventStore.text(loc.timestamp)
                ]), false)
            } catch {
                done(error.localizedDescription, true)
            }
        }
    }

    // MARK: 设备状态

    static let deviceStatus = NearAbility(
        name: "device_status",
        summary: "读这台设备的电量、充电状态、网络类型、低电量模式、存储余量、机型与系统版本。这条全在本机算，不需要任何权限、不需要配对 —— 问「手机还有多少电 / 什么网」先用它。"
    ) { _, done in
        Task { @MainActor in
            let d = UIDevice.current
            d.isBatteryMonitoringEnabled = true
            let level = d.batteryLevel
            var charging = "未知"
            switch d.batteryState {
            case .charging: charging = "在充电"
            case .full:     charging = "满电"
            case .unplugged: charging = "没插电"
            default:        charging = "未知"
            }
            var payload: [String: Any] = [
                "model": d.model,
                "system": "\(d.systemName) \(d.systemVersion)",
                "name": d.name,
                "battery_percent": level < 0 ? -1 : Int((level * 100).rounded()),
                "battery_state": charging,
                "low_power_mode": ProcessInfo.processInfo.isLowPowerModeEnabled,
                "network": NearNetwork.label(),
                "thermal": thermalLabel(ProcessInfo.processInfo.thermalState)
            ]
            // 存储余量：卷的 importantUsage 才是"我还剩多少能用"，
            // totalCapacity 那种会把可回收空间也算进去
            if let v = try? URL(fileURLWithPath: NSHomeDirectory())
                .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
               let free = v.volumeAvailableCapacityForImportantUsage {
                payload["free_bytes"] = free
            }
            done(NearSupport.jsonText(payload), false)
        }
    }

    private static func thermalLabel(_ s: ProcessInfo.ThermalState) -> String {
        switch s {
        case .nominal:  return "正常"
        case .fair:     return "偏热"
        case .serious:  return "很热"
        case .critical: return "烫到要降频"
        @unknown default: return "未知"
        }
    }

    // MARK: 相册

    static let photoLatest = NearAbility(
        name: "photo_latest",
        summary: "把最近一张照片存进工作目录，返回路径。需要相册权限。",
        params: [NearParam("index", kind: .integer, summary: "倒数第几张，0 是最新，默认 0", required: false)]
    ) { a, done in
        // **负数和超大值先夹掉。** `assets.object(at: -1)` 是 NSRangeException，
        // 直接崩；而 `a.int` 收到 2^63 这种还会在 `Int(Double)` 里 trap
        let raw = a.int("index") ?? 0
        let index = min(max(0, raw), 500)
        NearPhoto.saveLatest(index: index, done: { done($0, $1) })
    }

    // MARK: 通知

    static let notify = NearAbility(
        name: "notify",
        summary: "发一条本地通知（只有 App 不在前台时才会响）。",
        params: [
            NearParam("title", summary: "标题", required: true),
            NearParam("body", summary: "正文", required: false)
        ]
    ) { a, done in
        guard let t = a.str("title") else { done("缺少参数 title", true); return }
        let body = a.str("body") ?? ""
        // **必须等系统的真结果再回。**
        //
        // 以前是无条件 `done("交给系统了（没授权的话不会响）", false)` ——
        // 而 `Notifier.post` 第一行是 `guard authorized else { return }`，
        // 那个 `authorized` 是启动时异步查的、冷启动后极短窗口内还是 false。
        // 于是通知静默不发，模型却很确定地告诉主人「设好了」，手机一声没响。
        Task { @MainActor in
            let sent = await Notifier.shared.post(title: t, body: body)
            if sent {
                done("发出去了：\(t)", false)
            } else {
                done("没发出去：系统通知权限没开（或写入被拒）。"
                    + "去「设置 → 能力 → 系统权限」里看一眼通知权限。", true)
            }
        }
    }

    // MARK: 打开链接

    /// **跟 `browser_open` 是两条路，别混。**
    ///
    ///   · `browser_open` → App 内那个常驻 WebView（她能读元素、能点）
    ///   · `open_url`     → 交给系统（Safari 或那个 App 自己的 scheme handler）
    ///
    /// 什么时候该用这个：主人说「帮我把这个链接打开看看」，
    /// 而他要在系统浏览器里继续操作（登录、付款那种）—— 那种场景交给
    /// 系统才对，用内嵌 WebView 反而抢了他的会话。
    static let openURL = NearAbility(
        name: "open_url",
        summary: "把链接交给系统打开（Safari 或对应的 App）。"
            + "只想在应用内读页面、点元素时用 browser_open；"
            + "要主人自己在系统浏览器里继续操作时用这条。",
        params: [
            NearParam("url", summary: "链接，http/https", required: true)
        ]
    ) { a, done in
        guard let raw = a.str("url") else { done("缺少参数 url", true); return }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var s = text
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
            s = "https://" + s
        }
        // **只认 http/https。** 别的 scheme（`tel:` / `sms:` / 自定义）
        // 会把 App 带走，而且 `javascript:` 能执行任意脚本
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            done("只支持 http / https，这个没打开：\(text)", true)
            return
        }
        // **必须等系统真给了结论再回。** `open` 的 completion 是异步的，
        // 直接 done("打开了") 就是对模型撒谎 —— 那时候还不知道成没成
        Task { @MainActor in
            let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                UIApplication.shared.open(u, options: [:]) { success in c.resume(returning: success) }
            }
            if ok {
                done("交给系统打开了：\(u.absoluteString)", false)
            } else {
                done("系统没接这个链接（\(u.absoluteString)）—— 可能是没装能处理它的 App", true)
            }
        }
    }

    static let runShortcut = NearAbility(
        name: "run_shortcut",
        summary: "按用户指定的确切名称，在快捷指令 App 中启动已安装的快捷指令，可选传入文本。"
            + "只在用户明确要求执行该快捷指令时调用。iOS 可能切到快捷指令 App。",
        params: [
            NearParam("name", summary: "用户指定的快捷指令名称", required: true),
            NearParam("text", summary: "传给快捷指令的文本输入", required: false)
        ]
    ) { a, done in
        guard let name = a.str("name"), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            done("请提供快捷指令的确切名称", true); return
        }
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        var query = [URLQueryItem(name: "name", value: name)]
        if let text = a.str("text") {
            query.append(URLQueryItem(name: "input", value: "text"))
            query.append(URLQueryItem(name: "text", value: text))
        }
        components.queryItems = query
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { done("无法生成快捷指令链接", true); return }
        Task { @MainActor in
            guard UIApplication.shared.applicationState == .active else {
                done("请把 Near 切到前台后重试", true); return
            }
            let accepted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                UIApplication.shared.open(url, options: [:]) { continuation.resume(returning: $0) }
            }
            done(accepted ? "已交给快捷指令 App，执行结果请在系统界面确认"
                          : "系统未接收启动请求，请检查快捷指令 App", !accepted)
        }
    }

    // MARK: 认图里的字

    /// 认一张图里的字。**输入是本地路径**（`photo_latest` / `phone_screenshot`
    /// 给的那种），不是 base64 —— 图可能有几 MB，塞进上下文会炸
    static let vision = NearAbility(
        name: "vision",
        summary: "认一张图里的字（中英混排），给每行带坐标。"
            + "path 用 photo_latest 或 phone_screenshot 返回的那个路径。"
            + "坐标是归一化的（左下角原点）：要换算成屏幕点就乘屏幕宽高、再翻 y。",
        params: [
            NearParam("path", summary: "图片的本地路径", required: true)
        ]
    ) { a, done in
        guard let p = a.str("path"), !p.isEmpty else {
            done("缺少参数 path", true); return
        }
        // **只许读工作目录底下的。** 这工具能读文件内容，
        // 放它读任意路径就等于开了一个绕过 container_read 任意读的口子
        // （而 container_read 那边有开关 + 风险页）
        let root = URL(fileURLWithPath: NearEngine.shared.workspacePath)
            .standardizedFileURL.path
        let target = URL(fileURLWithPath: p).standardizedFileURL.path
        guard target.hasPrefix(root + "/") else {
            done("只能认工作目录里的图（\(root)）；给的是 \(p)", true); return
        }
        // 读图也在后台：一张原图几 MB，主线程读就是一次卡顿
        Task.detached(priority: .userInitiated) {
            guard let data = FileManager.default.contents(atPath: target),
                  let img = UIImage(data: data) else {
                await MainActor.run { done("这张图读不出来：\(p)", true) }
                return
            }
            await NearVision.recognize(image: img) { lines, err in
                if let err {
                    done("认字失败：\(err)", true)
                } else {
                    done(NearVision.format(lines ?? []), false)
                }
            }
        }
    }
}

// MARK: - 日历的读写

enum NearCalendar {

    /// 一条事件压成扁平字典。`eventIdentifier` 带上，后面想让模型
    /// 「改/删刚才那条」时有抓手
    static func flat(_ e: EKEvent) -> [String: Any] {
        var d: [String: Any] = [
            "id": e.eventIdentifier ?? "",
            "title": e.title ?? "",
            "start": NearEventStore.text(e.startDate),
            "end": NearEventStore.text(e.endDate),
            "all_day": e.isAllDay,
            "calendar": e.calendar?.title ?? ""
        ]
        if let n = e.notes, !n.isEmpty { d["notes"] = String(n.prefix(500)) }
        if let l = e.location, !l.isEmpty { d["location"] = l }
        return d
    }

    static func fetch(from: Date, to: Date, keyword: String? = nil,
                      done: @escaping (String, Bool) -> Void) {
        Task {
            guard await NearEventStore.ensureEventAccess() else {
                done("没有日历权限（设置 → 隐私与安全性 → 日历 里给 Near 打开）", true)
                return
            }
            // **查询丢后台。** `events(matching:)` 是同步 API，跨几个月的范围
            // 有几千条时会卡住主线程。`EKEventStore` 官方声明是线程安全的，
            // 所以直接复用 `shared` 就行，不用另建实例
            let rows: [[String: Any]] = await Task.detached(priority: .userInitiated) {
                let store = NearEventStore.shared
                let pred = store.predicateForEvents(withStart: from, end: to, calendars: nil)
                // 按开始时间排：模型读起来比数据库顺序合理
                var events = store.events(matching: pred)
                    .sorted { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }
                if let k = keyword, !k.isEmpty {
                    events = events.filter {
                        ($0.title ?? "").localizedCaseInsensitiveContains(k)
                        || ($0.notes ?? "").localizedCaseInsensitiveContains(k)
                    }
                }
                return events.map(flat)
            }.value
            done(NearSupport.jsonText([
                "from": NearEventStore.text(from),
                "to": NearEventStore.text(to),
                "count": rows.count,
                "events": rows
            ]), false)
        }
    }

    static func add(title: String, start: Date, end: Date, notes: String?,
                    allDay: Bool, done: @escaping (String, Bool) -> Void) {
        Task { @MainActor in
            // `needRead: false`：只给"仅添加事件"权限的用户也能加日程。
            // 用默认的读权限闸门会把这类用户挡在外面
            guard await NearEventStore.ensureEventAccess(needRead: false) else {
                done("没有日历权限（设置 → 隐私与安全性 → 日历 里给 Near 打开）", true)
                return
            }
            let store = NearEventStore.shared
            // 写进默认日历。`defaultCalendarForNewEvents` 是 nil 的情况真存在
            // （用户把所有日历都关了），那时要如实报，不能闷着崩
            guard let cal = store.defaultCalendarForNewEvents else {
                done("没有可写的日历（日历 App 里把所有日历都关掉了吧）", true)
                return
            }
            let e = EKEvent(eventStore: store)
            e.calendar = cal
            e.title = title
            e.startDate = start
            e.endDate = end
            e.isAllDay = allDay
            if let notes, !notes.isEmpty { e.notes = notes }
            do {
                try store.save(e, span: .thisEvent)
                done(NearSupport.jsonText([
                    "saved": true,
                    "id": e.eventIdentifier ?? "",
                    "title": title,
                    "start": NearEventStore.text(start),
                    "end": NearEventStore.text(end),
                    "calendar": cal.title
                ]), false)
            } catch {
                done("没存上：\(error.localizedDescription)", true)
            }
        }
    }
}

// MARK: - 提醒事项

enum NearReminder {

    static func list(limit: Int, done: @escaping (String, Bool) -> Void) {
        Task { @MainActor in
            guard await NearEventStore.ensureReminderAccess() else {
                done("没有提醒事项权限（设置 → 隐私与安全性 → 提醒事项 里给 Near 打开）", true)
                return
            }
            let store = NearEventStore.shared
            // 只列没做完的：做完的一堆历史对模型没意义，还会把上下文撑爆
            let pred = store.predicateForIncompleteReminders(
                withDueDateStarting: nil, ending: nil, calendars: nil)
            store.fetchReminders(matching: pred) { list in
                let items = (list ?? []).prefix(max(1, limit)).map { r -> [String: Any] in
                    var d: [String: Any] = [
                        "title": r.title ?? "",
                        "done": r.isCompleted,
                        "list": r.calendar?.title ?? ""
                    ]
                    if let due = r.dueDateComponents {
                        // dueDateComponents 是「日期组件」不是 Date：全天提醒只有
                        // 年月日。硬转 Date 会丢掉「没时间」这个信息，所以两者都给
                        if let dt = Calendar.current.date(from: due) {
                            d["due"] = NearEventStore.text(dt)
                        }
                        d["all_day"] = (due.hour == nil)
                    }
                    if let n = r.notes, !n.isEmpty { d["notes"] = String(n.prefix(300)) }
                    return d
                }
                Task { @MainActor in
                    done(NearSupport.jsonText(["count": items.count, "items": items]), false)
                }
            }
        }
    }

    static func add(title: String, due: Date?, notes: String?,
                    done: @escaping (String, Bool) -> Void) {
        Task { @MainActor in
            guard await NearEventStore.ensureReminderAccess() else {
                done("没有提醒事项权限（设置 → 隐私与安全性 → 提醒事项 里给 Near 打开）", true)
                return
            }
            let store = NearEventStore.shared
            guard let cal = store.defaultCalendarForNewReminders() else {
                done("没有可写的提醒列表", true)
                return
            }
            let r = EKReminder(eventStore: store)
            r.calendar = cal
            r.title = title
            if let notes, !notes.isEmpty { r.notes = notes }
            if let due {
                r.dueDateComponents = Calendar.current.dateComponents(
                    [.year, .month, .day, .hour, .minute], from: due)
            }
            do {
                try store.save(r, commit: true)
                var out: [String: Any] = ["saved": true, "title": title, "list": cal.title]
                if let due { out["due"] = NearEventStore.text(due) }
                done(NearSupport.jsonText(out), false)
            } catch {
                done("没存上：\(error.localizedDescription)", true)
            }
        }
    }
}

// MARK: - 相册

enum NearPhoto {

    /// 把倒数第 index 张照片写进工作目录。
    ///
    /// 一张照片可能好几 MB，直接塞进上下文会炸 —— 所以落盘给路径，
    /// 让模型的读图能力自己去开。同时把尺寸也报回去，方便它判断要不要缩
    static func saveLatest(index: Int, done: @escaping (String, Bool) -> Void) {
        Task { @MainActor in
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            var ok = (status == .authorized || status == .limited)
            if status == .notDetermined {
                // **`.limited` 也算给了权限。** 用户只放了几张照片给 near 看，
                // 那不是"没权限" —— 报没权限会让他去设置里找了半天
                let got = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                ok = (got == .authorized || got == .limited)
            }
            guard ok else {
                done("没有相册权限（设置 → 隐私与安全性 → 照片 里给 Near 打开）", true)
                return
            }

            let opts = PHFetchOptions()
            opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            // fetchLimit 别按 index 算：index 已经夹到 0…500，这里只要保证
            // 至少拿到 index+1 条就够判断，多取的也不浪费（fetch 是懒的）
            opts.fetchLimit = max(1, min(index + 1, 501))
            let assets = PHAsset.fetchAssets(with: .image, options: opts)
            guard assets.count > index else {
                done("相册里没有第 \(index + 1) 张照片（这次只看到 \(assets.count) 张）", true)
                return
            }
            let asset = assets.object(at: index)

            let opts2 = PHImageRequestOptions()
            opts2.isNetworkAccessAllowed = true   // iCloud 照片得允许下载，不然拿到空图
            opts2.deliveryMode = .highQualityFormat
            opts2.isSynchronous = false

            PHImageManager.default().requestImageDataAndOrientation(
                for: asset, options: opts2
            ) { data, _, _, info in
                guard let data, !data.isEmpty else {
                    let err = (info?[PHImageErrorKey] as? Error)?.localizedDescription
                    DispatchQueue.main.async {
                        done("照片读不出来\(err.map { "：\($0)" } ?? "")", true)
                    }
                    return
                }
                // 按原始文件名判断扩展名：PNG 存成 jpg 会让读图的解码器认错。
                // 用 `PHAssetResource.originalFilename`，别用 KVC 读 "filename" ——
                // 那是没公开的键，靠运气
                let original = PHAssetResource.assetResources(for: asset).first?.originalFilename ?? ""
                let suffix = (original as NSString).pathExtension.lowercased()
                let use = ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp"].contains(suffix)
                    ? suffix : "jpg"
                let dir = URL(fileURLWithPath: NearEngine.shared.workspacePath)
                    .appendingPathComponent("photos", isDirectory: true)
                // 秒级时间戳 + 4 位随机：同一秒里连着要两张照片时，光用时间戳
                // 会撞名 —— 后一张把前一张覆盖掉，模型拿到同一个路径还以为是两张
                let stamp = Int(Date().timeIntervalSince1970)
                let salt = String(format: "%04x", Int.random(in: 0..<0x10000))
                let url = dir.appendingPathComponent("photo-\(stamp)-\(salt).\(use)")
                let width = asset.pixelWidth, height = asset.pixelHeight
                let taken = NearEventStore.text(asset.creationDate)

                // **写文件丢后台。** 原图 ProRAW 能到几十 MB，在主线程写就是
                // 一次肉眼可见的卡顿。`data` 是引用传过去的，不会拷一份
                Task.detached(priority: .utility) {
                    let result: (String, Bool)
                    do {
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        try data.write(to: url)
                        result = (NearSupport.jsonText([
                            "path": url.path,
                            "bytes": data.count,
                            "width": width,
                            "height": height,
                            "taken_at": taken
                        ]), false)
                    } catch {
                        result = ("写文件失败：\(error.localizedDescription)", true)
                    }
                    await MainActor.run { done(result.0, result.1) }
                }
            }
        }
    }
}
