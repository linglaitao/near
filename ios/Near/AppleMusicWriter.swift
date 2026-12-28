import Foundation
import MediaPlayer

struct MusicReceipt {
    var input: String
    var status = "failed"
    var song: CatalogSong?
    var persistentID: UInt64?
    var reason: String?
    var playlistStatus: String?
    var playlistError: String?

    var json: [String: Any] {
        var row: [String: Any] = ["input": String(input.prefix(200)), "status": status]
        if let song {
            row["store_id"] = song.id
            row["title"] = song.title
            row["artist"] = song.artist
            row["album"] = song.album
            if !song.market.isEmpty { row["match_country"] = song.market }
        }
        if let persistentID { row["persistent_id"] = String(persistentID) }
        row["reason"] = reason
        row["playlist_status"] = playlistStatus
        row["playlist_error"] = playlistError
        return row
    }
}

/// 一个导入任务一个实例。同步的系统媒体查询和歌单扫描都留在这个 actor，避免阻塞 UI。
actor AppleMusicWriter {
    private let search = AppleMusicSearch()
    private let playlistName: String?
    private var libraryIDs: [String: UInt64]?
    private var seen: [String: Int] = [:]
    private var playlist: MPMediaPlaylist?
    private var playlistError: String?
    private var playlistIDs = Set<UInt64>()
    private var playlistStoreIDs = Set<String>()

    init(playlist: String?) { playlistName = playlist }

    private func find(_ id: String, returned: [MPMediaEntity] = []) -> MPMediaItem? {
        // playbackStoreID 不是可保证用于 predicate 的字段。用回调中的 persistentID
        // 发起新的 MPMediaQuery；回调为空时按目录 ID 精确扫描，绝不按歌名猜。
        for case let item as MPMediaItem in returned where item.persistentID != 0 {
            if let found = NearMusicLibrary.item(persistentID: item.persistentID),
               found.playbackStoreID == id || found.playbackStoreID == "0" || found.playbackStoreID.isEmpty {
                return found
            }
        }
        return MPMediaQuery.songs().items?.first { $0.playbackStoreID == id }
    }

    private func existing(_ id: String) -> MPMediaItem? {
        if libraryIDs == nil {
            var ids: [String: UInt64] = [:]
            for item in MPMediaQuery.songs().items ?? [] {
                let store = item.playbackStoreID
                if !store.isEmpty && store != "0" { ids[store] = item.persistentID }
            }
            libraryIDs = ids
        }
        guard let pid = libraryIDs?[id], let item = NearMusicLibrary.item(persistentID: pid),
              item.playbackStoreID == id else { return nil }
        return item
    }

    private func libraryItem(_ id: String) async throws -> (MPMediaItem, String)? {
        if let item = existing(id) { return (item, "existing") }
        try Task.checkCancellation()
        let returned: [MPMediaEntity]
        do {
            returned = try await MPMediaLibrary.default().addItem(withProductID: id)
        } catch {
            throw MusicFailure("Apple Music 加歌失败，请核对当前地区、歌曲 ID 和同步资料库。\(error.localizedDescription)")
        }
        for delay in [0, 350, 900, 1800] {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            try Task.checkCancellation()
            if let item = find(id, returned: returned) {
                return (item, returned.isEmpty ? "verified" : "added")
            }
        }
        return nil
    }

    private func getPlaylist(_ name: String) async throws -> MPMediaPlaylist {
        if let playlist { return playlist }
        if let playlistError { throw MusicFailure(playlistError) }
        // 仅复用本安装维护的 UUID，同名的用户自建歌单不能当作写入目标。
        let key = "near.appleMusic.playlists"
        var map = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        let uuid = map[name].flatMap { UUID(uuidString: $0) } ?? UUID()
        map[name] = uuid.uuidString
        UserDefaults.standard.set(map, forKey: key)
        try Task.checkCancellation()
        let list: MPMediaPlaylist
        do {
            list = try await MPMediaLibrary.default().getPlaylist(with: uuid,
                creationMetadata: MPMediaPlaylistCreationMetadata(name: name))
        } catch {
            let message = "无法创建或打开系统播放列表，资料库结果独立有效。\(error.localizedDescription)"
            playlistError = message
            throw MusicFailure(message)
        }
        for item in list.items {
            playlistIDs.insert(item.persistentID)
            playlistStoreIDs.insert(item.playbackStoreID)
        }
        playlist = list
        return list
    }

    private func append(_ item: MPMediaItem, id: String, to name: String) async throws -> String {
        try Task.checkCancellation()
        let list = try await getPlaylist(name)
        if playlistIDs.contains(item.persistentID) || playlistStoreIDs.contains(id) { return "existing" }
        try Task.checkCancellation()
        try await list.add([item])
        playlistIDs.insert(item.persistentID)
        playlistStoreIDs.insert(id)
        return "added"
    }

    func process(_ source: MusicSource, index: Int) async -> MusicReceipt {
        var row = MusicReceipt(input: "")
        do {
            var request = source
            if case let .netease(id, playlist) = source {
                row.input = "网易云 \(id)"
                guard !playlist else { throw MusicFailure("请将网易云歌单链接单独导入") }
                let batch = try await AppleMusicSearch.netease(id: id, playlist: false)
                request = batch.sources[0]
            }
            let song: CatalogSong
            switch request {
            case .song(let key):
                row.input = key.artist.isEmpty ? key.title : "\(key.title) - \(key.artist)"
                song = try await search.resolve(key)
            case .store(let id):
                row.input = id
                song = CatalogSong(id: id, title: "", artist: "", album: "", market: "")
            case .invalid(let label, let reason):
                row.input = label
                throw MusicFailure(reason)
            case .netease:
                throw MusicFailure("网易云没有返回歌曲")
            }
            row.song = song
            guard MusicSource.validID(song.id) else { throw MusicFailure("无效的 Apple Music 歌曲 ID") }
            if let first = seen[song.id] {
                row.status = "duplicate"
                row.reason = "与第 \(first) 首相同，已跳过，请以该条结果为准"
                return row
            }
            seen[song.id] = index
            try Task.checkCancellation()
            guard let (item, status) = try await libraryItem(song.id) else {
                row.status = "unconfirmed"
                row.reason = "系统调用已返回，未从资料库读回该曲，未计入成功或追加歌单，请稍后在音乐 App 核对"
                return row
            }
            row.status = status
            row.persistentID = item.persistentID
            row.song = CatalogSong(id: song.id, title: item.title ?? song.title, artist: item.artist ?? song.artist,
                                   album: item.albumTitle ?? song.album, market: song.market)
            if let playlistName {
                do { row.playlistStatus = try await append(item, id: song.id, to: playlistName) }
                catch {
                    row.playlistStatus = "failed"
                    row.playlistError = error.localizedDescription
                }
            }
        } catch let issue as MusicMatchIssue {
            row.status = issue.status
            row.reason = issue.localizedDescription
        } catch { row.reason = error.localizedDescription }
        return row
    }
}
