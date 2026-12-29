import Foundation
import Combine
import Darwin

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
        // 选择器暂存路径与构建时注入的 nearImportPath 一致。
        let directoryURL = URL(fileURLWithPath: home, isDirectory: true)
            .deletingLastPathComponent().appendingPathComponent(".plugins", isDirectory: true)
        try files.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        guard try directoryURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw EngineStateFailure("导入目录不能是符号链接")
        }
        // 首次选择文件可能早于 .dsh 建立，建好目录后再消除 /var 的别名。
        var canonical = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(directoryURL.path, &canonical) != nil else {
            throw EngineStateFailure("无法定位引擎的插件暂存目录")
        }
        let root = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
        var staged: URL?
        var coordinationError: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { source in
            do {
                // 等文件提供商交付后再判类型和大小，避免把云端占位文件当成空 ZIP。
                let directory = try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                let suffix = [".zip", ".tgz", ".tar.gz"].first { url.lastPathComponent.lowercased().hasSuffix($0) }
                guard directory || suffix != nil else {
                    throw EngineStateFailure("请选择 ZIP、TGZ、tar.gz 或插件文件夹")
                }
                let origin = source.resolvingSymlinksInPath().path
                guard root.path != origin, !root.path.hasPrefix(origin + "/") else {
                    throw EngineStateFailure("请选择插件目录，不能选择包含暂存区的上级目录")
                }
                let name = UUID().uuidString.lowercased() + (directory ? "" : (suffix ?? ""))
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
        let readOnlyReason: String?
        let declaresPlugins: Bool
        let entryIDs: [String]
        let problem: String?

        init?(_ row: [String: Any]) {
            guard row["installed"] as? Bool == true, let name = row["name"] as? String,
                  let enabled = row["enabled"] as? Bool else { return nil }
            self.name = name
            self.enabled = enabled
            version = row["version"] as? String ?? "版本未知"
            readOnlyReason = row["readOnlyReason"] as? String
            let entries = row["rows"] as? [[String: Any]] ?? []
            declaresPlugins = !entries.isEmpty
            entryIDs = entries.compactMap { $0["entryId"] as? String }
            problem = NearPluginImport.problem(row["error"])
        }
    }

    static let shared = NearPluginImport()
    @Published private(set) var bundles: [Package] = []
    @Published private(set) var progress: String?
    @Published private(set) var startedAt: Date?
    @Published private(set) var bundleTarget: String?
    @Published private(set) var report: String?
    @Published private(set) var steps: [String] = []
    @Published private(set) var requiresRestart = false

    private func record(_ step: String) {
        steps.append(step)
        NearLog.log("plugin", step)
    }

    @MainActor
    func restartProfile() {
        guard !busy, NearEngine.shared.phase == .running else { return }
        guard AppStore.shared?.busy != true, NearJobs.shared.runningCount == 0 else {
            report = "有任务正在运行，请结束后再重启引擎"
            return
        }
        progress = "正在重启引擎…"
        let engine = NearEngine.shared
        engine.restartWhenStopped { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                defer { self.progress = nil }
                if case .failure(let error) = result {
                    self.failed = true
                    self.report = "重启失败 · " + error.localizedDescription
                    return
                }
                for _ in 0..<60 {
                    if engine.phase == .running, engine.baseUrl != nil, engine.token != nil {
                        await self.reload()
                        let problem = self.warning ?? NearPluginList.shared.lastError
                        self.requiresRestart = problem != nil
                        self.report = problem ?? "引擎已重新连接，已刷新插件清单"
                        self.failed = problem != nil
                        return
                    }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                self.failed = true
                self.report = "未能确认引擎重启，请在引擎页查看状态"
            }
        }
    }
    @Published private(set) var warning: String?
    @Published private(set) var failed = false
    @Published private var refreshID: UUID?
    var refreshing: Bool { refreshID != nil }
    var busy: Bool { progress != nil || refreshing }
    // 下载依赖期间安装 RPC 可能长时间没有响应体。普通清单与聊天仍用原来的短超时。
    private let installClient = EngineHTTPClient(requestTimeout: 180, resourceTimeout: 240)
    // listBundles 在本机同步扫描 profile、安装清单和包元数据，冷读可能超过 5 秒。
    private let bundleClient = EngineHTTPClient(requestTimeout: 9, resourceTimeout: 11)

    @MainActor
    private func request(_ method: String, _ args: [String: Any] = [:]) async throws -> Any {
        guard let base = NearEngine.shared.baseUrl, let token = NearEngine.shared.token else {
            throw EngineStateFailure("请先启动引擎")
        }
        let installing = method == "installBundle" || method == "waitForInstall"
        let client = installing ? installClient : EngineState.shared.httpClient
        let reply: EngineHTTPClient.Reply
        do {
            // 限制整次 RPC（包括握手和重新认证），不能让两次 240 秒资源超时串起来。
            let seconds: UInt64 = method == "installBundle" ? 45 : 15
            reply = try await PluginRead.bounded(method, seconds: seconds, timeout: URLError(.timedOut)) {
                try await client.call(
                    base: base, token: token, endpoint: "pluginManager/" + method, args: args
                )
            }
        } catch let error as URLError {
            try Task.checkCancellation()
            NearLog.log("plugin", "\(method) 网络错误 \(error.code.rawValue)")
            NearEngine.shared.recheck()
            if method == "installBundle", (error.code == .timedOut || error.code == .networkConnectionLost) {
                throw error
            }
            if method == "waitForInstall" {
                throw EngineStateFailure("引擎尚未确认安装结果，任务可能仍在执行。请稍后刷新清单，勿重复提交。")
            }
            throw EngineStateFailure(EngineConnectionIssue.describe(error, base: base))
        }
        try Task.checkCancellation()
        guard NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else {
            throw EngineStateFailure("引擎已重启，请刷新清单确认结果")
        }
        return reply.value
    }

    func refresh() async {
        // 快速退出再进入时，旧页面的 .task 可能尚未退出。新页面可以接管读取，不能打断安装。
        guard progress == nil else { return }
        bundleTarget = nil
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
        guard let base = NearEngine.shared.baseUrl, let token = NearEngine.shared.token else {
            throw EngineStateFailure("请先启动引擎")
        }
        let id = refreshID
        let start = ProcessInfo.processInfo.systemUptime
        defer {
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            NearLog.log("plugin", "listBundles 总耗时 \(elapsed) ms")
        }
        // 只重试幂等读取。更换引擎、离开页面或安装接管时放弃旧请求。
        let rows: [Package] = try await PluginRead.bounded("安装包清单", seconds: 21) {
            for attempt in 1...2 {
                try Task.checkCancellation()
                guard self.refreshID == id else { throw CancellationError() }
                guard NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else {
                    throw EngineStateFailure("引擎已重启，请刷新插件")
                }
                do {
                    let reply = try await self.bundleClient.call(
                        base: base, token: token, endpoint: "pluginManager/listBundles", args: [:]
                    )
                    let packages = try await Self.packages(reply.value)
                    NearLog.log("plugin", "listBundles 第 \(attempt) 次成功 · 已安装 \(packages.count) 个包")
                    return packages
                } catch let error as URLError {
                    try Task.checkCancellation()
                    NearLog.log("plugin", "listBundles 第 \(attempt) 次失败 · \(error.code.rawValue)")
                    NearEngine.shared.recheck()
                    guard attempt == 1, error.code == .timedOut || error.code == .networkConnectionLost else {
                        throw EngineStateFailure(EngineConnectionIssue.describe(error, base: base))
                    }
                    try await Task.sleep(nanoseconds: 500_000_000)
                }
            }
            throw EngineStateFailure("读取安装包清单失败")
        }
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
        async let plugins: Void = NearPluginList.shared.refresh()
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
        await plugins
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

    func install(spec: String, staged path: URL?, enable: Bool) async {
        guard progress == nil else {
            if let path { await PluginStaging.remove(path) }
            return
        }
        bundleTarget = nil
        report = nil
        startedAt = Date()
        progress = "等待引擎解包、校验并安装依赖，45 秒未返回将核对进度"
        failed = false
        steps = []
        record(path == nil ? "已提交插件包名或工作区路径" : "已选择文件并完成本地复制")
        record("提交安装，等待引擎解包并校验 package.json 和 dsh.bundle.patch")
        refreshID = nil
        NearPluginList.shared.invalidateRead()
        var stage = "引擎安装"
        do {
            guard let base = NearEngine.shared.baseUrl, let token = NearEngine.shared.token else {
                throw EngineStateFailure("请先启动引擎")
            }
            try Task.checkCancellation()
            let id = UUID().uuidString.lowercased()
            let answer: Any
            do {
                answer = try await request("installBundle", [
                    "spec": spec, "options": ["requestId": id, "enabled": false] as [String: Any]
                ])
            } catch is URLError {
                // 原请求可能仍在引擎中安装依赖。只等相同 requestId，不再安装一次。
                try Task.checkCancellation()
                guard NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else {
                    throw EngineStateFailure("引擎已重启，请刷新清单确认结果")
                }
                stage = "核对安装结果"
                progress = "正在核对原安装请求，最多等待 15 秒，不会重复安装"
                answer = try await request("waitForInstall", ["requestId": id])
                guard !(answer is NSNull) else {
                    throw EngineStateFailure("请求已结束，未收到结果，请检查下方安装包清单")
                }
            }
            var restart = try Self.needsRestart(answer)
            record("解包、清单校验和安装完成，正在回读")
            guard let receipt = answer as? [String: Any], let name = receipt["bundle"] as? String,
                  !name.isEmpty else { throw EngineStateFailure("引擎未返回安装包名，请刷新清单确认") }
            bundleTarget = name
            stage = "引擎已接收「\(name)」，回读安装包清单"
            progress = "已安装「\(name)」，正在回读安装包清单"
            let installed = try await readBack(name, version: receipt["version"] as? String)
            record("已在安装包清单中找到 \(name) · \(installed.version)")
            var current = installed
            if let problem = installed.problem { throw EngineStateFailure(problem) }
            if enable && !installed.enabled {
                stage = "已安装「\(name)」，启用"
                progress = "正在启用「\(name)」"
                guard NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else {
                    throw EngineStateFailure("引擎已重启，请刷新后再启用")
                }
                let change = try await changeEnabled(installed, to: true)
                restart = restart || change.restart
                current = change.bundle
                record("启用状态已回读")
            }
            stage = "已安装「\(name)」，核对插件状态"
            let status = try await pluginStatus(current, restart: restart)
            report = "已安装「\(name)」 · " + status
            record(status)
            failed = false
        } catch {
            if !Task.isCancelled {
                report = stage + "失败 · " + error.localizedDescription
                record(stage + "失败 · \((error as NSError).domain) \((error as NSError).code)")
                failed = true
            }
        }
        progress = nil
        startedAt = nil
        if let path { await PluginStaging.remove(path) }
        guard progress == nil else { return }
        guard !Task.isCancelled else { return }
        if failed { await reload() }
    }

    private func changeEnabled(_ bundle: Package, to enabled: Bool) async throws -> (bundle: Package, restart: Bool) {
        if let reason = bundle.readOnlyReason { throw EngineStateFailure(NearPlugin.readOnlyMessage(reason)) }
        let answer = try await request("setBundleEnabled", ["name": bundle.name, "enabled": enabled])
        let restart = try Self.needsRestart(answer, target: bundle.name, enabled: enabled)
        let current = try await readBack(bundle.name, version: bundle.version)
        if enabled, let problem = current.problem { throw EngineStateFailure(problem) }
        guard current.enabled == enabled else { throw EngineStateFailure("安装包回读仍为" + (current.enabled ? "启用" : "停用")) }
        return (current, restart)
    }

    // listBundles.enabled 是配置选择。实际启动失败只出现在 listPlugins 的对应 entryId 上。
    private func pluginStatus(_ bundle: Package, restart: Bool) async throws -> String {
        let base = NearEngine.shared.baseUrl
        let token = NearEngine.shared.token
        let list = NearPluginList.shared
        progress = "正在核对「\(bundle.name)」的插件状态"
        await list.refresh()
        try Task.checkCancellation()
        guard NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else {
            throw EngineStateFailure("引擎已重启，请刷新确认")
        }
        let selection = bundle.enabled ? "已启用" : "未启用"
        if restart { requiresRestart = true }
        let status = restart ? "配置\(selection) · 重启引擎后生效" : selection
        if let error = list.lastError { throw EngineStateFailure("安装包\(status) · " + error) }
        if bundle.enabled && bundle.declaresPlugins && !restart {
            let ids = Set(bundle.entryIDs)
            let entries = list.plugins.filter { ids.contains($0.entryId) }
            if let broken = entries.first(where: { $0.isBroken }) {
                throw EngineStateFailure("「\(broken.displayName)」" + broken.stateLine(expanded: true))
            }
            if entries.isEmpty { throw EngineStateFailure("安装包已启用，但引擎没有登记对应插件，请重启引擎后刷新") }
            if !entries.contains(where: { $0.enabled }) {
                throw EngineStateFailure("安装包已启用，子插件仍停用，请检查下方开关和上级分组")
            }
        }
        return status
    }

    func setEnabled(_ bundle: Package) async {
        guard !busy else { return }
        let action = bundle.enabled ? "停用" : "启用"
        bundleTarget = bundle.name
        report = nil
        progress = "正在\(action)「\(bundle.name)」"
        do {
            let change = try await changeEnabled(bundle, to: !bundle.enabled)
            let status = try await pluginStatus(change.bundle, restart: change.restart)
            record(action + "回读完成 · " + status)
            report = "「\(bundle.name)」 · " + status
            failed = false
        } catch {
            guard !Task.isCancelled else { progress = nil; return }
            record(action + "未确认 · \((error as NSError).domain) \((error as NSError).code)")
            report = "「\(bundle.name)」\(action)未确认 · " + error.localizedDescription
            failed = true
        }
        progress = nil
        if failed { await reload() }
    }

    nonisolated static func problem(_ value: Any?) -> String? {
        guard let error = value as? [String: Any] else { return nil }
        let detail = (error["diagnostic"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let detail, !detail.isEmpty {
            if detail.contains("installation script is unsupported") { return "此插件依赖安装脚本，手机只支持纯 JS 插件" }
            if detail.contains("ERR_PNPM_META_FETCH_FAIL") { return "下载依赖失败，请检查网络或依赖源 · " + detail }
            if detail.contains("OHOS_PLUGIN_UNSUPPORTED") { return "引擎没有接受本机插件路径，请检查运行时是否已更新并重启引擎" }
            if detail.contains("OHOS_PLUGIN_STORE") { return "写入或发布插件目录失败 · " + detail }
            if detail.contains("OHOS_PLUGIN_RESOLUTION") { return "注册插件模块失败 · " + detail }
            if detail.contains("package.json") || detail.contains("dsh.bundle") { return "校验插件清单失败 · " + detail }
            if detail.contains("Package operation failed") { return "安装依赖或写入插件目录失败 · " + detail }
            return detail
        }
        if let packages = error["incompatible"] as? [[String: Any]], let first = packages.first,
           let name = first["name"] as? String, let runtime = first["runtimeVersion"] as? String {
            return "\(name) 与当前引擎 \(runtime) 不兼容"
        }
        switch error["code"] as? String {
        case "already-installed": return "同名插件已安装，未覆盖已有文件"
        case "invalid-spec": return "引擎无法识别插件来源，请重新选择 ZIP、TGZ、tar.gz 或文件夹"
        case "unsupported-platform": return "此安装包不支持当前平台"
        case "not-bundle": return "未找到有效的插件包配置"
        case "unknown-plugin": return "引擎中找不到此插件，请刷新清单"
        case "management-required", "unaddressable": return NearPlugin.readOnlyMessage(error["code"] as? String)
        default: return error["code"] as? String ?? "引擎未说明原因"
        }
    }

    // HTTP 成功并不代表配置已应用。启停还要核对回执中的目标和方向。
    nonisolated static func needsRestart(_ value: Any, target: String? = nil, enabled: Bool? = nil) throws -> Bool {
        guard let row = value as? [String: Any] else { throw EngineStateFailure("引擎未返回操作结果") }
        switch row["application"] as? String {
        case "applied", "restart-required":
            if let target, let enabled {
                guard row["target"] as? String == target, row["enabled"] as? Bool == enabled else {
                    throw EngineStateFailure("启停回执与请求不一致，请刷新确认")
                }
            }
            return row["application"] as? String == "restart-required"
        case "cancelled": throw EngineStateFailure("操作已取消")
        case "overridden": throw EngineStateFailure("被其他配置覆盖，请查看实际启用状态")
        case "failed":
            throw EngineStateFailure("操作失败 · " + (problem(row["error"]) ?? "引擎未说明原因"))
        default: throw EngineStateFailure("未能确认结果，请刷新插件清单")
        }
    }
}
