import SwiftUI
import UniformTypeIdentifiers

// MARK: - 「插件」页
// 一份安装包可提供多个插件。包的启用选择和各插件的有效状态分别从引擎读取。
//
// 规矩：**只报引擎说的。** 启停状态用引擎的 `enabled`（含被祖先组关掉的情况），
// 加载状态用 `fiberPhase`，坏了的原话用 `diagnostic` —— 一个都不自己推。

struct PluginPage: View {

    var toast: (String) -> Void

    @ObservedObject private var list = NearPluginList.shared
    @ObservedObject private var installer = NearPluginImport.shared
    @State private var pickingFolder = false
    @State private var pickingZip = false
    @State private var selected: URL?
    @State private var staged: URL?
    @State private var importError: String?
    /// 正在启停的那一条（避免连点、也让按钮能转圈）
    @State private var savingId: String?

    var body: some View {
        // SettingsView 已提供 ScrollView。两类行都直接交给懒栈，避免整张长卡片先布局、再做材质合成。
        LazyVStack(spacing: 8) {
            importCard

            ForEach(installer.bundles) { bundle in
                PluginBundleRow(bundle: bundle, locked: controlsLocked) {
                    Task { @MainActor in await installer.setEnabled(bundle) }
                }
            }

            if list.lastError != nil {
                errorCard
            }

            if !list.plugins.isEmpty {
                pluginHeader
            }
            ForEach(list.plugins) { plugin in
                PluginRow(p: plugin, busy: savingId == plugin.entryId, locked: controlsLocked) { on in
                    Task { @MainActor in await toggle(plugin, to: on) }
                }
            }

            footer
        }
        .padding(.top, 16)
        .task { await installer.refresh() }
        .task(id: selected) {
            guard let url = selected, staged == nil else { return }
            do {
                let copy = try await PluginStaging.copy(url, home: NearEngine.shared.dshHomePath)
                guard !Task.isCancelled, selected == url else {
                    await PluginStaging.remove(copy)
                    return
                }
                staged = copy
            } catch {
                guard !Task.isCancelled, selected == url else { return }
                importError = "复制失败 · " + error.localizedDescription
                selected = nil
            }
        }
        .onDisappear { discardSelection() }
    }

    private var controlsLocked: Bool { installer.busy || list.loading || savingId != nil || selected != nil }

    // MARK: 本地安装

    private func adopt(_ result: Result<URL, Error>, folder: Bool) {
        importError = nil
        switch result {
        case .success(let url):
            guard folder || url.pathExtension.lowercased() == "zip" else {
                importError = "请选择 .zip 压缩包"
                return
            }
            selected = url
        case .failure(let error):
            importError = "选择失败 · " + error.localizedDescription
        }
    }

    private func discardSelection() {
        selected = nil
        if let copy = staged {
            staged = nil
            Task { await PluginStaging.remove(copy) }
        }
    }

    private func install(enable: Bool) {
        guard let copy = staged, installer.progress == nil else { return }
        // 暂存文件转交安装任务；离开页面也不能删掉引擎正在读取的文件。
        staged = nil
        selected = nil
        Task { @MainActor in await installer.install(copy, enable: enable) }
    }

    private var sourcePicker: some View {
        VStack(spacing: 8) {
            Button { pickingFolder = true } label: {
                Label("从本地文件夹安装", systemImage: "folder.badge.plus")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) {
                adopt($0, folder: true)
            }
            Button { pickingZip = true } label: {
                Label("选择 ZIP 文件", systemImage: "doc.zipper")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            // 有些提供商只报告通用数据类型。文件模式单独接收，再检查扩展名和 ZIP 内容。
            .fileImporter(isPresented: $pickingZip, allowedContentTypes: [.zip, .data]) {
                adopt($0, folder: false)
            }
        }
        .buttonStyle(.bordered)
        .tint(Palette.ink)
        .disabled(installer.progress != nil || savingId != nil || selected != nil)
    }

    private var importCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("从文件添加插件")
                    .font(VisualTheme.isStudio ? .studio() : .system(.subheadline, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                Spacer()
                if installer.progress == nil && (installer.refreshing || list.loading) {
                    ProgressView().frame(width: 44, height: 44).accessibilityLabel("正在刷新插件")
                } else {
                    Button {
                        Task { @MainActor in await installer.refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("刷新插件")
                    .disabled(controlsLocked)
                }
            }
            sourcePicker
            if let selected {
                Text(selected.lastPathComponent).foregroundStyle(Palette.ink)
                if staged != nil {
                    Text("已复制到沙盒。仅安装可信插件，安装依赖可能访问网络。")
                    HStack {
                        Button("安装并启用") { install(enable: true) }
                        Button("仅安装") { install(enable: false) }
                        Button("取消", role: .cancel) { discardSelection() }
                    }
                    .buttonStyle(.bordered)
                    .tint(Palette.ink)
                    .disabled(savingId != nil || installer.progress != nil)
                } else {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("正在下载或复制到沙盒")
                        Button("取消") { discardSelection() }
                    }
                }
            } else if let progress = installer.progress {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progress)
                }
            } else if let importError {
                Text(importError).foregroundStyle(Palette.failDeep)
            } else if let report = installer.report {
                Text(report).foregroundStyle(installer.failed ? Palette.failDeep : Palette.ink)
            }
            Text("纯 JS 插件的 package.json 需声明 dsh.bundle.patch。压缩前后均限 24 MB，最多 4096 项。不支持安装脚本和原生模块。")
            if let warning = installer.warning {
                Text(warning).foregroundStyle(Palette.failDeep)
            }
        }
        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
        .foregroundStyle(Palette.dim)
        .fixedSize(horizontal: false, vertical: true)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentCard(radius: 20)
        .padding(.horizontal, 16)
    }

    // MARK: 清单

    private var pluginHeader: some View {
        HStack(spacing: 6) {
            Text("引擎里现在这些")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .tracking(0.6)
                .foregroundStyle(Palette.dim)
            Text("\(list.plugins.count)")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dimFaint)
            Spacer()
        }
        .padding(.horizontal, 22)
        .padding(.top, 10)
    }

    // MARK: 启停

    /// 启停一条。
    ///
    /// `pluginManager/setPluginEnabled`。**参数名是 `id` 和 `enabled`，扁平传**
    /// —— 照 `typert.remote-client.js` 里的声明：两个参数都是 `source: 'json'`，
    /// 意思是直接摆在最外层；跟 `session/projections` 那种包一层 `request` 的
    /// 不是一回事（那个接口的参数名就叫 `request`）。包错了引擎会直接拒。
    ///
    /// 写入 profile patch，按引擎的 application 回报是否需要重启。
    private func toggle(_ p: NearPlugin, to on: Bool) async {
        guard !controlsLocked else { return }
        savingId = p.entryId
        defer { savingId = nil }
        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else {
            toast("引擎没跑，改不了")
            return
        }
        do {
            let reply = try await EngineState.shared.httpClient.call(
                base: base,
                token: token,
                endpoint: "pluginManager/setPluginEnabled",
                args: ["id": p.entryId, "enabled": on]
            )
            guard !Task.isCancelled, NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else { return }
            await list.refresh()
            guard !Task.isCancelled, NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else { return }
            toast(try NearPluginImport.result(reply.value, success: "「\(p.displayName)」" + (on ? "已启用" : "已停用")))
        } catch {
            guard !Task.isCancelled, NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else { return }
            toast("改不动：\(Self.describe(error))")
        }
    }

    // MARK: 尾部

    private var errorCard: some View {
        let text = list.lastError ?? ""
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                    .foregroundStyle(Palette.failDeep)
                Text("清单没读到")
                    .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                Spacer(minLength: 0)
            }
            Text(text)
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dim)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Task { @MainActor in await installer.refresh() }
            } label: {
                Text("再拉一次")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                    .foregroundStyle(Palette.ink)
            }
            .buttonStyle(.plain)
            .disabled(controlsLocked)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentCard(radius: 20)
        .padding(.horizontal, 16)
    }

    private var footer: some View {
        Text("下方清单显示引擎当前的有效状态。部分改动需重启引擎后生效，整组停用时组内插件也会显示为停用。")
            .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
            .foregroundStyle(Palette.dimFaint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22)
            .padding(.top, 2)
    }

    private static func describe(_ error: Error) -> String {
        if let failure = error as? SettingsRPCFailure { return failure.display }
        if let urlError = error as? URLError { return "连不上引擎：\(urlError.localizedDescription)" }
        return error.localizedDescription
    }
}

private extension View {
    func pluginRowBackground() -> some View {
        background {
            if VisualTheme.isStudio {
                StudioPanel()
            } else {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.card)
            }
        }
        .padding(.horizontal, 16)
    }
}

private struct PluginBundleRow: View {
    let bundle: NearPluginImport.Package
    let locked: Bool
    let toggle: () -> Void
    @State private var open = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(bundle.name).foregroundStyle(Palette.ink)
                Text(bundle.version + (bundle.enabled ? " · 已启用" : " · 未启用"))
                if let problem = bundle.problem {
                    Button { open.toggle() } label: {
                        Text(open ? problem : String(problem.prefix(180)))
                            .lineLimit(open ? nil : 2)
                            .foregroundStyle(Palette.failDeep)
                            .frame(minHeight: 44, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(open ? "收起错误" : "展开完整错误")
                }
            }
            Spacer(minLength: 4)
            Button(bundle.enabled ? "停用" : "启用", action: toggle)
                .buttonStyle(.bordered)
                .disabled(bundle.readOnly || locked)
        }
        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
        .foregroundStyle(Palette.dim)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .pluginRowBackground()
    }
}

private struct PluginRow: View {
    let p: NearPlugin
    let busy: Bool
    let locked: Bool
    let toggle: (Bool) -> Void
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                // 坏了的标红点，没坏的按启停给个灰点
                NearPill(round: true)
                    .fill(p.isBroken ? Palette.failDeep
                          : (p.enabled ? Palette.okText : Palette.dimFaint))
                    .frame(width: 6, height: 6)

                Text(p.displayName)
                    .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .medium))
                    .foregroundStyle(p.enabled ? Palette.ink : Palette.dim)
                    .lineLimit(1)

                Spacer(minLength: 8)

                if busy {
                    ProgressView().scaleEffect(0.5).frame(width: 14, height: 14)
                } else if !p.patchId.isEmpty {
                    Toggle("", isOn: Binding(
                        get: { p.enabled },
                        set: toggle
                    ))
                    .labelsHidden()
                    .tint(Palette.ink)
                    .disabled(locked)
                    .accessibilityLabel(p.displayName)
                } else {
                    Text("改不动")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.dimFaint)
                }
            }

            // 长报错只在展开时排全文。
            Text(p.stateLine(expanded: open))
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(p.isBroken ? Palette.failDeep : Palette.dim)
                .lineLimit(open ? nil : (p.isBroken ? 2 : 1))
                .fixedSize(horizontal: false, vertical: true)

            if open {
                Text(p.moduleName)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(Palette.dimFaint)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let d = p.desc, !d.isEmpty {
                    Text(d)
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("patch: " + (p.patchId.isEmpty ? "（没有，所以改不动）" : p.patchId))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(Palette.dimFaint)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .pluginRowBackground()
        .contentShape(Rectangle())
        .onTapGesture { open.toggle() }
        .accessibilityAction(named: open ? "收起详情" : "展开详情") { open.toggle() }
    }
}
