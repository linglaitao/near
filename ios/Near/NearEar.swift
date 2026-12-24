import Foundation
import AVFoundation
import Speech

/// 中文听写。单发等用户确认，连发按句提交。所有状态更新都在主线程。
final class NearEar: ObservableObject {

    static let shared = NearEar()

    @Published private(set) var isListening = false
    /// 出错时给一句提示；界面拿它弹 toast
    @Published var notice: String?
    /// 连发模式开着没（连着听的，一句接一句发给 AI 执行）
    @Published private(set) var continuous = false

    /// 听到一半的字。**不 @Published**（一秒十几次会把 ChatView 刷爆）
    private(set) var partial = ""

    private let engine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var callback: ((String) -> Void)?
    private var onPartial: ((String) -> Void)?
    private var tapped = false
    private var active = false
    private var finishing = false
    private var generation = 0
    private var silence: DispatchWorkItem?
    private var prefix = ""
    private var paused = false
    private var authorized = false
    var capturing: Bool { active }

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
        continuous = repeatMode
        isListening = true
        onPartial = update
        callback = done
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

    private func begin() {
        guard let service = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
              service.isAvailable else {
            fail("系统中文语音识别暂不可用，请检查网络和听写设置")
            return
        }
        recognizer = service
        let input = SFSpeechAudioBufferRecognitionRequest()
        input.shouldReportPartialResults = true
        input.requiresOnDeviceRecognition = service.supportsOnDeviceRecognition
        input.taskHint = .dictation
        request = input
        let token = generation
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)
            active = true
            let node = engine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                fail("没有可用的麦克风，请检查音频设备")
                return
            }
            node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                input.append(buffer)
            }
            tapped = true
            recognition = service.recognitionTask(with: input) { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self, self.generation == token else { return }
                    if let result {
                        let text = result.bestTranscription.formattedString
                        if !text.isEmpty { self.update(text) }
                        if result.isFinal { self.complete(); return }
                    }
                    if let error {
                        let e = error as NSError
                        NearLog.log("asr", "\(e.domain) \(e.code) local=\(input.requiresOnDeviceRecognition)")
                        if self.finishing && !self.partial.isEmpty { self.complete() }
                        else if e.code == 1110 && self.continuous && self.partial.isEmpty { self.restart() }
                        else { self.fail(e.code == 1110 ? "没有听清，请再试一次" : "系统识别失败：\(e.localizedDescription)") }
                    }
                }
            }
            engine.prepare()
            try engine.start()
        } catch {
            fail("开不了麦克风：\(error.localizedDescription)")
        }
    }

    private func update(_ text: String) {
        guard partial != prefix + text else { return }
        partial = prefix + text
        onPartial?(partial)
        guard continuous, !finishing else { return }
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
        guard let request, tapped else { complete(); return }
        stopCapture()
        request.endAudio()
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.generation == token else { return }
            self.complete()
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
        releaseInput()
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, self.generation == token, !self.paused else { return }
            self.begin()
        }
    }

    // 朗读时暂停空闲的连发麦克风，避免把自己的回答当成下一条指令。
    func pauseForPlayback() {
        guard continuous, partial.isEmpty, !paused, authorized else { return }
        paused = true
        releaseInput()
    }

    func resumeAfterPlayback() {
        guard paused else { return }
        paused = false
        restart()
    }

    func stop() {
        releaseInput()
        paused = false
        authorized = false
        isListening = false
        continuous = false
        partial = ""
        prefix = ""
        callback = nil
        onPartial = nil
    }

    private func fail(_ message: String) {
        stop()
        notice = message
    }

    private func stopCapture() {
        silence?.cancel()
        silence = nil
        if engine.isRunning { engine.stop() }
        if tapped {
            engine.inputNode.removeTap(onBus: 0)
            tapped = false
        }
    }

    private func releaseInput() {
        generation += 1
        stopCapture()
        recognition?.cancel()
        recognition = nil
        request = nil
        recognizer = nil
        finishing = false
        if active {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            active = false
        }
    }
}
