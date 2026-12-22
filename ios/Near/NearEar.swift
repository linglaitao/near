import Foundation
import AVFoundation
import Speech

/// 麦克风语音输入：点一下开始听（中文），说完把整句交回 `onDone`。
///
/// 走系统 `SFSpeechRecognizer`：这台机器支持端上识别就优先端上（不走网），
/// 不支持才用系统的识别服务。授权没给时在 `partial` 里说一声。
final class NearEar: ObservableObject {

    static let shared = NearEar()

    @Published private(set) var isListening = false
    @Published private(set) var partial = ""

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var onDone: ((String) -> Void)?

    private init() {}

    /// 点一下开始听；说完（isFinal）把整句交回 `onDone`。
    func listen(onDone: @escaping (String) -> Void) {
        self.onDone = onDone
        isListening = true
        partial = ""
        SFSpeechRecognizer.requestAuthorization { [weak self] st in
            guard let self else { return }
            guard st == .authorized else {
                DispatchQueue.main.async {
                    self.partial = "语音识别没授权（设置 → 隐私 → 语音识别）"
                    self.isListening = false
                }
                return
            }
            AVAudioSession.sharedInstance().requestRecordPermission { ok in
                DispatchQueue.main.async {
                    guard ok else {
                        self.partial = "麦克风没授权（设置 → 隐私 → 麦克风）"
                        self.isListening = false
                        return
                    }
                    self.begin()
                }
            }
        }
    }

    private func begin() {
        guard !engine.isRunning else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement,
                                    options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
            try session.setActive(true)

            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            if recognizer?.supportsOnDeviceRecognition == true { req.requiresOnDeviceRecognition = true }
            request = req

            let input = engine.inputNode
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in
                req.append(buffer)
            }
            engine.prepare()
            try engine.start()

            task = recognizer?.recognitionTask(with: req) { [weak self] result, error in
                guard let self else { return }
                if let result {
                    let t = result.bestTranscription.formattedString
                    DispatchQueue.main.async { self.partial = t }
                    if result.isFinal { DispatchQueue.main.async { self.finish(t) } }
                }
                if error != nil { DispatchQueue.main.async { self.stop() } }
            }
        } catch {
            partial = "开不了麦克风：\(error.localizedDescription)"
            stop()
        }
    }

    private func finish(_ text: String) {
        let cb = onDone
        onDone = nil
        stop()
        if !text.isEmpty { cb?(text) }
    }

    func stop() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        if isListening { isListening = false }
    }
}
