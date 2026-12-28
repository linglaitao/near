// macOS: swiftc ios/Near/NearMusicCatalog.swift tools/test-music-catalog.swift -o /tmp/near-music-test && /tmp/near-music-test
// 只跑解析和匹配，不联网、不访问或修改媒体库。
import Foundation

@main
enum TestMusicCatalog {
    static func main() throws {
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
        let detail = """
        {"code":200,"result":{"name":"合集","trackCount":5,"tracks":[
          {"name":"测试曲","artists":[{"name":"甲"},{"name":"乙"}]},null,{"name":"无歌手"}]}}
        """
        let batch = try MusicBatch.netease(Data(detail.utf8), playlist: true)
        precondition(batch.name == "合集" && batch.missing == 2 && batch.sources.count == 3)
        guard case .song(let first) = batch.sources[0], case .invalid = batch.sources[1],
              case .invalid = batch.sources[2] else { fatalError("网易云缺项") }
        precondition(first.artist == "甲/乙")
        precondition((try? MusicBatch.netease(Data(#"{"code":403}"#.utf8), playlist: true)) == nil)
        print("Music catalog checks passed")
    }
}
