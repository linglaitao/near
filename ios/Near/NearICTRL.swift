#if NEAR_LEGACY_PAIRING
import Foundation
import CryptoKit
import Security

// MARK: - iCTRL 客户端（协议 v1）
//
// 照 `ictrl_rpc.py` 原样抄的，不是重新发明。三条要害：
//
//   1. **配对**只做一次：X25519 换出 32 字节的 `key`，设备那边把它拿自己的
//      私钥包起来（`token_ct`），我们解出来存进钥匙串。
//   2. **每次调用**用 `key` 派生两把一次性的：
//        k_enc = HMAC(key, "ictrl-v1|enc-req" ‖ nonce)
//        k_mac = HMAC(key, "ictrl-v1|mac"     ‖ nonce)
//      请求体用 PRF-CTR 密钥流盖掉，再对整个信封算 MAC。
//   3. **响应**方向换标签重来一遍（`enc-resp` / `resp`），同一个 nonce。
//
// 全程只有 HMAC-SHA256 和 X25519，CryptoKit 两样都有，不用引任何第三方。
//
// 设备在本机回环上（`127.0.0.1:8200`）：near 和它跑在同一台 iPhone 上，
// 不需要局域网、不需要外挂，也不需要 Accessibility 那套权限——
// 那是设备那边的事，这边只是发 HTTP。

// MARK: - 一把钥匙

struct ICTRLCredentials {
    /// 32 字节，配对换出来的那把
    let key: Data
    /// 4 字节，`sha256(key)` 的头四个，用来给设备认人
    let tok: Data
    /// 设备的稳定 id（`/whoami` 给的）
    var deviceId: String?
    /// 设备名，界面上显示用
    var deviceName: String?
    /// 上次用的地址
    var host: String

    var tokHex: String { tok.map { String(format: "%02x", $0) }.joined() }
}

// MARK: - 客户端

/// 无状态：钥匙从钥匙串现读，别在内存里留副本
enum ICTRLClient {

    /// 默认地址。设备把服务开在回环上
    static let defaultHost = "127.0.0.1:8200"
    static var selectedHost: String {
        UserDefaults.standard.string(forKey: "near.phone.host") ?? defaultHost
    }
    static let pairingHelp = "在目标 iPhone 上打开 iCTRL，点 Start Server，或启动 iCTRLUITests-Runner。回到 Near 点「测试控制服务」，提示未配对时再点「配对」。"

    // MARK: 存钥匙

    private static func storeKey(_ host: String) -> String { "ictrl.cred.\(host)" }

    /// 读。拿不到就是没配对过 —— 这时候要如实说，不要假装能调
    static func load(_ host: String) -> ICTRLCredentials? {
        guard let raw = Keychain.shared.get(storeKey(host)),
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let keyHex = obj["key"] as? String,
              let key = Data(hexString: keyHex),
              key.count == 32,
              let tokHex = obj["tok"] as? String,
              let tok = Data(hexString: tokHex),
              tok.count == 4 else { return nil }
        return ICTRLCredentials(key: key,
                                tok: tok,
                                deviceId: obj["deviceId"] as? String,
                                deviceName: obj["deviceName"] as? String,
                                host: host)
    }

    private static func save(_ c: ICTRLCredentials) throws {
        let obj: [String: Any] = [
            "key": c.key.hexString,
            "tok": c.tok.hexString,
            "deviceId": c.deviceId ?? "",
            "deviceName": c.deviceName ?? ""
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8),
              Keychain.shared.set(text, for: storeKey(c.host)) else {
            throw NearPhoneFailure("设备已响应，但无法将 iCTRL 配对记录存入本机钥匙串。")
        }
    }

    static func forget(_ host: String) -> Bool {
        Keychain.shared.delete(storeKey(host))
    }

    static func hasKey(_ host: String) -> Bool { load(host) != nil }

    // MARK: 探活

    /// `GET /whoami` → `{device_id, name, …}`。
    /// 轮询只关心有没有身份，设置页还需要区分网络、HTTP 和协议错误。
    static func whoami(_ host: String, timeout: TimeInterval = 5) async -> [String: Any]? {
        try? await serviceIdentity(host, timeout: timeout)
    }

    static func serviceIdentity(_ host: String, timeout: TimeInterval) async throws -> [String: Any] {
        guard let url = URL(string: "http://\(host)/whoami") else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = timeout
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else {
            throw ICTRLError.badPayload("/whoami 返回 HTTP \(http.statusCode)，请核对服务与端口")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = obj["device_id"] as? String, !id.isEmpty else {
            throw ICTRLError.badPayload("/whoami 未提供有效设备 ID，请核对控制服务版本")
        }
        return obj
    }

    // MARK: 配对

    enum ICTRLError: LocalizedError {
        case serverUnreachable
        case refused(Int, String)
        case badPayload(String)
        case macMismatch
        case notPaired

        var errorDescription: String? {
            switch self {
            case .serverUnreachable:
                return "near 手机控制服务未响应，已保留配对记录。\(ICTRLClient.pairingHelp)"
            case .refused(let code, let body):
                return "设备拒了这次请求（\(code)）：\(body)"
            case .badPayload(let s):
                return "设备回的包里缺东西：\(s)"
            case .macMismatch:
                return "响应的签名对不上，这份数据不采信"
            case .notPaired:
                return "本机没有 near 手机控制配对记录。\(ICTRLClient.pairingHelp)"
            }
        }
    }

    /// 配对。**会卡住等手机上点「允许」**，所以别在主线程等结果
    ///
    /// 设备那边把我们给的公钥拿自己的私钥做一次 X25519，推出同一把共享密钥，
    /// 再把真正的 key 包在 `token_ct` 里送回来。整个过程没有明文 key 上过网络
    static func pair(host: String,
                     clientName: String,
                     timeout: TimeInterval = 90) async throws -> ICTRLCredentials {
        let priv = Curve25519.KeyAgreement.PrivateKey()
        let pub = priv.publicKey.rawRepresentation

        let payload: [String: Any] = [
            "client_name": clientName,
            "pub": pub.base64EncodedString()
        ]
        let (status, resp) = await post(host: host, path: "/pair", obj: payload, timeout: timeout)
        guard status != 0 else { throw ICTRLError.serverUnreachable }
        guard status == 200 else {
            throw ICTRLError.refused(status, textOf(resp))
        }
        guard let pubB64 = resp["pub"] as? String,
              let devicePub = Data(base64Encoded: pubB64),
              devicePub.count == 32,
              let ctHex = resp["token_ct"] as? String,
              let tokenCT = Data(hexString: ctHex),
              tokenCT.count == 32 else {
            throw ICTRLError.badPayload("pub / token_ct")
        }

        let deviceKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: devicePub)
        let shared = try priv.sharedSecretFromKeyAgreement(with: deviceKey)
        let sharedData = shared.withUnsafeBytes { Data($0) }

        // k_wrap = HMAC(shared, "ictrl-pair" ‖ 我们的公钥 ‖ 设备的公钥)
        var wrapInput = Data(Labels.pair.utf8)
        wrapInput.append(pub)
        wrapInput.append(devicePub)
        let kWrap = authMac(sharedData, wrapInput)
        // pad = HMAC(k_wrap, "ictrl-wrap")，长度正好 32，跟 token_ct 一样
        let pad = authMac(kWrap, Data(Labels.wrap.utf8))

        var key = Data(count: 32)
        for i in 0..<32 { key[i] = tokenCT[i] ^ pad[i] }

        var creds = ICTRLCredentials(key: key,
                                     tok: Data(SHA256.hash(data: key).prefix(4)),
                                     deviceId: nil,
                                     deviceName: nil,
                                     host: host)

        // 顺手把设备身份问一下，界面要显示它是谁
        if let info = await whoami(host) {
            creds.deviceId = info["device_id"] as? String
            creds.deviceName = info["name"] as? String
        }
        try Task.checkCancellation()
        try save(creds)
        return creds
    }

    // MARK: 调用

    /// 一次带信封的 JSON-RPC。返回解出来的响应对象
    static func call(_ host: String,
                     method: String,
                     params: [String: Any] = [:],
                     timeout: TimeInterval = 60,
                     rpcId: Int = 1) async throws -> [String: Any] {
        guard let creds = load(host) else { throw ICTRLError.notPaired }

        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
            "id": rpcId
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            throw ICTRLError.badPayload("请求体不是合法 JSON")
        }

        var nonce = Data(count: 16)
        // 系统的 CSPRNG。**返回值要查** —— 失败时 `Data(count:)` 是全零，
        // MAC 仍然自洽，但设备端如果做 nonce 去重/防重放，会直接 401，
        // 而错误信息完全看不出是因为随机数拿不到
        let rng = nonce.withUnsafeMutableBytes { buf -> Int32 in
            guard let p = buf.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, 16, p)
        }
        guard rng == errSecSuccess else {
            throw ICTRLError.badPayload("拿不到随机数，这次请求没发出去")
        }
        let ts = Int(Date().timeIntervalSince1970)

        let kEnc = authMac(creds.key, concat(Data(Labels.encReq.utf8), nonce))
        let kMac = authMac(creds.key, concat(Data(Labels.mac.utf8), nonce))
        let ct = keystreamXOR(key: kEnc, nonce: nonce, data: bodyData)

        // signed = "v1" ‖ tok ‖ ts(8 大端) ‖ nonce ‖ ct
        var signed = Data("v1".utf8)
        signed.append(creds.tok)
        signed.append(be64(UInt64(ts)))
        signed.append(nonce)
        signed.append(ct)
        let tag = authMac(kMac, signed)

        let envelope: [String: Any] = [
            "v": 1,
            "tok": creds.tokHex,
            "ts": ts,
            "nonce": nonce.hexString,
            "ct": ct.base64EncodedString(),
            "tag": tag.hexString
        ]

        let (status, resp) = await post(host: host, path: "/rpc", obj: envelope, timeout: timeout)
        guard status != 0 else { throw ICTRLError.serverUnreachable }
        guard status == 200 else { throw ICTRLError.refused(status, textOf(resp)) }

        guard let respCTB64 = resp["ct"] as? String,
              let respCT = Data(base64Encoded: respCTB64),
              let respTagHex = resp["tag"] as? String else {
            throw ICTRLError.badPayload("ct / tag")
        }

        // 响应盖在同一个 nonce 上，方向换一套标签
        let expect = authMac(kMac, concat(Data("resp".utf8), nonce, respCT))
        guard expect.hexString == respTagHex.lowercased() else {
            throw ICTRLError.macMismatch
        }
        let kEncResp = authMac(creds.key, concat(Data(Labels.encResp.utf8), nonce))
        let plain = keystreamXOR(key: kEncResp, nonce: nonce, data: respCT)
        guard let obj = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else {
            throw ICTRLError.badPayload("响应解出来不是 JSON")
        }

        // 解出来的是**完整的 JSON-RPC 响应**。在这儿就把 `result` 拆掉，
        // 不往上抛整包 —— 调用方要的是结果，不是信封。
        //
        // 这条以前踩过：截图那版直接在顶层找 `data`，而它在 `result.data` 里，
        // 于是永远取不到、永远报「响应里没有 data」。层级错一层，功能整个哑掉
        if let err = obj["error"] as? [String: Any] {
            throw ICTRLError.refused(0, textOf(err))
        }
        return (obj["result"] as? [String: Any]) ?? obj
    }

    // MARK: 常用几个

    /// 设备信息（电量、型号、系统版本这类）
    static func deviceInfo(_ host: String) async throws -> [String: Any] {
        try await call(host, method: "device_info")
    }

    /// 点一下。坐标是屏幕点坐标
    static func tap(_ host: String, x: Int, y: Int) async throws -> [String: Any] {
        try await call(host, method: "tap", params: ["x": x, "y": y])
    }

    /// 启动一个 App
    static func launchApp(_ host: String, bundleId: String) async throws -> [String: Any] {
        try await call(host, method: "launch_app", params: ["bundle": bundleId])
    }

    /// 截图。默认 JPEG（体积小几倍，走信封加密时差距很明显）
    ///
    /// 参数跟 Python 版对齐：`format` + `scale` + `quality`。少给的话，
    /// 设备端要是对缺省值严格校验就会 400，而且报错看着跟截图无关
    static func screenshot(_ host: String,
                           format: String = "jpeg",
                           scale: Double = 2.0,
                           quality: Double = 0.6,
                           timeout: TimeInterval = 60) async throws -> Data {
        var params: [String: Any] = ["format": format, "scale": scale]
        if format == "jpeg" { params["quality"] = quality }

        // `call` 已经把 `result` 拆掉了，这里拿到的就是结果本身
        let result = try await call(host, method: "screenshot", params: params, timeout: timeout)

        // `data` 是主路径；`image` 那份是防设备改字段名。两种都宽容解 base64：
        // 几 MB 的图要是被折行输出，严格的 `Data(base64Encoded:)` 会直接给 nil
        for key in ["data", "image"] {
            if let b64 = result[key] as? String,
               let d = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) {
                return d
            }
        }
        throw ICTRLError.badPayload("截图结果里既没有 data 也没有 image：\(textOf(result))")
    }

    // MARK: 底层

    private enum Labels {
        static let mac = "ictrl-v1|mac"
        static let encReq = "ictrl-v1|enc-req"
        static let encResp = "ictrl-v1|enc-resp"
        static let pair = "ictrl-pair"
        static let wrap = "ictrl-wrap"
    }

    private static func post(host: String,
                             path: String,
                             obj: [String: Any],
                             timeout: TimeInterval) async -> (Int, [String: Any]) {
        guard let url = URL(string: "http://\(host)\(path)"),
              let body = try? JSONSerialization.data(withJSONObject: obj) else {
            return (0, ["error": ["message": "地址或请求体不合法"]])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        req.timeoutInterval = timeout
        guard let (data, resp) = try? await URLSession.shared.data(for: req) else {
            return (0, ["error": ["message": "连不上 \(host)"]])
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        return (code, json)
    }

    private static func textOf(_ obj: [String: Any]) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: d, encoding: .utf8) else { return "{}" }
        return String(s.prefix(200))
    }

    /// 自己的名字别叫 `HMAC` —— 那会和 CryptoKit 的 `HMAC<SHA256>` 撞，
    /// 调用点看着像同一个东西，出事很难查
    private static func authMac(_ key: Data, _ data: Data) -> Data {
        let mac = CryptoKit.HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))
        return Data(mac)
    }

    /// PRF-CTR：`keystream_i = HMAC(key, nonce ‖ be32(i))`，i 从 0 数
    ///
    /// 跟 Python 那份一字不差。截图那种几 MB 的响应整段走这儿，
    /// 所以别在这里做多余的事
    private static func keystreamXOR(key: Data, nonce: Data, data: Data) -> Data {
        guard !data.isEmpty else { return Data() }
        let sk = SymmetricKey(data: key)
        var stream = Data()
        stream.reserveCapacity(data.count + 32)
        var counter: UInt32 = 0
        while stream.count < data.count {
            var input = nonce
            var be = counter.bigEndian
            input.append(withUnsafeBytes(of: &be) { Data($0) })
            let block = CryptoKit.HMAC<SHA256>.authenticationCode(for: input, using: sk)
            stream.append(contentsOf: block)
            counter &+= 1
        }
        var out = [UInt8](data)
        let s = [UInt8](stream)
        for i in 0..<out.count { out[i] ^= s[i] }
        return Data(out)
    }

    private static func concat(_ parts: Data...) -> Data {
        var d = Data()
        for p in parts { d.append(p) }
        return d
    }

    private static func be64(_ v: UInt64) -> Data {
        var be = v.bigEndian
        return withUnsafeBytes(of: &be) { Data($0) }
    }
}

// MARK: - 小扩展

private extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }

    init?(hexString: String) {
        let s = hexString.hasPrefix("0x") ? String(hexString.dropFirst(2)) : hexString
        guard s.count % 2 == 0 else { return nil }
        var out = Data(capacity: s.count / 2)
        var idx = s.startIndex
        while idx < s.endIndex {
            let next = s.index(idx, offsetBy: 2)
            guard let b = UInt8(s[idx..<next], radix: 16) else { return nil }
            out.append(b)
            idx = next
        }
        self = out
    }
}

#endif
