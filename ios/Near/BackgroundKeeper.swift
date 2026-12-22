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

    /// 24 小时常开（默认开）：`设置 → 后台运行`。关掉就只在有活跑着时保活
    static let alwaysKey = "near.bg.always"
    static var alwaysOn: Bool {
        let d = UserDefaults.standard
        if d.object(forKey: alwaysKey) == nil { return true }
        return d.bool(forKey: alwaysKey)
    }

    private func syncSilent() {
        let inBackground = UIApplication.shared.applicationState != .active
        if (busy || Self.alwaysOn) && inBackground { startSilent() } else { stopSilent() }
    }

    private func startSilent() {
        guard silent == nil else { return }
        do {
            let s = AVAudioSession.sharedInstance()
            try s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try s.setActive(true)
            let p = try AVAudioPlayer(data: Self.silentWAV)
            p.numberOfLoops = -1
            p.volume = 0
            p.prepareToPlay()
            p.play()
            silent = p
        } catch {
            silent = nil
        }
    }

    private func stopSilent() {
        guard let p = silent else { return }
        p.stop()
        silent = nil
    }

    /// 1 秒 8kHz 16-bit 单声道静音 WAV（44 字节头 + 零采样）
    private static let silentWAV: Data = {
        let sr: UInt32 = 8000
        let ch: UInt16 = 1
        let bits: UInt16 = 16
        let n: UInt32 = sr
        let dataSize: UInt32 = n * UInt32(ch) * UInt32(bits / 8)
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        d.append("RIFF".data(using: .ascii)!)
        u32(36 + dataSize)
        d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!)
        u32(16)
        u16(1)
        u16(ch)
        u32(sr)
        u32(sr * UInt32(ch) * UInt32(bits / 8))
        u16(ch * bits / 8)
        u16(bits)
        d.append("data".data(using: .ascii)!)
        u32(dataSize)
        d.append(Data(count: Int(dataSize)))
        return d
    }()

    private func finish() {
        guard taskId != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskId)
        taskId = .invalid
        startedAt = nil
    }
}
