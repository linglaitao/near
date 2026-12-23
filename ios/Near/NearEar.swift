import Foundation
import AVFoundation
import Speech

/// 麦克风语音输入：点一下开始听（中文），说完了（再点一下）把整句交回 `onDone`。
///
/// 走系统 `SFSpeechRecognizer`，`requiresOnDeviceRecognition = false`（识别在苹果那边做，
/// 手机上省 CPU）。授权没给时在 `notice` 里说一声，不崩。
///
/// 两种用法：
///   · `listen(onPartial:onDone:)`          —— 听一句
///   · `listenContinuous(onPartial:onDone:)` —— 连发：一句说完 → 回调 → 接着听下一句
///
/// **识别回调里的所有状态都切回主线程再碰**（Kimi 审查：后台线程写 String 是真实 crash 源）。
final class NearEar: ObservableObject {

    static let shared = NearEar()

    @Published private(set) var isListening = false
    /// 出错时（没授权 / 开不了麦克风）给一句提示；界面拿它弹 toast
    @Published var notice: String?
    /// 连发模式开着没（连着听的，一句接一句发给 AI 执行）
    @Published private(set) var continuous = false

    /// 当前这一句听到一半的字。**不 @Published**（一秒十几次会把 ChatView 刷爆）
    private(set) var partial = ""

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var callback: ((String) -> Void)?
    private var onPartial: ((String) -> Void)?
    /// 装了 tap 没有 —— 没装过就 `removeTap` 会去碰 `inputNode`，那一下在没起音频会话时能炸
    private var tapped = false
    /// `endAudio()` 只能调一次（SFSpeech 的 endAudio 不幂等）
    private var endAudioSent = false
    /// 每开一轮 +1；异步授权 / 识别回调对不上就丢掉（连点、停了又开时别插进来）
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

    /// 这句说完了（再点一下麦克风）：**先停引擎、摘 tap**（不然 tap 还往已 endAudio 的
    /// request 里 append，SFSpeech 会抛 ObjC 异常直接崩 —— Kimi 审查第一条），
    /// 再 `endAudio()`；等 `isFinal` 最多 1.5 秒，超时用已经听到的那句
    func endUtterance() {
        guard isListening, !endAudioSent else { return }
        stopCapture()
        endAudioSent = true
        request?.endAudio()
        let my = gen
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.gen == my, self.isListening else { return }
            self.finish(self.partial)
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
        endAudioSent = false

        SFSpeechRecognizer.requestAuthorization { [weak self] st in
            guard let self else { return }
            DispatchQueue.main.async {
                guard self.gen == my else { return }
                guard st == .authorized else {
                    self.fail("语音识别没授权（设置 → 隐私 → 语音识别）")
                    return
                }
                let askRecord: (@escaping (Bool) -> Void) -> Void = { cb in
                    if #available(iOS 17.0, *) {
                        AVAudioApplication.requestRecordPermission(completionHandler: cb)
                    } else {
                        AVAudioSession.sharedInstance().requestRecordPermission(cb)
                    }
                }
                askRecord { ok in
                    DispatchQueue.main.async {
                        guard self.gen == my else { return }
                        guard ok else {
                            self.fail("麦克风没授权（设置 → 隐私 → 麦克风）")
                            return
                        }
                        self.begin()
                    }
                }
            }
        }
    }

    private func begin() {
        guard !engine.isRunning else { return }
        guard let rec = recognizer, rec.isAvailable else {
            fail("系统语音识别不可用：查下网络 / 设置里有没有把语音识别关了")
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement,
                                    options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
            try session.setActive(true)

            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            // 不走端上识别：端上模型吃 CPU（一开语音整机卡），交系统服务
            req.requiresOnDeviceRecognition = false
            request = req

            let input = engine.inputNode
            let fmt = input.outputFormat(forBus: 0)
            guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
                fail("麦克风格式不对，开不了")
                return
            }
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 4096, format: fmt) { [weak req] buffer, _ in
                req?.append(buffer)
            }
            tapped = true
            engine.prepare()
            try engine.start()

            let my = gen
            task = rec.recognitionTask(with: req) { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self, self.gen == my else { return }
                    if let result {
                        let t = result.bestTranscription.formattedString
                        self.partial = t
                        self.onPartial?(t)
                        if result.isFinal { self.finish(t) }
                        return
                    }
                    if error != nil {
                        if self.partial.isEmpty { self.notice = "没听清（识别服务报错）" }
                        // 连发出错别每 0.8 秒重来 —— 停了，给个提示
                        self.continuous = false
                        self.finish(nil)
                    }
                }
            }
        } catch {
            fail("开不了麦克风：\(error.localizedDescription)")
        }
    }

    /// 一句说完（或识别出错）：停引擎，交结果；连发模式（且这轮有字）接着开下一轮
    private func finish(_ text: String?) {
        let cb = callback
        let op = onPartial
        let keep = continuous
        tearDown()
        if let text, !text.isEmpty { cb?(text) }
        guard keep, let cb else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.continuous, !self.isListening else { return }
            self.listenContinuous(onPartial: op, onDone: cb)
        }
    }

    /// 停引擎 + 摘 tap（不动 callback / gen）
    private func stopCapture() {
        if engine.isRunning { engine.stop() }
        if tapped {
            engine.inputNode.removeTap(onBus: 0)
            tapped = false
        }
    }

    private func tearDown() {
        gen += 1
        stopCapture()
        if !endAudioSent, request != nil {
            request?.endAudio()
            endAudioSent = true
        }
        task?.cancel()
        task = nil
        request = nil
        endAudioSent = false
        if isListening { isListening = false }
    }
}
