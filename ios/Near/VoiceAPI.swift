import Foundation

struct VoiceFailure: LocalizedError {
    let reason: String
    init(_ reason: String) { self.reason = reason }
    var errorDescription: String? { reason }
}

// 正常以 task-finished 为准。仅当最后的任务帧丢失时，才用逐句回执核实音频是否收全。
struct LingqueSynthesis {
    private(set) var audio = Data()
    private var index = 0
    private var endedAt = 0
    private var endedText = ""
    private var inSentence = false
    private var awaitingAudio = false
    private var valid = true

    mutating func result(_ payload: [String: Any]?) {
        guard valid, !awaitingAudio,
              let output = payload?["output"] as? [String: Any],
              let sentence = output["sentence"] as? [String: Any],
              sentence["index"] as? Int == index else { valid = false; return }
        switch output["type"] as? String {
        case "sentence-begin" where !inSentence:
            inSentence = true
        case "sentence-synthesis" where inSentence:
            awaitingAudio = true
        case "sentence-end" where inSentence:
            guard let text = output["original_text"] as? String, audio.count > endedAt else {
                valid = false
                return
            }
            endedText += text
            endedAt = audio.count
            index += 1
            inSentence = false
        default: valid = false
        }
    }

    mutating func append(_ bytes: Data) {
        if !awaitingAudio { valid = false }
        awaitingAudio = false
        audio.append(bytes)
    }

    func covers(_ text: String) -> Bool {
        valid && !inSentence && !awaitingAudio && endedAt > 0 && endedAt == audio.count &&
        endedText.filter { !$0.isWhitespace } == text.filter { !$0.isWhitespace }
    }
}

/// 一次合成只读一次配置。换服务、重试或切到下一段都不会混用两家的 Key。
struct NearVoiceConfig {
    static let lingqueURL = "wss://convai-platform.aliyuncs.com/api-ws/v1/inference"
    static let lingqueHTTP = "https://convai-platform.aliyuncs.com/v1/tts/synthesize"
    static let lingqueLimit = 2000
    static let minimaxURL = "https://api.minimax.cn/v1/t2a_v2"
    private static let kindKey = "near.tts.api.kind"
    private static let originalKindKey = "near.tts.api.originalKind"
    static var kind: String {
        let stored = UserDefaults.standard.string(forKey: kindKey)?.lowercased() ?? ""
        return ["minimax", "lingque"].contains(stored) ? stored : "openai"
    }

    let provider: String
    var address = ""
    var key = ""
    var model = ""
    var voice = ""

    // 升级前的四个键继续归原服务，切换接口不会把原 Key 发送到另一个平台。
    private func slot(_ field: String) -> String {
        let original = UserDefaults.standard.string(forKey: Self.originalKindKey) ?? Self.kind
        return "near.tts.api." + field + (provider == original ? "" : "." + provider)
    }

    static func load(_ provider: String) throws -> NearVoiceConfig {
        var config = NearVoiceConfig(provider: provider)
        let defaults = UserDefaults.standard
        config.address = defaults.string(forKey: config.slot("url")) ?? ""
        config.model = defaults.string(forKey: config.slot("model")) ?? ""
        config.voice = defaults.string(forKey: config.slot("voice")) ?? ""
        do {
            config.key = try Keychain.shared.checkedValue(config.slot("key")) ?? ""
        } catch {
            throw VoiceFailure("无法读取语音 Key，钥匙串错误 \((error as NSError).code)")
        }
        config.normalize()
        return config
    }

    static var apiKey: String { (try? load(kind).key) ?? "" }

    mutating func normalize() {
        address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        voice = voice.trimmingCharacters(in: .whitespacesAndNewlines)
        key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.lowercased().hasPrefix("bearer ") {
            key = String(key.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    mutating func save() throws {
        normalize()
        _ = try endpoint()
        guard Keychain.shared.set(key, for: slot("key")) else {
            throw VoiceFailure("钥匙串写入失败，语音设置未更改")
        }
        let defaults = UserDefaults.standard
        if defaults.string(forKey: Self.originalKindKey) == nil {
            defaults.set(Self.kind, forKey: Self.originalKindKey)
        }
        defaults.set(address, forKey: slot("url"))
        defaults.set(model, forKey: slot("model"))
        defaults.set(voice, forKey: slot("voice"))
        defaults.set(provider, forKey: Self.kindKey)
    }

    var usesSystem: Bool { provider == "openai" && address.isEmpty }

    static var savedVoiceName: String {
        switch kind {
        case "lingque": return "伶鹊"
        case "minimax": return "MiniMax"
        default:
            let config = NearVoiceConfig(provider: "openai")
            let url = UserDefaults.standard.string(forKey: config.slot("url")) ?? ""
            return url.isEmpty ? NearSpeaker.currentVoiceName : "OpenAI 兼容"
        }
    }

    func endpoint() throws -> URL? {
        if usesSystem { return nil }
        let ws = provider == "lingque"
        // 朗读和试听拿到的是整段文本。只有官方默认地址（含旧配置）走同步合成，
        // 不把用户自建代理的 Key 或文本发往另一个服务。
        if ws && (address.isEmpty || address == Self.lingqueURL || address == Self.lingqueHTTP) {
            guard !key.contains(where: { $0.isWhitespace }) else { throw VoiceFailure("请检查伶鹊 Key") }
            return URL(string: Self.lingqueHTTP)
        }
        let fallback = Self.minimaxURL
        guard var parts = URLComponents(string: address.isEmpty ? fallback : address),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              let scheme = parts.scheme?.lowercased(),
              (ws ? scheme == "wss" : ["https", "http"].contains(scheme)) else {
            throw VoiceFailure(ws ? "伶鹊可留空使用官方整段合成，或填写自定义 wss 地址" : "请填写有效的 HTTP 或 HTTPS 语音接口地址")
        }
        guard !key.contains(where: { $0.isWhitespace }) else {
            throw VoiceFailure("API Key 中间不能包含空格或换行")
        }
        // 只补域名和版本根目录。代理的完整自定义路径和查询参数原样保留。
        let path = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if ws {
            if path.isEmpty { parts.path = "/api-ws/v1/inference" }
        } else if path.isEmpty || path == "v1" || path.hasSuffix("/v1") {
            let base = path.isEmpty ? "/v1" : "/" + path
            parts.path = base + (provider == "minimax" ? "/t2a_v2" : "/audio/speech")
        }
        guard let url = parts.url else { throw VoiceFailure("无法解析语音接口地址") }
        return url
    }

    // 合成接口有单次长度上限，按句切开，不能只读长消息的前半段。
    static func segments(_ text: String, limit: Int = 3600) -> [String] {
        var result: [String] = []
        var part = ""
        var length = 0
        for character in text {
            let size = String(character).utf16.count
            if !part.isEmpty, length + size > limit || (length >= limit * 2 / 3 && "。！？.!?\n".contains(part.last ?? " ")) {
                result.append(part)
                part = ""
                length = 0
            }
            part.append(character)
            length += size
        }
        if !part.isEmpty { result.append(part) }
        return result
    }

    func request(_ text: String, url: URL, pace: Double = 1) throws -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 60)
        if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        } else if provider != "openai" || url.host?.lowercased() == "api.openai.com" {
            throw VoiceFailure("请填写该语音服务的 API Key")
        }
        if provider == "lingque" {
            guard !voice.isEmpty else { throw VoiceFailure("伶鹊需要平台音色 ID") }
            if url.absoluteString == Self.lingqueHTTP {
                guard text.utf16.count <= Self.lingqueLimit else { throw VoiceFailure("伶鹊单段超过 2000 字符") }
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let input: [String: Any] = ["text": text, "voice": voice, "format": "wav",
                                            "sample_rate": 24000, "rate": pace]
                request.httpBody = try JSONSerialization.data(withJSONObject: ["input": input])
            }
            return request
        }

        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any]
        if provider == "minimax" {
            guard !voice.isEmpty else { throw VoiceFailure("请填写 MiniMax 的 voice_id") }
            body = ["model": model.isEmpty ? "speech-2.8-hd" : model,
                    "text": text, "stream": false, "output_format": "hex",
                    "voice_setting": ["voice_id": voice, "speed": 1, "vol": 1, "pitch": 0] as [String: Any],
                    "audio_setting": ["sample_rate": 32000, "bitrate": 128000, "format": "mp3", "channel": 1] as [String: Any]]
        } else {
            body = ["model": model.isEmpty ? "tts-1" : model,
                    "voice": voice.isEmpty ? "alloy" : voice, "input": text, "response_format": "mp3"]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    // 官方同步接口返回 output.audio.url。签名地址本身已授权，下载请求绝不带合成 Key。
    func lingqueDownload(_ data: Data, status: Int, text: String) throws -> URLRequest {
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200, let output = body?["output"] as? [String: Any],
              let audio = output["audio"] as? [String: Any], let raw = audio["url"] as? String,
              let url = URL(string: raw), url.scheme == "https", url.user == nil, url.password == nil,
              url.host?.lowercased().hasSuffix(".aliyuncs.com") == true else {
            let code = body?["code"] as? String ?? "未返回有效的音频链接"
            throw VoiceFailure(detail("HTTP \(status) · \(code)", text: text))
        }
        return URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
    }

    static func completeWAV(_ data: Data, status: Int) -> Bool {
        playableWAV(data, status: status) != nil
    }

    // 伶鹊整段合成也会返回流式 WAV 头。只有下载长度能独立核对时才补写占位值。
    static func playableWAV(_ data: Data, status: Int, expectedBytes: Int64 = -1) -> Data? {
        let count = data.count
        guard status == 200, count >= 44, count <= Int(UInt32.max),
              expectedBytes < 0 || expectedBytes == Int64(count) else { return nil }
        func tag(_ offset: Int, _ name: String) -> Bool {
            let i = data.startIndex + offset
            return data[i..<(i + 4)].elementsEqual(name.utf8)
        }
        func number(_ offset: Int, _ bytes: Int = 4) -> Int {
            (0..<bytes).reduce(0) { $0 | (Int(data[data.startIndex + offset + $1]) << ($1 * 8)) }
        }
        guard tag(0, "RIFF"), tag(8, "WAVE") else { return nil }
        let riff = number(4)
        var frameBytes = 0
        var offset = 12
        while offset + 8 <= count {
            let length = number(offset + 4)
            let start = offset + 8
            if tag(offset, "data") {
                // 试听实测 RIFF=0x7fffffbf，data=0x7fffff9b，两者都不是实际字节数。
                let placeholder = riff == 0x7fffffbf && length == 0x7fffff9b
                if placeholder && expectedBytes < 0 { return nil }
                let bytes = placeholder ? count - start : length
                guard frameBytes > 0, bytes > 0, bytes <= count - start,
                      bytes % frameBytes == 0 else { return nil }
                if !placeholder && riff + 8 == count { return data }
                // 正常 data 块按自己的边界截取，不把附加块或尾字节当成音频。
                var wav = Data(data.prefix(start + bytes))
                func writeSize(_ value: Int, at index: Int) {
                    for i in 0..<4 { wav[index + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
                }
                writeSize(wav.count - 8, at: 4)
                writeSize(bytes, at: offset + 4)
                return wav
            }
            guard length <= count - start else { return nil }
            if tag(offset, "fmt ") {
                guard length >= 16, number(start, 2) == 1, number(start + 4) > 0,
                      number(start + 14, 2) == 16 else { return nil }
                frameBytes = number(start + 12, 2)
                guard frameBytes == number(start + 2, 2) * 2 else { return nil }
            }
            offset = start + length + (length % 2)
        }
        return nil
    }

    // 仅向界面展示脱敏的错误字段。日志不写回包、请求正文、地址或密钥。
    func detail(_ raw: String, text: String) -> String {
        var value = raw
        for secret in [key, text] where !secret.isEmpty {
            value = value.replacingOccurrences(of: secret, with: "…")
        }
        value = value.replacingOccurrences(of: #"(?i)(?:bearer\s+|sk-)[^\s,]+"#,
                                           with: "…", options: .regularExpression)
        return String(value.prefix(160)).replacingOccurrences(of: "\n", with: " ")
    }

    func audio(_ data: Data, status: Int, mime: String?, text: String) throws -> Data {
        let httpOK = (200..<300).contains(status)
        let isJSON = mime?.contains("json") == true || data.prefix(64).first(where: { $0 > 32 }) == 123
        if !httpOK || isJSON || provider == "minimax" {
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let base = json["base_resp"] as? [String: Any] ?? [:]
            let code = base["status_code"].map { String(describing: $0) } ?? "0"
            if code != "0" {
                let message = base["status_msg"] as? String ?? ""
                throw VoiceFailure(detail("MiniMax \(code) · \(message)", text: text))
            }
            let error = json["error"] as? [String: Any] ?? [:]
            let reason = error["message"] as? String ?? json["message"] as? String
                ?? json["error"] as? String ?? json["detail"] as? String
            if !httpOK || (json["error"] != nil && !(json["error"] is NSNull)) {
                let why = reason ?? [401: "请检查 Key", 403: "没有权限", 404: "请检查合成路径和模型",
                                     429: "请检查额度或请求频率"][status] ?? "请求失败"
                throw VoiceFailure(detail("HTTP \(status) · \(why)", text: text))
            }
            let payload = json["data"] as? [String: Any]
            if provider == "minimax" {
                guard let hex = payload?["audio"] as? String, let bytes = Self.hexData(hex) else {
                    throw VoiceFailure("MiniMax 未返回有效的 data.audio 十六进制音频")
                }
                return bytes
            }
            let encoded = json["audio"] as? String ?? payload?["audio"] as? String ?? json["data"] as? String
            if let encoded, let bytes = Data(base64Encoded: encoded), !bytes.isEmpty { return bytes }
            throw VoiceFailure(detail(reason ?? "接口返回 JSON，缺少可解码的音频", text: text))
        }
        guard !data.isEmpty else { throw VoiceFailure("HTTP \(status) · 合成返回空音频") }
        guard mime?.hasPrefix("text/") != true else { throw VoiceFailure("接口返回网页或文本，请检查合成路径") }
        return data
    }

    // 只检查请求和回包契约，不读取用户配置，也不连接外部服务。
    static func selfCheck() -> [String] {
        do {
            var open = NearVoiceConfig(provider: "openai", address: "https://example.invalid/v1/",
                                       key: "Bearer sample", voice: "alloy")
            open.normalize()
            guard let url = try open.endpoint(), url.path == "/v1/audio/speech",
                  try open.request("测试", url: url).value(forHTTPHeaderField: "Authorization") == "Bearer sample"
            else { return ["语音合成路径或鉴权头错误"] }
            let mini = NearVoiceConfig(provider: "minimax", key: "sample", voice: "test")
            let binary = Data([0x49, 0x44, 0x33])
            let ok = Data(#"{"base_resp":{"status_code":0},"data":{"audio":"494433"}}"#.utf8)
            guard try mini.audio(ok, status: 200, mime: "application/json", text: "测试") == binary,
                  try open.audio(binary, status: 200, mime: "audio/mpeg", text: "测试") == binary else {
                return ["语音二进制或十六进制解码失败"]
            }
            let denied = Data(#"{"base_resp":{"status_code":1004,"status_msg":"invalid sample"}}"#.utf8)
            do {
                _ = try mini.audio(denied, status: 200, mime: "application/json", text: "测试")
                return ["语音服务错误被当成音频"]
            } catch let failure as VoiceFailure {
                if !failure.reason.contains("1004") || failure.reason.contains("sample") {
                    return ["语音服务错误码或密钥脱敏失败"]
                }
            }
            let long = String(repeating: "甲乙。", count: 1250)
            let parts = segments(long)
            guard parts.count > 1, parts.joined() == long else { return ["长文本合成分段缺字"] }
            let lingque = NearVoiceConfig(provider: "lingque", address: lingqueURL, key: "sample", voice: "test")
            let custom = NearVoiceConfig(provider: "lingque", address: "wss://example.invalid/speech")
            let sentences = segments(long, limit: lingqueLimit)
            guard let api = try lingque.endpoint(), api.absoluteString == lingqueHTTP,
                  try custom.endpoint()?.absoluteString == custom.address,
                  sentences.joined() == long, sentences.allSatisfy({ $0.utf16.count <= lingqueLimit }) else {
                return ["伶鹊官方地址、自定义地址或分段有误"]
            }
            let request = try lingque.request("测试", url: api)
            let reply = try JSONSerialization.data(withJSONObject: [
                "output": ["audio": ["url": "https://oss-cn-hangzhou.aliyuncs.com/test.wav"]]
            ])
            let file = try lingque.lingqueDownload(reply, status: 200, text: "测试")
            guard request.httpMethod == "POST", request.value(forHTTPHeaderField: "Authorization") == "Bearer sample",
                  file.value(forHTTPHeaderField: "Authorization") == nil,
                  let payload = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any],
                  let input = payload["input"] as? [String: Any], input["format"] as? String == "wav",
                  input["text"] as? String == "测试", input["voice"] as? String == "test" else {
                return ["伶鹊整段合成请求或下载鉴权有误"]
            }
            // 一个采样点的 PCM，分别校验整包、截断和范围响应。
            guard let wav = hexData("524946462600000057415645666d74201000000001000100c05d000080bb00000200100064617461020000000000"),
                  completeWAV(wav, status: 200), !completeWAV(Data(wav.dropLast()), status: 200),
                  !completeWAV(wav, status: 206) else { return ["伶鹊 WAV 完整性判断有误"] }
            guard var streamed = hexData("52494646bfffff7f57415645666d74201000000001000100c05d000080bb000002001000646174619bffff7f") else {
                return ["伶鹊试听样本头无效"]
            }
            streamed.append(Data(count: 153600))
            guard let fixed = playableWAV(streamed, status: 200, expectedBytes: 153644),
                  fixed.count == 153644, fixed[4..<8].elementsEqual([36, 88, 2, 0]),
                  fixed[40..<44].elementsEqual([0, 88, 2, 0]), completeWAV(fixed, status: 200),
                  playableWAV(streamed, status: 206, expectedBytes: 153644) == nil,
                  playableWAV(streamed, status: 200, expectedBytes: 153646) == nil,
                  playableWAV(Data(streamed.dropLast()), status: 200, expectedBytes: 153643) == nil,
                  playableWAV(wav + Data([0, 0]), status: 200) == wav else {
                return ["伶鹊流式 WAV 头修复或截断检查有误"]
            }
            var stream = LingqueSynthesis()
            for (index, text) in ["甲。", "乙。"].enumerated() {
                func event(_ type: String) -> [String: Any] {
                    let output: [String: Any] = ["type": type, "sentence": ["index": index], "original_text": text]
                    return ["output": output]
                }
                stream.result(event("sentence-begin"))
                stream.result(event("sentence-synthesis"))
                stream.append(binary)
                guard !stream.covers("甲。乙。") else { return ["伶鹊残句误判为完整音频"] }
                stream.result(event("sentence-end"))
                guard stream.covers("甲。乙。") == (index == 1) else { return ["伶鹊分句回执核对失败"] }
            }
            stream.append(binary)
            guard !stream.covers("甲。乙。") else { return ["伶鹊未确认尾音误判为完整音频"] }
            return []
        } catch { return ["语音协议自检失败 · \(error.localizedDescription)"] }
    }

    private static func hexData(_ hex: String) -> Data? {
        let bytes = hex.utf8
        guard !bytes.isEmpty, bytes.count.isMultiple(of: 2) else { return nil }
        var output = Data(capacity: bytes.count / 2)
        var high: UInt8?
        for byte in bytes {
            let nibble: UInt8
            switch byte {
            case 48...57: nibble = byte - 48
            case 65...70: nibble = byte - 55
            case 97...102: nibble = byte - 87
            default: return nil
            }
            if let first = high {
                output.append((first << 4) | nibble)
                high = nil
            } else { high = nibble }
        }
        return output
    }
}
