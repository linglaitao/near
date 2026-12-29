import Foundation

@main
enum TestSpeechSegments {
    static func main() {
        var detector = SpeechSegments()
        func feed(_ ms: Int, active: Bool) -> [Data] {
            let frame = Data(repeating: active ? 5 : 0, count: 320)
            return (0..<(ms / 10)).compactMap { _ in detector.append(frame) }
        }
        precondition(feed(30_000, active: false).isEmpty)
        precondition(feed(60, active: true).isEmpty)
        precondition(feed(900, active: false).isEmpty)
        for _ in 0..<3 {
            precondition(feed(500, active: true).isEmpty)
            precondition(feed(710, active: false).isEmpty)
            precondition(feed(10, active: false).count == 1)
        }
        precondition(feed(14_100, active: true).count == 1)
        precondition(feed(120, active: true).isEmpty)
        precondition(detector.flush()?.count == 8000)
        precondition(detector.flush() == nil)
        print("PASS continuous PCM silence, brief noise, three sentences, duration limit and final flush")
    }
}
