import Foundation
import AVFoundation

/// 语音输入：走 **伶鹊（阿里云 Voice Studio）实时语音识别 WebSocket**。
///
/// 为什么不用 SFSpeech：这台真机上苹果的识别服务一直回错（「没听清（识别服务报错）」），
/// 国内也不稳。伶鹊的 ASR 和 TTS 用同一把 API Key（`NearVoiceConfig.apiKey`）。
///
/// 协议（wss://convai-platform.aliyuncs.com/api-ws/v1/convai-asr/inference）：
///   run-task（task_group audio / task asr / function recognition /
///             model Qwen-Audio-ASR-VoicePica / parameters{format pcm, sample_rate 16000,
///             language_hints [zh], max_sentence_silence 800} / input {}）→
///   task-started → 发 BINARY 16k PCM16 音频帧 → result-generated（sentence_end=true 定稿）→
///   finish-task（payload.input {}）→ task-finished
///
/// **所有状态只在主线程碰**（WS 回调统一 DispatchQueue.main）。
final class NearEar: ObservableObject {

    static let shared = NearEar()

    @Published private(set) var isListening = false
    /// 出错时给一句提示；界面拿它弹 toast
    @Published var notice: String?
    /// 连发模式开着没（连着听的，一句接一句发给 AI 执行）
    @Published private(set) var continuous = false

    /// 听到一半的字。**不 @Published**（一秒十几次会把 ChatView 刷爆）
    private(set) var partial = ""

    private let asrURL = "wss://convai-platform.aliyuncs.com/api-ws/v1/convai-asr/inference"
    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var ws: URLSessionWebSocketTask?
    private var tid = ""
    private var started = false
    private var finishing = false
    private var finalText = ""
    private var liveText = ""
    /// task-started 之前攒着的音频（Kimi 复审：不能丢，不然第一句开头几个字会被吃掉）
    private var pending = Data()
    private var callback: ((String) -> Void)?
    private var onPartial: ((String) -> Void)?
    private var tapped = false
    private var gen = 0

    private init() {}

    // MARK: - 开听

    func listen(onPartial: ((String) -> Void)? = nil, onDone: @escaping (String) -> Void) {
        if isListening { tearDown() }
        continuous = false
        self.onPartial = onPartial
        callback = onDone
        beginFlow()
    }

    func listenContinuous(onPartial: ((String) -> Void)? = nil, onDone: @escaping (String) -> Void) {
        if isListening { tearDown() }
        continuous = true
        self.onPartial = onPartial
        callback = onDone
        beginFlow()
    }

    func stop() {
        continuous = false
        callback = nil
        onPartial = nil
        tearDown()
    }

    /// 说完了（再点一下麦克风 / 一句话自然结束）：停采音、发 finish-task，
    /// 等 `task-finished` 最多 3 秒
    func endUtterance() {
        guard isListening, !finishing else { return }
        finishing = true
        stopCapture()
        sendFinish()
        let my = gen
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.gen == my, self.isListening else { return }
            self.finish(self.finalText + self.liveText)
        }
    }

    private func fail(_ msg: String) {
        DispatchQueue.main.async {
            self.notice = msg
            self.continuous = false
            self.callback = nil
            self.tearDown()
        }
    }

    private func beginFlow() {
        gen += 1
        let my = gen
        isListening = true
        partial = ""
        finalText = ""
        liveText = ""
        finishing = false
        pending = Data()

        let askRecord: (@escaping (Bool) -> Void) -> Void = { cb in
            if #available(iOS 17.0, *) {
                AVAudioApplication.requestRecordPermission(completionHandler: cb)
            } else {
                AVAudioSession.sharedInstance().requestRecordPermission(cb)
            }
        }
        askRecord { [weak self] ok in
            DispatchQueue.main.async {
                guard let self, self.gen == my else { return }
                guard ok else {
                    self.fail("麦克风没授权（设置 → 隐私 → 麦克风）")
                    return
                }
                self.begin()
            }
        }
    }

    private func begin() {
        if engine.isRunning { stopCapture() }   // 别卡死：上一次没停干净就先停
        let my = gen
        guard !NearVoiceConfig.apiKey.isEmpty else {
            fail("语音识别要先在「语音模型」里填伶鹊 API Key")
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement,
                                    options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
            try session.setActive(true)

            guard let url = URL(string: asrURL) else { fail("识别地址不对"); return }
            var req = URLRequest(url: url)
            req.setValue("Bearer \(NearVoiceConfig.apiKey)", forHTTPHeaderField: "Authorization")
            let task = URLSession.shared.webSocketTask(with: req)
            ws = task
            let myTid = UUID().uuidString
            tid = myTid
            started = false
            task.resume()

            // 采音格式 → 16k 单声道 Int16
            let input = engine.inputNode
            let src = input.outputFormat(forBus: 0)
            guard src.sampleRate > 0, src.channelCount > 0,
                  let tgt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                          channels: 1, interleaved: true),
                  let conv = AVAudioConverter(from: src, to: tgt) else {
                fail("麦克风格式不对，开不了")
                return
            }
            targetFormat = tgt
            converter = conv
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: src) { [weak self] buf, _ in
                self?.convertAndSend(buf)
            }
            tapped = true
            engine.prepare()
            try engine.start()

            sendRunTask(tid: myTid)
            receive(task, tid: myTid)

            // 6 秒还没收到 task-started → 认栽
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                guard let self, self.gen == my, !self.started, self.isListening else { return }
                self.fail("语音识别没连上（伶鹊 WebSocket 超时）")
            }
        } catch {
            fail("开不了麦克风：\(error.localizedDescription)")
        }
    }

    // MARK: - 采音 → 转码 → 发

    /// 在音频线程上跑：把采到的 buffer 转成 16k PCM16 发出去（WS 发送切主线程）
    private func convertAndSend(_ buf: AVAudioPCMBuffer) {
        guard let conv = converter, let tgt = targetFormat else { return }
        let ratio = tgt.sampleRate / buf.format.sampleRate
        let cap = AVAudioFrameCount(Double(buf.frameLength) * ratio) + 256
        guard let out = AVAudioPCMBuffer(pcmFormat: tgt, frameCapacity: cap) else { return }
        var used = false
        let block: AVAudioConverterInputBlock = { _, status in
            if used { status.pointee = .noDataNow; return nil }
            used = true
            status.pointee = .haveData
            return buf
        }
        var err: NSError?
        _ = conv.convert(to: out, error: &err, withInputFrom: block)
        guard out.frameLength > 0, let ch = out.int16ChannelData else { return }
        let chunk = Data(bytes: ch[0], count: Int(out.frameLength) * MemoryLayout<Int16>.size)
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.finishing else { return }
            self.pending.append(chunk)
            // task-started 之前不发；收到后按 3200 字节（100ms）一帧往外送
            if self.started, self.pending.count >= 3200 {
                let d = self.pending
                self.pending = Data()
                self.ws?.send(.data(d)) { _ in }
            }
        }
    }

    // MARK: - 伶鹊 ASR 协议

    private func sendJSON(_ obj: [String: Any]) {
        guard let ws, let d = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: d, encoding: .utf8) else { return }
        ws.send(.string(s)) { _ in }
    }

    private func sendRunTask(tid myTid: String) {
        sendJSON([
            "header": ["action": "run-task", "task_id": myTid, "streaming": "duplex"],
            "payload": [
                "task_group": "audio",
                "task": "asr",
                "function": "recognition",
                "model": "Qwen-Audio-ASR-VoicePica",
                "parameters": [
                    "format": "pcm", "sample_rate": 16000,
                    "language_hints": ["zh"], "max_sentence_silence": 800
                ],
                "input": [String: Any]()
            ]
        ])
    }

    private func sendFinish() {
        sendJSON([
            "header": ["action": "finish-task", "task_id": tid, "streaming": "duplex"],
            "payload": ["input": [String: Any]()]
        ])
    }

    private func receive(_ ws: URLSessionWebSocketTask, tid myTid: String) {
        ws.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.tid == myTid else { return }
                switch result {
                case .failure:
                    // 握手被拒（Key 无效 / 没开 ASR 权益）时拿到的是 HTTP 401/403
                    if let http = ws.response as? HTTPURLResponse,
                       http.statusCode == 401 || http.statusCode == 403 {
                        self.fail("伶鹊 Key 无效或没开通语音识别（HTTP \(http.statusCode)）")
                        return
                    }
                    if self.finishing || !self.finalText.isEmpty {
                        self.finish(self.finalText + self.liveText)
                    } else {
                        self.fail("语音识别断线了")
                    }
                case .success(let m):
                    if case .string(let s) = m,
                       let o = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any],
                       let h = o["header"] as? [String: Any],
                       let ev = h["event"] as? String {
                        if ev == "task-started" {
                            if !self.finishing {
                                self.started = true
                                if !self.pending.isEmpty {
                                    let d = self.pending
                                    self.pending = Data()
                                    self.ws?.send(.data(d)) { _ in }
                                }
                            }
                        } else if ev == "result-generated" {
                            if let p = o["payload"] as? [String: Any],
                               let out = p["output"] as? [String: Any],
                               let sen = out["sentence"] as? [String: Any] {
                                let t = sen["text"] as? String ?? ""
                                let end = sen["sentence_end"] as? Bool ?? false
                                if end {
                                    self.finalText += t
                                    self.liveText = ""
                                    self.pushPartial()
                                    if self.continuous, !t.isEmpty {
                                        // 连发：这句交出去，**不断线**（同一个任务继续听）
                                        let text = self.finalText
                                        self.finalText = ""
                                        self.callback?(text)
                                        return
                                    }
                                    // 单发：不自动收尾 —— 等用户再点一下（Kimi 复审：0.8s 停顿不该截断）
                                    if !self.continuous, t.isEmpty, !self.finishing {
                                        // 空句（噪音）就忽略，继续听
                                    }
                                } else {
                                    self.liveText = t
                                    self.pushPartial()
                                }
                            }
                        } else if ev == "task-finished" {
                            self.finish(self.finalText + self.liveText)
                            return
                        } else if ev == "task-failed" {
                            let ec = h["error_code"] as? String ?? ""
                            let em = h["error_message"] as? String ?? ""
                            NearLog.log("asr", "伶鹊 task-failed \(ec)：\(em.prefix(200))")
                            self.fail("识别失败（\(ec)）")
                            return
                        }
                    }
                    self.receive(ws, tid: myTid)
                }
            }
        }
    }

    private func pushPartial() {
        partial = finalText + liveText
        onPartial?(partial)
    }

    /// 一句说完（或出错）：停引擎，交结果；连发模式（且这轮有字）接着开下一轮
    private func finish(_ text: String) {
        let cb = callback
        let op = onPartial
        let keep = continuous
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        tearDown()
        if !t.isEmpty { cb?(t) }
        guard keep, let cb, !t.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.continuous, !self.isListening else { return }
            self.listenContinuous(onPartial: op, onDone: cb)
        }
    }

    private func stopCapture() {
        if engine.isRunning { engine.stop() }
        if tapped {
            engine.inputNode.removeTap(onBus: 0)
            tapped = false
        }
    }

    private func tearDown() {
        gen += 1
        tid = ""
        started = false
        finishing = false
        stopCapture()
        ws?.cancel(with: .normalClosure, reason: nil)
        ws = nil
        pending = Data()
        // 录完把会话放掉（不然一直挂在 .playAndRecord，跟 TTS / 静音保活互踩）
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if isListening { isListening = false }
    }
}
