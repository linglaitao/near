import Foundation
import WebKit
import Combine
// `CGRect` 从 CoreGraphics 来。WebKit 会带进来，但**显式写一行更稳** ——
// 少这一行在某些 SDK 版本上是 `cannot find 'CGRect' in scope`
import CoreGraphics
// 小窗快照要用 `UIImage`（`takeSnapshot` 的回调类型）
import UIKit

// MARK: - 内置浏览器（真的那一个）
//
// 路线图 3.3。以前 `NearBrowserCatalogBridge` 是个空壳：
// `catalog` 恒 nil、`invoke` 恒回「还没接上」—— 于是模型看不见浏览器。
//
// 现在的做法：**一个常驻 WKWebView，加一段注入脚本**。
//
//   · 打开页面后往 DOM 里给每个可交互元素打上 `data-near-idx`（编号），
//     同时回报「编号 → 是什么」的清单，模型看着清单决定点哪个号
//   · 派事件走 `dispatchEvent`，不是 `el.click()` —— 后者对很多框架不生效
//     （React/Vue 靠事件冒泡，`click()` 有时绕过它们的合成事件）
//   · 动作做完**等等再重读**：框架改 DOM 是异步的，立刻读会读到旧结构
//
// **为什么要常驻**：每次工具调用重新开一个 WebView 就会丢登录态、
// 丢滚动位置、丢 SPA 的路由。一个进程级实例，模型看到的是同一个页面。
//
// **不在主线程做 DOM 操作**：`evaluateJavaScript` 的回调本来就在主线程，
// 但轮询「DOM 稳了没有」要 `Task.sleep`，别用 `Thread.sleep` 卡主线程。

/// **整个类不标 `@MainActor`。**
///
/// 试过标了：`WKNavigationDelegate` 是非隔离协议，`@MainActor` 类去实现它，
/// 在严格并发下是**编译错**（`main actor-isolated instance method cannot be
/// used to satisfy nonisolated protocol requirement`）。给那两个方法标
/// `nonisolated` 也行，但那样 `@Published` 每次都要显式跳主线程，更啰嗦。
///
/// `NearLocationProbe` 是同一个理由 —— 它也是 NSObject 子类 + 系统 delegate，
/// 整个类没有 `@MainActor`，可变状态用锁管。
///
/// 这里的约定：**`@Published` 只在主线程写**（下面每一处都 `onMain`）。
/// `WKWebView` 的调用也都在主线程（`NearAbility` 那边是 `Task { @MainActor in }` 进来的）。
extension Notification.Name {
    /// AI 打开了一个新页面（聊天页据此把全屏浏览器摊开）
    static let nearBrowserDidOpen = Notification.Name("near.browser.didOpen")
}

final class NearBrowser: NSObject, ObservableObject {

    static let shared = NearBrowser()

    /// 页面标题 / 地址（界面上显示用）
    @Published private(set) var title: String = ""
    @Published private(set) var url: String = ""
    /// 每成功打开一次页面就 +1。
    ///
    /// **给聊天页一个很小的"页面有了"信号**，让 AI 调 `browser_open` 之后
    /// 界面自己把浏览器摊开（主人原话：「内置浏览器要 ai 自己打开」）。
    /// 单独一个 Int 是为了别让 ChatView 观察 `thumbnail` —— 那个 2 秒写一次，
    /// 会把整张聊天页 body 拖下来重算
    @Published private(set) var pageOpenTick: Int = 0

    private var web: WKWebView?
    private let lock = NSLock()
    /// 聊天页右下角那个小窗用的页面快照（照鱼袋 `BrowserThumbnail`）
    @Published private(set) var thumbnail: UIImage?
    /// 正在拍快照（防连拍）
    private var shooting = false

    private override init() {
        super.init()
    }

    /// 拍一张页面快照（给聊天页的小窗）。
    ///
    /// **只在主线程、页面在窗口里才拍** —— 离屏 WebView 拍出来是空的。
    /// 拍不到就留着上一张（不清空，免得小窗闪）
    @MainActor
    func takeThumbnail() async {
        // **先保证在窗口里**：不在窗口的 WKWebView 拍出来是空图（见 attachIfDetached 注释）
        attachIfDetached()
        guard !shooting, let w = web, w.window != nil, w.url != nil else { return }
        shooting = true
        defer { shooting = false }
        let cfg = WKSnapshotConfiguration()
        cfg.snapshotWidth = NSNumber(value: 240)
        let img: UIImage? = await withCheckedContinuation { (c: CheckedContinuation<UIImage?, Never>) in
            w.takeSnapshot(with: cfg) { image, _ in c.resume(returning: image) }
        }
        if let img { thumbnail = img }
    }

    /// 有没有开着的页面（小窗据此决定显不显示）
    var hasPage: Bool { web != nil && !(url.isEmpty) }

    /// **当前那个 WebView。** 给 `NearBrowserWebView`（浏览器页里真显示网页）用
    /// —— 拿到的是同一个实例，不是另建一个（常驻、登录态、滚动位置都在这一个里）
    var currentWebView: WKWebView? { web }

    /// **把离屏的 WebView 挂进窗口最底层。**
    ///
    /// 主人报「内置浏览器看不到画面」时查出来的病根：`WKWebView` 从头到尾
    /// 没进过任何 window。WebKit 对不在窗口里的视图**不布局、不绘制** ——
    /// `takeSnapshot` 只能拿到空图（小窗就剩个地球图标），`innerWidth` 也只是
    /// 我们自己塞的那 390。
    ///
    /// 照鱼袋 `BrowserView.swift:156` 的 `attachIfDetached()`：
    /// 插到 keyWindow 的**最底层**（at: 0），被窗口内容盖住、用户看不见，
    /// 但 WebKit 会把它当正常页面来排版和画。
    ///
    /// **幂等**：已经在窗口里就什么都不做（BrowserPage 里由 Holder 接管时也是
    /// `web.window != nil`，不会被抢走）
    @MainActor
    func attachIfDetached() {
        guard let w = web, w.window == nil else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap(\.windows)
        guard let win = windows.first(where: \.isKeyWindow) ?? windows.first else { return }
        w.frame = win.bounds
        win.insertSubview(w, at: 0)
    }

    /// **小窗被主人关掉了。** 关掉之后不再显示（页面还在，浏览器那一页还能看）。
    /// 存 UserDefaults —— 重启 App 也记得他关过
    private static let previewOffKey = "near.browser.previewOff"

    var previewShown: Bool {
        !UserDefaults.standard.bool(forKey: Self.previewOffKey)
    }

    /// 主人点了小窗的 ✕
    func dismissPreview() {
        UserDefaults.standard.set(true, forKey: Self.previewOffKey)
        onMain { self.thumbnail = nil }
    }

    /// 在浏览器页里重新打开小窗（主人又要看了）
    func showPreview() {
        UserDefaults.standard.removeObject(forKey: Self.previewOffKey)
    }

    /// 主线程就跳过去，否则 async 过去
    private func onMain(_ body: @escaping () -> Void) {
        if Thread.isMainThread { body() } else { DispatchQueue.main.async(execute: body) }
    }

    // MARK: 取 WebView（惰性建一次，之后复用）

    /// **只能在主线程调。**
    ///
    /// `WKWebView` 本身主线程亲和，而且这里会写 `self.web` ——
    /// 更关键的是下面 `frame` 那个赋值：离屏 WebView 不给大小的话
    /// `innerWidth` 是 0，注入脚本里那道 `r.width <= 0` 会把**所有元素**
    /// 都跳过，模型看到空清单还以为页面没有可点的地方
    @MainActor
    func webView() -> WKWebView {
        if let web { return web }
        let cfg = WKWebViewConfiguration()
        // 允许 JS（默认允许，这里写出来是因为**下一行依赖它**）
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        // **注入脚本在文档一加载就跑**，不等到 `.finished` ——
        // SPA 是加载完再渲染的，等到 finished 时 DOM 还是空的
        let js = """
        (function () {
          if (window.__nearInjected) { return; }
          window.__nearInjected = true;

          var SEL = 'a,button,input,textarea,select,[role="button"],[onclick],' +
                    '[contenteditable="true"]';

          window.__nearIndex = function () {
            var out = [];
            var nodes = document.querySelectorAll(SEL);
            for (var i = 0; i < nodes.length; i++) {
              var el = nodes[i];
              var r = el.getBoundingClientRect();
              // 看不见的元素不编号：宽高为 0 的点不到，
              // 编进去只会让模型对着一个点不中的号瞎点
              if (r.width <= 0 || r.height <= 0) { continue; }
              if (r.bottom < 0 || r.top > innerHeight) { continue; }
              el.setAttribute('data-near-idx', String(out.length));
              out.push({
                idx: out.length,
                tag: el.tagName.toLowerCase(),
                type: el.getAttribute('type') || '',
                text: (el.innerText || el.value || el.getAttribute('aria-label') || '')
                        .trim().slice(0, 60),
                href: el.getAttribute('href') || '',
                x: Math.round(r.left + r.width / 2),
                y: Math.round(r.top + r.height / 2)
              });
            }
            return out;
          };

          window.__nearClick = function (idx) {
            var el = document.querySelector('[data-near-idx="' + idx + '"]');
            if (!el) { return { ok: false, why: 'no element with that index' }; }
            var r = el.getBoundingClientRect();
            var x = r.left + r.width / 2, y = r.top + r.height / 2;
            // **先让主人在页面上看见它在点哪儿**（指针挪过去 + 按一下）
            if (window.__nearPointer) { window.__nearPointer(x, y, true); }
            var opts = { bubbles: true, cancelable: true, clientX: x, clientY: y };
            try {
              // **走完整事件链。** 只调 `el.click()` 对 React/Vue 常常不生效
              el.dispatchEvent(new PointerEvent('pointerdown', opts));
              el.dispatchEvent(new MouseEvent('mousedown', opts));
              el.dispatchEvent(new PointerEvent('pointerup', opts));
              el.dispatchEvent(new MouseEvent('mouseup', opts));
              el.dispatchEvent(new MouseEvent('click', opts));
            } catch (e) {
              try { el.click(); } catch (e2) {
                return { ok: false, why: String(e2) };
              }
            }
            return { ok: true };
          };

          window.__nearType = function (idx, text) {
            var el = document.querySelector('[data-near-idx="' + idx + '"]');
            if (!el) { return { ok: false, why: 'no element with that index' }; }
            // 填字也把指针挪过去（不按）——
            // 「它在哪填的字」跟「它点的是哪儿」是同一个问题
            try {
                var tr = el.getBoundingClientRect();
                if (window.__nearPointer) {
                    window.__nearPointer(tr.left + tr.width / 2, tr.top + tr.height / 2, false);
                }
            } catch (e) {}
            try { el.focus(); } catch (e) {}
            // **赋值走原生 setter。** 直接 `el.value = x` 不会触发 React 的
            // 受控组件更新（它监听的是 value 的 setter），
            // 得用 prototype 上那个 setter，再补一个 input 事件
            var proto = el instanceof HTMLTextAreaElement
              ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
            var desc = Object.getOwnPropertyDescriptor(proto, 'value');
            if (desc && desc.set) { desc.set.call(el, text); }
            else { el.value = text; }
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
            return { ok: true };
          };

          // ---- 指针（AI 操控时主人能看见它在点哪儿）----
          //
          // 照鱼袋那套（page-agent 的 mask）：一层发光遮罩 + 一个会挪的指针。
          // 区别是这里只做指针本身 —— 轻、不挡页面，主人本来就随时可以自己点
          var ptr = null;
          window.__nearPointer = function (x, y, press) {
            if (!ptr) {
              ptr = document.createElement('div');
              ptr.setAttribute('data-page-agent-ignore', 'true');
              ptr.style.cssText = [
                'position:fixed', 'left:0', 'top:0', 'width:28px', 'height:28px',
                'border-radius:50%', 'pointer-events:none', 'z-index:2147483647',
                'background:rgba(20,24,29,.82)',
                'box-shadow:0 0 0 4px rgba(20,24,29,.16), 0 2px 10px rgba(0,0,0,.35)',
                'transition:transform .28s cubic-bezier(.22,1,.36,1), opacity .2s',
                'opacity:0', 'transform:translate(-14px,-14px)'
              ].join(';');
              (document.body || document.documentElement).appendChild(ptr);
            }
            // 圆心对准坐标（指针本身 28px，所以要减 14）
            ptr.style.left = (x - 14) + 'px';
            ptr.style.top = (y - 14) + 'px';
            ptr.style.opacity = '1';
            if (press) {
              ptr.style.transform = 'translate(0,0) scale(.72)';
              setTimeout(function () { ptr.style.transform = 'translate(0,0) scale(1)'; }, 160);
            } else {
              ptr.style.transform = 'translate(0,0) scale(1)';
            }
            clearTimeout(ptr.__nearHide);
            ptr.__nearHide = setTimeout(function () { ptr.style.opacity = '0'; }, 1600);
          };
        })();
        """
        cfg.userContentController.addUserScript(
            WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        )
        let w = WKWebView(frame: .zero, configuration: cfg)
        w.navigationDelegate = self
        // **uiDelegate 也得挂上** —— `target=_blank` 的链接由它决定怎么办。
        // 不挂的话 WebKit 直接丢掉这次打开（返回 nil）→ 点了没反应、URL 不变
        // （主人 2026-12-17：点 DeepSeek 官网的「Harness」「API 文档」链接没反应）
        w.uiDelegate = self
        //
        // **给非主窗口一个兜底大小。**
        // 离屏 WebView 的 `innerWidth` 是 0 的话，注入脚本里那道
        // `r.width <= 0` 会把**所有元素**都跳过 —— 模型看到空清单，
        // 还以为页面没有可点的地方。所以显式给一个视口
        w.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        web = w
        return w
    }

    // MARK: 打开

    /// 打开一个地址。回一句话（人话，给模型看）。**会等页面加载完**
    @MainActor
    func open(_ raw: String) async -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "地址是空的" }
        // 只认 http/https —— `file://` 能读本地文件，`javascript:` 能执任意脚本，
        // 这两个都不是「让模型看看这个网页」该走的路
        var s = text
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
            s = "https://" + s
        }
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return "只支持 http / https，这个地址没打开：\(text)"
        }
        let w = webView()
        // **加载前先挂进窗口**：不进窗口的 WebView 拿不到真实视口，
        // 页面里的 `innerWidth` 是 0，注入脚本会把所有元素跳过（模型看到空清单）
        attachIfDetached()
        let nav = w.load(URLRequest(url: u))
        _ = nav
        // 等加载完（或超时）。**不用轮询 isFinished** ——
        // `load()` 之后 `isLoading` 要下一帧才变 true，立刻判会误以为已完成
        let ok = await waitUntilLoaded(w, timeout: 20)
        if !ok {
            return "打开 \(u.absoluteString) 超时了（20 秒）。页面可能很重，或者网不通"
        }
        // **`load()` 之后 `title` / `url` 不一定马上有值** ——
        // `web.url` 是同步的，`title` 要等 `didFinish`。这里两个都读一遍，
        // 读不到就退回请求的地址
        let t = w.title ?? ""
        let now = w.url?.absoluteString ?? u.absoluteString
        // `open` 本身是 `@MainActor`，直接写就行
        title = t
        url = now
        // 通知聊天页：AI 开了页面，界面自己摊开（见 ChatView 的 onReceive）
        // 用通知而不是让 ChatView 观察本对象 —— 它还有 2 秒一次的 thumbnail，
        // 观察了会把整张聊天页 body 拖下来重算（之前已经栽过一次）
        pageOpenTick &+= 1
        NotificationCenter.default.post(name: .nearBrowserDidOpen, object: nil)
        return "打开了 \(t.isEmpty ? now : t)\n\(now)"
    }

    @MainActor
    private func waitUntilLoaded(_ w: WKWebView, timeout: Int) async -> Bool {
        for _ in 0..<(timeout * 4) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if !w.isLoading { return true }
        }
        return !w.isLoading
    }

    // MARK: 清理

    /// 清浏览器的 cookie / 缓存 / 当前页面。
    ///
    /// **这是「清理数据」那行该干的事。** 以前写「内置浏览器还没接上，没有可清的数据」——
    /// 现在真有数据了：登录态就存在 `WKWebsiteDataStore` 里，
    /// 不清的话主人以为删干净了，其实网站那边还记着他。
    ///
    /// 做完回一句话：清了什么、没清什么。**不假装清干净**
    @MainActor
    func clearData() async -> String {
        let types: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeCookies,
            WKWebsiteDataTypeLocalStorage,
            WKWebsiteDataTypeSessionStorage,
            WKWebsiteDataTypeIndexedDBDatabases,
            WKWebsiteDataTypeWebSQLDatabases,
            WKWebsiteDataTypeOfflineWebApplicationCache,
        ]
        let store = WKWebsiteDataStore.default()
        let records = await store.dataRecords(ofTypes: types)
        let before = records.count
        if before > 0 {
            await store.removeData(ofTypes: types, for: records)
        }
        // 当前页面也一起清 —— 不清的话屏幕上还是那个页面，
        // 看着像没清（虽然 cookie 已经删了）。
        // **这个函数本身标了 `@MainActor`**，直接赋值就行，不用绕 `onMain`
        web?.loadHTMLString("<html><body></body></html>", baseURL: nil)
        title = ""
        url = ""
        return "清了 \(before) 个站点的缓存和登录态（cookie / localStorage / IndexedDB）"
    }

    // MARK: 读清单

    /// 给页面元素编号，把清单交回去。
    ///
    /// **清单是一次性的**：DOM 一变编号就废了，所以每轮都要重编。
    /// 这也是为什么 `invoke` 里要复查 —— 模型拿着旧编号点，会点错元素
    @MainActor
    func index() async -> [[String: Any]] {
        // **没打开过页面就直接回空。**
        //
        // `webView()` 是惰性建实例 —— 在这里调它就等于「主人还没让模型开过页面，
        // 却先白建了一个 WKWebView」。那个实例要吃掉几十 MB，
        // 而且 `BrowserPage` 一进去就会调 `index()`（进页面自动读一次）。
        let w: WKWebView
        if let existing = web {
            w = existing
        } else {
            return []
        }
        let value: Any? = await withCheckedContinuation { cont in
            w.evaluateJavaScript("window.__nearIndex ? window.__nearIndex() : null") { v, _ in
                cont.resume(returning: v)
            }
        }
        return value as? [[String: Any]] ?? []
    }

    // MARK: 动作

    /// 点一个号。**点完不立刻读** —— 框架改 DOM 是异步的
    @MainActor
    func click(idx: Int) async -> String {
        // **没打开过页面就说「先 open」**，别为一次错误的调用白建一个 WebView。
        // 模型照着「点 3 号」直接来是常见情况 —— 那时候它还没 open
        guard let w = web else {
            return "还没打开任何页面。先用 browser_open 打开一个网址"
        }
        let value: Any? = await withCheckedContinuation { cont in
            w.evaluateJavaScript("window.__nearClick ? window.__nearClick(\(idx)) : null") { v, _ in
                cont.resume(returning: v)
            }
        }
        guard let d = value as? [String: Any] else {
            return "执行脚本失败（注入脚本没跑？先 open 一个页面）"
        }
        if (d["ok"] as? Bool) != true {
            return "点了 \(idx) 号但没找到元素 —— 页面可能变了，重新读一次清单"
        }
        // 等一拍再回报：点击多半会触发路由跳转 / 请求
        try? await Task.sleep(nanoseconds: 600_000_000)
        let t = w.title ?? ""
        let now = w.url?.absoluteString ?? ""
        onMain {
            if !t.isEmpty { self.title = t }
            if !now.isEmpty { self.url = now }
        }
        let label = t.isEmpty ? now : t
        return "点了 \(idx) 号。现在在：\(label)"
    }

    /// 往一个输入框里填字
    @MainActor
    func type(idx: Int, text: String) async -> String {
        // 同 `click`：没打开过页面就别白建 WebView
        guard let w = web else {
            return "还没打开任何页面。先用 browser_open 打开一个网址"
        }
        // 走 JSON 编码塞进去，别自己拼引号 —— 文本里有引号就会把脚本拼坏
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let arr = String(data: data, encoding: .utf8) else {
            return "文本编码失败"
        }
        // arr 形如 ["a\"b"]，去掉外面那层方括号就是 JSON 字符串字面量
        let literal = String(arr.dropFirst().dropLast())
        let value: Any? = await withCheckedContinuation { cont in
            w.evaluateJavaScript("window.__nearType ? window.__nearType(\(idx), \(literal)) : null") { v, _ in
                cont.resume(returning: v)
            }
        }
        guard let d = value as? [String: Any] else {
            return "执行脚本失败（注入脚本没跑？先 open 一个页面）"
        }
        if (d["ok"] as? Bool) != true {
            return "填 \(idx) 号失败：\(d["why"] as? String ?? "找不到元素")"
        }
        return "往 \(idx) 号填了 \(text.count) 个字"
    }
}

// MARK: - 导航回调

// **这个扩展里不写 `nonisolated`，因为整个类本来就不是 `@MainActor`。**
//
// 一开始我把类标成 `@MainActor`，那就必须给这两个 delegate 方法标
// `nonisolated` —— 否则严格并发下是编译错：
//   `main actor-isolated instance method ... cannot be used to satisfy
//    nonisolated protocol requirement`
// 现在类不标了（照 `NearLocationProbe` 那条路子：NSObject + 系统 delegate
// 不用 actor 隔离），这两个方法就是普通方法，反而干净。
//
// **`@Published` 的写入仍然只在主线程**：`WKWebView` 的 delegate 回调本来
// 就投递到主线程，这里再显式 `onMain` 一遍是防万一（成本几十微秒）
extension NearBrowser: WKNavigationDelegate {

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let t = webView.title ?? ""
        let now = webView.url?.absoluteString ?? ""
        onMain { self.title = t; self.url = now }
    }

    /// **只许 http/https 的导航。** 页面上一个 `tel:` / `mailto:` /
    /// 自定义 scheme 的链接会把 App 带走 —— 模型不该有那种能力。
    ///
    /// `decisionHandler` 是同步契约，不能扔进 `Task` 里再调 ——
    /// 那样 WebKit 会认为「你没响应」直接取消导航
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" || scheme == "about" {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }
}

// MARK: - 新窗口（`target=_blank`）与弹窗
//
// 2026-12-17 主人实测：点 DeepSeek 官网的「Harness」「API 文档」两个链接，
// 返回成功但 URL 和标题都不变 —— 那两个是 `target=_blank`。
// WKWebView 对 `target=_blank` 走 `WKUIDelegate.createWebViewWith`；
// **没设 uiDelegate（或实现返回 nil）时 WebKit 直接丢掉这次打开**。
// 于是「点了没反应」。
//
// 现在：把它当成普通导航，在当前这个 WebView 里打开（同一个页面、同一个
// 登录态、模型看得见）。返回 nil 告诉 WebKit「不用给我新窗口」。
extension NearBrowser: WKUIDelegate {

    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" {
            // **在当前 webView 里加载** —— 不另开一个（否则模型看不见、登录态也丢）
            webView.load(navigationAction.request)
        }
        return nil
    }

    /// JS `alert()`：没有这个 delegate 的话 WKWebView 会直接吞掉，
    /// 有的站点点了之后像是没反应（其实是 alert 挡着）
    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    /// JS `confirm()`：默认返回 false（页面里点确认对话框就别指望了）。
    /// 不实现会吞掉，实现空完成也算吞掉 —— 这里保持原样、不加默认弹窗，
    /// 免得模型调试时被系统弹窗卡住
    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        completionHandler(false)
    }
}
