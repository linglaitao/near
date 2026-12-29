import SwiftUI

/// 仅这个小视图订阅播放变化，避免带动聊天列表一起刷新。
struct StopReadingButton: View {
    @ObservedObject private var speaker = NearSpeaker.shared

    var body: some View {
        if speaker.isSpeaking {
            Button {
                speaker.stop()
            } label: {
                Label("停止朗读", systemImage: "stop.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 44)
                    .background {
                        if VisualTheme.isStudio {
                            StudioPanel(fill: Color(red: 0.68, green: 0.05, blue: 0.26))
                        } else {
                            Capsule().fill(Color(red: 0.72, green: 0.09, blue: 0.17))
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("取消合成并停止当前语音，不中断对话任务")
            .padding(.vertical, 3)
        }
    }
}
// **`AVSpeechSynthesizer` / `AVSpeechSynthesisVoice` 在 AVFoundation 里。**
// SwiftUI 不转发它 —— 少这一行就是 `cannot find type ... in scope`
import AVFoundation

// MARK: - 「音色」页
//
// 路线图第⑤段「通用 · 朗读 TTS」里最后一格。以前写「App 未实现」——
// 但系统的 `AVSpeechSynthesisVoice.speechVoices()` 一直在，中文那几条
// 拿出来就能选。
//
// **存 identifier 不存下标**：系统加的语音会变，按下标存换个系统版本
// 就串到别的音色上去了（`NearSpeaker.voiceKey` 那段注释）。
//
// 规矩：列表只列**系统真有的中文音色**；一条都没有就说「这台机器上没有
// 中文音色」，不摆一个假选项让人点了没声音。

struct VoicePage: View {

    var toast: (String) -> Void

    @State private var voices: [AVSpeechSynthesisVoice] = []
    @State private var selected: String = ""
    /// 正在试听的那条（防连点、也让按钮有个反应）
    @State private var playing: String?

    // 语音模型（OpenAI 兼容 /audio/speech）配置
    @ObservedObject private var speaker = NearSpeaker.shared
    @State private var api = NearVoiceConfig(provider: "openai")
    @State private var drafts: [String: NearVoiceConfig] = [:]
    @State private var loaded = false
    @State private var configError = ""
    private var apiKind: String { api.provider }


    var body: some View {
        VStack(spacing: 18) {
            Color.clear.frame(height: 8)

            explain
            SpeechModelRow()
            apiCard
            listCard

            Text("下面的系统音色仅在使用系统朗读时生效。可在 iPhone 辅助功能设置里安装更多语音。")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dimFaint)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.top, 2)
        }
        .task {
            // 现读：系统语音表在装了新语音之后会变，
            // 缓存一份就会看到过期的列表
            voices = NearSpeaker.chineseVoices
            selected = NearSpeaker.currentVoice?.identifier ?? ""
            if !loaded { selectProvider(NearVoiceConfig.kind) }
        }
    }

    private func selectProvider(_ kind: String) {
        do {
            if loaded { drafts[apiKind] = api }
            api = try drafts[kind] ?? NearVoiceConfig.load(kind)
            if kind == "lingque", api.address == NearVoiceConfig.lingqueURL {
                api.address = NearVoiceConfig.lingqueHTTP
            }
            loaded = true
            configError = ""
        } catch { configError = error.localizedDescription }
    }

    private func saveAPI() -> Bool {
        do {
            try api.save()
            configError = ""
            return true
        } catch {
            configError = error.localizedDescription
            return false
        }
    }

    /// 语音模型卡片：OpenAI 兼容 /audio/speech。地址空着就用下面那堆系统音色
    private var apiCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("语音模型")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .tracking(0.6)
                .foregroundStyle(Palette.dim)
            Picker("接口类型", selection: Binding(get: { apiKind }, set: selectProvider)) {
                Text("OpenAI 兼容").tag("openai")
                Text("MiniMax").tag("minimax")
                Text("伶鹊").tag("lingque")
            }
            .pickerStyle(.segmented)
            field("接口地址",
                  apiKind == "lingque" ? "留空使用官方整段合成，或填自定义 wss 地址"
                  : (apiKind == "minimax" ? "https://api.minimax.cn/v1/t2a_v2" : "https://…/v1/audio/speech"),
                  $api.address)
            field(api.key.isEmpty ? "API Key" : "API Key · 已填写（隐藏）", "sk-…", $api.key, secure: true)
            if apiKind != "lingque" {
                field("模型", apiKind == "minimax" ? "speech-2.8-hd" : "默认 tts-1，可填兼容模型名", $api.model)
            }
            field("音色",
                  apiKind == "lingque" ? "平台音色 ID"
                  : (apiKind == "minimax" ? "voice_id，例如 male-qn-qingse" : "音色 ID，例如 alloy"),
                  $api.voice)
            if !configError.isEmpty {
                Text(configError).font(.caption).foregroundStyle(.red)
                Button("重新读取已保存的设置") {
                    drafts.removeAll()
                    loaded = false
                    selectProvider(NearVoiceConfig.kind)
                }
            } else if let status = speaker.modelStatus {
                Text(status).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Button("保存") {
                    guard saveAPI() else { return }
                    toast(api.usesSystem ? "已选择系统朗读" : "设置已保存，可点试听验证合成和播放")
                }
                .disabled(!loaded)
                .buttonStyle(.bordered)
                Button("试听") {
                    guard saveAPI() else { return }
                    speaker.say("你好主人，我是这个音色。", manual: true, notice: toast)
                }
                .disabled(!loaded)
                .buttonStyle(.bordered)
                Button("播放测试") {
                    NearSpeaker.shared.testOutput(notice: toast)
                }
                .buttonStyle(.bordered)
            }
            Button("系统直读测试（中文）") {
                NearSpeaker.shared.preview(NearSpeaker.currentVoice, notice: toast)
            }
            .buttonStyle(.bordered)
            Text("系统直读测试跳过语音模型。播放测试会离线播放英语数数。听不到时请调高媒体音量，并检查蓝牙输出。")
                .font(.caption)
                .foregroundStyle(Palette.dim)
            Text("OpenAI 兼容可填域名、/v1 或完整合成地址，留空使用系统音色。MiniMax 和伶鹊留空使用各自默认地址，需提供 Key 和音色 ID。各服务的 Key 分开存入钥匙串。"
                 + "自动朗读和试听使用相同的服务，失败时不会切换为系统音色。\n单次听写使用内置 Whisper，录音不上传。说完再点一次麦克风，文字会填入输入框。首次听写会在 Wi-Fi 下准备 Base 模型，下载期间仍可使用内置模型。")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dimFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentCard(radius: 20)
        .padding(.horizontal, 16)
    }

    private func field(_ label: String, _ hint: String, _ text: Binding<String>, secure: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dim)
            Group {
                if secure { SecureField(hint, text: text) }
                else { TextField(hint, text: text) }
            }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(.footnote))
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(NearPill().fill(Palette.cardSoft))
                .overlay(NearPill().stroke(Palette.line, lineWidth: 1))
        }
    }

    private var explain: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("当前朗读服务")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .tracking(0.6)
                .foregroundStyle(Palette.dim)
            Text(NearVoiceConfig.savedVoiceName)
                .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .medium))
                .foregroundStyle(Palette.ink)
            Text("手动朗读、前台和后台自动朗读都使用这里已保存的服务。")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dimFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentCard(radius: 20)
        .padding(.horizontal, 16)
    }

    private var listCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("系统里的中文音色")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                    .tracking(0.6)
                    .foregroundStyle(Palette.dim)
                Text("\(voices.count)")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dimFaint)
                Spacer()
            }
            .padding(.horizontal, 6)

            VStack(spacing: 0) {
                if voices.isEmpty {
                    Text("这台机器上没有中文音色 —— 去系统设置里装一个")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.dimFaint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    ForEach(Array(voices.indices), id: \.self) { i in
                        row(voices[i])
                        if i < voices.count - 1 {
                            Divider()
                                .overlay(Palette.hairline.opacity(0.14))
                                .padding(.leading, 16)
                        }
                    }
                }
            }
            .contentCard(radius: 20)
            .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 20, style: .continuous))
        }
        .padding(.horizontal, 16)
    }

    private func row(_ v: AVSpeechSynthesisVoice) -> some View {
        let on = v.identifier == selected
        let busy = playing == v.identifier
        return HStack(spacing: 10) {
            Button {
                select(v)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(v.name)
                        .font(.system(.footnote, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? Palette.ink : Palette.inkSoft)
                    Text(v.language + (v.quality == .enhanced ? " · 增强" : ""))
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.dimFaint)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if on {
                Image(systemName: "checkmark")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .bold))
                    .foregroundStyle(Palette.ink)
            }

            // 与正式朗读共用音频会话管理和麦克风暂停逻辑。
            Button {
                preview(v)
            } label: {
                if busy {
                    ProgressView().scaleEffect(0.5).frame(width: 16, height: 16)
                } else {
                    Image(systemName: "play.circle")
                        .font(VisualTheme.isStudio ? .studio() : .system(.body))
                        .foregroundStyle(Palette.dim)
                }
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func select(_ v: AVSpeechSynthesisVoice) {
        selected = v.identifier
        NearSpeaker.setVoice(v.identifier)
        toast("系统朗读音色已设为「\(v.name)」")
    }

    private func preview(_ v: AVSpeechSynthesisVoice) {
        guard playing == nil else { return }
        playing = v.identifier
        NearSpeaker.shared.preview(v, notice: toast)
        // 一句大概两秒多；到了就放开按钮（不等 delegate，
        // 那个回调拿不到「哪一条结束了」）
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if playing == v.identifier { playing = nil }
        }
    }
}
