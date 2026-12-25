import SwiftUI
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
    @State private var apiURL = ""
    @State private var apiKey = ""
    @State private var apiModel = ""
    @State private var apiVoice = ""
    @State private var apiKind = "openai"   // openai | minimax


    var body: some View {
        VStack(spacing: 18) {
            Color.clear.frame(height: 8)

            explain
            apiCard
            listCard

            Text("音色是系统给的，装上新的语音（设置 → 辅助功能 → 朗读内容 → 声音）"
                 + "这里就会多一条。选了立刻生效，下一句就用它念。")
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
            apiURL = NearVoiceConfig.url
            apiKey = NearVoiceConfig.apiKey
            apiModel = NearVoiceConfig.model
            apiVoice = NearVoiceConfig.voice
            apiKind = NearVoiceConfig.kind
        }
    }

    private func saveAPI() -> Bool {
        guard NearVoiceConfig.setAPIKey(apiKey) else {
            toast("钥匙串写入失败，语音设置未更改")
            return false
        }
        NearVoiceConfig.setURL(apiURL)
        NearVoiceConfig.setModel(apiModel)
        NearVoiceConfig.setVoice(apiVoice)
        NearVoiceConfig.setKind(apiKind)
        return true
    }

    /// 语音模型卡片：OpenAI 兼容 /audio/speech。地址空着就用下面那堆系统音色
    private var apiCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("语音模型")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .tracking(0.6)
                .foregroundStyle(Palette.dim)
            Picker("接口类型", selection: $apiKind) {
                Text("OpenAI 兼容").tag("openai")
                Text("MiniMax").tag("minimax")
                Text("伶鹊").tag("lingque")
            }
            .pickerStyle(.segmented)
            field("接口地址",
                  apiKind == "lingque" ? "wss://convai-platform.aliyuncs.com/api-ws/v1/inference"
                  : (apiKind == "minimax" ? "https://api.minimax.cn/v1/t2a_v2" : "https://…/v1/audio/speech"),
                  $apiURL)
            field("API Key", "sk-…", $apiKey)
            field("模型",
                  apiKind == "lingque" ? "伶鹊不用填（由音色决定）"
                  : (apiKind == "minimax" ? "speech-2.8-hd" : "默认 tts-1，可填兼容模型名"),
                  $apiModel)
            field("音色",
                  apiKind == "lingque" ? "平台音色 ID（UUID）"
                  : (apiKind == "minimax" ? "voice_id，例如 nearling01" : "例如 alloy / 中文女声"),
                  $apiVoice)
            HStack(spacing: 10) {
                Button("保存") {
                    guard saveAPI() else { return }
                    toast(NearVoiceConfig.isConfigured ? "存好了，之后朗读走语音模型" : "存好了，地址空着 —— 还是用系统音色")
                }
                .buttonStyle(.bordered)
                Button("试听") {
                    guard saveAPI() else { return }
                    toast(NearVoiceConfig.isConfigured ? "正在试听，模型不可用时改用系统音色" : "正在试听系统音色")
                    NearSpeaker.shared.say("你好主人，我是这个音色。", manual: true, notice: toast)
                }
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
            Text("伶鹊地址留空使用默认地址，需填写 API Key 和音色 ID。选择伶鹊并保存 Key 后，语音输入优先在 iPhone 识别，失败时会将当前录音发给伶鹊云端识别。OpenAI 兼容：POST {model, voice, input} 拿音频；"
                 + "MiniMax：POST /v1/t2a_v2（{model, text, voice_setting.voice_id}，回包 data.audio 是 hex 音频）；"
                 + "伶鹊：WebSocket /api-ws/v1/inference（run-task → task-started → continue-task → finish-task，音频走二进制帧）。"
                 + "失败都会退回系统朗读。Key 存在 Keychain 里。")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dimFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentCard(radius: 20)
        .padding(.horizontal, 16)
    }

    private func field(_ label: String, _ hint: String, _ text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dim)
            TextField(hint, text: text)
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
            Text("现在用哪个")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .tracking(0.6)
                .foregroundStyle(Palette.dim)
            Text(NearSpeaker.currentVoiceName)
                .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .medium))
                .foregroundStyle(Palette.ink)
            Text("念的时候按 identifier 取 —— 不按下标存，换系统版本不会串到别的音色")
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
        toast("音色换成「\(v.name)」了，下一句就生效")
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
