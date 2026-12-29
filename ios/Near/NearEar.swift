import Foundation
import AVFoundation
import Speech

/// 同时只运行一个识别任务。没有伶鹊时在内存里为系统重试保留本句音频。
private struct SpeechBuffers {
    let input: SFSpeechAudioBufferRecognitionRequest
    let retry: SFSpeechAudioBufferRecognitionRequest?
    let createdAt = ProcessInfo.processInfo.systemUptime

    init(input: SFSpeechAudioBufferRecognitionRequest, retry: SFSpeechAudioBufferRecognitionRequest? = nil) {
        self.input = input
        self.retry = retry
    }
}

/// 换句或换识别通道不重装 tap。
private final class NativeSpeechFeed {
    private let lock = NSLock()
    private let delivery = DispatchQueue(label: "near.speech.input", qos: .userInitiated)
    private var pending = 0
    private var stalled = false
    private var target: SpeechBuffers?
    private var paused = false
    private var lastFrame: TimeInterval?
    private var audibleSeconds: TimeInterval = 0
    private var lastVoice: TimeInterval?
    private var monitorPauses = false

    var quietForPause: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let lastVoice else { return false }
        return ProcessInfo.processInfo.systemUptime - lastVoice >= 0.6
    }

    // 麦克风持续交付静音帧也会使 receivedInput 为真。只用有声帧启动连发的无结果计时，
    // 不用音量判定句尾或决定发送，轻声的 Speech 回包仍正常处理。
    var heardSound: Bool {
        lock.lock()
        defer { lock.unlock() }
        return audibleSeconds >= 0.12
    }

    func resetSound() {
        lock.lock()
        audibleSeconds = 0
        lock.unlock()
    }

    var receivedInput: Bool {
        lock.lock()
        defer { lock.unlock() }
        return lastFrame != nil
    }

    var hasRecentInput: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !stalled, let lastFrame else { return false }
        return ProcessInfo.processInfo.systemUptime - lastFrame < 3
    }

    private var generation = 0

    func attach(_ request: SpeechBuffers?, generation: Int, monitorPauses: Bool = false) {
        lock.lock()
        target = request
        self.monitorPauses = monitorPauses
        lastVoice = nil
        if self.generation != generation { audibleSeconds = 0 }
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
        if buffer.frameLength > 0 { lastFrame = ProcessInfo.processInfo.systemUptime }
        guard !paused else { return (false, generation) }
        if monitorPauses || audibleSeconds < 0.12, buffer.frameLength > 0, buffer.format.sampleRate > 0 {
            if let samples = buffer.floatChannelData?[0] {
                for index in stride(from: 0, to: Int(buffer.frameLength), by: 8) {
                    if abs(samples[index * buffer.stride]) > 0.003 {
                        if monitorPauses { lastVoice = lastFrame }
                        audibleSeconds += Double(buffer.frameLength) / buffer.format.sampleRate
                        break
                    }
                }
            } else {
                // 非 Float32 路由不能靠静音检测免除超时。
                audibleSeconds += Double(buffer.frameLength) / buffer.format.sampleRate
            }
        }
        if let target, buffer.frameLength > 0 {
            // 不在持锁期间调用 Speech。服务卡住时主线程仍能摘 tap，积压也有上限。
            guard !stalled, pending < 64, let copy = buffer.mutableCopy() as? AVAudioPCMBuffer else {
                stalled = true
                return (false, generation)
            }
            pending += 1
            delivery.async { [self] in
                target.input.append(copy)
                target.retry?.append(copy)
                lock.lock()
                pending -= 1
                lock.unlock()
            }
        }
        return (true, generation)
    }

    // 必须排在本句最后一帧之后。主线程不等音频队列。
    func endAudio(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        guard let request else { return }
        delivery.async { request.endAudio() }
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
    private var lastEmptyResult = Date.distantPast

    /// 听到一半的字。**不 @Published**（一秒十几次会把 ChatView 刷爆）
    private(set) var partial = ""

    private let engine = AVAudioEngine()
    private var offline: NearOfflineDictation?
    var liveFormat: NearSpeechFormat?
    private var live: NearSpeechStream?
    private var localContinuous = false
    private var localStart: TimeInterval?
    private var captureEnd: TimeInterval?
    private var firstText = false
    private var sentences = 0
    private var localFailure = false

    private func noteText(final: Bool) {
        guard let localStart else { return }
        let ms = Int((ProcessInfo.processInfo.systemUptime - localStart) * 1000)
        if !firstText {
            firstText = true
            NearLog.log("asr", "首段文字 +\(ms) ms")
        }
        if final {
            sentences += 1
            NearLog.log("asr", "第 \(sentences) 段定稿 +\(ms) ms")
        }
    }
    private static var useSystemContinuous: Bool { UserDefaults.standard.bool(forKey: "near.speech.systemContinuous") }
    private var recognizer: SFSpeechRecognizer?
    private var buffers: SpeechBuffers?
    private var nextBuffers: SpeechBuffers?
    private var systemMode = false
    private var deadline: DispatchWorkItem?
    private var micCheck: DispatchWorkItem?
    private var nextBackup: LingqueInput?
    private(set) var recordingID = UUID()
    @Published private var recognition: SFSpeechRecognitionTask?
    private var callback: ((String) -> Void)?
    private var onPartial: ((String) -> Void)?
    @Published private var tapped = false
    private var active = false
    @Published private(set) var finishing = false
    private var generation = 0
    private var silence: DispatchWorkItem?
    private var pauseFinalization: Task<Void, Never>?
    private var prefix = ""
    @Published private var paused = false
    @Published private var heardSound = false
    @Published private var quietInput = false
    @Published private var hasTranscript = false
    var inputHint: String? {
        guard isListening else { return nil }
        if paused { return continuousHint }
        if live != nil && !continuous {
            return finishing ? "正在确认文字，再点取消" : "中文实时听写 · 再点麦克风结束，最长 30 秒"
        }
        if finishing { return continuous ? "正在确认这句话…" : "正在离线识别，再点麦克风取消" }
        if continuous && (hasTranscript || (localContinuous && tapped)) { return continuousHint }
        guard tapped else { return "正在准备麦克风…" }
        if quietInput && !heardSound { return "麦克风已打开，尚未检测到明显声音，请检查输入设备" }
        if !continuous { return "备用离线听写 · 停顿后分段出字，再点结束，最长 30 秒" }
        let channel = cloud ? "伶鹊" : (systemMode ? "系统" : "端上")
        return heardSound ? "已收到声音，\(channel)识别中…" : "正在听 · 说完一句自动发送"
    }
    var recognitionStatus: String? {
        guard isListening, !paused else { return nil }
        if live != nil { return finishing ? "正在确认文字" : "中文实时转写中" }
        if !continuous { return finishing ? "离线识别中" : (tapped ? "正在录音" : "正在准备麦克风…") }
        if localContinuous { return "离线连续识别中" }
        if cloud { return "伶鹊识别中" }
        guard recognition != nil else { return "正在准备麦克风…" }
        return systemMode ? "系统识别中（可能联网）" : "iPhone 端上识别中"
    }
    private var authorized = false
    private var backup: LingqueInput?
    private var feed = NativeSpeechFeed()
    private var cloud = false
    private var cloudText = ""
    var capturing: Bool { active && engine.isRunning }
    var receivedInput: Bool { feed.receivedInput }
    var onRecordingStopped: (() -> Void)?
    static var canRecord: Bool {
        AVAudioSession.sharedInstance().recordPermission == .granted &&
        (!useSystemContinuous || SFSpeechRecognizer.authorizationStatus() == .authorized)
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
        localContinuous = repeatMode && !Self.useSystemContinuous
        if !repeatMode || localContinuous {
            Task { @MainActor in SpeechModelDownload.shared.prepare(install: true) }
        }
        isListening = true
        if repeatMode { continuousHint = "正在准备麦克风…" }
        onPartial = update
        callback = done
        let permitted = repeatMode ? Self.canRecord : (AVAudioSession.sharedInstance().recordPermission == .granted)
        if permitted {
            authorized = true
            begin()
            return
        }
        let token = generation
        let record: (Bool) -> Void = { [weak self] ok in
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                guard ok else { self.fail("麦克风未授权，请到设置 → 隐私与安全性 → 麦克风开启"); return }
                if !repeatMode || self.localContinuous {
                    self.authorized = true
                    self.begin()
                    return
                }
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

    private func makeRequest(onDevice: Bool) -> SFSpeechAudioBufferRecognitionRequest {
        let input = SFSpeechAudioBufferRecognitionRequest()
        input.shouldReportPartialResults = true
        input.requiresOnDeviceRecognition = onDevice
        input.taskHint = .dictation
        return input
    }

    // 在等待上一句 final 之前就把 tap 切到下一句。Speech 请求可以先收音，再启动识别。
    private func prepareNextSentence() {
        guard continuous, !cloud, nextBuffers == nil else { return }
        let next = SpeechBuffers(input: makeRequest(onDevice: !systemMode),
                                 retry: buffers?.retry == nil ? nil : makeRequest(onDevice: false))
        nextBuffers = next
        nextBackup = backup == nil ? nil : LingqueInput()
        feed.attach(next, generation: generation + 1)
    }

    private func begin() {
        // 单发不创建系统识别任务，也不触发系统听写权限或云端回退。
        let useSystem = continuous && !localContinuous
        let service = useSystem ? SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) : nil
        // 只把伶鹊配置下的 Key 用于伶鹊，不能把别家模型的凭据发过去。
        let configuredKey = useSystem && NearVoiceConfig.kind == "lingque" ? NearVoiceConfig.apiKey : ""
        let key = configuredKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let available = service?.isAvailable == true
        let local = !cloud && !systemMode && available && service?.supportsOnDeviceRecognition == true
        let nativeAvailable = !cloud && available && (local || key.isEmpty || systemMode)
        guard nativeAvailable || !key.isEmpty || !useSystem else {
            fail("系统中文识别不可用，请检查网络和设置 → 通用 → 键盘 → 启用听写")
            return
        }
        if nativeAvailable && !local { systemMode = true }
        if nativeAvailable {
            let input = nextBuffers?.input ?? makeRequest(onDevice: local)
            input.requiresOnDeviceRecognition = local
            let retry = local && key.isEmpty ? (nextBuffers?.retry ?? makeRequest(onDevice: false)) : nil
            buffers = SpeechBuffers(input: input, retry: retry)
        } else { buffers = nil }
        nextBuffers = nil
        let token = generation
        do {
            if !engine.isRunning {
                let session = AVAudioSession.sharedInstance()
                BackgroundKeeper.shared.setRecording(true)
                active = true
                // 从锁屏快捷指令启动时，非混音会话会尝试打断其他 App，被 iOS 以
                // cannotInterruptOthers 拒绝。连发全程沿用允许混音的录放会话。
                var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetooth]
                if continuous { options.insert(.mixWithOthers) }
                try session.setCategory(.playAndRecord, mode: continuous ? .default : .measurement,
                                        options: options)
                try BackgroundKeeper.shared.activateAudio(session)
            }
            let node = engine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                fail("没有可用的麦克风，请检查音频设备")
                return
            }
            let encode = key.isEmpty ? nil : LingqueInput.encoder(format)
            if encode != nil { backup = nextBackup ?? LingqueInput() }
            nextBackup = nil
            let native = feed
            native.attach(buffers, generation: token, monitorPauses: localContinuous && liveFormat != nil)
            if !tapped {
                if !useSystem, #available(iOS 26.0, *), let target = liveFormat {
                    live = NearLiveDictation(source: format, target: target) { [weak self] event in
                        guard let self, self.generation == token, self.live != nil else { return }
                        self.receiveLive(event)
                    }
                }
                if !useSystem && live == nil {
                    let receive: (NearOfflineDictation.Outcome) -> Void = { [weak self] outcome in
                        guard let self, self.generation == token, self.offline != nil else { return }
                        switch outcome {
                        case .success(let text):
                            self.noteText(final: true)
                            if self.localContinuous {
                                self.continuousHint = "已识别 · " + String(text.suffix(36))
                                self.callback?(text)
                            } else {
                                self.partial += text
                                self.hasTranscript = true
                                self.onPartial?(self.partial)
                            }
                        case .empty:
                            if self.localContinuous { self.continuousHint = "没听清这句，继续听…" }
                        case .failure(let message):
                            self.fail(message)
                        }
                    }
                    guard let recording = NearOfflineDictation(format: format, continuous: localContinuous, onSentence: receive) else {
                        fail("麦克风格式无法转换为离线听写需要的 16 kHz 单声道")
                        return
                    }
                    offline = recording
                }
                let sentence = offline
                let stream = live
                node.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                    let (listening, frameGeneration) = native.append(buffer)
                    if listening {
                        stream?.append(buffer)
                        sentence?.append(buffer)
                    }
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
                checkMicrophone()
            }
            if live != nil || offline != nil {
                localStart = ProcessInfo.processInfo.systemUptime
                let model = live != nil ? "SpeechAnalyzer" : (NearSpeechModel.ready ? "Whisper Base" : "Whisper Tiny")
                NearLog.log("asr", "\(model) 开始\(localContinuous ? "连发" : "单发")")
            }
            if localContinuous {
                continuousHint = live != nil ? "中文实时转写 · 停顿后自动发送" : "备用离线连发 · 停顿后自动发送"
                return
            }
            if live != nil || offline != nil {
                let limit = DispatchWorkItem { [weak self] in
                    guard let self, self.generation == token, !self.finishing else { return }
                    self.endUtterance()
                }
                deadline = limit
                DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: limit)
                return
            }
            continuousHint = "正在听，说完一句自动发送"
            guard let input = buffers?.input, let service else { useCloud(key, reason: "端上识别不可用"); return }
            recognize(service, input: input, key: key)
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

    // 权限弹窗不计时。引擎启动后，即使 Speech 没有回调，也能发现音频中断。
    private func checkMicrophone() {
        let id = recordingID
        let check = DispatchWorkItem { [weak self] in
            guard let self, self.recordingID == id, self.tapped else { return }
            guard self.engine.isRunning, self.feed.hasRecentInput else {
                self.fail("麦克风输入中断，请检查通话或录音占用后重试")
                return
            }
            if !self.paused, !self.finishing, !self.heardSound, self.feed.heardSound {
                self.heardSound = true
                self.quietInput = false
                if self.continuous && !self.localContinuous && self.partial.isEmpty {
                    self.watchRecognition(key: self.backupKey)
                }
            } else if !self.paused, !self.finishing, !self.heardSound, !self.quietInput, self.partial.isEmpty {
                self.quietInput = true
            }
            // 连发模式可能长时间无人说话，不能无限缓存尚未启动的重试请求。
            if !self.finishing, let current = self.buffers, let retry = current.retry,
               ProcessInfo.processInfo.systemUptime - current.createdAt >= 60 {
                self.buffers = SpeechBuffers(input: current.input)
                self.feed.attach(self.buffers, generation: self.generation)
                self.feed.endAudio(retry)
            }
            self.checkMicrophone()
        }
        micCheck?.cancel()
        micCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + (feed.receivedInput ? 1 : 3), execute: check)
    }

    private var backupKey: String {
        guard backup != nil, NearVoiceConfig.kind == "lingque" else { return "" }
        return NearVoiceConfig.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func recognize(_ service: SFSpeechRecognizer, input: SFSpeechAudioBufferRecognitionRequest, key: String) {
        recognizer = service
        let token = generation
        recognition = service.recognitionTask(with: input) { [weak self] result, error in
            DispatchQueue.main.async {
                // 同一句重试沿用录音和 generation，旧任务取消后的回包必须再核对请求。
                guard let self, self.generation == token, self.buffers?.input === input else { return }
                if let text = result?.bestTranscription.formattedString,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { self.update(text) }
                guard self.generation == token, self.buffers?.input === input else { return }
                if let error {
                    let e = error as NSError
                    NearLog.log("asr", "\(e.domain) \(e.code) local=\(input.requiresOnDeviceRecognition)")
                    self.handleFailure(e, key: key)
                } else if result?.isFinal == true {
                    if self.partial == self.prefix { self.noSpeech(key: key) }
                    else { self.complete() }
                }
            }
        }
        if finishing { feed.endAudio(input) }
        watchRecognition(key: key)
    }

    private func handleFailure(_ error: NSError, key: String) {
        let settings = "设置 → 通用 → 键盘 → 启用听写"
        let reason: String
        switch (error.domain, error.code) {
        case ("kAFAssistantErrorDomain", 1700):
            fail("请在设置 → 隐私与安全性 → 语音识别中允许 near")
            return
        case ("kAFAssistantErrorDomain", 1110):
            noSpeech(key: key)
            return
        case ("kLSRErrorDomain", 102):
            reason = "缺少中文识别资源，请联网检查\(settings)"
        case ("kLSRErrorDomain", 201):
            reason = "Siri 或听写已关闭，请检查\(settings)"
        case ("kAFAssistantErrorDomain", 1101), ("kAFAssistantErrorDomain", 1107):
            reason = "系统语音服务中断（\(error.code)），请重试或检查\(settings)"
        case ("kAFAssistantErrorDomain", 1300):
            reason = "系统识别失败（1300），请检查网络和\(settings)"
        default:
            reason = "语音识别失败（\(error.code)），请检查网络和\(settings)"
        }
        fallback(key: key, reason: reason)
    }

    private func noSpeech(key: String) {
        if finishing && !prefix.isEmpty && partial == prefix {
            // 上一段已拿到 final，用户在下一段尚未开口时点了确认。
            complete()
        } else if continuous && partial.isEmpty && !finishing && !heardSound && !feed.heardSound {
            // 连发允许停顿，但不能在系统立即返回空结果时无限重建任务。
            guard Date().timeIntervalSince(lastEmptyResult) >= 1 else {
                fail("系统连续未识别到语音，请检查麦克风后重试")
                return
            }
            lastEmptyResult = Date()
            restart()
        } else {
            // 1110 和空 final 也可能是端上识别失败，不能丢掉已经录下的本句。
            fallback(key: key, reason: "未识别出文字，请检查麦克风或系统听写后重试")
        }
    }

    private func fallback(key: String, reason: String) {
        if !key.isEmpty { useCloud(key, reason: reason); return }
        guard let retry = buffers?.retry,
              let service = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")), service.isAvailable else {
            fail(reason)
            return
        }
        // 只放宽端上限制一次，是否联网由 iOS 决定。已点结束的录音不能重新开麦。
        let previous = buffers?.input
        systemMode = true
        notice = "端上未完成，正在用系统识别重试本句"
        buffers = SpeechBuffers(input: retry)
        if !finishing {
            feed.attach(buffers, generation: generation)
            feed.endAudio(previous)
        }
        silence?.cancel()
        recognition?.cancel()
        partial = prefix
        NearLog.log("asr", "端上识别未完成，改用系统识别")
        recognize(service, input: retry, key: "")
    }

    private func watchRecognition(key: String) {
        deadline?.cancel()
        guard !paused, finishing || !continuous || heardSound || !partial.isEmpty else { return }
        let token = generation
        let waitingForConfirmation = !continuous && !finishing && !partial.isEmpty
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token, !self.paused else { return }
            if waitingForConfirmation {
                self.fail("听写已停止，文字已保留在输入框")
            } else if self.cloud {
                self.fail("伶鹊没有返回识别结果，请检查网络后重试")
            } else {
                self.fallback(key: key, reason: "系统识别超时，请检查网络后重试")
            }
        }
        deadline = timer
        let timeout: TimeInterval = finishing ? (systemMode ? 6 : 3) : (waitingForConfirmation ? 45 : (cloud ? 12 : 7))
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: timer)
    }

    private func useCloud(_ key: String, reason: String) {
        guard !key.isEmpty else { fail(reason); return }
        guard let backup else { fail("\(reason)，无法转换伶鹊所需的音频"); return }
        cloud = true
        if !finishing { feed.detach() }
        silence?.cancel()
        deadline?.cancel()
        cancelRecognition()
        partial = prefix
        let token = generation
        notice = "\(reason)，正在用伶鹊识别"
        backup.failed = { [weak self] message in
            guard let self, self.generation == token else { return }
            self.fail(message)
        }
        backup.sentence = { [weak self] text, final in
            guard let self, self.generation == token else { return }
            self.update(self.cloudText + text)
            guard self.generation == token, final else { return }
            // 已经收尾的本句等 task-finished 统一提交，避免先发出又把空缓冲报成失败。
            if self.continuous && !self.finishing {
                let value = self.partial
                self.deadline?.cancel()
                self.partial = ""
                self.hasTranscript = false
                self.heardSound = false
                self.feed.resetSound()
                self.continuousHint = "正在听，说完一句自动发送"
                self.callback?(value)
            } else {
                self.cloudText += text
            }
        }
        backup.finished = { [weak self] in
            guard let self, self.generation == token else { return }
            guard !self.partial.isEmpty else {
                self.fail("伶鹊已结束，未返回文字，请重试")
                return
            }
            self.complete()
        }
        if !finishing { watchRecognition(key: key) }
        backup.open(key: key)
        if finishing, self.backup === backup { backup.finish() }
    }

    // 临时结果仅替换未定稿的尾部。连发必须等系统定稿，绝不把逐字预览发给引擎。
    @available(iOS 26.0, *)
    private func receiveLive(_ event: NearLiveDictation.Event) {
        switch event {
        case .text(let text, let final):
            silence?.cancel()
            pauseFinalization?.cancel()
            partial = prefix + text
            if final { prefix = partial }
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { noteText(final: final) }
            if !hasTranscript && !partial.isEmpty { hasTranscript = true }
            guard continuous else { onPartial?(partial); return }
            if !paused { continuousHint = String(partial.suffix(50)) }
            guard !finishing else { return }
            let token = generation
            // 持续听写可能一直只有临时文本。停顿后请求定稿，仍然只发送系统确认的句子。
            guard final else {
                pauseFinalization = Task { @MainActor [weak self] in
                    do { try await Task.sleep(nanoseconds: 900_000_000) } catch { return }
                    guard let self, self.generation == token, !self.finishing, !self.paused,
                          self.feed.quietForPause, let stream = self.live else { return }
                    await stream.finalizePause()
                }
                return
            }
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.generation == token, self.live != nil else { return }
                self.sendLiveSentence()
            }
            silence = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55, execute: item)
        case .finished:
            guard finishing else { fail("中文转写已中断，请重新开始听写"); return }
            if continuous {
                let token = generation
                sendLiveSentence()
                if generation == token { stop() }
            } else {
                partial = prefix
                complete()
            }
        case .failure(let reason):
            liveFormat = nil
            fail("中文实时转写失败，请重新录音 · " + reason)
        }
    }

    private func sendLiveSentence() {
        let text = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        partial = ""
        prefix = ""
        hasTranscript = false
        guard !text.isEmpty else { return }
        continuousHint = "已识别 · " + String(text.suffix(36))
        callback?(text)
    }

    private func update(_ text: String) {
        guard partial != prefix + text else { return }
        partial = prefix + text
        if !hasTranscript { hasTranscript = true }
        if !finishing && !continuous { watchRecognition(key: "") }
        if continuous && cloud && !finishing { watchRecognition(key: "") }
        if continuous, !paused, AppVisibility.isForeground, Date().timeIntervalSince(lastPreview) >= 0.25 {
            lastPreview = Date()
            continuousHint = String(partial.suffix(50))
        }
        onPartial?(partial)
        guard continuous, !finishing, !cloud else { return }
        deadline?.cancel()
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

    func finishContinuous() {
        if continuous && localContinuous && !finishing { endUtterance() }
        else { stop() }
    }

    func endUtterance() {
        guard isListening else { return }
        guard !finishing, tapped else { stop(); notice = "已取消语音输入，未发送"; return }
        finishing = true
        deadline?.cancel()
        if let localStart {
            let now = ProcessInfo.processInfo.systemUptime
            captureEnd = now
            NearLog.log("asr", "停止收音 · 录音 \(Int((now - localStart) * 1000)) ms")
        }
        if let live {
            stopCapture()
            live.finish()
            let token = generation
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, self.generation == token, self.live != nil else { return }
                self.fail("中文转写收尾超时，已停止录音")
            }
            deadline = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: timeout)
            return
        }
        if let offline {
            stopCapture()
            guard feed.receivedInput else { fail("麦克风没有交付音频，请检查输入设备"); return }
            guard localContinuous || hasTranscript || feed.heardSound else { fail("没有检测到明显人声，请靠近麦克风再试"); return }
            let token = generation
            let timer = DispatchWorkItem { [weak self] in
                guard let self, self.generation == token else { return }
                self.fail("离线识别超过 30 秒，请尝试短一点的语音")
            }
            deadline = timer
            DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: timer)
            offline.drain { [weak self, weak offline] in
                guard let self, self.generation == token, self.finishing,
                      let offline, self.offline === offline else { return }
                if self.localContinuous { self.stop() }
                else { self.complete() }
            }
            return
        }
        if cloud, let backup {
            stopCapture()
            backup.finish()
            return
        }
        guard let request = buffers?.input else { fail("识别请求已中断，未发送，请重试"); return }
        if continuous { prepareNextSentence() } else { stopCapture() }
        feed.endAudio(request)
        watchRecognition(key: backupKey)
    }

    private func complete() {
        let text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        if !continuous && !finishing {
            // 系统可能自行分段，单发仍由第二次点击确认。
            guard partial != prefix else { fail("没有听清，请再试一次"); return }
            prefix = partial
            restart()
            return
        }
        let done = callback
        if continuous {
            partial = ""
            hasTranscript = false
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
        guard continuous, partial.isEmpty, offline?.hasPendingSpeech != true, !finishing, authorized else { return false }
        paused = true
        deadline?.cancel()
        heardSound = false
        feed.resetSound()
        feed.setPaused(true)
        continuousHint = "正在朗读，结束后继续听"
        Task { @MainActor [recordingID] in VoiceActivity.playback(true, recording: recordingID) }
        return true
    }

    func resumeAfterPlayback() {
        guard paused else { return }
        paused = false
        feed.setPaused(false)
        Task { @MainActor [recordingID] in VoiceActivity.playback(false, recording: recordingID) }
        continuousHint = "正在听，说完一句自动发送"
        guard engine.isRunning else { fail("麦克风输入中断，请重新开始听写"); return }
        if localContinuous { return }
        if cloud ? backup == nil : buffers == nil { begin() }
    }

    func stop() {
        if let start = localStart {
            let now = ProcessInfo.processInfo.systemUptime
            let end = captureEnd ?? now
            let reason = localFailure ? "失败" : (finishing ? "结束" : "取消")
            NearLog.log("asr", "\(localContinuous ? "连发" : "单发")\(reason) · 录音 \(Int((end - start) * 1000)) ms · 收尾 \(Int((now - end) * 1000)) ms · 定稿 \(sentences) 段")
        }
        localStart = nil
        captureEnd = nil
        firstText = false
        sentences = 0
        localFailure = false
        recordingID = UUID()
        let stopped = onRecordingStopped
        onRecordingStopped = nil
        isListening = false
        continuous = false
        localContinuous = false
        releaseInput()
        paused = false
        authorized = false
        cloud = false
        systemMode = false
        lastEmptyResult = .distantPast
        hasTranscript = false
        partial = ""
        prefix = ""
        callback = nil
        onPartial = nil
        stopped?()
    }

    private func fail(_ message: String) {
        let notify = continuous && !shortcutStarting
        localFailure = true
        stop()
        notice = message
        if notify { Notifier.shared.voice("连续语音已停止", text: message) }
    }

    private func stopCapture() {
        pauseFinalization?.cancel()
        pauseFinalization = nil
        micCheck?.cancel()
        micCheck = nil
        feed.detach()
        silence?.cancel()
        silence = nil
        if tapped || engine.isRunning { engine.stop() }
        if tapped {
            engine.inputNode.removeTap(onBus: 0)
            tapped = false
        }
        if active {
            active = false
            BackgroundKeeper.shared.setRecording(false)
        }
    }

    private func cancelRecognition() {
        let previous = buffers
        buffers = nil
        if !finishing { feed.endAudio(previous?.input) }
        feed.endAudio(previous?.retry)
        recognition?.cancel()
        recognition = nil
        recognizer = nil
    }

    private func releaseInput(keepSession: Bool = false) {
        generation += 1
        live?.cancel()
        live = nil
        offline?.cancel()
        offline = nil
        heardSound = false
        quietInput = false
        deadline?.cancel()
        deadline = nil
        if keepSession {
            silence?.cancel()
            silence = nil
            if nextBuffers == nil { feed.detach() }
        } else {
            stopCapture()
            feed.endAudio(nextBuffers?.input)
            feed.endAudio(nextBuffers?.retry)
            nextBuffers = nil
            nextBackup?.close()
            nextBackup = nil
        }
        backup?.close()
        backup = nil
        cloudText = ""
        cancelRecognition()
        if !keepSession { feed = NativeSpeechFeed() }
        finishing = false
    }
}
