import Foundation
import Combine

// MARK: - 攻击可视化：@@EV 事件流 → 字幕
//
// 三件事在这一份文件里，都是纯数据层，**不碰任何 View**：
//
//   ① `AttackStream`  按行缓冲的 `@@EV` 解析器。引擎吐的是流式 chunk，
//                     一行 JSON 极可能被切成两半送过来 —— 只有见到 `\n` 才切行。
//   ② `AttackEvent` / `AttackStage`  协议（`web/攻击可视化-提示词.md` 第三节）
//   ③ `Caption` / `CaptionQueue`     屏幕左下角那串短句
//
// 为什么单独一个文件：`EngineEventReducer` 只管把事件拼成气泡，字幕和地图
// 是另一条消费链。两边共用同一个解析器实例（reducer 里那个），但都不许在
// 解析器里塞 UI 逻辑。
//
// ## 参考实现
//
// `web/viz-lab.html` 里那段 JS（搜 `AttackStream` / `var Cap =`）已经在真 AI
// 的流上跑通过：半行缓冲、正文混排、漏字段容错三件事都在那儿验证过。
// 这里照搬顺序，只是把 JS 的 `slice` / `indexOf` 换成 Swift 的 `String.Index`。

// MARK: - 七个阶段

/// 协议第二节：一条 job 按 `recon → probe → trial → upload → hit → takeover → exfil`
/// 往前推。**跳级可以，倒退不许**。颜色是地球上那条弧线的颜色，界面直接取 `hex`。
enum AttackStage: String, Codable, CaseIterable {
    case recon, probe, trial, upload, hit, takeover, exfil

    /// 中文名。卡片和抽屉里显示这个
    var label: String {
        switch self {
        case .recon: return "侦察"
        case .probe: return "探测"
        case .trial: return "试探"
        case .upload: return "上载"
        case .hit: return "命中"
        case .takeover: return "拿下"
        case .exfil: return "外传"
        }
    }

    /// 推进顺序（0 起步）。界面判「阶段倒退」就拿两个 `step` 比一下
    var step: Int {
        switch self {
        case .recon: return 0
        case .probe: return 1
        case .trial: return 2
        case .upload: return 3
        case .hit: return 4
        case .takeover: return 5
        case .exfil: return 6
        }
    }

    /// 线的颜色，`#RRGGBB` 去掉 `#`。跟协议第二节的表逐行对得上
    var hex: String {
        switch self {
        case .recon: return "8FE4FF"
        case .probe: return "3FC8FF"
        case .trial: return "FFCE5C"
        case .upload: return "FF8A3D"
        case .hit: return "FF4D8D"
        case .takeover: return "5EE7A8"
        case .exfil: return "FFFFFF"
        }
    }
}

// MARK: - plan 事件里的一个 job

/// `{"t":"plan","jobs":[{"job":"j1","target":"1.2.3.4"}, …]}`
struct AttackPlanJob: Codable, Identifiable {
    var job: String
    var target: String?
    var id: String { job }
}

// MARK: - 一条事件

/// `@@EV {…}` 里那个对象。
///
/// 字段全是可选的（除了 `t`）：**真 AI 实测会漏字段**，少一个就当没有，
/// 不许整条丢掉。`t` 也允许缺 —— `AttackStream` 会按剩下的字段反推，
/// 并在 `inferred` 上标一句「这条是猜的」。
///
/// `Codable` 只是留着给持久化/调试用；**解析不走 JSONDecoder**（那玩意儿
/// 碰到 `port:"22"` 这种类型不一致就直接抛，一条事件就没了）
struct AttackEvent: Codable {

    /// job_start / plan / think / reason / line / tool_start / tool_end
    /// / stage / hit / result / warn / error / job_end / paused
    var t: String
    var job: String?
    var target: String?
    var port: Int?
    var stage: AttackStage?
    var tool: String?
    var detail: String?
    var text: String?
    var ok: Bool?
    var summary: String?
    var result: String?

    /* —— 协议里有、这一轮界面还用不上，先收下 —— */
    /// job_start 上的任务名（"SSH 弱口令"）
    var label: String?
    /// 本机出口 IP（模型用 `ifconfig` 现查的那个）
    var from: String?
    /// plan 事件的批量清单
    var jobs: [AttackPlanJob]?

    /* —— 解析过程的痕迹 —— */
    /// 模型没给 `stage` 或给了个不认识的值时，原始字符串留在这儿
    var stageRaw: String?
    /// `t` 是我们反推出来的（模型漏了）
    var inferred: Bool = false
    /// 原始行。重放 / 排查用
    var raw: String = ""

    init(t: String) {
        self.t = t
    }
}

// MARK: - 按行缓冲的解析器

/// `@@EV` 流解析器。
///
/// **这个类的全部难点就是"一行被切成两半"**：
/// 引擎的正文分片是几十个字符一段来的，一条 JSON 行几乎不可能一次到齐。
/// 所以：收进来的东西先丢进 `buffer`，只有见到 `\n` 才切出一行，
/// 剩下的尾巴留在 `buffer` 里等下一片。按"每次喂进来就当一整行解析"写的，
/// 在真实流上一定会丢事件 —— 这是 JS 那份实测踩过的坑。
///
/// 三件必须做的事：
///   ① 半行缓冲：只有 `\n` 切行，剩余留着
///   ② 正文混排：不含 `@@EV` 的行原样当正文放过，不报错
///   ③ 漏 `t` 字段：按其余字段反推（`{"job":"j1","target":"1.2.3.4"}` 就是 job_start）
///
/// 线程：**不是线程安全的**，约定只在 `feed` 的调用线程上用（现在全在主线程）。
/// `onEvent` 也在 `feed` 的调用线程上直接回调，不替你切线程。
final class AttackStream {

    /// 行首标记。协议定死这四个字符
    static let marker = "@@EV"

    // MARK: 统计（调试面板 / 自检用）

    /// 切出来过多少行（含跳过正文）
    private(set) var lineCount = 0
    /// 认出来的事件条数
    private(set) var eventCount = 0
    /// 带 `@@EV` 但 JSON 解不开的（半截 / 坏 JSON）—— 它既不是正文也不是事件，
    /// 记一笔别静默吞掉
    private(set) var skippedCount = 0
    /// 缓冲区里那半行的长度
    var partialLength: Int { buffer.count }

    /// 一条事件解析成功就回调一次。上层要把结果落到 UI 上自己 `Task { @MainActor in … }`
    var onEvent: ((AttackEvent) -> Void)?

    /// 没处理完的半行
    private var buffer = ""

    /// 一行不该这么长。超了就当垃圾倒掉（JS 那份是 16384）
    private static let bufferLimit = 16384

    // MARK: 喂

    /// 喂一段流式正文。返回**这一段里该进气泡的正文**（`@@EV` 行已剥掉）。
    ///
    /// 返回值是这个类最容易被忽略的一半：剥掉事件行之后剩下的正文不能丢，
    /// 不然主人就只看见她"想了一堆"却一个字没说。
    /// 只把它当语句调用（`stream.feed(chunk)`）也完全可以。
    @discardableResult
    func feed(_ chunk: String) -> String {
        guard !chunk.isEmpty else { return "" }
        buffer += chunk

        var out = ""
        // 扫过去，别边扫边切。以前每切一行就 `String(buffer[...])` 重建整个剩余串，
        // 几千行的长回复是 O(n²)：打字过程中会明显一顿一顿（正文和 @@EV 混排时行特别多）
        var consumed = buffer.startIndex
        while let nl = buffer[consumed...].firstIndex(of: "\n") {
            let line = String(buffer[consumed..<nl])
            consumed = buffer.index(after: nl)
            lineCount += 1
            let kept = take(line)
            if kept.isEmpty && line.contains(Self.marker) {
                // 事件行：整行吃掉，连它那个换行也不要（不然气泡里多一片空白）
                continue
            }
            out += kept + "\n"
        }
        // 循环走完才重建一次剩余缓冲
        if consumed > buffer.startIndex {
            buffer = String(buffer[consumed...])
        }

        // 尾巴：没有换行的那半行。它能是正文的一半，也能是 `@@EV {…}` 的一半，
        // 所以只把"确定不可能是事件行开头"的部分吐出去，剩下的留着等下一片。
        if !buffer.isEmpty {
            let head = Self.safeHead(buffer)
            if head > 0 {
                out += String(buffer.prefix(head))
                buffer = String(buffer.dropFirst(head))
            }
        }

        if buffer.count > Self.bufferLimit {
            // 一行堆到 16KB 还没有换行：这不是协议里的东西，倒掉防爆
            buffer = ""
            skippedCount += 1
        }
        return out
    }

    /// 一轮结束时把尾巴吐出来。返回该进气泡的正文（一般是空串）
    @discardableResult
    func flush() -> String {
        let line = buffer
        buffer = ""
        guard !line.isEmpty else { return "" }
        lineCount += 1
        let kept = take(line)
        if kept.isEmpty && line.contains(Self.marker) { return "" }
        return kept
    }

    /// 换一轮 / 换会话时清空。`onEvent` 留着（上层不用重挂）
    func reset() {
        buffer = ""
        lineCount = 0
        eventCount = 0
        skippedCount = 0
    }

    // MARK: 内部

    /// 处理完一整行，返回该进气泡的正文。
    ///
    /// 行里出现 `@@EV` 之后的内容一律当事件；**前面的部分留着当正文** ——
    /// JS 那份是把整行扔了的，模型偶尔"说半句就开打"时那半句就白丢了。
    private func take(_ line: String) -> String {
        guard let r = line.range(of: Self.marker) else { return line }
        let head = String(line[line.startIndex..<r.lowerBound])
        let json = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !json.isEmpty, let ev = Self.parse(json: json, raw: line) else {
            skippedCount += 1
            return head
        }
        eventCount += 1
        if let cb = onEvent { cb(ev) }
        return head
    }

    /// 未收完的那半行里，能从开头安全外发多少字符。
    ///
    /// 两种情况必须留着：
    ///   ① 已经出现 `@@EV` —— 这就是一条没写完的事件行，吐出去就露 JSON 了
    ///   ② 尾巴 1~3 个字符正好是 `@@EV` 的前缀（`@` / `@@` / `@@E`）——
    ///      下一片很可能把它接成事件行
    /// 其余都是普通正文，可以立刻显示（否则长段落不换行，气泡会一直不动）
    private static func safeHead(_ pending: String) -> Int {
        if pending.contains(marker) { return 0 }
        let n = pending.count
        guard n > 0 else { return 0 }
        var k = min(3, n)
        while k >= 1 {
            if marker.hasPrefix(String(pending.suffix(k))) { return n - k }
            k -= 1
        }
        return n
    }

    // MARK: 解析

    /// `JSON 体` → `AttackEvent`。解不开返回 nil（**不抛**：一条坏行不许拖垮整条流）
    static func parse(json: String, raw: String) -> AttackEvent? {
        guard let data = json.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return event(from: obj, raw: raw)
    }

    /// 从已经解开的字典里取事件。**手写取值，不用 JSONDecoder** ——
    /// 引擎给的 `port` 可能是数字也可能是 `"22"`，Decoder 会直接抛
    static func event(from obj: [String: Any], raw: String = "") -> AttackEvent? {
        var e = AttackEvent(t: "")

        e.job = nonEmpty(obj["job"] as? String)
        e.target = nonEmpty(obj["target"] as? String)
        e.port = EngineJSON.int(obj["port"])
        e.stageRaw = nonEmpty(obj["stage"] as? String)
        e.stage = e.stageRaw.flatMap { AttackStage(rawValue: $0) }
        e.tool = nonEmpty(obj["tool"] as? String)
        e.detail = nonEmpty(obj["detail"] as? String)
        e.text = nonEmpty(obj["text"] as? String)
        e.ok = obj["ok"] as? Bool
        e.summary = nonEmpty(obj["summary"] as? String)
        e.result = nonEmpty(obj["result"] as? String)
        e.label = nonEmpty(obj["label"] as? String)
        e.from = nonEmpty(obj["from"] as? String)
        e.raw = raw

        if let arr = obj["jobs"] as? [[String: Any]] {
            let jobs = arr.compactMap { d -> AttackPlanJob? in
                guard let j = nonEmpty(d["job"] as? String) else { return nil }
                return AttackPlanJob(job: j, target: nonEmpty(d["target"] as? String))
            }
            e.jobs = jobs.isEmpty ? nil : jobs
        }

        if let t = nonEmpty(obj["t"] as? String) {
            e.t = t
        } else if let inferred = inferType(obj) {
            e.t = inferred
            e.inferred = true
        } else {
            return nil          // 连猜都猜不出来，就当它不是事件
        }
        return e
    }

    /// 模型漏了 `t` 时按剩下的字段反推。
    ///
    /// 顺序照 JS 那份：**特征越强越先判**。
    /// 实测真 AI 吐的第一条是 `{"job":"job-001","target":"1.2.3.4","port":22}`，
    /// 内容明明是 `job_start`，可 `t` 没了 —— 整条丢掉太亏。
    private static func inferType(_ obj: [String: Any]) -> String? {
        if obj["jobs"] != nil { return "plan" }
        if obj["stage"] != nil && obj["summary"] != nil { return "stage" }
        if obj["stage"] != nil { return "line" }
        if obj["tool"] != nil { return "line" }
        if obj["result"] != nil { return "job_end" }
        if obj["target"] != nil { return "job_start" }
        if (obj["ok"] as? Bool) != nil { return "tool_end" }
        if obj["text"] != nil { return "think" }
        return nil
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s = s, !s.isEmpty else { return nil }
        return s
    }

    /// 协议第三节那 14 类。认不出来的 `t` 不算错（新版本可能加东西），
    /// 但界面别拿它去画
    static let validTypes: Set<String> = [
        "job_start", "plan", "think", "reason", "line", "tool_start", "tool_end",
        "stage", "hit", "result", "warn", "error", "job_end", "paused"
    ]
}

// MARK: - 一条字幕

/// 屏幕左下角那串短句里的一条。
struct Caption: Identifiable {

    enum Kind: String {
        case think
        case toolStart
        case toolEnd
        case warn
        case error
    }

    let id = UUID()
    var kind: Kind
    var text: String
    /// error=3 / warn=2 / 其它=0。>=2 就插队
    var priority: Int = 0
    var expiresAt: Date = Date()
    var job: String?
    /// 折进来了几条（显示成 `+N`）
    var merged: Int = 0

    /* —— 打字机 —— */
    /// 已经打出来多少字
    var shown: Int = 0
    /// 整句直出（error 不打字）
    var instant: Bool = false

    /// 这条工具/告警是"失败"的那一侧（`tool_end` 的 `ok:false`）。决定挂 ✓ 还是 ✗
    var failed: Bool = false

    /// 前面的记号，跟协议一致
    var marker: String {
        switch kind {
        case .think: return ""
        case .toolStart: return "›"
        case .toolEnd: return failed ? "✗" : "✓"
        case .warn: return "!"
        case .error: return "✕"
        }
    }

    /// 该显示到屏幕上的那一截（打字机没打完就只给前面一段）
    var display: String {
        let body = shown >= text.count ? text : String(text.prefix(max(0, shown)))
        let suffix = merged > 0 ? " +\(merged)" : ""
        return body + suffix
    }
}

// MARK: - 字幕的常数与纯函数

/// 字幕的规矩（条数、ts、停留时间、优先级）单拎在这儿。
///
/// 为什么不直接写成 `CaptionQueue` 的静态成员：那是个 `@MainActor` 类，
/// 它的静态成员也就跟着被隔离了，`#if DEBUG` 的自检（不在主 actor 上）够不着。
/// 这一层全是纯函数，随便哪条线程调都行。
enum CaptionMetrics {

    /// 同时可见几条
    static let maxVisible = 3
    /// 打字机步长
    static let tickSeconds: Double = 0.025
    /// 每步推几个字。
    ///
    /// 协议写的是「每秒 40 字」，JS 那份实现是 25ms 推 2 个字（≈80 字/秒，
    /// 它自己的注释写的 50ms 跟代码对不上）。这里跟代码走 —— 要严格 40 字/秒
    /// 就把这个改成 1，或者把 `tickSeconds` 改成 0.05
    static let charsPerTick = 2

    /* 停留 `min(base + perChar × 字数, max)` 秒 */
    static let baseSeconds: Double = 2.0
    static let perCharSeconds: Double = 0.012
    static let maxSeconds: Double = 6.0

    /// 停留多久
    static func lifetime(for text: String) -> Double {
        min(baseSeconds + perCharSeconds * Double(text.count), maxSeconds)
    }

    /// 插队门槛：error=3 / warn=2 / 其它=0
    static func priority(for kind: Caption.Kind) -> Int {
        switch kind {
        case .error: return 3
        case .warn: return 2
        case .think, .toolStart, .toolEnd: return 0
        }
    }
}

// MARK: - 字幕队列

/// 左下角字幕：最多 3 条，新的从底部推进来，旧的往上淡出。
///
/// 规则（一条都不能省，省了字幕就会糊成一团）：
///   · 停留 `min(2.0 + 0.012 × 字数, 6.0)` 秒
///   · 连着来的 think 折成一条，尾上挂 `+N`（thinking 是最容易刷屏的那种）
///   · `error(3)` / `warn(2)` 插队到顶部，把当前的往下压
///   · 打字机：每 `tickSeconds` 推 `charsPerTick` 个字；**error 不打字，整句直出**
///   · `job_end` 之后该 job 的字幕全清掉，不留残影
///   · 暂停 `clearAll()`
///
/// 只在主线程用（`@MainActor`）：`@Published` 是给 SwiftUI 读的。
@MainActor
final class CaptionQueue: ObservableObject {

    /// 允许在任意上下文构造。
    /// `AppStore` 和 `@StateObject` 的初始化表达式都不是 `@MainActor` 上下文，
    /// 不给这个的话 `CaptionQueue()` 一行都写不下去（编译期就红）。
    /// 状态本身仍然只在主线程读写 —— `init` 里不碰任何 @Published。
    nonisolated init() {}

    // MARK: 状态

    /// 现在挂在屏幕上的（下标 0 是最上面那条）
    @Published var visible: [Caption] = []

    /// 排队的（可见位满了就先在这儿等）
    private var queue: [Caption] = []

    private var ticker: Timer?

    // MARK: 推一条

    /// 推一条字幕进去。
    ///
    /// - Parameters:
    ///   - kind: 决定记号、优先级和要不要打字
    ///   - text: 短句原文（`think` 协议限 40 字，超了由模型负责，这里不截）
    ///   - job: 属于哪条 job。`job_end` 时按它清
    ///   - priority: 不填就按 kind 给（error=3 / warn=2 / 其它=0）
    ///   - instant: 不打字、整句直出
    ///   - failed: 工具那一行是失败的一侧（记号挂 ✗）
    func push(_ kind: Caption.Kind,
              text: String,
              job: String? = nil,
              priority: Int? = nil,
              instant: Bool = false,
              failed: Bool = false) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }

        let ttl = CaptionMetrics.lifetime(for: clean)
        let p = priority ?? CaptionMetrics.priority(for: kind)

        // 同类合并：连着来的 think 折成一条，尾上挂 +N。
        // 判据是"最新一条可见的就是 think" —— 中间插进 warn / tool 之后
        // 就重新起一条，别把两段不相干的思路糊在一起
        if kind == .think, let i = visible.indices.last, visible[i].kind == .think {
            visible[i].merged += 1
            visible[i].text = clean
            visible[i].shown = clean.count      // 合并进来的句子整句显出，不再打一遍字
            visible[i].expiresAt = Date().addingTimeInterval(ttl)
            return
        }

        var c = Caption(kind: kind,
                        text: clean,
                        priority: p,
                        expiresAt: Date().addingTimeInterval(ttl),
                        job: job,
                        merged: 0)
        // error 不打字，整句直出 —— 报错让人一个字一个字等是最没道理的
        c.instant = instant || kind == .error
        if c.instant { c.shown = clean.count }
        c.failed = failed

        if p >= 2 {
            // 插队：跳过队列，插到顶部，把当前的往下压
            visible.insert(c, at: 0)
            while visible.count > CaptionMetrics.maxVisible { visible.removeLast() }
        } else {
            queue.append(c)
            // 积压上限。thinking 高产的时候只往 queue 里堆、靠 drain 慢慢放，
            // 攒到几十条就等于在放几十秒前的句子 —— 字幕只该说「现在在干什么」
            let cap = CaptionMetrics.maxVisible * 2
            if queue.count > cap { queue.removeFirst(queue.count - cap) }
            drain()
        }
        ensureTicking()
    }

    /// 可见位没满就从队列里补
    func drain() {
        while visible.count < CaptionMetrics.maxVisible, !queue.isEmpty {
            visible.append(queue.removeFirst())
        }
        if visible.isEmpty && queue.isEmpty { stopTicking() }
    }

    /// `job_end`：这条 job 的字幕全清掉，不留残影
    ///
    /// 只清 `job` 相等的那些 —— 不属于任何 job 的字幕（`job` 为 nil）留着
    func clearJob(_ job: String) {
        visible.removeAll { $0.job == job }
        queue.removeAll { $0.job == job }
        drain()
    }

    /// 暂停 / 换一轮：队列和可见列表一起清。
    ///
    /// **两样都得清** —— 只清可见列表的话队列里那些还会一条条冒出来，
    /// 看着就像"点了暂停还在跑"
    func clearAll() {
        visible = []
        queue = []
        stopTicking()
    }

    // MARK: 打字机

    private func ensureTicking() {
        guard ticker == nil else { return }
        if visible.isEmpty && queue.isEmpty { return }
        // Timer 挂在主 runloop 的 `.common` 上：滚动 / 拖拽时 `.default` 模式
        // 会被挂起，字幕就会卡住不打字，松手了又猛跳一段
        let t = Timer(timeInterval: CaptionMetrics.tickSeconds, repeats: true) { [weak self] _ in
            // 回调不保证被编译器认成主线程上下文，显式跳一次
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    private func stopTicking() {
        ticker?.invalidate()
        ticker = nil
    }

    /// 走一步：打字 + 过期
    private func tick() {
        guard !visible.isEmpty || !queue.isEmpty else {
            stopTicking()
            return
        }
        let now = Date()

        for i in visible.indices where visible[i].shown < visible[i].text.count {
            visible[i].shown = min(visible[i].text.count,
                                   visible[i].shown + CaptionMetrics.charsPerTick)
        }

        // 倒着删，删完下标不塌
        var removed = false
        for i in visible.indices.reversed() where now >= visible[i].expiresAt {
            // 还在打字就不收 —— 时间到了但句子还没打完，收了等于吞了半句
            guard visible[i].shown >= visible[i].text.count else { continue }
            visible.remove(at: i)
            removed = true
        }
        if removed { drain() }
    }
}

// MARK: - 事件 → 字幕（协议第三节「去界面哪里」那一列）

extension CaptionQueue {

    /// 按协议把一条事件落到字幕上。协议里说"只上战果标签、不上字幕"的
    /// （`result`）和"进折叠面板"的（`reason`）这里都不碰。
    func apply(_ e: AttackEvent) {
        switch e.t {
        case "job_start":
            if let t = e.target ?? e.job, !t.isEmpty {
                push(.think, text: "开始打 \(t)", job: e.job)
            }
        case "think":
            if let s = e.text { push(.think, text: s, job: e.job) }
        case "tool_start":
            if let s = e.text ?? e.tool, !s.isEmpty { push(.toolStart, text: s, job: e.job) }
        case "tool_end":
            if let s = e.text, !s.isEmpty {
                // 失败的那一侧是 ✗（协议：✓ 绿 / ✗ 红）
                push(.toolEnd, text: s, job: e.job, instant: true, failed: e.ok == false)
            }
        case "hit":
            // 战果：字幕里飘一句（磁色那档，优先级 2 插队）
            if let s = e.text { push(.think, text: "命中：" + s, job: e.job, priority: 2) }
        case "warn":
            if let s = e.text { push(.warn, text: s, job: e.job, instant: true) }
        case "error":
            if let s = e.text { push(.error, text: s, job: e.job) }
        case "job_end":
            if let j = e.job { clearJob(j) }
        case "paused":
            clearAll()
        default:
            // reason（进折叠面板）/ result（上战果标签）/ plan / line / stage：
            // 都不走字幕，由卡片和地球仪那边消费
            break
        }
    }
}

// MARK: - 自检
//
// 跑在 `EngineEventReducerSelfCheck.run()` 里（AppStore 启动那一下）。
// 断言的是纯字符串，不依赖 fixture —— 逻辑错了在云端编译时就能看见一行 print。
//
// **不许包 `#if DEBUG`。**
// 以前这里包着，而 archive 编的是 Release —— 整个 `AttackFeedSelfCheck`
// 在真实构建里根本不存在，`EngineEventReducer` 那边一引用就是
// `cannot find 'AttackFeedSelfCheck' in scope`，一次构建直接挂。
// 这跟 `EngineEventReducerSelfCheck` 当年踩的是同一个坑，那次改好了，
// 这边漏了。Release 也要编，结果摆到「设置 → 引擎」
enum AttackFeedSelfCheck {

    /// 返回失败项（空 = 全过）
    static func run() -> [String] {
        var failures: [String] = []
        func check(_ ok: Bool, _ what: String) {
            if !ok { failures.append("[attack] " + what) }
        }

        // ① 一行被切成两半：只有收到 \n 才许切
        let stream = AttackStream()
        var got: [AttackEvent] = []
        stream.onEvent = { got.append($0) }
        var text = ""
        text += stream.feed("先看一眼 22。\n@@EV {\"t\":\"think\",\"job\":\"j1\",\"te")
        check(got.isEmpty, "半行不该出事件，实际出了 \(got.count) 条")
        check(!text.contains("@@EV"), "半截 JSON 已经漏进正文了：\(text)")
        check(text.contains("先看一眼 22。"), "事件行前面的正文被吞了：\(text)")
        text += stream.feed("xt\":\"先看 22 开没开\"}\n")
        check(got.count == 1, "补齐换行后应出 1 条事件，实际 \(got.count) 条")
        check(got.first?.t == "think", "事件类型应为 think，实际 \(got.first?.t ?? "nil")")
        check(got.first?.text == "先看 22 开没开", "正文不对：\(got.first?.text ?? "nil")")
        check(!text.contains("@@EV"), "补完之后正文里还有 @@EV：\(text)")

        // ② 正文混排：普通行原样留下，不报错
        let s2 = AttackStream()
        var got2: [AttackEvent] = []
        s2.onEvent = { got2.append($0) }
        let body = s2.feed("这一轮全跑完了。\n@@EV {\"t\":\"job_end\",\"job\":\"j1\"}\n没了。\n")
        check(got2.count == 1, "混排里应只认 1 条事件，实际 \(got2.count)")
        check(body.contains("这一轮全跑完了。"), "普通正文丢了：\(body)")
        check(body.contains("没了。"), "事件行后面的正文丢了：\(body)")
        check(s2.skippedCount == 0, "正常行不该计跳过，实际 \(s2.skippedCount)")

        // ③ 模型漏 t 字段：`{"job":"j1","target":"1.2.3.4"}` 就是 job_start
        let s3 = AttackStream()
        var got3: [AttackEvent] = []
        s3.onEvent = { got3.append($0) }
        _ = s3.feed("@@EV {\"job\":\"j1\",\"target\":\"1.2.3.4\",\"port\":22}\n")
        check(got3.count == 1, "漏 t 的那条应能反推出事件，实际 \(got3.count)")
        check(got3.first?.t == "job_start", "应反推成 job_start，实际 \(got3.first?.t ?? "nil")")
        check(got3.first?.inferred == true, "反推出来的要标 inferred")
        check(got3.first?.port == 22, "port 该取到 22，实际 \(got3.first?.port ?? -1)")

        // ④ 坏 JSON 只记一笔，不许把流带崩
        let s4 = AttackStream()
        var got4: [AttackEvent] = []
        s4.onEvent = { got4.append($0) }
        let after = s4.feed("@@EV 这不是 JSON\n@@EV {\"t\":\"warn\",\"job\":\"j1\",\"text\":\"WAF 拦了\"}\n")
        check(got4.count == 1, "坏行之后的事件应该还能出，实际 \(got4.count)")
        check(s4.skippedCount == 1, "坏行应计 1 次跳过，实际 \(s4.skippedCount)")
        check(!after.contains("@@EV"), "坏行也不许进正文：\(after)")

        // ⑤ flush：最后一行没有换行也得吐出来
        let s5 = AttackStream()
        var got5: [AttackEvent] = []
        s5.onEvent = { got5.append($0) }
        _ = s5.feed("@@EV {\"t\":\"job_end\",\"job\":\"j1\",\"result\":\"success\"}")
        check(got5.isEmpty, "没有换行时不该提前出事件")
        _ = s5.flush()
        check(got5.count == 1, "flush 之后应出 1 条，实际 \(got5.count)")

        // ⑥ 字幕的那几个纯数：停留时间封顶 / 优先级的档
        //    （`CaptionQueue` 本体是 @MainActor 的，自检跑不到主 actor 上，
        //     这里只验算得出来的那部分，队列行为要靠实机看）
        let mid = CaptionMetrics.baseSeconds + CaptionMetrics.perCharSeconds * 100
        check(abs(CaptionMetrics.lifetime(for: String(repeating: "字", count: 100)) - mid) < 1e-9,
              "100 字的停留时间应等于 2.0 + 0.012×100")
        check(CaptionMetrics.lifetime(for: String(repeating: "字", count: 1000)) == 6.0,
              "长句应封顶 6 秒")
        check(CaptionMetrics.priority(for: .error) == 3, "error 优先级应是 3")
        check(CaptionMetrics.priority(for: .warn) == 2, "warn 优先级应是 2")
        check(CaptionMetrics.priority(for: .think) == 0, "think 优先级应是 0")

        return failures
    }
}
