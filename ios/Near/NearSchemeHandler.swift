import Foundation
import WebKit
import UniformTypeIdentifiers

/// 页面从 near://app/ 加载，资源来自 App 包里的 web/ 目录。
/// 同一个 handler 顺手把 /chat 转发给 DeepSeek，省掉本地 Node 服务。
final class NearSchemeHandler: NSObject, WKURLSchemeHandler {

    static let scheme = "near"
    static let host = "app"

    private var tasks: [Int: URLSession] = [:]
    private let lock = NSLock()

    // MARK: - 入口

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { return }
        if url.path == "/chat" {
            forwardChat(urlSchemeTask)
        } else {
            serveFile(url, urlSchemeTask)
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        lock.lock()
        let s = tasks.removeValue(forKey: urlSchemeTask.hash)
        lock.unlock()
        s?.invalidateAndCancel()
    }

    // MARK: - 静态资源

    private func serveFile(_ url: URL, _ task: WKURLSchemeTask) {
        var path = url.path
        if path.isEmpty || path == "/" { path = "/chat.html" }
        let name = (path as NSString).lastPathComponent
        let dir = (path as NSString).deletingLastPathComponent
        let bundleDir = dir.isEmpty || dir == "/" ? "web" : "web" + dir

        guard let fileURL = Bundle.main.url(forResource: name,
                                            withExtension: nil,
                                            subdirectory: bundleDir) else {
            task.didFailWithError(NSError(domain: "near", code: 404,
                userInfo: [NSLocalizedDescriptionKey: "not found: \(path)"]))
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let mime = Self.mimeType(for: fileURL.pathExtension)
            let resp = HTTPURLResponse(url: url, statusCode: 200,
                                       httpVersion: "HTTP/1.1",
                                       headerFields: [
                                        "Content-Type": mime,
                                        "Content-Length": "\(data.count)",
                                        "Access-Control-Allow-Origin": "*",
                                        "Cache-Control": "no-store"
                                       ])!
            task.didReceive(resp)
            task.didReceive(data)
            task.didFinish()
        } catch {
            task.didFailWithError(error)
        }
    }

    private static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs":   return "text/javascript; charset=utf-8"
        case "css":         return "text/css; charset=utf-8"
        case "json":        return "application/json; charset=utf-8"
        case "motion3", "exp3", "physics3", "cdi3", "model3": return "application/json; charset=utf-8"
        case "png":         return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp":        return "image/webp"
        case "wasm":        return "application/wasm"
        case "moc3":        return "application/octet-stream"
        default:            return "application/octet-stream"
        }
    }

    // MARK: - /chat 转发（流式）

    private func forwardChat(_ task: WKURLSchemeTask) {
        let key = (Bundle.main.object(forInfoDictionaryKey: "DSKey") as? String) ?? ""
        let base = (Bundle.main.object(forInfoDictionaryKey: "DSBase") as? String)
            ?? "https://api.deepseek.com"
        let model = (Bundle.main.object(forInfoDictionaryKey: "DSModel") as? String)
            ?? "deepseek-chat"

        guard !key.isEmpty else {
            let body = #"{"error":"没有配置 DSKey"}"#.data(using: .utf8)!
            let resp = HTTPURLResponse(url: task.request.url!, statusCode: 503,
                                       httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
            task.didReceive(resp); task.didReceive(body); task.didFinish()
            return
        }

        // 读请求体
        var bodyData = Data()
        if let stream = task.request.httpBodyStream {
            stream.open()
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(buf, maxLength: 4096)
                if n <= 0 { break }
                bodyData.append(buf, count: n)
            }
            buf.deallocate()
            stream.close()
        } else if let b = task.request.httpBody {
            bodyData = b
        }

        var msgs: [[String: Any]] = []
        if let obj = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
           let m = obj["messages"] as? [[String: Any]] {
            msgs = m
        }

        let system = "你叫鱼小勤，是一条蓝白色的鲸鱼，说话短、口语、有点傲娇，叫对方「主人」。一次最多说两句，不超过四十个字。不要用列表，不要用括号解释。"

        let payload: [String: Any] = [
            "model": model,
            "stream": true,
            "temperature": 1.1,
            "max_tokens": 200,
            "messages": [["role": "system", "content": system]] + msgs.suffix(12)
        ]

        guard let url = URL(string: base + "/chat/completions"),
              let reqBody = try? JSONSerialization.data(withJSONObject: payload) else {
            task.didFailWithError(NSError(domain: "near", code: 500))
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let delegate = ChatStreamDelegate(task: task, sourceURL: task.request.url!)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        lock.lock(); tasks[task.hash] = session; lock.unlock()

        session.dataTask(with: req) { _, _, err in
            if let err = err {
                delegate.fail(err)
            }
        }.resume()
    }
}

/// 把上游 SSE 原样转给页面
private final class ChatStreamDelegate: NSObject, URLSessionDataDelegate {
    private let task: WKURLSchemeTask
    private let sourceURL: URL
    private var started = false
    private var finished = false

    init(task: WKURLSchemeTask, sourceURL: URL) {
        self.task = task
        self.sourceURL = sourceURL
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            // 上游报错：原样透传，页面会显示
        }
        let resp = HTTPURLResponse(url: sourceURL, statusCode: 200,
                                   httpVersion: "HTTP/1.1",
                                   headerFields: [
                                    "Content-Type": "text/event-stream; charset=utf-8",
                                    "Cache-Control": "no-cache",
                                    "Access-Control-Allow-Origin": "*"
                                   ])!
        started = true
        task.didReceive(resp)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard started, !finished else { return }
        task.didReceive(data)
    }

    func urlSession(_ session: URLSession, task dataTask: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard !finished else { return }
        finished = true
        if let error = error {
            task.didFailWithError(error)
        } else {
            task.didFinish()
        }
        session.finishTasksAndInvalidate()
    }

    func fail(_ error: Error) {
        guard !finished else { return }
        finished = true
        task.didFailWithError(error)
    }
}
