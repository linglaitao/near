import Foundation

/// MCP 每次最多等 20 秒。短任务直接交付结果，长任务在进程内按顺序继续，
/// 用随机 import_id 查询、翻页和停止。不会在重启后重放未完成的写操作。
@MainActor
final class AppleMusicJob {
    private static var recent: [AppleMusicJob] = []
    private let id = UUID().uuidString
    private var task: Task<Void, Never>?
    private var state = "running"
    private var errorMessage: String?
    private var playlist: String?
    private var total = 0
    private var missing = 0
    private var rows: [MusicReceipt] = []

    static func start(_ args: NearArgs, reply: NearReply, playlistImport: Bool = false) async throws {
        try NearMusicImport.check(reply)
        if let active = recent.first(where: { $0.task != nil }) {
            throw MusicFailure("正在导入另一批 Apple Music 歌曲，请先查原任务进度或等待完成，未启动新任务（\(active.rows.count)/\(active.total)）")
        }
        let job = AppleMusicJob()
        recent = Array(recent.suffix(3)) + [job]
        job.task = Task { await job.execute(args, playlistImport: playlistImport) }
        await job.respond(reply, offset: 0, initial: true)
    }

    static func status(_ id: String, args: NearArgs, reply: NearReply) async throws {
        guard let job = recent.first(where: { $0.id == id }) else {
            throw MusicFailure("请传本次导入返回的 import_id。仅保留本次启动最近 4 批回执，请勿盲目重复导入")
        }
        let start = args.raw["offset"] == nil ? 0 : args.int("offset")
        guard let offset = start, args.num("offset") == nil || args.num("offset") == Double(offset),
              (0...job.rows.count).contains(offset) else { throw MusicFailure("offset 请沿用回执的 next_offset") }
        if args.flag("cancel") == true { job.cancel() }
        await job.respond(reply, offset: offset, initial: false)
    }

    private func cancel() {
        guard let active = task else { return }
        active.cancel()
        // 系统授权框、媒体库 XPC 可能不响应 Task.cancel()。释放串行入口，旧任务
        // 即使收到迟到的回调，也会在下一次写入和记录结果前检查取消状态。
        task = nil
        state = "cancelled"
        errorMessage = "已停止后续写入，正在进行的系统操作可能已生效，请在音乐 App 核对"
    }

    private nonisolated static func prepare(_ args: NearArgs, playlistImport: Bool) async throws -> MusicBatch {
        guard args.str("path") == nil, args.flag("move") != true else {
            throw MusicFailure("不能将本地文件上传到 Apple Music，请传曲名、歌手或分享内容")
        }
        let fields = ["title", "text", "url", "store_id"].filter { args.str($0) != nil }
        guard fields.count == 1 else { throw MusicFailure("title、text、url、store_id 请选择一种输入") }
        if let id = args.str("store_id") {
            guard MusicSource.validID(id) else { throw MusicFailure("请传真实的 Apple Music 歌曲数字 ID 字符串") }
            return MusicBatch(sources: [.store(id)])
        }
        if let title = args.str("title") {
            return MusicBatch(sources: [.song(MusicSearchKey(title: title, artist: args.str("artist") ?? "",
                                                            isrc: args.str("isrc")))])
        }
        let text = args.str("text") ?? args.str("url") ?? ""
        let sources = try playlistImport ? MusicSource.parsePlaylist(text) : MusicSource.parse(text)
        if sources.count == 1, case let .netease(id, true) = sources[0] {
            return try await AppleMusicSearch.netease(id: id, playlist: true)
        }
        return MusicBatch(sources: sources)
    }

    private func execute(_ args: NearArgs, playlistImport: Bool) async {
        defer { task = nil }
        do {
            let batch = try await Self.prepare(args, playlistImport: playlistImport)
            try Task.checkCancellation()
            total = batch.sources.count
            missing = batch.missing
            let libraryOnly = args.flag("library_only") == true
            guard !libraryOnly || args.str("playlist") == nil else {
                throw MusicFailure("library_only=true 与 playlist 不能同时指定")
            }
            if !libraryOnly {
                playlist = args.str("playlist") ?? batch.name ?? (playlistImport || total > 1 ? "Near 导入" : nil)
                if let playlist, playlist.isEmpty || playlist.utf8.count > 240 ||
                    playlist.rangeOfCharacter(from: .controlCharacters) != nil {
                    throw MusicFailure("歌单名须为 1 至 240 字节且无控制字符，请用 playlist 指定名称")
                }
            }
            let writer = AppleMusicWriter(playlist: playlist)
            var authorized = false
            for source in batch.sources {
                try Task.checkCancellation()
                if case let .invalid(label, message) = source {
                    rows.append(MusicReceipt(input: label, reason: message))
                    continue
                }
                if !authorized {
                    try await NearMusicLibrary.ensureWriteAccess()
                    try Task.checkCancellation()
                    authorized = true
                }
                let row = await writer.process(source, index: rows.count + 1)
                try Task.checkCancellation()
                rows.append(row)
            }
            state = "finished"
        } catch {
            if Task.isCancelled { cancel(); return }
            state = "failed"
            errorMessage = error.localizedDescription
        }
    }

    private func respond(_ reply: NearReply, offset: Int, initial: Bool) async {
        // 不占用主线程。首次尽量等到最终结果，续查在没有新行时短暂等待。
        for _ in 0..<50 {
            guard reply.isPending, !Task.isCancelled else {
                if initial { cancel() }
                return
            }
            if task == nil || (!initial && rows.count >= offset + 5) { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        let end = min(offset + 20, rows.count)
        let counts = Dictionary(grouping: rows, by: \.status).mapValues(\.count)
        let confirmed = ["added", "existing", "verified"].reduce(0) { $0 + (counts[$1] ?? 0) }
        var report: [String: Any] = [
            "source": "apple_music", "import_id": id, "state": state, "total": total, "processed": rows.count,
            "added_count": counts["added"] ?? 0, "confirmed_count": confirmed, "counts": counts,
            "not_found_count": counts["not_found"] ?? 0, "uncertain_count": counts["uncertain"] ?? 0,
            "offset": offset, "results": rows[offset..<end].map(\.json)
        ]
        if let playlist {
            report["playlist"] = playlist
            report["playlist_counts"] = Dictionary(grouping: rows.compactMap(\.playlistStatus), by: { $0 }).mapValues(\.count)
        }
        if missing > 0 {
            report["source_missing"] = missing
            report["source_warning"] = "网易云另有 \(missing) 首未公开明细，未导入。可补贴缺失的「歌名 - 歌手」"
        }
        if let errorMessage { report["error"] = errorMessage }
        if end < rows.count || task != nil {
            report["next_offset"] = end
            report["next"] = "直接调 device(name=\"music_import_status\", args={\"import_id\":\"\(id)\",\"offset\":\(end)}) 续查，勿重新提交。累计计数以最后一页为准"
        } else if state == "finished" {
            report["next"] = "按 added_count 报告新增，另报已有、重复和歌单结果。汇总各页未找到、存疑、未确认和失败的曲目及原因，勿重新提交"
        }
        if total == 1, let song = rows.first?.song { report["store_id"] = song.id }
        let failed = state == "failed" || (state == "finished" && end == rows.count && confirmed == 0)
        reply(NearSupport.jsonText(report), failed)
    }
}
