import Foundation
import Network

// MARK: - App 自己的 MCP 服务

/// near 在本地起的一个 MCP server，让引擎那边的 AI 能**感知**和**指挥**这个 App。
///
/// 为什么要这一层：
///   引擎跑在同一个进程里，但它看不见 App 这边的东西 —— 角色现在什么表情、
///   攻击地图上亮着哪台机器、这一屏是哪条会话。反过来，AI 也没法决定
///   「这一下我该笑还是该皱眉」。两边各干各的。
///
/// 走的是引擎自己认的 MCP（`dsh-mcp-client` 用官方 SDK 的
/// `StreamableHTTPClientTransport`），所以只要这边是标准 MCP server，
/// 在 `mcp-manager.servers` 里登记一条 `streamable-http` 就能接上。
///
/// 协议面（只实现用得上的几个）：
///   `initialize`                → 回 capabilities.tools + serverInfo
///   `notifications/initialized` → 204，不用回 body
///   `tools/list`                → 工具清单
///   `tools/call`                → 执行，回 content 数组
///   `ping`                      → 空结果
///
/// 不实现 SSE 流式：这几个工具都是「问一句答一句」，单次 JSON 响应就够，
/// SDK 那边也接受。
final class NearMCPServer {

    static let shared = NearMCPServer()

    /// 起来之后的监听端口（没起来是 0）。
    /// 写它的地方是 listener 那条后台队列，读它的地方是主线程（MCP 工具、日志），
    /// 不加锁就是一次真实的数据竞争
    private let lock = NSLock()
    private var _port: UInt16 = 0
    private(set) var port: UInt16 {
        get { lock.lock(); defer { lock.unlock() }; return _port }
        set { lock.lock(); defer { lock.unlock() }; _port = newValue }
    }
    /// 引擎那边登记时用的完整地址
    var endpoint: String { "http://127.0.0.1:\(port)/mcp" }
    var isRunning: Bool { listener != nil && port != 0 }

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "near.mcp.server")

    private init() {}

    // MARK: 生命周期

    /// 起在 127.0.0.1 的随机端口上。
    ///
    /// 只监听本机：引擎和 App 在同一个进程里，用不着对外开任何东西。
    func start() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            // `NWListener` 没有「告诉我绑哪个地址」的参数，绑回环只能走
            // `requiredLocalEndpoint`：这么设了之后 listener 只会在 127.0.0.1 上接客，
            // 局域网里别人扫不到这个端口
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback),
                                                              port: .any)
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            l.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    // 不抓 `l`：抓了就形成 listener → handler → listener 的环，
                    // 这个 listener 这辈子都释放不掉
                    guard let p = self.listener?.port?.rawValue else {
                        NSLog("near-mcp: ready 了但拿不到端口，endpoint 会停在 :0")
                        return
                    }
                    self.port = p
                    NSLog("near-mcp: listening on \(self.endpoint)")
                case .failed(let e):
                    NSLog("near-mcp: listener failed \(e)")
                    self.stop()
                default:
                    break
                }
            }
            // 先挂上再 start：`.ready` 是在队列上异步触发的，反过来的话
            // 有可能在 `listener` 还是 nil 的时候就进 ready 分支
            listener = l
            l.start(queue: queue)
        } catch {
            NSLog("near-mcp: 起不来 \(error)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = 0
    }

    // MARK: 连接

    private func accept(_ conn: NWConnection) {
        // 弱捕获：conn → handler → conn 本身就是一个环，强捕获的话这条连接
        // 永远释放不掉（连接一多就是内存缓慢上涨）
        conn.stateUpdateHandler = { [weak conn] state in
            switch state {
            case .failed, .cancelled:
                conn?.cancel()
            default:
                break
            }
        }
        conn.start(queue: queue)
        readRequest(conn, buffer: Data())
    }

    /// 一个请求的上限。不设的话「一直发 header 不发结尾」就能把内存吃干净
    private static let maxRequestBytes = 1 << 20

    /// 读到完整的 HTTP 请求（头 + Content-Length 指定的 body）再处理。
    /// 只支持 POST：MCP 的 Streamable HTTP 客户端就是 POST。
    private func readRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, isDone, error in
            guard let self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }
            var data = buffer
            if let chunk { data.append(chunk) }

            guard data.count <= Self.maxRequestBytes else {
                self.reply(conn, status: 500, json: ["error": "request too large"])
                return
            }

            // 头还没收全：TCP 分片到达是常态，接着收
            guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else {
                if isDone { conn.cancel() } else { self.readRequest(conn, buffer: data) }
                return
            }

            let headData = data[data.startIndex..<headerEnd.lowerBound]
            let headText = String(decoding: headData, as: UTF8.self)
            let lines = headText.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else { conn.cancel(); return }

            let parts = requestLine.split(separator: " ")
            let method = parts.first.map(String.init) ?? ""
            var contentLength = 0
            for line in lines.dropFirst() {
                guard line.lowercased().hasPrefix("content-length:") else { continue }
                // 按第一个冒号切。原来用 `split(":").joined()`，header 值里再出现冒号
                // （时间戳、URL 这类）就会被拼掉
                if let colon = line.firstIndex(of: ":") {
                    // 显式包一层 String：Substring 上的 Foundation 方法不要凭印象用
                    let value = String(line[line.index(after: colon)...])
                        .trimmingCharacters(in: .whitespaces)
                    contentLength = Int(value) ?? 0
                }
            }

            let bodyStart = headerEnd.upperBound
            let haveBody = data.distance(from: bodyStart, to: data.endIndex)
            if haveBody < contentLength {
                // body 还没到齐（分片到达），接着收
                if isDone { conn.cancel() } else { self.readRequest(conn, buffer: data) }
                return
            }
            let bodyData = data[bodyStart..<data.index(bodyStart, offsetBy: contentLength)]

            if method != "POST" {
                // GET / DELETE 这些 MCP 也用，但我们没实现 SSE 流，直接告诉它没有
                self.reply(conn, status: 405, json: ["error": "only POST is supported"])
                return
            }

            self.handle(body: Data(bodyData)) { responseData, status in
                self.reply(conn, status: status, raw: responseData)
            }
        }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 405: return "Method Not Allowed"
        case 500: return "Internal Server Error"
        default:  return "OK"
        }
    }

    private func reply(_ conn: NWConnection, status: Int, json: [String: Any]) {
        reply(conn, status: status, raw: Self.encode(json))
    }

    /// 一律 `Connection: close`。
    ///
    /// 原来按请求的 `Connection: keep-alive` 决定关不关连接，但「不关」之后**没有**
    /// 继续 `receive` 下一个请求 —— 客户端复用这条连接就会一直挂到超时，后面所有
    /// 工具调用跟着一起哑。MCP 一次调用一个 POST，重开连接的开销可以忽略。
    private func reply(_ conn: NWConnection, status: Int, raw: Data?) {
        let body = raw ?? Data()
        // 204/202 按规范不带 body，也就不该带 Content-Length / Content-Type
        let hasBody = status != 204 && status != 202
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        if hasBody {
            head += "Content-Type: application/json; charset=utf-8\r\n"
            head += "Content-Length: \(body.count)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        if hasBody { out.append(body) }
        conn.send(content: out, completion: .contentProcessed { [weak conn] _ in
            conn?.cancel()
        })
    }

    // MARK: MCP 协议

    /// 处理一个 JSON-RPC 消息。回调的 Data 为 nil 表示「这条不用回 body」，
    /// 同时给出该用的 HTTP 状态码（通知按规范是 202）。
    private func handle(body: Data, done: @escaping (Data?, Int) -> Void) {
        // 两步解包。写成 `try? jsonObject(...) as? [String: Any]` 的话，`try?` 的作用域
        // 覆盖到整个 `as?` 表达式，结果会是**双重可选**，`guard let` 只剥掉一层，
        // 后面的 obj 仍然是可选的，`obj["id"]` 直接编译不过
        guard let raw = try? JSONSerialization.jsonObject(with: body),
              let obj = raw as? [String: Any] else {
            done(Self.encode(Self.rpcError(id: nil, code: -32700, message: "parse error")), 200)
            return
        }
        let id = obj["id"]
        let method = obj["method"] as? String ?? ""

        // 通知（没有 id）：按 MCP 规范回 202 且不带 body
        if id == nil || method.hasPrefix("notifications/") {
            done(nil, 202)
            return
        }

        switch method {
        case "initialize":
            // protocolVersion 回显客户端给的：SDK 校验版本，回错会被拒
            let requested = (obj["params"] as? [String: Any])?["protocolVersion"] as? String
            done(Self.encode(Self.rpcResult(id: id, result: [
                "protocolVersion": requested ?? "2025-06-18",
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "near", "version": "1.0.0"]
            ])), 200)

        case "ping":
            done(Self.encode(Self.rpcResult(id: id, result: [String: Any]())), 200)

        case "tools/list":
            done(Self.encode(Self.rpcResult(id: id, result: ["tools": Self.toolList])), 200)

        case "tools/call":
            let params = obj["params"] as? [String: Any] ?? [:]
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            NearMCPTools.run(name, args: args) { text, isError in
                done(Self.encode(Self.rpcResult(id: id, result: [
                    "content": [["type": "text", "text": text]],
                    "isError": isError
                ])), 200)
            }

        default:
            done(Self.encode(Self.rpcError(id: id, code: -32601,
                                           message: "method not found: \(method)")), 200)
        }
    }

    private static func rpcResult(id: Any?, result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result]
    }

    private static func rpcError(id: Any?, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id ?? NSNull(),
         "error": ["code": code, "message": message]]
    }

    private static func encode(_ obj: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    // MARK: 工具清单

    private static var toolList: [[String: Any]] {
        func tool(_ name: String, _ desc: String, _ props: [String: Any], required: [String]) -> [String: Any] {
            ["name": name,
             "description": desc,
             "inputSchema": ["type": "object", "properties": props, "required": required]]
        }
        let str: [String: Any] = ["type": "string"]
        return [
            tool("character_express", "换 near 里那个角色的表情。可用名从 character_status 里看。",
                 ["name": str], required: ["name"]),
            tool("character_motion", "播一个动作（伸手、点头这类）。",
                 ["name": str], required: ["name"]),
            tool("character_emotion", "直接给一个情绪标签，角色会用它自己的方式演出来。",
                 ["tag": str], required: ["tag"]),
            tool("character_state", "把角色的运行状态切过去：idle / thinking / writing / fail。",
                 ["key": str], required: ["key"]),
            tool("character_status", "读角色现在的状态：模型、表情、动作、尺寸、是否在显示。", [:], required: []),
            tool("app_context", "读 App 这边的上下文：会话名、当前模型、连接状态、工作目录。", [:], required: []),
            tool("map_focus", "把攻击可视化地图的目标切成某台主机（地图页会重新加载）。",
                 ["host": str], required: ["host"]),
            tool("map_snapshot", "读攻击地图当前状态：模式、是否就绪、是否暂停、本机与目标的位置、两点距离（km）。",
                 [:], required: [])
        ]
    }
}

// MARK: - 工具实现

/// 每条工具都跳到主线程执行 —— 它们摸的全是 UI 那边的对象。
///
/// 拿不到对象时**如实说拿不到**，不要假装成功：AI 会当真，然后做出错误判断。
enum NearMCPTools {

    static func run(_ name: String,
                    args: [String: Any],
                    done: @escaping (String, Bool) -> Void) {
        Task { @MainActor in
            switch name {
            case "character_express":
                guard let n = args["name"] as? String, !n.isEmpty else {
                    done("缺少参数 name", true); return
                }
                guard let bridge = Live2DBridge.shared else {
                    done("角色还没挂上（Live2D 视图没加载），现在改不了表情", true); return
                }
                bridge.send("window.dshNear && dshNear.expression('\(escape(n))')") { result in
                    switch boolResult(result) {
                    case .some(true):
                        done("表情换成 \(n) 了", false)
                    case .some(false):
                        done("没有叫 \(n) 的表情，角色没认下来", true)
                    case .none:
                        done("Live2D 页面还没加载好，expression 没执行", true)
                    }
                }

            case "character_motion":
                guard let n = args["name"] as? String, !n.isEmpty else {
                    done("缺少参数 name", true); return
                }
                guard let bridge = Live2DBridge.shared else {
                    done("角色还没挂上，现在播不了动作", true); return
                }
                bridge.send("window.dshNear && dshNear.motion('\(escape(n))')") { result in
                    switch boolResult(result) {
                    case .some(true):
                        done("播了 \(n)", false)
                    case .some(false):
                        done("没有叫 \(n) 的动作，角色没认下来", true)
                    case .none:
                        done("Live2D 页面还没加载好，motion 没执行", true)
                    }
                }

            case "character_emotion":
                guard let t = args["tag"] as? String, !t.isEmpty else {
                    done("缺少参数 tag", true); return
                }
                guard let bridge = Live2DBridge.shared else {
                    done("角色还没挂上，现在换不了情绪", true); return
                }
                bridge.send("window.dshNear && dshNear.emotion('\(escape(t))')") { result in
                    switch boolResult(result) {
                    case .some(true):
                        done("情绪切成 \(t)", false)
                    case .some(false):
                        done("情绪 \(t) 角色没认下来", true)
                    case .none:
                        done("Live2D 页面还没加载好，emotion 没执行", true)
                    }
                }

            case "character_state":
                guard let k = args["key"] as? String, !k.isEmpty else {
                    done("缺少参数 key", true); return
                }
                // 原来这里是 `AppStore.shared?.pump(...)` 然后无条件回报「切好了」——
                // 句柄为 nil 时什么都没发生，AI 却以为切过去了
                guard let s = AppStore.shared else {
                    done("App 状态没就绪，切不了状态", true); return
                }
                s.pump(.state(k))
                done("状态切成 \(k)", false)

            case "character_status":
                guard let s = AppStore.shared else { done("App 状态没就绪", true); return }
                let payload: [String: Any] = [
                    "characters": s.role.character.rawValue,
                    "model": s.modelTitle,
                    "expressions": s.expressions,
                    "motions": s.motions,
                    "runningState": s.stateKey,
                    "busy": s.busy,
                    "showing": s.showCharacter,
                    "faceMode": s.faceMode
                ]
                done(jsonText(payload), false)

            case "app_context":
                guard let s = AppStore.shared else { done("App 状态没就绪", true); return }
                let payload: [String: Any] = [
                    "sessionName": s.sessionName,
                    "engineSessionId": s.sessionId,
                    "model": s.modelTitle,
                    "connection": s.engineConnection.label,
                    "workspace": s.currentWorkspace,
                    "items": s.items.count
                ]
                done(jsonText(payload), false)

            case "map_focus":
                guard let host = args["host"] as? String, !host.isEmpty else {
                    done("缺少参数 host", true); return
                }
                guard let bridge = MapBridge.shared else {
                    done("攻击地图没打开，现在移不了焦点", true); return
                }
                // 网页侧暴露的名字是 `window.__setTarget`，而且它是**整页重载**
                // （换 `?target=` 重新加载）。原来写的 `dshMap.focus(...)` 在
                // map.html 里根本不存在，`&&` 一短路就什么都不做，却被回报成
                // 「焦点移过去了」。这里不带 completion：页面一跳转，这次
                // evaluateJavaScript 会被取消，拿到的一定是空结果
                bridge.call("window.__setTarget && (window.__setTarget('\(escape(host))'), true)")
                done("已让地图切到 \(host)（地图页会重新加载）", false)

            case "map_snapshot":
                guard let bridge = MapBridge.shared else {
                    done("攻击地图没打开", true); return
                }
                // `window.__snapshot()` 是同步返回对象的，WebKit 会桥成 [String: Any]。
                // 原来是发个不带回调的 `dshMap.snapshot()` 然后回「已请求」—— 既没这个
                // 函数，也从没打算读返回值
                bridge.call("window.__snapshot && window.__snapshot()") { result in
                    guard let snap = result as? [String: Any], !snap.isEmpty else {
                        done("地图页还没加载好（或没暴露 __snapshot），拿不到快照", true)
                        return
                    }
                    done(jsonText(snap), false)
                }

            default:
                done("没有这个工具：\(name)", true)
            }
        }
    }

    /// JS 的 true/false 过 WebKit 桥回来是 NSNumber，`as? Bool` 认；
    /// `undefined` / `null`（页面没加载好、`&&` 短路）拿到的是 nil
    private static func boolResult(_ v: Any?) -> Bool? {
        v as? Bool
    }

    /// JS 字符串字面量里的单引号/反斜杠要转义，不然卡死一整行脚本
    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            // 这两个是 JS 里的行终止符：混进字符串字面量会让整行脚本解析断掉
            .replacingOccurrences(of: "\u{2028}", with: " ")
            .replacingOccurrences(of: "\u{2029}", with: " ")
    }

    private static func jsonText(_ obj: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return "{}" }
        return s
    }
}
