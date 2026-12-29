import CryptoKit
import SwiftUI

/// 升级模型独立于 IPA。只把通过长度与 SHA-256 校验的下载发布到识别路径。
enum NearSpeechModel {
    static let file = "ggml-base-q5_1.bin"
    static let digest = "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898"
    static let size = 59_707_625
    static let target = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("OfflineSpeech", isDirectory: true).appendingPathComponent(file)

    static var ready: Bool {
        (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize) == size
    }

    static var path: String? {
        ready ? target.path : Bundle.main.path(forResource: "ggml-tiny-q5_1", ofType: "bin", inDirectory: "OfflineSpeech")
    }

    static func install() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = false
        config.allowsExpensiveNetworkAccess = false
        config.allowsConstrainedNetworkAccess = false
        config.timeoutIntervalForResource = 300
        let url = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/" + file)!
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (tmp, response) = try await session.download(from: url)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              try tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else {
            throw URLError(.badServerResponse)
        }
        let bytes = try Data(contentsOf: tmp, options: .mappedIfSafe)
        guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest else {
            throw EngineStateFailure("模型校验未通过，请重新下载")
        }
        try Task.checkCancellation()
        var directory = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var metadata = URLResourceValues()
        metadata.isExcludedFromBackup = true
        try directory.setResourceValues(metadata)
        try bytes.write(to: target, options: .atomic)
    }
}

@MainActor
final class SpeechModelDownload: ObservableObject {
    static let shared = SpeechModelDownload()
    @Published private(set) var downloading = false
    @Published private(set) var status = NearSpeechModel.ready ? "Whisper Base 已就绪" : "当前使用内置 Tiny"
    private var attempted = false

    func start(manual: Bool = false) {
        guard !NearSpeechModel.ready, !downloading, manual || !attempted else { return }
        attempted = true
        downloading = true
        status = "正在准备 Whisper Base · 59.7 MB"
        Task {
            defer { downloading = false }
            do {
                try await NearSpeechModel.install()
                status = "Whisper Base 已就绪"
            } catch {
                status = "暂用内置 Tiny · " + error.localizedDescription
            }
        }
    }
}

struct SpeechModelRow: View {
    @ObservedObject private var model = SpeechModelDownload.shared
    @AppStorage("near.speech.systemContinuous") private var systemContinuous = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("中文听写", systemImage: "waveform")
            Text(model.status).font(.caption).foregroundStyle(Palette.dim)
            if !NearSpeechModel.ready {
                Button("通过 Wi-Fi 下载 Base（59.7 MB）") { model.start(manual: true) }
                    .disabled(model.downloading)
            }
            Toggle("连续语音使用系统识别", isOn: $systemContinuous)
            Text("默认离线分句，停顿后自动发送。打开系统识别后可能使用 Apple 在线识别或已配置的伶鹊。")
                .font(.caption).foregroundStyle(Palette.dim)
        }
        .font(.subheadline).foregroundStyle(Palette.ink)
        .padding(16).contentCard(radius: 20).padding(.horizontal, 16)
    }
}
