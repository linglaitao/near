import Foundation

// MARK: - 能力表
//
// 这一层照的是「原生层是能力的唯一所有者」那条规矩：
//
//   1. **这张表就是唯一真相源。** `tools/list` 由它生成，`tools/call` 由它分发，
//      全工程不许有第二份清单。原生没写的能力，模型根本看不见 —— 不是
//      「调用失败」，是「这事它不会」。
//   2. **一条能力 = 一行声明 + 一块实现。** `run` 里只有转发，业务细节不写这儿。
//   3. 新加能力的成本 = 在 `NearAbilityRegistry.builtins` 里加一个 `static let`。
//      **不许**再回 `NearMCPServer` 手抄一份名字和参数。
//
// 以前那 8 个工具是「名字写在 A 处、参数写在 B 处、实现在 C 处」，加一个能力
// 要改三个地方，抄错一个字就是「说明里有、代码里没有」——模型以为能调，
// 一调就报错，比它不会这个工具还糟。

// MARK: - 参数声明

/// 一个参数。
struct NearParam {
    enum Kind: String {
        case string, integer, number, boolean, object, array
    }

    let key: String
    var kind: Kind = .string
    var summary: String = ""
    var required: Bool = false
    /// 枚举取值。`enum` 是 Swift 关键字，这儿叫 values
    var values: [String]? = nil

    init(_ key: String,
         kind: Kind = .string,
         summary: String = "",
         required: Bool = false,
         values: [String]? = nil) {
        self.key = key
        self.kind = kind
        self.summary = summary
        self.required = required
        self.values = values
    }

    var json: [String: Any] {
        var d: [String: Any] = ["type": kind.rawValue]
        if !summary.isEmpty { d["description"] = summary }
        if let values, !values.isEmpty { d["enum"] = values }
        return d
    }
}

// MARK: - 参数读取

/// 调进来的参数。JSONSerialization 会把布尔也桥成 `NSNumber`，
/// 直接 `as? Bool` 有时候拿不到 —— 三种形状都试一遍。
struct NearArgs {
    let raw: [String: Any]

    init(_ raw: [String: Any]) { self.raw = raw }

    /// 空串当没给：模型常把「不想填」写成 `""`，那不是有效值
    func str(_ k: String) -> String? {
        guard let v = raw[k] as? String else { return nil }
        let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    func num(_ k: String) -> Double? {
        guard let v = raw[k], !(v is Bool) else { return nil }
        if let d = v as? Double { return d.isFinite ? d : nil }
        if let n = v as? NSNumber { return n.doubleValue.isFinite ? n.doubleValue : nil }
        if let s = v as? String { return Double(s).flatMap { $0.isFinite ? $0 : nil } }
        return nil
    }

    /// **`Int(Double)` 会 trap。** 模型随手写个 1e30 或者 NaN，`Int(_:)`
    /// 直接是运行时崩溃 —— 不是返回 nil。凡是来自模型的数量/序号都得过这一层：
    /// 非有限值、超出 Int 表示范围的，一律当没给
    func int(_ k: String) -> Int? {
        guard let d = num(k) else { return nil }
        guard d >= -9.0e18, d <= 9.0e18 else { return nil }
        return Int(d)
    }

    func flag(_ k: String) -> Bool? {
        if let b = raw[k] as? Bool { return b }
        if let n = raw[k] as? NSNumber { return n.boolValue }
        if let s = raw[k] as? String {
            let t = s.lowercased()
            if ["true", "1", "yes", "on"].contains(t) { return true }
            if ["false", "0", "no", "off"].contains(t) { return false }
        }
        return nil
    }

    /// 原样给一个字符串数组（比如一堆路径）
    func strings(_ k: String) -> [String]? {
        if let a = raw[k] as? [String] { return a.filter { !$0.isEmpty } }
        if let s = str(k) { return [s] }
        return nil
    }
}

// MARK: - 一条能力

/// 把 `done` 包成引用类型。
///
/// 为什么要多这一层：`NearAbility` 把 `run` 存成属性，而**存储属性里的
/// 函数类型，参数默认是不逃逸的** —— 想在里面把 `done` 传给异步回调或
/// `Task`，编译期直接一句 `escaping closure captures non-escaping
/// parameter 'done'`。而 `@escaping` 只能标在「函数声明的参数」上，
/// 写进属性类型里是语法错误。两头都堵着。
///
/// 包成一个 class 就绕开了：类实例本身是可以被逃逸闭包捕获的。
/// 再给它加个 `callAsFunction`，调用点还是 `done("...", true)`，一行都不用改。
///
/// **为什么不标 `@unchecked Sendable`**（我第一版标了，被审出来是撒谎）：
/// 它会被两个 `Task` 同时抓 —— 一个跑能力本体、一个当超时抢答器。
/// 标了等于向编译器承诺「这整个类跨线程安全」，可它内部包着的 `handler`
/// 闭包是可以捕获任意东西的（`AppStore`、`NearSpeaker` 那些 UI 对象）。
/// 锁只保护 `didFire` 这个 Bool，**保护不了闭包捕获物**。
///
/// 项目现在是 Swift 5.9，不标只会出「捕获非 Sendable」的警告，编得过；
/// 而且真正要保证的事情只有一件：**`handler` 只被执行一次**，那件事锁已经做到了。
/// 宁可留一条诚实的警告，也不要一个假的承诺 —— 假承诺在切 Swift 6 时
/// 会把数据竞争藏起来
final class NearReply {
    private let handler: (String, Bool) -> Void
    /// **只许回一次。**
    ///
    /// 以前这是个纯转发：谁都能再调一次 `done`。而 `photo_latest` 那条是
    /// 从 `PHImageManager` 的回调里回的（`Task.detached` 里），跟主线程
    /// 那次 check 之间没有互斥；`location_current` 的 45 秒等授权和超时
    /// 也各有一条回包路径。**多回一次 = 往已 close 的 conn 写第二份数据**，
    /// 要么静默丢掉、要么把引擎那边的 JSON 流搞乱。
    ///
    /// 现在用一把锁把它变成一次性：第一次生效，后来的一律不转发。
    /// 顺带让 MCP 层的超时包装能安全地抢在真结果前面回。
    private let fired: NSLock = NSLock()
    private var didFire = false

    init(_ handler: @escaping (String, Bool) -> Void) {
        self.handler = handler
    }

    func callAsFunction(_ text: String, _ isError: Bool) {
        fired.lock()
        if didFire { fired.unlock(); return }
        didFire = true
        fired.unlock()
        handler(text, isError)
    }

    /// 还没回过吗。超时包装用它决定要不要抢答
    var isPending: Bool {
        fired.lock()
        defer { fired.unlock() }
        return !didFire
    }
}

/// 一条能力：声明（名字 / 说明 / 参数）+ 实现（run）。
struct NearAbility {
    let name: String
    let summary: String
    var params: [NearParam] = []
    /// 真干活的那一下。**不许在这里塞业务说明**，只有转发。
    /// `done(文本, 是不是出错)` —— 出错了要如实说，别让模型以为成了
    let run: (NearArgs, NearReply) -> Void

    init(name: String,
         summary: String,
         params: [NearParam] = [],
         run: @escaping (NearArgs, NearReply) -> Void) {
        self.name = name
        self.summary = summary
        self.params = params
        self.run = run
    }

    /// 给 `tools/list` 用的 MCP 工具定义
    ///
    /// **description 保持短。** 我一度在这儿每条后面都追一句「这是工具不是命令，
    /// 别去 shell 找同名可执行文件」—— 那是 N 条工具各重复一遍，28 条就是 28 份
    /// 同一段 token，纯浪费，还会稀释每条工具真正要说的话。
    ///
    /// 那件事改由 MCP 的 `instructions` 统一讲一次
    /// （`NearMCPServer.instructions`）—— 引擎只注入一次，覆盖全部工具。
    /// 分工：**instructions 讲规矩，description 讲这一条干什么。**
    var json: [String: Any] {
        var props: [String: Any] = [:]
        for p in params { props[p.key] = p.json }
        return [
            "name": name,
            "description": summary,
            "inputSchema": [
                "type": "object",
                "properties": props,
                "required": params.filter { $0.required }.map { $0.key }
            ]
        ]
    }
}

// MARK: - 表

/// 所有能力的登记处。
///
/// **缺席即不存在**：这里没有的能力，`tools/list` 里就不会出现，
/// 模型也就永远不会去调它。这是这条设计真正值钱的地方 ——
/// 能力少一半，模型只会少干一件事，不会一直撞「调用失败」的墙。
enum NearAbilityRegistry {

    /// 全部能力，顺序就是给模型看的顺序
    static var all: [NearAbility] { builtins + runtime }

    /// 运行时才知道的能力（参数由原生 catalog 现给的那种）。
    /// 现在浏览器还没接，所以这里是空的 —— 模型看不见浏览器，
    /// **这正是对的**：原生没有的能力不该出现在工具集里
    static var runtime: [NearAbility] { NearBrowserAbility.all }

    static func find(_ name: String) -> NearAbility? {
        if name == deviceName { return device }
        return all.first { $0.name == name }
    }

    /// 写在 Swift 里的那些。
    ///
    /// 分三块排队：**角色**（她自己的表现）→ **App**（这个 App 自己的状态）
    /// → **系统**（日历、剪贴板、定位这些系统开放能力）。系统那块在
    /// `NearSystemTools.swift` 里单独声明，这儿只做拼接 —— 一条能力不许
    /// 在两个文件里各写一半
    static var builtins: [NearAbility] {
        var list: [NearAbility] = [
            characterApply,
            characterExpress, characterMotion, characterEmotion,
            characterState, characterStatus,
            appContext,
            mapFocus, mapSnapshot
        ]
        list += NearSystemAbilities.all
        list += [phoneInfo, phoneTap, phoneLaunch, phoneScreenshot]
        // **沙盒越界那三条只在打开开关时才进表。**
        //
        // 为什么是「进表 / 不进表」而不是「进表但报错就行」：
        // 工具表是模型看见世界的唯一窗口 —— 关着却还挂着这三条，
        // 模型会一直试着去调，每次都得吃一句「没打开」的报错，
        // 白烧一轮推理。**关了就不让它知道有这东西存在**，这才对。
        //
        // 开关一变（设置页里打开/关掉），下次 `tools/list` 就会跟着变 ——
        // 引擎那边重新拉清单即可，不需要重启
        if NearSandboxAbilities.isEnabled {
            list += NearSandboxAbilities.all
        }
        return list
    }

    // MARK: 角色
    //
    // **为什么单独加一条 `character_apply`。**
    //
    // 主人的原话：「ai 调用系统 api 好慢」。量下来端点只要 4–90 毫秒，
    // 真正贵的是**每一轮工具调用都要一轮模型推理**：想 23 个表情各调一次
    // = 23 轮，光往返就把几秒钟的活拖成几十秒。
    //
    // 下面那几条单值工具（express / motion / emotion / state）都留着 ——
    // 它们是「只做一件事」的清晰入口，模型平时就该用它们。而
    // `character_apply` 是给「一次要摆好几下」的场合用的：**一条消息里
    // 把整串动作交代完**，只花一轮。
    static let characterApply = NearAbility(
        name: "character_apply",
        summary: "一次把好几件事交代给角色（表情/动作/情绪/状态可以连着摆）。"
            + "要连着演好几下时用这条，不要一条一条调。",
        params: [
            NearParam("expression", summary: "表情名（可省）", required: false),
            NearParam("motion", summary: "动作名（可省）", required: false),
            NearParam("emotion", summary: "情绪标签（可省）", required: false),
            NearParam("state", summary: "状态：idle / thinking / writing / fail（可省）",
                      required: false),
            NearParam("holdMs", summary: "每步之间停多久（毫秒，可省）", required: false)
        ]
    ) { a, done in
        let expr = a.str("expression")
        let motion = a.str("motion")
        let emotion = a.str("emotion")
        let state = a.str("state")
        // 一步都没给就别说「做完了」—— 那是假成功
        guard expr != nil || motion != nil || emotion != nil || state != nil else {
            done("这五样一个都没给（expression / motion / emotion / state），"
                + "什么也没做", true)
            return
        }
        guard let bridge = Live2DBridge.shared else {
            done("角色还没挂上（Live2D 视图没加载），什么都动不了", true); return
        }
        // **`holdMs` 只用来分隔两步，不当作「等它演完」** ——
        // 真等动作播完要 WebView 回报，那又是一轮往返，不值
        let hold = min(max(a.int("holdMs") ?? 0, 0), 3_000)
        var steps: [String] = []
        var lines: [String] = []
        for (js, label) in [
            (state.map { "dshNear.state('\(NearSupport.escapeJS($0))')" }, state),
            (emotion.map { "dshNear.emotion('\(NearSupport.escapeJS($0))')" }, emotion),
            (expr.map { "dshNear.expression('\(NearSupport.escapeJS($0))')" }, expr),
            (motion.map { "dshNear.motion('\(NearSupport.escapeJS($0))')" }, motion)
        ] {
            guard let js, let label else { continue }
            steps.append(js)
            lines.append(label)
        }
        // **一条 script 里串完，不逐步 await。** 每次 `bridge.send` 都是一次
        // JS 求值 + 回调，串四步就是四次；拼成一条只求值一次
        let js = steps.enumerated().map { i, s in
            hold > 0 && i > 0 ? "setTimeout(() => \(s), \(hold * i))" : s
        }.joined(separator: "; ")
        bridge.send("window.dshNear && (\(js))") { result in
            switch NearSupport.boolResult(result) {
            case .some(true):
                done("摆了 \(lines.count) 下：\(lines.joined(separator: " / "))", false)
            case .some(false):
                done("有一部分角色没认下来：\(lines.joined(separator: " / "))"
                    + "（先 character_status 看可用名）", true)
            case .none:
                done("Live2D 页面还没加载好，这串没执行", true)
            }
        }
    }

    static let characterExpress = NearAbility(
        name: "character_express",
        summary: "换 near 里那个角色的表情。可用名从 character_status 里看。",
        params: [NearParam("name", summary: "表情名，必须是模型自带的那些", required: true)]
    ) { a, done in
        guard let n = a.str("name") else { done("缺少参数 name", true); return }
        guard let bridge = Live2DBridge.shared else {
            done("角色还没挂上（Live2D 视图没加载），现在改不了表情", true); return
        }
        bridge.send("window.dshNear && dshNear.expression('\(NearSupport.escapeJS(n))')") { result in
            switch NearSupport.boolResult(result) {
            case .some(true):  done("表情换成 \(n) 了", false)
            case .some(false): done("没有叫 \(n) 的表情，角色没认下来", true)
            case .none:        done("Live2D 页面还没加载好，expression 没执行", true)
            }
        }
    }

    static let characterMotion = NearAbility(
        name: "character_motion",
        summary: "播一个动作（伸手、点头这类）。",
        params: [NearParam("name", summary: "动作名，从 character_status 里看", required: true)]
    ) { a, done in
        guard let n = a.str("name") else { done("缺少参数 name", true); return }
        guard let bridge = Live2DBridge.shared else {
            done("角色还没挂上，现在播不了动作", true); return
        }
        bridge.send("window.dshNear && dshNear.motion('\(NearSupport.escapeJS(n))')") { result in
            switch NearSupport.boolResult(result) {
            case .some(true):  done("播了 \(n)", false)
            case .some(false): done("没有叫 \(n) 的动作，角色没认下来", true)
            case .none:        done("Live2D 页面还没加载好，motion 没执行", true)
            }
        }
    }

    static let characterEmotion = NearAbility(
        name: "character_emotion",
        summary: "直接给一个情绪标签，角色会用它自己的方式演出来。",
        params: [NearParam("tag", summary: "情绪标签，例如 happy / shy / angry", required: true)]
    ) { a, done in
        guard let t = a.str("tag") else { done("缺少参数 tag", true); return }
        guard let bridge = Live2DBridge.shared else {
            done("角色还没挂上，现在换不了情绪", true); return
        }
        bridge.send("window.dshNear && dshNear.emotion('\(NearSupport.escapeJS(t))')") { result in
            switch NearSupport.boolResult(result) {
            case .some(true):  done("情绪切成 \(t)", false)
            case .some(false): done("情绪 \(t) 角色没认下来", true)
            case .none:        done("Live2D 页面还没加载好，emotion 没执行", true)
            }
        }
    }

    static let characterState = NearAbility(
        name: "character_state",
        summary: "把角色的运行状态切过去：idle / thinking / writing / fail。",
        params: [NearParam("key", summary: "状态键", required: true,
                           values: ["idle", "thinking", "writing", "fail"])]
    ) { a, done in
        guard let k = a.str("key") else { done("缺少参数 key", true); return }
        // 以前这里是 `AppStore.shared?.pump(...)` 然后无条件回报「切好了」——
        // 句柄为 nil 时什么都没发生，AI 却以为切过去了
        guard let s = AppStore.shared else {
            done("App 状态没就绪，切不了状态", true); return
        }
        // **还要查角色挂没挂。** 同一个文件里 `character_express` /
        // `character_motion` / `character_emotion` 三条都查了
        // `Live2DBridge.shared == nil`，唯独这条没查 —— 口径不一致的后果是：
        // Live2D 没挂上（页面没加载、模型没加载）时，`pump(.state(k))` 只是把
        // command 塞给 SwiftUI，没人接，函数却回「状态切成 xx」，
        // 模型于是跟主人说「表情换好了」，脸一动没动
        guard Live2DBridge.shared != nil else {
            done("角色还没挂上，现在切不了状态", true); return
        }
        s.pump(.state(k))
        done("状态切成 \(k)", false)
    }

    static let characterStatus = NearAbility(
        name: "character_status",
        summary: "读角色现在的状态：模型、表情、动作、尺寸、是否在显示。"
    ) { _, done in
        guard let s = AppStore.shared else { done("App 状态没就绪", true); return }
        let payload: [String: Any] = [
            "characters": s.role.character.rawValue,
            "model": s.modelTitle,
            "expressions": s.expressions,
            "motions": s.motions,
            "runningState": s.stateKey,
            "busy": s.busy,
            "showing": s.showCharacter,
            "faceMode": s.faceMode
        ]
        done(NearSupport.jsonText(payload), false)
    }

    // MARK: App

    static let appContext = NearAbility(
        name: "app_context",
        summary: "读 App 这边的上下文：会话名、当前模型、连接状态、工作目录。"
    ) { _, done in
        guard let s = AppStore.shared else { done("App 状态没就绪", true); return }
        let payload: [String: Any] = [
            "sessionName": s.sessionName,
            "engineSessionId": s.sessionId,
            "model": s.modelTitle,
            "connection": s.engineConnection.label,
            "workspace": s.currentWorkspace,
            "items": s.items.count
        ]
        done(NearSupport.jsonText(payload), false)
    }

    // MARK: 攻击地图

    static let mapFocus = NearAbility(
        name: "map_focus",
        summary: "把攻击可视化地图的目标切成某台主机（地图页会重新加载）。",
        params: [NearParam("host", summary: "IP 或域名", required: true)]
    ) { a, done in
        guard let host = a.str("host") else { done("缺少参数 host", true); return }
        guard let bridge = MapBridge.shared else {
            done("攻击地图没打开，现在移不了焦点", true); return
        }
        // 网页侧暴露的名字是 `window.__setTarget`，而且它是**整页重载**
        // （换 `?target=` 重新加载）。原来写的 `dshMap.focus(...)` 在
        // map.html 里根本不存在，`&&` 一短路就什么都不做，却被回报成
        // 「焦点移过去了」。这里不带 completion：页面一跳转，这次
        // evaluateJavaScript 会被取消，拿到的一定是空结果
        bridge.call("window.__setTarget && (window.__setTarget('\(NearSupport.escapeJS(host))'), true)")
        done("已让地图切到 \(host)（地图页会重新加载）", false)
    }

    static let mapSnapshot = NearAbility(
        name: "map_snapshot",
        summary: "读攻击地图当前状态：模式、是否就绪、是否暂停、本机与目标的位置、两点距离（km）。"
    ) { _, done in
        guard let bridge = MapBridge.shared else {
            done("攻击地图没打开", true); return
        }
        // `window.__snapshot()` 是同步返回对象的，WebKit 会桥成 [String: Any]。
        // 原来是发个不带回调的 `dshMap.snapshot()` 然后回「已请求」—— 既没这个
        // 函数，也从没打算读返回值
        bridge.call("window.__snapshot && window.__snapshot()") { result in
            guard let snap = result as? [String: Any], !snap.isEmpty else {
                done("地图页还没加载好（或没暴露 __snapshot），拿不到快照", true)
                return
            }
            done(NearSupport.jsonText(snap), false)
        }
    }

    // MARK: 手机操控（iCTRL）
    //
    // 这四条背后是 `NearICTRL.swift`：协议 v1，X25519 配对 + HMAC 信封。
    // 设备把服务开在回环上，所以 near 直接 HTTP 打 `127.0.0.1:8200`，
    // 不经局域网、不经外挂。
    //
    // **没配对过就如实说没配对**，别让模型以为点了：它会把「点了」当既成事实，
    // 接着往下做一串错事

    static let phoneInfo = NearAbility(
        name: "phone_info",
        summary: "读这台 iPhone 的信息：型号、系统版本、电量这类。这条走 iCTRL 通道，需要先在设置里配对过设备。只想要电量 / 网络 / 存储这类本机数据时，用 device_status（不需要配对、不需要权限）。"
    ) { _, done in
        // `@MainActor` 不是为了网络请求，是为了**回调回到主线程** ——
        // `done` 现在的实现只是回 HTTP 响应，但那是对外契约：
        // 以后谁在 `done` 里碰一下 UI，后台线程就是一次崩溃
        Task { @MainActor in
            do {
                let r = try await ICTRLClient.deviceInfo(ICTRLClient.defaultHost)
                done(NearSupport.jsonText(r), false)
            } catch {
                done(error.localizedDescription, true)
            }
        }
    }

    static let phoneTap = NearAbility(
        name: "phone_tap",
        summary: "在这台 iPhone 的屏幕上点一下。坐标是屏幕点坐标，左上角是 0,0。",
        params: [
            NearParam("x", kind: .integer, summary: "横坐标", required: true),
            NearParam("y", kind: .integer, summary: "纵坐标", required: true)
        ]
    ) { a, done in
        guard let x = a.int("x"), let y = a.int("y") else {
            done("缺少参数 x 或 y", true); return
        }
        Task { @MainActor in
            do {
                let r = try await ICTRLClient.tap(ICTRLClient.defaultHost, x: x, y: y)
                done(NearSupport.jsonText(r), false)
            } catch {
                done(error.localizedDescription, true)
            }
        }
    }

    static let phoneLaunch = NearAbility(
        name: "phone_launch",
        summary: "启动这台 iPhone 上的某个 App，要它的 bundle id（例如 com.apple.mobilesafari）。",
        params: [NearParam("bundle", summary: "App 的 bundle id", required: true)]
    ) { a, done in
        guard let b = a.str("bundle") else { done("缺少参数 bundle", true); return }
        Task { @MainActor in
            do {
                let r = try await ICTRLClient.launchApp(ICTRLClient.defaultHost, bundleId: b)
                done(NearSupport.jsonText(r), false)
            } catch {
                done(error.localizedDescription, true)
            }
        }
    }

    static let phoneScreenshot = NearAbility(
        name: "phone_screenshot",
        summary: "截一张这台 iPhone 的当前屏幕，存成文件并返回路径。"
    ) { _, done in
        Task { @MainActor in
            do {
                let data = try await ICTRLClient.screenshot(ICTRLClient.defaultHost)
                let dir = URL(fileURLWithPath: NearEngine.shared.workspacePath)
                    .appendingPathComponent("screenshots", isDirectory: true)
                // 秒级时间戳 + 随机尾巴：同一秒截两张会撞名，后一张覆盖前一张，
                // 模型拿到同一个路径还以为看了两屏
                let salt = String(format: "%04x", Int.random(in: 0..<0x10000))
                let name = "shot-\(Int(Date().timeIntervalSince1970))-\(salt).jpg"
                let url = dir.appendingPathComponent(name)
                // 写文件丢后台：一屏 JPEG 几 MB，主线程写就是一次卡顿
                let written: Result<Int, Error> = await Task.detached(priority: .utility) {
                    do {
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        try data.write(to: url)
                        return .success(data.count)
                    } catch {
                        return .failure(error)
                    }
                }.value
                switch written {
                case .success(let n): done("截好了：\(url.path)（\(n) 字节）", false)
                case .failure(let e): done("写文件失败：\(e.localizedDescription)", true)
                }
            } catch {
                done(error.localizedDescription, true)
            }
        }
    }

    // MARK: - device：对 MCP 只暴露这一条（鱼袋做法，主人 12-21「就按鱼袋的来」）
    //
    // 鱼袋的 action-catalog 第一句：**模型的工具列表整个会话固定不变** ——
    // 它在每次请求的最前面，中途变一次，整段对话就按 prompt cache 未命中重读。
    // 鱼袋的 iOS 能力因此不注册成工具，而是 `device` / `browser` 两个命令。
    //
    // near 这 37 条常驻工具每条都带 name + description + 参数 schema，每轮全发。
    // 现在 tools/list 只给一条 `device`：name 选能力、args 传参数；
    // **不带 name 才回能力表**（模型想看才花那几千 token）。
    // builtins 一个没少，`device` 只是入口。

    static let deviceName = "device"

    static let device = NearAbility(
        name: deviceName,
        summary: "这台 iPhone 的能力总入口：device(name=能力名, args={那个能力的参数})；"
            + "name 省掉 = 列出全部能力（名字 — 干什么 — 参数）",
        params: [
            NearParam("name", summary: "能力名；省掉 = 能力表", required: false),
            NearParam("args", kind: .object, summary: "那个能力的参数对象（可省）", required: false)
        ]
    ) { a, done in
        guard let name = a.str("name"), name != "help", name != "list" else {
            let rows = NearAbilityRegistry.builtins.map { ab -> String in
                var line = "\(ab.name) — \(ab.summary)"
                if !ab.params.isEmpty {
                    let ps = ab.params.map { p -> String in
                        var s = p.key + (p.required ? "!" : "")
                        if let vs = p.values, !vs.isEmpty { s += "[" + vs.joined(separator: "|") + "]" }
                        return s
                    }.joined(separator: ", ")
                    line += "  （参数：\(ps)）"
                }
                return line
            }
            done(rows.joined(separator: "\n"), false)
            return
        }
        guard let target = NearAbilityRegistry.find(name),
              target.name != NearAbilityRegistry.deviceName else {
            done("没有这个能力：\(name)（device 不带 name 看能力表）", true)
            return
        }
        let sub = (a.raw["args"] as? [String: Any]) ?? [:]
        target.run(NearArgs(sub), done)
    }

    /// **给 MCP `tools/list` 的那一份**：默认只有 `device` 一条。
    /// `all` / `builtins` 原样留着（dispatch、`find`、验证脚本都还在用）
    static var exposed: [NearAbility] { [device] }
}

// MARK: - 小工具

enum NearSupport {

    /// JS 的 true/false 过 WebKit 桥回来是 NSNumber，`as? Bool` 认；
    /// `undefined` / `null`（页面没加载好、`&&` 短路）拿到的是 nil
    static func boolResult(_ v: Any?) -> Bool? { v as? Bool }

    /// JS 字符串字面量里的单引号/反斜杠要转义，不然卡死一整行脚本
    static func escapeJS(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            // 这两个是 JS 里的行终止符：混进字符串字面量会让整行脚本解析断掉
            .replacingOccurrences(of: "\u{2028}", with: " ")
            .replacingOccurrences(of: "\u{2029}", with: " ")
    }

    static func jsonText(_ obj: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return "{}" }
        return s
    }
}
