import AVFoundation
import Speech

/// 音频引擎必须同步启动（快捷指令会立即查 capturing）。只缓存已安装的语言和格式，
/// 不缓存转写器，每次录音使用独立的分析器和输入流。
struct NearSpeechFormat {
    let locale: Locale
    let audio: AVAudioFormat
}

protocol NearSpeechStream: AnyObject {
    func append(_ buffer: AVAudioPCMBuffer)
    func finalizePause() async
    func finish()
    func cancel()
}

@available(iOS 26.0, *)
final class NearLiveDictation: NearSpeechStream {
    enum Event {
        case text(String, final: Bool)
        case finished
        case failure(String)
    }

    private enum InputFailure: LocalizedError {
        case format, overflow
        var errorDescription: String? {
            switch self {
            case .format: return "麦克风格式改变，请重新开始听写"
            case .overflow: return "中文转写处理积压，请重新开始听写"
            }
        }
    }

    private let converter: AVAudioConverter
    private let analyzer: SpeechAnalyzer
    private let input: AsyncThrowingStream<AnalyzerInput, Error>.Continuation
    private let worker: Task<Void, Never>

    init?(source: AVAudioFormat, target: NearSpeechFormat, receive: @escaping (Event) -> Void) {
        guard let converter = AVAudioConverter(from: source, to: target.audio) else { return nil }
        self.converter = converter
        let (stream, continuation) = AsyncThrowingStream<AnalyzerInput, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(128))
        input = continuation
        let transcriber = SpeechTranscriber(locale: target.locale, preset: .progressiveTranscription)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        worker = Task {
            do {
                try await withTaskCancellationHandler {
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            for try await result in transcriber.results {
                                try Task.checkCancellation()
                                let event = Event.text(String(result.text.characters), final: result.isFinal)
                                DispatchQueue.main.async { receive(event) }
                            }
                        }
                        group.addTask {
                            if let end = try await analyzer.analyzeSequence(stream) {
                                try Task.checkCancellation()
                                try await analyzer.finalizeAndFinish(through: end)
                            } else {
                                await analyzer.cancelAndFinishNow()
                            }
                        }
                        do {
                            while try await group.next() != nil {}
                        } catch {
                            continuation.finish()
                            group.cancelAll()
                            await analyzer.cancelAndFinishNow()
                            throw error
                        }
                    }
                } onCancel: {
                    continuation.finish()
                    Task { await analyzer.cancelAndFinishNow() }
                }
                try Task.checkCancellation()
                DispatchQueue.main.async { receive(.finished) }
            } catch {
                guard !Task.isCancelled else { return }
                let cause = error as NSError
                let detail = "\(cause.domain) \(cause.code) · \(cause.localizedDescription)"
                DispatchQueue.main.async { receive(.failure(detail)) }
            }
        }
    }

    // tap 串行调用。交给异步分析器的缓冲必须独立于引擎下一次回调。
    func append(_ buffer: AVAudioPCMBuffer) {
        let target = converter.outputFormat
        guard buffer.frameLength > 0 else { return }
        guard buffer.format == converter.inputFormat,
              let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity:
                AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 256)
        else { input.finish(throwing: InputFailure.format); return }
        var used = false
        let status = converter.convert(to: out, error: nil) { _, state in
            if used { state.pointee = .noDataNow; return nil }
            used = true
            state.pointee = .haveData
            return buffer
        }
        guard status != .error else { input.finish(throwing: InputFailure.format); return }
        if out.frameLength > 0, case .dropped = input.yield(AnalyzerInput(buffer: out)) {
            input.finish(throwing: InputFailure.overflow)
        }
    }

    // 只确认已经消费的音频。继续使用同一输入流，后续收音不受影响。
    func finalizePause() async {
        guard !Task.isCancelled, !worker.isCancelled else { return }
        try? await analyzer.finalize(through: nil)
    }

    func finish() { input.finish() }
    func cancel() {
        worker.cancel()
        input.finish()
    }
}
