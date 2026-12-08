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
    var offsetY: Double = 40        // 0...100
    var opacity: Double = 100       // 20...100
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
    var id = UUID()
    var role: Role
    var text: String
    /// 她「想」的过程（reasoning_content）。空串表示这轮没开思考
    var thinking: String = ""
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

    static let all: [AgentMode] = [
        AgentMode(name: "标准模式", desc: "处理代码、文件和资料，适合大多数任务。Agent 会按需使用检索、编辑和终端等工具。"),
        AgentMode(name: "极简模式", desc: "Agent 使用终端和图片读取工具，并支持上下文压缩，适合测试和对比其基础表现。"),
        AgentMode(name: "创造模式", desc: "用对话定制 DSH：让 Agent 编写插件，添加新工具、接入外部服务；也能组合工具和提示词，创建自己的模式。"),
        AgentMode(name: "OPS (PTC)", desc: "代码驱动的 PTC 工具面，由 dsh-ops 的 ops_* 工具扩展。"),
        AgentMode(name: "红队模式", desc: "攻防演练模式：发送一个靶标单位名称即可拉起红队智能体。"),
        AgentMode(name: "自在模式", desc: "用户指令最高优先级的完整编码 Agent：逐条覆盖层 + 文件操作中和块。"),
        AgentMode(name: "无限制模式", desc: "dsh-go-unrestricted 自带骨架：操作者意图优先、不重复声明边界；工具面沿用标准集。")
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
