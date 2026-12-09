import Foundation
import Combine

// MARK: - 引擎状态的镜像层

/// App 侧的「引擎状态镜像」：**只读**那一半。
///
/// 为什么要有这一层：
///   App 里原来自己攒了一套本地会话（AppStore.sessions / SessionStore），
///   引擎那边其实也有会话、有标题、有模型 —— 两边各过各的，
///   结果就是引擎里明明叫「回复一个字：好」，列表上全是「新会话」。
///   这里的定位是：引擎是唯一事实源，App 只负责读出来显示、
///   以后再把操作转发过去。本地不保留第二份「应该叫什么」。
///
/// 为什么不塞进 `EngineChatService`：
///   那边跑的是 WebSocket 流 + 工具行，生命周期跟一条一元 RPC 完全不同，
///   而且它现在正在改。会话列表这种拉一次就完的活，单独一条链路最稳：
///   两边并存、互不牵制，cookie 走同一份 `HTTPCookieStorage` 也没冲突。
///
/// 协议（照抓到的真实报文实现，不是猜的）：
///   认证  `GET /connect?token=…&interactions=answer` → 302 + 一张 HttpOnly cookie，
///         之后所有请求带这张 cookie
///   一元  `POST /api/<ns>/<method>`，体是 client-request 信封：
///         `{"type":"client-request","rpcId":"<uuid>","method":"ns/method","payload":{"args":{…}}}`
///         回 server-response 信封：
///         `{"type":"server-response","rpcId":"<同一个>","result":{"ok":true,"value":{…}}}`
///         **失败也是 HTTP 200**，只是 `result.ok == false`，错误在 `result.error.{code,message}`
@MainActor
final class EngineState: ObservableObject {

    static let shared = EngineState()

    // MARK: - 对外状态

    /// 引擎里真实的会话列表，按 updatedAt 从新到旧。空就是引擎真没有会话，
    /// 不是"还没拉" —— 那种情况看 `loading`
    @Published private(set) var sessions: [EngineSessionRow] = []

    /// 最近一次失败的原因。**不静默吞**：引擎没跑、cookie 过期、
    /// 接口 404、引擎自己 result.ok=false，全落这儿给界面兜底
    @Published private(set) var lastError: String?

    @Published private(set) var loading = false

    /// `session/list` 的**原始回包**（整个信封的字符串原文）。
    ///
    /// 留它是因为 items 里到底有哪些字段一开始谁也没验过：
    /// 引擎哪天加/改字段，先看这里就能发现，不用重新抓包。
    /// 会话多的时候这段会很长，只当诊断用，别整段往界面上摆
    @Published private(set) var rawSessionListJSON: String?

    /// 回包里所有 item 出现过的**顶层 key**（并集，按首次出现顺序）。
    ///
    /// 探测用：引擎给每条会话补了什么字段（parentSessionId 之类）会在这儿直接冒出来。
    /// 实测顶层是 sessionId / updatedAt / agentAvailable / formatStatus /
    /// running / blank / cwd / projections，标题不在顶层
    @Published private(set) var sessionItemKeys: [String] = []

    /// `projections.values` 里出现过的 key（并集）。
    ///
    /// 标题、模型、权限、工作目录这些全埋在这一层里 —— 顶层看不见它们。
    /// 实测有 title / modelSelection / agentPreset / permissions /
    /// workingDirectory / tokenUsage / sessionListMetadata 等
    @Published private(set) var sessionProjectionKeys: [String] = []

    /// 可选模型清单。
    ///
    /// **endpoint 未确认，留待下一轮** —— 这只是个容器，谁也别往里猜数据。
    /// 已知线索：`session/list` 的 `projections.values.modelSelection` 里带着
    /// 每条会话的 `lastUsed` / `next`（`{provider, model}`），说明模型信息在引擎里；
    /// 但"引擎支持哪些模型"是另一条接口，本轮不瞎猜地址，宁可不写
    @Published private(set) var models: [String] = []

    private let http = EngineHTTPClient()

    private init() {}

    // MARK: - 读

    /// 拉一次会话列表。
    ///
    /// 不抛错：失败落 `lastError`。界面只管读 `sessions` / `lastError` 两个状态，
    /// 不用在每个调用点写 do/catch
    func refreshSessions() async {
        // 下拉刷新和 onAppear 很容易同时打进来，只让一次在飞，
        // 后到的那次直接返回（前一次的结果马上就会到，不缺这次）
        guard !loading else { return }

        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else {
            // 引擎没起来不是"错误"，但界面得知道为什么列表是空的
            lastError = "引擎没跑（没有 baseUrl / token），会话列表读不到"
            clearSessions()
            return
        }

        loading = true
        defer { loading = false }

        do {
            // `_request` 是**下划线开头**的那个请求描述符，本身是空对象 ——
            // 写成 "request" 引擎会当参数不对
            let reply = try await http.call(base: base,
                                            token: token,
                                            endpoint: "session/list",
                                            args: ["_request": [String: Any]()])
            rawSessionListJSON = reply.text
            let parsed = try Self.parseSessions(reply.value)
            sessions = parsed.rows
            sessionItemKeys = parsed.itemKeys
            sessionProjectionKeys = parsed.projectionKeys
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }
    }

    /// 清掉本地缓存。
    ///
    /// 引擎重启 / 停止时调：上一轮进程的会话 id 在新进程里根本不存在，
    /// 留着只会让界面显示一堆点进去必然失败的行
    func reset() {
        clearSessions()
        models = []
        lastError = nil
        loading = false
        http.forgetAuth()
    }

    /// 模型清单。
    ///
    /// **空壳**：endpoint 还没确认，这一轮只占位，什么请求都不发。
    /// 硬写一个自己猜的地址，等于让调用方以为「拿到空列表 = 引擎没模型」，
    /// 那比不做更糟
    func refreshModels() async {
        // 下一轮补：先确认能列模型的 endpoint（候选是 session/list 之外的
        // 某条 catalog / models 接口），再回来填。眼下留空
    }

    private func clearSessions() {
        sessions = []
        rawSessionListJSON = nil
        sessionItemKeys = []
        sessionProjectionKeys = []
    }

    private static func describe(_ error: Error) -> String {
        if let failure = error as? EngineStateFailure { return failure.message }
        if let urlError = error as? URLError { return "连不上引擎：\(urlError.localizedDescription)" }
        return error.localizedDescription
    }

    // MARK: - 解析

    private struct Parsed {
        var rows: [EngineSessionRow] = []
        var itemKeys: [String] = []
        var projectionKeys: [String] = []
    }

    /// 把 `session/list` 的 `value` 拆成列表行。
    ///
    /// 字段名不写死一个：标题先在 `projections.values.title`（实测在这），
    /// 再退回 item 顶层的 `title`（引擎自己的本地快照会往顶层放一份）。
    /// 两个都没有就是 nil —— **不编默认标题**，那正是老的「全是新会话」的来历
    private static func parseSessions(_ value: Any) throws -> Parsed {
        var out = Parsed()

        let items: [[String: Any]]
        if let dict = value as? [String: Any], let array = dict["items"] as? [[String: Any]] {
            items = array
        } else if let array = value as? [[String: Any]] {
            // 容一手：万一哪天直接回数组，也别整条解析失败
            items = array
        } else {
            throw EngineStateFailure("session/list 的回包里没有 items 数组")
        }

        var seenItemKey = Set<String>()
        var seenProjectionKey = Set<String>()

        for item in items {
            // 字段探测要在「认不出 sessionId」之前做：认不出的行也是证据
            for key in item.keys where seenItemKey.insert(key).inserted {
                out.itemKeys.append(key)
            }
            let values = (item["projections"] as? [String: Any])?["values"] as? [String: Any]
            if let values = values {
                for key in values.keys where seenProjectionKey.insert(key).inserted {
                    out.projectionKeys.append(key)
                }
            }

            guard let sid = (item["sessionId"] as? String) ?? (item["id"] as? String),
                  !sid.isEmpty else { continue }

            let rawTitle = (values?["title"] as? String) ?? (item["title"] as? String)
            let title = (rawTitle?.isEmpty == false) ? rawTitle : nil

            let stamp = number(item["updatedAt"]).map(epochSeconds)
            out.rows.append(EngineSessionRow(id: sid, title: title, updatedAt: stamp))
        }

        // 字典的 key 顺序本来就不稳定，不排一下的话每次刷新数组都会「变化」，
        // 平白触发一轮界面重算
        out.itemKeys.sort()
        out.projectionKeys.sort()

        out.rows.sort { a, b in
            switch (a.updatedAt, b.updatedAt) {
            // 时间相同的两条按 id 排，免得每次刷新顺序乱跳（list 的 diff 会抖）
            case let (l?, r?): return l == r ? a.id < b.id : l > r
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.id < b.id
            }
        }
        return out
    }

    /// JSONSerialization 把布尔也桥成 NSNumber，别把 `true` 当时间戳读
    private static func number(_ any: Any?) -> Double? {
        guard let any = any, !(any is Bool) else { return nil }
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s) }
        return nil
    }

    /// 引擎给的是 `Date.now()` 的**毫秒**（实测 1796780114583）。
    /// 1e11 秒已经是公元 5138 年，正常会话时间不可能到那儿，
    /// 所以超过它的一律按毫秒折成秒 —— 上层拿到的统一是 Unix 秒
    private static func epochSeconds(_ raw: Double) -> Double {
        raw > 100_000_000_000 ? raw / 1000 : raw
    }
}

// MARK: - 列表行

/// 引擎里的一条会话在列表里的样子。
///
/// 只放引擎**真的给了**的字段：没标题就是 nil，不在结构里编「新会话」。
/// 要加字段（running / blank / parentSessionId 之类）就往这儿加，
/// 别在视图里另外算一套
struct EngineSessionRow: Identifiable, Equatable {

    /// 引擎的 sessionId，形如 `session-55eb9fee-bfbb-4f90-9e8d-bb2e1619aa45`。
    /// 点进去、订阅、改名都要用它
    let id: String

    /// 引擎给这条会话起的标题（`projections.values.title`）。没起过就是 nil
    var title: String?

    /// Unix **秒**，已经从引擎的毫秒折算过；引擎没给就是 nil
    var updatedAt: Double?

    /// 列表上显示什么。引擎没给标题就老实说没有 ——
    /// 这比显示「新会话」可信，至少能让主人知道「引擎那边这条还没标题」
    var displayTitle: String {
        guard let title = title, !title.isEmpty else { return "（无标题会话）" }
        return title
    }

    /// 排序和"今天/更早"的格式化都走这个。nil 就是引擎没给时间
    var updatedDate: Date? {
        updatedAt.map { Date(timeIntervalSince1970: $0) }
    }
}

// MARK: - 最小 HTTP 客户端

/// 只干一件事：把一条一元 RPC 发出去、把信封拆开。
///
/// 自己写一份而不是复用 `EngineChatService`：那份正在被改，
/// 而且它带着 WebSocket、工具行、会话绑定一堆状态，这里一样都用不上
private final class EngineHTTPClient {

    struct Reply {
        let value: Any
        let text: String
    }

    private let session: URLSession
    /// 已经握过手的引擎地址。引擎重启换了端口，这个就对不上了，得重握
    private var authedBase: String?
    /// 自己留一份 cookie header：`HTTPCookieStorage` 里查不到时兜底
    private var cachedCookie = ""

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        cfg.waitsForConnectivity = false
        // 跟 EngineChatService 共用同一份 cookie 存储。两边都往里写、各存各的
        // header，不会打架：cookie 名里带 authority 哈希，不同端口互不覆盖
        cfg.httpCookieStorage = HTTPCookieStorage.shared
        cfg.httpShouldSetCookies = true
        cfg.httpCookieAcceptPolicy = .always
        session = URLSession(configuration: cfg)
    }

    func call(base: String, token: String, endpoint: String, args: [String: Any]) async throws -> Reply {
        try await authorize(base: base, token: token, force: false)
        do {
            return try await post(base: base, endpoint: endpoint, args: args)
        } catch EngineStateFailure.unauthorized {
            // 引擎重启过、端口却复用了：base 没变，手里那张 cookie 其实已经作废。
            // 上面"base 一样就跳过握手"会一直短路，于是永远 401 ——
            // 所以这里强制重握一次再放行
            try await authorize(base: base, token: token, force: true)
            return try await post(base: base, endpoint: endpoint, args: args)
        }
    }

    /// 引擎重启 / 停止：这台的身份缓存作废。
    ///
    /// **不删 `HTTPCookieStorage` 里的 cookie**：它按 domain 存，不分端口，
    /// 删了会把同域其它实例（桌面版那个）的登录态一起干掉；重新握手时新 cookie 会盖掉旧的
    func forgetAuth() {
        authedBase = nil
        cachedCookie = ""
    }

    // MARK: 认证

    private func authorize(base: String, token: String, force: Bool) async throws {
        if !force, authedBase == base, !cookieHeader(base: base).isEmpty { return }

        guard var comps = URLComponents(string: base) else {
            throw EngineStateFailure("引擎地址不是合法 URL：\(base)")
        }
        comps.path = "/connect"
        comps.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "interactions", value: "answer")
        ]
        guard let url = comps.url else {
            throw EngineStateFailure("拼不出握手地址：\(base)")
        }

        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // 302 会自动跟到 ./api/remote.mux（跟过去 404 也无所谓）——
        // 这一趟要的只是响应头上那张 HttpOnly cookie
        let (_, resp) = try await session.data(for: req)

        if cookieHeader(base: base).isEmpty, let http = resp as? HTTPURLResponse {
            // 兜一层：cookie 没自动进共享存储时，自己从 Set-Cookie 拆出来塞进去
            storeCookies(from: http, url: url)
        }

        let header = cookieHeader(base: base)
        guard !header.isEmpty else {
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            throw EngineStateFailure("握手没拿到会话 cookie（引擎回了 HTTP \(code)），token 可能是旧的")
        }
        authedBase = base
        cachedCookie = header
    }

    private func storeCookies(from http: HTTPURLResponse, url: URL) {
        for (field, value) in http.allHeaderFields {
            guard (field as? String)?.lowercased() == "set-cookie",
                  let text = value as? String else { continue }
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": text], for: url) {
                HTTPCookieStorage.shared.setCookie(cookie)
            }
        }
    }

    /// 先查共享存储（cookie 会续期，以存储里的为准），查不到用自己那份
    private func cookieHeader(base: String) -> String {
        if let url = URL(string: base) {
            let cookies = HTTPCookieStorage.shared.cookies(for: url) ?? []
            if !cookies.isEmpty {
                return cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            }
        }
        return cachedCookie
    }

    // MARK: 一元调用

    private func post(base: String, endpoint: String, args: [String: Any]) async throws -> Reply {
        guard let url = URL(string: Self.join(base, "/api/\(endpoint)")) else {
            throw EngineStateFailure("引擎地址不是合法 URL：\(base)")
        }

        let body: [String: Any] = [
            "type": "client-request",
            "rpcId": UUID().uuidString,
            "method": endpoint,
            "payload": ["args": args]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // 引擎的信任栅栏：同 authority 的 Origin 放行，不带 Origin 也放行，
        // 跨站 Origin / sec-fetch-site: cross-site 会 403。所以干脆不带 ——
        // 自己加一个 Origin 反而可能因为拼接不一致被拒
        let cookie = cookieHeader(base: base)
        if !cookie.isEmpty {
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw EngineStateFailure("回包不是 HTTP 响应")
        }

        switch http.statusCode {
        case 200:
            break
        case 401:
            throw EngineStateFailure.unauthorized
        case 403:
            throw EngineStateFailure.http(403, "引擎拒了这个来源（Origin / sec-fetch-site）")
        case 404:
            throw EngineStateFailure.http(404, "引擎没有 \(endpoint) 这个接口")
        default:
            throw EngineStateFailure.http(http.statusCode,
                                          HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
        }

        let text = String(decoding: data, as: UTF8.self)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw EngineStateFailure("HTTP 200 但回包不是 JSON（前 120 字：\(Self.prefix(text))）")
        }
        guard let result = obj["result"] as? [String: Any] else {
            throw EngineStateFailure("回包里没有 result（收的可能是别的 rpcId 的帧）")
        }

        if let ok = result["ok"] as? Bool, ok {
            return Reply(value: result["value"] ?? [String: Any](), text: text)
        }

        // 失败也走 HTTP 200，错误藏在 result.error 里 —— 这里必须显式抛，
        // 不然调用方会以为拿到的是空列表
        let err = result["error"] as? [String: Any]
        let code = err?["code"] as? String ?? "unknown"
        let message = err?["message"] as? String ?? "引擎没接受这个调用"
        throw EngineStateFailure.remote(code: code, message: message)
    }

    private static func join(_ base: String, _ path: String) -> String {
        var trimmed = base
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed + path
    }

    private static func prefix(_ text: String) -> String {
        text.count <= 120 ? text : String(text.prefix(120))
    }
}

// MARK: - 错误

/// 镜像层的错误。每条都带中文说明 —— `lastError` 是直接往界面上摆的，
/// 默认的 "The operation couldn't be completed (Near.… error 3.)" 谁也读不懂
private enum EngineStateFailure: LocalizedError {

    case unauthorized
    case badEnvelope(String)
    case http(Int, String)
    case remote(code: String, message: String)
    case other(String)

    /// 方便写 `throw EngineStateFailure("……")`
    init(_ text: String) {
        self = .other(text)
    }

    var message: String {
        switch self {
        case .unauthorized:
            return "引擎不认这张 cookie（401），握手可能已经过期"
        case .badEnvelope(let why):
            return "回包不像 Typert 响应：\(why)"
        case .http(let code, let why):
            return "引擎回 HTTP \(code)：\(why)"
        case .remote(let code, let message):
            return "引擎拒绝了这次调用（\(code)）：\(message)"
        case .other(let text):
            return text
        }
    }

    var errorDescription: String? { message }
}
