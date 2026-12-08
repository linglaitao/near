import Foundation

/// DeepSeek 流式对话（原生直连，不经 WebView）
/// 没配 key 就返回一句提示，不假装能聊
struct ChatService {

    static let shared = ChatService()

    /// 设置页填过的优先，其次才是编译时注入的那把
    var apiKey: String {
        saved("near.apikey", fallback: (Bundle.main.object(forInfoDictionaryKey: "DSKey") as? String) ?? "")
    }

    /// 接口地址。设置里能改，接中转、本地服务、别家兼容接口都靠它
    var baseURL: String {
        let v = saved("near.baseurl", fallback: (Bundle.main.object(forInfoDictionaryKey: "DSBase") as? String) ?? "")
        return v.isEmpty ? "https://api.deepseek.com" : v
    }

    var modelName: String {
        let v = saved("near.model", fallback: (Bundle.main.object(forInfoDictionaryKey: "DSModel") as? String) ?? "")
        return v.isEmpty ? "deepseek-chat" : v
    }

    /// 先看用户存的，空了再看 Info.plist 那份
    private func saved(_ key: String, fallback: String) -> String {
        let t = (UserDefaults.standard.string(forKey: key) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        return fallback.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// key 还是占位符就不算配好
    var isConfigured: Bool {
        !apiKey.isEmpty && !apiKey.hasPrefix("__")
    }

    private static let sharedSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 300
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }()

    private var session: URLSession { Self.sharedSession }

    /// 流里吐出来的东西分两种：她「想」的过程，和她「说」的话。
    /// 以前只把 content 挑出来，reasoning 全丢了，所以界面上一片空白等半天
    enum Piece {
        case thinking(String)
        case content(String)
    }

    func stream(history: [[String: String]]) -> AsyncThrowingStream<Piece, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard var url = URL(string: baseURL) else {
                        throw ChatError.badURL
                    }
                    if !url.path.hasSuffix("/chat/completions") {
                        url = url.appendingPathComponent("chat/completions")
                    }
                    var req = URLRequest(url: url)
                    req.httpMethod = "POST"
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                    req.httpBody = try JSONSerialization.data(withJSONObject: [
                        "model": modelName,
                        "stream": true,
                        "messages": history
                    ] as [String: Any])

                    let (bytes, response) = try await session.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else {
                        throw ChatError.badResponse
                    }
                    guard http.statusCode == 200 else {
                        throw ChatError.http(http.statusCode)
                    }

                    for try await line in bytes.lines {
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload.isEmpty { continue }
                        if payload == "[DONE]" { break }
                        guard let data = payload.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                              let choices = obj["choices"] as? [[String: Any]],
                              let first = choices.first,
                              let delta = first["delta"] as? [String: Any] else { continue }
                        if let think = delta["reasoning_content"] as? String, !think.isEmpty {
                            continuation.yield(.thinking(think))
                        }
                        if let text = delta["content"] as? String, !text.isEmpty {
                            continuation.yield(.content(text))
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    enum ChatError: LocalizedError {
        case badURL, badResponse, notConfigured
        case http(Int)

        var errorDescription: String? {
            switch self {
            case .badURL: return "接口地址不对"
            case .badResponse: return "接口没回话"
            case .notConfigured: return "还没配 API Key"
            case .http(let code):
                if code == 401 { return "Key 不对（401）" }
                if code == 402 { return "余额不够了（402）" }
                if code == 429 { return "请求太密了（429）" }
                return "接口出错 \(code)"
            }
        }
    }
}
