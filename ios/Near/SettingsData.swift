import SwiftUI

// MARK: - 设置数据结构（照 settings-data.js 原样搬过来）

enum RowKind {
    case sub(go: String?)
    case toggle(key: String, on: Bool)
    case segment(key: String, options: [String], pick: Int)
    /// **竖排单选。** `segment` 那个是横着挤一行的，只适合「小 / 标准 / 大 / 特大」
    /// 这种一两个字。四个中文长词（简洁 / 标准 / 详细 / 完全展开）横着排一行
    /// 是塞不下的 —— 会挤成一坨，就是主人截图里那个样子。
    /// 这个类型把标题和说明放上面，选项竖着一条一条列，右边打勾
    case radio(key: String, options: [String], pick: Int)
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

    /// 固定成「label → kind → desc → value」这一个顺序。
    ///
    /// 为什么要手写：memberwise init 的顺序是 `label, kind, value, desc`，
    /// 而实际调用里描述经常紧跟着 kind 写（`kind: .readonly(...), desc: "为什么只读"`），
    /// 按 memberwise 的顺序就得把 desc 挪到最后 —— 一挪就要动几十处调用。
    /// 这里把 desc 和 value 的顺序换过来，两种写法都能用（两个都有默认值）
    init(label: String,
         kind: RowKind,
         desc: String? = nil,
         value: String = "") {
        self.label = label
        self.kind = kind
        self.desc = desc
        self.value = value
    }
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
        // 名字和余额以前写的是「在呢 / ¥6.18」，两个都是编的。
        // 卡上的引擎那一行由 SettingsView 实时覆盖，这里只留兜底
        overview: OverviewCard(name: "Near", balance: "本机引擎 · 不记账",
                               engine: "本机 · 未启动", go: "engine"),
        groups: [
            // AI 这一组三行的值全部来自引擎（`liveValue` 那边填），这里只留空串。
            // 原来写的是「未接入」—— 那是编的，引擎里明明有值
            SettingGroup(title: "AI", rows: [
                SettingRow(label: "模型", kind: .sub(go: "model"), value: ""),
                SettingRow(label: "权限", kind: .sub(go: "perm"), value: ""),
                SettingRow(label: "记忆", kind: .sub(go: "memory"), value: "")
            ]),
            SettingGroup(title: "能力", rows: [
                SettingRow(label: "插件", kind: .sub(go: "plugins"), value: ""),
                SettingRow(label: "联网搜索", kind: .sub(go: "search"), value: ""),
                SettingRow(label: "系统权限", kind: .sub(go: "system"), value: ""),
                SettingRow(label: "AI 能用什么", kind: .sub(go: "tools"), value: ""),
                // **定时任务**（引擎 dsh-schedule）：列清单 / 新建 / 暂停 / 删
                SettingRow(label: "定时任务", kind: .sub(go: "schedule"), value: ""),
                // **沙盒读写：要单独一页，先把风险写清楚再让开**
                SettingRow(label: "读写别的 App 容器", kind: .sub(go: "sandbox"), value: ""),
                // **操控手机现在能用了**（配对页真的能换钥匙）——
                // 这行的值由 `liveValue` 按 `NearICTRLPairing.phase` 覆盖，
                // 这里只留空串，不再写「App 未实现」冒充
                SettingRow(label: "操控手机", kind: .sub(go: "phone"), value: ""),
                SettingRow(label: "内置浏览器", kind: .sub(go: "browser"), value: "")
            ]),
            // 新加的入口：22 个配置域照引擎 schema 自动渲染，一个字段都不写死
            SettingGroup(title: "引擎", rows: [
                SettingRow(label: "引擎设置", kind: .sub(go: "engineconfig"), value: ""),
                SettingRow(label: "引擎进程", kind: .sub(go: "engine"), value: "")
            ]),
            SettingGroup(title: "外观", rows: [
                SettingRow(label: "角色", kind: .sub(go: "character"), value: "大鱼 · 全屏"),
                SettingRow(label: "主题", kind: .sub(go: "theme"), value: "浅色 · 跟随系统"),
                // **字号这行不撒谎。**
                //
                // 全项目 464 处 `.font(.system(...))` 全部按**系统的 Dynamic Type**
                // 走 —— 想让 App 自己再缩放一档，只有两条路：
                //   ① 根节点设 `.dynamicTypeSize(...)` —— 会**覆盖系统的无障碍字号**，
                //      用户在系统里调大了字体，这里再压回去就是不尊重他
                //   ② 464 处逐个乘系数 —— 改漏一处就是一行字特别大
                // 两条都不该走。照实写「跟系统走」，让他去系统设置里调
                SettingRow(label: "字号", kind: .readonly(value: "跟系统走"),
                           desc: "全 App 跟系统的「文字大小」（设置 → 显示与亮度 → 文字大小）走。"
                               + "这里再压一档会盖掉你在系统里调的无障碍字号，所以不做",
                           value: "跟系统走"),
                SettingRow(label: "状态条", kind: .toggle(key: "statusBar", on: true), value: "开")
            ]),
            SettingGroup(title: "通用", rows: [
                SettingRow(label: "工作步骤", kind: .sub(go: "transcript"), value: ""),
                SettingRow(label: "通知", kind: .sub(go: "notify"), value: "已开启"),
                SettingRow(label: "朗读", kind: .sub(go: "tts"), value: "开 · 中文女声"),
                SettingRow(label: "语音输入", kind: .sub(go: "stt"), value: "自动"),
                SettingRow(label: "快捷指令会话", kind: .sub(go: "shortcut"),
                           desc: "Ask Near 快捷指令 / Siri 说的那句发到哪个会话；不选就是当前会话",
                           value: "当前会话"),
                SettingRow(label: "后台运行", kind: .sub(go: "bg"), value: "需设置"),
                SettingRow(label: "关于", kind: .sub(go: "about"), value: "v0.1.0")
            ])
        ]
    )

    // MARK: 模型

    // 这一页整页由 EngineModelPage 渲染（模型清单 + 切换 + 思考深度），
    // 里面的值全来自引擎：agent-default-model / llm-deepseek。
    // 原来这儿写死了「4 个模型」「64,000」「4,096」「思考深度=高」，四个全是编的
    static let modelPage = SettingPage(title: "模型", groups: [])

    /// **工作步骤展示。** 三组，标题和选项文案照 dsh 的 `settings.transcript.*`
    /// / `settings.collapse.*` / `settings.foldedReplies.*` 原样搬（见
    /// `dsh-client-ui-chat/lib/client.js` 里那份中文语言包）：
    ///
    ///   工作步骤展示      选择希望看到多少工具调用细节
    ///                    简洁 / 标准 / 详细 / 完全展开
    ///   工作步骤收起时机  选择何时自动收起工作步骤
    ///                    回答结束后 / 下次有新消息时
    ///   收起后显示的回复  工作步骤收起后，保留哪些助手回复
    ///                    全部回复 / 仅最终回答
    ///
    /// 这三样都是**本地偏好**（换个手机还该在），所以走 `AppStore.picks`，
    /// 不进引擎 —— 引擎那边没有对应设置项
    static let transcriptPage = SettingPage(title: "工作步骤", groups: [
        SettingGroup(title: "工作步骤展示", rows: [
            SettingRow(label: "详细程度",
                       kind: .radio(key: "transcript.level",
                                    options: TranscriptLevel.allCases.map(\.title),
                                    pick: TranscriptLevel.standard.rawValue),
                       desc: "选择希望看到多少工具调用细节")
        ]),
        SettingGroup(title: "工作步骤收起时机", rows: [
            SettingRow(label: "收起时机",
                       kind: .radio(key: "transcript.collapse",
                                    options: CollapseTiming.allCases.map(\.title),
                                    pick: CollapseTiming.completion.rawValue),
                       desc: "选择何时自动收起工作步骤")
        ]),
        SettingGroup(title: "收起后显示的回复", rows: [
            SettingRow(label: "保留哪些",
                       kind: .radio(key: "transcript.folded",
                                    options: FoldedReplies.allCases.map(\.title),
                                    pick: FoldedReplies.all.rawValue),
                       desc: "工作步骤收起后，保留哪些助手回复")
        ])
    ])

    static let channelsPage = SettingPage(title: "渠道", groups: [
        SettingGroup(rows: [
            SettingRow(label: "DeepSeek 官方", kind: .sub(go: "channelDetail"), value: ""),
            SettingRow(label: "第三方服务商", kind: .readonly(value: ""), value: ""),
            SettingRow(label: "添加渠道", kind: .readonly(value: ""), value: "")
        ])
    ])

    // Base URL / API Key 这两行由 SettingsView 实时读引擎，不写死。
    // 「协议 openai」原来也是写死的 —— 引擎侧根本没有协议这个概念
    static let channelDetailPage = SettingPage(title: "DeepSeek 官方", groups: [
        SettingGroup(rows: [
            SettingRow(label: "Base URL", kind: .readonly(value: ""), value: ""),
            SettingRow(label: "API Key", kind: .readonly(value: ""), value: ""),
            SettingRow(label: "Key 环境变量", kind: .readonly(value: ""), value: ""),
            SettingRow(label: "测试连接", kind: .readonly(value: ""), value: "")
        ]),
        SettingGroup(rows: [
            SettingRow(label: "删除渠道", kind: .readonly(value: "引擎不支持"), desc: "引擎里没有「渠道」这个对象，模型都挂在 llm-deepseek / llm-pi-ai 下", value: "引擎不支持")
        ])
    ])

    static let addChannelPage = SettingPage(title: "添加渠道", groups: [
        SettingGroup(rows: [
            SettingRow(label: "引擎不支持", kind: .readonly(value: "只能只读"),
                       desc: "第三方服务商在 llm-pi-ai.providers，结构太深，App 只做只读摘要 + 原始 JSON；要加去网页端",
                       value: "只能只读")
        ])
    ])

    /// **用量页：以前这里写「引擎不支持」，那是错的。**
    ///
    /// 引擎自带三个投影（`dsh-token-meter` 的 `usage-projection.js` 与
    /// `breakdown-projection.js`），`session/projections` 一次全回：
    ///   · `tokenUsage`       累计四桶（uncachedInput / output / cacheRead / cacheWrite）
    ///   · `contextBreakdown` 当前留存上下文按性质拆开（system / tools / message）
    ///   · `contextPressure`  窗口压力（pressure / projected / contextWindow）
    ///
    /// 页面上的值在 `SettingsView.usageRows` 里现填 —— 这里只留骨架，
    /// **不放任何写死的数字**（写死就是编，编出来的数比空着更糟）
    static let usagePage = SettingPage(title: "用量明细", groups: [
        SettingGroup(title: "这一轮累计", rows: [
            SettingRow(label: "输入", kind: .readonly(value: "读引擎"),
                       desc: "tokenUsage.totals.uncachedInputTokens —— 没走缓存的那部分",
                       value: "读引擎"),
            SettingRow(label: "输出", kind: .readonly(value: "读引擎"),
                       desc: "tokenUsage.totals.outputTokens",
                       value: "读引擎"),
            SettingRow(label: "命中缓存", kind: .readonly(value: "读引擎"),
                       desc: "tokenUsage.totals.cacheReadTokens，这部分最便宜",
                       value: "读引擎")
        ]),
        SettingGroup(title: "上下文占用", rows: [
            SettingRow(label: "系统提示", kind: .readonly(value: "读引擎"),
                       desc: "contextBreakdown.breakdown.systemTokens",
                       value: "读引擎"),
            SettingRow(label: "工具定义", kind: .readonly(value: "读引擎"),
                       desc: "contextBreakdown.breakdown.toolsTokens —— 工具越多这块越大",
                       value: "读引擎"),
            SettingRow(label: "对话正文", kind: .readonly(value: "读引擎"),
                       desc: "contextBreakdown.breakdown.messageTokens",
                       value: "读引擎"),
            SettingRow(label: "窗口", kind: .readonly(value: "读引擎"),
                       desc: "contextPressure.contextWindow，模型能吃多少",
                       value: "读引擎")
        ]),
        SettingGroup(rows: [
            SettingRow(label: "本机引擎不计费", kind: .readonly(value: "—"),
                       desc: "token 数是引擎报的，钱的事它不管", value: "—")
        ])
    ])

    // MARK: 权限 / 记忆

    // 权限只有一个真值：`permission.defaultPreset`（引擎侧是自由字符串，不是枚举）。
    // 原来这一页有「新对话默认」「当前对话」「自动执行命令」三段，全是本地假开关
    static let permPage = SettingPage(title: "权限", groups: [
        SettingGroup(title: "默认档位", rows: [
            SettingRow(label: "档位", kind: .sub(go: "permEdit"), value: ""),
            SettingRow(label: "写在", kind: .readonly(value: "permission.defaultPreset"), value: "permission.defaultPreset")
        ]),
        SettingGroup(rows: [
            SettingRow(label: "当前对话的档位", kind: .readonly(value: "引擎不支持"),
                                                          desc: "引擎没有「按会话改权限」的接口，只有默认档位",
                       value: "引擎不支持"),
            SettingRow(label: "自动执行命令", kind: .readonly(value: "引擎不支持"),
                                                        desc: "引擎那边靠审批弹窗放行，没有这个开关",
                       value: "引擎不支持")
        ])
    ])

    static let permEditPage = SettingPage(title: "默认档位", groups: [
        SettingGroup(rows: [
            SettingRow(label: "当前值", kind: .readonly(value: ""), value: ""),
            SettingRow(label: "改档位", kind: .action(cta: "改", go: nil), value: ""),
            SettingRow(label: "引擎校验", kind: .readonly(value: "自由字符串，写什么就是什么"),
                                                      desc: "permission.defaultPreset 在 schema 里是 string，没有枚举约束",
                       value: "自由字符串")
        ])
    ])

    /// **记忆：引擎真没有这一域。**
    ///
    /// 核实过：22 个 settings 域里没有 memory / persona 记忆库这种东西。
    /// `dsh-persona` 是**人格前缀**（往系统提示里插 prefix/suffix），
    /// 不是「记住主人说过什么」的库 —— 那是两件事，别混着说。
    ///
    /// 现在这条记忆由**会话日志**兜着：引擎会把整条对话写进
    /// `session-log-deepseek`，App 侧靠 `session/page` 翻历史。
    /// 所以这页不该摆一个空开关，要说清「记忆在哪」——
    /// 「长期记忆需要引擎加一个域，本地拼不出来」
    static let memoryPage = SettingPage(title: "记忆", groups: [
        SettingGroup(rows: [
            SettingRow(label: "记忆层", kind: .readonly(value: "引擎没有这一域"),
                       desc: "22 个 settings 域里没有「记忆库」。dsh-persona 是人格前缀"
                           + "（往系统提示插话），不是记住你说过什么 —— 两件事",
                       value: "引擎没有这一域"),
            SettingRow(label: "现在靠什么记", kind: .readonly(value: "会话日志"),
                       desc: "引擎把整条对话写进 session-log-deepseek，App 用 session/page 翻历史。"
                           + "所以换了会话就不记得上一个会话里说过的话 —— 这是引擎的边界，不是 App 漏做",
                       value: "会话日志")
        ])
    ])

    static let memoryListPage = SettingPage(title: "手帐", groups: [
        SettingGroup(rows: [
            SettingRow(label: "没有手帐", kind: .readonly(value: "引擎没有记忆域"),
                       desc: "跨会话的长期记忆要引擎先有那一层。App 这边没有本地副本 ——"
                           + "自己攒一份就是第二个真相源，跟引擎里的对不上时谁也说不清谁对",
                       value: "引擎没有记忆域")
        ])
    ])

    // MARK: 能力

    /// **插件页现在自己一个文件（`PluginPage`）。** 这个常量留着是因为
    /// 路由表里有 "plugins" 这个 key —— 它只在 `SettingsView.content`
    /// 的分支走不到时才被用到（比如老版本残留的 URL）
    ///
    /// 以前这里写「引擎不支持」，那是错的：`pluginManager/listPlugins`
    /// 一直在，能列清单、能启停；只有**安装/卸载**在 iOS 上真不行
    /// （装插件要 fork pnpm，引擎自己回 ERR_OHOS_PLUGIN_INSTALL_UNAVAILABLE）
    static let pluginsPage = SettingPage(title: "插件", groups: [
        SettingGroup(rows: [
            SettingRow(label: "MCP 服务", kind: .readonly(value: ""), value: ""),
            // 0.2.2-rc.1 的引擎里没有 `mcp-manager` 这个 settings 域，
            // MCP 客户端登记在 home 级 `cordis.patch.yml`（见 NearMCPPatch）
            SettingRow(label: "写在", kind: .readonly(value: "$DSH_HOME/cordis.patch.yml"), value: "$DSH_HOME/cordis.patch.yml")
        ])
    ])

    static let marketPage = SettingPage(title: "插件市场", groups: [
        SettingGroup(rows: [
            SettingRow(label: "引擎没有市场接口", kind: .readonly(value: "—"), value: "—")
        ])
    ])

    // 联网搜索这一页现在真读引擎：web-search-deepseek 的 7 个字段
    static let searchPage = SettingPage(title: "联网搜索", groups: [
        SettingGroup(title: "web-search-deepseek", rows: [
            SettingRow(label: "搜索模型", kind: .readonly(value: ""), value: ""),
            SettingRow(label: "服务地址", kind: .readonly(value: ""), value: ""),
            SettingRow(label: "接口版本", kind: .readonly(value: ""), value: ""),
            SettingRow(label: "Key 状态", kind: .readonly(value: ""), value: ""),
            SettingRow(label: "每次最多 token", kind: .readonly(value: ""), value: ""),
            SettingRow(label: "最多用几次", kind: .readonly(value: ""), value: "")
        ]),
        SettingGroup(rows: [
            SettingRow(label: "改这些", kind: .sub(go: "engineconfig"), value: "去引擎设置里改")
        ])
    ])

    /// **操控手机这页现在自己一个文件（`PhoneControlPage`）。**
    /// 这个常量只在 `SettingsView.content` 的分支走不到时兜底用。
    ///
    /// 以前这四行全是「App 未实现」—— 协议层（`NearICTRL.swift`）其实
    /// 早就写好了，缺的一直是「怎么把钥匙换回来」那一步：没有配对界面，
    /// 四个 `phone_*` 全是摆设。现在那页能真配对、真看状态
    static let phonePage = SettingPage(title: "操控手机", groups: [
        SettingGroup(rows: [
            SettingRow(label: "配对", kind: .readonly(value: "在这一页里"), value: "在这一页里"),
            SettingRow(label: "服务地址", kind: .readonly(value: ICTRLClient.defaultHost),
                       desc: "服务跟 App 跑在同一台手机上，所以是回环",
                       value: ICTRLClient.defaultHost)
        ])
    ])

    static let applistPage = SettingPage(title: "应用名单", groups: [
        SettingGroup(rows: [SettingRow(label: "还没有规则", kind: .readonly(value: ""), value: "")])
    ])

    static let phoneLogPage = SettingPage(title: "全部记录", groups: [
        SettingGroup(rows: [SettingRow(label: "还没有记录", kind: .readonly(value: ""), value: "")])
    ])

    /// **内置浏览器这页现在自己一个文件（`BrowserPage`）。**
    /// 这个常量只在 `SettingsView.content` 分支走不到时兜底。
    ///
    /// 以前两行都是「App 未实现」—— `NearBrowser` 现在真做了
    /// （常驻 WKWebView + 注入脚本编号）
    static let browserPage = SettingPage(title: "内置浏览器", groups: [
        SettingGroup(rows: [
            SettingRow(label: "当前页面", kind: .readonly(value: ""), value: ""),
            SettingRow(label: "只认 https / http", kind: .readonly(value: "是"),
                       desc: "file:// 能读本地文件、javascript: 能执行任意脚本，都不放行",
                       value: "是")
        ]),
        // **清理数据是真能清的**：cookie / localStorage / IndexedDB 一起删，
        // 当前页面也一起清空 —— 不清的话主人以为删干净了，网站那边还记着他
        SettingGroup(rows: [
            SettingRow(label: "清理数据", kind: .danger,
                       desc: "删掉所有站点的 cookie / 缓存 / localStorage（登录态会没，要重新登）",
                       value: "")
        ])
    ])

    /// 系统权限页。整页自绘（`SystemPermissionPage`），这儿只留标题 ——
    /// 内容是**实时**读系统授权状态的，走不了 SettingsData 那套静态行
    static let systemPage = SettingPage(title: "系统权限", groups: [])

    /// 工具清单页。整页自绘（`ToolListPage`），列出交给引擎的那张能力表
    static let toolsPage = SettingPage(title: "AI 能用什么", groups: [])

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

    /// **「添加模型」这页：不做，照实说。**
    ///
    /// 路线图「明确不做」里有一条「伙伴小屋 / **模型包导入**」——
    /// 理由是角色内建。所以这里原来那六行（名字 / 模型文件 / 素材目录 /
    /// 称呼 / 圆脸取景 / 导入）**一个都接不上**：选文件那个 action 点了弹
    /// 「还没接上」，输入框写进去也没人读。
    ///
    /// 现在不摆那些假控件了。写清为什么不做、要真加得动什么
    static let live2dAddPage = SettingPage(title: "添加模型", groups: [
        SettingGroup(rows: [
            SettingRow(label: "不做模型包导入", kind: .readonly(value: "角色内建"),
                       desc: "角色是随包内建的（`web/models/big` / `small`），"
                           + "不是从外部导入的。要支持导入得先做一整套："
                           + "文件选择器 → 校验 .model3.json → 素材目录拷贝 → 名字与取景保存 → 列表增删。"
                           + "这条路暂时不做",
                       value: "角色内建"),
            SettingRow(label: "换内置角色", kind: .sub(go: "character"),
                       desc: "现在能做的是在内置的两个之间换（外观 → 角色）", value: "去角色页")
        ])
    ])

    /// **这一页没有任何入口能进来。**
    ///
    /// 全仓没有一个 `sub(go: "parts")` 指向它 —— 它是早期做的，后来「隐藏部件」
    /// 那两行真能用的开关（`hideNose`）搬进了 `CharacterSettingsPage`（走
    /// `$store.role.hideNose`，真生效）。
    ///
    /// 原来的四个 toggle（`part10` / `part46` / `partTail` / `partSkirt`）
    /// **全仓没有一处读它们**。既然进不来、又是假的，整页删掉比留着干净 ——
    /// 留着只会让下一个接手的人以为这里能用
    static let partsPage = SettingPage(title: "隐藏部件", groups: [
        SettingGroup(rows: [
            SettingRow(label: "去角色页", kind: .sub(go: "character"),
                       desc: "鼻子的显隐在「外观 → 角色」里（真生效）。尾巴 / 裙摆模型不支持",
                       value: "去角色页")
        ])
    ])

    // MARK: 外观

    /// **主题这三行现在真生效。**
    ///
    /// 走 `AppStore.binding(toggle:)` → UserDefaults（`near.glassOn` / `near.animOn`），
    /// 读取点是 `GlassSurface.glassEnabled` 和 `Motion.animEnabled` ——
    /// 这两个是全项目模糊和动画的唯一入口，所以开关一改全部跟着变。
    ///
    /// 「明暗」那行暂时还是浅色固定（`RootView` 写死 `.light`）——
    /// 值上不撒谎，但选了不会变，所以标清楚
    static let themePage = SettingPage(title: "主题", groups: [
        SettingGroup(rows: [
            // **明暗这条不能摆成可选。**
            //
            // `RootView` 里是 `.preferredColorScheme(.light)` —— 整个 App 写死浅色，
            // 深色配色没做。摆三个点得动的选项，选了不会变，比不摆更糟
            SettingRow(label: "明暗", kind: .readonly(value: "浅色"),
                       desc: "现在只有浅色 —— 深色配色还没做。"
                           + "要做只能做两套 `Palette`（SwiftUI 的 `.preferredColorScheme(.dark)` 只换系统色，换不了这套自定义色值）",
                       value: "浅色"),
            SettingRow(label: "主色", kind: .sub(go: "color"), value: "近黑（定死）"),
            SettingRow(label: "玻璃模糊", kind: .toggle(key: "glassOn", on: true),
                       desc: "关掉省电：一屏四五块玻璃每块都在做模糊采样，弱机型上是笔真开销",
                       value: "开"),
            SettingRow(label: "界面动效", kind: .toggle(key: "animOn", on: true),
                       desc: "关掉后所有切换直接到位（跟系统「减弱动态效果」同一条路）",
                       value: "开")
        ])
    ])

    /// **主色：现在换不了，照实说。**
    ///
    /// 这台 App 的强调色是**编译期常量** `Palette.blue = 0x0E1218`（近黑），
    /// 全项目 40 多处引用同一个 `static let`。想做「可选主色」得把它改成
    /// 运行时可变的单例 + 让所有 `Palette.xxx` 走那个单例 + 加主题失效重绘 ——
    /// 那是一整套主题系统，不是这一夜能顺手带过的。
    ///
    /// 所以这一页**不摆五个点了没反应的色块**（以前就是那样，点了弹「还没接上」）。
    /// 写清现在是什么色、为什么改不了、要改得动什么
    static let colorPage = SettingPage(title: "主色", groups: [
        SettingGroup(rows: [
            SettingRow(label: "现在用的", kind: .readonly(value: "近黑 #0E1218"),
                       desc: "强调色是编译期常量（Palette.blue），40 多处引用同一个值。"
                           + "主人明令「不要蓝色，那种蓝有 ai 味」—— 所以是近黑",
                       value: "近黑 #0E1218"),
            SettingRow(label: "能不能换", kind: .readonly(value: "要加一套主题系统"),
                       desc: "换色得把常量改成运行时可变的单例、让 40 多处引用都走它、"
                           + "再加主题变更重绘。不是加个色块就能生效的事",
                       value: "要加一套主题系统")
        ])
    ])

    // MARK: 通用
    //
    // 这一段的开关原来全是死开关：点了只是往 AppStore.toggles 里塞一个值，
    // 通知/朗读/语音输入根本没有代码去读它。按「不许留死开关」的规矩，
    // 一律改成明确说清楚，不再给一个按下去什么都不发生的开关

    /// **通知这页现在是真的了。** 以前两行都写「App 未实现」——
    /// 但 `Notifier` 早就有了（授权 + 四类通知），缺的只是「让主人关掉某一类」。
    ///
    /// 四类的 key 跟 `NearNotifyPrefs` 那几个常量一一对应；
    /// 写进 UserDefaults 后 `Notifier` 发之前会读它
    static let notifyPage = SettingPage(title: "通知", groups: [
        SettingGroup(title: "四类通知", rows: [
            SettingRow(label: "总开关", kind: .toggle(key: "notify.master", on: true),
                       desc: "关掉就全静音 —— 只有 App 不在前台时才发", value: "开"),
            SettingRow(label: "任务完成", kind: .toggle(key: "notify.done", on: true),
                       desc: "她说完了一轮回复", value: "开"),
            SettingRow(label: "任务失败", kind: .toggle(key: "notify.fail", on: true),
                       desc: "这一轮没弄成，要说原因", value: "开"),
            SettingRow(label: "需要确认", kind: .toggle(key: "notify.approval", on: true),
                       desc: "审批卡：她要跑命令 / 改文件，卡住等你点头", value: "开"),
            SettingRow(label: "有新问题", kind: .toggle(key: "notify.question", on: true),
                       desc: "提问卡：她有个问题要问你", value: "开")
        ]),
        SettingGroup(rows: [
            SettingRow(label: "跳系统设置", kind: .action(cta: "去", go: nil),
                       desc: "通知权限没给时，从这儿跳过去")
        ])
    ])

    /// **朗读这页也是真的。** `NearSpeaker` 早就有了（`AVSpeechSynthesizer`），
    /// 缺的是「让主人调语速 / 关掉」—— 以前写「App 未实现」等于是把已经能用的
    /// 功能藏起来了。
    ///
    /// 开关和语速走 UserDefaults（App 偏好，不是引擎值），
    /// `NearSpeaker.say` 每次都现读 —— 改完下一句就生效
    static let ttsPage = SettingPage(title: "朗读", groups: [
        SettingGroup(title: "朗读", rows: [
            SettingRow(label: "朗读开关", kind: .toggle(key: "tts.enabled", on: true),
                       desc: "关掉后 speak 工具不说话（回一句「朗读关了」）", value: "开"),
            SettingRow(label: "语速", kind: .segment(key: "tts.rate",
                                                    options: ["慢", "标准", "快"], pick: 1),
                       desc: "AVSpeechUtterance 的 rate，不是秒数", value: "标准"),
            // 音色是真能选的：列表装不进静态行，走子页
            SettingRow(label: "音色", kind: .sub(go: "voice"), value: ""),
            SettingRow(label: "语音模型", kind: .sub(go: "voice"),
                       desc: "配了就走 OpenAI 兼容的 /audio/speech 语音模型（地址 / Key / 模型 / 音色）；空着用系统音色",
                       value: "")
        ]),
        SettingGroup(rows: [
            SettingRow(label: "口型联动", kind: .readonly(value: "已接"),
                       desc: "朗读时 Live2D 张嘴（NearSpeaker 的 delegate 推 dshNear.tts），后台朗读一样会动",
                       value: "已接")
        ])
    ])

    /// **音色页现在自己一个文件（`VoicePage`）。** 这个常量只在
    /// `SettingsView.content` 分支走不到时兜底 —— 列表装不进静态行
    static let voicePage = SettingPage(title: "音色", groups: [
        SettingGroup(rows: [
            SettingRow(label: "当前音色", kind: .readonly(value: ""),
                       desc: "系统里的中文音色全列出来，能试听、能选中", value: "")
        ])
    ])

    /// **语音输入：App 里真没有。**
    ///
    /// 核实过：全仓 grep `SFSpeechRecognizer` / `AVAudioRecorder` 零命中 ——
    /// 输入条现在是纯打字，没有麦克风按钮。所以这几行不该摆开关
    /// （摆了也不会有反应），要说清「没有」以及「做起来要什么」：
    ///
    ///   ① `NSSpeechRecognitionUsageDescription` + `NSMicrophoneUsageDescription`
    ///      —— Info.plist 里现在**没有**这两条，不声明就一调就崩
    ///   ② 授权是异步的（`SFSpeechRecognizer.requestAuthorization`）
    ///   ③ 实时识别要 `AVAudioEngine` 那条 tap 一路喂进去
    static let sttPage = SettingPage(title: "语音输入", groups: [
        SettingGroup(rows: [
            SettingRow(label: "语音输入", kind: .readonly(value: "已接"),
                       desc: "输入条右边的麦克风：点一下开听（中文，支持端上识别就端上），"
                           + "说完自动填进输入框并发出去。权限说明（语音识别 / 麦克风）已加进 Info.plist",
                       value: "已接"),
            SettingRow(label: "松手发送", kind: .readonly(value: "说完自动发"),
                       desc: "识别出完整一句（isFinal）就填字并发送；再点一下麦克风可随时收", value: "说完自动发")
        ])
    ])

    static let langPage = SettingPage(title: "语言", groups: [
        SettingGroup(rows: [
            SettingRow(label: "语音语言", kind: .readonly(value: "中文（zh-CN）"),
                       desc: "语音输入用中文识别", value: "中文（zh-CN）"),
            // 引擎那边确实有个 locale 域，但它管的是引擎自己输出什么语言，不是 App 界面
            SettingRow(label: "引擎语言", kind: .sub(go: "engineconfig"), value: "locale.preference")
        ])
    ])

    /// **后台运行这页说实话：没有「保活开关」，这是 iOS 的限制。**
    ///
    /// `BackgroundKeeper` 的注释原话：`beginBackgroundTask` 不是后台保活，
    /// 它只给 30 秒收尾窗口。想常驻只有音乐 / 定位 / 蓝牙那几条路，
    /// 这个 App 不该走。以前写「App 未实现」有误导 —— 好像以后会做；
    /// 事实是**这条路走不通**，页面该把这件事说清
    static let bgPage = SettingPage(title: "后台运行", groups: [
        SettingGroup(rows: [
            SettingRow(label: "后台保活", kind: .readonly(value: "24 小时常开"),
                       desc: "照鱼袋那套：Info.plist 的 audio 后台模式 + 后台循环播 1 秒静音 WAV，"
                           + "iOS 就不挂起进程 —— 切出去多久都不断。默认常开（near.bg.always），"
                           + "关掉就回到「有活才保」",
                       value: "24 小时常开"),
            SettingRow(label: "预计耗电", kind: .readonly(value: "常开那路会耗"),
                       desc: "静音循环音量 0，但音频会话一直占着，一晚大约一截电；"
                           + "嫌耗电就走「有活才保」", value: "常开那路会耗")
        ])
    ])

    /// **这个常量不会被渲染。**
    ///
    /// 引擎那页走 `EnginePage`（整页自绘：状态卡 / 进度卡 / 动作卡 / 详情卡 /
    /// 链路卡 / 未识别事件 / 自检），它**不读这个常量**。
    /// 以前这里摆着「启动 / 停止 / 重启 / 模式（本机·远程）/ 自动启动 /
    /// 安全模式启动 / 诊断包」七行和一张重置卡 —— 全是死条目，从来没人看见过，
    /// 其中「模式」「自动启动」还是没人读的假开关。
    ///
    /// 现在只留一句指路，真功能都在 `EnginePage`：启动 / 停止 / 重装运行时 /
    /// 打开引擎界面 / **导出诊断包**（`71cb9e3` 补的）
    static let enginePage = SettingPage(title: "引擎", groups: [
        SettingGroup(rows: [
            SettingRow(label: "这一页由 EnginePage 渲染", kind: .sub(go: "engine"),
                       desc: "状态 / 启停 / 重装 / 打开引擎界面 / 导出诊断包都在那一页",
                       value: "点进去")
        ])
    ])

    /// **关于页：能做的做，做不到的删掉，别摆死按钮。**
    ///
    /// 删掉的两行：
    ///   · 「检查更新」「自动检查更新」—— 仓库没有 release feed，
    ///     App 里也没有更新检查代码。摆一个点了只说「还没接上」的按钮
    ///     比不摆更糟：主人会以为自签的包能自己升级
    ///   · 「打赏」—— 没有收款通道，点了只会弹一句「还没接上」
    ///
    /// 留下的全是**能读到真值**的：版本（Bundle）、构建 commit（Info.plist，
    /// 打包时注入）、许可（仓库真用的 AGPL-3.0）、模型署名
    static let aboutPage = SettingPage(title: "关于", groups: [
        SettingGroup(rows: [
            SettingRow(label: "版本", kind: .readonly(value: "v0.1.0"), value: "v0.1.0"),
            SettingRow(label: "构建 commit", kind: .readonly(value: ""),
                       desc: "打包时注入的短 hash —— 「改了、装了、还是旧的」时先看这一行",
                       value: ""),
            SettingRow(label: "开源许可", kind: .sub(go: "license"), value: "AGPL-3.0"),
            SettingRow(label: "模型署名", kind: .readonly(value: "上善无形 · ZipZipPipe · 氵六青"),
                       value: "上善无形 · ZipZipPipe · 氵六青")
        ]),
        SettingGroup(rows: [
            // **这一行是真话，不是免责声明式的凑数**：
            // 自签的包没有更新通道，只能重新签一个装上去
            SettingRow(label: "怎么更新", kind: .readonly(value: "重新签一个装上"),
                       desc: "自签的包没有自动更新通道（没有 release feed，也没有 App Store）。"
                           + "新版本要重新签一个 ipa 覆盖安装 —— 覆盖不会清引擎设置",
                       value: "重新签一个装上")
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
        // 22 个配置域整页渲染（内容在 EngineSettingsPage 里按 schema 生成）
        "engineconfig": SettingPage(title: "引擎设置"),
        "channels": channelsPage,
        "channelDetail": channelDetailPage,
        "addChannel": addChannelPage,
        "usage": usagePage,
        "perm": permPage,
        "permEdit": permEditPage,
        "memory": memoryPage,
        "memoryList": memoryListPage,
        "plugins": pluginsPage,
        "market": marketPage,
        "search": searchPage,
        "phone": phonePage,
        "applist": applistPage,
        "phoneLog": phoneLogPage,
        "browser": browserPage,
        "system": systemPage,
        "tools": toolsPage,
        // 这一页的正文由 `SandboxPage` 自绘（开关 + 扫描结果装不进静态行），
        // 但 pages 里必须有一条占位 —— 不然 `page("sandbox")` 退回首页，
        // 点进去什么都没发生（自检会报「悬空」）
        "sandbox": SettingPage(title: "读写别的 App 容器", groups: []),
        // 定时任务页正文由 SchedulePage 自绘（清单 + 新建表单装不进静态行）
        "schedule": SettingPage(title: "定时任务", groups: []),
        "character": characterPage,
        "tapAction": tapActionPage,
        "moodMap": moodMapPage,
        "live2dList": live2dListPage,
        "live2dAdd": live2dAddPage,
        "parts": partsPage,
        "theme": themePage,
        "transcript": transcriptPage,
        "color": colorPage,
        "notify": notifyPage,
        "tts": ttsPage,
        "voice": voicePage,
        "stt": sttPage,
        "shortcut": SettingPage(title: "快捷指令会话", groups: []),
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
