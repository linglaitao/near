import Foundation
import UIKit
import EventKit
import AVFoundation
import CoreLocation
import Photos
import Network

// MARK: - 系统开放能力的实现
//
// 这一批全是**不用越狱、不用私有 API** 的系统能力：日历、提醒事项、
// 剪贴板、朗读、定位、电量网络、相册、本地通知。
//
// 三条必须守住的规矩：
//
//   1. **授权拿不到就如实说。** 「无条件回报成功」最坑模型：它以为做成了，
//      接着往下做一串错事。这里每个分支都把「没权限」和「权限有但没结果」
//      分开讲。
//   2. **一个权限只问一次。** 系统一辈子只弹一次授权框，问过就不再弹，
//      代码里也不能反复 request —— 除了浪费一次异步跳转，什么也拿不到。
//   3. **不许阻塞主线程。** `run` 是在主线程上调的，读相册、查日历、
//      等定位都可能几百毫秒，一律丢进 Task，回调再回主线程。

// MARK: - 日历 / 提醒事项共用的仓库

/// `EKEventStore` 建一次就够：它内部持有数据库连接，每次调用都新建一个
/// 是实打实的开销，而且多个实例同时请求授权会互相打架
enum NearEventStore {

    static let shared = EKEventStore()

    /// 日历权限。
    ///
    /// iOS 17 把 `requestAccess(to:)` 拆成了 `requestFullAccessToEvents` 和
    /// `requestWriteOnlyAccessToEvents`，老接口在 17 上标记弃用 ——
    /// 部署目标是 16.0，两个分支都得留。
    ///
    /// `needRead: false` 是给**只写**场景（calendar_add）用的：用户可能只给了
    /// "仅添加事件"这一档，那一档足以 save，但读不了。原来只有一种闸门，
    /// 结果 writeOnly 用户加日程也被拒 —— 权限给了却报没权限，最难解释
    static func ensureEventAccess(needRead: Bool = true) async -> Bool {
        // 用 if 链而不是 switch：`.fullAccess` / `.writeOnly` 这两个 case 带
        // iOS 17 可用性标注，列进 switch 会让 iOS 16 部署目标编不过
        let s = EKEventStore.authorizationStatus(for: .event)
        if #available(iOS 17.0, *) {
            if s == .fullAccess { return true }
            // 只给了写入权限：读日历一定失败；但"加一条"是能做的
            if s == .writeOnly { return !needRead }
        } else {
            if s == .authorized { return true }
        }
        if s == .denied || s == .restricted { return false }
        guard s == .notDetermined else { return false }
        if #available(iOS 17.0, *) {
            if needRead { return (try? await shared.requestFullAccessToEvents()) ?? false }
            return (try? await shared.requestWriteOnlyAccessToEvents()) ?? false
        } else {
            return (try? await shared.requestAccess(to: .event)) ?? false
        }
    }

    /// 提醒事项权限。跟日历是两套独立授权，别以为拿到日历就拿到提醒
    static func ensureReminderAccess() async -> Bool {
        let s = EKEventStore.authorizationStatus(for: .reminder)
        if #available(iOS 17.0, *) {
            // 提醒事项在 17 上**没有** writeOnly 这一档，只有 fullAccess。
            // 别照着日历那份抄，抄上去是个不存在的 case
            if s == .fullAccess { return true }
        } else {
            if s == .authorized { return true }
        }
        if s == .denied || s == .restricted { return false }
        guard s == .notDetermined else { return false }
        if #available(iOS 17.0, *) {
            return (try? await shared.requestFullAccessToReminders()) ?? false
        } else {
            return (try? await shared.requestAccess(to: .reminder)) ?? false
        }
    }

    /// 统一的 ISO 时间格式。**带时区**，不然看不出是哪个钟点
    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone.current
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func text(_ d: Date?) -> String {
        guard let d else { return "" }
        return iso.string(from: d)
    }

    /// 和模型说话的日期解析：认 ISO8601，也认 `yyyy-MM-dd HH:mm`。
    /// 都认不出来就是 nil —— 让调用处如实报「时间没读懂」，
    /// 别默默按「现在」算（那会存错一条日程，比拒绝更糟）
    static func parse(_ s: String) -> Date? {
        if let d = iso.date(from: s) { return d }
        let df = DateFormatter()
        df.timeZone = TimeZone.current
        df.locale = Locale(identifier: "en_US_POSIX")
        for f in ["yyyy-MM-dd HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd", "yyyy/MM/dd HH:mm"] {
            df.dateFormat = f
            if let d = df.date(from: s) { return d }
        }
        return nil
    }
}

// MARK: - 定位探针

/// 一次性的定位读取。
///
/// 这个类是这一批里最容易写错的一个，两条坑都踩过：
///
///   **坑一：`requestLocation()` 在未授权时会立刻失败。** 原来在
///   `.notDetermined` 分支里「先弹授权框、紧接着就 requestLocation」——
///   那一刻系统还是未授权，`requestLocation` 直接回 `kCLErrorDenied`，
///   走 `didFailWithError` 把 continuation 收掉了。用户接着点「允许」，
///   `didChangeAuthorization` 想补发位置请求，可 `continuation` 已经空了。
///   现象：**第一次调用永远失败，第二次才正常**。现在拆成两段：
///   等授权时只弹框、不请求位置；用户点完允许才发第一次定位请求。
///
///   **坑二：双 resume 会 trap。** `continuation` 只能 resume 一次，
///   超时 Task 和 delegate 回调是两条线程，原来的 `settled` 检查不是原子的。
///   现在所有可变状态走同一把锁，`finish` 在锁内判定 + 取 continuation，
///   锁外才 resume —— 谁先到谁收尾，另一个静默返回。
final class NearLocationProbe: NSObject, CLLocationManagerDelegate {

    static let shared = NearLocationProbe()

    private let manager = CLLocationManager()
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CLLocation, Error>?
    /// 没有进行中的请求时是 true。用 `settled` 而不是 `continuation == nil`
    /// 判，是因为 resume 之后才把 continuation 置 nil 之间有一个窗口
    private var settled = true
    /// 正在等用户点授权框。这段时间里的 denied 是正常回声，不是这次请求的失败
    private var waitingForAuth = false
    private var deadline: Task<Void, Never>?

    override private init() {
        super.init()
        manager.delegate = self
        // 精度 hundredMeters 够用：这里只要「人在哪儿」这一级，
        // best 会多耗几秒和多几格电
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    private struct ProbeError: LocalizedError {
        let msg: String
        var errorDescription: String? { msg }
    }

    /// 当前定位授权状态。设置页要读，所以单独开一个口子 ——
    /// 也让外面不用为了「看一眼状态」去新建一个 CLLocationManager
    var authStatus: CLAuthorizationStatus { manager.authorizationStatus }

    /// 拿一次当前位置。
    ///
    /// 等授权时超时 45 秒（留够用户看清弹框、点一下的时间），
    /// 已经授权时 10 秒（室内/没信号时 `didUpdateLocations` 可能一直不来）
    func current() async throws -> CLLocation {
        guard CLLocationManager.locationServicesEnabled() else {
            throw ProbeError(msg: "这台设备的定位服务是关着的（设置 → 隐私与安全性 → 定位服务）")
        }
        let status = await MainActor.run { manager.authorizationStatus }
        if status == .denied || status == .restricted {
            throw ProbeError(msg: "near 没有定位权限，去设置 → 隐私与安全性 → 定位服务里给一下")
        }
        let needsAuth = (status == .notDetermined)

        // **必须写 `return`。** `withCheckedThrowingContinuation` 的返回值是
        // 泛型 T —— 它在函数最后一句时，Swift 不会像普通表达式那样隐式返回，
        // 直接报 `missing return in instance method expected to return 'CLLocation'`
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<CLLocation, Error>) in
            lock.lock()
            guard settled else {
                lock.unlock()
                c.resume(throwing: ProbeError(msg: "上一条定位还没回来，等一下再试"))
                return
            }
            continuation = c
            settled = false
            waitingForAuth = needsAuth
            lock.unlock()

            Task { @MainActor in
                if needsAuth {
                    // **只弹框，不请求位置。** 见类注释「坑一」
                    self.manager.requestWhenInUseAuthorization()
                } else {
                    self.manager.requestLocation()
                }
            }
            armDeadline(needsAuth ? 45 : 10)
        }
    }

    /// 换一根超时引信。老的先掐掉，否则等授权那段超时后还会再打一发。
    ///
    /// **Task 在锁外创建。** `NSLock` 不是递归锁，Task 体里要调 `finish` 拿同一把
    /// 锁 —— 虽然 Swift 不保证立刻执行，但把创建放在锁内是白留一个死锁的可能
    private func armDeadline(_ seconds: TimeInterval) {
        lock.lock()
        deadline?.cancel()
        lock.unlock()
        let t = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.finish(.failure(ProbeError(
                msg: "\(Int(seconds)) 秒内没拿到定位（室内或信号差时常见）")))
        }
        lock.lock()
        deadline = t
        lock.unlock()
    }

    /// 收尾。**唯一** resume 的入口，且只有第一次调用生效
    private func finish(_ r: Result<CLLocation, Error>) {
        lock.lock()
        guard !settled, let c = continuation else { lock.unlock(); return }
        settled = true
        continuation = nil
        waitingForAuth = false
        deadline?.cancel()
        deadline = nil
        lock.unlock()
        switch r {
        case .success(let loc): c.resume(returning: loc)
        case .failure(let e):   c.resume(throwing: e)
        }
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        guard let l = locs.last else { return }
        finish(.success(l))
    }

    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
        let code = (error as NSError).code
        lock.lock()
        let waiting = waitingForAuth
        lock.unlock()

        // 等用户点授权框时来的 denied 是正常回声 —— 收尾了用户点完允许就没人
        // 接那发请求了
        if waiting, code == CLError.denied.rawValue { return }

        // **`kCLErrorLocationUnknown` 是中间态，不是失败。** 那份「怕它不来」
        // 的判断是错的：这种情况下系统会把请求捂一会儿，然后自己再试；
        // 真正的失败会以别的 code 或一直不来（由 deadline 兜底）的形式出现。
        // 在这儿 finish(.failure) 等于把一个本来能成功的定位提前毙掉，
        // 后面 didUpdateLocations 到了也只剩沉默
        if code == CLError.locationUnknown.rawValue { return }

        finish(.failure(error))
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        let st = m.authorizationStatus
        let ok = (st == .authorizedWhenInUse || st == .authorizedAlways)

        lock.lock()
        let inFlight = !settled
        let waiting = waitingForAuth
        if ok && waiting { waitingForAuth = false }
        lock.unlock()

        guard inFlight else { return }
        guard ok else {
            if st == .denied || st == .restricted {
                finish(.failure(ProbeError(msg: "定位权限没给，读不了位置")))
            }
            return
        }
        // 用户刚点了允许：这时候才发第一次位置请求，并把超时换成短的那档
        if waiting { armDeadline(10) }
        Task { @MainActor in m.requestLocation() }
    }
}

// MARK: - 网络状态

/// 网络类型读一次。
///
/// `NWPathMonitor.currentPath` 在第一次更新之前是 unsatisfied，所以 start
/// 之后要等一次回调。做成常驻单例，代价可以忽略，换来「读的时候立刻有值」
enum NearNetwork {

    private static let monitor = NWPathMonitor()
    private static let lock = NSLock()
    private static var started = false
    private static var last = "还没测出来"

    static func label() -> String {
        lock.lock()
        if !started {
            started = true
            monitor.pathUpdateHandler = { p in
                lock.lock()
                last = describe(p)
                lock.unlock()
            }
            monitor.start(queue: DispatchQueue(label: "near.net.path"))
        }
        let v = last
        lock.unlock()
        return v
    }

    private static func describe(_ p: NWPath) -> String {
        if p.status != .satisfied { return "离线" }
        if p.usesInterfaceType(.wifi) { return "WiFi" }
        if p.usesInterfaceType(.cellular) { return "蜂窝" }
        if p.usesInterfaceType(.wiredEthernet) { return "有线" }
        return "其他"
    }
}

// MARK: - 朗读

/// 读一段话出来。
///
/// `AVSpeechSynthesizer` 得被持有到读完 —— 局部变量一释放声音就断，
/// 所以挂单例。新的覆盖旧的：模型连说三句不该排队念
final class NearSpeaker: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {

    static let shared = NearSpeaker()

    private var synth = AVSpeechSynthesizer()
    private var didStartSpeech = false
    private var playbackNotice: ((String) -> Void)?
    // 模型、系统 PCM 和内置的已知有声样本走同一套会话与播放器。
    private enum Source: String { case model = "语音模型", system = "系统音色", test = "离线测试" }
    private var source: Source = .model
    private var signalSeen = false
    private var meterReads = 0
    private var sessionInUse = false
    private var apiPlayer: AVAudioPlayer?
    private var apiTask: URLSessionDataTask?
    /// 伶鹊 WebSocket 合成（wss://…/api-ws/v1/inference）用的那条连接 + 这一轮的任务 id / 收的音频 / 要念的字
    private var lingqueWS: URLSessionWebSocketTask?
    private var utterance: AVSpeechUtterance?
    private var playingText = ""
    /// 每说一句 +1 —— 老请求的回调对不上就丢（别把旧句念一遍，也别让旧音频顶掉新的）
    private var sayGen = 0
    private override init() {
        super.init()
        synth.delegate = self
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            guard self.synth === s, self.utterance != nil else { return }
            self.didStartSpeech = true
            NearLog.log("tts", "系统直读 didStart，应用会话=\(s.usesApplicationAudioSession)")
            let session = AVAudioSession.sharedInstance()
            let route = session.currentRoute.outputs.first?.portName ?? "无输出设备"
            NearLog.log("tts", "isSpeaking=\(s.isSpeaking) route=\(route) volume=\(session.outputVolume)")
            self.playbackNotice?(session.outputVolume == 0 ? "媒体音量为零，请按音量加键" : "系统直读 · \(route)")
            Live2DBridge.shared?.send("window.dshNear && dshNear.tts(true)")
        }
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            guard self.synth === s, self.utterance != nil else { return }
            NearLog.log("tts", "系统直读 didFinish，收到启动回调=\(self.didStartSpeech)")
            if !self.didStartSpeech, s.usesApplicationAudioSession {
                self.renderSpeech(utterance.speechString, voice: utterance.voice)
                return
            }
            if !self.didStartSpeech { self.playbackNotice?("系统直读未启动，请检查中文音色并运行播放测试") }
            self.utterance = nil
            self.endPlayback()
        }
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            guard self.synth === s, self.utterance != nil else { return }
            NearLog.log("tts", "系统直读被取消，收到启动回调=\(self.didStartSpeech)")
            self.playbackNotice?("系统朗读中断")
            self.utterance = nil
            self.endPlayback()
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        DispatchQueue.main.async {
            guard self.apiPlayer === player else { return }
            let e = error as NSError?
            self.playerFailed("解码错误 \(e?.domain ?? "-") \(e?.code ?? 0)")
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            guard self.apiPlayer === player else { return }
            guard flag else { self.playerFailed("播放中断"); return }
            guard self.signalSeen || self.meterReads < 2 else {
                self.playerFailed("播放结束但未检测到有效电平")
                return
            }
            NearLog.log("tts", "\(self.source.rawValue)播放结束，检测到信号=\(self.signalSeen)")
            self.apiPlayer = nil
            self.playingText = ""
            self.endPlayback()
        }
    }

    private func endPlayback() {
        playbackNotice = nil
        sessionInUse = false
        Live2DBridge.shared?.send("window.dshNear && dshNear.tts(false)")
        NearEar.shared.resumeAfterPlayback()
        BackgroundKeeper.shared.setSpeaking(false)
    }

    /// 朗读开关 / 语速（`设置 → 通用 → 朗读`）。走 UserDefaults：
    /// `NearSpeaker` 不是 `@MainActor`，读不了 `AppStore` 的 `@Published`
    static let enabledKey = "near.tts.enabled"
    static let rateKey = "near.tts.rate"

    static var isEnabled: Bool {
        let d = UserDefaults.standard
        if d.object(forKey: enabledKey) == nil { return true }   // 默认开
        return d.bool(forKey: enabledKey)
    }

    /// 慢 / 标准 / 快 → AVSpeechUtterance 的 rate
    /// （默认档 0.5，慢 0.35，快 0.62 —— 再快就听不清了）
    static var rate: Float {
        switch UserDefaults.standard.integer(forKey: rateKey) {
        case 0: return 0.35
        case 2: return 0.62
        default: return AVSpeechUtteranceDefaultSpeechRate
        }
    }

    /// **音色（`设置 → 通用 → 朗读 → 音色`）。**
    ///
    /// 系统的 `AVSpeechSynthesisVoice.speechVoices()` 里中文那几条 ——
    /// 每条有自己的 identifier。用户选了就存 identifier，念的时候按它取。
    ///
    /// 存 identifier 而不是「第几条」：系统加的语音会变，
    /// 按下标存的话换个系统版本就串到别的音色上去了
    static let voiceKey = "near.tts.voice"

    /// 系统里所有中文音色（按名字排，稳定的顺序）
    static var chineseVoices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { voice in
                voice.language.hasPrefix("zh") &&
                !(voice.identifier + " " + voice.name).localizedCaseInsensitiveContains("siri")
            }
            .sorted { a, b in
                if (a.language == "zh-CN") != (b.language == "zh-CN") { return a.language == "zh-CN" }
                if a.quality != b.quality { return a.quality.rawValue > b.quality.rawValue }
                return a.identifier < b.identifier
            }
    }

    static var currentVoice: AVSpeechSynthesisVoice? {
        let voices = chineseVoices
        let id = UserDefaults.standard.string(forKey: voiceKey)
        return voices.first { $0.identifier == id } ?? voices.first
    }

    static var currentVoiceName: String {
        guard let voice = currentVoice else { return "请安装中文朗读音色或配置语音模型" }
        return voice.name + "（" + voice.language + "）"
    }

    static func setVoice(_ id: String) {
        UserDefaults.standard.set(id, forKey: voiceKey)
    }

    /// 自动播报遵守开关。主动点击试听或朗读也走已配置的音色。
    @discardableResult
    func say(_ text: String, manual: Bool = false, notice: ((String) -> Void)? = nil) -> Bool {
        guard manual || Self.isEnabled else { return false }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.say(text, manual: manual, notice: notice) }
            return true
        }
        stop()
        playbackNotice = notice
        if NearVoiceConfig.isConfigured {
            speakViaModel(text, gen: sayGen)
        } else {
            fallback(text, "未配置模型地址")
        }
        return true
    }

    func stop() {
        sayGen += 1
        playbackNotice = nil
        let wasPlaying = sessionInUse || utterance != nil || apiPlayer != nil
        utterance = nil
        synth.delegate = nil
        synth.stopSpeaking(at: .immediate)
        apiTask?.cancel()
        apiTask = nil
        apiPlayer?.stop()
        apiPlayer = nil
        playingText = ""
        lingqueWS?.cancel(with: .goingAway, reason: nil)
        lingqueWS = nil
        if wasPlaying { endPlayback() }
    }

    private func reserveOutput() -> Bool {
        guard NearEar.shared.pauseForPlayback() else {
            NearLog.log("tts", "正在收音，跳过本次朗读以免录入回复")
            playbackNotice?("正在收音，请在说完后重试")
            endPlayback()
            return false
        }
        sessionInUse = true
        BackgroundKeeper.shared.setSpeaking(true)
        return true
    }

    private func activateSession() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            if !NearEar.shared.capturing {
                try session.setCategory(.playback, mode: .spokenAudio)
            }
            try session.setActive(true)
        } catch {
            let e = error as NSError
            NearLog.log("tts", "音频会话激活失败 \(e.domain) \(e.code)")
            do {
                if !NearEar.shared.capturing { try session.setCategory(.playback) }
                try session.setActive(true)
            } catch {
                let e = error as NSError
                NearLog.log("tts", "重试激活失败 \(e.domain) \(e.code)")
                return false
            }
        }
        let ports = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        NearLog.log("tts", "会话 \(session.category.rawValue) mode=\(session.mode.rawValue) route=\(ports.isEmpty ? "无" : ports) volume=\(session.outputVolume) Hz=\(session.sampleRate)")
        return true
    }

    private func fallback(_ text: String, _ reason: String) {
        NearLog.log("tts", "\(reason)，改用系统朗读")
        playbackNotice?("\(reason)，改用系统朗读")
        speakSystem(text, voice: Self.currentVoice)
    }

    func preview(_ voice: AVSpeechSynthesisVoice?, notice: @escaping (String) -> Void) {
        stop()
        playbackNotice = notice
        speakSystem("你好主人，我是这个音色。", voice: voice)
    }

    func testOutput(notice: @escaping (String) -> Void) {
        stop()
        guard let url = Bundle.main.url(forResource: "NearPlaybackTest", withExtension: "wav"),
              let data = try? Data(contentsOf: url) else {
            NearLog.log("tts", "离线测试样本缺失或无法读取")
            notice("找不到离线播放测试样本")
            return
        }
        playbackNotice = notice
        playAudio(data, text: "", source: .test)
    }

    private func speakSystem(_ text: String, voice: AVSpeechSynthesisVoice?) {
        directSpeech(text, reason: "系统音色", applicationVoice: voice, useAppSession: true)
    }

    private func renderSpeech(_ text: String, voice: AVSpeechSynthesisVoice?) {
        synth.delegate = nil
        synth.stopSpeaking(at: .immediate)
        NearLog.log("tts", "直读未启动，改用 PCM 渲染")
        let current = AVSpeechSynthesizer()
        synth = current
        let u = AVSpeechUtterance(string: text)
        u.voice = voice
        u.volume = 1
        u.rate = Self.rate
        utterance = u
        let pcm = SpeechPCM()
        NearLog.log("tts", "系统开始渲染，语言=\(voice?.language ?? "默认")")
        current.write(u) { [weak self, weak current] buffer in
            guard let result = pcm.consume(buffer) else { return }
            DispatchQueue.main.async {
                guard let self, let current, self.synth === current, self.utterance != nil else { return }
                self.utterance = nil
                switch result {
                case .audio(let data):
                    self.playAudio(data, text: text, source: .system)
                case .failed(let reason):
                    self.directSpeech(text, reason: reason)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (text.count > 120 ? 8.0 : 3.0)) { [weak self, weak current] in
            guard let self, let current, self.synth === current, self.utterance != nil else { return }
            self.directSpeech(text, reason: "系统渲染超时")
        }
    }

    // 首选激活应用音频会话直读。PCM 也失败才交由系统独立管理会话。
    private func directSpeech(_ text: String, reason: String,
                              applicationVoice: AVSpeechSynthesisVoice? = nil, useAppSession: Bool = false) {
        NearLog.log("tts", "\(reason)，准备直读")
        synth.delegate = nil
        synth.stopSpeaking(at: .immediate)
        utterance = nil
        guard let selected = applicationVoice ?? Self.currentVoice else {
            playbackNotice?("没有可用的中文朗读音色，请安装音色或配置语音模型")
            endPlayback()
            return
        }
        guard reserveOutput() else { return }
        let current = AVSpeechSynthesizer()
        let useApp = useAppSession && activateSession()
        current.delegate = self
        current.usesApplicationAudioSession = useApp
        synth = current
        didStartSpeech = false
        let u = AVSpeechUtterance(string: text)
        u.voice = selected
        u.volume = 1
        u.rate = Self.rate
        utterance = u
        current.speak(u)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak current] in
            guard let self, let current, self.synth === current, self.utterance != nil,
                  !self.didStartSpeech else { return }
            NearLog.log("tts", "未收到 didStart，isSpeaking=\(current.isSpeaking)")
            guard !current.isSpeaking else { return }
            if current.usesApplicationAudioSession {
                self.renderSpeech(text, voice: u.voice)
            } else {
                self.playbackNotice?("系统朗读未启动，请检查中文音色与音频输出")
                self.stop()
            }
        }
        let limit = max(20.0, Double(text.count) * 1.5 + 10)
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) { [weak self, weak current] in
            guard let self, let current, self.synth === current, self.utterance != nil else { return }
            NearLog.log("tts", "直读未收到结束回调，恢复录音")
            self.stop()
        }
    }

    /// 语音模型 TTS（OpenAI 兼容 `/audio/speech`）：
    /// `{"model","voice","input"}` → 回音频字节 → AVAudioPlayer。
    /// 请求失败别装死 —— 退回系统朗读，别一声不出
    private func speakViaModel(_ text: String, gen my: Int) {
        if NearVoiceConfig.kind == "lingque" { speakViaLingque(text); return }
        guard let url = URL(string: NearVoiceConfig.url),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            fallback(text, "模型地址无效")
            return
        }
        let kind = NearVoiceConfig.kind
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !NearVoiceConfig.apiKey.isEmpty {
            req.setValue("Bearer \(NearVoiceConfig.apiKey)", forHTTPHeaderField: "Authorization")
        }
        var body: [String: Any]
        if kind == "minimax" {
            // MiniMax 同步语音合成 /v1/t2a_v2：回包 data.audio 是 hex 编码的 mp3
            body = [
                "model": NearVoiceConfig.model.isEmpty ? "speech-2.8-hd" : NearVoiceConfig.model,
                "text": text,
                "stream": false,
                "voice_setting": [
                    "voice_id": NearVoiceConfig.voice.isEmpty ? "nearling01" : NearVoiceConfig.voice,
                    "speed": 1, "vol": 1, "pitch": 0
                ],
                "audio_setting": ["sample_rate": 32000, "bitrate": 128000, "format": "mp3", "channel": 1],
                "output_format": "hex"
            ]
        } else {
            body = ["input": text, "response_format": "mp3"]
            body["model"] = NearVoiceConfig.model.isEmpty ? "tts-1" : NearVoiceConfig.model
            body["voice"] = NearVoiceConfig.voice.isEmpty ? "alloy" : NearVoiceConfig.voice
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        let task = URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }
            DispatchQueue.main.async {
                // 这一句已经被新的一句顶掉了（say 里 cancel 旧请求）→ 什么都不做，
                // 别把旧句用系统音再念一遍
                guard self.sayGen == my, self.apiTask != nil else { return }
                self.apiTask = nil
                let ok = (resp as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
                guard ok, let data, !data.isEmpty else {
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    self.fallback(text, "模型请求失败 HTTP \(status) 错误 \((err as NSError?)?.code ?? 0)")
                    return
                }
                if kind == "minimax" {
                    guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let dd = j["data"] as? [String: Any],
                          let hex = dd["audio"] as? String,
                          let raw = Self.hexData(hex) else {
                        self.fallback(text, "MiniMax 音频格式无效")
                        return
                    }
                    self.playAudio(raw, text: text, source: .model)
                    return
                }
                self.playAudio(data, text: text, source: .model)
            }
        }
        apiTask = task
        task.resume()
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.sayGen == my, self.apiTask != nil else { return }
            self.apiTask?.cancel()
            self.apiTask = nil
            self.fallback(text, "模型请求超时")
        }
    }

    /// 把 MiniMax 回的 hex 音频解成字节
    private static func hexData(_ hex: String) -> Data? {
        let bytes = Array(hex.utf8)
        guard bytes.count >= 2, bytes.count % 2 == 0 else { return nil }
        var out = Data(capacity: bytes.count / 2)
        func val(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 65...70: return c - 55
            case 97...102: return c - 87
            default: return nil
            }
        }
        var i = 0
        while i < bytes.count {
            guard let hi = val(bytes[i]), let lo = val(bytes[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    private func playAudio(_ data: Data, text: String, source: Source) {
        guard reserveOutput() else { return }
        self.source = source
        signalSeen = false
        meterReads = 0
        playingText = text
        guard activateSession() else {
            playingText = ""
            if source == .test {
                playbackNotice?("无法激活音频会话，请检查音频设备")
                endPlayback()
            } else {
                directSpeech(text, reason: "应用音频会话未能激活")
            }
            return
        }
        do {
            let p = try AVAudioPlayer(data: data)
            p.delegate = self
            p.volume = 1
            p.isMeteringEnabled = true
            apiPlayer = p
            NearLog.log("tts", "\(source.rawValue) \(data.count) 字节，时长=\(p.duration) 声道=\(p.numberOfChannels)")
            guard p.duration > 0, p.numberOfChannels > 0, p.prepareToPlay(), p.play() else {
                playerFailed("播放器启动失败")
                return
            }
            monitor(p, previous: 0, stalled: 0)
        } catch {
            let e = error as NSError
            playerFailed("音频无法解码 \(data.count) 字节，\(e.domain) \(e.code)")
        }
    }

    // play() 只说明启动请求成功。时间推进且检测到非静音电平，才显示「正在播放」。
    private func monitor(_ player: AVAudioPlayer, previous: TimeInterval, stalled: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (signalSeen ? 0.5 : 0.08)) { [weak self, weak player] in
            guard let self, let player, self.apiPlayer === player else { return }
            let position = player.currentTime
            let stuck = position <= previous ? stalled + 1 : 0
            if stuck >= (self.signalSeen ? 4 : 20) {
                self.playerFailed("播放进度停滞，位置=\(position)")
                return
            }
            if !self.signalSeen, position > 0 {
                player.updateMeters()
                self.meterReads += 1
                let peak = (0..<player.numberOfChannels).map { player.peakPower(forChannel: $0) }.max() ?? -160
                if peak > -70 {
                    self.signalSeen = true
                    let session = AVAudioSession.sharedInstance()
                    NearLog.log("tts", "\(self.source.rawValue) 有信号 t=\(position) peak=\(peak)dBFS volume=\(session.outputVolume)")
                    if session.outputVolume == 0 {
                        self.playbackNotice?("检测到音频，但媒体音量为零，请按音量加键")
                    } else if session.currentRoute.outputs.isEmpty {
                        self.playbackNotice?("检测到音频，但没有输出设备")
                    } else {
                        self.playbackNotice?("正在播放\(self.source.rawValue) · \(session.currentRoute.outputs.first?.portName ?? "默认输出")")
                    }
                    Live2DBridge.shared?.send("window.dshNear && dshNear.tts(true)")
                } else if position > 2.5 {
                    self.playerFailed("前 2.5 秒未检测到有效电平")
                    return
                }
            }
            self.monitor(player, previous: position, stalled: stuck)
        }
    }

    private func playerFailed(_ reason: String) {
        let text = playingText
        playingText = ""
        apiPlayer?.stop()
        apiPlayer = nil
        NearLog.log("tts", "\(source.rawValue) \(reason)")
        // 已经播过部分内容时不从头再念一遍。
        if signalSeen || source == .test {
            playbackNotice?("\(source.rawValue)：\(reason)")
            endPlayback()
        } else if source == .model {
            fallback(text, reason)
        } else {
            directSpeech(text, reason: reason)
        }
    }

    // MARK: - 伶鹊 WebSocket 合成（wss://convai-platform.aliyuncs.com/api-ws/v1/inference）

    /// 帧结构：`header{action, task_id, streaming:"duplex"}` + `payload`。
    /// 首轮发送完整参数。重试使用本地协议样例的精简参数和空结束帧。
    ///       → 收 BINARY 音频帧 → task-finished（收到它才算完，提前关会丢尾巴）
    /// **回调全在主线程**（Kimi 复审：ws.receive 的 completion 在后台队列，Data/String 跨线程读写会崩）
    private func speakViaLingque(_ text: String, retry: Bool = true,
                                 deadline: DispatchTime = .now() + 4) {
        let key = NearVoiceConfig.apiKey
        let voice = NearVoiceConfig.voice
        guard !key.isEmpty, !voice.isEmpty else {
            fallback(text, "伶鹊缺少 API Key 或音色 ID")
            return
        }
        guard let url = URL(string: NearVoiceConfig.url), url.scheme?.lowercased() == "wss", url.host != nil else {
            fallback(text, "伶鹊需要有效的 wss 地址")
            return
        }
        var endpoint = url
        if !retry, url.absoluteString == NearVoiceConfig.lingqueURL {
            endpoint = url.appending(queryItems: [URLQueryItem(name: "requestId", value: UUID().uuidString)])
        }
        var req = URLRequest(url: endpoint)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if retry { req.setValue("enable", forHTTPHeaderField: "X-TTS-TN") }
        let ws = URLSession.shared.webSocketTask(with: req)
        lingqueWS = ws
        let tid = UUID().uuidString
        let pace: Double = Self.rate < 0.4 ? 0.85 : (Self.rate > 0.55 ? 1.2 : 1.0)
        var started = false
        var receivedAudio = false
        func fail(_ reason: String, transient: Bool = true) {
            guard self.lingqueWS === ws else { return }
            self.lingqueWS = nil
            ws.cancel(with: .goingAway, reason: nil)
            if retry && transient && !receivedAudio && DispatchTime.now() < deadline {
                NearLog.log("tts", "伶鹊 \(reason)，重连一次")
                self.speakViaLingque(text, retry: false, deadline: deadline)
            } else {
                self.fallback(text, "伶鹊 \(reason)")
            }
        }
        func frame(_ action: String, _ payload: [String: Any]) throws -> URLSessionWebSocketTask.Message {
            let body: [String: Any] = [
                "header": ["action": action, "task_id": tid, "streaming": "duplex"],
                "payload": payload
            ]
            return .string(String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self))
        }
        ws.resume()
        DispatchQueue.main.asyncAfter(deadline: deadline) {
            if !receivedAudio {
                fail(started ? "已连接，4 秒未收到首段音频" : "4 秒未收到任务启动响应", transient: false)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            fail("合成超时", transient: false)
        }
        Task { @MainActor in
            var audio = Data()
            do {
                guard self.lingqueWS === ws else { return }
                var parameters: [String: Any] = ["voice": voice, "format": "mp3", "sample_rate": 24000]
                if retry {
                    parameters["rate"] = pace
                    parameters["enable_markdown_filter"] = true
                }
                try await ws.send(frame("run-task", [
                    "parameters": parameters,
                    "input": [String: Any]()
                ]))
                while self.lingqueWS === ws {
                    let message = try await ws.receive()
                    guard self.lingqueWS === ws else { return }
                    switch message {
                    case .data(let bytes):
                        guard !bytes.isEmpty else { continue }
                        if !receivedAudio { NearLog.log("tts", "伶鹊收到首段音频") }
                        receivedAudio = true
                        audio.append(bytes)
                    case .string(let line):
                        guard let body = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                              let header = body["header"] as? [String: Any],
                              let event = header["event"] as? String else { continue }
                        if let id = header["task_id"] as? String, id != tid { continue }
                        switch event {
                        case "task-started":
                            guard !started else { continue }
                            started = true
                            try await ws.send(frame("continue-task", ["input": ["text": text]]))
                            guard self.lingqueWS === ws else { return }
                            try await ws.send(frame("finish-task", ["input": [String: Any]()]))
                        case "task-finished":
                            guard !audio.isEmpty else { fail("未收到音频"); return }
                            self.lingqueWS = nil
                            ws.cancel(with: .normalClosure, reason: nil)
                            NearLog.log("tts", "伶鹊收到音频 \(audio.count) 字节")
                            self.playAudio(audio, text: text, source: .model)
                            return
                        case "task-failed":
                            let code = header["error_code"] as? String ?? "unknown"
                            let retryable = ["InvalidParameter", "ServiceUnavailable", "InternalError"].contains(code)
                            fail("task-failed \(code.prefix(64))", transient: retryable)
                            return
                        default: continue
                        }
                    @unknown default: continue
                    }
                }
            } catch {
                let status = (ws.response as? HTTPURLResponse)?.statusCode ?? 0
                let e = error as NSError
                fail("WebSocket HTTP \(status) \(e.domain) \(e.code)，收到 \(audio.count) 字节",
                     transient: status != 401 && status != 403)
            }
        }
    }

    var isSpeaking: Bool {
        utterance != nil || apiPlayer != nil || lingqueWS != nil || apiTask != nil
    }

    var hasAudioOutput: Bool { sessionInUse }
}
