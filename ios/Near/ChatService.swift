import Foundation

/// DeepSeek 流式对话（原生直连，不经 WebView）
/// 没配 key 就返回一句提示，不假装能聊
struct ChatService {

    static let shared = ChatService()

    /// 设置页里填过的优先，其次才是编译时注入的那把
    var apiKey: String {
        if let saved = UserDefaults.standard.string(forKey: "near.apikey"),
           !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return saved.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let v = (Bundle.main.object(forInfoDictionaryKey: "DSKey") as? String) ?? ""
        return v.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var baseURL: String {
        let v = (Bundle.main.object(forInfoDictionaryKey: "DSBase") as? String) ?? ""
        return v.isEmpty ? "https://api.deepseek.com" : v
    }

    var modelName: String {
        let v = (Bundle.main.object(forInfoDictionaryKey: "DSModel") as? String) ?? ""
        return v.isEmpty ? "deepseek-chat" : v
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

    func stream(history: [[String: String]]) -> AsyncThrowingStream<String, any Error> {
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
                        if let text = delta["content"] as? String, !text.isEmpty {
                            continuation.yield(text)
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
