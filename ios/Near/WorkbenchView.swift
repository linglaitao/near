import SwiftUI
import Foundation

struct WorkbenchView: View {
    @ObservedObject var store: AppStore
    let context: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var browser = false
    @State private var inspect: ToolLine?

    private var changes: [ToolLine] {
        store.items.reversed().compactMap { item -> ToolLine? in
            guard case .tool(let line) = item else { return nil }
            let name = line.text.components(separatedBy: " · ")[0].lowercased()
            let writes = ["write", "edit", "patch", "replace", "delete", "move", "rename", "修改", "写入"]
            let shell = ["bash", "shell", "terminal", "pwsh"].contains { name.contains($0) }
            let command = line.command.lowercased()
            let mutation = [">", "sed -i", "mv ", "cp ", "rm ", "mkdir ", "apply_patch", "write_text", "writefile"]
            return (!name.contains("todo") && writes.contains(where: { name.contains($0) })) ||
                (shell && mutation.contains(where: { command.contains($0) })) ? line : nil
        }
    }

    private var files: [ReplyFile] {
        store.items.flatMap { item -> [ReplyFile] in
            if case .msg(let message) = item { return message.replyFiles }
            return []
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section(store.sessionName) {
                    NavigationLink {
                        WorkbenchTerminal(owner: store.sessionId)
                            .id(store.sessionId)
                    } label: { Label("终端", systemImage: "terminal") }
                    NavigationLink {
                        WorkspaceFiles(directory: URL(fileURLWithPath: NearEngine.shared.workspacePath, isDirectory: true),
                                       attachments: files)
                    } label: { Label("文件", systemImage: "folder") }
                    NavigationLink {
                        WorkbenchMusic()
                    } label: { Label("音乐", systemImage: "music.note.list") }
                    Button { browser = true } label: { Label("浏览器", systemImage: "globe") }
                    NavigationLink {
                        List {
                            Section("当前会话已加载的写入和改动记录") {
                                let lines = changes
                                if lines.isEmpty { Text("暂未找到改动记录") }
                                ForEach(lines) { line in
                                    Button { inspect = line } label: {
                                        VStack(alignment: .leading, spacing: 5) {
                                            Text(line.text).lineLimit(2)
                                            Text(line.style == .failed ? "失败" : line.style == .running ? "执行中" : "已完成")
                                                .font(.caption).foregroundStyle(.secondary)
                                            if !line.result.isEmpty {
                                                Text(line.result).font(.caption.monospaced()).lineLimit(4)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .navigationTitle("改动")
                        .sheet(item: $inspect) { ToolInspector(line: $0, cwd: store.currentWorkspace) }
                    } label: { Label("改动", systemImage: "doc.badge.ellipsis") }
                    Button(action: context) {
                        VStack(alignment: .leading, spacing: 5) {
                            Label("上下文", systemImage: "chart.pie")
                            Text(store.usageDetail.contextLine).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("工作台")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        .tint(Palette.ink)
        .fullScreenCover(isPresented: $browser) { BrowserFullView(close: { browser = false }) }
    }
}

private struct WorkspaceFiles: View {
    let directory: URL
    var attachments: [ReplyFile] = []
    @State private var entries: [URL] = []
    @State private var error = ""

    var body: some View {
        List {
            if !attachments.isEmpty {
                Section("会话附件") {
                    ForEach(attachments) { ReplyFileCard(file: $0) }
                }
            }
            Section(directory.lastPathComponent) {
                if !error.isEmpty { Text(error) }
                if error.isEmpty && entries.isEmpty { Text("文件夹为空") }
                ForEach(entries.filter(\.hasDirectoryPath), id: \.self) { url in
                    NavigationLink {
                        WorkspaceFiles(directory: url)
                    } label: { Label(url.lastPathComponent, systemImage: "folder") }
                }
                ForEach(entries.filter { !$0.hasDirectoryPath }, id: \.self) { url in
                    ReplyFileCard(file: ReplyFile(name: url.lastPathComponent,
                        image: ["png", "jpg", "jpeg", "webp", "heic", "gif"].contains(url.pathExtension.lowercased()),
                        encoded: nil, location: url.path))
                }
            }
        }
        .navigationTitle("文件")
        .task { await reload() }
        .refreshable { await reload() }
    }

    private func reload() async {
        do {
            entries = try await Self.list(directory)
            error = ""
        } catch {
            entries = []
            self.error = error.localizedDescription
        }
    }

    private static func list(_ folder: URL) async throws -> [URL] {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NearEngine.shared.workspacePath).resolvingSymlinksInPath()
        let path = folder.resolvingSymlinksInPath().path
        guard path == root.path || path.hasPrefix(root.path + "/") else { throw CocoaError(.fileReadNoPermission) }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        return try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
            .compactMap { url -> URL? in
                guard let info = try? url.resourceValues(forKeys: keys), info.isSymbolicLink != true,
                      info.isDirectory == true || info.isRegularFile == true else { return nil }
                return URL(fileURLWithPath: url.path, isDirectory: info.isDirectory == true)
            }
            .sorted { a, b in
                if a.hasDirectoryPath != b.hasDirectoryPath { return a.hasDirectoryPath }
                return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
            }
    }
}
