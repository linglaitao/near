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
    /// 模型就绪时把可用的动作名和表情名带出来，调试指令要用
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

        // 跟手最可靠的一条：手势直接挂在她自己这个 WebView 上。
        // 之前只靠挂在 window 上的 GazeTracker 和外面的 SwiftUI 手势，
        // 两者都要绕一层（找 key window / 和 ScrollView 抢优先级），
        // 只要那一层没搭上，gaze 就一条都发不出去 —— 表现就是「完全不跟手指」。
        // 挂在 WebView 上就不存在这个问题：手指落在她身上，坐标直接从这里出
        let gaze = UIPanGestureRecognizer(target: context.coordinator,
                                          action: #selector(Coordinator.handleGaze(_:)))
        gaze.cancelsTouchesInView = false
        gaze.delaysTouchesBegan = false
        gaze.delaysTouchesEnded = false
        web.addGestureRecognizer(gaze)
        context.coordinator.gazePan = gaze

        let tap = UITapGestureRecognizer(target: context.coordinator,
                                         action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        web.addGestureRecognizer(tap)
        context.coordinator.tapRec = tap

        context.coordinator.web = web
        bridge?.web = web
        context.coordinator.load(character: character, in: web)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        let c = context.coordinator
        c.parent = self
        // 每次刷新都把跟手通道重新钉到这个 WebView 上。
        // 只在 makeUIView 里设一次的话，桥那边万一被清过（换形态、被回收）
        // 后面就一直是 nil，gaze 全部落在空处 —— 表现就是「完全不跟手指」
        bridge?.web = web

        // SwiftUI 的 mask 只裁绘制结果，UIView 自己那一层还在。
        // 圆脸模式下把 UIView 的 layer 也切成圆，那一圈方块才真正消失
        // SwiftUI 的 mask 只裁绘制结果，UIView 自己那一层还在。
        // 圆脸模式下把 UIView 的 layer 也切成圆，那一圈方块才真正消失
        //
        // 注意别捕获 self.faceMode：这个闭包要延迟到 0.8 秒后才跑，
        // 那时候形态可能已经被连点改掉了，用旧值会把圆形裁到全身模式上。
        // 现读 Coordinator 上那份，它每次 updateUIView 都会刷新
        let applyCorner: () -> Void = { [weak web, weak c] in
            guard let web = web else { return }
            let b = web.bounds
            guard b.width > 1, b.height > 1 else { return }
            let isFace = c?.parent.faceMode ?? false
            if isFace {
                // cornerRadius 只管圆角，尺寸一旦不是正方形就会漏出直角。
                // 圆形 mask 是硬裁，尺寸怎么变都还是圆的
                let m = CAShapeLayer()
                m.path = UIBezierPath(ovalIn: b).cgPath
                web.layer.mask = m
                web.layer.cornerRadius = min(b.width, b.height) / 2
            } else {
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
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "nearHost")
        uiView.stopLoading()
        coordinator.web = nil
    }
    // MARK: - Coordinator

    final class Coordinator: NSObject, WKScriptMessageHandler {
        var parent: Live2DView
        weak var web: WKWebView?

        /// 挂在 WebView 上的跟手/摸头手势（makeUIView 里装）
        var gazePan: UIPanGestureRecognizer?
        var tapRec: UITapGestureRecognizer?

        /// 手指到她身上就往那个方向看。坐标取整屏，不是她那一小块 ——
        /// 手指在屏幕左边就该往左看，不该按「她脸上的相对位置」算
        @objc func handleGaze(_ g: UIPanGestureRecognizer) {
            guard let web = web, let win = web.window else { return }
            let p = g.location(in: win)
            let w = max(1, win.bounds.width)
            let h = max(1, win.bounds.height)
            let x = Int(max(0, min(1000, p.x / w * 1000)))
            let y = Int(max(0, min(1000, p.y / h * 1000)))
            web.evaluateJavaScript("window.dshNear && dshNear.gaze(\(x),\(y))",
                                   completionHandler: nil)
        }

        /// 点她一下：上半截算头
        @objc func handleTap(_ g: UITapGestureRecognizer) {
            guard let web = web else { return }
            let p = g.location(in: web)
            let head = p.y < web.bounds.height * 0.45
            run("window.dshNear && dshNear.pat('\(head ? "head" : "body")')", in: web)
        }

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
            loadedCharacter = character
            isReady = false
            pending.removeAll()
            guard let url = URL(string: "\(NearSchemeHandler.scheme)://\(NearSchemeHandler.host)/live2d.html?c=\(character.rawValue)") else { return }
            web.load(URLRequest(url: url))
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
                  let body = message.body as? [String: Any],
                  let type = body["type"] as? String else { return }

            switch type {
            case "ready":
                isReady = true
                if let id = body["character"] as? String,
                   let cid = CharacterID(rawValue: id) {
                    DispatchQueue.main.async { self.parent.onReady(cid) }
                } else {
                    DispatchQueue.main.async { self.parent.onReady(self.parent.character) }
                }
                // 把攒着的指令放出去
                let queue = pending
                pending.removeAll()
                let motions = (body["motions"] as? [String]) ?? []
                let exprs = (body["expressions"] as? [String]) ?? []
                if !motions.isEmpty || !exprs.isEmpty {
                    DispatchQueue.main.async { self.parent.onMeta?(motions, exprs) }
                }
                if let web = web {
                    web.evaluateJavaScript(Live2DScript.face(parent.faceMode), completionHandler: nil)
                    if let s = lastSettings {
                        web.evaluateJavaScript(Live2DScript.config(s), completionHandler: nil)
                    }
                    for js in queue {
                        web.evaluateJavaScript(js, completionHandler: nil)
                    }
                }

            case "tap":
                let part = (body["part"] as? String) ?? "body"
                let count = (body["count"] as? Int) ?? 1
                DispatchQueue.main.async { self.parent.onTap(part, count) }

            case "error":
                let msg = (body["message"] as? String) ?? "未知错误"
                DispatchQueue.main.async { self.parent.onError(msg) }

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
        let js = """
        (function(){
          if (!window.dshNear) return false;
          dshNear.setConfig({scale:\(Int(s.scale)),offsetY:\(Int(s.offsetY)),opacity:\(Int(s.opacity)),followFinger:\(s.followFinger),idleAnim:\(s.idleAnim),hideParts:\(parts),faceCenter:\(String(format: "%.3f", s.faceCenter)),faceZoom:\(String(format: "%.2f", s.faceZoom))});
          return true;
        })();
        """
        return js
    }
}
