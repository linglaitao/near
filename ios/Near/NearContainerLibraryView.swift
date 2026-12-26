import SwiftUI
import UniformTypeIdentifiers

struct NearContainerLibraryView: View {
    typealias Container = NearWorseQuery.Container
    let containers: [Container]
    @ObservedObject private var library = NearBackupLibrary.shared
    @AppStorage("near.sandbox.scanOnLaunch") private var scanOnLaunch = false
    @AppStorage("near.sandbox.storeArtwork") private var artwork = false
    @State private var listings: [String: NearStoreCatalog.Listing] = [:]
    @State private var selected: Set<String> = []
    @State private var query = ""
    @State private var page = 0
    @State private var picking = false
    @State private var owner: Container?
    @State private var confirm = false
    @State private var errorText: String?
    @State private var progress = ""
    @State private var job: Task<Void, Never>?
    @State private var output: NearExportedBackup?
    private let pageSize = 20

    private var chosen: [NearBackupFolder] { library.folders.filter { selected.contains($0.id) } }

    var body: some View {
        VStack(spacing: 12) {
            preferences
            backup
            if !containers.isEmpty { catalog }
        }
        .font(VisualTheme.isStudio ? .studio() : .subheadline)
        .foregroundStyle(Palette.ink)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            defer { owner = nil }
            do {
                let folder = try NearBackupFolder.picked(result.get(), owner: owner)
                library.add(folder)
                selected = selected.intersection(Set(library.folders.map(\.id)))
                selected.insert(folder.id)
                errorText = nil
            } catch {
                errorText = error.localizedDescription
            }
        }
        .confirmationDialog("导出 \(chosen.count) 个目录？", isPresented: $confirm, titleVisibility: .visible) {
            Button("生成未加密 ZIP") { export(chosen) }
            Button("取消", role: .cancel) {}
        } message: {
            Text(chosen.map { $0.title + " · " + $0.folderName }.joined(separator: "\n")
                 + "\n包括子目录与隐藏文件，可能含个人信息。请在分享面板选择可信的保存位置。")
        }
        .sheet(item: $output) { archive in ActivityView(items: [archive.url]) }
        .onDisappear { job?.cancel() }
    }

    private var preferences: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("打开 App 时自动扫描一次")
                Spacer()
                NearSwitch(on: $scanOnLaunch).accessibilityLabel("启动时扫描")
            }
            Text("冷启动检查 Near 文稿和已授权目录，识别备份清单并重载本机索引。不会全盘扫，切回前台不会重复。")
                .font(.caption).foregroundStyle(Palette.inkMuted)
            Divider()
            HStack {
                Text("从 App Store 补全名称和图标")
                Spacer()
                NearSwitch(on: $artwork).accessibilityLabel("从 App Store 补全")
            }
            Text("开启后会将当前页的 App 包名发给 Apple 查询。无匹配时保留本地名称或标识。")
                .font(.caption).foregroundStyle(Palette.inkMuted)
        }
        .padding(16)
        .contentCard(radius: 18)
    }

    private var backup: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("文稿备份", systemImage: "archivebox").font(.headline)
                Spacer()
                Button(library.checking ? "检查中…" : "检查目录") { library.scan() }
                    .disabled(library.checking)
            }
            Text("只备份 Near 的 Documents 或你在「文件」中选取的目录。授权保存在本机，移除目录会忘记授权，原文件保留。")
                .font(.caption).foregroundStyle(Palette.inkMuted)
            if let date = library.checkedAt {
                Text("上次检查 \(date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(Palette.inkMuted)
            }
            ForEach(library.folders) { folder in
                Divider()
                HStack {
                    Button { toggle(folder.id) } label: {
                        HStack(spacing: 10) {
                            checkmark(folder.id)
                            if folder.bookmark == nil {
                                NearContainerIcon(title: folder.title, own: true)
                            } else {
                                Image(systemName: "folder.fill").frame(width: 40).foregroundStyle(Palette.iconGray)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(folder.title).lineLimit(2)
                                if let label = library.labels[folder.id] {
                                    Text("清单 · \(label.name) · \(label.bundleID)").font(.caption)
                                }
                                Text(folder.folderName).font(.caption).foregroundStyle(Palette.inkMuted)
                                if let status = library.status[folder.id] {
                                    Text(status).font(.caption2).foregroundStyle(Palette.inkMuted)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityValue(selected.contains(folder.id) ? "已选择" : "未选择")
                    if folder.bookmark != nil {
                        Button {
                            selected.remove(folder.id)
                            library.remove(folder.id)
                        } label: {
                            Image(systemName: "minus.circle").frame(width: 40, height: 44)
                        }.accessibilityLabel("移除 \(folder.folderName) 授权")
                    }
                }
                .buttonStyle(.plain)
                .disabled(job != nil)
            }
            if let errorText {
                Text(errorText).font(.caption).foregroundStyle(Palette.failDeep)
            }
            HStack {
                if let job {
                    ProgressView()
                    Text(progress).font(.caption)
                    Spacer()
                    Button("取消") { job.cancel() }
                } else {
                    Button { pick(nil) } label: { Label("添加目录", systemImage: "folder.badge.plus") }
                    Spacer()
                    exportButton
                }
            }
        }
        .padding(16)
        .contentCard(radius: 18)
    }

    private var exportButton: some View {
        Button("备份并导出 (\(chosen.count))") { confirm = true }
            .buttonStyle(.borderedProminent)
            .disabled(chosen.isEmpty || job != nil)
    }

    private var matches: [Container] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return containers }
        return containers.filter { item in
            [item.path, item.bundleID, title(item), item.kind].contains { $0.localizedCaseInsensitiveContains(text) }
        }
    }

    private var catalog: some View {
        let results = matches
        let last = max(0, results.count - 1) / pageSize
        let index = min(last, page)
        let items = Array(results.dropFirst(index * pageSize).prefix(pageSize))
        return VStack(alignment: .leading, spacing: 12) {
            Text("应用与容器 · \(results.count) / \(containers.count)").font(.headline)
            Text("选择当前 Near 可备份文稿。其他条目请点文件夹，为这条记录指定「文件」中可用的目录。绑定仅用于标记来源，无法证明目录归属。")
                .font(.caption).foregroundStyle(Palette.inkMuted)
            TextField("搜索名称、包名、插件或 UUID", text: $query)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onChange(of: query) { _ in page = 0 }
            if results.isEmpty { Text("没有匹配的记录").foregroundStyle(Palette.inkMuted) }
            ForEach(items) { item in
                Divider()
                row(item)
            }
            if last > 0 {
                HStack {
                    Button("上一页") { page = max(0, index - 1) }.disabled(index == 0)
                    Spacer()
                    Text("\(index + 1) / \(last + 1)").font(.caption)
                    Spacer()
                    Button("下一页") { page = index + 1 }.disabled(index == last)
                }
            }
            if !chosen.isEmpty { exportButton.frame(maxWidth: .infinity, alignment: .trailing) }
        }
        .padding(16)
        .contentCard(radius: 18)
        .task(id: artwork ? items.map(\.bundleID) : []) {
            guard artwork else { return }
            for item in items where item.kind == "App" && !item.isHome && !item.isOtherInstallation {
                guard !Task.isCancelled, artwork else { return }
                let id = item.bundleID
                if !id.isEmpty, listings[id] == nil, let listing = await NearStoreCatalog.shared.lookup(id) {
                    guard !Task.isCancelled, artwork else { return }
                    listings[id] = listing
                }
            }
        }
    }

    private func row(_ item: Container) -> some View {
        let name = title(item)
        let source = library.folders.first { item.isHome ? $0.bookmark == nil : $0.owner == item.name }
        return HStack(spacing: 10) {
            NearContainerIcon(title: name, own: item.isHome,
                              artwork: artwork ? listings[item.bundleID]?.artwork : nil)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).lineLimit(2).truncationMode(.middle)
                if !item.bundleID.isEmpty && item.bundleID != name {
                    Text(item.bundleID).lineLimit(1).truncationMode(.middle)
                        .font(.caption).foregroundStyle(Palette.inkMuted)
                }
                Text(item.kind + " · " + item.name).font(.system(.caption2, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(Palette.inkMuted)
                if item.isHome {
                    Text("当前安装 · Documents").font(.caption).foregroundStyle(Palette.inkSoft)
                } else if item.isOtherInstallation {
                    Text("同包名 · 非当前路径").font(.caption).foregroundStyle(Palette.warn)
                }
                if let source, source.bookmark != nil {
                    Text("已绑定 · \(source.folderName)").font(.caption).foregroundStyle(Palette.inkSoft)
                }
            }
            .textSelection(.enabled)
            Spacer(minLength: 0)
            Button {
                if let source { toggle(source.id) } else { pick(item) }
            } label: {
                Group {
                    if let source { checkmark(source.id) }
                    else { Image(systemName: "folder.badge.plus") }
                }
                .frame(width: 44, height: 44)
            }
            .disabled(job != nil)
            .accessibilityLabel(source == nil ? "为 \(name) 选择目录" : "选择 \(name) 备份")
            .accessibilityValue(source.map { selected.contains($0.id) ? "已选择" : "未选择" } ?? "")
        }
    }

    private func title(_ item: Container) -> String {
        if !item.isHome, item.appName.isEmpty || item.appName == item.bundleID {
            if let label = library.labels.values.first(where: { $0.bundleID == item.bundleID }) {
                return label.name
            }
            if artwork, let listing = listings[item.bundleID] { return listing.title }
        }
        return item.displayTitle
    }

    private func checkmark(_ id: String) -> some View {
        Image(systemName: selected.contains(id) ? "checkmark.circle.fill" : "circle")
            .font(.title3).foregroundStyle(selected.contains(id) ? Palette.blue : Palette.iconGray)
    }

    private func toggle(_ id: String) {
        if !selected.insert(id).inserted { selected.remove(id) }
    }

    private func pick(_ item: Container?) {
        owner = item
        if let item { owner?.appName = title(item) }
        picking = true
    }

    private func export(_ sources: [NearBackupFolder]) {
        guard job == nil else { return }
        errorText = nil
        progress = "准备备份…"
        job = Task { @MainActor in
            defer { job = nil }
            do {
                let result = try await NearBackupArchive.export(sources) { index in
                    guard !Task.isCancelled else { return }
                    progress = index < sources.count ? "复制 \(index + 1) / \(sources.count)" : "正在压缩…"
                }
                try Task.checkCancellation()
                output = result
            } catch {
                if !Task.isCancelled { errorText = "备份未完成 · " + error.localizedDescription }
            }
        }
    }
}
