import Foundation
import AVFoundation
import Speech

/// 录音线程只在端上任务有效时投递音频。切到云端无需重装 tap。
private final class NativeSpeechFeed {
    private let lock = NSLock()
    private var target: SFSpeechAudioBufferRecognitionRequest?
    private var paused = false
    private var received = false

    var receivedInput: Bool {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    private var generation = 0

    func attach(_ request: SFSpeechAudioBufferRecognitionRequest?, generation: Int) {
        lock.lock()
        target = request
        self.generation = generation
        lock.unlock()
    }

    func setPaused(_ value: Bool) {
        lock.lock()
        paused = value
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) -> (Bool, Int) {
        lock.lock()
        defer { lock.unlock() }
        guard !paused else { return (false, generation) }
        if buffer.frameLength > 0 { received = true }
        target?.append(buffer)
        return (true, generation)
    }

    func detach() {
        lock.lock()
        target = nil
        lock.unlock()
    }
}

/// 中文听写。单发等用户确认，连发按句提交。所有状态更新都在主线程。
final class NearEar: ObservableObject {

    static let shared = NearEar()

    @Published private(set) var isListening = false
    /// 出错时给一句提示；界面拿它弹 toast
    @Published var notice: String?
    private(set) var needsForeground = false
    // 快捷指令在首个音频缓冲到达前负责显示启动错误，避免同时发一条本地通知。
    var shortcutStarting = false
    /// 连发模式开着没（连着听的，一句接一句发给 AI 执行）
    @Published private(set) var continuous = false
    @Published private(set) var continuousHint = "正在听，说完一句自动发送"
    private var lastPreview = Date.distantPast

    /// 听到一半的字。**不 @Published**（一秒十几次会把 ChatView 刷爆）
    private(set) var partial = ""

    private let engine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var nextRequest: SFSpeechAudioBufferRecognitionRequest?
    private var nextBackup: LingqueInput?
    private(set) var recordingID = UUID()
    @Published private var recognition: SFSpeechRecognitionTask?
    private var callback: ((String) -> Void)?
    private var onPartial: ((String) -> Void)?
    private var tapped = false
    private var active = false
    private var finishing = false
    private var generation = 0
    private var silence: DispatchWorkItem?
    private var prefix = ""
    @Published private var paused = false
    var recognizingOnDevice: Bool { isListening && !paused && recognition != nil }
    private var authorized = false
    private var backup: LingqueInput?
    private var feed: NativeSpeechFeed?
    private var cloud = false
    private var cloudText = ""
    var capturing: Bool { active && engine.isRunning }
    var receivedInput: Bool { feed?.receivedInput == true }
    var onRecordingStopped: (() -> Void)?
    static var canRecord: Bool {
        AVAudioSession.sharedInstance().recordPermission == .granted &&
        SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    private init() {}

    // MARK: - 开听

    func listen(onPartial: ((String) -> Void)? = nil, onDone: @escaping (String) -> Void) {
        start(false, onPartial, onDone)
    }

    func listenContinuous(onPartial: ((String) -> Void)? = nil, onDone: @escaping (String) -> Void) {
        start(true, onPartial, onDone)
    }

    private func start(_ repeatMode: Bool, _ update: ((String) -> Void)?, _ done: @escaping (String) -> Void) {
        stop()
        NearSpeaker.shared.stop()
        notice = nil
        needsForeground = false
        continuous = repeatMode
        isListening = true
        if repeatMode { continuousHint = "正在准备麦克风…" }
        onPartial = update
        callback = done
        if Self.canRecord {
            authorized = true
            begin()
            return
        }
        let token = generation
        let record: (Bool) -> Void = { [weak self] ok in
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                guard ok else { self.fail("麦克风未授权，请到设置 → 隐私与安全性 → 麦克风开启"); return }
                SFSpeechRecognizer.requestAuthorization { status in
                    DispatchQueue.main.async {
                        guard self.generation == token else { return }
                        switch status {
                        case .authorized:
                            self.authorized = true
                            self.begin()
                        case .restricted: self.fail("这台设备限制了语音识别，请检查系统限制")
                        default: self.fail("语音识别未授权，请到设置 → 隐私与安全性 → 语音识别开启")
                        }
                    }
                }
            }
        }
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission(completionHandler: record)
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission(record)
        }
    }

    private func makeRequest() -> SFSpeechAudioBufferRecognitionRequest {
        let input = SFSpeechAudioBufferRecognitionRequest()
        input.shouldReportPartialResults = true
        input.requiresOnDeviceRecognition = true
        input.taskHint = .dictation
        return input
    }

    // 在等待上一句 final 之前就把 tap 切到下一句。Speech 请求可以先收音，再启动识别。
    private func prepareNextSentence() {
        guard continuous, !cloud, nextRequest == nil, let feed else { return }
        let next = makeRequest()
        nextRequest = next
        nextBackup = backup == nil ? nil : LingqueInput()
        feed.attach(next, generation: generation + 1)
    }

    private func begin() {
        let service = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
        let local = !cloud && service?.isAvailable == true && service?.supportsOnDeviceRecognition == true
        recognizer = service
        let input = nextRequest ?? makeRequest()
        nextRequest = nil
        request = input
        let token = generation
        do {
            if !engine.isRunning {
                let session = AVAudioSession.sharedInstance()
                BackgroundKeeper.shared.setRecording(true)
                // 从锁屏快捷指令启动时，非混音会话会尝试打断其他 App，被 iOS 以
                // cannotInterruptOthers 拒绝。连发全程沿用允许混音的录放会话。
                var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetooth]
                if continuous { options.insert(.mixWithOthers) }
                try session.setCategory(.playAndRecord, mode: continuous ? .default : .measurement,
                                        options: options)
                try BackgroundKeeper.shared.activateAudio(session)
                active = true
            }
            let node = engine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                fail("没有可用的麦克风，请检查音频设备")
                return
            }
            // 只把伶鹊配置下的 Key 用于伶鹊，不能把别家模型的凭据发过去。
            let key = NearVoiceConfig.kind == "lingque" ? NearVoiceConfig.apiKey : ""
            let encode = key.isEmpty ? nil : LingqueInput.encoder(format)
            if encode != nil { backup = nextBackup ?? LingqueInput() }
            nextBackup = nil
            let native = feed ?? NativeSpeechFeed()
            feed = native
            native.attach(local ? input : nil, generation: token)
            if !tapped {
                node.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                    let (listening, frameGeneration) = native.append(buffer)
                    if let encode {
                        // 朗读期间只给在线 ASR 送等长静音，锁屏下不用关掉再重新申请麦克风。
                        let bytes = listening ? encode(buffer) : Data(count: Int(Double(buffer.frameLength) * 16000 / format.sampleRate) * 2)
                        DispatchQueue.main.async {
                            guard let self else { return }
                            if self.generation == frameGeneration {
                                self.backup?.append(bytes)
                            } else if frameGeneration == self.generation + 1 {
                                self.nextBackup?.append(bytes)
                            }
                        }
                    }
                }
                tapped = true
            }
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
            if continuous { continuousHint = "正在听，说完一句自动发送" }
            guard local, let service else { useCloud(key, reason: "端上识别不可用"); return }
            recognition = service.recognitionTask(with: input) { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self, self.generation == token, !self.cloud else { return }
                    if let result {
                        let text = result.bestTranscription.formattedString
                        if !text.isEmpty { self.update(text) }
                        if result.isFinal && error == nil { self.complete(); return }
                    }
                    if let error {
                        let e = error as NSError
                        NearLog.log("asr", "\(e.domain) \(e.code) local=\(input.requiresOnDeviceRecognition)")
                        if self.finishing && !self.partial.isEmpty { self.complete() }
                        else if e.code != 1110 { self.useCloud(key, reason: "端上识别失败（\(e.code)）") }
                        else if self.continuous && self.partial.isEmpty { self.restart() }
                        else if self.backup != nil { self.useCloud(key, reason: "端上未识别出语音") }
                        else { self.fail("没有听清，请再试一次") }
                    }
                }
            }
        } catch {
            let e = error as NSError
            NearLog.log("asr", "录音启动失败 \(e.domain) \(e.code)")
            if e.code == Int(AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue) {
                needsForeground = !AppVisibility.isForeground
                fail(needsForeground ? "系统拒绝后台启用麦克风，请解锁后在 near 开启录音（\(e.code)）"
                     : "麦克风被其他音频会话占用，请结束通话或其他录音后重试（\(e.code)）")
            } else {
                fail("开不了麦克风：\(error.localizedDescription)")
            }
        }
    }

    private func useCloud(_ key: String, reason: String) {
        guard !key.isEmpty else { fail("\(reason)，请在语音模型选择伶鹊并保存 API Key"); return }
        guard let backup else { fail("\(reason)，无法转换伶鹊所需的音频"); return }
        cloud = true
        feed?.detach()
        silence?.cancel()
        recognition?.cancel()
        recognition = nil
        request = nil
        recognizer = nil
        partial = prefix
        let token = generation
        notice = nil
        backup.failed = { [weak self] message in
            guard let self, self.generation == token else { return }
            self.fail(message)
        }
        backup.sentence = { [weak self] text, final in
            guard let self, self.generation == token else { return }
            self.update(self.cloudText + text)
            guard final else { return }
            if self.continuous {
                let value = self.partial
                self.partial = ""
                self.continuousHint = "正在听，说完一句自动发送"
                self.callback?(value)
            } else {
                self.cloudText += text
            }
        }
        backup.finished = { [weak self] in
            guard let self, self.generation == token else { return }
            self.complete()
        }
        backup.open(key: key)
        if finishing { backup.finish() }
    }

    private func update(_ text: String) {
        guard partial != prefix + text else { return }
        partial = prefix + text
        if continuous, !paused, AppVisibility.isForeground, Date().timeIntervalSince(lastPreview) >= 0.25 {
            lastPreview = Date()
            continuousHint = String(partial.suffix(50))
        }
        onPartial?(partial)
        guard continuous, !finishing, !cloud else { return }
        // 系统可能一直返回中间结果，停顿后结束这一句，等待最终校正。
        silence?.cancel()
        let token = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token else { return }
            self.endUtterance()
        }
        silence = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: item)
    }

    func endUtterance() {
        guard isListening, !finishing else { return }
        finishing = true
        if cloud, let backup {
            stopCapture()
            backup.finish()
            return
        }
        guard let request, tapped else { complete(); return }
        if continuous { prepareNextSentence() } else { stopCapture() }
        request.endAudio()
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.generation == token, !self.cloud else { return }
            if self.partial == self.prefix, self.backup != nil, NearVoiceConfig.kind == "lingque" {
                self.useCloud(NearVoiceConfig.apiKey, reason: "端上识别超时")
            } else { self.complete() }
        }
    }

    private func complete() {
        let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        if !continuous && !finishing {
            // 系统可能自行分段，单发仍由第二次点击确认。
            prefix = partial
            restart()
            return
        }
        let done = callback
        if continuous {
            partial = ""
            restart()
        } else {
            stop()
            if text.isEmpty { notice = "没有听清，请再试一次" }
        }
        if !text.isEmpty { done?(text) }
    }

    private func restart() {
        prepareNextSentence()
        releaseInput(keepSession: true)
        if !paused { begin() }
    }

    // 暂停投递而非拆除录音会话。正在说话时优先保住这一句。
    func pauseForPlayback() -> Bool {
        if !isListening || paused { return true }
        guard continuous, partial.isEmpty, !finishing, authorized else { return false }
        paused = true
        feed?.setPaused(true)
        continuousHint = "正在朗读，结束后继续听"
        Task { @MainActor [recordingID] in VoiceActivity.playback(true, recording: recordingID) }
        return true
    }

    func resumeAfterPlayback() {
        guard paused else { return }
        paused = false
        feed?.setPaused(false)
        Task { @MainActor [recordingID] in VoiceActivity.playback(false, recording: recordingID) }
        continuousHint = "正在听，说完一句自动发送"
        if request == nil || !engine.isRunning { restart() }
    }

    func stop() {
        recordingID = UUID()
        releaseInput()
        onRecordingStopped?()
        onRecordingStopped = nil
        paused = false
        authorized = false
        cloud = false
        isListening = false
        continuous = false
        partial = ""
        prefix = ""
        callback = nil
        onPartial = nil
    }

    private func fail(_ message: String) {
        if continuous && !shortcutStarting { Notifier.shared.voice("连续语音已停止", text: message) }
        stop()
        notice = message
    }

    private func stopCapture() {
        feed?.detach()
        feed = nil
        silence?.cancel()
        silence = nil
        if engine.isRunning { engine.stop() }
        if tapped {
            engine.inputNode.removeTap(onBus: 0)
            tapped = false
        }
    }

    private func releaseInput(keepSession: Bool = false) {
        generation += 1
        if keepSession {
            silence?.cancel()
            silence = nil
            if nextRequest == nil { feed?.detach() }
        } else {
            stopCapture()
            nextRequest = nil
            nextBackup = nil
        }
        backup?.close()
        backup = nil
        cloudText = ""
        recognition?.cancel()
        recognition = nil
        request = nil
        recognizer = nil
        finishing = false
        guard !keepSession else { return }
        active = false
        BackgroundKeeper.shared.setRecording(false)
    }
}
