import Foundation

/// 16 kHz 单声道 Int16。保留起音前 240 ms，累计 180 ms 人声才提交。
struct SpeechSegments {
    private var audio = Data()
    private var voiced = 0
    private var quiet = 0
    private var noise = 55.0
    private let bytesPerMS = 32
    private let maximumMS: Int
    private let pauseMS: Int
    var speaking: Bool { voiced > 0 }

    init(preview: Bool = false) {
        // 单发只是更新草稿，可以更早切段。连发保留较长的停顿阈值，避免过早发送。
        maximumMS = preview ? 6_000 : 14_000
        pauseMS = preview ? 480 : 720
    }

    mutating func append(_ frame: Data) -> Data? {
        guard frame.count >= 2 else { return nil }
        let energy = frame.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Double in
            var sum = 0.0
            for offset in stride(from: 0, to: bytes.count - 1, by: 2) {
                let value = Double(bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self))
                sum += value * value
            }
            return (sum / Double(bytes.count / 2)).squareRoot()
        }
        audio.append(frame)
        if energy > max(130, noise * 2.8) {
            voiced += frame.count
            quiet = 0
        } else {
            if !speaking {
                noise = min(500, noise * 0.96 + energy * 0.04)
                if audio.count > 240 * bytesPerMS { audio.removeFirst(audio.count - 240 * bytesPerMS) }
                return nil
            }
            quiet += frame.count
        }
        if quiet >= pauseMS * bytesPerMS || audio.count >= maximumMS * bytesPerMS { return flush() }
        return nil
    }

    mutating func flush() -> Data? {
        defer { audio = Data(); voiced = 0; quiet = 0 }
        guard voiced >= 180 * bytesPerMS else { return nil }
        if audio.count < 8000 { audio.append(Data(count: 8000 - audio.count)) }
        return audio
    }
}
