import AVFoundation
import Foundation

/// 一次听写的备用通道。原生识别期间只在内存中保留当前句的 PCM。
final class LingqueInput {
    private let id = UUID().uuidString
    private var socket: URLSessionWebSocketTask?
    private var pending = Data()
    private var started = false
    private var ending = false
    private var sending = false
    private var sentEnd = false
    private var overflow = false
    var failed: ((String) -> Void)?
    var sentence: ((String, Bool) -> Void)?
    var finished: (() -> Void)?

    static func encoder(_ source: AVAudioFormat) -> ((AVAudioPCMBuffer) -> Data?)? {
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: source, to: target) else { return nil }
        return { buffer in
            let count = Double(buffer.frameLength) * 16000 / source.sampleRate
            guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(count) + 256) else { return nil }
            var used = false
            let status = converter.convert(to: out, error: nil) { _, state in
                if used { state.pointee = .noDataNow; return nil }
                used = true
                state.pointee = .haveData
                return buffer
            }
            guard status != .error, let samples = out.int16ChannelData else { return nil }
            return Data(bytes: samples[0], count: Int(out.frameLength) * 2)
        }
    }

    func append(_ data: Data?) {
        guard !ending, !overflow else { return }
        guard let data, pending.count + data.count <= 32000 * 90 else {
            overflow = true
            pending.removeAll()
            if socket != nil { failed?("伶鹊音频转换失败或积压过长，请重新说") }
            return
        }
        pending.append(data)
        pump()
    }

    private func frame(_ action: String, _ payload: [String: Any]) throws -> URLSessionWebSocketTask.Message {
        let body: [String: Any] = [
            "header": ["action": action, "task_id": id, "streaming": "duplex"],
            "payload": payload
        ]
        return .string(String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self))
    }

    func open(key: String) {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            failed?("伶鹊未配置识别密钥，未发送录音")
            return
        }
        guard !overflow else { failed?("无法保留完整录音，请重新说"); return }
        guard let url = URL(string: "wss://convai-platform.aliyuncs.com/api-ws/v1/convai-asr/inference") else {
            failed?("伶鹊识别地址无效")
            return
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let ws = URLSession.shared.webSocketTask(with: request)
        socket = ws
        ws.resume()
        DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self] in
            guard let self, self.socket === ws, !self.started else { return }
            self.failed?("伶鹊识别连接超时，请检查网络")
        }
        Task { @MainActor in
            do {
                try await ws.send(frame("run-task", [
                    "task_group": "audio", "task": "asr", "function": "recognition",
                    "model": "Qwen-Audio-ASR-VoicePica",
                    "parameters": ["format": "pcm", "sample_rate": 16000,
                                   "language_hints": ["zh"], "max_sentence_silence": 800] as [String: Any],
                    "input": [String: Any]()
                ]))
                while socket === ws {
                    let message = try await ws.receive()
                    guard socket === ws else { return }
                    let data: Data
                    switch message {
                    case .string(let line): data = Data(line.utf8)
                    case .data(let bytes): data = bytes
                    @unknown default: failed?("伶鹊返回了未知的消息格式"); return
                    }
                    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                          let header = obj["header"] as? [String: Any] else {
                        failed?("无法解析伶鹊识别回包，请检查模型配置")
                        return
                    }
                    guard (header["task_id"] as? String ?? id) == id else { continue }
                    switch header["event"] as? String {
                    case "task-started":
                        started = true
                        pump()
                    case "result-generated":
                        if let payload = obj["payload"] as? [String: Any],
                           let output = payload["output"] as? [String: Any],
                           let part = output["sentence"] as? [String: Any],
                           let text = part["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            sentence?(text, part["sentence_end"] as? Bool == true)
                        }
                    case "task-finished":
                        finished?()
                        return
                    case "task-failed":
                        failed?("伶鹊识别失败，\(header["error_code"] as? String ?? "请检查语音模型配置")")
                        return
                    default: break
                    }
                }
            } catch {
                guard socket === ws else { return }
                let code = (ws.response as? HTTPURLResponse)?.statusCode ?? 0
                failed?([401, 403].contains(code) ? "伶鹊 Key 无效或未开通 ASR" : "伶鹊识别连接中断，请重试")
            }
        }
    }

    func finish() {
        ending = true
        pump()
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, self.socket != nil else { return }
            self.failed?("伶鹊识别收尾超时，未发送")
        }
    }

    // 串行发送，早点击结束也必须等 task-started 和最后一帧音频。
    private func pump() {
        guard let ws = socket, started, !sending, !sentEnd, !pending.isEmpty || ending else { return }
        sending = true
        Task { @MainActor in
            defer { sending = false }
            do {
                while socket === ws, !pending.isEmpty {
                    let bytes = Data(pending.prefix(6400))
                    pending.removeFirst(bytes.count)
                    try await ws.send(.data(bytes))
                }
                if socket === ws, ending {
                    sentEnd = true
                    try await ws.send(frame("finish-task", ["input": [String: Any]()]))
                }
            } catch {
                if socket === ws { failed?("伶鹊音频发送失败，请重试") }
            }
        }
    }

    func close() {
        failed = nil
        sentence = nil
        finished = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        pending.removeAll()
    }
}
