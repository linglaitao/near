import Foundation

/// 跟本机引擎说话：Typert RPC over HTTP + WebSocket。
///
/// 协议是抓真实报文摸出来的，不是猜的：
///   一元   POST /api/<namespace>/<method>
///          体 {"type":"client-request","rpcId":"<uuid>","method":"ns/method","payload":{"args":{...}}}
///          回 {"type":"server-response","rpcId":"…","result":{"ok":true,"value":…}}
///          失败也回 HTTP 200，只是 result.ok=false
///   流     WebSocket /api/remote.mux，帧是 open / item / end / cancel，按 streamId 多路复用
///   认证   GET /connect?token=…&interactions=answer → 302 + HttpOnly cookie，
///          之后就靠 URLSession 自己存的 cookie，不需要浏览器
///
/// wire 上没有 descriptor、没有 codec —— 那些全在引擎自己那侧，
/// 所以这边只要把 JSON 摆成对的样子就行，不用做任何类型生成。
///
/// `@unchecked Sendable`：所有可变状态（socket / sessionId / boundBase）只在
/// stream() 派生出来的那条 Task 上串行动，外面只读 isAvailable。
/// 标上它，切到 strict concurrency 也不会把这里的捕获判成错误
final class EngineChatService: @unchecked Sendable {

    static let shared = EngineChatService()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 1800
        cfg.waitsForConnectivity = false
        cfg.httpCookieStorage = HTTPCookieStorage.shared
        cfg.httpShouldSetCookies = true
        cfg.httpCookieAcceptPolicy = .always
        return URLSession(configuration: cfg)
    }()

    private init() {}

    // MARK: - 状态

    /// 跟当前引擎实例绑定的会话。引擎重启（baseUrl 变）就作废
    private var boundBase: String?
    private var sessionId: String?
    private var socket: URLSessionWebSocketTask?
    private var observeStreamId: String?
    private var observer: Task<Void, Never>?

    /// 引擎起来没有
    private var target: (base: String, token: String)? {
        guard let base = NearEngine.shared.baseUrl, let token = NearEngine.shared.token else { return nil }
        return (base, token)
    }

    var isAvailable: Bool { target != nil }

    // MARK: - 握手

    /// dsh web 认 URL 上的 token：GET /connect?token=…&interactions=answer
    /// 会回 302 + 一张 HttpOnly cookie，之后所有 /api 都靠它
    private func handshake(_ t: (base: String, token: String)) async throws {
        if boundBase == t.base { return }
        guard var comps = URLComponents(string: t.base) else { throw EngineChatError.badBase }
        comps.path = "/connect"
        comps.queryItems = [
            URLQueryItem(name: "token", value: t.token),
            URLQueryItem(name: "interactions", value: "answer")
        ]
        guard let url = comps.url else { throw EngineChatError.badBase }

        // 302 会自动跟到 ./api/remote.mux（那条跟过去是 404 也无所谓，
        // 我们要的是响应头里那张 cookie）
        var req = URLRequest(url: url)
        req.setValue("Bearer \(t.token)", forHTTPHeaderField: "Authorization")
        _ = try? await session.data(for: req)

        // 兜一层：万一 cookie 没进共享存储，直接把响应里的 Set-Cookie 手工塞进去
        let cookies = HTTPCookieStorage.shared.cookies(for: url) ?? []
        if cookies.isEmpty {
            let probe = try? await session.data(from: url)
            if let http = probe?.1 as? HTTPURLResponse {
                let headers = http.allHeaderFields
                for (k, v) in headers where (k as? String)?.lowercased() == "set-cookie" {
                    if let s = v as? String,
                       let cookie = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": s],
                                                       for: url).first {
                        HTTPCookieStorage.shared.setCookie(cookie)
                    }
                }
            }
        }

        boundBase = t.base
        // 别在这儿把 sessionId 清掉。清了就会重新 create，
        // 引擎那边每重启一次就多一条空会话 —— 网页端一看全是新的
        await closeSocket()
    }

    private func cookieHeader(for url: URL) -> String {
        let cookies = HTTPCookieStorage.shared.cookies(for: url) ?? []
        return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    // MARK: - 一元调用

    private func rpc(_ endpoint: String,
                     args: [String: Any],
                     base: String) async throws -> Any {
        guard let url = URL(string: "\(base)/api/\(endpoint)") else { throw EngineChatError.badBase }
        let rpcId = UUID().uuidString
        let body: [String: Any] = [
            "type": "client-request",
            "rpcId": rpcId,
            "method": endpoint,
            "payload": ["args": args]
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 引擎的信任栅栏：同 authority 的 Origin 放行，不带 Origin 也放行；
        // 但跨站 Origin 或 sec-fetch-site: cross-site 会 403。我们不带就最省事
        let ck = cookieHeader(for: url)
        if !ck.isEmpty { req.setValue(ck, forHTTPHeaderField: "Cookie") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw EngineChatError.badResponse }
        if http.statusCode == 401 { throw EngineChatError.unauthorized }
        if http.statusCode == 403 { throw EngineChatError.forbidden }
        if http.statusCode == 404 { throw EngineChatError.noEndpoint(endpoint) }
        guard http.statusCode == 200 else { throw EngineChatError.http(http.statusCode) }

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw EngineChatError.badResponse
        }
        guard let result = obj["result"] as? [String: Any] else { throw EngineChatError.badResponse }
        if let ok = result["ok"] as? Bool, ok {
            return result["value"] ?? [String: Any]()
        }
        let err = result["error"] as? [String: Any]
        let code = err?["code"] as? String ?? "unknown"
        let msg = err?["message"] as? String ?? "引擎没接受这个调用"
        throw EngineChatError.remote(code, msg)
    }

    // MARK: - 会话

    /// 引擎那边那条会话的 id。**按 App 的会话分开存** ——
    /// 以前全局只有一条，切了 App 的会话消息还是全进引擎那一条，
    /// 网页端看着就永远是一个会话。现在一条对一条：
    /// App 里开新会话 → 引擎里也新建一条；点哪条就是哪条
    private func sessionKey(_ appSession: String) -> String {
        "near.engine.sessionId.\(appSession)"
    }

    /// 引擎那头要有会话才有地方落消息。优先复用这条 App 会话对应的那一条
    private func ensureSession(_ t: (base: String, token: String),
                               cwd: String,
                               appSession: String) async throws -> String {
        if let s = sessionId, !s.isEmpty { return s }
        let key = sessionKey(appSession)
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            sessionId = saved
            return saved
        }
        do {
            let value = try await rpc("session/create",
                                      args: ["request": ["cwd": cwd]],
                                      base: t.base)
            if let obj = value as? [String: Any], let sid = obj["sessionId"] as? String {
                sessionId = sid
                UserDefaults.standard.set(sid, forKey: key)
                return sid
            }
        } catch EngineChatError.remote(let code, _) where code == "gateway/arguments-invalid" {
            // 老版本可能要 workspaceId，退一步再试
            let value = try await rpc("session/create", args: ["request": [:]], base: t.base)
            if let obj = value as? [String: Any], let sid = obj["sessionId"] as? String {
                sessionId = sid
                UserDefaults.standard.set(sid, forKey: key)
                return sid
            }
        }
        throw EngineChatError.noSession
    }

    // MARK: - 流

    func stream(text: String,
                history: [[String: String]],
                appSession: String) -> AsyncThrowingStream<ChatService.Piece, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let t = target else { throw EngineChatError.notRunning }
                    try await handshake(t)
                    let cwd = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path
                    let sid = try await ensureSession(t, cwd: cwd, appSession: appSession)

                    try await openSocket(t)
                    try await observe(t, sessionId: sid)

                    // 发消息
                    let reqId = UUID().uuidString
                    func postPrompt(_ sid: String) async throws {
                        _ = try await rpc("session/prompt", args: [
                            "request": [
                                "kind": "user",
                                "requestId": reqId,
                                "sessionId": sid,
                                "mode": "queue",
                                "content": [["type": "text", "text": text]]
                            ]
                        ], base: t.base)
                    }
                    do {
                        try await postPrompt(sid)
                    } catch {
                        // 存下来的那条会话可能已经不在引擎里了（重装运行时、清了数据）。
                        // 丢掉它、重建一条，再发一次 —— 不然这里会一直失败，
                        // 而且用户看到的是「发的消息没反应」
                        sessionId = nil
                        UserDefaults.standard.removeObject(forKey: sessionKey(appSession))
                        let fresh = try await ensureSession(t, cwd: cwd, appSession: appSession)
                        try await postPrompt(fresh)
                    }

                    // 收流
                    try await readLoop(continuation)
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch EngineChatError.unauthorized {
                    // cookie 过期了（引擎重启但端口复用，base 没变，握手被短路跳过）。
                    // 清掉绑定，下一轮重新握
                    self.boundBase = nil
                    self.sessionId = nil
                    continuation.finish(throwing: EngineChatError.unauthorized)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { [weak self] term in
                // 挂起中的 socket.receive() 不会因为 Task 取消就返回，
                // 不把 socket 关掉的话它会一直挂着，下一轮进来就有两个 readLoop
                // 抢同一个 socket 的 receive()，消息会被随机吃掉
                task.cancel()
                Task { await self?.closeSocket() }
                if case .cancelled = term {
                    Task { await self?.interrupt() }
                }
            }
        }
    }

    private func openSocket(_ t: (base: String, token: String)) async throws {
        // 只认还活着的那个。上一版判的是 socket != nil ——
        // 服务端一旦 close(1003)，对象还在但早废了，后面每一轮都发不出去
        if let s = socket, s.state == .running { return }
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        var ws = t.base
        if ws.hasPrefix("https://") {
            ws = "wss://" + String(ws.dropFirst(8))
        } else if ws.hasPrefix("http://") {
            ws = "ws://" + String(ws.dropFirst(7))
        }
        guard let url = URL(string: "\(ws)/api/remote.mux") else { throw EngineChatError.badBase }
        var req = URLRequest(url: url)
        let ck = cookieHeader(for: url)
        if !ck.isEmpty { req.setValue(ck, forHTTPHeaderField: "Cookie") }
        let task = session.webSocketTask(with: req)
        task.resume()
        socket = task
    }

    private func closeSocket() async {
        observer?.cancel()
        observer = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        observeStreamId = nil
    }

    /// 订阅某个会话的事件流：帧里带 assistant/* —— 正文就在那儿
    private func observe(_ t: (base: String, token: String), sessionId: String) async throws {
        guard let socket = socket else { throw EngineChatError.socketClosed }
        let streamId = "observe-\(UUID().uuidString.prefix(8))"
        observeStreamId = streamId
        let frame: [String: Any] = [
            "type": "open",
            "streamId": streamId,
            "endpoint": "session/observeEvent",
            "payload": ["args": ["request": ["address": ["kind": "session", "sessionId": sessionId]]]]
        ]
        let data = try JSONSerialization.data(withJSONObject: frame)
        guard let text = String(data: data, encoding: .utf8) else { throw EngineChatError.badResponse }
        // 必须是 **text 帧**。引擎那侧（dsh-api-gateway/lib/index.js:432-437）
        // 收到 isBinary 直接 close(1003, "text messages required")，
        // 而它自己发出去的也是 text 帧（同文件 :551-564）
        try await socket.send(.string(text))
    }

    private func interrupt() async {
        guard let t = target, let sid = sessionId else { return }
        _ = try? await rpc("session/cancel", args: ["request": ["sessionId": sid]], base: t.base)
    }

    // MARK: - 收帧

    private func readLoop(_ continuation: AsyncThrowingStream<ChatService.Piece, any Error>.Continuation) async throws {
        guard let socket = socket else { throw EngineChatError.socketClosed }
        while !Task.isCancelled {
            let message = try await socket.receive()
            // 引擎发的是 text 帧；.data 也收着，属于防御
            let data: Data
            switch message {
            case .string(let s): data = Data(s.utf8)
            case .data(let d): data = d
            @unknown default: continue
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let kind = obj["type"] as? String ?? ""

            if kind == "end" { break }
            if kind == "error" {
                let e = obj["error"] as? [String: Any]
                throw EngineChatError.remote(e?["code"] as? String ?? "stream/error",
                                             e?["message"] as? String ?? "事件流出错")
            }
            guard kind == "item", let value = obj["value"] as? [String: Any] else { continue }

            switch value["type"] as? String {
            case "ready":
                // 流已就位
                continue
            case "event":
                if let event = value["event"] as? [String: Any] {
                    if let done = handle(event: event, into: continuation) { if done { return } }
                }
            default:
                continue
            }
        }
    }

    /// 处理一条 SessionWireEvent。返回 true 表示这一轮结束了
    private func handle(event: [String: Any],
                        into continuation: AsyncThrowingStream<ChatService.Piece, any Error>.Continuation) -> Bool? {
        let type = event["type"] as? String ?? ""
        let data = event["data"] as? [String: Any] ?? [:]

        switch type {
        case "assistant/attempt":
            // stream 里是增量分片：text-delta / reasoning-delta / finish
            if let stream = data["stream"] as? [[String: Any]] {
                for entry in stream {
                    guard let chunk = entry["chunk"] as? [String: Any] else { continue }
                    emitChunk(chunk, into: continuation)
                }
            }
            return nil

        case "assistant/message":
            // 整条消息（有些版本只在最后给一次）—— 当成兜底正文。
            // 结构是 { turn, step, message: { content: [...] }, stream: [...] }，
            // 正文在 message.content 里，不在 data.content 上
            if let msg = data["message"] as? [String: Any],
               let content = msg["content"] as? [[String: Any]] {
                for part in content where (part["type"] as? String) == "text" {
                    if let s = part["text"] as? String, !s.isEmpty {
                        continuation.yield(.content(s))
                    }
                }
            }
            return nil

        case "turn/end":
            if let reason = data["reason"] as? [String: Any],
               let err = reason["error"] as? [String: Any] {
                continuation.finish(throwing: EngineChatError.remote(
                    err["code"] as? String ?? "turn/error",
                    err["message"] as? String ?? "这一轮出错了"))
                return true
            }
            return true

        case "turn/cancel":
            return true

        default:
            return nil
        }
    }

    private func emitChunk(_ chunk: [String: Any],
                           into continuation: AsyncThrowingStream<ChatService.Piece, any Error>.Continuation) {
        switch chunk["type"] as? String {
        case "text-delta":
            if let s = chunk["text"] as? String, !s.isEmpty { continuation.yield(.content(s)) }
        case "reasoning-delta":
            if let s = chunk["text"] as? String, !s.isEmpty { continuation.yield(.thinking(s)) }
        default:
            break
        }
    }

    // MARK: - 错误

    enum EngineChatError: LocalizedError {
        case notRunning, badBase, badResponse, socketClosed, noSession, unauthorized, forbidden
        case http(Int)
        case noEndpoint(String)
        case remote(String, String)

        var errorDescription: String? {
            switch self {
            case .notRunning: return "本机引擎还没起来，去「设置 → 引擎」点启动"
            case .badBase: return "引擎地址不对"
            case .badResponse: return "引擎回的不是预期格式"
            case .socketClosed: return "引擎的事件流断开了"
            case .noSession: return "引擎没给会话"
            case .unauthorized: return "引擎不认这张凭证（401）"
            case .forbidden: return "引擎拒绝了这次请求（403）"
            case .http(let c): return "引擎接口出错 \(c)"
            case .noEndpoint(let e): return "引擎上没有这个接口：\(e)"
            case .remote(let code, let msg): return "\(msg)（\(code)）"
            }
        }
    }
}
