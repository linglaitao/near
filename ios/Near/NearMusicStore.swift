import Foundation

struct NearLocalTrack: Codable, Identifiable {
    let id: String
    let title: String
    let artist: String
    let format: String
    let seconds: Int

    var url: URL { NearMusicStore.folder.appendingPathComponent(id).appendingPathExtension(format) }
    var info: [String: Any] {
        ["track_id": id, "title": title, "artist": artist, "seconds": seconds, "format": format]
    }
}

struct NearMusicIndex: Codable {
    var tracks: [NearLocalTrack] = []
    var playlists: [String: [String]] = [:]

    func songs(in playlist: String?) throws -> [NearLocalTrack] {
        guard let playlist else { return tracks }
        guard let ids = playlists[playlist] else { throw MusicFailure("没有这个 Near 歌单，请先用 music_playlist_create 建歌单") }
        let byID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }

    func list(_ args: NearArgs, playlistsOnly: Bool) throws -> String {
        let skip = max(0, args.int("offset") ?? 0)
        let limit = min(50, max(1, args.int("limit") ?? 20))
        let playlist = args.str("playlist")
        if playlistsOnly && playlist == nil {
            let names = playlists.keys.sorted()
            let rows: [[String: Any]] = names.dropFirst(skip).prefix(limit).map {
                ["playlist": $0, "count": playlists[$0]?.count ?? 0]
            }
            return NearSupport.jsonText(["source": "near", "total": names.count, "playlists": rows])
        }
        var matches = try songs(in: playlist)
        if let keyword = args.str("keyword") {
            matches = matches.filter { $0.title.localizedCaseInsensitiveContains(keyword)
                || $0.artist.localizedCaseInsensitiveContains(keyword) }
        }
        let rows = matches.dropFirst(skip).prefix(limit).map(\.info)
        return NearSupport.jsonText(["source": "near", "total": matches.count, "songs": rows])
    }
}

/// 曲目和歌单共用一份原子索引。所有修改在此 actor 内完成，不向引擎注册设置或同步文件。
actor NearMusicStore {
    static let shared = NearMusicStore()
    static let changed = Notification.Name("NearMusicStore.changed")
    static let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Media", isDirectory: true)
    private let fm = FileManager.default
    private var indexURL: URL { Self.folder.appendingPathComponent("library.json") }

    func read() throws -> NearMusicIndex {
        guard fm.fileExists(atPath: indexURL.path) else { return NearMusicIndex() }
        let data = try Data(contentsOf: indexURL)
        let index = try JSONDecoder().decode(NearMusicIndex.self, from: data)
        guard index.tracks.allSatisfy({ $0.id.utf8.count == 64 && $0.id.allSatisfy(\.isHexDigit)
            && NearMusicImport.formats.contains($0.format) }) else {
            throw MusicFailure("Near 音乐索引损坏，已保留原文件")
        }
        return index
    }

    private func save(_ index: NearMusicIndex) throws {
        let data = try JSONEncoder().encode(index)
        try fm.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try data.write(to: indexURL, options: .atomic)
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    private func checkName(_ name: String) throws {
        guard !name.isEmpty, name.utf8.count <= 240, name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw MusicFailure("歌单名不能为空，最多 240 字节且不能包含控制字符")
        }
    }

    func add(_ args: NearArgs, reply: NearReply) async throws -> String {
        let playlist = args.str("playlist")
        if let playlist { try checkName(playlist) }
        let move = args.raw["move"] as? Bool == true
        if move && args.str("path") == nil { throw MusicFailure("move 只适用于工作区文件") }
        let input = try await NearMusicImport.prepare(path: args.str("path"), link: args.str("url"), reply: reply)
        defer { try? fm.removeItem(at: input.url) }
        try NearMusicImport.check(reply)
        let song = try input.inspect(title: args.str("title"), artist: args.str("artist"), reply: reply)
        // 网络返回后再读最新版本。以下提交过程没有 await，避免并发加歌互相覆盖。
        var index = try read()
        let existing = index.tracks.first { $0.id == song.id }
        let track = existing ?? song
        if existing == nil { index.tracks.append(track) }
        if let playlist, index.playlists[playlist]?.contains(track.id) != true {
            index.playlists[playlist, default: []].append(track.id)
        }
        try NearMusicImport.check(reply)
        try fm.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let install = !fm.fileExists(atPath: track.url.path)
        if install {
            try fm.moveItem(at: input.url, to: track.url)
        } else {
            // 文件可能在上次入库后被篡改或截断。尤其 move 不能仅凭索引就删除原件。
            let attributes = try track.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                  fm.contentsEqual(atPath: track.url.path, andPath: input.url.path) else {
                throw MusicFailure("本地同名文件与原音频不符，已保留原件。请先在工作台核对")
            }
        }
        do {
            try NearMusicImport.check(reply)
            try save(index)
        } catch {
            if install { try? fm.removeItem(at: track.url) }
            throw error
        }
        var result = track.info
        result["source"] = "near"
        result["already_present"] = existing != nil && !install
        result["playlist"] = playlist
        if move {
            let removed = reply.isPending && !Task.isCancelled && input.removeSource()
            result["moved"] = removed
            if !removed { result["note"] = "已入库，源文件变动或无法移除，未执行删除" }
        }
        return NearSupport.jsonText(result)
    }

    enum Edit { case create, append(String), remove(String), deletePlaylist }

    func edit(_ name: String, _ operation: Edit, reply: NearReply? = nil) throws -> String {
        try checkName(name)
        var index = try read()
        if case .create = operation, index.playlists[name] == nil { index.playlists[name] = [] }
        guard var ids = index.playlists[name] else { throw MusicFailure("没有这个 Near 歌单，请先建歌单") }
        switch operation {
        case .create: break // 同名重试保留原有曲目
        case .append(let id):
            guard index.tracks.contains(where: { $0.id == id }) else {
                throw MusicFailure("没有这个 Near track_id，请用 music_local_list 查找或先用 music_add 导入")
            }
            if !ids.contains(id) { ids.append(id) }
        case .remove(let id):
            guard ids.contains(id) else { throw MusicFailure("歌单里没有这首歌") }
            ids.removeAll { $0 == id }
        case .deletePlaylist:
            index.playlists.removeValue(forKey: name)
        }
        if index.playlists[name] != nil { index.playlists[name] = ids }
        if let reply { try NearMusicImport.check(reply) }
        try Task.checkCancellation()
        try save(index)
        return NearSupport.jsonText(["source": "near", "playlist": name, "count": ids.count])
    }

    /// 仅工作台经确认可删文件。索引落盘失败时保留音频，删除失败时恢复索引。
    func deleteTrack(_ id: String) throws {
        let old = try read()
        guard let song = old.tracks.first(where: { $0.id == id }) else { throw MusicFailure("歌曲已移除") }
        var index = old
        index.tracks.removeAll { $0.id == id }
        index.playlists = index.playlists.mapValues { $0.filter { $0 != id } }
        try Task.checkCancellation()
        try save(index)
        if fm.fileExists(atPath: song.url.path) {
            do {
                guard try song.url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw MusicFailure("音频路径不是普通文件，已取消删除")
                }
                try fm.removeItem(at: song.url)
            }
            catch { try save(old); throw error }
        }
    }
}
