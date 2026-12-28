import Foundation
import MediaPlayer

// MARK: - 苹果音乐（系统音乐 App 的本地资料库）
//
// MediaPlayer 负责查询/播放系统库，以及按商店 ID 请求加歌。它不导入音频文件。
// MusicKit 的服务开关在开发者后台的 App ID 上，不应手填 entitlement。
// 本工程产出未签名包，不能推断重签后的服务权限，按设备实际返回判断。
//
// 用 `systemMusicPlayer` 而不是 `applicationMusicPlayer`：前者接管系统音乐
// App，**App 退到后台也继续放**；后者是 App 自己的播放器，App 一进后台
// 通常就被掐了。放歌这件事要的是前者。

enum NearMusicLibrary {

    @MainActor
    static func ensureWriteAccess() async throws {
        guard MPMediaLibrary.authorizationStatus() != .restricted else {
            throw MusicFailure("系统限制访问媒体与 Apple Music，请检查屏幕使用时间或设备管理限制")
        }
        guard await ensureAccess() else { throw MusicFailure("请在设置 → 隐私与安全性 → 媒体与 Apple Music 授权 Near") }
        try Task.checkCancellation()
        let access = try await AppleMusicSearch.access()
        guard access.playback else {
            throw MusicFailure("当前账号没有 Apple Music 曲库播放权限，请确认已登录、订阅有效且当前地区可用")
        }
        guard access.cloud else {
            throw MusicFailure("当前设备没有云资料库写入权限，请检查「设置 → App → 音乐 → 同步资料库」是否开启及账号限制")
        }
    }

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

/// 本地音频和系统曲目各有自己的 ID 和权限，共用控制和状态查询入口。
enum NearMusicAbilities {

    static var all: [NearAbility] {
        [importPlaylist, musicAdd, localList, localPlay, playlistCreate, playlistAdd, playlistList, playlistRemove,
         musicSearch, musicPlay, musicControl, musicNowPlaying, appleAdd, importStatus]
    }

    private static func run(_ done: NearReply, _ operation: @escaping @MainActor () async throws -> String) {
        Task { @MainActor in
            do {
                try NearMusicImport.check(done)
                done(try await operation(), false)
            } catch { done(error.localizedDescription, true) }
        }
    }

    static let importPlaylist = NearAbility(
        name: "music_import_playlist",
        summary: "收到网易云歌单链接、分享文案或逐行「歌名 - 歌手」就直接导入 Apple Music，无需二次确认。text 传整段原文或 url 传完整链接，一次提交整批。自动读取公开曲目、匹配、写入资料库并尝试建同名系统歌单。读不到请用户贴逐行文本，不要 Cookie。有 next_offset 就用 music_import_status 续查，汇报新增、已有及未找到或存疑的歌名和原因。",
        params: [
            NearParam("text", summary: "含网易云歌单链接的整段原文，或每行「歌名 - 歌手」"),
            NearParam("url", summary: "网易云歌单完整链接，和 text 二选一"),
            NearParam("playlist", summary: "自定义系统歌单名，默认沿用原名或「Near 导入」"),
            NearParam("library_only", kind: .boolean, summary: "只加资料库，不建歌单")
        ]
    ) { a, done in
        guard (a.str("text") != nil) != (a.str("url") != nil),
              a.str("path") == nil, a.str("title") == nil, a.str("store_id") == nil,
              a.str("source") != "near", a.flag("move") != true else {
            done("请用 text 传分享原文或逐行「歌名 - 歌手」，也可只用 url 传网易云歌单链接", true)
            return
        }
        runImport(a, done, playlistImport: true)
    }

    static let musicAdd = NearAbility(
        name: "music_add",
        summary: "往 Apple Music 资料库加单曲，传 title+artist、text（分享文本）、url（网易云或 Apple Music 单曲链接）之一。需媒体授权、订阅和同步资料库。网易云歌单或逐行歌名直接用 music_import_playlist。有 next_offset 用 music_import_status 续查。另支持 Near 本地库：path 或有权使用的 HTTPS 音频直链 url（mp3/m4a/aac/wav/flac ≤128 MiB），可传本地 playlist，只有明确移走原件才用 move=true。",
        params: [
            NearParam("source", summary: "默认按输入识别。指定 apple_music 时不会导入 Near 本地", values: ["apple_music", "near"]),
            NearParam("text", summary: "歌名 - 歌手，每行一首，或网易云/Apple Music 分享文本"),
            NearParam("path", summary: "工作区相对路径或 /root/workspace/ 下的文件"),
            NearParam("url", summary: "网易云歌单/单曲、Apple Music 歌曲链接，或 Near 本地用的 HTTPS 音频直链"),
            NearParam("title", summary: "Apple Music 搜索曲名，传本地文件时作为文件曲名"),
            NearParam("artist", summary: "歌手"),
            NearParam("isrc", summary: "有真实 ISRC 时配合 title 使用"),
            NearParam("store_id", summary: "已知的 Apple Music 歌曲商店数字 ID 字符串，不得猜测"),
            NearParam("playlist", summary: "指定目标播放列表名称；批量默认沿用原歌单名或「Near 导入」"),
            NearParam("library_only", kind: .boolean, summary: "Apple Music 只加资料库，不建歌单"),
            NearParam("move", kind: .boolean, summary: "仅 path，入库成功后移除源文件，默认 false")
        ]
    ) { a, done in
        let source = a.str("source")
        let share = a.str("url").map(MusicSource.isShare) ?? false
        let file = a.str("path") != nil || (a.str("url") != nil && !share)
        let catalog = share || a.str("text") != nil || a.str("store_id") != nil
        guard source == nil || source == "apple_music" || source == "near" else {
            done("source 只能是 apple_music 或 near", true); return
        }
        if source == "near" || (source == nil && file) {
            guard !catalog, a.raw["library_only"] == nil, a.str("isrc") == nil else {
                done("不能混用本地文件和 Apple Music 参数", true); return
            }
            run(done) { try await NearMusicStore.shared.add(a, reply: done) }
        } else {
            runImport(a, done)
        }
    }

    private static let paging = [
        NearParam("offset", kind: .integer, summary: "跳过几条，默认 0"),
        NearParam("limit", kind: .integer, summary: "最多返回几条，默认 20，上限 50")
    ]

    static let localList = NearAbility(
        name: "music_local_list",
        summary: "列出 Near 本地曲库，keyword 可按歌名/歌手筛选，返回 track_id。offset 从 0 开始，limit 默认 20，最多 50。",
        params: [NearParam("keyword", summary: "曲名或歌手")] + paging
    ) { a, done in
        run(done) { try await NearMusicStore.shared.read().list(a, playlistsOnly: false) }
    }

    static let localPlay = NearAbility(
        name: "music_local_play",
        summary: "播放 Near 本地歌曲或按顺序播放歌单。传 track_id 或 playlist 歌单名，两者都传时从该曲开始。用 music_control 控制。",
        params: [NearParam("track_id", summary: "Near 曲目 ID"), NearParam("playlist", summary: "Near 歌单名")]
    ) { a, done in
        let id = a.str("track_id"), name = a.str("playlist")
        guard id != nil || name != nil else { done("请传 track_id 或 playlist", true); return }
        run(done) { @MainActor in
            var songs = try await NearMusicStore.shared.read().songs(in: name)
            var start = 0
            if let id {
                guard let i = songs.firstIndex(where: { $0.id == id }) else { throw MusicFailure("所选曲库或歌单中没有这首歌") }
                if name == nil { songs = [songs[i]] } else { start = i }
            }
            try NearMusicImport.check(done)
            try NearLocalPlayer.shared.play(songs, from: start)
            return NearLocalPlayer.shared.status
        }
    }

    static let playlistCreate = NearAbility(
        name: "music_playlist_create",
        summary: "在 Near 建歌单，playlist 传歌单名，同名保留原曲目。",
        params: [NearParam("playlist", summary: "歌单名", required: true)]
    ) { a, done in
        guard let name = a.str("playlist") else { done("请传 playlist 歌单名", true); return }
        run(done) { try await NearMusicStore.shared.edit(name, .create, reply: done) }
    }

    static let playlistAdd = NearAbility(
        name: "music_playlist_add",
        summary: "将 Near 歌曲加入已有歌单。playlist 传歌单名，track_id 从 music_local_list 取，省略时加入 Near 当前曲目。不能加系统 persistent_id。",
        params: [NearParam("playlist", summary: "歌单名", required: true), NearParam("track_id", summary: "默认 Near 当前曲目")]
    ) { a, done in
        guard let name = a.str("playlist") else { done("请传 playlist 歌单名", true); return }
        run(done) { @MainActor in
            guard let id = a.str("track_id") ?? NearLocalPlayer.shared.current?.id else {
                throw MusicFailure("Near 当前没有选中歌曲，请传 track_id 或先用 music_add 导入音频")
            }
            return try await NearMusicStore.shared.edit(name, .append(id), reply: done)
        }
    }

    static let playlistList = NearAbility(
        name: "music_playlist_list",
        summary: "列出 Near 歌单和首数，传 playlist 歌单名则按顺序列曲目与 track_id。offset 从 0 开始，limit 默认 20，最多 50。",
        params: [NearParam("playlist", summary: "歌单名")] + paging
    ) { a, done in
        run(done) { try await NearMusicStore.shared.read().list(a, playlistsOnly: true) }
    }

    static let playlistRemove = NearAbility(
        name: "music_playlist_remove",
        summary: "从 Near 歌单 playlist 移除 track_id，保留本地音频。要删文件或整张歌单，请在工作台 → 音乐操作。",
        params: [NearParam("playlist", summary: "歌单名", required: true), NearParam("track_id", summary: "Near 曲目 ID", required: true)]
    ) { a, done in
        guard let name = a.str("playlist"), let id = a.str("track_id") else {
            done("请传 playlist 和 track_id", true); return
        }
        run(done) { try await NearMusicStore.shared.edit(name, .remove(id), reply: done) }
    }

    static let appleAdd = NearAbility(
        name: "music_apple_add",
        summary: "按已知 Apple Music 单曲 store_id 加入系统资料库，可传 playlist。禁止猜测 ID 或用 persistent_id。按歌名用 music_add，歌单用 music_import_playlist。",
        params: [NearParam("store_id", summary: "Apple Music 歌曲商店 ID 字符串", required: true),
                 NearParam("playlist", summary: "系统播放列表名")]
    ) { a, done in
        guard a.str("store_id") != nil else { done("请传歌曲 store_id 字符串", true); return }
        runImport(a, done)
    }

    static let importStatus = NearAbility(
        name: "music_import_status",
        summary: "查 Apple Music 导入进度和逐首回执，传 import_id 和上次 next_offset 作为 offset，直到没有 next_offset。added 新增，existing 已有，verified 仅确认在库，not_found 未找到，uncertain 存疑跳过，unconfirmed 未回读，failed 失败，duplicate 重复。歌单另看 playlist_status。仅用户要求停止才传 cancel=true。",
        params: [NearParam("import_id", summary: "music_import_playlist 或单曲加歌返回的任务 ID", required: true),
                 NearParam("offset", kind: .integer, summary: "上次 next_offset，默认从头查"),
                 NearParam("cancel", kind: .boolean, summary: "停止后续写入，不撤销已完成的操作")]
    ) { a, done in
        guard let id = a.str("import_id") else { done("请传导入回执中的 import_id", true); return }
        runImport(a, done, statusID: id)
    }

    private static func runImport(_ args: NearArgs, _ reply: NearReply, statusID: String? = nil,
                                  playlistImport: Bool = false) {
        Task { @MainActor in
            do {
                try NearMusicImport.check(reply)
                if let statusID { try await AppleMusicJob.status(statusID, args: args, reply: reply) }
                else { try await AppleMusicJob.start(args, reply: reply, playlistImport: playlistImport) }
            } catch { reply(error.localizedDescription, true) }
        }
    }

    // MARK: 系统音乐

    static let musicSearch = NearAbility(
        name: "music_search",
        summary: "按歌名/歌手/专辑搜系统音乐 App 已有曲目。不能搜在线曲库，Near 本地库用 music_local_list。",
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
            guard done.isPending else { return }
            NearLocalPlayer.shared.stop()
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

    private static let source = NearParam("source", summary: "指定 near 本地或 system 系统", values: ["near", "system"])

    @MainActor
    private static func useLocal(_ args: NearArgs) throws -> Bool {
        switch args.str("source") {
        case "near": return true
        case "system": return false
        case nil: return NearLocalPlayer.shared.current != nil
        default: throw MusicFailure("source 只能是 near 或 system")
        }
    }

    static let musicControl = NearAbility(
        name: "music_control",
        summary: "控制播放。source=near 控制 Near，system 控制系统音乐。默认优先 Near 已选队列（含暂停），否则控制系统。",
        params: [NearParam("action", summary: "动作", required: true,
                           values: ["play", "pause", "next", "prev", "stop"]), source]
    ) { a, done in
        guard let act = a.str("action") else { done("缺少参数 action", true); return }
        Task { @MainActor in
            do {
                if try useLocal(a) {
                    try NearLocalPlayer.shared.control(act)
                    done(NearLocalPlayer.shared.status, false)
                    return
                }
            } catch { done(error.localizedDescription, true); return }
            // **这条也要过权限闸门。** 原来漏了：没授权时 `nowPlayingItem` 恒为 nil，
            // 用户明明在放歌，报出去的却是「队列是空的」——模型会被引到错的方向
            guard await NearMusicLibrary.ensureAccess() else {
                done("没有音乐资料库权限（设置 → 隐私与安全性 → 媒体与 Apple Music 里给 Near 打开）", true)
                return
            }
            let p = NearMusicLibrary.player
            let was = p.playbackState
            guard done.isPending else { return }
            switch act {
            case "play":
                // 队列空的时候 play() 什么也不做，系统会安静地没有任何反应 ——
                // 这种「成功但没声音」最坑模型，得单独说
                guard p.nowPlayingItem != nil else {
                    done("播放队列是空的，先让 music_play 放一首（或者用户在音乐 App 里选过歌）", true)
                    return
                }
                NearLocalPlayer.shared.stop()
                p.play()
            case "pause":
                p.pause()
            case "next":
                guard p.nowPlayingItem != nil else {
                    done("播放队列是空的，没有下一首", true); return
                }
                NearLocalPlayer.shared.stop()
                p.skipToNextItem()
            case "prev":
                guard p.nowPlayingItem != nil else {
                    done("播放队列是空的，没有上一首", true); return
                }
                NearLocalPlayer.shared.stop()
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
        summary: "查询曲目、状态和进度。source 可指定 near 或 system。默认优先 Near 已选队列（含暂停），否则查系统。",
        params: [source]
    ) { a, done in
        Task { @MainActor in
            do {
                if try useLocal(a) { done(NearLocalPlayer.shared.status, false); return }
            } catch { done(error.localizedDescription, true); return }
            guard await NearMusicLibrary.ensureAccess() else {
                done("没有音乐资料库权限（设置 → 隐私与安全性 → 媒体与 Apple Music 里给 Near 打开）", true)
                return
            }
            guard var d = NearMusicLibrary.nowPlaying() else {
                done("现在没在放歌", false)
                return
            }
            d["source"] = "system"
            done(NearSupport.jsonText(d), false)
        }
    }
}
