import Foundation
import Network

/// 真的探。不是动画：DNS 是真查、端口是真连、HTTP 头是真拿。
/// 每走完一步就回调一条事件，地球那边照着画弧。
///
/// 只做「探测」这一类动作，不做任何利用。
enum ProbeKind: String {
    case scout, probe, brute, load, hit, own, data
}

struct ProbeEvent {
    var tag: String
    var kind: ProbeKind
}

/// 逃逸闭包里改可变状态别用 capture var，编译器会念，以后 Swift 6 还要报错
final class Latch {
    private let lock = NSLock()
    private var done = false
    func once() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

final class Holder<T> {
    var value: T?
}

final class ProbeEngine {

    /// 常见端口，够看个大概，不至于把人家的 IDS 惹毛
    static let ports: [UInt16] = [
        21, 22, 23, 25, 53, 80, 110, 143, 443, 445,
        1433, 1521, 3306, 3389, 5432, 6379, 8080, 8443, 9200, 27017
    ]

    private(set) var running = false
    private var cancelled = false

    /// 状态是跨线程读写的：run 在全局队列里跑，stop 从主线程来。
    /// 裸 var 在 Swift 6 是数据竞争，先上锁
    private let stateLock = NSLock()

    /// 并发上限。20 条 NWConnection 一起开会被 iOS 限流，
    /// 一半连接直接 failed，端口就漏报了。5 条一批稳一点
    private static let batch = 5

    private var isCancelled: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return cancelled
    }

    func stop() {
        stateLock.lock()
        cancelled = true
        running = false
        stateLock.unlock()
    }

    private func beginRun() -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        if running { return false }
        running = true
        cancelled = false
        return true
    }

    /// 主入口。onEvent 会在后台线程回调，用之前自己切主线程。
    func run(host: String,
             onEvent: @escaping (ProbeEvent) -> Void,
             onDone: @escaping (Int) -> Void) {
        guard beginRun() else { return }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            // ---- 1. DNS ----
            onEvent(ProbeEvent(tag: "DNS \(host)", kind: .scout))
            let addrs = Self.resolve(host)
            if self.isCancelled { self.finish(onDone, 0); return }

            if addrs.isEmpty {
                onEvent(ProbeEvent(tag: "DNS 解析失败", kind: .scout))
                self.finish(onDone, 0)
                return
            }
            onEvent(ProbeEvent(tag: "→ \(addrs.prefix(2).joined(separator: " "))", kind: .scout))

            // ---- 2. 端口（分批，不一次全开） ----
            var open: [UInt16] = []
            let lock = NSLock()

            var cursor = 0
            while cursor < Self.ports.count {
                if self.isCancelled { break }
                let slice = Self.ports[cursor..<min(cursor + Self.batch, Self.ports.count)]
                let group = DispatchGroup()
                for port in slice {
                    group.enter()
                    Self.probe(host: host, port: port, timeout: 1.6) { ok in
                        if ok {
                            lock.lock()
                            open.append(port)
                            lock.unlock()
                            onEvent(ProbeEvent(tag: "\(port)/tcp open", kind: .probe))
                        }
                        group.leave()
                    }
                }
                group.wait()
                cursor += Self.batch
            }

            if self.isCancelled { self.finish(onDone, open.count); return }

            if open.isEmpty {
                onEvent(ProbeEvent(tag: "端口全关 / 被挡", kind: .probe))
            }

            // ---- 3. 对 Web 端口抓头 ----
            let webPorts = open.filter { [80, 443, 8080, 8443].contains($0) }
            for p in webPorts.prefix(2) {
                if self.isCancelled { break }
                let scheme = (p == 443 || p == 8443) ? "https" : "http"
                if let banner = Self.httpBanner(host: host, port: p, scheme: scheme) {
                    onEvent(ProbeEvent(tag: "\(p) \(banner)", kind: .scout))
                }
            }

            self.finish(onDone, open.count)
        }
    }

    private func finish(_ onDone: @escaping (Int) -> Void, _ count: Int) {
        stateLock.lock()
        running = false
        stateLock.unlock()
        onDone(count)
    }

    // MARK: - DNS

    static func resolve(_ host: String) -> [String] {
        // C 结构体别手写 memberwise init，字段顺序错一个就是编译错误
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = 0
        hints.ai_protocol = 0

        var res: UnsafeMutablePointer<addrinfo>?
        let rc = getaddrinfo(host, nil, &hints, &res)
        guard rc == 0, let head = res else { return [] }
        defer { freeaddrinfo(head) }

        var out: [String] = []
        var p: UnsafeMutablePointer<addrinfo>? = head
        while let cur = p {
            if let sa = cur.pointee.ai_addr {
                var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, cur.pointee.ai_addrlen, &buf, socklen_t(buf.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let s = String(cString: buf)
                    if !out.contains(s) { out.append(s) }
                }
            }
            p = cur.pointee.ai_next
        }
        return out
    }

    // MARK: - TCP

    static func probe(host: String, port: UInt16,
                      timeout: TimeInterval,
                      done: @escaping (Bool) -> Void) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            done(false)
            return
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)

        // 只准回调一次，NWConnection 的状态回调会重复进来
        let latch = Latch()
        let finish: (Bool) -> Void = { ok in
            guard latch.once() else { return }
            conn.cancel()
            done(ok)
        }

        conn.stateUpdateHandler = { st in
            switch st {
            case .ready:
                finish(true)
            case .failed, .cancelled:
                finish(false)
            case .waiting:
                // 被挡/不可达，等超时兜底
                break
            default:
                break
            }
        }
        conn.start(queue: .global(qos: .userInitiated))

        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
            finish(false)
        }
    }

    // MARK: - HTTP 头

    static func httpBanner(host: String, port: UInt16, scheme: String) -> String? {
        let path = (port == 80 || port == 443) ? "" : ":\(port)"
        guard let url = URL(string: "\(scheme)://\(host)\(path)/") else { return nil }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 6
        cfg.httpAdditionalHeaders = ["User-Agent": "near-probe/1.0"]
        let session = URLSession(configuration: cfg)

        let holder = Holder<String>()
        let sem = DispatchSemaphore(value: 0)

        let task = session.dataTask(with: url) { _, resp, _ in
            if let http = resp as? HTTPURLResponse {
                let server = http.value(forHTTPHeaderField: "Server") ?? ""
                let powered = http.value(forHTTPHeaderField: "X-Powered-By") ?? ""
                var bits = ["HTTP \(http.statusCode)"]
                if !server.isEmpty { bits.append(server) }
                if !powered.isEmpty { bits.append(powered) }
                holder.value = bits.joined(separator: " · ")
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 7)
        session.invalidateAndCancel()

        guard let l = holder.value else { return nil }
        return String(l.prefix(48))
    }
}
