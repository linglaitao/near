import Foundation
import WebKit

// NearBrowserCatalogBridge 声明打开、读取、点击和输入的参数，交给 NearBrowser.shared 执行。
// 变更动作时须同步更新 catalog 和 invoke，未登记的动作直接拒绝。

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
}

// MARK: - 运行时

enum NearBrowserAbility {

    /// 原生浏览器的能力清单。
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

/// 共享常驻 WKWebView 和注入脚本生成的元素编号。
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
    /// `NearBrowser` 的网页操作方法标有 `@MainActor`，所以这里要显式跳一次。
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
                let result = await browser.openResult(url)
                done(result.message, result.failed)

            case "browser_read":
                guard let page = browser.currentWebView else {
                    done("还没打开任何页面。先用 browser_open 打开一个网址", true)
                    return
                }
                let rows = await browser.index()
                guard !Task.isCancelled, browser.currentWebView === page else {
                    done("页面已关闭或已切换，请重新读取", true)
                    return
                }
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
                if let failure = await browser.click(idx: idx) {
                    done(failure, true)
                    return
                }
                let title = browser.currentWebView?.title ?? ""
                let address = browser.currentWebView?.url?.absoluteString ?? browser.url
                done("点了 \(idx) 号。现在在：\(title.isEmpty ? address : title)", false)

            case "browser_type":
                guard let idx = Self.intValue(args["idx"]) else {
                    done("缺少参数 idx（整数）", true); return
                }
                guard let text = args["text"] as? String else {
                    done("缺少参数 text", true); return
                }
                let failure = await browser.type(idx: idx, text: text)
                done(failure ?? "往 \(idx) 号填了 \(text.count) 个字", failure != nil)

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
