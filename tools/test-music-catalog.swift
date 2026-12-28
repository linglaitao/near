// macOS: swiftc ios/Near/NearMusicCatalog.swift tools/test-music-catalog.swift -o /tmp/near-music-test && /tmp/near-music-test
// 只跑解析和匹配，不联网、不访问或修改媒体库。
import Foundation

@main
enum TestMusicCatalog {
    static func main() throws {
        for message in [
            "https://music.163.com/#/playlist?id=123456",
            "https://music.163.com/playlist?id=123456&userid=456",
            "分享歌单「通勤 - 周五」\nhttps://music.163.com/#/playlist?id=123456&userid=789（来自网易云音乐）",
            "🎧 分享：music.163.com/playlist?userid=789&id=123456。",
            "https://example.com/ 这是歌单 https://y.music.163.com/m/playlist?id=123456",
            "[播放列表](https://music.163.com/playlist?id=123456)",
            "https://music.163.com/playlist?id=123456\nhttps://music.163.com/#/playlist?id=123456"
        ] {
            let parsed = try MusicSource.parsePlaylist(message)
            guard parsed.count == 1, case .netease("123456", true) = parsed[0] else { fatalError(message) }
        }
        for message in [
            "https://music.163.com/playlist?id=123\nhttps://music.163.com/playlist?id=456",
            "https://music.163.com/playlist?userid=456", "https://music.163.com/playlist?id=0",
            "https://music.163.com/playlist?id=123x", "https://music.163.com/song?id=123",
            "https://music.163.com.fake/playlist?id=123", "https://fake.music.163.com/playlist?id=123",
            "https://music.163.com@elsewhere.com/playlist?id=123", "分享歌单 - 无效 https://163cn.tv/abc",
            "https://example.com/?url=https://music.163.com/playlist?id=123", "没有可导入的行"
        ] {
            precondition((try? MusicSource.parsePlaylist(message)) == nil, message)
        }
        let list = try MusicSource.parsePlaylist("晴天 - 周杰伦\n测试曲 — 甲/乙")
        guard list.count == 2, case .song(let line) = list[1], line.artist == "甲/乙" else { fatalError("歌单文本") }
        for url in ["https://music.163.com/playlist?id=123&userid=45", "music.163.com/playlist?id=123",
                    "分享歌单「测试」\nhttps://music.163.com/#/playlist?id=123",
                    "http://y.music.163.com/m/playlist?id=123"] {
            guard case .netease("123", true) = try MusicSource.parse(url).first else { fatalError(url) }
        }
        for url in ["https://music.apple.com/cn/song/晴天/456", "https://music.apple.com/tw/album/a/12?i=456"] {
            guard case .store("456") = try MusicSource.parse(url).first else { fatalError(url) }
        }
        for url in ["https://music.apple.com/us/album/a/12", "https://music.163.com.fake/playlist?id=123",
                    "https://music.163.com/song?id=2x", "https://music.163.com/song?id=0"] {
            guard case .invalid = try MusicSource.parse(url).first else { fatalError(url) }
        }
        let share = try MusicSource.parse("分享甲的单曲《测试曲》 https://163cn.tv/abcd")
        guard case .song(let shared) = share.first else { fatalError("分享卡") }
        precondition(shared.title == "测试曲" && shared.artist == "甲")
        let rows = try MusicSource.parse("1. 晴天 - 周杰伦\r\n\n没分隔符\n2. 测试曲 — 甲/乙\n晴天 - 周杰伦")
        precondition(rows.count == 4)
        guard case .song(let key) = rows[0], case .invalid = rows[1],
              case .song(let duet) = rows[2], case .song(let again) = rows[3] else { fatalError("逐行解析") }
        let json = """
        {"results":[
          {"trackId":1,"kind":"song","trackName":"晴天 (Live)","artistName":"周杰倫"},
          {"trackId":2,"kind":"song","trackName":"晴天","artistName":"另一人"},
          {"trackId":3,"kind":"song","trackName":"晴天","artistName":"周杰倫","isStreamable":false},
          {"trackId":4,"kind":"song","trackName":"晴天","artistName":"周杰倫","collectionName":"专辑"},
          {"trackId":5,"kind":"song","trackName":"測試曲","artistName":"甲 & 乙","isrc":"AA1234567890"},
          {"trackId":6,"kind":"music-video","trackName":"晴天","artistName":"周杰倫"}
        ]}
        """
        let hits = try CatalogSong.searchResults(Data(json.utf8), market: "TW")
        let chosen = try key.match(hits)
        let repeated = try again.match(hits)
        let collab = try duet.match(hits)
        precondition(hits.count == 4 && chosen.id == "4" && chosen.album == "专辑")
        precondition(repeated.id == chosen.id && collab.id == "5")
        let byID = try MusicSearchKey(title: "译名", artist: "翻译", isrc: "aa1234567890").match(hits)
        precondition(byID.id == "5")
        precondition((try? MusicSearchKey(title: "晴天", artist: "").match(hits)) == nil)
        precondition((try? key.match(Array(hits.prefix(2)))) == nil)
        func checkIssue(_ request: MusicSearchKey, _ candidates: [CatalogSong], _ expected: String) throws {
            do {
                _ = try request.match(candidates)
                fatalError("不应写入：\(request.term)")
            } catch let issue as MusicMatchIssue {
                precondition(issue.status == expected)
            }
        }
        try checkIssue(key, [], "not_found")
        try checkIssue(key, [hits[0]], "not_found")
        try checkIssue(key, [hits[1]], "uncertain")
        try checkIssue(MusicSearchKey(title: "测试曲", artist: "甲"), hits, "uncertain")
        try checkIssue(MusicSearchKey(title: "测试曲", artist: "甲/乙", isrc: "BB1234567890"), hits, "uncertain")
        let alternate = CatalogSong(id: "7", title: "测试曲", artist: "乙/甲", album: "", market: "TW", isrc: "CC1234567890")
        try checkIssue(duet, hits + [alternate], "uncertain")
        let detail = """
        {"code":200,"result":{"name":"合集","trackCount":5,"tracks":[
          {"name":"测试曲","artists":[{"name":"甲"},{"name":"乙"}]},null,{"name":"无歌手"}]}}
        """
        let batch = try MusicBatch.netease(Data(detail.utf8), playlist: true)
        precondition(batch.name == "合集" && batch.missing == 2 && batch.sources.count == 3)
        guard case .song(let first) = batch.sources[0], case .invalid = batch.sources[1],
              case .invalid = batch.sources[2] else { fatalError("网易云缺项") }
        precondition(first.artist == "甲/乙")
        let shareDetail = #"{"code":200,"playlist":{"name":"通勤","tracks":[{"name":"测试曲","ar":[{"name":"甲"},{"name":"乙"}]}]}}"#
        let viaLink = try MusicBatch.netease(Data(shareDetail.utf8), playlist: true)
        guard viaLink.name == "通勤", case .song(let requested) = viaLink.sources.first else { fatalError("分享歌单") }
        let match = try requested.match(hits)
        precondition(match.id == "5")
        let unavailable = #"{"code":200,"result":{"tracks":[null,{"name":"歌曲","artists":[{"name":" "}]}]}}"#
        precondition((try? MusicBatch.netease(Data(unavailable.utf8), playlist: true)) == nil)
        precondition((try? MusicBatch.netease(Data(#"{"code":403}"#.utf8), playlist: true)) == nil)
        print("Music catalog checks passed")
    }
}
