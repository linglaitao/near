import CryptoKit
import Speech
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
    @Published private(set) var status = "正在检查中文听写资源…"
    @Published private(set) var liveReady = false
    @Published private(set) var supportsLive = false
    private var checking = false
    private var installRequested = false
    private var attempted = false
    private var fallback: String { NearSpeechModel.ready ? "Whisper Base" : "内置 Whisper Tiny" }

    // 打开聊天只检查，不下载。首次本地录音或手动请求时才准备系统资源。
    func prepare(install: Bool = false, manual: Bool = false) {
        if install && (manual || !attempted) { installRequested = true }
        guard !checking, !downloading else { return }
        guard #available(iOS 26.0, *), SpeechTranscriber.isAvailable else {
            status = "本机听写 · \(fallback)"
            return
        }
        checking = true
        Task {
            defer {
                checking = false
                downloading = false
                installRequested = false
            }
            guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "zh-CN")) else {
                NearEar.shared.liveFormat = nil
                liveReady = false
                supportsLive = false
                status = "本机暂不支持中文实时转写 · \(fallback)"
                return
            }
            supportsLive = true
            let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            if await AssetInventory.status(forModules: [module]) != .installed {
                NearEar.shared.liveFormat = nil
                liveReady = false
                guard installRequested else {
                    status = "系统中文资源未就绪 · 暂用\(fallback)"
                    return
                }
                attempted = true
                downloading = true
                status = "系统正在准备中文资源 · 本次仍可离线听写"
                do {
                    let request = try await AssetInventory.assetInstallationRequest(supporting: [module])
                    try await request?.downloadAndInstall()
                } catch {
                    status = "暂用\(fallback) · " + error.localizedDescription
                    return
                }
            }
            guard await AssetInventory.status(forModules: [module]) == .installed,
                  let audio = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
                NearEar.shared.liveFormat = nil
                liveReady = false
                status = "系统中文资源暂不可用 · 暂用\(fallback)"
                return
            }
            NearEar.shared.liveFormat = NearSpeechFormat(locale: locale, audio: audio)
            liveReady = true
            status = "Apple 端侧中文实时转写已就绪"
        }
    }

    func downloadBackup() {
        guard !NearSpeechModel.ready, !downloading, !checking else { return }
        downloading = true
        status = "正在准备备用 Whisper Base · 59.7 MB"
        Task {
            defer { downloading = false }
            do {
                try await NearSpeechModel.install()
                status = "本机听写 · \(fallback)"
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
            if model.supportsLive && !model.liveReady {
                Button("准备系统中文实时转写") { model.prepare(install: true, manual: true) }
                    .disabled(model.downloading)
            } else if !model.supportsLive && !NearSpeechModel.ready {
                Button("通过 Wi-Fi 下载备用 Base（59.7 MB）") { model.downloadBackup() }
                    .disabled(model.downloading)
            }
            Toggle("连续语音允许在线识别", isOn: $systemContinuous)
            Text("默认在本机识别。首次听写可能需要下载系统中文资源，准备好后从下一次录音启用。连发按句自动发送。打开此开关后连发可能使用 Apple 在线识别或已配置的伶鹊。")
                .font(.caption).foregroundStyle(Palette.dim)
        }
        .font(.subheadline).foregroundStyle(Palette.ink)
        .padding(16).contentCard(radius: 20).padding(.horizontal, 16)
        .task { model.prepare() }
    }
}
