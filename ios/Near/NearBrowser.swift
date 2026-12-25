import Foundation
import WebKit
import Combine
// `CGRect` 从 CoreGraphics 来。WebKit 会带进来，但**显式写一行更稳** ——
// 少这一行在某些 SDK 版本上是 `cannot find 'CGRect' in scope`
import CoreGraphics
// 小窗快照要用 `UIImage`（`takeSnapshot` 的回调类型）
import UIKit

struct BrowserPointerSample: Identifiable {
    let id = UUID()
    let point: CGPoint
    let pressed: Bool
    let time = Date()
}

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
    /// **给聊天页一个很小的"页面有了"信号**。
    @Published private(set) var pageOpenTick: Int = 0
    /// 当前站点是不是请求了电脑版（桌面 UA）。给浏览器页菜单显示用
    @Published private(set) var desktopMode: Bool = false
    /// **AI 正在操作浏览器**（鱼袋的 presence）。浏览器画面上据此显示提示条
    @Published private(set) var agentBusy: Bool = false
    /// 正在做哪件事：open / read / click / type
    @Published private(set) var agentAction: String? = nil

    @Published private(set) var pointerSample: BrowserPointerSample?

    @MainActor
    private func showPointer(_ result: [String: Any], pressed: Bool) {
        guard VisualTheme.isStudio, let x = result["px"] as? Double,
              let y = result["py"] as? Double, x.isFinite, y.isFinite else { return }
        let point = CGPoint(x: min(1, max(0, x)), y: min(1, max(0, y)))
        pointerSample = BrowserPointerSample(point: point, pressed: pressed)
    }

    private var web: WKWebView?
    private weak var parkingView: UIView?
    @Published var folded = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var backAvailable = false
    @Published private(set) var forwardAvailable = false
    private var observations: [NSKeyValueObservation] = []
    // 单个 WebView 会复用。只有本次 load 返回的导航对象可以确认这次打开的结果。
    private var pendingOpen: WKNavigation?
    private var openFinished = false
    private var openError: String?
    /// 聊天页右下角那个小窗用的页面快照（照鱼袋 `BrowserThumbnail`）
    @Published private(set) var thumbnail: UIImage?
    /// 上一张快照的灰度指纹 —— 画面没变就不赋值（详见 `takeThumbnail`）
    private var lastThumbFingerprint: [UInt8]?
    /// **小窗现在显不显示。** 存 UserDefaults，重启 App 也记得他关过；
    /// `@Published` 是为了点 ✕ / 在浏览器页重新打开时，观察它的视图立刻跟着变
    /// （以前是只读计算属性 —— 改 UserDefaults 不会发通知，界面得靠别的赋值顺带刷新）
    @Published private(set) var previewShown: Bool = !UserDefaults.standard.bool(forKey: NearBrowser.previewOffKey)
    /// 正在拍快照（防连拍）
    private var shooting = false
    /// 小窗在看着 → 开快照循环；不看了 → 停（照鱼袋 watchThumbnail）
    private var thumbWatchers = 0
    private var thumbTicker: Task<Void, Never>?

    private override init() {
        super.init()
    }

    // MARK: - 桌面版 / 移动版（照鱼袋的内容模式，按站点记住）

    private static let contentModesKey = "near.browser.contentModes"

    /// 站点名：`www.` / `m.` 之类的前缀去掉算同一家
    static func siteKey(_ raw: String) -> String? {
        guard let u = URL(string: raw), var host = u.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        for p in ["www.", "m.", "mobile.", "wap."] where host.hasPrefix(p) && host.split(separator: ".").count > 2 {
            host = String(host.dropFirst(p.count))
            break
        }
        return host
    }

    /// 这个站点要的版本：true = 电脑版，false = 移动版，nil = 没选过
    static func asksForDesktop(_ url: URL) -> Bool? {
        guard let site = siteKey(url.absoluteString) else { return nil }
        let modes = UserDefaults.standard.dictionary(forKey: contentModesKey) as? [String: Bool] ?? [:]
        if let d = modes[site] { return d }
        var labels = site.split(separator: ".").dropFirst()
        while labels.count >= 2 {
            if let d = modes[labels.joined(separator: ".")] { return d }
            labels.removeFirst()
        }
        return nil
    }

    static func setDesktop(_ desktop: Bool, for url: URL) {
        guard let site = siteKey(url.absoluteString) else { return }
        var modes = UserDefaults.standard.dictionary(forKey: contentModesKey) as? [String: Bool] ?? [:]
        modes[site] = desktop
        UserDefaults.standard.set(modes, forKey: contentModesKey)
    }

    /// Safari 在本机的版本号（`27.2`）—— UA 结尾要跟系统对得上
    private static let safariVersion: String = {
        let parts = UIDevice.current.systemVersion.split(separator: ".")
        return "\(parts.first ?? "0").\(parts.count > 1 ? parts[1] : "0")"
    }()

    /// 电脑版 UA：跟 Safari 的「请求桌面网站」一致
    static let safariDesktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/\(safariVersion) Safari/605.1.15"

    /// **电脑版在窄屏上的视口修正**（照鱼袋）：WebKit 的桌面版在手机上仍然按
    /// `width=device-width` 排版，桌面布局会从右边溢出。改成 `width=1024` 让
    /// 整页缩进屏幕，双指还能放大
    private static let desktopViewportScript = """
    (function () {
      try {
        if (!/Macintosh/.test(navigator.userAgent) || screen.width >= 1024) { return; }
        var content = 'width=1024';
        var fix = function () {
          var metas = document.querySelectorAll('meta[name="viewport" i]');
          if (metas.length === 0) {
            var m = document.createElement('meta');
            m.name = 'viewport'; m.content = content;
            (document.head || document.documentElement).appendChild(m);
          }
          for (var i = 0; i < metas.length; i++) {
            if (metas[i].content !== content) { metas[i].content = content; }
          }
        };
        fix();
        if (document.readyState === 'loading') {
          document.addEventListener('DOMContentLoaded', fix, { once: true });
        }
      } catch (e) {}
    })();
    """

    // MARK: - 快照循环（照鱼袋 watchThumbnail）

    /// 小窗出现 / 消失时调。避免 `.task` 跟着 body 重算反复重启（那就是闪的来源）
    func watchThumbnail(_ on: Bool) {
        onMain {
            self.thumbWatchers = max(0, self.thumbWatchers + (on ? 1 : -1))
            if self.thumbWatchers == 0 {
                self.thumbTicker?.cancel()
                self.thumbTicker = nil
                return
            }
            guard self.thumbTicker == nil else { return }
            self.thumbTicker = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.takeThumbnail()
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
        }
    }

    // MARK: - AI 操作提示（鱼袋的 presence）

    private var agentClearTask: Task<Void, Never>?
    private var actionID = 0

    /// AI 开始一个浏览器动作
    @MainActor
    private func beginAgent(_ action: String) -> Int {
        actionID &+= 1
        agentBusy = true
        agentAction = action
        agentClearTask?.cancel()
        agentClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 22_000_000_000)
            guard !Task.isCancelled else { return }
            self?.agentBusy = false
            self?.agentAction = nil
        }
        return actionID
    }

    /// AI 一次动作结束：留着提示一会儿（它多半还会接着读）
    @MainActor
    private func endAgent(_ id: Int) {
        guard id == actionID else { return }
        agentClearTask?.cancel()
        agentClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            self?.agentBusy = false
            self?.agentAction = nil
        }
    }

    /// 拍一张页面快照（给聊天页的小窗）。
    ///
    /// **只在主线程、页面在窗口里才拍** —— 离屏 WebView 拍出来是空的。
    /// 拍不到就留着上一张（不清空，免得小窗闪）
    @MainActor
    func takeThumbnail() async {
        // **先保证在窗口里**：不在窗口的 WKWebView 拍出来是空图（见 attachIfDetached 注释）
        attachIfDetached()
        guard !folded, !shooting, let w = web, w.window != nil, !w.isLoading, w.url != nil else { return }
        // 记下拍照时这一页的地址：回调回来要核对 —— 中间要是已经导航去别的页面，
        // 这张旧页的快照就不能糊到新页的小窗上（同一个 web，任务本身没被取消）
        let capturedURL = w.url
        shooting = true
        defer { shooting = false }
        let cfg = WKSnapshotConfiguration()
        cfg.snapshotWidth = NSNumber(value: 240)
        let img: UIImage? = await withCheckedContinuation { (c: CheckedContinuation<UIImage?, Never>) in
            w.takeSnapshot(with: cfg) { image, _ in c.resume(returning: image) }
        }
        // **任务被取消（小窗关了/切走）、预览关了、页面换了、或拿到的图没尺寸** → 一律不写回。
        // 之前取消了的任务回来还能把旧帧糊上去，就是「闪」的一条来路
        guard !Task.isCancelled, previewShown, web === w, w.url == capturedURL, let img,
              img.size.width > 0, img.size.height > 0 else { return }
        // **画面没变就不发。** 每 2 秒无条件给 `thumbnail` 赋一次值，SwiftUI 就跟着
        // 重画整块小窗 —— 静止网页上也像一闪一闪。用 32×32 灰度指纹比一下，
        // 一样就跳过（2 秒一次的小开销，换掉满帧重绘）
        let fp = Self.thumbnailFingerprint(img)
        if let fp, let low = fp.min(), let high = fp.max(), high - low < 3, thumbnail != nil { return }
        if fp != nil, fp == lastThumbFingerprint { return }
        lastThumbFingerprint = fp
        thumbnail = img
    }

    /// 32×32 灰度指纹：只用来判「新快照跟上一张看着一样不一样」。
    /// 拿不到 CGImage 就返回 nil（这时照旧赋值，不去猜）
    private static func thumbnailFingerprint(_ img: UIImage) -> [UInt8]? {
        guard let cg = img.cgImage else { return nil }
        let side = 32
        var buf = [UInt8](repeating: 0, count: side * side)
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: side, height: side,
                                      bitsPerComponent: 8, bytesPerRow: side,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return ok ? buf : nil
    }

    /// 有没有开着的页面（小窗据此决定显不显示）
    var hasPage: Bool { web != nil && !(url.isEmpty) }

    /// **当前那个 WebView。** 给 `NearBrowserWebView`（浏览器页里真显示网页）用
    /// —— 拿到的是同一个实例，不是另建一个（常驻、登录态、滚动位置都在这一个里）
    var currentWebView: WKWebView? { web }

    /// Update an already-open page as well as future navigations.
    /// The cursor position is supplied by the real click/type implementation.
    @MainActor
    func applyPointerTheme() {
        let enabled = VisualTheme.isStudio ? "true" : "false"
        web?.evaluateJavaScript("window.__nearRetroPointer = \(enabled);", completionHandler: nil)
    }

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
        let host = parkingView ?? UIView()
        host.frame = CGRect(x: -win.bounds.width - 8, y: 0, width: win.bounds.width, height: win.bounds.height)
        host.isUserInteractionEnabled = false
        host.accessibilityElementsHidden = true
        host.clipsToBounds = true
        if host.superview !== win { win.insertSubview(host, at: 0) }
        parkingView = host
        w.frame = host.bounds
        host.addSubview(w)
    }

    /// **小窗被主人关掉了。** 关掉之后不再显示（页面还在，浏览器那一页还能看）。
    /// 存 UserDefaults —— 重启 App 也记得他关过
    private static let previewOffKey = "near.browser.previewOff"

    /// 主人点了小窗的 ✕
    func dismissPreview() {
        UserDefaults.standard.set(true, forKey: Self.previewOffKey)
        onMain {
            self.folded = false
            self.previewShown = false
            self.thumbnail = nil
            self.lastThumbFingerprint = nil
        }
    }

    /// 在浏览器页里重新打开小窗（主人又要看了）
    func showPreview() {
        UserDefaults.standard.removeObject(forKey: Self.previewOffKey)
        onMain { self.previewShown = true }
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
            // 清掉上一轮的编号，否则滚出视口的旧元素会抢占新清单里相同的号。
            document.querySelectorAll('[data-near-idx]').forEach(function (el) {
              el.removeAttribute('data-near-idx');
            });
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

          // Snapshot the target before dispatch can replace the document.
          function targetPoint(x, y) {
            var v = window.visualViewport;
            var w = v && v.width || window.innerWidth;
            var h = v && v.height || window.innerHeight;
            return { ok: true, px: (x - (v ? v.offsetLeft : 0)) / w,
                     py: (y - (v ? v.offsetTop : 0)) / h };
          }
          window.__nearClick = function (idx, nativePointer) {
            var el = document.querySelector('[data-near-idx="' + idx + '"]');
            if (!el) { return { ok: false, why: 'no element with that index' }; }
            var r = el.getBoundingClientRect();
            var x = r.left + r.width / 2, y = r.top + r.height / 2;
            // **先让主人在页面上看见它在点哪儿**（指针挪过去 + 按一下）
            var hit = targetPoint(x, y);
            if (!nativePointer && window.__nearPointer) { window.__nearPointer(x, y, true); }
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
            return hit;
          };

          window.__nearType = function (idx, text, nativePointer) {
            var el = document.querySelector('[data-near-idx="' + idx + '"]');
            if (!el) { return { ok: false, why: 'no element with that index' }; }
            // 填字也把指针挪过去（不按）——
            // 「它在哪填的字」跟「它点的是哪儿」是同一个问题
            try { el.focus(); } catch (e) {}
            var hit = { ok: true };
            try {
                var tr = el.getBoundingClientRect();
                hit = targetPoint(tr.left + tr.width / 2, tr.top + tr.height / 2);
                if (!nativePointer && window.__nearPointer) {
                    window.__nearPointer(tr.left + tr.width / 2, tr.top + tr.height / 2, false);
                }
            } catch (e) {}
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
            return hit;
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
                'transition:transform .12s ease-out, opacity .2s',
                'opacity:0', 'transform:scale(1)'
              ].join(';');
              (document.body || document.documentElement).appendChild(ptr);
            }
            var retro = window.__nearRetroPointer === true;
            // Pixel arrow tip aligns with the actual target coordinate.
            ptr.style.borderRadius = retro ? '0' : '50%';
            ptr.style.width = retro ? '12px' : '28px';
            ptr.style.height = retro ? '16px' : '28px';
            // A dark stepped silhouette stays visible on white pages and keeps the hot spot at (0,0).
            ptr.style.background = retro ? '#403354' : 'rgba(20,24,29,.82)';
            ptr.style.clipPath = retro ? 'polygon(0 0,0 80%,10% 80%,10% 73%,20% 73%,20% 66%,30% 66%,30% 80%,40% 80%,40% 93%,50% 93%,50% 100%,70% 100%,70% 86%,60% 86%,60% 73%,50% 73%,50% 60%,90% 60%,90% 53%,80% 53%,80% 46%,70% 46%,70% 40%,60% 40%,60% 33%,50% 33%,50% 26%,40% 26%,40% 20%,30% 20%,30% 13%,20% 13%,20% 6%,10% 6%,10% 0)' : 'none';
            if (!ptr.firstChild) {
              var face = document.createElement('div');
              face.style.cssText = 'position:absolute;inset:2px 3px 2px 1px;pointer-events:none';
              ptr.appendChild(face);
            }
            ptr.firstChild.style.display = retro ? 'block' : 'none';
            ptr.firstChild.style.clipPath = ptr.style.clipPath;
            ptr.firstChild.style.background = press ? '#f5c7dc' : '#fffcf9';
            ptr.style.boxShadow = retro ? 'none' : '0 0 0 4px rgba(20,24,29,.16), 0 2px 10px rgba(0,0,0,.35)';
            ptr.style.transformOrigin = retro ? '0 0' : '50% 50%';
            if (ptr.style.opacity === '1' && !press) {
              ptr.style.transition = 'left .18s ease-out, top .18s ease-out, transform .12s, opacity .2s';
            } else {
              ptr.style.transition = 'transform .12s, opacity .2s';
            }
            ptr.style.left = (retro ? x : x - 14) + 'px';
            ptr.style.top = (retro ? y : y - 14) + 'px';
            ptr.style.opacity = '1';
            clearTimeout(ptr.__nearRelease);
            if (press) {
              ptr.style.transform = 'translate(0,0) scale(.72)';
              ptr.__nearRelease = setTimeout(function () {
                ptr.style.transform = 'translate(0,0) scale(1)';
                if (ptr.firstChild) ptr.firstChild.style.background = '#fffcf9';
              }, 160);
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
        let pointerTheme = "window.__nearRetroPointer = \(VisualTheme.isStudio ? "true" : "false");"
        cfg.userContentController.addUserScript(
            WKUserScript(source: pointerTheme, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        )
        // **桌面视口修正**（只在桌面 UA + 窄屏时生效，脚本自己判断）。
        // 2026-12-19：这条原来写在 `WKWebView(...)` 之后 —— WKWebView 创建时
        // 就把 configuration 抄了一份，之后再 addUserScript 不会生效。
        // 必须挪到创建之前
        cfg.userContentController.addUserScript(
            WKUserScript(source: Self.desktopViewportScript, injectionTime: .atDocumentStart,
                         forMainFrameOnly: true)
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
        w.allowsBackForwardNavigationGestures = true
        observations = [
            w.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                self?.onMain { self?.progress = view.estimatedProgress }
            },
            w.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                self?.onMain { self?.backAvailable = view.canGoBack }
            },
            w.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                self?.onMain { self?.forwardAvailable = view.canGoForward }
            },
            w.observe(\.url, options: [.new]) { [weak self] view, _ in
                guard let value = view.url?.absoluteString, !value.isEmpty else { return }
                self?.onMain { self?.url = value }
            }
        ]
        return w
    }

    // MARK: 打开

    /// 打开一个地址。回一句话（人话，给模型看）。**会等页面加载完**
    @MainActor
    func open(_ raw: String) async -> String {
        let result = await openResult(raw)
        return result.message
    }

    typealias ActionResult = (message: String, failed: Bool)

    @MainActor
    func openResult(_ raw: String) async -> ActionResult {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return ("地址是空的", true) }
        // 只认 http/https —— `file://` 能读本地文件，`javascript:` 能执任意脚本，
        // 这两个都不是「让模型看看这个网页」该走的路
        var s = text
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
            s = "https://" + s
        }
        guard let u = URL(string: s), u.host?.isEmpty == false, let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return ("只支持 http / https，这个地址没打开：\(text)", true)
        }
        guard !Task.isCancelled else { return ("打开页面已取消", true) }
        let action = beginAgent("open")
        defer { endAgent(action) }
        let w = webView()
        // **加载前先挂进窗口**：不进窗口的 WebView 拿不到真实视口，
        // 页面里的 `innerWidth` 是 0，注入脚本会把所有元素跳过（模型看到空清单）
        attachIfDetached()
        // **按站点的内容模式设 UA / preferredContentMode**（照鱼袋）：
        // 主人选过电脑版就发桌面 UA，没选过按移动版
        let wantsDesktop = Self.asksForDesktop(u) ?? false
        w.customUserAgent = wantsDesktop ? Self.safariDesktopUserAgent : nil
        desktopMode = wantsDesktop
        guard let nav = w.load(URLRequest(url: u)) else { return ("无法开始加载页面", true) }
        pendingOpen = nav
        openFinished = false
        openError = nil
        defer { if pendingOpen === nav { pendingOpen = nil } }
        // 失败和取消也会让 isLoading 变为 false，只有 didFinish 才算成功。
        for _ in 0..<80 {
            if pendingOpen !== nav || openFinished || openError != nil { break }
            do { try await Task.sleep(nanoseconds: 250_000_000) }
            catch { return ("打开页面已取消", true) }
        }
        guard !Task.isCancelled, web === w, pendingOpen === nav else {
            return ("页面已关闭或已切换", true)
        }
        if let openError { return ("页面加载失败：" + openError, true) }
        guard openFinished else {
            return ("打开 \(u.absoluteString) 超时了（20 秒）。页面可能很重，或者网不通", true)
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
        return ("打开了 \(t.isEmpty ? now : t)\n\(now)", false)
    }

    @MainActor
    private func waitUntilLoaded(_ w: WKWebView, timeout: Int) async -> Bool {
        for _ in 0..<(timeout * 4) {
            do { try await Task.sleep(nanoseconds: 250_000_000) }
            catch { return false }
            guard web === w else { return false }
            if !w.isLoading { return true }
        }
        return !w.isLoading
    }

    // MARK: 清理

    /// 关闭当前网页，保留站点数据和登录状态。
    @MainActor
    func closePage() {
        pendingOpen = nil
        actionID &+= 1
        agentClearTask?.cancel()
        agentClearTask = nil
        agentBusy = false
        agentAction = nil
        pointerSample = nil
        desktopMode = false
        observations.removeAll()
        web?.stopLoading()
        web?.navigationDelegate = nil
        web?.uiDelegate = nil
        web?.removeFromSuperview()
        web = nil
        parkingView?.removeFromSuperview()
        title = ""
        url = ""
        thumbnail = nil
        lastThumbFingerprint = nil
        progress = 0
        backAvailable = false
        forwardAvailable = false
        folded = false
    }

    /// 清除浏览器的站点数据并关闭页面。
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
        closePage()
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
        let action = beginAgent("read")
        defer { endAgent(action) }
        let value: Any? = await withCheckedContinuation { cont in
            w.evaluateJavaScript("window.__nearIndex ? window.__nearIndex() : null") { v, _ in
                cont.resume(returning: v)
            }
        }
        guard !Task.isCancelled, web === w else { return [] }
        return value as? [[String: Any]] ?? []
    }

    // MARK: 动作

    /// 点一个号。返回错误原因，nil 表示成功。框架改 DOM 是异步的，点完等一拍再读。
    @MainActor
    func click(idx: Int) async -> String? {
        // **没打开过页面就说「先 open」**，别为一次错误的调用白建一个 WebView。
        // 模型照着「点 3 号」直接来是常见情况 —— 那时候它还没 open
        guard let w = web else {
            return "还没打开任何页面。先用 browser_open 打开一个网址"
        }
        guard !Task.isCancelled else { return "点击已取消" }
        let action = beginAgent("click")
        defer { endAgent(action) }
        let value: Any? = await withCheckedContinuation { cont in
            w.evaluateJavaScript("window.__nearClick ? window.__nearClick(\(idx), \(VisualTheme.isStudio)) : null") { v, _ in
                cont.resume(returning: v)
            }
        }
        guard !Task.isCancelled, web === w else { return "页面已关闭或操作已取消" }
        guard let d = value as? [String: Any] else {
            return "执行脚本失败（注入脚本没跑？先 open 一个页面）"
        }
        if (d["ok"] as? Bool) != true {
            return "点了 \(idx) 号但没找到元素 —— 页面可能变了，重新读一次清单"
        }
        showPointer(d, pressed: true)
        // 等一拍再回报：点击多半会触发路由跳转 / 请求
        do { try await Task.sleep(nanoseconds: 600_000_000) }
        catch { return "点击后等待已取消" }
        guard web === w else { return "点击后页面已关闭" }
        return nil
    }

    /// 往一个输入框里填字。返回错误原因，nil 表示成功。
    @MainActor
    func type(idx: Int, text: String) async -> String? {
        // 同 `click`：没打开过页面就别白建 WebView
        guard let w = web else {
            return "还没打开任何页面。先用 browser_open 打开一个网址"
        }
        guard !Task.isCancelled else { return "输入已取消" }
        let action = beginAgent("type")
        defer { endAgent(action) }
        // 走 JSON 编码塞进去，别自己拼引号 —— 文本里有引号就会把脚本拼坏
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let arr = String(data: data, encoding: .utf8) else {
            return "文本编码失败"
        }
        // arr 形如 ["a\"b"]，去掉外面那层方括号就是 JSON 字符串字面量
        let literal = String(arr.dropFirst().dropLast())
        let value: Any? = await withCheckedContinuation { cont in
            w.evaluateJavaScript("window.__nearType ? window.__nearType(\(idx), \(literal), \(VisualTheme.isStudio)) : null") { v, _ in
                cont.resume(returning: v)
            }
        }
        guard !Task.isCancelled, web === w else { return "页面已关闭或操作已取消" }
        guard let d = value as? [String: Any] else {
            return "执行脚本失败（注入脚本没跑？先 open 一个页面）"
        }
        if (d["ok"] as? Bool) != true {
            return "填 \(idx) 号失败：\(d["why"] as? String ?? "找不到元素")"
        }
        showPointer(d, pressed: false)
        return nil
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

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard web === webView else { return }
        if navigation !== pendingOpen { pendingOpen = nil }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard web === webView, navigation === pendingOpen else { return }
        openError = error.localizedDescription
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard web === webView, navigation === pendingOpen else { return }
        openError = error.localizedDescription
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        Task { @MainActor in self.applyPointerTheme() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard web === webView else { return }
        if navigation === pendingOpen { openFinished = true }
        let t = webView.title ?? ""
        let now = webView.url?.absoluteString ?? ""
        var d = false
        if let u = webView.url { d = Self.asksForDesktop(u) ?? false }
        onMain { self.title = t; self.url = now; self.desktopMode = d }
        Task { @MainActor in self.applyPointerTheme() }
    }

    /// **每个导航按站点的内容模式设 UA / preferredContentMode**（照鱼袋
    /// `decidePolicyFor navigationAction: preferences:`）。
    /// 只有主框架才动；子框架跟随页面
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences,
                 decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        if navigationAction.targetFrame?.isMainFrame ?? true,
           let u = navigationAction.request.url, u.scheme == "http" || u.scheme == "https" {
            let desktop = Self.asksForDesktop(u) ?? false
            preferences.preferredContentMode = desktop ? .desktop : .mobile
            webView.customUserAgent = desktop ? Self.safariDesktopUserAgent : nil
            onMain { if self.desktopMode != desktop { self.desktopMode = desktop } }
        }
        // 有 preferences 的回调优先，必须在这里也经过同一条导航规则。
        decideNavigationPolicy(for: navigationAction) { policy in
            let download = policy == .allow && navigationAction.shouldPerformDownload
            decisionHandler(download ? .download : policy, preferences)
        }
    }

    /// **主人从菜单切换 电脑版 / 移动版**。记到站点上并重载当前页
    @MainActor
    func switchContentMode(desktop: Bool) async {
        guard let w = web, let u = w.url else { return }
        Self.setDesktop(desktop, for: u)
        desktopMode = desktop
        w.customUserAgent = desktop ? Self.safariDesktopUserAgent : nil
        w.reload()
        _ = await waitUntilLoaded(w, timeout: 15)
    }

    /// 刷新当前页（错的）
    @MainActor
    func reload() async {
        guard let w = web, w.url != nil else { return }
        let action = beginAgent("reload")
        defer { endAgent(action) }
        w.reload()
        _ = await waitUntilLoaded(w, timeout: 15)
    }

    /// 返回上一页
    @MainActor
    func goBack() async {
        guard let w = web, w.canGoBack else { return }
        let action = beginAgent("back")
        defer { endAgent(action) }
        w.goBack()
        _ = await waitUntilLoaded(w, timeout: 15)
    }

    /// **只许 http/https 的导航。** 页面上一个 `tel:` / `mailto:` /
    /// 自定义 scheme 的链接会把 App 带走 —— 模型不该有那种能力。
    ///
    /// `decisionHandler` 是同步契约，不能扔进 `Task` 里再调 ——
    /// 那样 WebKit 会认为「你没响应」直接取消导航
    private func decideNavigationPolicy(for navigationAction: WKNavigationAction,
                                        decisionHandler: (WKNavigationActionPolicy) -> Void) {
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
