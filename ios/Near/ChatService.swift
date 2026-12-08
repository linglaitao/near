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

    /// 先看 Keychain 存的，空了再看 Info.plist 那份。
    /// 以前存在 UserDefaults，那是明文 plist，沙盒一被摸走就全泄
    private func saved(_ key: String, fallback: String) -> String {
        if let t = Keychain.shared.get(key), !t.isEmpty { return t }
        return fallback.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// key 还是占位符就不算配好
    var isConfigured: Bool {
        !apiKey.isEmpty && !apiKey.hasPrefix("__")
    }

    /// 设置页要显示的那一行：看得出是哪把，又不会被人瞄一眼就抄走
    var maskedKey: String {
        let k = apiKey
        guard !k.isEmpty else { return "未填写" }
        if k.count <= 8 { return String(repeating: "•", count: k.count) }
        return k.prefix(6) + "…" + k.suffix(4)
    }

    /// 换模型。写进钥匙串，下一句话就生效 —— 不用重启
    func setModel(_ id: String) {
        Keychain.shared.set(id, for: "near.model")
    }

    /// 面板上给人看的名字。对不上就显示原始 id，别装作认得
    var displayName: String {
        ModelChoice.all.first { $0.id == modelName }?.name ?? modelName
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

/// 能选的模型。现在只有官方这两个 —— 渠道那一套还没接，
/// 等引擎通了这里应该换成引擎报上来的 llm/listProviders
struct ModelChoice: Identifiable, Hashable {
    var id: String
    var name: String
    var desc: String

    static let all: [ModelChoice] = [
        ModelChoice(id: "deepseek-chat", name: "DeepSeek V3", desc: "快，日常够用"),
        ModelChoice(id: "deepseek-reasoner", name: "DeepSeek R1", desc: "先想再答，慢一点")
    ]
}
