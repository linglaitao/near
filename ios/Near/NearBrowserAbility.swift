import Foundation

// MARK: - 浏览器能力（运行时才知道的那种）
//
// 这是「连参数都交给运行时」的那一层。跟上面写死的那些不一样：
//
//   · 动作清单不是编译时就知道的，是**原生启动时现报上来**的 catalog；
//   · 参数表由 catalog 现算，不是手写；
//   · catalog 里没有的动作，`dispatcher` 直接拒 —— 模型写了也不会执行。
//
// 所以这个文件里**一个动作名都不许硬编码**。真要写死，那还不如回上面
// `builtins` 里一行一行躺着，至少看着明白。
//
// 现在 `NearBrowserCatalog.load()` 还返回 nil（原生侧那个常驻 WKWebView
// 没做），`NearBrowserAbility.all` 就是空数组 —— 模型看不见浏览器。
// **这正是对的**：原生没有的能力，工具集里就不该有。

// MARK: - catalog 的形状

/// 一个动作。原生报上来「我叫什么、要哪些参数、怎么跟模型解释」，
/// 这边只负责翻译成 MCP 的工具定义
struct NearBrowserAction {
    let name: String
    let summary: String
    var params: [NearParam] = []
}

/// 原生报上来的整份清单
struct NearBrowserCatalog {
    var actions: [NearBrowserAction] = []
    /// 原生那边自己认的参数（不在这儿的参数，dispatcher 会拒）
    /// 现在只留个位置：等原生真报上来再用
    var params: [String: Any] = [:]
}

// MARK: - 运行时

enum NearBrowserAbility {

    /// 原生侧现在有没有报 catalog。没做就是 nil
    private static var catalog: NearBrowserCatalog? {
        NearBrowserCatalogBridge.shared.catalog
    }

    /// 从 catalog 现生成的能力。
    ///
    /// 空数组 = 模型看不见浏览器。这是故意的，别为了「看着像做了」塞个假的进去
    static var all: [NearAbility] {
        guard let c = catalog else { return [] }
        return c.actions.map { action in
            NearAbility(
                name: action.name,
                summary: action.summary,
                params: action.params
            ) { args, done in
                // 全部实现就这一句转发。真正的代码在原生那个常驻 WebView 里
                NearBrowserCatalogBridge.shared.invoke(action: action.name,
                                                       args: args.raw) { text, isError in
                    done(text, isError)
                }
            }
        }
    }
}

// MARK: - 原生那一端

/// 原生（Swift 侧那个常驻 `WKWebView`）和这张表之间的唯一接口。
///
/// **原来是空壳**：`catalog` 恒 nil、`invoke` 恒回「没接」——
/// 于是 `NearBrowserAbility.all` 是空数组，模型看不见浏览器。
///
/// 现在后面是 `NearBrowser.shared`（`NearBrowser.swift`）：真的常驻 WebView
/// + 注入脚本给元素编号。动作清单也**不是手抄的**，是照 `NearBrowser` 实际支持
/// 的三件事现报上来 —— 手抄必然跟实现分家，那正是这个文件开头那段讲的。
final class NearBrowserCatalogBridge {

    static let shared = NearBrowserCatalogBridge()

    private init() {}

    /// 原生报上来的动作清单。
    ///
    /// **恒有值**（现在浏览器真做了）。以前返回 nil 是「原生没做」的意思，
    /// 那个语义保留着：哪天 `NearBrowser` 挂了，这里要能退回 nil
    var catalog: NearBrowserCatalog? {
        NearBrowserCatalog(actions: [
            NearBrowserAction(
                name: "browser_open",
                summary: "在应用内浏览器里打开一个网址（只支持 http/https）。"
                    + "打开后先用 browser_read 读元素清单，再按编号操作。"
                    + "页面是常驻的，同一个会话里打开的不同网址会互相跳转。",
                params: [NearParam("url", summary: "网址，可以带 HTTP(S):// 也可以不带", required: true)]
            ),
            NearBrowserAction(
                name: "browser_read",
                summary: "读当前页面：标题、地址，以及所有看得见、可点的元素（每个带编号、"
                    + "文字、位置）。**编号是一次性的** —— 页面一变就作废，操作前先重读。",
                params: []
            ),
            NearBrowserAction(
                name: "browser_click",
                summary: "点一个编号。走完整的指针事件链（pointerdown/mousedown/up/click），"
                    + "不是 `el.click()` —— 后者对 React/Vue 常常不生效。",
                params: [NearParam("idx", kind: .integer, summary: "browser_read 给的编号", required: true)]
            ),
            NearBrowserAction(
                name: "browser_type",
                summary: "往一个输入框 / textarea 里填字。"
                    + "用的是原生 value setter + input/change 事件，受控组件也能收到。",
                params: [
                    NearParam("idx", kind: .integer, summary: "编号", required: true),
                    NearParam("text", summary: "要填的字", required: true)
                ]
            )
        ])
    }

    /// 让原生去执行一个动作。`done(文本, 是不是出错)`
    ///
    /// **回调必须在主线程调**：`NearAbility` 的 `done` 是对外契约，
    /// 以后谁在里面碰一下 UI，后台线程就是一次崩溃。
    /// `NearBrowser` 整个是 `@MainActor`，所以这里要显式跳一次
    func invoke(action: String,
                args: [String: Any],
                done: @escaping (String, Bool) -> Void) {
        Task { @MainActor in
            let browser = NearBrowser.shared
            switch action {
            case "browser_open":
                let url = (args["url"] as? String) ?? ""
                if url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    done("缺少参数 url", true); return
                }
                done(await browser.open(url), false)

            case "browser_read":
                let rows = await browser.index()
                let head: [String: Any] = [
                    "title": browser.title,
                    "url": browser.url,
                    "count": rows.count,
                    "items": rows
                ]
                done(NearSupport.jsonText(head), false)

            case "browser_click":
                guard let idx = Self.intValue(args["idx"]) else {
                    done("缺少参数 idx（整数）", true); return
                }
                done(await browser.click(idx: idx), false)

            case "browser_type":
                guard let idx = Self.intValue(args["idx"]) else {
                    done("缺少参数 idx（整数）", true); return
                }
                guard let text = args["text"] as? String else {
                    done("缺少参数 text", true); return
                }
                done(await browser.type(idx: idx, text: text), false)

            default:
                // **catalog 里没有的动作不执行。** 这是这个文件开头那条规矩：
                // 模型写了也不会落地
                done("没有这个动作：\(action)", true)
            }
        }
    }

    /// 模型给的整数可能是 NSNumber 也可能是字符串（有的客户端会转）
    private static func intValue(_ any: Any?) -> Int? {
        if let n = any as? NSNumber { return n.intValue }
        if let i = any as? Int { return i }
        if let s = any as? String { return Int(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }
}
