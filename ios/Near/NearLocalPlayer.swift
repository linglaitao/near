import AVFoundation
import MediaPlayer
import Combine

/// 只在用户选择 Near 歌曲后才接管锁屏。切回系统音乐时撤销自己的命令，不改系统队列。
@MainActor
final class NearLocalPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = NearLocalPlayer()
    @Published private(set) var current: NearLocalTrack?
    @Published private(set) var playing = false
    @Published private(set) var errorMessage = ""
    private var queue: [NearLocalTrack] = []
    private var position = 0
    private var player: AVAudioPlayer?
    private var resumeAfterVoice = false
    private var commands: [(MPRemoteCommand, Any)] = []
    private var observers: [NSObjectProtocol] = []
    private var generation = UUID()

    private override init() { super.init() }

    var status: String {
        var info = current?.info ?? [:]
        info["source"] = "near"
        info["state"] = playing ? "playing" : (current == nil ? "stopped" : "paused")
        info["position_s"] = NearMusicLibrary.safeInt(player?.currentTime ?? 0)
        info["playing"] = player?.isPlaying == true
        info["queue_count"] = queue.count
        if resumeAfterVoice { info["note"] = "正在录音或朗读，结束后恢复" }
        if !errorMessage.isEmpty { info["error"] = errorMessage }
        return NearSupport.jsonText(info)
    }

    func play(_ songs: [NearLocalTrack], from index: Int = 0) throws {
        guard songs.indices.contains(index) else { throw MusicFailure("歌单为空或没有这首歌") }
        guard !BackgroundKeeper.shared.usingVoice else { throw MusicFailure("正在录音或朗读，请结束后再播放") }
        let candidate: AVAudioPlayer
        do { candidate = try AVAudioPlayer(contentsOf: songs[index].url) }
        catch { throw MusicFailure("无法打开「\(songs[index].title)」，文件已丢失或格式不受支持") }
        player?.stop()
        player?.delegate = nil
        queue = songs
        position = index
        current = songs[index]
        player = candidate
        candidate.delegate = self
        do { try resume() }
        catch { stop(); throw error }
    }

    private func resume() throws {
        guard let player else { throw MusicFailure("请先用 music_local_play 选择 Near 歌曲或歌单") }
        let keeper = BackgroundKeeper.shared
        guard !keeper.usingVoice else { throw MusicFailure("正在录音或朗读，暂时无法播放") }
        keeper.setMusic(true)
        do {
            // 普通非混音播放由 iOS 协调其他音乐 App，不需要索取系统资料库权限。
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try keeper.activateAudio(session)
            guard player.play() else { throw MusicFailure("Near 播放器没有启动") }
        } catch {
            playing = false
            keeper.setMusic(false)
            throw error
        }
        resumeAfterVoice = false
        playing = true
        errorMessage = ""
        if commands.isEmpty { attachControls() }
        publish()
    }

    private func pause() {
        resumeAfterVoice = false
        player?.pause()
        playing = false
        publish()
        BackgroundKeeper.shared.setMusic(false)
    }

    func stop() {
        guard current != nil else { return }
        generation = UUID()
        player?.delegate = nil
        player?.stop()
        player = nil
        playing = false
        resumeAfterVoice = false
        queue.removeAll()
        current = nil
        for (command, target) in commands { command.removeTarget(target) }
        commands.removeAll()
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
        BackgroundKeeper.shared.voiceChanged = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        BackgroundKeeper.shared.setMusic(false)
    }

    func didDelete(_ id: String) {
        if current?.id == id { stop(); return }
        queue.removeAll { $0.id == id }
        position = queue.firstIndex { $0.id == current?.id } ?? 0
    }

    func control(_ action: String) throws {
        guard current != nil else { throw MusicFailure("Near 没有播放队列，请先用 music_local_play") }
        switch action {
        case "play": try resume()
        case "pause": pause()
        case "stop": stop()
        case "next", "prev":
            let target = position + (action == "next" ? 1 : -1)
            guard queue.indices.contains(target) else { throw MusicFailure("已到播放队列边界") }
            try play(queue, from: target)
        default: throw MusicFailure("动作应为 play、pause、next、prev 或 stop")
        }
    }

    func perform(_ action: String) {
        do { try control(action); errorMessage = "" }
        catch { errorMessage = error.localizedDescription }
    }

    private func publish() {
        guard let current, let player else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: current.title,
            MPMediaItemPropertyArtist: current.artist,
            MPMediaItemPropertyPlaybackDuration: player.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: player.currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0
        ]
    }

    private func attachControls() {
        let token = generation
        BackgroundKeeper.shared.voiceChanged = { [weak self] active in
            guard let self else { return }
            if active && self.playing {
                self.pause()
                self.resumeAfterVoice = true
            } else if !active && self.resumeAfterVoice {
                self.resumeAfterVoice = false
                self.perform("play")
            }
        }
        let center = MPRemoteCommandCenter.shared()
        @MainActor func bind(_ command: MPRemoteCommand, _ action: String) {
            let target = command.addTarget { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    self.perform(action == "toggle" ? (self.playing ? "pause" : "play") : action)
                }
                return .success
            }
            commands.append((command, target))
        }
        bind(center.playCommand, "play")
        bind(center.pauseCommand, "pause")
        bind(center.stopCommand, "stop")
        bind(center.togglePlayPauseCommand, "toggle")
        bind(center.nextTrackCommand, "next")
        bind(center.previousTrackCommand, "prev")

        let notifications = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification,
                     AVAudioSession.mediaServicesWereResetNotification] {
            let observer = notifications.addObserver(forName: name, object: session, queue: .main) { [weak self] note in
                let interruption = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let route = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    if name == AVAudioSession.mediaServicesWereResetNotification {
                        self.stop()
                    } else if interruption == AVAudioSession.InterruptionType.began.rawValue
                                || route == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                        self.pause()
                    }
                }
            }
            observers.append(observer)
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            guard flag, self.position + 1 < self.queue.count else {
                self.stop()
                if !flag { self.errorMessage = "歌曲未能播放完毕" }
                return
            }
            do { try self.control("next") }
            catch { self.stop(); self.errorMessage = error.localizedDescription }
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            self.stop()
            self.errorMessage = "音频解码失败"
        }
    }
}
