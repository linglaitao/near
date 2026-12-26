import Foundation
import Combine

// 索引里的路径只能作标签。真正的来源只有 Near 文稿和系统文件选择器返回的目录。
struct NearBackupFolder: Codable, Identifiable, Sendable {
    let id: String
    let title: String
    let folderName: String
    let bundleID: String
    let owner: String?
    let bookmark: Data?

    static var documents: Self {
        Self(id: "documents", title: NearWorseQuery.currentAppName, folderName: "Documents",
             bundleID: NearWorseQuery.currentBundleID, owner: nil, bookmark: nil)
    }

    static func picked(_ url: URL, owner: NearWorseQuery.Container?) throws -> Self {
        guard url.isFileURL, url.startAccessingSecurityScopedResource() else {
            throw NearBackupError("未获目录授权，请在「文件」中重新选择。")
        }
        defer { url.stopAccessingSecurityScopedResource() }
        let bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        return Self(id: UUID().uuidString, title: owner?.displayTitle ?? url.lastPathComponent,
                    folderName: url.lastPathComponent, bundleID: owner?.bundleID ?? "",
                    owner: owner?.name, bookmark: bookmark)
    }

    func read<T>(_ body: (URL) throws -> T) throws -> T {
        let url: URL
        if let bookmark {
            var stale = false
            url = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale)
            guard !stale, url.isFileURL, url.startAccessingSecurityScopedResource() else {
                throw NearBackupError("授权已失效，请移除后重新选择目录。")
            }
        } else {
            guard id == Self.documents.id else { throw NearBackupError("无效的备份来源。") }
            url = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                             appropriateFor: nil, create: false)
        }
        defer { if bookmark != nil { url.stopAccessingSecurityScopedResource() } }
        return try NearBackupArchive.coordinated(url) { root in
            let info = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard info.isDirectory == true, info.isSymbolicLink != true else {
                throw NearBackupError("请选择实际文件夹，不能使用符号链接。")
            }
            return try body(root)
        }
    }
}

struct NearBackupError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

// 仅将用户所选备份目录根部的明文 plist 当作标签。清单内的路径不参与文件访问。
struct NearBackupLabel: Sendable {
    let bundleID: String
    let name: String

    static func read(in root: URL) -> Self? {
        let file = root.appendingPathComponent("manifest.plist")
        guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, (1...524_288).contains(size),
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: size), data.count == size,
              let record = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        else { return nil }
        let local = record["format"] as? String == "near.documents.v1"
        guard local || (record["Complete"] as? Bool == true),
              let id = record[local ? "bundleID" : "BundleID"] as? String,
              let name = record[local ? "displayName" : "DisplayName"] as? String,
              id.contains("."), id.count <= 255, !name.isEmpty, name.count <= 120,
              (name + id).rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return Self(bundleID: id, name: name)
    }
}

@MainActor
final class NearBackupLibrary: ObservableObject {
    static let shared = NearBackupLibrary()
    private static let key = "near.backup.folders.v1"
    @Published private(set) var folders: [NearBackupFolder] = [.documents]
    @Published private(set) var status: [String: String] = [:]
    @Published private(set) var labels: [String: NearBackupLabel] = [:]
    @Published private(set) var checkedAt: Date?
    @Published private(set) var checking = false
    private var work: Task<Void, Never>?

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? PropertyListDecoder().decode([NearBackupFolder].self, from: data) {
            folders += saved.filter { $0.bookmark != nil }
        }
    }

    func add(_ folder: NearBackupFolder) {
        guard folder.bookmark != nil else { return }
        folders.removeAll { $0.bookmark == folder.bookmark || (folder.owner != nil && $0.owner == folder.owner) }
        folders.append(folder)
        save()
    }

    func remove(_ id: String) {
        folders.removeAll { $0.id == id && $0.bookmark != nil }
        save()
    }

    private func save() {
        let external = folders.filter { $0.bookmark != nil }
        UserDefaults.standard.set(try? PropertyListEncoder().encode(external), forKey: Self.key)
        work?.cancel()
        status = [:]
        labels = [:]
        checkedAt = nil
        checking = false
        scan()
    }

    func scan() {
        guard !checking else { return }
        checking = true
        let sources = folders
        work = Task {
            let reports = await Self.inspect(sources)
            guard !Task.isCancelled else { return }
            status = reports.status
            labels = reports.labels
            checkedAt = Date()
            checking = false
            work = nil
        }
    }

    private nonisolated static func inspect(_ sources: [NearBackupFolder]) async
        -> (status: [String: String], labels: [String: NearBackupLabel]) {
        var result: [String: String] = [:]
        var labels: [String: NearBackupLabel] = [:]
        for folder in sources {
            if Task.isCancelled { break }
            do {
                let count = try folder.read { root in
                    let contents = try FileManager.default.contentsOfDirectory(atPath: root.path)
                    if folder.bookmark != nil, contents.contains("manifest.plist") {
                        labels[folder.id] = NearBackupLabel.read(in: root)
                    }
                    return contents.count
                }
                result[folder.id] = "可列目录 · 顶层 \(count) 项"
            } catch {
                result[folder.id] = "无法列目录 · \(error.localizedDescription)"
            }
        }
        return (result, labels)
    }
}

// SwiftUI 分享期间保留文件，关闭分享页后只回收本次生成的临时目录。
final class NearExportedBackup: Identifiable, @unchecked Sendable {
    let id = UUID()
    let url: URL
    fileprivate init(url: URL) { self.url = url }
    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

enum NearBackupArchive {
    private struct Manifest: Encodable {
        let format = "near.documents.v1"
        let created: Date
        let displayName: String
        let bundleID: String
        let sourceFolder: String
        let scope: String
        let files: Int
        let bytes: Int64
    }

    static func coordinated<T>(_ url: URL, options: NSFileCoordinator.ReadingOptions = [],
                               _ body: (URL) throws -> T) throws -> T {
        var error: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: options, error: &error) { local in
            result = Result { try body(local) }
        }
        if let error { throw error }
        guard let result else { throw NearBackupError("系统未返回文件快照。") }
        return try result.get()
    }

    static func export(_ folders: [NearBackupFolder],
                       progress: @MainActor @Sendable (Int) -> Void) async throws -> NearExportedBackup {
        guard !folders.isEmpty else { throw NearBackupError("请先选择备份目录。") }
        let fm = FileManager.default
        let job = fm.temporaryDirectory.appendingPathComponent("NearBackup-" + UUID().uuidString, isDirectory: true)
        let staging = job.appendingPathComponent("Near", isDirectory: true)
        let date = Date()
        let zip = job.appendingPathComponent("Near-\(Int(date.timeIntervalSince1970)).zip")
        try fm.createDirectory(at: job, withIntermediateDirectories: false)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            for (index, folder) in folders.enumerated() {
                try Task.checkCancellation()
                await progress(index)
                let part = staging.appendingPathComponent(String(format: "%03d", index + 1), isDirectory: true)
                do {
                    try folder.read { source in
                        let root = source.resolvingSymlinksInPath().standardizedFileURL.path
                        let temporary = job.resolvingSymlinksInPath().standardizedFileURL.path
                        guard root != temporary, !temporary.hasPrefix(root + "/") else {
                            throw NearBackupError("备份目录不能包含临时输出目录。")
                        }
                        let scope = folder.bookmark == nil ? "Documents" : "Files"
                        let payload = part.appendingPathComponent(scope, isDirectory: true)
                        try fm.createDirectory(at: payload, withIntermediateDirectories: true)
                        var files = 0
                        var bytes: Int64 = 0
                        try copyTree(source, into: payload, files: &files, bytes: &bytes)
                        let manifest = Manifest(created: date, displayName: folder.title, bundleID: folder.bundleID,
                                                sourceFolder: source.lastPathComponent, scope: scope,
                                                files: files, bytes: bytes)
                        let encoder = PropertyListEncoder()
                        encoder.outputFormat = .xml
                        try encoder.encode(manifest).write(to: part.appendingPathComponent("manifest.plist"), options: .atomic)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw NearBackupError("\(folder.title) · \(error.localizedDescription)")
                }
            }
            try Task.checkCancellation()
            await progress(folders.count)
            // 系统在回调结束时删除压缩快照，必须在回调内复制到本次任务的独立位置。
            try coordinated(staging, options: .forUploading) { archive in
                try Task.checkCancellation()
                try fm.copyItem(at: archive, to: zip)
            }
            try Task.checkCancellation()
            try fm.removeItem(at: staging)
            return NearExportedBackup(url: zip)
        } catch {
            try? fm.removeItem(at: job)
            throw error
        }
    }

    private static func copyTree(_ source: URL, into target: URL, files: inout Int, bytes: inout Int64) throws {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        for child in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: Array(keys)) {
            try Task.checkCancellation()
            let info = try child.resourceValues(forKeys: keys)
            let destination = target.appendingPathComponent(child.lastPathComponent)
            guard info.isSymbolicLink != true else { throw NearBackupError("目录含符号链接 \(child.lastPathComponent)，已停止备份。") }
            if info.isDirectory == true {
                try fm.createDirectory(at: destination, withIntermediateDirectories: false)
                try copyTree(child, into: destination, files: &files, bytes: &bytes)
            } else if info.isRegularFile == true {
                try fm.copyItem(at: child, to: destination)
                let copy = try destination.resourceValues(forKeys: keys)
                guard copy.isRegularFile == true, copy.isSymbolicLink != true, let size = copy.fileSize,
                      info.fileSize == size else { throw NearBackupError("复制时文件发生变化，请稍后重试。") }
                files += 1
                bytes += Int64(size)
            } else {
                throw NearBackupError("不支持的文件类型 \(child.lastPathComponent)，已停止备份。")
            }
        }
    }
}
