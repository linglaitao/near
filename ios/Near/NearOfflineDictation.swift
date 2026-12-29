import AVFoundation
import Foundation

/// 每次单发独占转换器、缓冲和取消标志。推理串行，避免快速重录时同时载入两套模型。
final class NearOfflineDictation: @unchecked Sendable {
    private static let inference = DispatchQueue(label: "near.whisper", qos: .userInitiated)
    private static let capacity = 30 * 16_000 * 2
    private let lock = NSLock()
    private let encode: (AVAudioPCMBuffer) -> Data?
    private var pcm = Data()
    private var failed = false
    private var closed = false
    private var segments = SpeechSegments()
    private var inFlight = 0
    private let continuousResult: ((Outcome) -> Void)?

    var hasPendingSpeech: Bool {
        lock.lock()
        defer { lock.unlock() }
        return segments.speaking || inFlight > 0
    }
    #if NEAR_DIRECT
    private let decoder = NearWhisper()
    #endif

    init?(format: AVAudioFormat, onSentence: ((Outcome) -> Void)? = nil) {
        continuousResult = onSentence
        guard let convert = LingqueInput.encoder(format) else { return nil }
        encode = convert
        pcm.reserveCapacity(Self.capacity)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !failed, pcm.count < Self.capacity else { return }
        guard let frame = encode(buffer) else {
            failed = true
            if let reply = continuousResult {
                DispatchQueue.main.async { reply(.failure("麦克风输入格式已改变，请重新开启连续语音")) }
            }
            return
        }
        guard let reply = continuousResult else {
            pcm.append(frame.prefix(Self.capacity - pcm.count))
            return
        }
        if let bytes = segments.append(frame) { submit(bytes, reply) }
    }

    // 停止连发时先交付最后一句。会话切换调用 cancel，直接丢弃旧录音。
    func drain(completion: @escaping () -> Void) {
        lock.lock()
        closed = true
        if let reply = continuousResult, let bytes = segments.flush() { submit(bytes, reply) }
        lock.unlock()
        Self.inference.async { DispatchQueue.main.async { completion() } }
    }

    // 录音回调只排队，不等模型。短句连续抵达也保持顺序并限制积压。
    private func submit(_ bytes: Data, _ reply: @escaping (Outcome) -> Void) {
        guard inFlight < 4 else {
            failed = true
            DispatchQueue.main.async { reply(.failure("语音识别积压，已停止连发，请稍后再试")) }
            return
        }
        inFlight += 1
        decode(bytes) { [weak self] outcome in
            guard let self else { return }
            self.lock.lock()
            self.inFlight -= 1
            self.lock.unlock()
            reply(outcome)
        }
    }

    func cancel() {
        #if NEAR_DIRECT
        decoder.cancelled = true
        #endif
        lock.lock()
        closed = true
        pcm = Data()
        lock.unlock()
    }

    enum Outcome { case success(String), failure(String), empty }

    func finish(_ reply: @escaping (Outcome) -> Void) {
        lock.lock()
        closed = true
        let bytes = pcm
        let invalid = failed
        pcm = Data()
        lock.unlock()
        guard !invalid else { reply(.failure("无法转换麦克风音频，请检查输入设备")); return }
        guard bytes.count >= 8000 else { reply(.failure("录音太短，请说完一句再点麦克风")); return }
        decode(bytes, reply)
    }

    private func decode(_ bytes: Data, _ reply: @escaping (Outcome) -> Void) {
        #if NEAR_DIRECT
        Self.inference.async { [decoder] in
            guard !decoder.cancelled else { return }
            guard let path = NearSpeechModel.path else {
                DispatchQueue.main.async { reply(.failure("安装包缺少离线语音模型，请检查 Near 版本")) }
                return
            }
            let text = decoder.decode(bytes, model: path)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !decoder.cancelled else { return }
            let failure = decoder.failure
            DispatchQueue.main.async {
                guard !decoder.cancelled else { return }
                if let failure { reply(.failure(failure)) }
                else if text.isEmpty { reply(.empty) }
                else { reply(.success(text)) }
            }
        }
        #else
        DispatchQueue.main.async { reply(.failure("请在已内置离线语音模型的 iPhone 上听写")) }
        #endif
    }
}
