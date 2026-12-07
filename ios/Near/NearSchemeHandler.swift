import Foundation
import WebKit
import UIKit

/// near:// 协议：从 App 包里的 web/ 目录取静态资源
/// 自定义 scheme 是为了让 fetch/XHR 能同源读模型文件（file:// 会被 WKWebView 拦）
final class NearSchemeHandler: NSObject, WKURLSchemeHandler {

    static let scheme = "near"
    static let host = "app"

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { return }

        var path = url.path
        if let decoded = path.removingPercentEncoding {
            path = decoded
        }
        if path.isEmpty || path == "/" {
            path = "/live2d.html"
        }
        // 去掉开头的斜杠，防目录穿越
        while path.hasPrefix("/") { path.removeFirst() }
        if path.contains("..") {
            finish(urlSchemeTask, status: 403, mime: "text/plain", body: Data("forbidden".utf8))
            return
        }

        guard let root = Bundle.main.resourceURL?.appendingPathComponent("web") else {
            finish(urlSchemeTask, status: 500, mime: "text/plain", body: Data("no bundle".utf8))
            return
        }

        let fileURL = root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            finish(urlSchemeTask, status: 404, mime: "text/plain",
                   body: Data("404 \(path)".utf8))
            return
        }

        do {
            let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            guard let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": Self.mimeType(for: fileURL.pathExtension),
                    "Content-Length": "\(data.count)",
                    "Access-Control-Allow-Origin": "*",
                    "Cache-Control": "no-cache"
                ]
            ) else { return }
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        } catch {
            finish(urlSchemeTask, status: 500, mime: "text/plain",
                   body: Data("read fail: \(error.localizedDescription)".utf8))
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        // 一次性读完，不需要中断
    }

    private func finish(_ task: WKURLSchemeTask, status: Int, mime: String, body: Data) {
        guard let url = task.request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": mime,
                                                            "Content-Length": "\(body.count)"]) else { return }
        task.didReceive(response)
        task.didReceive(body)
        task.didFinish()
    }

    private static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json", "model3", "motion3", "exp3", "physics3", "cdi3":
            return "application/json; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "woff2": return "font/woff2"
        default: return "application/octet-stream"
        }
    }
}
