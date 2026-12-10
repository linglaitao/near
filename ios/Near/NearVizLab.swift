import Foundation
import WebKit

/// 可视化调试台和引擎事件之间那根线。
///
/// 调试台（`viz-lab.html`）本来只是个网页：粘一段 `@@EV` 进去，它画弧、出字幕、
/// 排事件日志。现在它进了 App，就没道理还让主人看着聊天页里发生的事、再手动
/// 复制一遍粘过去 —— 引擎吐出来的每一条事件，这里顺手丢给它一份。
///
/// 四个必须记住的点：
///   ① `web` 是 weak。sheet 关了 WKWebView 就没了，不能让这个单例把整棵树吊住
///   ② 推的是**原始行**（`AttackEvent.raw`，含 `@@EV` 前缀）。页面自己那套
///      `parseEvLine` 认这个格式，跟手粘完全一样，不用在 Swift 这边再解一遍
///   ③ 页面没打开时进来的事件不能丢。全部记进 `history`，等面板加载完
///      整体重放 —— 这样"刚跑完一段再打开调试台"也能看见刚才发生了什么，
///      而不是一片空球
///   ④ `history` 满了从头扔。调试台是给人看的，不留几千条
///
/// 线程：约定只在主线程用（`WKNavigationDelegate` 回调和 `AppStore` 的
/// `Task { @MainActor in }` 都是主线程）。`evaluateJavaScript` 本来也要求主线程。
final class VizLabBridge {

    static let shared = VizLabBridge()

    /// 当前挂着的调试台页面。sheet 关掉自动变 nil
    private(set) weak var web: WKWebView?

    /// 页面加载完了没
    private(set) var ready = false

    /// 最近这些事件。面板一打开就整体回放
    private var history: [String] = []

    /// 回放上限
    private static let historyLimit = 300

    /// 推过多少条（含回放）
    private(set) var pushed = 0

    private init() {}

    // MARK: - 挂载

    /// 页面开始加载
    func attach(_ web: WKWebView) {
        self.web = web
        ready = false
    }

    /// 页面加载完成：把历史整个重放一遍
    func didLoad() {
        ready = true
        guard web != nil else { return }
        // 页面刚起来是空的，先把它自己也清一遍，免得同一批事件进两遍
        runJS("window.__lab && window.__lab.clear && window.__lab.clear()")
        for line in history { send(line) }
    }

    /// 页面没了
    func detach(_ web: WKWebView) {
        guard self.web === web else { return }
        self.web = nil
        ready = false
    }

    // MARK: - 推事件

    /// 推一条原始 `@@EV` 行
    func push(raw line: String) {
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }

        // 不管面板开没开，都先记账 —— 账是给"稍后打开"用的
        history.append(t)
        if history.count > Self.historyLimit {
            history.removeFirst(history.count - Self.historyLimit)
        }

        if ready, web != nil { send(t) }
    }

    /// 推一个已经解好的对象
    func push(object: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let json = String(data: data, encoding: .utf8) else { return }
        push(raw: AttackStream.marker + " " + json)
    }

    /// 清空：历史和页面一起清
    func clear() {
        history.removeAll()
        guard ready else { return }
        runJS("window.__lab && window.__lab.clear && window.__lab.clear()")
    }

    // MARK: - 内部

    private func send(_ line: String) {
        // 走 JSON 编码，别自己拼引号 —— 命令行里有 `"` 和 `\` 的一抓一大把。
        // 包成单元素数组再取 `[0]`，省得为个字符串写一遍转义
        guard let data = try? JSONSerialization.data(withJSONObject: [line]),
              let arr = String(data: data, encoding: .utf8) else { return }
        pushed += 1
        runJS("window.__lab && window.__lab.apply && window.__lab.apply(\(arr)[0])")
    }

    private func runJS(_ js: String) {
        guard let web else { return }
        DispatchQueue.main.async {
            web.evaluateJavaScript(js) { _, _ in }
        }
    }
}
