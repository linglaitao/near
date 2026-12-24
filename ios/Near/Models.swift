import SwiftUI

// MARK: - 角色

enum CharacterID: String, CaseIterable, Codable {
    case big
    case small

    var title: String { self == .big ? "大鱼" : "小鱼" }
    var call: String { self == .big ? "主人" : "老大" }
    var desc: String { self == .big ? "Live2D 模型 · 立绘" : "Live2D 模型 · Q 版" }
    var shot: String { self == .big ? "big" : "small" }
}

/// 角色外观与行为（设置页「角色」那一页真调这个）
struct CharacterSettings: Codable, Equatable {
    var character: CharacterID = .big
    var scale: Double = 65          // 30...120
    var opacity: Double = 100       // 20...100

    /// 大形态和小形态的垂直位置各存一份。
    /// 以前共用一个 offsetY —— 大鱼是铺满屏的立绘、小鱼是那颗小圆脸，
    /// 两边的站位差着好几百个百分点，一切形态就得重新调一遍
    var offsetYBig: Double = 40
    var offsetYSmall: Double = 40

    /// 当前形态用的那个位置。给 Live2D 和滑杆用，读写都落到对应那一档
    var offsetY: Double {
        get { character == .big ? offsetYBig : offsetYSmall }
        set {
            if character == .big { offsetYBig = newValue } else { offsetYSmall = newValue }
        }
    }
    var followFinger: Bool = true
    var idleAnim: Bool = true
    var followMood: Bool = true
    var quickSwitch: Bool = true
    var fullBody: Bool = true       // true 全身 / false 圆圈
    var hideNose: Bool = false      // 大鱼那两块黑矩形鼻子（Part10 / Part46），默认不藏

    // 圆脸取景：center 是「脸落在模型高度的哪个位置」，zoom 是放大倍数。
    // 两个角色差得远，各存一份，不然换人就得重调
    var faceCenterBig: Double = 0.10
    var faceZoomBig: Double = 3.6
    var faceCenterSmall: Double = 0.13
    var faceZoomSmall: Double = 4.6

    // 小形态那个圈本身的大小和在屏幕上的位置，也放设置里调
    var faceSize: Double = 132       // 100 ~ 200
    var faceTop: Double = 18         // 离安全区顶端多少

    var faceCenter: Double {
        // 和 zoom 一样：老版本存过 0.64 这种把脸推出画面的值，读出来先夹回来。
        // 网页端没这两个 override 所以一直正常，App 里每次启动都会把它推下去
        get { min(0.24, max(0.02, character == .big ? faceCenterBig : faceCenterSmall)) }
        set {
            if character == .big { faceCenterBig = newValue } else { faceCenterSmall = newValue }
        }
    }

    var faceZoom: Double {
        // 老版本存过 1.5 这种把整个人缩成一粒的值，读出来先夹回可用区间，
        // 不然滑杆停在范围外、画面也离谱
        get { min(6.5, max(2.8, character == .big ? faceZoomBig : faceZoomSmall)) }
        set {
            if character == .big { faceZoomBig = newValue } else { faceZoomSmall = newValue }
        }
    }

    static let `default` = CharacterSettings()

    init() {}

    private enum CodingKeys: String, CodingKey {
        case character, scale, offsetYBig, offsetYSmall, opacity
        case followFinger, idleAnim, followMood, quickSwitch, fullBody, hideNose
        case faceCenterBig, faceZoomBig, faceCenterSmall, faceZoomSmall
        case faceSize, faceTop
    }

    /// 只用来读老数据里那个共用的 offsetY，不参与编码。
    /// 不能把它塞进 CodingKeys —— 那个枚举里每个 case 都要求能对上一条存储属性，
    /// 而 offsetY 现在是计算属性，多留一个 case 会让 Encodable 的合成直接被拒
    private enum LegacyKeys: String, CodingKey { case offsetY }

    /// 手写解码，逐字段兜底。
    /// 编译器合成的那份遇到「老数据里没有这个 key」会整个抛错，外面 catch 一失败
    /// 就掉回全默认值 —— 主人调过的滑杆参数全白调。所以这里每个字段都单独兜底，
    /// 缺什么补什么，剩下的照读
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        character = (try? c.decode(CharacterID.self, forKey: .character)) ?? .big
        scale = (try? c.decode(Double.self, forKey: .scale)) ?? 65
        opacity = (try? c.decode(Double.self, forKey: .opacity)) ?? 100
        followFinger = (try? c.decode(Bool.self, forKey: .followFinger)) ?? true
        idleAnim = (try? c.decode(Bool.self, forKey: .idleAnim)) ?? true
        followMood = (try? c.decode(Bool.self, forKey: .followMood)) ?? true
        quickSwitch = (try? c.decode(Bool.self, forKey: .quickSwitch)) ?? true
        fullBody = (try? c.decode(Bool.self, forKey: .fullBody)) ?? true
        hideNose = (try? c.decode(Bool.self, forKey: .hideNose)) ?? false

        // 老数据只有一个 offsetY：大形态小形态都拿它当起点，之后各调各的
        let legacy = (try? decoder.container(keyedBy: LegacyKeys.self))
            .flatMap { try? $0.decode(Double.self, forKey: .offsetY) }
        offsetYBig = (try? c.decode(Double.self, forKey: .offsetYBig)) ?? legacy ?? 40
        offsetYSmall = (try? c.decode(Double.self, forKey: .offsetYSmall)) ?? legacy ?? 40

        faceCenterBig = (try? c.decode(Double.self, forKey: .faceCenterBig)) ?? 0.10
        faceZoomBig = (try? c.decode(Double.self, forKey: .faceZoomBig)) ?? 3.6
        faceCenterSmall = (try? c.decode(Double.self, forKey: .faceCenterSmall)) ?? 0.13
        faceZoomSmall = (try? c.decode(Double.self, forKey: .faceZoomSmall)) ?? 4.6
        faceSize = (try? c.decode(Double.self, forKey: .faceSize)) ?? 132
        faceTop = (try? c.decode(Double.self, forKey: .faceTop)) ?? 18
    }
}

// MARK: - 附件

/// 挂在输入框上、还没发出去的东西。
/// 文本文件直接读成 text 塞进消息；图片先存着，等引擎那边能识图再真处理
struct Attachment: Identifiable, Equatable {
    var id = UUID()
    var name: String
    var text: String = ""
    var imageData: Data? = nil

    var isImage: Bool { imageData != nil }

    /// 拼进 prompt 的那一段
    var promptBlock: String {
        if isImage { return "【图片：\(name)】" }
        let body = String(text.prefix(8000))
        return "【文件：\(name)】\n\(body)\n【文件结束】"
    }
}

// MARK: - 聊天

struct ChatMessage: Identifiable, Equatable {
    enum Role { case her, me }

    /// 这条气泡是从哪来的。
    ///
    /// 加这一层的理由：会话历史是**只读回放**（从引擎一页页读回来的），
    /// 这一轮正在发的消息是**正在追加**。两边混进同一个 `items` 数组之后，
    /// 至少得能分辨「这条能不能删 / 能不能从这里分叉」——
    /// 历史气泡删掉只是本地消失，下次点进来又从引擎读回来了，
    /// 那不如不给它挂这两个手势
    enum Origin {
        case local
        case history
    }

    var id = UUID()
    var role: Role
    var text: String
    /// 她「想」的过程（reasoning_content）。空串表示这轮没开思考
    var thinking: String = ""
    /// 这条带出去的图（原始字节，装成界面能直接画的样子）。
    ///
    /// 以前只把图塞进 `pendingImages` 发给引擎，**界面上没留副本** ——
    /// 于是主人发完一张图，自己那侧只看见一个空的蓝气泡。
    /// 图发出去了，只是他自己看不见
    var images: [Data] = []
    var replyFiles: [ReplyFile] = []
    /// 默认是本地这一轮产生的；从引擎历史读回来的标 `.history`
    var origin: Origin = .local

    /// 这条气泡来自引擎日志的第几条事件（`event.seq`）。
    ///
    /// 加它的理由：历史翻页和实时流会拿到**同一条消息**，靠 `seq` 才判得出来
    /// "这条已经有了"。没有它就只能比文本，两条一样的话会被显示两遍。
    /// 本地乐观更新的那条没有 seq（它还没进引擎日志），是 nil
    var engineSeq: Int? = nil

    /// 引擎给这条消息的稳定 id（`user/message` 的 `data.id`）。
    ///
    /// 实测（`ios/Resources/fixtures/session-page-records.real.json`）：
    /// `"id": "9264ce48-61ea-4d8b-b722-dc04ecf4e94e"`。
    /// 每一条 user/message 都有自己的 id（注入的 time-context 那条也有），
    /// 所以它是引擎侧唯一稳定的消息身份。`engineSeq` 缺失时（老记录 /
    /// 引擎没给 seq）还有它可认
    var engineId: String? = nil

    /// **我们自己发出去的 requestId**（`session/prompt` 的 `requestId`）。
    ///
    /// 引擎在 `user/message` 的 `source.rpcId` 里把它原样还回来
    /// （`MessageSourceMap` 的 `'user-rpc': { kind: 'user'; rpcId: … }`）。
    /// 这是唯一能把「引擎推回来的这条」和「我本地画的乐观气泡」一对一配上的东西。
    ///
    /// 以前靠文本比，连发两条一模一样的话就会配对错 —— 现象是
    /// 「发消息有几率把上句消息一起发出来，后端只有一条」
    var rpcId: String? = nil
    // Local receipt time only. Replayed messages have no reliable timestamp here.
    var createdAt: Date = Date()

    /// **手写等值，别用合成的。**
    ///
    /// 合成版会逐字比 `text` / `thinking` / `images`。而流式回复一秒来几十片，
    /// 每一片 `text` 都更长一点 —— 于是等值判断本身就是 O(n)，行级 `.equatable()`
    /// 想省的那点全被这里吐回去了。鱼袋的 `RemoteItem.==` 就是这么做的：
    /// 只比 id / revision / 长度，**不遍历 content**。
    ///
    /// 判据：`text` 先比长度，长度一样才逐字比 —— 流式时长度每次都在涨，
    /// 第一关就返回 false，不摸字符；落定后长度相同，才真去比内容（这时只比一次）
    static func == (a: ChatMessage, b: ChatMessage) -> Bool {
        if a.id != b.id { return false }
        if a.role != b.role { return false }
        if a.origin != b.origin { return false }
        if a.engineSeq != b.engineSeq { return false }
        if a.engineId != b.engineId { return false }
        if a.rpcId != b.rpcId { return false }
        if a.text.count != b.text.count { return false }
        if a.thinking.count != b.thinking.count { return false }
        if a.images.count != b.images.count { return false }
        if !a.replyFiles.elementsEqual(b.replyFiles, by: { $0.id == $1.id }) { return false }
        // 长度全对上，才是同一条内容的候选：这时候逐字比一次（只到这里才 O(n)）
        return a.text == b.text && a.thinking == b.thinking
    }
}

struct ToolLine: Identifiable, Equatable {
    enum Style { case running, done, failed }
    var id = UUID()
    /// 一行摘要（折叠时只看这个）
    var text: String
    var style: Style
    /// **跑的是什么**：从 `arguments` 里挑出来的命令原文
    var command: String = ""
    /// **回了什么**：引擎给的结果或错误。跟命令分开存 ——
    /// 拼在一起的话，主人看不出哪句是它跑的、哪句是它回的
    var result: String = ""
    /// 兼容老路径：两样都没有时兜底显示这个
    var detail: String = ""
}

enum ChatItem: Identifiable {
    case msg(ChatMessage)
    case tool(ToolLine)
    /// 系统提示行（上下文压缩这类）—— 挂在消息下面，一行小字，不算对话
    case note(ChatNote)

    var id: UUID {
        switch self {
        case .msg(let m): return m.id
        case .tool(let t): return t.id
        case .note(let n): return n.id
        }
    }
}

struct ChatNote: Identifiable, Equatable {
    var id = UUID()
    var text: String
}

// MARK: - 会话

/// 会话存盘用。一屏会话 = 一个文件，关掉 App 再打开还在
struct StoredSession: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    /// 最后活动时间，列表按它排
    var updatedAt: Date
    var pinned: Bool = false
    var messages: [StoredMessage] = []

    /// 列表上显示的那一句预览
    var preview: String {
        guard let last = messages.last(where: { $0.role == "her" && !$0.text.isEmpty })
                ?? messages.last else { return "空的" }
        let t = last.text.replacingOccurrences(of: "\n", with: " ")
        return String(t.prefix(60))
    }
}

struct StoredMessage: Codable, Equatable {
    var role: String          // "me" / "her"
    var text: String
    var thinking: String = ""
    var at: Date = Date()
}

/// 老的空壳类型，留着兼容别的地方引用
struct Session: Identifiable, Equatable {
    /// 用磁盘上的会话 ID 当身份。以前每次 reload 都新造一个 UUID，
    /// ForEach 认为整列都是新视图 —— 列表刷新一次就整列重建，看着像在闪
    var id: String { sid }
    /// 磁盘上那个会话的真实 ID，点进去要用它
    var sid: String = ""
    var name: String
    var time: String
    /// 排序要真时间，只有格式化的字符串排不出来
    var updatedAt: Date = .distantPast
    var pinned: Bool = false
    var preview: String = ""
    /// **这条会话是不是正在跑。**
    ///
    /// 真值来自 `EngineSessionRow.running`（`api-session/status` 的活判决优先，
    /// 其次 `session/list` 的写盘快照）。列表里靠它画转圈 ——
    /// 以前看不出来哪条在跑，得点进去才知道
    var running: Bool = false

    static let samples: [Session] = []
}

// MARK: - 外壳导航

enum AppTab: String, CaseIterable {
    case chat, her, look, more

    var icon: String {
        switch self {
        case .chat: return Icon.chat
        case .her: return Icon.her
        case .look: return Icon.look
        case .more: return Icon.more
        }
    }
}

/// 权限档的**显示容器**（不是引擎里的枚举，引擎那边叫 preset）。
///
/// 为什么只剩两个字段：这是 `ChatView` 读 `store.currentMode.name` 的那个类型，
/// 换名字要动 `ChatView`（不归这一轮）。所以结构留着，但**内容完全由引擎给**：
/// `value` 是引擎 catalog 里的 `value`（`read-only` / `workspace-write` /
/// `danger-full-access`），`name` 是给人看的那句话。
///
/// **以前这里有个 `AgentMode.all`，四条写死的文案**（标准 / PTC / 极简 / 创造）。
/// 那是从网页端抄来的样子货 —— 引擎根本没有对应的接口，选了也不发任何命令。
/// 已经删掉：现在档位只从 `permissionPresets/catalog` 来，引擎给几档就是几档。
struct AgentMode: Identifiable, Equatable {
    /// 引擎 catalog 里的 `value`。空串 = 引擎还没给（显示"引擎没给"那种占位）
    var value: String
    var name: String
    /// 引擎 catalog 里的 `description`（实测这一版**没有**这个字段，给 nil 就完事）
    var desc: String?

    var id: String { value }

    /// 引擎还没给出档位时占位。**不是一档权限**，界面上不该当成可选项
    static let engineUnknown = AgentMode(value: "", name: "档位未读到", desc: nil)

    /// 引擎给的全部档位。
    ///
    /// `ChatView` / `SessionsView` 里写着 `ForEach(AgentMode.all)`，那两个文件
    /// 这一轮不归我改 —— 所以这个名字留着，但**内容换成引擎的真值**：
    /// `EnginePermission` 每次拉到 `permissionPresets/catalog` 就往这份快照写一次。
    ///
    /// 引擎没起来 / catalog 没拉到 → 空数组（选择器里什么都没有）。
    /// **不再有那四个假选项**（标准 / PTC / 极简 / 创造）：引擎根本没有对应接口，
    /// 摆出来就是四个点了不发生的开关
    static var all: [AgentMode] { AgentModeCatalog.shared.presets }

    /// 胶囊里显示的那个词。
    ///
    /// **引擎只给英文。** 核实过 `dsh-permission-presets` 的 preset 表：
    ///   workspace-write    → name: 'workspace-write',
    ///                        description: 'Write inside the workspace and permitted
    ///                                      temporary directories; wider retries require approval.'
    ///   danger-full-access → name: 'danger-full-access',
    ///                        description: 'Full file access without approval prompts.'
    /// 所以「让界面原样显示引擎的话」= 一定显示英文，主人不要那个。
    ///
    /// 分两层：
    ///   ① **认得的三档给中文短名** —— 只是翻译，语义跟着引擎的 `value` 走。
    ///      引擎删了某一档，这里那条就永远用不上（不会凭空多出一个选项）
    ///   ② **认不出的档一律原样写 `value`** —— 引擎以后加新档，界面自动跟上，
    ///      这边不用改代码。宁可显示 `some-new-mode`，也不编一个对不上的中文
    ///
    /// 为什么不直接用 `description`：它是英文整句，塞不进胶囊，而且主人要中文
    var shortName: String {
        switch value {
        // ① 引擎出厂那三档：翻译，不是另编
        case "read-only": return "只读"
        case "workspace-write": return "工作区可写"
        case "danger-full-access": return "完全访问"
        // `custom` 是引擎的派生值（沙箱/审批的组合对不上任何预设）
        case "custom": return "自定义"
        default:
            // ② 引擎加了新档：原样写 value，同时有中文说明就用说明开头那段
            if let desc, !desc.isEmpty {
                let cut = desc.split(whereSeparator: { $0 == "：" || $0 == ":" })
                let head = (cut.first.map(String.init) ?? desc)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !head.isEmpty, head.count <= 12 { return head }
            }
            return value.isEmpty ? "档位未读到" : value
        }
    }

    /// 一档权限的说明。**只用引擎给的 `description`，一个字都不编。**
    ///
    /// 以前这里按 value 硬编三句中文（「只读：沙箱只读，改文件前一定会问」…），
    /// 引擎换档位或改语义，这句解释就是错的，而且从界面上看不出来。
    /// 现在只做一件事：把引擎给的原样装进来；引擎没给就是 nil
    static func describe(_ value: String, name: String, desc: String? = nil) -> AgentMode {
        AgentMode(value: value, name: name, desc: desc)
    }
}

/// 「已经处理到哪个 seq」的加锁盒子。
///
/// 给 `session/wait` 长轮询兜底当 `afterSeq` 游标用（那个参数是**排他的**：
/// 传 41 就只要 42 之后）。写它的是主线程（`applyEngineBatch` 里跟着 reducer
/// 走），读它的是兜底轮询那条后台任务 —— 裸 var 两边碰就是数据竞争
final class SeqCursor: @unchecked Sendable {

    private let lock = NSLock()
    private var stored: Int = 0

    /// nil = 还没处理过任何事件，兜底轮询要「所有还能给的」。
    /// 用 0 当初始值是不行的：seq 0 常是会话头（`permission/preset`），
    /// 传 afterSeq: 0 会把 seq 1 之后的全要一遍，等于从头重放
    var value: Int? {
        lock.lock()
        defer { lock.unlock() }
        return stored > 0 ? stored : nil
    }

    func store(_ seq: Int) {
        lock.lock()
        // 只往前推：引擎重启 seq 从 0 再来，回退会让轮询重复取一堆老记录
        if seq > stored { stored = seq }
        lock.unlock()
    }

    func reset() {
        lock.lock()
        stored = 0
        lock.unlock()
    }
}

/// 引擎档位的快照（给 `AgentMode.all` 这个 nonisolated 入口用）。
///
/// 为什么要单独一个盒子：`AgentMode.all` 会被 SwiftUI 的 View 在没有
/// `@MainActor` 标注的代码路径上读到，而 `EnginePermission` 是 `@MainActor` 的。
/// 加锁的引用类型是两边都能安全碰的一个点
final class AgentModeCatalog: @unchecked Sendable {

    static let shared = AgentModeCatalog()

    private let lock = NSLock()
    private var stored: [AgentMode] = []

    private init() {}

    var presets: [AgentMode] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func store(_ presets: [AgentMode]) {
        lock.lock()
        stored = presets
        lock.unlock()
    }
}

/// 工作区
struct Workspace: Identifiable {
    let id = UUID()
    var name: String
    var selected: Bool

    /// **引擎这一轮没给工作区清单**（`workspace` 命名空间只有
    /// workspaceController / directoryPickerController，没验到列举接口），
    /// 所以这里不再有 `samples` 那两条假数据。当前目录从会话投影
    /// `values.workingDirectory` 读（那是真值）
}
