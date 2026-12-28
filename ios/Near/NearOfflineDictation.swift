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
    #if NEAR_DIRECT
    private let decoder = NearWhisper()
    #endif

    init?(format: AVAudioFormat) {
        guard let convert = LingqueInput.encoder(format) else { return nil }
        encode = convert
        pcm.reserveCapacity(Self.capacity)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !failed, pcm.count < Self.capacity else { return }
        guard let frame = encode(buffer) else { failed = true; return }
        pcm.append(frame.prefix(Self.capacity - pcm.count))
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

    enum Outcome { case success(String), failure(String) }

    func finish(_ reply: @escaping (Outcome) -> Void) {
        lock.lock()
        closed = true
        let bytes = pcm
        let invalid = failed
        pcm = Data()
        lock.unlock()
        guard !invalid else { reply(.failure("无法转换麦克风音频，请检查输入设备")); return }
        guard bytes.count >= 8000 else { reply(.failure("录音太短，请说完一句再点麦克风")); return }
        #if NEAR_DIRECT
        guard let path = Bundle.main.path(forResource: "ggml-tiny-q5_1", ofType: "bin", inDirectory: "OfflineSpeech") else {
            reply(.failure("安装包缺少离线语音模型，请检查 Near 版本"))
            return
        }
        Self.inference.async { [decoder] in
            guard !decoder.cancelled else { return }
            let text = decoder.decode(bytes, model: path)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !decoder.cancelled else { return }
            let failure = decoder.failure ?? "离线模型没有识别出文字，请靠近麦克风再试"
            DispatchQueue.main.async {
                guard !decoder.cancelled else { return }
                if text.isEmpty { reply(.failure(failure)) }
                else { reply(.success(text)) }
            }
        }
        #else
        reply(.failure("请在已内置离线语音模型的 iPhone 上听写"))
        #endif
    }
}
