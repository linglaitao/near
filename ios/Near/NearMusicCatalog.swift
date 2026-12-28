import Foundation

struct MusicFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// 分享页只提取类型和数字 ID。网络层从固定的 HTTPS 接口取元数据，不跟随用户提供的网址。
enum MusicSource {
    case song(MusicSearchKey)
    case store(String)
    case netease(String, playlist: Bool)
    case invalid(String, String)

    static func validID(_ s: String) -> Bool {
        s.allSatisfy { $0.isASCII && $0.isNumber } && (Int64(s) ?? 0) > 0
    }

    static func isShare(_ s: String) -> Bool {
        s.range(of: #"(?i)(?:^|https?://)(?:(?:y\.)?music\.163\.com|music\.apple\.com|itunes\.apple\.com|163cn\.tv)/"#,
                options: .regularExpression) != nil || s.contains("的单曲《")
    }

    /// 歌单分享卡的标题可能也是「A - B」。先从整段消息找链接，不把文案当成曲目。
    static func parsePlaylist(_ text: String) throws -> [MusicSource] {
        guard text.utf8.count <= 512 * 1024 else { throw MusicFailure("分享文本过长，请分批导入") }
        let links = try NSRegularExpression(
            pattern: #"(?i)(?:https?://|(?<![a-z0-9._@/-])(?:y\.)?music\.163\.com/)[^\s<>「」『』，。；！【】（）《》]+"#)
        let matches = links.matches(in: text, range: NSRange(text.startIndex..., in: text))
        if !matches.isEmpty {
            var found: String?
            for match in matches {
                guard let range = Range(match.range, in: text),
                      case let .netease(id, true) = parseLine(String(text[range])) else { continue }
                if let found, found != id { throw MusicFailure("一次请只发一张网易云歌单，尚未写入") }
                found = id
            }
            guard let found else {
                throw MusicFailure("没有识别到网易云歌单，请贴完整歌单链接或每行「歌名 - 歌手」的文本")
            }
            return [.netease(found, playlist: true)]
        }
        let rows = try parse(text)
        guard rows.contains(where: { if case .song = $0 { return true }; return false }) else {
            throw MusicFailure("没读到曲目，请贴网易云完整歌单链接或每行「歌名 - 歌手」的文本")
        }
        return rows
    }

    static func parse(_ text: String) throws -> [MusicSource] {
        guard text.utf8.count <= 512 * 1024 else { throw MusicFailure("分享文本过长，请分批导入") }
        let rows = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !rows.isEmpty, rows.count <= 5000 else { throw MusicFailure("请传 1 至 5000 行歌曲") }
        // 分享卡片的标题和网址常分两行。单个链接代表整张卡片，避免把说明误当成歌曲。
        let links = rows.filter { isShare($0) && $0.contains("/") }
        if links.count == 1 && !rows.contains(where: { !isShare($0) && separator($0) != nil }) {
            return [parseLine(links[0])]
        }
        return rows.map(parseLine)
    }

    private static func separator(_ line: String) -> Range<String.Index>? {
        line.range(of: #"\s+[-–—－]\s+"#, options: .regularExpression)
    }

    private static func parseLine(_ raw: String) -> MusicSource {
        let line = isShare(raw) && !raw.contains("://") && !raw.contains("的单曲《") ? "https://" + raw : raw
        let label = String(line.prefix(160))
        guard line.utf8.count <= 4096 else { return .invalid(label, "单行内容过长") }
        if let range = line.range(of: #"(?i)https?://[^\s<>「」『』，。]+"#, options: .regularExpression) {
            let link = String(line[range]).replacingOccurrences(of: "/#/", with: "/")
                .trimmingCharacters(in: CharacterSet(charactersIn: "）)]】>\"'！!.,;；"))
            let encoded = link.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed.union(CharacterSet(charactersIn: "%")))
            if let url = URLComponents(string: link) ?? encoded.flatMap({ URLComponents(string: $0) }),
               let host = url.host?.lowercased(),
               url.user == nil, url.password == nil {
                func value(_ name: String) -> String? { url.queryItems?.first { $0.name == name }?.value }
                let path = url.path.split(separator: "/")
                if ["music.apple.com", "itunes.apple.com"].contains(host) {
                    let last = String(path.last ?? "")
                    let id = path.contains("song") ? last : (value("i") ?? "")
                    if validID(id) { return .store(id) }
                    return .invalid(label, "请提供 Apple Music 单曲链接或带 i 参数的专辑链接")
                }
                if ["music.163.com", "y.music.163.com"].contains(host),
                   let part = path.last, ["song", "playlist"].contains(String(part)),
                   let id = value("id"), validID(id) {
                    return .netease(id, playlist: part == "playlist")
                }
            }
            if let shared = sharedSong(line) { return shared }
            return .invalid(label, "不支持该分享页，请用网易云完整链接或「歌名 - 歌手」")
        }
        if let shared = sharedSong(line) { return shared }
        let clean = line.replacingOccurrences(of: #"^\d+[.、)]\s+"#, with: "", options: .regularExpression)
        guard let sep = separator(clean) else {
            return .invalid(label, "请按「歌名 - 歌手」逐行输入，单独的歌名用 title")
        }
        return .song(MusicSearchKey(title: String(clean[..<sep.lowerBound]), artist: String(clean[sep.upperBound...])))
    }

    private static func sharedSong(_ text: String) -> MusicSource? {
        guard let head = text.range(of: "分享"), let mid = text.range(of: "的单曲《"),
              head.upperBound < mid.lowerBound, let end = text[mid.upperBound...].firstIndex(of: "》"),
              mid.upperBound < end else { return nil }
        return .song(MusicSearchKey(title: String(text[mid.upperBound..<end]),
                                    artist: String(text[head.upperBound..<mid.lowerBound])))
    }
}

enum MusicMatchIssue: LocalizedError {
    case notFound
    case uncertain(String)

    var errorDescription: String? {
        switch self {
        case .notFound: return "搜不到同名歌曲或指定版本"
        case .uncertain(let reason): return reason
        }
    }

    var status: String {
        switch self {
        case .notFound: return "not_found"
        case .uncertain: return "uncertain"
        }
    }
}

struct MusicSearchKey {
    let title: String
    let artist: String
    var isrc: String? = nil
    var term: String { artist.isEmpty ? title : "\(title) \(artist)" }

    // 保留 Live、伴奏、翻唱等版本字样。简繁体、全半角和排版空格不影响匹配。
    static func key(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let simplified = folded.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? folded
        return simplified.filter { !$0.isWhitespace }
    }

    func match(_ candidates: [CatalogSong]) throws -> CatalogSong {
        if let isrc, !isrc.isEmpty,
           let exact = candidates.first(where: { $0.isrc?.uppercased() == isrc.uppercased() }) { return exact }
        let name = Self.key(title)
        let singer = Self.key(artist)
        let names = candidates.filter { Self.key($0.title) == name }
        guard !names.isEmpty else { throw MusicMatchIssue.notFound }
        let matches: [CatalogSong]
        if singer.isEmpty {
            guard Set(names.map { Self.key($0.artist) }).count == 1 else {
                throw MusicMatchIssue.uncertain("有同名歌曲，请补充歌手或指定 Apple Music 单曲链接")
            }
            matches = names
        } else {
            // 只对齐分隔符和顺序，不能用包含原歌手的合唱版本替代独唱。
            let requested = Self.artists(artist)
            matches = names.filter { Self.key($0.artist) == singer ||
                (!requested.isEmpty && requested == Self.artists($0.artist)) }
        }
        guard let hit = matches.first else { throw MusicMatchIssue.uncertain("搜到同名歌曲，但歌手不匹配") }
        let recordings = Set(matches.compactMap { $0.isrc?.uppercased() }.filter { !$0.isEmpty })
        guard recordings.count <= 1, recordings.isEmpty || (isrc ?? "").isEmpty else {
            throw MusicMatchIssue.uncertain("同名歌曲存在不同的录音编号，无法确认版本")
        }
        return hit
    }

    private static func artists(_ text: String) -> Set<String> {
        Set(text.components(separatedBy: CharacterSet(charactersIn: "/、&＆,，")).map(key).filter { !$0.isEmpty })
    }
}

struct CatalogSong {
    let id: String
    let title: String
    let artist: String
    let album: String
    let market: String
    var isrc: String? = nil

    static func searchResults(_ data: Data, market: String) throws -> [CatalogSong] {
        struct Results: Decodable {
            struct Row: Decodable {
                let trackId: Int64?
                let trackName, artistName, collectionName, kind, isrc: String?
                let isStreamable: Bool?
            }
            let results: [Row]
        }
        return try JSONDecoder().decode(Results.self, from: data).results.compactMap { row in
            guard row.kind == "song", row.isStreamable != false, let id = row.trackId, id > 0,
                  let title = row.trackName, let artist = row.artistName else { return nil }
            return CatalogSong(id: String(id), title: title, artist: artist, album: row.collectionName ?? "",
                               market: market, isrc: row.isrc)
        }
    }
}

struct MusicBatch {
    let sources: [MusicSource]
    var name: String? = nil
    var missing = 0

    static func netease(_ data: Data, playlist: Bool) throws -> MusicBatch {
        struct Detail: Decodable {
            struct Track: Decodable {
                struct Artist: Decodable { let name: String? }
                let name, isrc: String?
                let artists, ar: [Artist]?
            }
            struct List: Decodable {
                let name: String?
                let trackCount: Int?
                let tracks: [Track?]?
            }
            let code: Int?
            let result, playlist: List?
            let songs: [Track?]?
        }
        let detail = try JSONDecoder().decode(Detail.self, from: data)
        let list = playlist ? (detail.result ?? detail.playlist) : nil
        guard detail.code == 200, let tracks = playlist ? list?.tracks : detail.songs, !tracks.isEmpty else {
            throw MusicFailure("网易云没有返回公开曲目（\(detail.code ?? 0)），请改贴每行「歌名 - 歌手」的文本")
        }
        guard tracks.count <= 5000 else { throw MusicFailure("歌单超过 5000 首，请分批导入") }
        let rows: [MusicSource] = tracks.map { track in
            let artists = (track?.artists ?? track?.ar ?? []).compactMap { $0.name?.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let name = track?.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
                  !artists.isEmpty, !artists.contains("") else {
                return .invalid(track?.name ?? "未知曲目", "网易云缺少曲名或歌手")
            }
            return .song(MusicSearchKey(title: name, artist: artists.joined(separator: "/"), isrc: track?.isrc))
        }
        guard rows.contains(where: { if case .song = $0 { return true }; return false }) else {
            throw MusicFailure("网易云没有公开完整的曲名和歌手，请改贴每行「歌名 - 歌手」的文本")
        }
        let reported = max(list?.trackCount ?? 0, rows.count)
        return MusicBatch(sources: rows, name: list?.name, missing: reported - rows.count)
    }
}
