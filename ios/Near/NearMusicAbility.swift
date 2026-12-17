import Foundation
import MediaPlayer

// MARK: - 苹果音乐（系统音乐 App 的本地资料库）
//
// **这里用的是 MediaPlayer，不是 MusicKit。** 两条路的区别要记住，别搞混：
//
//   · `MusicKit` / `ApplicationMusicPlayer` —— 能放 Apple Music 的**在线曲库**，
//     但要 `com.apple.developer.musickit` 这个 entitlement。那东西得真开发者
//     账号在后台开，自签的 ipa 拿不到。走不通。
//   · `MediaPlayer` / `MPMusicPlayerController` —— 控制**系统音乐 App**，
//     只能放资料库里**已经有**的歌（本地同步的、或者开了 iCloud 音乐资料库
//     已经下到本机的）。只要一条 `NSAppleMusicUsageDescription` 权限，
//     不需要开发者账号，不需要订阅。
//
// 所以这几个工具的能力边界是「**在资料库里搜、放已有的歌、控制播放**」，
// 不是「点播 Apple Music 上任何一首」。模型要是把 summary 读成后者，
// 它会一直搜搜不到 —— 所以 summary 里把这件事写死了。
//
// 用 `systemMusicPlayer` 而不是 `applicationMusicPlayer`：前者接管系统音乐
// App，**App 退到后台也继续放**；后者是 App 自己的播放器，App 一进后台
// 通常就被掐了。放歌这件事要的是前者。

enum NearMusicLibrary {

    /// 资料库权限。读本地/云曲目元数据都要它
    static func ensureAccess() async -> Bool {
        let s = MPMediaLibrary.authorizationStatus()
        if s == .authorized { return true }
        if s == .denied || s == .restricted { return false }
        guard s == .notDetermined else { return false }
        // 回调不在主线程，包一层 continuation 交回调用方的 actor
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            MPMediaLibrary.requestAuthorization { st in
                c.resume(returning: st == .authorized)
            }
        }
    }

    /// 系统音乐播放器。**必须在主线程碰**，所以调用点全在 `Task { @MainActor in }` 里
    @MainActor
    static var player: MPMusicPlayerController {
        MPMusicPlayerController.systemMusicPlayer
    }

    /// 一条曲目压成扁平字典。
    ///
    /// `persistentID` 是**库内稳定 id**，换设备也还认得那一首；
    /// `playbackStoreID` 是商店 id，只在订阅了 Apple Music 且开了资料库同步时才有值。
    /// 两个都给，`music_play` 优先吃 persistentID。
    ///
    /// **不标 `@MainActor`**：`MPMediaItem` 的元数据属性在任何线程读都安全，
    /// 而 `search` 要在后台线程跑（见那边的注释）
    static func flat(_ it: MPMediaItem) -> [String: Any] {
        var d: [String: Any] = [
            "title": it.title ?? "",
            "artist": it.artist ?? "",
            "album": it.albumTitle ?? "",
            // `playbackDuration` 对损坏的曲目可能是 NaN/极大值，裸 Int(Double) 会 trap
            "seconds": safeInt(it.playbackDuration),
            "persistent_id": String(it.persistentID)
        ]
        let store = it.playbackStoreID
        if !store.isEmpty { d["store_id"] = store }
        // **`local` 只报「资料库标记它是不是云曲目」，不要再拿 assetURL 当判据。**
        //
        // 2026-12-17 真机实测（主人报的）：
        //   音乐 App 里《ふわふわ時間》明确显示「已下载」，点它也能正常播放，
        //   但 `assetURL` 是 nil —— 于是 `local` 报 false、`music_play` 直接拒收。
        //   Apple Music 的下载是受保护媒体资源，第三方进程 `assetURL` 拿不到，
        //   拿它判「有没有下到本机」必错。
        //
        // 所以：`local` 语义改回「是不是 iCloud 曲目（= 不在本机资料库里）」的
        // 反面。它是个**展示字段**，不能再拿来决定能不能播 —— 能不能播交给
        // 系统音乐 App，`music_play` 一律把队列交过去。
        d["local"] = !it.isCloudItem
        // assetURL 只当附加线索（非 nil 说明确实有本地文件），不再参与判断
        if it.assetURL != nil { d["has_asset_url"] = true }
        return d
    }

    /// Double → Int 的安全版。跟 `NearArgs.int` 一个道理：非有限值、超范围
    /// 一律给 0，绝不 `Int(_:)` 裸转
    static func safeInt(_ d: Double) -> Int {
        guard d.isFinite, d >= -9.0e18, d <= 9.0e18 else { return 0 }
        return Int(d)
    }

    /// 按关键词搜：歌名 / 歌手 / 专辑三路各查一遍再合并。
    ///
    /// **不能只按歌名查**：主人说「放周杰伦」时歌名里根本没有这三个字。
    /// **也不能拿全量 songs() 在内存里过滤**：资料库几千首，全量加载
    /// 是几百毫秒加一大块内存。三路 predicate 由系统去筛，快得多。
    ///
    /// **不标 `@MainActor`**：`MPMediaQuery.items` 是同步的全量加载，
    /// 资料库几千首时能卡住主线程好几百毫秒。调用方一律 `await` 到
    /// `Task.detached` 里跑 —— 但 `MPMediaQuery` 本身**不是线程安全的**，
    /// 所以这个函数每次调用都新建自己的 query，不共享任何实例
    static func search(_ keyword: String, limit: Int) -> [[String: Any]] {
        var seen = Set<UInt64>()
        var out: [[String: Any]] = []
        let fields: [String] = [
            MPMediaItemPropertyTitle,
            MPMediaItemPropertyArtist,
            MPMediaItemPropertyAlbumTitle
        ]
        for f in fields {
            let pred = MPMediaPropertyPredicate(value: keyword,
                                               forProperty: f,
                                               comparisonType: .contains)
            let q = MPMediaQuery.songs()
            q.addFilterPredicate(pred)
            for it in q.items ?? [] {
                guard seen.insert(it.persistentID).inserted else { continue }
                out.append(flat(it))
                if out.count >= limit { return out }
            }
        }
        return out
    }

    /// 按关键词搜。
    ///
    /// **`MPMediaQuery.items` 是同步的全量加载**，资料库几千首时能卡住主线程
    /// 好几百毫秒 —— 所以统一甩进 `Task.detached`。`MPMediaQuery` 不是线程安全
    /// 的，`search` 每次调用都新建自己的 query、不共享实例，这样后台跑才安全
    static func searchOffMain(_ keyword: String, limit: Int) async -> [[String: Any]] {
        await Task.detached(priority: .userInitiated) {
            search(keyword, limit: limit)
        }.value
    }

    /// 按 persistentID 反查曲目。返回 nil 表示资料库里没这首
    /// （换过手机、或者歌被删了）。同 `search`：不标 `@MainActor`，调用方丢后台
    static func item(persistentID: UInt64) -> MPMediaItem? {
        let pred = MPMediaPropertyPredicate(value: NSNumber(value: persistentID),
                                           forProperty: MPMediaItemPropertyPersistentID,
                                           comparisonType: .equalTo)
        let q = MPMediaQuery.songs()
        q.addFilterPredicate(pred)
        return (q.items ?? []).first
    }

    /// `item` 的后台版
    static func itemOffMain(persistentID: UInt64) async -> MPMediaItem? {
        await Task.detached(priority: .userInitiated) {
            item(persistentID: persistentID)
        }.value
    }

    /// 现在在放什么。没在放就是 nil —— 让调用处如实说「没在放」
    @MainActor
    static func nowPlaying() -> [String: Any]? {
        let p = player
        guard let it = p.nowPlayingItem else { return nil }
        var d = flat(it)
        d["playing"] = (p.playbackState == .playing)
        // 系统播放器的时间：当前进度和总长分别给，模型要算「还剩多久」时用得着。
        // `currentPlaybackTime` 在没加载好时是 `nan`，得走 safeInt
        d["position_s"] = safeInt(p.currentPlaybackTime)
        d["rate"] = p.currentPlaybackRate
        return d
    }
}

// MARK: - 工具声明

/// 音乐四条。
///
/// **不能用 `extension NearSystemAbilities` 挂上来** —— Swift 的 extension
/// 不允许声明存储属性，`static let` 也是存储属性，编译期直接
/// `extensions must not contain stored properties`。所以单开一个 enum，
/// 在 `NearSystemAbilities.all` 里用 `+ NearMusicAbilities.all` 拼
enum NearMusicAbilities {

    static var all: [NearAbility] {
        [musicSearch, musicPlay, musicControl, musicNowPlaying]
    }

    // MARK: 音乐

    static let musicSearch = NearAbility(
        name: "music_search",
        summary: "在**本机音乐资料库**里搜歌（歌名/歌手/专辑三路都查）。只搜得到资料库里已有的歌，搜不到 Apple Music 在线曲库。",
        params: [
            NearParam("keyword", summary: "歌名、歌手或专辑的一部分", required: true),
            NearParam("limit", kind: .integer, summary: "最多几条，默认 10", required: false)
        ]
    ) { a, done in
        guard let k = a.str("keyword") else { done("缺少参数 keyword", true); return }
        let limit = max(1, min(50, a.int("limit") ?? 10))
        Task { @MainActor in
            guard await NearMusicLibrary.ensureAccess() else {
                done("没有音乐资料库权限（设置 → 隐私与安全性 → 媒体与 Apple Music 里给 Near 打开）", true)
                return
            }
            let rows = await NearMusicLibrary.searchOffMain(k, limit: limit)
            guard !rows.isEmpty else {
                done("资料库里没有含「\(k)」的歌。注意：只搜本机资料库，搜不到 Apple Music 在线曲库", false)
                return
            }
            done(NearSupport.jsonText(["count": rows.count, "songs": rows]), false)
        }
    }

    static let musicPlay = NearAbility(
        name: "music_play",
        summary: "放歌。给 persistent_id（从 music_search 拿，最准）或者 keyword（按名字/歌手找第一首）。用系统音乐 App 放，App 退到后台也继续。",
        params: [
            NearParam("persistent_id", summary: "曲目的 persistent_id，优先用这个", required: false),
            NearParam("keyword", summary: "不想给 id 就按关键词找第一首", required: false)
        ]
    ) { a, done in
        let idText = a.str("persistent_id")
        let keyword = a.str("keyword")
        guard idText != nil || keyword != nil else {
            done("persistent_id 和 keyword 至少给一个", true); return
        }
        Task { @MainActor in
            guard await NearMusicLibrary.ensureAccess() else {
                done("没有音乐资料库权限（设置 → 隐私与安全性 → 媒体与 Apple Music 里给 Near 打开）", true)
                return
            }
            var target: MPMediaItem? = nil
            if let idText {
                guard let pid = UInt64(idText) else {
                    // id 给了一串不是数字的东西：这是参数错，不是"歌不存在"。
                    // 混在一起说，模型会以为要换首歌，其实是它自己把 id 拼坏了
                    done("persistent_id 应该是纯数字，你给的是「\(idText)」", true)
                    return
                }
                target = await NearMusicLibrary.itemOffMain(persistentID: pid)
                if target == nil {
                    done("资料库里没有 persistent_id \(idText) 这首（可能换过手机或歌被删了）", true)
                    return
                }
            } else if let keyword {
                let rows = await NearMusicLibrary.searchOffMain(keyword, limit: 1)
                if let first = rows.first, let pidText = first["persistent_id"] as? String,
                   let pid = UInt64(pidText) {
                    target = await NearMusicLibrary.itemOffMain(persistentID: pid)
                }
                if target == nil {
                    done("资料库里没找到「\(keyword)」", true)
                    return
                }
            }
            guard let it = target else { done("没找到这首", true); return }

            // **不拿 `assetURL` 拦歌（2026-12-17 改）。**
            //
            // 上一版在这里判 `it.assetURL == nil` 就拒收 —— 真机实测：已下载的
            // Apple Music 曲目 `assetURL` 照样是 nil（受保护媒体资源，第三方
            // 进程根本拿不到），曲目在音乐 App 里显示「已下载」且能正常播放。
            // 结果所有 Apple Music 收藏/下载曲目全被误拒。
            //
            // 现在：**一律交给系统音乐 App 去放**，能不能出声是它的事。
            // 除非系统明确报错（setQueue/play 抛异常，这里是同步 API 拿不到），
            // 否则只报「交给系统了」，由 music_now_playing 去确认有没有真的在响
            let p = NearMusicLibrary.player
            p.setQueue(with: MPMediaItemCollection(items: [it]))
            p.play()
            // 报的是「交给系统了」，不是「已经在响」。systemMusicPlayer 的
            // play 是 fire-and-forget，这一行之后没有任何方式确认它真的出声 ——
            // 写成"正在放"就是替系统撒谎，跟 musicControl 里那条口径要对齐
            done(NearSupport.jsonText([
                "queued": "\(it.title ?? "") — \(it.artist ?? "")",
                "seconds": NearMusicLibrary.safeInt(it.playbackDuration),
                "persistent_id": String(it.persistentID),
                "cloud": it.isCloudItem,
                "note": "已交给系统音乐 App，播放状态用 music_now_playing 确认"
            ]), false)
        }
    }

    static let musicControl = NearAbility(
        name: "music_control",
        summary: "控制系统音乐 App 的播放：play / pause / next / prev / stop。",
        params: [NearParam("action", summary: "动作", required: true,
                           values: ["play", "pause", "next", "prev", "stop"])]
    ) { a, done in
        guard let act = a.str("action") else { done("缺少参数 action", true); return }
        Task { @MainActor in
            // **这条也要过权限闸门。** 原来漏了：没授权时 `nowPlayingItem` 恒为 nil，
            // 用户明明在放歌，报出去的却是「队列是空的」——模型会被引到错的方向
            guard await NearMusicLibrary.ensureAccess() else {
                done("没有音乐资料库权限（设置 → 隐私与安全性 → 媒体与 Apple Music 里给 Near 打开）", true)
                return
            }
            let p = NearMusicLibrary.player
            let was = p.playbackState
            switch act {
            case "play":
                // 队列空的时候 play() 什么也不做，系统会安静地没有任何反应 ——
                // 这种「成功但没声音」最坑模型，得单独说
                guard p.nowPlayingItem != nil else {
                    done("播放队列是空的，先让 music_play 放一首（或者用户在音乐 App 里选过歌）", true)
                    return
                }
                p.play()
            case "pause":
                p.pause()
            case "next":
                guard p.nowPlayingItem != nil else {
                    done("播放队列是空的，没有下一首", true); return
                }
                p.skipToNextItem()
            case "prev":
                guard p.nowPlayingItem != nil else {
                    done("播放队列是空的，没有上一首", true); return
                }
                p.skipToPreviousItem()
            case "stop":
                p.stop()
            default:
                done("不认识的动作：\(act)（只能是 play / pause / next / prev / stop）", true)
                return
            }
            // 播放状态是异步变的：`play()` 之后 `playbackState` 不会立刻就是
            // playing。这里如实报「发出去之前是什么状态」，不假装已经生效
            done(NearSupport.jsonText([
                "sent": act,
                "state_before": was == .playing ? "playing"
                              : (was == .paused ? "paused" : "stopped"),
                "now_playing": p.nowPlayingItem?.title ?? ""
            ]), false)
        }
    }

    static let musicNowPlaying = NearAbility(
        name: "music_now_playing",
        summary: "读系统音乐 App 现在在放什么歌、放到第几秒、总长多少。"
    ) { _, done in
        Task { @MainActor in
            guard await NearMusicLibrary.ensureAccess() else {
                done("没有音乐资料库权限（设置 → 隐私与安全性 → 媒体与 Apple Music 里给 Near 打开）", true)
                return
            }
            guard let d = NearMusicLibrary.nowPlaying() else {
                done("现在没在放歌", false)
                return
            }
            done(NearSupport.jsonText(d), false)
        }
    }
}
