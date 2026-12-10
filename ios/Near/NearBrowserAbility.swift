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
/// 现在两边都还没接，所以 `catalog` 是 nil、`invoke` 直接回「没接」。
/// 接的时候只动这一个类：把真 WebView 塞进来，`catalog` 从它那儿取。
final class NearBrowserCatalogBridge {

    static let shared = NearBrowserCatalogBridge()

    private init() {}

    /// 原生报上来的动作清单。没加载好就是 nil
    var catalog: NearBrowserCatalog? { nil }

    /// 让原生去执行一个动作。`done(文本, 是不是出错)`
    func invoke(action: String,
                args: [String: Any],
                done: @escaping (String, Bool) -> Void) {
        done("浏览器还没接上（原生那个常驻 WebView 还没做），这个动作执行不了", true)
    }
}
