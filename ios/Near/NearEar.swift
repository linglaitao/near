import Foundation
import AVFoundation
import Speech

/// 麦克风语音输入：点一下开始听（中文），说完把整句交回 `onDone`。
///
/// 走系统 `SFSpeechRecognizer`：这台机器支持端上识别就优先端上（不走网），
/// 不支持才用系统的识别服务。授权没给时在 `partial` 里说一声，不崩。
///
/// 两种用法：
///   · `listen(onDone:)`          —— 听一句，说完回调一次就停（麦克风按钮）
///   · `listenContinuous(onDone:)` —— 连发：说完一句 → 回调 → 接着听下一句，直到 `stop()`
final class NearEar: ObservableObject {

    static let shared = NearEar()

    @Published private(set) var isListening = false
    /// 出错时（没授权 / 开不了麦克风）给一句提示；界面拿它弹 toast
    @Published var notice: String?
    /// 连发模式开着没（连着听的，一句接一句发给 AI 执行）
    @Published private(set) var continuous = false

    /// 当前这一句听到一半的字。
    ///
    /// **不 @Published**：部分结果一秒来十几次，`ChatView` 又整个观察着 `ear` ——
    /// 每来一次就把整页（含 `rows` 的 O(items) 重算）刷一遍 → 一开语音就卡
    private(set) var partial = ""

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var callback: ((String) -> Void)?
    /// 听到一半的字实时交出去（给输入框打字用）。**不走 @Published**
    private var onPartial: ((String) -> Void)?
    /// 装了 tap 没有 —— 没装过就 `removeTap` 会去碰 `inputNode`，那一下在没起音频会话时能炸
    private var tapped = false
    /// 每开一轮 +1；异步授权回来时对不上就丢掉（连点、点了又停时别插进来）
    private var gen = 0

    private init() {}

    // MARK: - 开听

    /// 听一句（说完自动停）
    func listen(onPartial: ((String) -> Void)? = nil, onDone: @escaping (String) -> Void) {
        if isListening { tearDown() }
        continuous = false
        self.onPartial = onPartial
        callback = onDone
        beginFlow()
    }

    /// 连发：一句说完 → 交给 `onDone` → 接着听下一句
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

    /// 这句说完了（再点一下麦克风）：叫识别收尾。
    /// 等 `isFinal` 最多 1.5 秒，超时就用已经听到的那句 —— 别让人干等
    func endUtterance() {
        guard isListening else { return }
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
            self.isListening = false
        }
    }

    private func beginFlow() {
        gen += 1
        let my = gen
        isListening = true
        partial = ""

        SFSpeechRecognizer.requestAuthorization { [weak self] st in
            guard let self else { return }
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
                    guard self.gen == my else { return }   // 这轮已经被停掉了
                    guard ok else {
                        self.fail("麦克风没授权（设置 → 隐私 → 麦克风）")
                        return
                    }
                    self.begin()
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
            // **不走端上识别**：端上模型一开就吃 CPU（主人说一开语音整机卡）。
            // 交给系统服务（跟鱼袋一样走云），手机上轻得多
            req.requiresOnDeviceRecognition = false
            request = req

            let input = engine.inputNode
            let fmt = input.outputFormat(forBus: 0)
            guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
                fail("麦克风格式不对，开不了")
                return
            }
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 4096, format: fmt) { buffer, _ in
                req.append(buffer)
            }
            tapped = true
            engine.prepare()
            try engine.start()

            task = rec.recognitionTask(with: req) { [weak self] result, error in
                guard let self else { return }
                if let result {
                    let t = result.bestTranscription.formattedString
                    self.partial = t
                    // 一半的字实时给输入框（不经过 @Published）
                    let cb = self.onPartial
                    DispatchQueue.main.async { cb?(t) }
                    if result.isFinal { DispatchQueue.main.async { self.finish(t) } }
                }
                if error != nil {
                    DispatchQueue.main.async {
                        if self.partial.isEmpty { self.notice = "没听清（识别服务报错）" }
                        self.finish(nil)
                    }
                }
            }
        } catch {
            fail("开不了麦克风：\(error.localizedDescription)")
        }
    }

    /// 一句说完（或识别出错）：停引擎，交结果；连发模式接着开下一轮
    private func finish(_ text: String?) {
        tearDown()
        let cb = callback
        if let text, !text.isEmpty { cb?(text) }
        guard continuous, let cb else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.continuous else { return }
            self.listenContinuous(onPartial: self.onPartial, onDone: cb)
        }
    }

    private func tearDown() {
        gen += 1
        if engine.isRunning { engine.stop() }
        if tapped {
            engine.inputNode.removeTap(onBus: 0)
            tapped = false
        }
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        if isListening { isListening = false }
    }
}
