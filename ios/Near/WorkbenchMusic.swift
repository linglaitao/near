import SwiftUI

@MainActor
struct WorkbenchMusic: View {
    @ObservedObject private var player = NearLocalPlayer.shared
    @State private var index = NearMusicIndex()
    @State private var selection: String?
    @State private var revision = UUID()
    @State private var errorMessage = ""
    @State private var newName = ""
    @State private var creating = false
    @State private var pending: Deletion?

    private enum Deletion: Identifiable {
        case file(NearLocalTrack)
        case playlist(String)
        var id: String {
            switch self {
            case .file(let track): return track.id
            case .playlist(let name): return name
            }
        }
    }

    var body: some View {
        List {
            if let song = player.current {
                Section(player.playing ? "正在播放" : "已暂停") {
                    Text(song.title).font(.headline)
                    HStack {
                        control("prev", "backward.end.fill", "上一首")
                        Spacer()
                        control(player.playing ? "pause" : "play", player.playing ? "pause.fill" : "play.fill",
                                player.playing ? "暂停" : "播放")
                        Spacer()
                        control("next", "forward.end.fill", "下一首")
                        Spacer()
                        control("stop", "stop.fill", "停止")
                    }.buttonStyle(.borderless)
                }
            }
            if !errorMessage.isEmpty || !player.errorMessage.isEmpty {
                Text(errorMessage.isEmpty ? player.errorMessage : errorMessage).foregroundStyle(.red)
            }
            Section {
                Picker("歌单", selection: $selection) {
                    Text("全部歌曲").tag(nil as String?)
                    ForEach(index.playlists.keys.sorted(), id: \.self) { name in
                        Text(name).tag(Optional(name))
                    }
                }
                Button("新建歌单") { newName = ""; creating = true }
                if let selection {
                    Button("删除歌单", role: .destructive) { pending = .playlist(selection) }
                }
            }
            let songs = (try? index.songs(in: selection)) ?? []
            Section {
                if songs.isEmpty {
                    Text(selection == nil ? "把音频放入工作区，或提供有权使用的 HTTPS 音频直链，然后让 Near 加歌。"
                         : "歌单还是空的。到「全部歌曲」点曲目旁的菜单加入歌曲。")
                        .foregroundStyle(.secondary)
                }
                ForEach(songs) { song in
                    HStack {
                        Button {
                            guard let start = songs.firstIndex(where: { $0.id == song.id }) else { return }
                            do { try player.play(songs, from: start); errorMessage = "" }
                            catch { errorMessage = error.localizedDescription }
                        } label: {
                            HStack {
                                Image(systemName: player.current?.id == song.id && player.playing ? "waveform" : "play.circle")
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(song.title).lineLimit(2)
                                    Text([song.artist, song.format.uppercased(), "\(song.seconds) 秒"]
                                        .filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        menu(song)
                    }
                }
            } header: {
                Text("\(songs.count) 首")
            } footer: {
                Text("歌曲和歌单仅保存在本机 Near 中。可从曲目菜单分享文件或另存到「文件」。")
            }
        }
        .navigationTitle("Near 音乐")
        .onReceive(NotificationCenter.default.publisher(for: NearMusicStore.changed).receive(on: DispatchQueue.main)) { _ in
            revision = UUID()
        }
        .task(id: revision) { await reload() }
        .refreshable { await reload() }
        .alert("新建歌单", isPresented: $creating) {
            TextField("歌单名称", text: $newName)
            Button("取消", role: .cancel) {}
            Button("创建") { edit(newName.trimmingCharacters(in: .whitespacesAndNewlines), .create) }
        }
        .confirmationDialog("确认删除", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { action in
            switch action {
            case .file(let song):
                Button("删除「\(song.title)」的本地文件，并从所有歌单移除", role: .destructive) {
                    Task {
                        do {
                            try await NearMusicStore.shared.deleteTrack(song.id)
                            player.didDelete(song.id)
                        } catch { errorMessage = error.localizedDescription }
                    }
                }
            case .playlist(let name):
                Button("删除「\(name)」，保留所有歌曲", role: .destructive) { edit(name, .deletePlaylist) }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func control(_ action: String, _ icon: String, _ title: String) -> some View {
        Button { errorMessage = ""; player.perform(action) } label: {
            Image(systemName: icon).frame(minWidth: 40, minHeight: 36).accessibilityLabel(title)
        }
    }

    private func menu(_ song: NearLocalTrack) -> some View {
        Menu {
            ShareLink(item: song.url) { Label("分享音频", systemImage: "square.and.arrow.up") }
            let available = index.playlists.keys.sorted().filter { index.playlists[$0]?.contains(song.id) != true }
            if !available.isEmpty {
                Menu("加入歌单") {
                    ForEach(available, id: \.self) { name in
                        Button(name) { edit(name, .append(song.id)) }
                    }
                }
            }
            if let selection {
                Button("从歌单移除") { edit(selection, .remove(song.id)) }
            }
            Button("删除本地文件", role: .destructive) { pending = .file(song) }
        } label: {
            Image(systemName: "ellipsis.circle").frame(width: 40, height: 40)
        }.accessibilityLabel("管理「\(song.title)」")
    }

    private func edit(_ playlist: String, _ operation: NearMusicStore.Edit) {
        Task {
            do { _ = try await NearMusicStore.shared.edit(playlist, operation) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    private func reload() async {
        do {
            let snapshot = try await NearMusicStore.shared.read()
            guard !Task.isCancelled else { return }
            index = snapshot
            if let selection, snapshot.playlists[selection] == nil { self.selection = nil }
            errorMessage = ""
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }
}
