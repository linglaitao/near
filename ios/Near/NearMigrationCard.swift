import SwiftUI
import UniformTypeIdentifiers

/// 通过系统选择器取得单个文件的授权，复制时不会把迁移包读进聊天、MCP 或 JS 堆。
struct NearMigrationCard: View {
    @ObservedObject private var engine = NearEngine.shared
    @ObservedObject private var permissions = EnginePermission.shared
    @State private var choosing = false
    @State private var selected: URL?
    @State private var confirm = false
    @State private var completed: URL?
    @State private var progress = 0.0
    @State private var status = ""
    @State private var copying: Task<Void, Never>?
    @State private var backingUp = false
    @State private var needsBackup = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("迁移鱼袋数据", systemImage: "shippingbox").font(.headline)
            Text("先在鱼袋把 near-migrate.tar.gz 存到「文件」。导入会重启引擎并备份现有 .dsh，原配置保留。")
            Text("当前权限档 · " + (permissions.currentValue.isEmpty ? permissions.defaultPreset : permissions.currentValue))
            Text("需要访问 Near 的 .dsh 时，可在聊天权限菜单选择引擎提供的 danger-full-access。此档仅适用于 Near，无法解锁另一个 App 的私有目录。")
            if let copying {
                ProgressView(value: progress)
                Button("取消复制") { copying.cancel() }
            } else {
                Button("从「文件」导入迁移包") { choosing = true }
                    .disabled(backingUp || engine.phase != .running)
            }
            if !status.isEmpty { Text(status).textSelection(.enabled) }
            if let completed {
                if needsBackup && !backingUp {
                    Button("重试备份并重启引擎") { backup(for: completed) }
                        .disabled(engine.phase != .running)
                }
            }
        }
        .font(.caption).foregroundStyle(Palette.ink)
        .padding(16).contentCard(radius: 20)
        .sheet(isPresented: $choosing, onDismiss: { confirm = selected != nil }) {
            AttachmentPicker(types: [.archive, .data], asCopy: false, multiple: false) { urls in
                choosing = false
                selected = urls.first
            }.ignoresSafeArea()
        }
        .confirmationDialog("复制迁移包并备份当前配置？", isPresented: $confirm, titleVisibility: .visible) {
            Button("备份并导入") { if let url = selected { begin(url) } }
            Button("取消", role: .cancel) { selected = nil }
        } message: {
            Text("请留足空间并保持 Near 在前台。复制完成后会短暂断开引擎。只暂存压缩包，不自动解压或覆盖当前数据。")
        }
    }

    @MainActor private func begin(_ source: URL) {
        guard copying == nil, !backingUp else { return }
        selected = nil
        completed = nil
        needsBackup = false
        progress = 0
        status = "正在读取文件…"
        let workspace = URL(fileURLWithPath: engine.workspacePath, isDirectory: true)
        copying = Task { @MainActor in
            defer { copying = nil }
            do {
                let file = try await MigrationStream.copy(source, workspace: workspace) { fraction in
                    Task { @MainActor in progress = fraction }
                }
                completed = file
                needsBackup = true
                backup(for: file)
            } catch is CancellationError {
                status = "已取消，原文件保留"
            } catch {
                status = "复制失败 · " + error.localizedDescription
            }
        }
    }

    @MainActor private func backup(for file: URL) {
        let relative = "workspace/" + file.deletingLastPathComponent().lastPathComponent + "/" + file.lastPathComponent
        status = "已暂存至 " + relative
        guard AppStore.shared?.busy != true, NearJobs.shared.runningCount == 0,
              !NearPluginImport.shared.busy, engine.phase == .running else {
            status += "。有任务运行或引擎未就绪，尚未备份，请勿解包。"
            return
        }
        backingUp = true
        status += "。正在备份当前 .dsh…"
        let name = "dsh-" + UUID().uuidString
        engine.restartWhenStopped(backupName: name) { result in
            Task { @MainActor in
                backingUp = false
                switch result {
                case .success:
                    needsBackup = false
                    status = "已备份到 near-engine/backups/" + name + "。迁移包在 " + relative + "，尚未解压。"
                case .failure(let error):
                    status = "迁移包在 " + relative + "。备份或重启未完成，请勿解包 · " + error.localizedDescription
                }
            }
        }
    }
}

private enum MigrationStream {
    static func copy(_ source: URL, workspace: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        guard source.lastPathComponent.lowercased().hasSuffix(".tar.gz") else {
            throw EngineStateFailure("请选择 tar.gz 迁移包")
        }
        var coordinationError: NSError?
        var result: Result<URL, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { local in
            result = Result {
                let info = try local.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size > 18 else {
                    throw EngineStateFailure("迁移包为空或不是普通文件")
                }
                let fm = FileManager.default
                let folder = workspace.appendingPathComponent("migration-" + UUID().uuidString, isDirectory: true)
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                let part = folder.appendingPathComponent(".partial")
                let target = folder.appendingPathComponent("near-migrate.tar.gz")
                var done = false
                defer { if !done { try? fm.removeItem(at: part) } }
                let input = try FileHandle(forReadingFrom: local)
                defer { try? input.close() }
                guard fm.createFile(atPath: part.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
                let output = try FileHandle(forWritingTo: part)
                defer { try? output.close() }
                var copied = 0
                var last = -1
                while let bytes = try input.read(upToCount: 2 * 1024 * 1024), !bytes.isEmpty {
                    try Task.checkCancellation()
                    guard copied != 0 || bytes.starts(with: [0x1f, 0x8b, 0x08]) else {
                        throw EngineStateFailure("迁移包缺少 gzip 文件头")
                    }
                    try output.write(contentsOf: bytes)
                    copied += bytes.count
                    let percent = copied * 100 / size
                    if percent != last { last = percent; progress(Double(percent) / 100) }
                }
                guard copied == size else { throw EngineStateFailure("源文件大小已变化，请重新选择") }
                try Task.checkCancellation()
                try output.synchronize()
                try output.close()
                try fm.moveItem(at: part, to: target)
                done = true
                return target
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }
}
