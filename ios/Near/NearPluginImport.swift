import Foundation
import Combine

/// 选中的文件只在复制期间需要 security scope。JS 后端提交到 profile 后不再链接临时目录。
enum PluginStaging {
    // 文件提供商可能需要先下载资源，整段协调读取都离开主线程。
    static func copy(_ url: URL, home: String) async throws -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let files = FileManager.default
        try Task.checkCancellation()
        if files.isUbiquitousItem(at: url) {
            let status = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
            if status.ubiquitousItemDownloadingStatus == .notDownloaded {
                do { try files.startDownloadingUbiquitousItem(at: url) }
                catch { throw EngineStateFailure("iCloud 下载失败，请在「文件」中下载后重试：\(error.localizedDescription)") }
            }
        }
        // 与构建时注入的 isNearImport 一致，只传 realpath 下的 $HOME/.plugins/<uuid>[.zip]。
        let root = URL(fileURLWithPath: home, isDirectory: true)
            .deletingLastPathComponent().appendingPathComponent(".plugins", isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        guard try root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw EngineStateFailure("导入目录不能是符号链接")
        }
        var staged: URL?
        var coordinationError: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { source in
            do {
                // 等文件提供商交付后再判类型和大小，避免把云端占位文件当成空 ZIP。
                let directory = try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                guard directory || url.pathExtension.lowercased() == "zip" else {
                    throw EngineStateFailure("请选择 ZIP 文件或插件文件夹")
                }
                guard !root.path.hasPrefix(source.resolvingSymlinksInPath().path + "/") else {
                    throw EngineStateFailure("请选择插件目录，不能选择包含暂存区的上级目录")
                }
                let name = UUID().uuidString.lowercased() + (directory ? "" : ".zip")
                let target = root.appendingPathComponent(name, isDirectory: directory)
                staged = target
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
            if let staged { try? files.removeItem(at: staged) }
            if failure == nil {
                throw EngineStateFailure("无法读取插件，请在「文件」中确认已下载且可访问：\(error.localizedDescription)")
            }
            throw error
        }
        guard let staged else { throw EngineStateFailure("文件提供商未交付插件，请下载后重试") }
        return staged
    }

    static func remove(_ url: URL) async {
        try? FileManager.default.removeItem(at: url)
    }
}

/// 页面离开时不重发安装请求。重进页面从引擎读取未启用的包，也能继续启用。
@MainActor
final class NearPluginImport: ObservableObject {
    struct Package: Identifiable, Equatable {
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
            readOnly = row["readOnlyReason"] is String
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
    @Published private var refreshID: UUID?
    var refreshing: Bool { refreshID != nil }
    var busy: Bool { progress != nil || refreshing }
    // 下载依赖期间安装 RPC 可能长时间没有响应体。普通清单与聊天仍用原来的短超时。
    private let installClient = EngineHTTPClient(requestTimeout: 180, resourceTimeout: 240)

    @MainActor
    private func request(_ method: String, _ args: [String: Any] = [:]) async throws -> Any {
        guard let base = NearEngine.shared.baseUrl, let token = NearEngine.shared.token else {
            throw EngineStateFailure("请先启动引擎")
        }
        let installing = method == "installBundle" || method == "waitForInstall"
        let client = installing ? installClient : EngineState.shared.httpClient
        let reply = try await client.call(
            base: base, token: token, endpoint: "pluginManager/" + method, args: args
        )
        try Task.checkCancellation()
        guard NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else {
            throw EngineStateFailure("引擎已重启，请刷新清单确认结果")
        }
        return reply.value
    }

    func refresh() async {
        // 快速退出再进入时，旧页面的 .task 可能尚未退出。新页面可以接管读取，不能打断安装。
        guard progress == nil else { return }
        await reload()
    }

    private nonisolated static func packages(_ value: Any) async throws -> [Package] {
        try Task.checkCancellation()
        guard let rows = value as? [[String: Any]] else {
            throw EngineStateFailure("引擎返回的安装包清单无效")
        }
        return try rows.compactMap { row in
            try Task.checkCancellation()
            return Package(row)
        }
    }

    private func readPackages() async throws -> [Package] {
        let base = NearEngine.shared.baseUrl
        let token = NearEngine.shared.token
        let value = try await request("listBundles")
        let rows = try await Self.packages(value)
        try Task.checkCancellation()
        guard NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else {
            throw EngineStateFailure("引擎已重启，请刷新插件")
        }
        return rows
    }

    private func reload() async {
        guard !Task.isCancelled else { return }
        let id = UUID()
        refreshID = id
        defer { if refreshID == id { refreshID = nil } }
        do {
            let rows = try await readPackages()
            guard !Task.isCancelled, refreshID == id else { return }
            if bundles != rows { bundles = rows }
            if warning != nil { warning = nil }
        } catch {
            guard !Task.isCancelled, refreshID == id else { return }
            if !bundles.isEmpty { bundles = [] }
            warning = "无法读取安装包 · " + error.localizedDescription
        }
        await NearPluginList.shared.refresh()
    }

    // 安装结果里的 bundle 是包名，不能用 ZIP 文件名或插件 entryId 代替。
    private func readBack(_ name: String, version: String? = nil) async throws -> Package {
        let rows = try await readPackages()
        if bundles != rows { bundles = rows }
        warning = nil
        guard let bundle = rows.first(where: { $0.name == name }),
              version == nil || version == bundle.version else {
            throw EngineStateFailure("引擎清单中没有对应版本的「\(name)」，请刷新确认")
        }
        return bundle
    }

    func install(_ path: URL, enable: Bool) async {
        guard progress == nil else {
            await PluginStaging.remove(path)
            return
        }
        progress = "正在安装插件和依赖"
        refreshID = nil
        defer { progress = nil }
        var stage = "安装"
        do {
            guard let base = NearEngine.shared.baseUrl, let token = NearEngine.shared.token else {
                throw EngineStateFailure("请先启动引擎")
            }
            try Task.checkCancellation()
            let id = UUID().uuidString.lowercased()
            let answer: Any
            do {
                answer = try await request("installBundle", [
                    "spec": path.path, "options": ["requestId": id, "enabled": false] as [String: Any]
                ])
            } catch is URLError {
                // 原请求可能仍在引擎中安装依赖。只等相同 requestId，不再安装一次。
                try Task.checkCancellation()
                guard NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else {
                    throw EngineStateFailure("引擎已重启，请刷新清单确认结果")
                }
                stage = "核对安装结果"
                progress = "正在向引擎核对安装结果"
                answer = try await request("waitForInstall", ["requestId": id])
                guard !(answer is NSNull) else {
                    throw EngineStateFailure("请求已结束，未收到结果，请检查下方安装包清单")
                }
            }
            _ = try Self.result(answer, success: "")
            guard let receipt = answer as? [String: Any], let name = receipt["bundle"] as? String,
                  !name.isEmpty else { throw EngineStateFailure("引擎未返回安装包名，请刷新清单确认") }
            stage = "核对安装包「\(name)」"
            progress = "正在" + stage
            let installed = try await readBack(name, version: receipt["version"] as? String)
            var restart = receipt["application"] as? String == "restart-required"
            var enabled = installed.enabled
            if let problem = installed.problem { throw EngineStateFailure(problem) }
            if enable && !enabled {
                stage = "已安装「\(name)」，启用"
                progress = "正在启用「\(name)」"
                guard NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else {
                    throw EngineStateFailure("引擎已重启，请刷新后再启用")
                }
                let needsRestart = try await changeEnabled(installed, to: true)
                restart = restart || needsRestart
                enabled = true
            }
            report = "已安装「\(name)」" + (enabled ? " · 已启用" : " · 未启用")
                + (restart ? " · 重启引擎后生效" : "")
            failed = false
        } catch {
            if !Task.isCancelled {
                report = stage + "失败 · " + error.localizedDescription
                failed = true
            }
        }
        await PluginStaging.remove(path)
        guard !Task.isCancelled else { return }
        if failed { await reload() }
        else { await NearPluginList.shared.refresh() }
    }

    private func changeEnabled(_ bundle: Package, to enabled: Bool) async throws -> Bool {
        guard !bundle.readOnly else { throw EngineStateFailure("引擎将此安装包标为只读") }
        let answer = try await request("setBundleEnabled", ["name": bundle.name, "enabled": enabled])
        _ = try Self.result(answer, success: "")
        let current = try await readBack(bundle.name, version: bundle.version)
        guard current.enabled == enabled else { throw EngineStateFailure("回读的启用状态与请求不一致") }
        if enabled, let problem = current.problem { throw EngineStateFailure(problem) }
        return (answer as? [String: Any])?["application"] as? String == "restart-required"
    }

    func setEnabled(_ bundle: Package) async {
        guard !busy else { return }
        progress = (bundle.enabled ? "正在停用 " : "正在启用 ") + bundle.name
        defer { progress = nil }
        do {
            let restart = try await changeEnabled(bundle, to: !bundle.enabled)
            report = bundle.name + (bundle.enabled ? " 已停用" : " 已启用") + (restart ? " · 重启引擎后生效" : "")
            failed = false
        } catch {
            guard !Task.isCancelled else { return }
            report = error.localizedDescription
            failed = true
        }
        if failed { await reload() }
        else { await NearPluginList.shared.refresh() }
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
