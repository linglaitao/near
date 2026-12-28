import SwiftUI
import MediaPlayer

struct StudioMusic: View {
    @State private var query = ""
    @State private var tracks: [Track] = []
    @State private var status = "Apple Music 资料库"
    @State private var loading = false

    private struct Track: Identifiable {
        let id: UInt64
        let title: String
        let artist: String
    }

    private func libraryTracks(_ limit: Int) async -> [Track] {
        await Task.detached(priority: .userInitiated) {
            (MPMediaQuery.songs().items ?? []).prefix(limit).map {
                Track(id: $0.persistentID, title: $0.title ?? "未知曲名", artist: $0.artist ?? "")
            }
        }.value
    }

    var body: some View {
        VStack(spacing: 4) {
            Text(status).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                .foregroundStyle(Color(hex: 0x90F3E1)).background(Color(hex: 0x211A39))
            HStack(spacing: 4) {
                Button("▶", action: playQueue)
                Button("Ⅱ") { NearMusicLibrary.player.pause() }
                Button("▶▶") {
                    NearLocalPlayer.shared.stop()
                    NearMusicLibrary.player.skipToNextItem()
                }
                TextField("搜索资料库", text: $query).onSubmit(load)
                    .padding(4).background(StudioPanel(recessed: true))
                Button("查找", action: load)
            }.buttonStyle(.bordered)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(tracks) { track in
                        Button {
                            Task { @MainActor in
                                guard let item = await NearMusicLibrary.itemOffMain(persistentID: track.id) else {
                                    status = "资料库中已找不到这首歌"; return
                                }
                                let player = NearMusicLibrary.player
                                NearLocalPlayer.shared.stop()
                                player.setQueue(with: MPMediaItemCollection(items: [item]))
                                player.play()
                                status = "已请求播放 · " + track.title
                            }
                        } label: {
                            Text("▶  " + track.title + " · " + track.artist)
                                .lineLimit(1).padding(5).frame(maxWidth: .infinity, alignment: .leading)
                                .background(StudioPanel(fill: StudioPalette.ocean))
                        }
                    }
                }
            }
        }.padding(5)
        .accessibilityElement(children: .contain)
    }

    private func playQueue() {
        Task { @MainActor in
            guard await NearMusicLibrary.ensureAccess() else { status = "需要音乐资料库权限"; return }
            if NearMusicLibrary.player.nowPlayingItem == nil {
                let queue = await Task.detached(priority: .userInitiated) {
                    let items = MPMediaQuery.songs().items ?? []
                    return items.isEmpty ? nil : MPMediaItemCollection(items: items)
                }.value
                guard let queue else { status = "资料库没有歌曲"; return }
                NearMusicLibrary.player.setQueue(with: queue)
            }
            NearLocalPlayer.shared.stop()
            NearMusicLibrary.player.play()
            status = "已请求播放"
        }
    }

    private func load() {
        guard !loading else { return }
        loading = true
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            defer { loading = false }
            guard await NearMusicLibrary.ensureAccess() else { status = "需要音乐资料库权限"; return }
            if keyword.isEmpty {
                tracks = await libraryTracks(30)
            } else {
                let result = await NearMusicLibrary.searchOffMain(keyword, limit: 30)
                tracks = result.compactMap {
                    guard let raw = $0["persistent_id"] as? String, let id = UInt64(raw) else { return nil }
                    return Track(id: id, title: $0["title"] as? String ?? "未知曲名", artist: $0["artist"] as? String ?? "")
                }
            }
            status = tracks.isEmpty ? "资料库中没有匹配歌曲" : "\(tracks.count) 首 · 点曲目播放"
        }
    }
}
