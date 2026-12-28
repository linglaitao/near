import Foundation
import MusicKit
import StoreKit

/// 只读目录元数据。资料库和播放列表的写入不依赖 MusicKit 目录服务。
actor AppleMusicSearch {
    /// 老接口在 iOS 18 起弃用。优先保留现有的 StoreKit 路径，查询报错时再尝试
    /// MusicSubscription；两者只反映可用能力，不能据此断言用户已退订。
    static func access() async throws -> (playback: Bool, cloud: Bool) {
        do {
            let flags = try await SKCloudServiceController().requestCapabilities()
            return (flags.contains(.musicCatalogPlayback), flags.contains(.addToCloudMusicLibrary))
        } catch {
            try Task.checkCancellation()
            guard let subscription = try? await MusicSubscription.current else {
                throw MusicFailure("无法确认 Apple Music 权限，请检查网络、账号及重签后的服务配置。\(error.localizedDescription)")
            }
            return (subscription.canPlayCatalogContent, subscription.hasCloudLibraryEnabled)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 16
        return URLSession(configuration: config)
    }()

    private static func metadata(_ endpoint: String, _ params: [String: String]) async throws -> Data {
        var parts = URLComponents(string: endpoint)
        parts?.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        // Search API 把 + 当空格，歌名或歌手中真正的 + 需要转义。
        let query = parts?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        parts?.percentEncodedQuery = query
        guard let url = parts?.url else { throw MusicFailure("曲目查询参数无效") }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw MusicFailure("目录服务没有响应") }
        guard http.statusCode != 429 else { throw MusicFailure("目录服务限流，请稍后再试") }
        guard http.statusCode == 200 else { throw MusicFailure("目录请求失败，HTTP \(http.statusCode)") }
        guard data.count <= 24 * 1024 * 1024 else { throw MusicFailure("曲目数据过大，请分批导入") }
        return data
    }

    static func netease(id: String, playlist: Bool) async throws -> MusicBatch {
        let path = playlist ? "playlist/detail" : "song/detail/"
        let params = playlist ? ["id": id] : ["id": id, "ids": "[\(id)]"]
        let data: Data
        do { data = try await metadata("https://music.163.com/api/" + path, params) }
        catch {
            try Task.checkCancellation()
            throw MusicFailure("网易云公开接口读取失败（\(error.localizedDescription)），请改贴每行「歌名 - 歌手」的文本")
        }
        do { return try MusicBatch.netease(data, playlist: playlist) }
        catch is DecodingError { throw MusicFailure("网易云公开接口未返回可读曲目，请改贴每行「歌名 - 歌手」的文本") }
    }

    // Apple 公布的 Search API 额度约 20 次/分钟，多批任务共用同一个节流器。
    private static let throttle = Throttle()
    private actor Throttle {
        var next = ContinuousClock.now
        func wait() async throws {
            try Task.checkCancellation()
            let start = max(next, .now)
            next = start.advanced(by: .milliseconds(3100))
            try await Task.sleep(until: start, clock: .continuous)
        }
    }

    private var storefront: String?
    private var catalogAvailable = true
    private var hits: [String: CatalogSong] = [:]

    private func itunes(_ key: MusicSearchKey, country: String) async throws -> [CatalogSong] {
        try await Self.throttle.wait()
        let data = try await Self.metadata("https://itunes.apple.com/search", [
            "term": key.term, "country": country, "media": "music", "entity": "song", "limit": "30"
        ])
        do { return try CatalogSong.searchResults(data, market: country) }
        catch { throw MusicFailure("iTunes Search 未返回可读的歌曲目录") }
    }

    func resolve(_ key: MusicSearchKey) async throws -> CatalogSong {
        guard !key.title.isEmpty, key.term.utf8.count <= 1024 else { throw MusicFailure("请核对歌名和歌手长度") }
        let lookup = [key.title, key.artist, key.isrc ?? ""].joined(separator: "\n")
        if let hit = hits[lookup] { return hit }
        if storefront == nil {
            let code = try? await SKCloudServiceController().requestStorefrontCountryCode()
            let region = code?.uppercased() ?? ""
            storefront = region.count == 2 ? region : (Locale.current.region?.identifier ?? "CN")
        }
        let country = storefront ?? "CN"
        try Task.checkCancellation()
        var results: [CatalogSong] = []
        var failure: Error?
        // 某首歌没有结果并不代表整个商店为空。下一首仍应优先查询用户所在地区。
        do { results = try await itunes(key, country: country) }
        catch { failure = error }
        // Search 通常没有 ISRC，有编号时先尝试可验证编号的本区目录。
        if key.isrc == nil, let hit = try? key.match(results) { hits[lookup] = hit; return hit }

        // 部分商店没有 iTunes 下载目录。优先尝试本区 Apple Music；重签后 App ID
        // 未开通目录服务时，这一步可能失败，不能因此禁止 MediaPlayer 写库。
        try Task.checkCancellation()
        if catalogAvailable {
            do {
                var search = MusicCatalogSearchRequest(term: key.term, types: [Song.self])
                search.limit = 25
                let response = try await search.response()
                let songs = response.songs.map {
                    CatalogSong(id: $0.id.rawValue, title: $0.title, artist: $0.artistName,
                                album: $0.albumTitle ?? "", market: country, isrc: $0.isrc)
                }
                if let hit = try? key.match(songs) { hits[lookup] = hit; return hit }
                // 本区目录已给出录音编号时，不能退回无编号的同名结果覆盖版本冲突。
                if let isrc = key.isrc, !isrc.isEmpty, songs.contains(where: {
                    $0.isrc != nil && MusicSearchKey.key($0.title) == MusicSearchKey.key(key.title)
                }) { results = songs }
                if results.isEmpty { results = songs }
            } catch { catalogAvailable = false }
        }
        try Task.checkCancellation()
        // CN 实测可能恒空。TW 只提供候选 ID，能否入库仍以用户自己的商店和回读为准。
        if country == "CN" && results.isEmpty {
            results = try await itunes(key, country: "TW")
        } else if results.isEmpty, let failure { throw failure }
        let hit = try key.match(results)
        hits[lookup] = hit
        return hit
    }
}
