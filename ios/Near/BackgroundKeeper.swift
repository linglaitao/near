import Foundation
import UIKit
import AVFoundation

/// 切后台时给自己争取时间 + **后台保活**（照 Fish Pocket /「鱼袋」那套）。
///
/// 两件事：
///   ① `beginBackgroundTask` —— 系统给的三十秒收尾窗口，把该落盘的落完；
///   ② **有活在跑（或在等审批）时，用后台音频（Info.plist 的 UIBackgroundModes: audio）
///      放一段静音循环** —— 声音不停，iOS 就不挂起进程，引擎的 WebSocket 继续收进度，
///      切出去再回来思路不断。
///
/// 闲下来 / 回前台立刻停掉静音，不白耗电。
final class BackgroundKeeper {

    static let shared = BackgroundKeeper()

    private var taskId: UIBackgroundTaskIdentifier = .invalid
    private var startedAt: Date?
    private var silent: AVAudioPlayer?
    private var busy = false
    private var pairing = false

    // 配对等待设置页确认的窗口独立于聊天轮次；沿用录音、朗读和音乐的优先级。
    @MainActor func setPairing(_ active: Bool) {
        pairing = active
        syncSilent()
    }
    private var recording = false
    private var speaking = false
    private var music = false
    var voiceChanged: ((Bool) -> Void)?
    var usingVoice: Bool { recording || speaking }
    private var pictureInPicture = false
    private var sessionActive = false

    private init() {}

    /// 有一轮在跑 / 在等审批 → true；跑完了 → false。
    /// 只有「后台 + busy」才开静音播放器
    func setBusy(_ on: Bool) {
        if Thread.isMainThread {
            busy = on
            syncSilent()
        } else {
            DispatchQueue.main.async { self.busy = on; self.syncSilent() }
        }
    }

    func enterBackground() {
        guard taskId == .invalid else { return }
        startedAt = Date()
        taskId = UIApplication.shared.beginBackgroundTask(withName: "near.flush") { [weak self] in
            // 系统要收回了，立刻放手，不然下次直接降权
            self?.finish()
        }
        syncSilent()
    }

    func enterForeground() {
        finish()
        syncSilent()
    }

    /// 还剩多少秒。超了就别再写东西了
    var remaining: TimeInterval {
        guard let t = startedAt else { return 0 }
        return max(0, 27 - Date().timeIntervalSince(t))
    }

    // MARK: - 静音保活

    // 所有使用者共用 AVAudioSession。只释放由 near 主动激活、且已无人使用的会话。
    func activateAudio(_ session: AVAudioSession) throws {
        try session.setActive(true)
        sessionActive = true
    }

    func setPictureInPicture(_ on: Bool) {
        pictureInPicture = on
        syncSilent()
    }

    func setRecording(_ on: Bool) {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.setRecording(on) }; return }
        recording = on
        voiceChanged?(usingVoice)
        syncSilent()
    }

    func setSpeaking(_ on: Bool) {
        guard Thread.isMainThread else { DispatchQueue.main.async { self.setSpeaking(on) }; return }
        speaking = on
        voiceChanged?(usingVoice)
        syncSilent()
    }

    func setMusic(_ on: Bool) {
        music = on
        syncSilent()
    }

    /// 24 小时常开（默认开）：`设置 → 后台运行`。关掉就只在有活跑着时保活
    static let alwaysKey = "near.bg.always"
    static var alwaysOn: Bool {
        let d = UserDefaults.standard
        if d.object(forKey: alwaysKey) == nil { return true }
        return d.bool(forKey: alwaysKey)
    }

    private func syncSilent() {
        guard !recording, !speaking, !music else { stopSilent(); return }
        let inBackground = UIApplication.shared.applicationState != .active
        if (busy || pairing || Self.alwaysOn) && inBackground { startSilent() } else { stopSilent() }
        // 先尝试恢复需要的静音循环。启动失败或回到前台时也走同一条释放路径。
        guard sessionActive, silent == nil, !pictureInPicture else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            sessionActive = false
        } catch {
            NearLog.log("audio", "释放音频会话失败 \((error as NSError).code)")
        }
    }

    private func startSilent() {
        guard silent?.isPlaying != true else { return }
        silent = nil
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try activateAudio(s)
            let p = try AVAudioPlayer(data: Self.silentWAV)
            p.numberOfLoops = -1
            p.volume = 0
            guard p.prepareToPlay(), p.play() else {
                NearLog.log("audio", "后台静音播放器未启动")
                return
            }
            silent = p
        } catch {
            let e = error as NSError
            NearLog.log("audio", "后台音频会话失败 \(e.domain) \(e.code)")
            silent = nil
        }
    }

    private func stopSilent() {
        guard let p = silent else { return }
        p.stop()
        silent = nil
    }

    /// 1 秒 8kHz 16-bit 单声道静音 WAV（44 字节头 + 零采样）
    private static let silentWAV = SpeechPCM.wave(Data(count: 16000), rate: 8000)

    private func finish() {
        guard taskId != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskId)
        taskId = .invalid
        startedAt = nil
    }
}
