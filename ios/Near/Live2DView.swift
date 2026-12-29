import SwiftUI
import WebKit

/// 角色那块：一个透明 WebView，只装 Live2D。
/// 形态（全屏 / 圆脸）由外面的 frame 决定，内部只负责取景，不用 transform scale（会糊）。
struct Live2DView: UIViewRepresentable {

    var character: CharacterID
    var settings: CharacterSettings
    var command: CharacterCommand?
    /// true = 圆脸取景，false = 全屏取景。由外层容器决定，跟设置页的「默认形态」是同一件事
    var faceMode: Bool = false
    /// 跟手用的轻量通道，可选
    var bridge: Live2DBridge? = nil

    var onReady: (CharacterID) -> Void
    var onTap: (String, Int) -> Void
    var onError: (String) -> Void
    /// 后来又画出来了（之前的报错要清掉，不然「角色没加载出来」那张卡撤不掉）
    var onRecovered: (() -> Void)? = nil
    /// 模型就绪时回传可用的动作名和表情名，供 MCP 查询。
    var onMeta: (([String], [String]) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(NearSchemeHandler(), forURLScheme: NearSchemeHandler.scheme)
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        cfg.userContentController.add(context.coordinator, name: "nearHost")

        let web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = .clear
        web.layer.backgroundColor = UIColor.clear.cgColor
        web.scrollView.backgroundColor = .clear
        if #available(iOS 15.0, *) {
            // 这层默认是白的，圆脸裁剪时会在边上露出一个方块
            web.underPageBackgroundColor = .clear
        }
        web.scrollView.isScrollEnabled = false
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.showsVerticalScrollIndicator = false
        web.scrollView.showsHorizontalScrollIndicator = false
        web.allowsBackForwardNavigationGestures = false
        web.isUserInteractionEnabled = true

        if #available(iOS 16.4, *) {
            web.isInspectable = true
        }

        // 跟手和摸头**不用原生再做一遍**。
        // live2d.js 里本来就绑着 pointermove / touchmove / pointerdown / touchstart
        // （pointAt / down / react 那一套），坐标按 WebView 自己的宽高归一化 ——
        // 她只占 132×132，手指在圆里从这头划到那头就是满幅的 -1…1。
        // 之前加了原生手势，等于两套源交替写 gazeTX/gazeTY，还会把一次点击
        // 算成两次「摸」（bumpTouch 走两遍）。真正缺的从来不是手势，
        // 是「触摸到底能不能进到这个 WebView」—— 那件事在 ChatView 那层解决

        context.coordinator.web = web
        bridge?.web = web
        context.coordinator.load(character: character, in: web)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        // **UIKit 的硬规矩：视图只在主线程更新。**
        //
        // SwiftUI 正常情况下会保证这一点，但只要上游有一个 `@Published`
        // 是在后台线程被写的，它就会在那个线程上就地刷，一路刷到这里，
        // 然后在后台调 `evaluateJavaScript` —— WebKit 直接一句
        // `crashDueToApplicationCallingMainThreadOnlyWebKitAPIFromBackgroundThread`
        // 把整个进程带走。
        //
        // 后台写入的源头已经堵了（`AppStore` 那两处 `Task` 和
        // `currentWorkspace` 的 didSet）。这里是最后一道：宁可丢这一帧，
        // 也别把进程赔进去
        guard Thread.isMainThread else {
            NSLog("near: Live2DView.updateUIView 在非主线程被调用，丢弃这次更新")
            return
        }
        let c = context.coordinator
        c.parent = self
        // 每次刷新都把跟手通道重新钉到这个 WebView 上。
        // 只在 makeUIView 里设一次的话，桥那边万一被清过（换形态、被回收）
        // 后面就一直是 nil，gaze 全部落在空处 —— 表现就是「完全不跟手指」
        bridge?.web = web

        // **圆脸的裁剪只做一次，而且改的是同一个 mask 层。**
        //
        // 这里的坑（「聊天页角色会消失」就是这么来的）：
        // 每次 `applyCorner()` 都 `new` 一个 CAShapeLayer 挂上去。0.03 / 0.12 /
        // 0.35 / 0.8 秒补四次，加上 SwiftUI 自己重算 —— 短时间内换了好几个 mask，
        // 而**上一帧的 mask 层还在录制**。WebKit 那边合成层一错位，整块直接画不出来：
        // 角色在，但一片空白，看着像「她消失了」。
        //
        // 现在复用同一个 layer：有就改 `path`，没有才建。路径按当前 bounds 重算，
        // 所以尺寸变了照样跟得上，但**不会每帧造垃圾**
        let applyCorner: () -> Void = { [weak web, weak c] in
            guard let web = web else { return }
            let b = web.bounds
            guard b.width > 1, b.height > 1 else { return }
            let isFace = c?.parent.faceMode ?? false
            if isFace {
                let m: CAShapeLayer
                if let old = web.layer.mask as? CAShapeLayer {
                    m = old
                } else {
                    m = CAShapeLayer()
                    // **先把 frame / path 设好再挂上去。**
                    // 反过来先 `web.layer.mask = m` 再设 path 的话，
                    // 那一行执行时 mask 是个零尺寸的空 layer —— 中间那一帧
                    // 整块会被裁成空白，看着就是她闪一下没了
                    m.frame = b
                    m.path = UIBezierPath(ovalIn: b).cgPath
                    web.layer.mask = m
                }
                m.frame = b
                // `b` 本身就是 CGRect（`web.bounds`），直接给 ovalIn，
                // 不用再包一层 `CGRect(origin:size:)` —— 那样传的是 CGRect 当 size
                m.path = UIBezierPath(ovalIn: b).cgPath
                web.layer.cornerRadius = min(b.width, b.height) / 2
            } else {
                // 全身模式：SwiftUI 那层渐变 mask 负责下缘淡出，
                // UIView 这层的矩形 mask 是多余的，留着只会多一趟离屏
                web.layer.mask = nil
                web.layer.cornerRadius = 0
            }
            web.clipsToBounds = true
        }
        applyCorner()
        // SwiftUI 的 clipShape 只裁绘制结果，管不到 WKWebView 自己那一层。
        // 刚进 updateUIView 时 bounds 往往还是 0，那时设 cornerRadius 等于没设，
        // 圆形底下就会露出一块方角。布局落定前后各补几次。
        //
        // 触发条件要按「尺寸或形态变没变」，不能按「这次有没有进来」——
        // 上上版每次进来都排四个，body 一高频重算就往主队列塞几百个闭包；
        // 上一版改成 0.85 秒内只排一次，结果布局要是那之后才落定就再没人补，
        // 圆脸底下那块隐约的方块就是这么冒出来的。
        // 现在尺寸/形态一变就开新的一代，旧排程凭代数作废
        let nowBox = web.bounds.size
        if c.lastCornerSize != nowBox || c.lastCornerFace != faceMode {
            c.lastCornerSize = nowBox
            c.lastCornerFace = faceMode
            c.cornerGen &+= 1
            let gen = c.cornerGen
            for d in [0.03, 0.12, 0.35, 0.8] {
                DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak c] in
                    guard let c = c, c.cornerGen == gen else { return }
                    applyCorner()
                }
            }
        }

        // 尺寸变了就喊网页重新取景。连点形态键时动画一帧一个尺寸，
        // 网页那边读到的可能是还没落定的高度，所以落在两个时间点上各喊一次。
        let nowSize = web.bounds.size
        if c.lastBounds != nowSize {
            c.lastBounds = nowSize
            // 显式标类型 + 不用可选链：可选链会让闭包返回 Void?，asyncAfter 只认 () -> Void
            let refit: () -> Void = { [weak web] in
                guard let web = web else { return }
                web.evaluateJavaScript("window.__refit && window.__refit()", completionHandler: nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: refit)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: refit)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: refit)
        }

        if c.loadedCharacter != character {
            c.load(character: character, in: web)
            return
        }

        if c.lastCommandID != command?.id {
            c.lastCommandID = command?.id
            if let js = command?.js {
                c.run(js, in: web)
            }
        }

        if c.lastSettings != settings {
            c.lastSettings = settings
            c.run(Live2DScript.config(settings), in: web)
        }

        if c.lastFaceMode != faceMode {
            c.lastFaceMode = faceMode
            c.run(Live2DScript.face(faceMode), in: web)
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        if coordinator.parent.bridge?.web === uiView { coordinator.parent.bridge?.web = nil }
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "nearHost")
        uiView.navigationDelegate = nil
        uiView.stopLoading()
        coordinator.web = nil
    }
    // MARK: - Coordinator

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        private var recoveredProcess = false
        private var loadID = ""
        private var navigation: WKNavigation?

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard webView === web else { return }
            isReady = false
            if parent.bridge?.web === webView { parent.bridge?.ready = false }
            guard !recoveredProcess else { parent.onError("角色页面已中断，请重试"); return }
            recoveredProcess = true
            load(character: parent.character, in: webView)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            guard webView === web, navigation === self.navigation else { return }
            isReady = false
            if parent.bridge?.web === webView { parent.bridge?.ready = false }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            guard webView === web, navigation === self.navigation else { return }
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            parent.onError(error.localizedDescription)
        }
        var parent: Live2DView
        weak var web: WKWebView?

        var loadedCharacter: CharacterID?
        var lastCommandID: UUID?
        var lastSettings: CharacterSettings?
        var lastFaceMode: Bool?
        var lastBounds: CGSize = .zero
        /// 补圆角用的：上一次的尺寸和形态，以及排程序号（旧一代直接作废）
        var lastCornerSize: CGSize = .zero
        var lastCornerFace: Bool?
        var cornerGen = 0
        var isReady = false
        var pending: [String] = []

        init(parent: Live2DView) {
            self.parent = parent
        }

        func load(character: CharacterID, in web: WKWebView) {
            // 同一 WebView 可经历 A → B → A，单看角色名无法排除第一张页面的迟到消息。
            loadID = UUID().uuidString
            loadedCharacter = character
            isReady = false
            if parent.bridge?.web === web { parent.bridge?.ready = false }
            pending.removeAll()
            guard let url = URL(string: "\(NearSchemeHandler.scheme)://\(NearSchemeHandler.host)/live2d.html?c=\(character.rawValue)&loadID=\(loadID)") else { return }
            navigation = web.load(URLRequest(url: url))
        }

        func run(_ js: String, in web: WKWebView) {
            guard isReady else {
                pending.append(js)
                if pending.count > 12 { pending.removeFirst() }
                return
            }
            web.evaluateJavaScript(js) { _, error in
                if let error = error {
                    // 接口还没挂上时静默丢弃，别把 UI 拖红
                    print("near js:", error.localizedDescription)
                }
            }
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard message.name == "nearHost",
                  let web = message.webView, web === self.web, message.frameInfo.isMainFrame,
                  let body = message.body as? [String: Any],
                  body["loadID"] as? String == loadID,
                  let type = body["type"] as? String else { return }

            switch type {
            case "ready":
                if let id = body["character"] as? String, id != loadedCharacter?.rawValue { return }
                recoveredProcess = false
                isReady = true
                if parent.bridge?.web === web { parent.bridge?.ready = true }
                parent.onReady(parent.character)
                // 把攒着的指令放出去
                let queue = pending
                pending.removeAll()
                let motions = (body["motions"] as? [String]) ?? []
                let exprs = (body["expressions"] as? [String]) ?? []
                if !motions.isEmpty || !exprs.isEmpty {
                    parent.onMeta?(motions, exprs)
                }
                do {
                    web.evaluateJavaScript(Live2DScript.face(parent.faceMode), completionHandler: nil)
                    web.evaluateJavaScript(Live2DScript.config(parent.settings), completionHandler: nil)
                    for js in queue {
                        web.evaluateJavaScript(js, completionHandler: nil)
                    }
                }

            case "tap":
                let part = (body["part"] as? String) ?? "body"
                let count = (body["count"] as? Int) ?? 1
                parent.onTap(part, count)

            case "error":
                let msg = (body["message"] as? String) ?? "未知错误"
                parent.onError(msg)

            case "recovered":
                // 模型后来画出来了：把那条错误清掉。
                // 不清的话「角色没加载出来」那张卡会一直压在她上面
                parent.onRecovered?()

            default:
                break
            }
        }
    }
}

enum Live2DScript {
    static func face(_ on: Bool) -> String {
        "(function(){ if (window.dshNear) { dshNear.face(\(on)); return true; } return false; })();"
    }

    static func config(_ s: CharacterSettings) -> String {
        // 这两个部件在大鱼身上是黑鼻子，在小鱼身上是「脸蛋」和别的东西 ——
        // 之前不判角色一律藏，小鱼的脸就整个没了。只对大鱼生效
        let parts = (s.character == .big && s.hideNose) ? "['Part10','Part46']" : "[]"
        // `nativeTap` = 全身形态（`fullBody == true`）。那种形态下 WebView 不接触摸
        // （`Live2DView` 的 `allowsHitTesting(isFace)`），点她只能由原生补。
        // 圆脸形态 WebView 能接，交给网页自己判 —— 两边都发的话
        // bumpTouch 连加两次，戳两下就跳到「别摸啦」
        let js = """
        (function(){
          if (!window.dshNear) return false;
          dshNear.setConfig({scale:\(Int(s.scale)),offsetY:\(Int(s.offsetY)),opacity:\(Int(s.opacity)),followFinger:\(s.followFinger),nativeGaze:true,nativeTap:\(s.fullBody),idleAnim:\(s.idleAnim),hideParts:\(parts),faceCenter:\(String(format: "%.3f", s.faceCenter)),faceZoom:\(String(format: "%.2f", s.faceZoom))});
          return true;
        })();
        """
        return js
    }
}
