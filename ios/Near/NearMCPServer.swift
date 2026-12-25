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
    var isRunning: Bool { port != 0 }

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "near.mcp.server")

    private init() {}

    // MARK: 生命周期

    /// **固定端口。** 主人原话：「每次重新进软件端口都会换，ai 还要扫描才行」。
    ///
    /// 以前绑的是 `port: .any` —— 系统每次给一个随机的空闲端口，于是：
    ///   · 引擎那边登记的 `http://127.0.0.1:<port>/mcp` 每次重开 App 就作废
    ///   · 得等 `NearMCPRegister.sync` 重跑一轮，模型才知道新地址
    ///   · 中间那段时间模型手上的工具全是死的（连都连不上）
    ///
    /// 现在固定一个高位端口。**只用 1024 以上的私有段**，避开系统保留。
    /// 万一被别的进程占了（极少），顺着往上试几个，仍然固定在那一段里 ——
    /// 关键是「同一台设备重启 App 之后大概率还是同一个号」
    private static let preferredPorts: [UInt16] = [47831, 47832, 47833, 47834, 47835]

    /// 上次成功用的端口。存 UserDefaults：下次启动先试它，命中率最高
    private static let lastPortKey = "near.mcp.port"

    func start() {
        queue.async { self.startOnQueue() }
    }

    private func startOnQueue() {
        guard listener == nil else { return }
        // **上次成功过的那个无条件排第一。**
        //
        // 原来这里的条件是 `!candidates.contains(last)` —— 意思是「上次那个号
        // 不在固定列表里才排前面」。可它十有八九就在列表里（47831~47835），
        // 于是每次都被丢掉、又从 47831 试起：上次绑 47833、这次绑 47831，
        // 那条 UserDefaults 记录等于白存。**"我记了端口"和"端口不漂"在这里分了家**
        //
        // 顺带把溢出挡住：原写法 `UInt16(Int)` 在值 > 65535 时是**崩溃**，不是 nil
        let stored = UserDefaults.standard.integer(forKey: Self.lastPortKey)
        let last = (stored > 0 && stored <= Int(UInt16.max)) ? UInt16(stored) : 0
        var candidates = Self.preferredPorts
        if last > 0 {
            candidates.removeAll { $0 == last }
            candidates.insert(last, at: 0)
        }
        tryListen(candidates, index: 0)
    }

    /// 顺着候选端口试。**失败就试下一个，全失败才认输** ——
    /// 以前只试一次（`.any` 不会失败），改成固定端口之后必须处理「被占用」
    private func tryListen(_ candidates: [UInt16], index: Int) {
        guard index < candidates.count else {
            NSLog("near-mcp: 候选端口全被占用，MCP 服务起不来")
            return
        }
        let wanted = candidates[index]
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            // 绑指定端口。`requiredLocalEndpoint` 同时保证只监听回环，
            // 局域网里别人扫不到
            //
            // **不许用 `?? .any` 兜底。** 候选表是编译期常量，`rawValue` 为 nil
            // 只可能是表被写坏了；兜到 `.any` 就是「悄悄退回随机端口」——
            // 症状跟端口漂移一模一样，还更难查。宁可跳过这个候选
            guard let endpointPort = NWEndpoint.Port(rawValue: wanted) else {
                NSLog("near-mcp: 候选端口 \(wanted) 不合法，跳过")
                tryListen(candidates, index: index + 1)
                return
            }
            params.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: .ipv4(.loopback),
                port: endpointPort
            )
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            l.stateUpdateHandler = { [weak self, weak l] state in
                guard let self, let l, self.listener === l else { return }
                switch state {
                case .ready:
                    guard let p = l.port?.rawValue else {
                        NSLog("near-mcp: ready 了但拿不到端口，endpoint 会停在 :0")
                        return
                    }
                    self.port = p
                    // **记下来**：下次启动先试它，省一轮
                    UserDefaults.standard.set(Int(p), forKey: Self.lastPortKey)
                    NSLog("near-mcp: listening on \(self.endpoint)")
                    // **端口定了就立刻重登记一次。**
                    //
                    // 以前只有 `NearApp` 那条启动链会登记一次 —— 那意味着
                    // 「端口变了但登记没跟上」时，引擎那边拿着一个死地址，
                    // 模型手上的工具全都连不上（主人说的「每次重进端口都换，
                    // ai 还要扫描才行」）。
                    //
                    // 放到 `ready` 里做，两个好处：
                    //   · 端口是真拿到了才登记（不会写进一个 0）
                    //   · 端口换号（被占用试下一个）时，这里会自动跟着改
                    Task { @MainActor in
                        await NearMCPRegister.ensureRegistered()
                    }
                case .failed(let e):
                    NSLog("near-mcp: 端口 \(wanted) 起不来（\(e)），试下一个")
                    self.port = 0
                    l.cancel()
                    self.listener = nil
                    // **换下一个候选端口重试**。这是 `.any` 改成固定端口之后
                    // 必须补的一步：原来永远不会失败，现在会
                    self.tryListen(candidates, index: index + 1)
                default:
                    break
                }
            }
            // 先挂上再 start：`.ready` 是在队列上异步触发的，反过来的话
            // 有可能在 `listener` 还是 nil 的时候就进 ready 分支
            listener = l
            l.start(queue: queue)
        } catch {
            NSLog("near-mcp: 端口 \(wanted) 建 listener 失败（\(error)），试下一个")
            tryListen(candidates, index: index + 1)
        }
    }

    func stop() {
        queue.async {
            self.port = 0
            self.listener?.cancel()
            self.listener = nil
        }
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
    /// **刻意写得很短。** 这段话进每一轮请求的上下文（工具定义 + 系统提示都排在
    /// 历史前面，改一个字就断缓存），所以只留模型**不看就会犯错**的三条：
    ///   ① 是工具不是命令、别去 shell 找
    ///   ② 公开名带 `mcp__near-local__` 前缀
    ///   ③ 权限没给时该怎么跟用户说
    ///
    /// 砍掉的：Node 沙箱跑在 App 里、碰不到 deviceInfo/getprop/IMEI 那段。
    /// 那些它自己一探就明白，而且真探了也不会有后果 —— 不值得每轮付一次钱。
    ///
    /// **作用范围**：只进「用到这个 MCP server 的会话」，不是全局系统提示词
    /// （以前误写 `workspace/AGENTS.md` 那次是全局的，连普通闲聊都被要求「提目标」）
    static var instructions: String {
        // **每一句都要挣自己的位置。** 这段话进每一轮请求的上下文，
        // 而且排在历史前面 —— 改一个字就断缓存。只留不写就必犯错的东西
        //
        // **主人问过：「你想过没有，ai 知不知道自己能用？每次都要我引导」。**
        // 想过，而且上一版是错的：说明里只讲"怎么调"，没讲"你有什么"。
        // 模型看见「These tools read this iPhone」并不能推出自己手里到底有哪几条 ——
        // 它只能靠 `tools/list`，而那个在上下文里排在很远的地方，
        // 一忙起来就当不存在，然后去 shell 里找命令。
        //
        // 现在把**当前表里的工具名直接列出来**（从 `NearAbilityRegistry` 现取，
        // 不手抄 —— 手抄必然跟实现分家）。这几十个字节买的是「它不用被提醒」
        //
        // 12-21 按鱼袋改成设备入口：tools/list 只剩 `device` 一条（37 条常驻工具的描述
        // 每轮都在最前面烧 token，而且一改就整段 prompt cache 失效）。
        // 名字不再写进这里 —— 要看去 `device` 不带参数（模型想看才花）。
        let full = """
            You have one MCP tool for this iPhone: `mcp__near-local__device`. It runs in the app, \
            not in your bash sandbox. Call `device` with no arguments to get the capability list \
            (name — what it does — params), then `device(name, args)` to run one.

            1. Call them as `mcp__near-local__device` (it's the only one). No `phone_info` command exists, \
            and "not in PATH" proves nothing.
            2. **Call the tool directly — never hand-roll an HTTP client.** A script that \
            POSTs `/mcp` costs two extra turns and proves nothing.
            3. **One call per intent, not per item.** For several at once use `character_apply`.
            4. "No permission" means the user must grant it in Settings → 能力 → 系统权限. \
            Say so; don't retry until they confirm.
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
        NearAbilityRegistry.exposed.map { $0.json }
    }
}

// MARK: - 工具分发

/// 分发就一件事：查表。
///
/// 名字、说明、参数、实现全在 `NearAbilityRegistry` 里，这个文件不再存第二份。
/// 以前是「清单在这儿、实现在那儿」，加一个工具要改两处。
enum NearMCPTools {

    /// 单次工具调用的超时。
    ///
    /// **以前这里是无限等。** `done` 交出去之后这个函数就不管了：没有 Task
    /// 超时、没有计时器。后果：
    ///   · 引擎侧先超时 → 模型收到「工具失败」，而 App 侧几十秒后又把结果
    ///     done 回去，落到已经 close 的 conn 上静默丢掉
    ///   · 用户看到工具行永远转圈，一整个 NWConnection 被占着
    ///
    /// 已知会慢的两条：`location_current`（等授权 45 秒 + 室内再等 10 秒）、
    /// `photo_latest`（`isNetworkAccessAllowed` 开了，iCloud 原图可能几十秒）。
    /// 20 秒是个折中：够绝大多数工具跑完，也不至于让模型干等。
    static let callTimeout: TimeInterval = 20

    static func run(_ name: String,
                    args: [String: Any],
                    done: @escaping (String, Bool) -> Void) {
        // 表里没有，就是真的没有这个能力 —— 模型本来也看不见它
        guard let ability = NearAbilityRegistry.find(name) else {
            done("没有这个工具：\(name)", true)
            return
        }
        // 能力摸的全是 UI 那边的对象，统一跳主线程
        // `done` 包成 `NearReply`：它是引用类型，能被逃逸闭包捕获，
        // 而且里面已经做成了**一次性**，所以超时抢答和真结果不会双回
        let a = NearArgs(args)
        let reply = NearReply(done)
        let deadline = name
        Task { @MainActor in
            ability.run(a, reply)
        }
        // 抢答器：到点还没回过就替它回一条超时
        Task {
            try? await Task.sleep(nanoseconds: UInt64(callTimeout * 1_000_000_000))
            guard reply.isPending else { return }
            reply("超时：\(deadline) 没在 \(Int(callTimeout)) 秒内返回。"
                + "它可能还在后台跑（比如等系统授权），但这轮先别等它了。", true)
        }
    }
}
