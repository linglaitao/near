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
            var result: [String: Any] = [
                "protocolVersion": requested ?? "2025-06-18",
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "Near", "version": "1.0.0"]
            ]
            // **`instructions` 是唯一能单独喂给模型的通道。**
            //
            // 引擎会把它拼成 `### MCP server: near-local\n\n<instructions>`
            // 塞进模型上下文（`dsh-mcp-client/lib/index.js:727`）——
            // 而且**只对这个 server 生效**，不像 `workspace/AGENTS.md`
            // 那样污染所有会话（那条以前踩过，普通聊天上来就被要求"提目标"）。
            //
            // 为什么必须有这一段：模型拿到 `phone_info` 这名字，真的会跑去
            // shell 里找同名可执行文件，找不到就回主人「命令不存在、工具列表无此项」。
            // 它不知道那是自己能调的工具。这段话就是替它把这件事说清
            result["instructions"] = Self.instructions
            done(Self.encode(Self.rpcResult(id: id, result: result)), 200)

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

    /// 引擎那边的上限（`dsh-mcp-client/lib/index.js:517` 的默认值 32768）。
    ///
    /// **超了不是「只丢这段说明」，是整个 server 连不上**：`:729` 直接
    /// `throw new Error(... exceed maxInstructionBytes)`，然后那条 generation
    /// 在 catch 里被关掉。也就是说 models 写长一句话，代价是**全部工具消失**。
    /// 所以这里自己留一大截余量，超了就截断 —— 我宁可少说两句，
    /// 也绝不能让工具因为一段说明而不可用
    private static let instructionBudget = 8_000

    /// **给模型看的一段自述。** 引擎在 `initialize` 之后会把它拼进上下文。
    ///
    /// 这段话是拿主人的真实抱怨换来的：模型收到「读一下手机信息」，跑去 shell 里
    /// 找 `phone_info` 可执行文件，PATH 里没有就回主人「命令不存在、工具列表无此项」，
    /// 还顺手猜是不是鸿蒙 ArkTS 的 deviceInfo 模块 —— 全错。**它手上就有这个工具。**
    ///
    /// 所以这几句必须写死：
    ///   1. 这是工具，不是命令，别去 shell 找
    ///   2. 引擎给它的名字带前缀 `mcp__near-local__`
    ///   3. PATH 里没有 ≠ 不存在
    ///   4. 它跑在用户 iPhone 上的一个 Node 沙箱里，**碰不到手机硬件**，
    ///      要硬件数据只能调这些工具
    ///
    /// 不写这些，它每次都会先绕一圈 shell 再回来跟主人道歉。
    /// **注意作用范围**：这段话只进「用到这个 MCP server 的会话」的上下文，
    /// 不是全局系统提示词 —— 跟以前误写 `workspace/AGENTS.md` 那次的污染
    /// 不是一回事（那次连普通闲聊都被要求「提目标」）
    static var instructions: String {
        let full = """
            This server gives you tools that reach the iPhone the app is running on. \
            They run inside the native app, not in your sandbox.

            Read this before you answer anything about the device, the calendar, \
            the clipboard, photos, music, or location:

            1. These are TOOL CALLS, not shell commands. Do not run `bash`/`which`/`ls` \
            looking for an executable with the same name. There is no `phone_info` binary \
            and there never will be — the capability is the tool, nothing else.
            2. Their model-facing names carry the prefix `mcp__near-local__`. For example \
            the tool whose short name is `phone_info` is called \
            `mcp__near-local__phone_info`. Use that full name.
            3. "Not in PATH" proves nothing here. Your `PATH` is a stripped sandbox path \
            (`/usr/bin:/bin`). Device facts are simply not visible from the shell.
            4. You are a Node process inside the app's own sandbox. You cannot read \
            `deviceInfo`, `batteryInfo`, `getprop`, IMEI, the serial number, or the \
            screen resolution directly — no such API is injected, and guessing is worse \
            than saying you do not know.
            5. When a device question comes in, call the matching tool first and answer \
            from its output. If the tool is missing from your list, say exactly that: \
            "that tool is not registered" — not "the command does not exist".
            6. These tools may need a one-time system permission. If a tool answers \
            "no permission", tell the user to grant it in the app: Settings → 能力 → \
            系统权限.
            """
        guard full.utf8.count > instructionBudget else { return full }
        // **按字节截，不是按字符。** `prefix(n)` 数的是 Character ——
        // 中文一个字 3 字节，按字符截到 8000 会变成两万多字节，还是超。
        // 逐字符累加字节数，超了就停，这样绝不会把一个 UTF-8 序列切半
        var used = 0
        var out = ""
        for ch in full {
            let n = String(ch).utf8.count
            if used + n > instructionBudget { break }
            out.append(ch)
            used += n
        }
        return out + "\n(truncated)"
    }

    /// 工具清单**不写在这个文件里** —— 从 `NearAbilityRegistry` 现生成。
    ///
    /// 以前这 8 条是手抄的：名字、说明、参数写在这儿，实现写在下面
    /// `NearMCPTools` 那个 switch 里，两份东西各抄一遍。加一个工具要改两处，
    /// 抄错一个字就是「说明里有、代码里没有」，比它根本不会这个工具还糟。
    ///
    /// 现在只有一个来源：**表里没有的能力，模型根本看不见它** ——
    /// 不是「调用失败」，是「这事它不会」。
    private static var toolList: [[String: Any]] {
        NearAbilityRegistry.all.map { $0.json }
    }
}

// MARK: - 工具分发

/// 分发就一件事：查表。
///
/// 名字、说明、参数、实现全在 `NearAbilityRegistry` 里，这个文件不再存第二份。
/// 以前是「清单在这儿、实现在那儿」，加一个工具要改两处。
enum NearMCPTools {

    static func run(_ name: String,
                    args: [String: Any],
                    done: @escaping (String, Bool) -> Void) {
        // 表里没有，就是真的没有这个能力 —— 模型本来也看不见它
        guard let ability = NearAbilityRegistry.find(name) else {
            done("没有这个工具：\(name)", true)
            return
        }
        // 能力摸的全是 UI 那边的对象，统一跳主线程
        // `done` 包成 `NearReply`：它是引用类型，能被逃逸闭包捕获
        let a = NearArgs(args)
        let reply = NearReply(done)
        Task { @MainActor in
            ability.run(a, reply)
        }
    }
}
