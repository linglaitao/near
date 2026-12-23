import Foundation

/// 语音模型（TTS）接口配置 —— OpenAI 兼容的 `/audio/speech`。
///
/// 配了「接口地址」就走模型：POST `{"model","voice","input"}` → 回一段音频（mp3/wav），
/// 用 AVAudioPlayer 播。没配才退回系统 AVSpeechSynthesizer（音色页那堆系统音色）。
///
/// 存哪：地址 / 模型 / 音色是 App 偏好 → UserDefaults；API Key 是秘密 → Keychain。
enum NearVoiceConfig {

    static let urlKey = "near.tts.api.url"
    static let modelKey = "near.tts.api.model"
    static let voiceKey = "near.tts.api.voice"
    /// 接口类型：openai（OpenAI 兼容 /audio/speech，默认）| minimax（/v1/t2a_v2）
    static let kindKey = "near.tts.api.kind"
    /// Keychain 里的账号名
    static let keychainKey = "near.tts.api.key"

    private static func str(_ key: String) -> String {
        (UserDefaults.standard.string(forKey: key) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var url: String { str(urlKey) }
    static var model: String { str(modelKey) }
    static var voice: String { str(voiceKey) }
    static var apiKey: String { (Keychain.shared.get(keychainKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 认三个：openai（/audio/speech）| minimax（/v1/t2a_v2）| lingque（伶鹊 WebSocket 合成）；其它一律当 openai
    static var kind: String {
        let v = str(kindKey).lowercased()
        if v == "minimax" { return "minimax" }
        if v == "lingque" { return "lingque" }
        return "openai"
    }

    /// 配了接口地址就当它要走模型
    static var isConfigured: Bool { !url.isEmpty }

    static func setURL(_ s: String) { UserDefaults.standard.set(s.trimmingCharacters(in: .whitespacesAndNewlines), forKey: urlKey) }
    static func setModel(_ s: String) { UserDefaults.standard.set(s.trimmingCharacters(in: .whitespacesAndNewlines), forKey: modelKey) }
    static func setVoice(_ s: String) { UserDefaults.standard.set(s.trimmingCharacters(in: .whitespacesAndNewlines), forKey: voiceKey) }
    static func setKind(_ s: String) {
        let v = s.lowercased()
        UserDefaults.standard.set((v == "minimax" || v == "lingque") ? v : "openai", forKey: kindKey)
    }
    static func setAPIKey(_ s: String) { Keychain.shared.set(s, for: keychainKey) }
}
