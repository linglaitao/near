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
    /// 默认是本地这一轮产生的；从引擎历史读回来的标 `.history`
    var origin: Origin = .local
}

struct ToolLine: Identifiable, Equatable {
    enum Style { case running, done, failed }
    var id = UUID()
    var text: String
    var style: Style
}

enum ChatItem: Identifiable {
    case msg(ChatMessage)
    case tool(ToolLine)

    var id: UUID {
        switch self {
        case .msg(let m): return m.id
        case .tool(let t): return t.id
        }
    }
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

/// 模式（照 chat.js 里那七条）
struct AgentMode: Identifiable {
    let id = UUID()
    var name: String
    var desc: String

    /// 只保留引擎自己那四种。红队 / 自在 / 无限制是主人自己装的插件带出来的，
    /// 不该摆进这个选择器 —— 引擎那边根本没有这几项，选了也对不上任何 preset
    static let all: [AgentMode] = [
        AgentMode(name: "标准模式", desc: "处理代码、文件和资料，适合大多数任务。Agent 会按需使用检索、编辑和终端等工具。"),
        AgentMode(name: "PTC 模式", desc: "代码驱动的 PTC 工具面，更适合批量调用工具，并对结果做筛选、整理、去重、统计或汇总。"),
        AgentMode(name: "极简模式", desc: "Agent 使用终端和图片读取工具，并支持上下文压缩，适合测试和对比其基础表现。"),
        AgentMode(name: "创造模式", desc: "用对话定制 DSH：让 Agent 编写插件，添加新工具、接入外部服务；也能组合工具和提示词，创建自己的模式。")
    ]
}

/// 工作区
struct Workspace: Identifiable {
    let id = UUID()
    var name: String
    var selected: Bool

    static let samples: [Workspace] = [
        Workspace(name: "DS Bot", selected: false),
        Workspace(name: "默认工作区", selected: true)
    ]
}
