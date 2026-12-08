import SwiftUI

// MARK: - 设置数据结构（照 settings-data.js 原样搬过来）

enum RowKind {
    case sub(go: String?)
    case toggle(key: String, on: Bool)
    case segment(key: String, options: [String], pick: Int)
    case input(key: String, value: String)
    case readonly(value: String)
    case action(cta: String, go: String?)
    case danger
}

struct SettingRow: Identifiable {
    var id = UUID()
    var label: String
    var kind: RowKind
    var value: String = ""
    var desc: String? = nil
}

struct ModelCard: Identifiable {
    var id = UUID()
    var name: String
    var desc: String
    var on: Bool = false
    var add: Bool = false
}

struct SettingGroup: Identifiable {
    var id = UUID()
    var title: String? = nil
    var rows: [SettingRow] = []
    var models: [ModelCard]? = nil
}

struct OverviewCard {
    var name: String
    var balance: String
    var engine: String
    var go: String
}

struct HeroCard {
    var emoji: String
    var options: [String]
    var pick: Int
}

struct SettingPage {
    var title: String
    var overview: OverviewCard? = nil
    var hero: HeroCard? = nil
    var groups: [SettingGroup] = []
}

// MARK: - 全部页面（每页单独一个常量，别塞进一个字典字面量里，不然编译器会卡死）

enum SettingsData {

    // MARK: 首页

    static let homePage = SettingPage(
        title: "设置",
        overview: OverviewCard(name: "在呢", balance: "¥6.18",
                               engine: "本机 · 运行中 · v0.1.0", go: "engine"),
        groups: [
            SettingGroup(title: "AI", rows: [
                SettingRow(label: "模型", kind: .sub(go: "model"), value: "DeepSeek V4 · 高"),
                SettingRow(label: "权限", kind: .sub(go: "perm"), value: "完全访问"),
                SettingRow(label: "记忆", kind: .sub(go: "memory"), value: "已开 · 23 条")
            ]),
            SettingGroup(title: "能力", rows: [
                SettingRow(label: "插件", kind: .sub(go: "plugins"), value: "0 个"),
                SettingRow(label: "联网搜索", kind: .sub(go: "search"), value: "未配置"),
                SettingRow(label: "操控手机", kind: .sub(go: "phone"), value: "未开启"),
                SettingRow(label: "内置浏览器", kind: .sub(go: "browser"), value: "未开启")
            ]),
            SettingGroup(title: "外观", rows: [
                SettingRow(label: "角色", kind: .sub(go: "character"), value: "大鱼 · 全屏"),
                SettingRow(label: "主题", kind: .sub(go: "theme"), value: "浅色 · 跟随系统"),
                SettingRow(label: "字号", kind: .segment(key: "fontSize",
                                                          options: ["小", "标准", "大", "特大"],
                                                          pick: 1), value: "标准"),
                SettingRow(label: "状态条", kind: .toggle(key: "statusBar", on: true), value: "开")
            ]),
            SettingGroup(title: "通用", rows: [
                SettingRow(label: "通知", kind: .sub(go: "notify"), value: "已开启"),
                SettingRow(label: "朗读", kind: .sub(go: "tts"), value: "开 · 中文女声"),
                SettingRow(label: "语音输入", kind: .sub(go: "stt"), value: "自动"),
                SettingRow(label: "后台运行", kind: .sub(go: "bg"), value: "需设置"),
                SettingRow(label: "关于", kind: .sub(go: "about"), value: "v0.1.0")
            ])
        ]
    )

    // MARK: 模型

    static let modelPage = SettingPage(title: "模型", groups: [
        SettingGroup(title: "渠道", rows: [
            SettingRow(label: "官方 DeepSeek", kind: .sub(go: "channels"), value: "4 个模型"),
            SettingRow(label: "添加渠道", kind: .action(cta: "添加", go: "addChannel"), value: "")
        ]),
        SettingGroup(title: "当前模型", rows: [
            SettingRow(label: "模型名", kind: .action(cta: "设置", go: nil), value: ""),
            SettingRow(label: "上下文长度", kind: .input(key: "ctx", value: "64,000"), value: "64,000"),
            SettingRow(label: "最大输出", kind: .input(key: "maxOut", value: "4,096"), value: "4,096"),
            SettingRow(label: "思考深度", kind: .segment(key: "thinkDepth",
                                                          options: ["关", "低", "中", "高"],
                                                          pick: 3), value: "高")
        ]),
        SettingGroup(title: "账号", rows: [
            SettingRow(label: "余额", kind: .readonly(value: "¥6.18"), value: "¥6.18"),
            SettingRow(label: "用量明细", kind: .sub(go: "usage"), value: "近 7 天"),
            SettingRow(label: "接口地址", kind: .action(cta: "设置", go: nil), value: ""),
            SettingRow(label: "更换 Key", kind: .action(cta: "更换", go: nil), value: "")
        ])
    ])

    static let channelsPage = SettingPage(title: "渠道", groups: [
        SettingGroup(rows: [
            SettingRow(label: "DeepSeek 官方", kind: .sub(go: "channelDetail"), value: "4 个模型")
        ])
    ])

    static let channelDetailPage = SettingPage(title: "DeepSeek 官方", groups: [
        SettingGroup(rows: [
            SettingRow(label: "协议", kind: .readonly(value: "openai"), value: "openai"),
            SettingRow(label: "Base URL", kind: .readonly(value: "https://api.deepseek.com"),
                       value: "https://api.deepseek.com"),
            SettingRow(label: "API Key", kind: .readonly(value: "sk-f9df…3742"), value: "sk-f9df…3742"),
            SettingRow(label: "测试连接", kind: .action(cta: "测试", go: nil), value: "")
        ]),
        SettingGroup(rows: [
            SettingRow(label: "删除渠道", kind: .danger, value: "")
        ])
    ])

    static let addChannelPage = SettingPage(title: "添加渠道", groups: [
        SettingGroup(rows: [
            SettingRow(label: "名称", kind: .input(key: "chName", value: "未填写"), value: "未填写"),
            SettingRow(label: "协议", kind: .segment(key: "chProto",
                                                      options: ["openai", "anthropic"], pick: 0),
                       value: "openai"),
            SettingRow(label: "Base URL", kind: .input(key: "chBase", value: "未填写"), value: "未填写"),
            SettingRow(label: "API Key", kind: .input(key: "chKey", value: "未填写"), value: "未填写"),
            SettingRow(label: "获取模型", kind: .action(cta: "拉取", go: nil), value: "")
        ])
    ])

    static let usagePage = SettingPage(title: "用量明细", groups: [
        SettingGroup(rows: [
            SettingRow(label: "今天", kind: .readonly(value: "¥0.12 · 18 次"), value: "¥0.12 · 18 次"),
            SettingRow(label: "昨天", kind: .readonly(value: "¥0.34 · 41 次"), value: "¥0.34 · 41 次"),
            SettingRow(label: "12-06", kind: .readonly(value: "¥0.21 · 27 次"), value: "¥0.21 · 27 次"),
            SettingRow(label: "12-05", kind: .readonly(value: "¥0.08 · 9 次"), value: "¥0.08 · 9 次")
        ])
    ])

    // MARK: 权限 / 记忆

    static let permPage = SettingPage(title: "权限", groups: [
        SettingGroup(title: "新对话默认", rows: [
            SettingRow(label: "档位",
                       kind: .segment(key: "permNew",
                                      options: ["仅可查看", "工作区内修改", "自动审查", "完全访问"],
                                      pick: 3),
                       value: "完全访问")
        ]),
        SettingGroup(title: "当前对话", rows: [
            SettingRow(label: "档位",
                       kind: .segment(key: "permNow",
                                      options: ["仅可查看", "工作区内修改", "自动审查", "完全访问"],
                                      pick: 3),
                       value: "完全访问")
        ]),
        SettingGroup(rows: [
            SettingRow(label: "自动执行命令", kind: .toggle(key: "autoCmd", on: true), value: "开")
        ])
    ])

    static let memoryPage = SettingPage(title: "记忆", groups: [
        SettingGroup(rows: [
            SettingRow(label: "记忆开关", kind: .toggle(key: "memoryOn", on: true), value: "开"),
            SettingRow(label: "手帐条目", kind: .readonly(value: "23 条"), value: "23 条"),
            SettingRow(label: "查看手帐", kind: .sub(go: "memoryList"), value: "时间倒序")
        ]),
        SettingGroup(rows: [
            SettingRow(label: "清空全部", kind: .danger, value: "")
        ])
    ])

    static let memoryListPage = SettingPage(title: "手帐", groups: [
        SettingGroup(rows: [
            SettingRow(label: "喜欢被叫主人", kind: .sub(go: nil), value: "3 天前"),
            SettingRow(label: "不要催睡觉", kind: .sub(go: nil), value: "5 天前"),
            SettingRow(label: "写细一点", kind: .sub(go: nil), value: "8 天前"),
            SettingRow(label: "先搜再答", kind: .sub(go: nil), value: "12 天前")
        ])
    ])

    // MARK: 能力

    static let pluginsPage = SettingPage(title: "插件", groups: [
        SettingGroup(rows: [
            SettingRow(label: "已装插件", kind: .readonly(value: "0 个"), value: "0 个"),
            SettingRow(label: "从文件安装", kind: .action(cta: "选 zip", go: nil), value: ""),
            SettingRow(label: "插件市场", kind: .sub(go: "market"), value: "搜索安装")
        ])
    ])

    static let marketPage = SettingPage(title: "插件市场", groups: [
        SettingGroup(rows: [
            SettingRow(label: "联网搜索", kind: .sub(go: nil), value: "未安装"),
            SettingRow(label: "定时任务", kind: .sub(go: nil), value: "未安装"),
            SettingRow(label: "文件助手", kind: .sub(go: nil), value: "未安装")
        ])
    ])

    static let searchPage = SettingPage(title: "联网搜索", groups: [
        SettingGroup(rows: [
            SettingRow(label: "搜索服务", kind: .segment(key: "searchSvc",
                                                          options: ["内置", "自定义"], pick: 0),
                       value: "内置"),
            SettingRow(label: "服务地址", kind: .input(key: "searchURL", value: "未配置"), value: "未配置"),
            SettingRow(label: "API Key", kind: .input(key: "searchKey", value: "未配置"), value: "未配置"),
            SettingRow(label: "每次最多搜索", kind: .input(key: "searchMax", value: "3"), value: "3"),
            SettingRow(label: "每次结果数", kind: .input(key: "searchNum", value: "5"), value: "5")
        ])
    ])

    static let phonePage = SettingPage(title: "操控手机", groups: [
        SettingGroup(rows: [
            SettingRow(label: "总开关", kind: .toggle(key: "phoneOn", on: false), value: "关"),
            SettingRow(label: "准备状态", kind: .readonly(value: "iCTRL 未在位"), value: "iCTRL 未在位"),
            SettingRow(label: "确认方式",
                       kind: .segment(key: "phoneConfirm",
                                      options: ["每次都问", "本任务免确认", "始终免确认"], pick: 0),
                       value: "每次都问"),
            SettingRow(label: "应用名单", kind: .sub(go: "applist"), value: "0 个"),
            SettingRow(label: "全部记录", kind: .sub(go: "phoneLog"), value: "按时间")
        ]),
        SettingGroup(rows: [
            SettingRow(label: "免打扰", kind: .toggle(key: "phoneDND", on: false), value: "关")
        ])
    ])

    static let applistPage = SettingPage(title: "应用名单", groups: [
        SettingGroup(rows: [SettingRow(label: "还没有规则", kind: .readonly(value: ""), value: "")])
    ])

    static let phoneLogPage = SettingPage(title: "全部记录", groups: [
        SettingGroup(rows: [SettingRow(label: "还没有记录", kind: .readonly(value: ""), value: "")])
    ])

    static let browserPage = SettingPage(title: "内置浏览器", groups: [
        SettingGroup(rows: [
            SettingRow(label: "总开关", kind: .toggle(key: "browserOn", on: false), value: "关"),
            SettingRow(label: "打开方式",
                       kind: .segment(key: "browserOpen", options: ["应用内", "系统浏览器"], pick: 0),
                       value: "应用内")
        ]),
        SettingGroup(rows: [SettingRow(label: "清理数据", kind: .danger, value: "")])
    ])

    // MARK: 角色（真页由 CharacterSettingsPage 渲染，这里只留标题）

    static let characterPage = SettingPage(title: "角色", groups: [])

    static let tapActionPage = SettingPage(title: "点击角色", groups: [
        SettingGroup(rows: [
            SettingRow(label: "无反应", kind: .sub(go: nil), value: ""),
            SettingRow(label: "轻微动作", kind: .sub(go: nil), value: "当前"),
            SettingRow(label: "完整动作", kind: .sub(go: nil), value: ""),
            SettingRow(label: "播放语音", kind: .sub(go: nil), value: "")
        ])
    ])

    static let moodMapPage = SettingPage(title: "状态表情映射", groups: [
        SettingGroup(rows: [
            SettingRow(label: "空闲", kind: .sub(go: nil), value: "默认"),
            SettingRow(label: "正在想", kind: .sub(go: nil), value: "圈圈眼"),
            SettingRow(label: "写着呢", kind: .sub(go: nil), value: "屑屑眼"),
            SettingRow(label: "办好了", kind: .sub(go: nil), value: "＞＜"),
            SettingRow(label: "没弄成", kind: .sub(go: nil), value: "流泪"),
            SettingRow(label: "来消息了", kind: .sub(go: nil), value: "＞＜"),
            SettingRow(label: "睡着了", kind: .sub(go: nil), value: "闭眼")
        ])
    ])

    static let live2dListPage = SettingPage(title: "已装模型", groups: [
        SettingGroup(rows: [
            SettingRow(label: "大鱼", kind: .sub(go: nil), value: "使用中 · 立绘"),
            SettingRow(label: "小鱼", kind: .sub(go: nil), value: "Q 版 · 8 个动作")
        ])
    ])

    static let live2dAddPage = SettingPage(title: "添加模型", groups: [
        SettingGroup(rows: [
            SettingRow(label: "名字", kind: .input(key: "l2dName", value: "未填写"), value: "未填写"),
            SettingRow(label: "模型文件", kind: .action(cta: "选择", go: nil), value: "选择 .model3.json"),
            SettingRow(label: "素材目录", kind: .action(cta: "选择", go: nil), value: "选择文件夹"),
            SettingRow(label: "称呼", kind: .input(key: "l2dCall", value: "主人"), value: "主人"),
            SettingRow(label: "圆脸取景", kind: .input(key: "l2dFace", value: "0.30 / 3.4"), value: "0.30 / 3.4"),
            SettingRow(label: "导入", kind: .action(cta: "导入", go: nil), value: "")
        ]),
        SettingGroup(rows: [
            SettingRow(label: "删除该模型", kind: .danger, value: "")
        ])
    ])

    static let partsPage = SettingPage(title: "隐藏部件", groups: [
        SettingGroup(rows: [
            SettingRow(label: "Part10 鼻子", kind: .toggle(key: "part10", on: true), value: "隐藏"),
            SettingRow(label: "Part46 鼻子", kind: .toggle(key: "part46", on: true), value: "隐藏"),
            SettingRow(label: "尾巴", kind: .toggle(key: "partTail", on: false), value: "显示"),
            SettingRow(label: "裙摆", kind: .toggle(key: "partSkirt", on: false), value: "显示")
        ])
    ])

    // MARK: 外观

    static let themePage = SettingPage(title: "主题", groups: [
        SettingGroup(rows: [
            SettingRow(label: "明暗",
                       kind: .segment(key: "themeMode", options: ["浅色", "深色", "跟随系统"], pick: 2),
                       value: "跟随系统"),
            SettingRow(label: "主色", kind: .sub(go: "color"), value: "海蓝"),
            SettingRow(label: "玻璃模糊", kind: .toggle(key: "glassOn", on: true), value: "开"),
            SettingRow(label: "界面动效", kind: .toggle(key: "animOn", on: true), value: "开")
        ])
    ])

    static let colorPage = SettingPage(title: "主色", groups: [
        SettingGroup(rows: [
            SettingRow(label: "海蓝", kind: .sub(go: nil), value: "当前"),
            SettingRow(label: "雾紫", kind: .sub(go: nil), value: ""),
            SettingRow(label: "苔绿", kind: .sub(go: nil), value: ""),
            SettingRow(label: "暖橙", kind: .sub(go: nil), value: ""),
            SettingRow(label: "墨黑", kind: .sub(go: nil), value: ""),
            SettingRow(label: "自定义", kind: .input(key: "colorHex", value: "#2F7CF6"), value: "#2F7CF6")
        ])
    ])

    // MARK: 通用

    static let notifyPage = SettingPage(title: "通知", groups: [
        SettingGroup(rows: [
            SettingRow(label: "总开关", kind: .toggle(key: "notifyOn", on: true), value: "开"),
            SettingRow(label: "任务完成", kind: .toggle(key: "notifyDone", on: true), value: "开"),
            SettingRow(label: "任务失败", kind: .toggle(key: "notifyFail", on: true), value: "开"),
            SettingRow(label: "需要确认", kind: .toggle(key: "notifyAsk", on: true), value: "开"),
            SettingRow(label: "有新问题", kind: .toggle(key: "notifyQ", on: false), value: "关")
        ]),
        SettingGroup(rows: [
            SettingRow(label: "跳系统设置", kind: .action(cta: "打开", go: nil), value: "")
        ])
    ])

    static let ttsPage = SettingPage(title: "朗读", groups: [
        SettingGroup(rows: [
            SettingRow(label: "开关", kind: .toggle(key: "ttsOn", on: true), value: "开"),
            SettingRow(label: "引擎",
                       kind: .segment(key: "ttsEngine",
                                      options: ["离线（系统）", "在线（Edge）"], pick: 0),
                       value: "离线（系统）"),
            SettingRow(label: "音色", kind: .sub(go: "voice"), value: "中文女声"),
            SettingRow(label: "语速", kind: .input(key: "ttsRate", value: "1.0"), value: "1.0"),
            SettingRow(label: "口型联动", kind: .toggle(key: "ttsLip", on: true), value: "开")
        ])
    ])

    static let voicePage = SettingPage(title: "音色", groups: [
        SettingGroup(rows: [
            SettingRow(label: "中文女声", kind: .sub(go: nil), value: "当前"),
            SettingRow(label: "中文男声", kind: .sub(go: nil), value: ""),
            SettingRow(label: "温柔", kind: .sub(go: nil), value: ""),
            SettingRow(label: "清亮", kind: .sub(go: nil), value: "")
        ])
    ])

    static let sttPage = SettingPage(title: "语音输入", groups: [
        SettingGroup(rows: [
            SettingRow(label: "模式",
                       kind: .segment(key: "sttMode",
                                      options: ["自动", "系统识别", "引擎识别"], pick: 0),
                       value: "自动"),
            SettingRow(label: "语言", kind: .sub(go: "lang"), value: "中文"),
            SettingRow(label: "松手发送", kind: .toggle(key: "sttSend", on: true), value: "开")
        ])
    ])

    static let langPage = SettingPage(title: "语言", groups: [
        SettingGroup(rows: [
            SettingRow(label: "中文", kind: .sub(go: nil), value: "当前"),
            SettingRow(label: "English", kind: .sub(go: nil), value: ""),
            SettingRow(label: "日本語", kind: .sub(go: nil), value: "")
        ])
    ])

    static let bgPage = SettingPage(title: "后台运行", groups: [
        SettingGroup(rows: [
            SettingRow(label: "保活开关", kind: .toggle(key: "bgKeep", on: false), value: "关"),
            SettingRow(label: "预计耗电", kind: .readonly(value: "每小时 5~10%"), value: "每小时 5~10%"),
            SettingRow(label: "跳系统设置", kind: .action(cta: "打开", go: nil), value: "")
        ])
    ])

    static let enginePage = SettingPage(title: "引擎", groups: [
        SettingGroup(rows: [
            SettingRow(label: "状态", kind: .readonly(value: "● 运行中"), value: "● 运行中"),
            SettingRow(label: "启动", kind: .action(cta: "启动", go: nil), value: ""),
            SettingRow(label: "停止", kind: .action(cta: "停止", go: nil), value: ""),
            SettingRow(label: "重启", kind: .action(cta: "重启", go: nil), value: ""),
            SettingRow(label: "模式", kind: .segment(key: "engineMode",
                                                      options: ["本机", "远程"], pick: 0),
                       value: "本机"),
            SettingRow(label: "自动启动", kind: .toggle(key: "engineAuto", on: true), value: "开"),
            SettingRow(label: "安全模式启动", kind: .action(cta: "用", go: nil), value: ""),
            SettingRow(label: "诊断包", kind: .action(cta: "导出", go: nil), value: "")
        ]),
        SettingGroup(rows: [SettingRow(label: "重置运行环境", kind: .danger, value: "")])
    ])

    static let aboutPage = SettingPage(title: "关于", groups: [
        SettingGroup(rows: [
            SettingRow(label: "版本", kind: .readonly(value: "v0.1.0"), value: "v0.1.0"),
            SettingRow(label: "检查更新", kind: .action(cta: "检查", go: nil), value: ""),
            SettingRow(label: "自动检查更新", kind: .toggle(key: "autoUpdate", on: true), value: "开"),
            SettingRow(label: "开源许可", kind: .sub(go: "license"), value: "AGPL-3.0"),
            SettingRow(label: "模型署名", kind: .readonly(value: "上善无形 · ZipZipPipe · 氵六青"),
                       value: "上善无形 · ZipZipPipe · 氵六青"),
            SettingRow(label: "打赏", kind: .action(cta: "请她喝奶茶", go: nil), value: "")
        ])
    ])

    static let licensePage = SettingPage(title: "开源许可", groups: [
        SettingGroup(rows: [
            SettingRow(label: "dsh-go", kind: .readonly(value: "AGPL-3.0"), value: "AGPL-3.0"),
            SettingRow(label: "Live2D 模型", kind: .readonly(value: "CC BY-NC-SA 4.0"),
                       value: "CC BY-NC-SA 4.0"),
            SettingRow(label: "PIXI.js", kind: .readonly(value: "MIT"), value: "MIT"),
            SettingRow(label: "pixi-live2d-display", kind: .readonly(value: "MIT"), value: "MIT")
        ])
    ])

    // MARK: 索引

    static let pages: [String: SettingPage] = [
        "home": homePage,
        "model": modelPage,
        "channels": channelsPage,
        "channelDetail": channelDetailPage,
        "addChannel": addChannelPage,
        "usage": usagePage,
        "perm": permPage,
        "memory": memoryPage,
        "memoryList": memoryListPage,
        "plugins": pluginsPage,
        "market": marketPage,
        "search": searchPage,
        "phone": phonePage,
        "applist": applistPage,
        "phoneLog": phoneLogPage,
        "browser": browserPage,
        "character": characterPage,
        "tapAction": tapActionPage,
        "moodMap": moodMapPage,
        "live2dList": live2dListPage,
        "live2dAdd": live2dAddPage,
        "parts": partsPage,
        "theme": themePage,
        "color": colorPage,
        "notify": notifyPage,
        "tts": ttsPage,
        "voice": voicePage,
        "stt": sttPage,
        "lang": langPage,
        "bg": bgPage,
        "engine": enginePage,
        "about": aboutPage,
        "license": licensePage
    ]

    static func page(_ key: String) -> SettingPage {
        if let p = pages[key] { return p }
        return homePage
    }
}
