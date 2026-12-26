import Foundation
import Combine

/// 选中的文件只在复制期间需要 security scope。JS 后端提交到 profile 后不再链接临时目录。
private enum PluginStaging {
    // 文件提供商可能需要先下载资源，整段协调读取都离开主线程。
    static func copy(_ url: URL, home: String) async throws -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let files = FileManager.default
        let root = URL(fileURLWithPath: home, isDirectory: true)
            .deletingLastPathComponent().appendingPathComponent(".plugins", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw EngineStateFailure("导入目录不能是符号链接")
        }
        let isZIP = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true
        let name = UUID().uuidString.lowercased() + (isZIP ? ".zip" : "")
        let target = root.appendingPathComponent(name, isDirectory: !isZIP)
        var coordinationError: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { source in
            do {
                var bytes = 0, count = 0
                func stage(_ item: URL, to destination: URL, depth: Int) throws {
                    try Task.checkCancellation()
                    count += 1
                    guard depth <= 40, count <= 4097 else {
                        throw EngineStateFailure("插件文件过多或嵌套过深")
                    }
                    let attrs = try item.resourceValues(forKeys: [
                        .isDirectoryKey, .isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey
                    ])
                    guard attrs.isSymbolicLink != true else { throw EngineStateFailure("插件不能包含符号链接") }
                    if attrs.isDirectory == true {
                        try files.createDirectory(at: destination, withIntermediateDirectories: false)
                        for child in try files.contentsOfDirectory(at: item, includingPropertiesForKeys: nil) {
                            try stage(child, to: destination.appendingPathComponent(child.lastPathComponent),
                                      depth: depth + 1)
                        }
                    } else {
                        guard attrs.isRegularFile == true, let size = attrs.fileSize,
                              size <= 24 * 1024 * 1024 - bytes else {
                            throw EngineStateFailure("插件仅支持普通文件，总大小上限 24 MB")
                        }
                        bytes += size
                        try files.copyItem(at: item, to: destination)
                    }
                }
                try stage(source, to: target, depth: 0)
            } catch { failure = error }
        }
        if let error = failure ?? coordinationError {
            try? files.removeItem(at: target)
            throw error
        }
        return target
    }

    static func remove(_ url: URL) async {
        try? FileManager.default.removeItem(at: url)
    }
}

/// 页面离开时不重发安装请求。重进页面从引擎读取未启用的包，也能继续启用。
@MainActor
final class NearPluginImport: ObservableObject {
    struct Package: Identifiable {
        var id: String { name }
        let name: String
        let version: String
        let enabled: Bool
        let readOnly: Bool
        let problem: String?

        init?(_ row: [String: Any]) {
            guard row["installed"] as? Bool == true, let name = row["name"] as? String,
                  let enabled = row["enabled"] as? Bool else { return nil }
            self.name = name
            self.enabled = enabled
            version = row["version"] as? String ?? "版本未知"
            readOnly = row["readOnlyReason"] != nil
            let error = row["error"] as? [String: Any]
            problem = (error?["diagnostic"] as? String) ?? (error?["code"] as? String)
        }
    }

    static let shared = NearPluginImport()
    @Published private(set) var bundles: [Package] = []
    @Published private(set) var progress: String?
    @Published private(set) var report: String?
    @Published private(set) var warning: String?
    @Published private(set) var failed = false
    @Published private var loading = false
    var busy: Bool { progress != nil || loading }

    private func request(_ method: String, _ args: [String: Any] = [:]) async throws -> Any {
        guard let base = NearEngine.shared.baseUrl, let token = NearEngine.shared.token else {
            throw EngineStateFailure("请先启动引擎")
        }
        let reply = try await EngineState.shared.httpClient.call(
            base: base, token: token, endpoint: "pluginManager/" + method, args: args
        )
        try Task.checkCancellation()
        guard NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else {
            throw EngineStateFailure("引擎已重启，请刷新清单确认结果")
        }
        return reply.value
    }

    func refresh() async {
        guard !busy else { return }
        await reload()
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            guard let rows = try await request("listBundles") as? [[String: Any]] else {
                throw EngineStateFailure("引擎返回的安装包清单无效")
            }
            bundles = rows.compactMap(Package.init)
            warning = nil
        } catch {
            guard !Task.isCancelled else { return }
            bundles = []
            warning = "无法读取安装包 · " + error.localizedDescription
        }
        await NearPluginList.shared.refresh()
    }

    func install(_ url: URL) async {
        guard !busy else { return }
        progress = "正在读取 " + url.lastPathComponent
        defer { progress = nil }
        var staged: URL?
        do {
            guard let base = NearEngine.shared.baseUrl else { throw EngineStateFailure("请先启动引擎") }
            let path = try await PluginStaging.copy(url, home: NearEngine.shared.dshHomePath)
            staged = path
            try Task.checkCancellation()
            guard NearEngine.shared.baseUrl == base else { throw EngineStateFailure("引擎已重启，请重新导入") }
            progress = "正在安装 " + url.lastPathComponent
            let id = UUID().uuidString.lowercased()
            let answer: Any
            do {
                answer = try await request("installBundle", [
                    "spec": path.path, "options": ["requestId": id, "enabled": false] as [String: Any]
                ])
            } catch is URLError {
                // 原请求可能仍在引擎中安装依赖。只等相同 requestId，不再安装一次。
                progress = "正在向引擎核对安装结果"
                answer = try await request("waitForInstall", ["requestId": id])
            }
            let name = (answer as? [String: Any])?["bundle"] as? String ?? url.lastPathComponent
            report = try Self.result(answer, success: "已安装「\(name)」")
            failed = false
        } catch {
            if !Task.isCancelled {
                report = error.localizedDescription
                failed = true
            }
        }
        if let staged { await PluginStaging.remove(staged) }
        if !Task.isCancelled { await reload() }
    }

    func setEnabled(_ bundle: Package) async {
        guard !busy else { return }
        progress = (bundle.enabled ? "正在停用 " : "正在启用 ") + bundle.name
        defer { progress = nil }
        do {
            let answer = try await request("setBundleEnabled", ["name": bundle.name, "enabled": !bundle.enabled])
            report = try Self.result(answer, success: bundle.name + (bundle.enabled ? " 已停用" : " 已启用"))
            failed = false
        } catch {
            guard !Task.isCancelled else { return }
            report = error.localizedDescription
            failed = true
        }
        await reload()
    }

    // RPC 成功不代表引擎接受了操作。安装、启用、插件行开关共用这份结果契约。
    nonisolated static func result(_ value: Any, success: String) throws -> String {
        let row = value as? [String: Any]
        switch row?["application"] as? String {
        case "applied": return success
        case "restart-required": return success + " · 重启引擎后生效"
        case "cancelled": throw EngineStateFailure("操作已取消")
        case "overridden": throw EngineStateFailure("被其他配置覆盖，请查看实际启用状态")
        case "failed":
            let error = row?["error"] as? [String: Any]
            let reason = error?["diagnostic"] as? String ?? error?["code"] as? String ?? "引擎未说明原因"
            throw EngineStateFailure("操作失败 · " + reason)
        default: throw EngineStateFailure("未能确认结果，请刷新插件清单")
        }
    }
}
