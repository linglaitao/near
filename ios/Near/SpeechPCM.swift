import AVFoundation
import Foundation

/// 把系统合成的单声道音频留在内存里。只有拿到非静音样本才交给播放器。
final class SpeechPCM {
    private let lock = NSLock()
    private var rate: UInt32 = 0
    private var samples = Data()
    private var peak = 0
    private var finished = false

    enum Output {
        case audio(Data)
        case failed(String)
    }

    /// 在 write 的回调内同步复制，不能跨队列持有系统可能重用的 buffer。
    func consume(_ audio: AVAudioBuffer) -> Output? {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return nil }
        guard let buffer = audio as? AVAudioPCMBuffer else {
            finished = true
            return .failed("系统合成返回未知格式")
        }
        let count = Int(buffer.frameLength)
        if count <= 1 {
            finished = true
            guard rate > 0, peak > 10 else { return .failed("系统合成只返回空白或静音") }
            return .audio(Self.wave(samples, rate: rate))
        }
        let hz = buffer.format.sampleRate
        guard hz >= 8000, hz <= 192000, rate == 0 || rate == UInt32(hz),
              buffer.format.channelCount > 0, samples.count + count * 2 <= 12 * 1024 * 1024 else {
            finished = true
            return .failed("系统合成格式变化或音频过长")
        }
        rate = UInt32(hz)
        let step = buffer.stride
        var chunk = [Int16](repeating: 0, count: count)
        if let p = buffer.floatChannelData?[0] {
            for i in 0..<count {
                let v = p[i * step]
                if v.isFinite { chunk[i] = Int16(max(-1, min(1, v)) * 32767) }
            }
        } else if let p = buffer.int16ChannelData?[0] {
            for i in 0..<count { chunk[i] = p[i * step] }
        } else {
            finished = true
            return .failed("系统合成采样格式不支持")
        }
        for value in chunk { peak = max(peak, abs(Int(value))) }
        chunk.withUnsafeBytes { samples.append(contentsOf: $0) }
        return nil
    }

    /// iOS 为小端字节序。单声道、16 位 PCM，和内置的离线播放测试一致。
    static func wave(_ pcm: Data, rate: UInt32) -> Data {
        var data = Data()
        func put<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        put(UInt32(36 + pcm.count))
        data.append(contentsOf: "WAVEfmt ".utf8)
        put(UInt32(16))
        put(UInt16(1))
        put(UInt16(1))
        put(rate)
        put(rate * 2)
        put(UInt16(2))
        put(UInt16(16))
        data.append(contentsOf: "data".utf8)
        put(UInt32(pcm.count))
        data.append(pcm)
        return data
    }
}
