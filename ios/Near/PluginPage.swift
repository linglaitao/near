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
    @ObservedObject private var engine = NearEngine.shared
    // 切页、换引擎、手动停止都取消同一份读取。安装和启停写入另有独立任务。
    @State private var refreshRequest: UUID? = UUID()
    private struct RefreshKey: Equatable {
        let base: String?
        let request: UUID?
    }
    private enum Source: String, Identifiable {
        case file, folder
        var id: String { rawValue }
        var types: [UTType] {
            if self == .folder { return [.folder] }
            // iCloud 和第三方提供商可能只报告普通文件。暂存时仍按完整文件名检查后缀。
            var result: [UTType] = [.zip, .archive, .data]
            for ext in ["gz", "gzip", "tgz", "tar.gz"] {
                if let type = UTType(filenameExtension: ext), !result.contains(type) { result.append(type) }
            }
            return result
        }
    }
    @State private var picking: Source?
    @State private var adding = false
    @State private var submitted = false
    @State private var spec = ""
    @State private var detailsOpen = false
    @State private var confirmRestart = false
    @State private var copyStart = Date()
    @State private var selected: URL?
    @State private var staged: URL?
    @State private var importError: String?
    /// 正在启停的那一条（避免连点、也让按钮能转圈）
    @State private var savingId: String?
    @State private var pluginNotice: (id: String, name: String, text: String, failed: Bool)?

    var body: some View {
        // SettingsView 已提供 ScrollView。两类行都直接交给懒栈，避免整张长卡片先布局、再做材质合成。
        LazyVStack(spacing: 8) {
            importCard
            if installer.requiresRestart {
                Button("重启引擎并刷新插件") { confirmRestart = true }
                    .disabled(installer.busy || list.loading || savingId != nil || selected != nil)
                    .confirmationDialog("重启将暂时断开引擎连接", isPresented: $confirmRestart) {
                        Button("重启引擎") { installer.restartProfile() }
                        Button("取消", role: .cancel) {}
                    }
            }
            refreshControls
            if let warning = installer.warning {
                Text(warning)
                    .font(.caption).foregroundStyle(Palette.failDeep)
                    .padding(.horizontal, 22)
            }

            ForEach(installer.bundles) { bundle in
                let targeted = installer.bundleTarget == bundle.name
                PluginBundleRow(bundle: bundle, onLocked: lockFeedback,
                                progress: targeted ? installer.progress : nil,
                                report: targeted ? installer.report : nil, failed: installer.failed) {
                    Task { @MainActor in
                        guard canChange() else { return }
                        await installer.setEnabled(bundle)
                        if !Task.isCancelled, let report = installer.report { toast(String(report.prefix(160))) }
                    }
                }
            }

            if list.lastError != nil {
                errorCard
            }

            // 刷新失败或引擎移除条目时，原来的行已经不在，仍保留本次操作结果。
            if let notice = pluginNotice, !list.plugins.contains(where: { $0.entryId == notice.id }) {
                Text("「\(notice.name)」" + notice.text)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                    .foregroundStyle(notice.failed ? Palette.failDeep : Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 22)
            }

            if !list.plugins.isEmpty {
                pluginHeader
            }
            ForEach(list.plugins) { plugin in
                let notice = pluginNotice?.id == plugin.entryId ? pluginNotice : nil
                PluginRow(p: plugin, busy: savingId == plugin.entryId, onLocked: lockFeedback,
                          report: notice?.text, failed: notice?.failed == true) { on in
                    Task { @MainActor in await toggle(plugin, to: on) }
                }
            }

            footer
        }
        .padding(.top, 16)
        .task(id: RefreshKey(base: engine.baseUrl, request: refreshRequest)) {
            if refreshRequest != nil { await installer.refresh() }
        }
        .sheet(isPresented: $adding, onDismiss: { discardSelection() }) { installForm }
        .onDisappear { if !adding && picking == nil { discardSelection() } }
    }

    private var lockFeedback: (() -> Void)? {
        if selected != nil { return { toast("请先完成或取消上方的安装") } }
        if savingId != nil { return { toast("正在修改插件，请稍候") } }
        if let progress = installer.progress { return { toast(progress) } }
        if installer.refreshing || list.loading { return { toast("正在刷新插件清单，请稍候") } }
        return nil
    }

    private func canChange() -> Bool {
        if let lockFeedback {
            lockFeedback()
            return false
        }
        importError = nil
        pluginNotice = nil
        return true
    }

    // MARK: 本地安装

    private func discardSelection() {
        selected = nil
        if let copy = staged {
            staged = nil
            Task { await PluginStaging.remove(copy) }
        }
    }

    private func install() {
        if let progress = installer.progress { toast(progress); return }
        guard savingId == nil else { toast("正在切换插件，请稍候再安装"); return }
        let copy = staged
        let target = copy?.path ?? spec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !submitted, !target.isEmpty, selected == nil || copy != nil else { return }
        guard engine.phase == .running, engine.baseUrl != nil, engine.token != nil else {
            importError = "文件已保留，等引擎就绪后再点安装。" + (engine.lastError ?? engine.phase.label)
            return
        }
        // 暂存文件转交安装任务；离开页面也不能删掉引擎正在读取的文件。
        importError = nil
        staged = nil
        selected = nil
        pluginNotice = nil
        submitted = true
        Task { @MainActor in
            await installer.install(spec: target, staged: copy, enable: false)
        }
    }

    private var refreshControls: some View {
        HStack {
            Text("引擎插件清单").font(.subheadline)
            Spacer()
            if installer.refreshing || list.loading {
                ProgressView().controlSize(.small)
                Text(list.loading ? list.readStep : installer.readStep).font(.caption)
                if installer.progress == nil && savingId == nil && refreshRequest != nil {
                    Button("停止") { refreshRequest = nil }
                        .font(.caption)
                        .accessibilityLabel("停止读取插件清单")
                }
            } else {
                Button {
                    pluginNotice = nil
                    refreshRequest = UUID()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }.disabled(lockFeedback != nil)
            }
        }
        .frame(minHeight: 44)
        .padding(.horizontal, 22)
    }

    private var importCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                submitted = false
                importError = nil
                spec = ""
                detailsOpen = false
                adding = true
            } label: {
                Label("添加插件", systemImage: "plus.circle").frame(maxWidth: .infinity, minHeight: 44)
            }
            .disabled(installer.progress != nil || savingId != nil)
            if let progress = installer.progress {
                HStack { ProgressView(); Text(progress) }
            } else if let report = installer.report {
                Text(report).foregroundStyle(installer.failed ? Palette.failDeep : Palette.ink)
                    .textSelection(.enabled)
            }
        }
        .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
        .padding(12).contentCard(radius: 20).padding(.horizontal, 16)
    }

    private var installForm: some View {
        NavigationStack {
            Form {
                if submitted {
                    installResult
                } else {
                    if selected == nil {
                        Section {
                            Button { importError = nil; picking = .file } label: {
                                Label("选择文件", systemImage: "doc.zipper")
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            }
                            Button { importError = nil; picking = .folder } label: {
                                Label("选择文件夹", systemImage: "folder")
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            }
                        } header: {
                            Text("从文件添加插件")
                        } footer: {
                            Text("选择 ZIP、TGZ、tar.gz 压缩包或已解压的插件文件夹。压缩前后均限 24 MB，最多 4096 项。")
                        }
                    }
                    Section {
                        if let selected {
                            HStack {
                                Label(selected.lastPathComponent, systemImage: selected.hasDirectoryPath ? "folder" : "doc.zipper")
                                    .lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Button { importError = nil; discardSelection() } label: {
                                    Image(systemName: "xmark.circle.fill")
                                }.buttonStyle(.plain).accessibilityLabel("取消选择")
                            }
                            if staged == nil {
                                HStack {
                                    ProgressView()
                                    Text("等待文件提供商下载并复制")
                                    Text(copyStart, style: .timer).monospacedDigit()
                                }.font(.caption)
                            }
                        } else {
                            TextField("dsh-plugin-whale-pet", text: $spec)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .submitLabel(.go).onSubmit { install() }
                        }
                        if let importError {
                            Text(importError).font(.footnote).foregroundStyle(Palette.failDeep).textSelection(.enabled)
                        }
                    } header: {
                        Text(selected == nil ? "或输入插件包名" : "已选择")
                    } footer: {
                        Text("只安装信任的来源。插件以你的权限运行。仅支持在 package.json 声明 dsh.bundle.patch 的纯 JS 插件，不支持安装脚本和原生模块。")
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(installTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(submitted ? "关闭" : "取消") { adding = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if !submitted {
                        Button("安装") { install() }
                            .disabled(selected != nil ? staged == nil : spec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        // 压缩包由文件提供商交付可读副本，不要求原址打开权限。文件夹保留原址授权。
        .sheet(item: $picking) { source in
            AttachmentPicker(types: source.types, asCopy: source == .file, multiple: false) { urls in
                picking = nil
                guard let url = urls.first, selected == nil else { return }
                copyStart = Date()
                selected = url
                NearLog.log("plugin", "文件提供商已交付 \(source.rawValue)")
            }.id(source.id).ignoresSafeArea()
        }
        .task(id: selected) {
            guard let url = selected, staged == nil else { return }
            do {
                let copy = try await PluginStaging.copy(url, home: NearEngine.shared.dshHomePath)
                guard !Task.isCancelled, selected == url else {
                    await PluginStaging.remove(copy)
                    return
                }
                staged = copy
                NearLog.log("plugin", "插件已暂存")
            } catch {
                guard !Task.isCancelled, selected == url else { return }
                importError = "读取或复制「\(url.lastPathComponent)」失败 · " + error.localizedDescription
                NearLog.log("plugin", "暂存失败 \((error as NSError).code)")
                selected = nil
            }
        }
        .task(id: selected) {
            guard let url = selected else { return }
            do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
            guard !Task.isCancelled, selected == url, staged == nil else { return }
            importError = "等待文件提供商超过 30 秒，请先下载到本机再选择。"
            NearLog.log("plugin", "文件提供商超时")
            discardSelection()
        }
    }

    private var installTitle: String {
        if !submitted { return "添加插件" }
        if installer.progress != nil { return installer.bundleTarget == nil ? "插件安装中…" : "正在核对插件…" }
        if installer.failed { return installer.bundleTarget == nil ? "插件安装失败" : "安装状态尚未确认" }
        if installer.bundles.contains(where: { $0.name == installer.bundleTarget && $0.enabled }) { return "已启用" }
        return "已安装"
    }

    @ViewBuilder private var installResult: some View {
        if let progress = installer.progress {
            HStack {
                ProgressView()
                Text(progress)
                if let start = installer.startedAt { Text(start, style: .timer).monospacedDigit() }
            }
        }
        if let report = installer.report {
            Text(report).foregroundStyle(installer.failed ? Palette.failDeep : Palette.ink).textSelection(.enabled)
        }
        if let bundle = installer.bundles.first(where: { $0.name == installer.bundleTarget }) {
            LabeledContent(bundle.name, value: "版本 " + bundle.version)
            if !bundle.enabled && bundle.readOnlyReason == nil {
                Button("启用插件") { Task { @MainActor in await installer.setEnabled(bundle) } }
                    .disabled(installer.busy)
            }
        }
        DisclosureGroup(detailsOpen ? "收起安装详情" : "查看安装详情", isExpanded: $detailsOpen) {
            ForEach(Array(installer.steps.enumerated()), id: \.offset) { index, step in
                Text("\(index + 1). \(step)").font(.footnote)
            }
        }
        if installer.failed && !installer.busy {
            Button("返回添加插件") { submitted = false }
        }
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
        guard canChange() else { return }
        savingId = p.entryId
        defer { savingId = nil }
        let action = on ? "启用" : "停用"
        do {
            guard let base = NearEngine.shared.baseUrl, let token = NearEngine.shared.token else {
                throw EngineStateFailure("请先启动引擎")
            }
            // 写入超时或失败后配置仍可能已变。保留原始错误，回读一次，绝不重放写请求。
            let receipt: Result<Bool, Error>
            do {
                let reply = try await EngineState.shared.httpClient.call(
                    base: base, token: token,
                    endpoint: "pluginManager/setPluginEnabled",
                    args: ["id": p.entryId, "enabled": on]
                )
                let restart = try NearPluginImport.needsRestart(reply.value, target: p.entryId, enabled: on)
                receipt = .success(restart)
            } catch {
                receipt = .failure(error)
            }
            try Task.checkCancellation()
            guard NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else {
                throw EngineStateFailure("引擎已重启，请刷新确认")
            }
            await list.refresh()
            try Task.checkCancellation()
            guard NearEngine.shared.baseUrl == base, NearEngine.shared.token == token else {
                throw EngineStateFailure("引擎已重启，请刷新确认")
            }
            let restart = try receipt.get()
            let message: String
            if restart {
                message = "\(action)配置已保存 · 重启引擎后生效"
            } else {
                if let error = list.lastError { throw EngineStateFailure(error) }
                guard let current = list.plugins.first(where: { $0.entryId == p.entryId }) else {
                    throw EngineStateFailure("刷新后找不到此插件")
                }
                if on && current.isBroken { throw EngineStateFailure(current.stateLine(expanded: true)) }
                guard current.enabled == on else {
                    throw EngineStateFailure(on ? "仍为停用，请检查所属安装包和上级分组" : "回读仍为启用")
                }
                message = "已\(action)"
            }
            pluginNotice = (p.entryId, p.displayName, message, false)
            toast("「\(p.displayName)」" + message)
        } catch {
            guard !Task.isCancelled else { return }
            let reason = "\(action)未确认 · " + Self.describe(error)
            pluginNotice = (p.entryId, p.displayName, reason, true)
            toast("「\(p.displayName)」" + String(reason.prefix(160)))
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
                pluginNotice = nil
                refreshRequest = UUID()
            } label: {
                Text("再拉一次")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                    .foregroundStyle(Palette.ink)
            }
            .buttonStyle(.plain)
            .disabled(lockFeedback != nil)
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
        if error is URLError { return EngineConnectionIssue.describe(error, base: NearEngine.shared.baseUrl) }
        return error.localizedDescription
    }
}

private extension View {
    // 忙碌时只解释原因，不让系统开关先翻到未经引擎确认的状态。
    func pluginActionLock(_ feedback: (() -> Void)?) -> some View {
        disabled(feedback != nil)
            .overlay {
                if let feedback {
                    Color.clear.contentShape(Rectangle()).onTapGesture(perform: feedback)
                }
            }
    }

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
    let onLocked: (() -> Void)?
    let progress: String?
    let report: String?
    let failed: Bool
    let toggle: () -> Void
    @State private var open = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(bundle.name).foregroundStyle(Palette.ink)
                Text(bundle.version + (bundle.enabled ? " · 已启用" : " · 未启用"))
                if let reason = bundle.readOnlyReason {
                    Text(NearPlugin.readOnlyMessage(reason))
                }
                if let progress {
                    Text(progress).foregroundStyle(Palette.ink)
                } else if let report {
                    Text(report).foregroundStyle(failed ? Palette.failDeep : Palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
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
            if progress != nil {
                ProgressView().frame(width: 60, height: 44)
            } else if bundle.readOnlyReason == nil {
                Button(action: toggle) {
                    Text(bundle.enabled ? "停用" : "启用").frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .foregroundStyle(Palette.ink)
                .pluginActionLock(onLocked)
                .accessibilityLabel((bundle.enabled ? "停用" : "启用") + bundle.name)
            }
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
    let onLocked: (() -> Void)?
    let report: String?
    let failed: Bool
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

                // 展开详情只响应名称区，避免整行手势和 Toggle 竞争。
                Button { open.toggle() } label: {
                    HStack(spacing: 6) {
                        Text(p.displayName)
                            .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .medium))
                            .foregroundStyle(p.enabled ? Palette.ink : Palette.dim)
                            .lineLimit(1)
                        Image(systemName: open ? "chevron.up" : "chevron.down")
                            .font(.caption2).foregroundStyle(Palette.dim)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(open ? "收起详情" : "展开详情")

                if busy {
                    ProgressView().frame(width: 52, height: 44).accessibilityLabel("正在修改插件")
                } else if !p.patchId.isEmpty && p.readOnlyReason == nil {
                    Toggle("", isOn: Binding(
                        get: { p.enabled },
                        set: toggle
                    ))
                    .labelsHidden()
                    .tint(Palette.ink)
                    .pluginActionLock(onLocked)
                    .accessibilityLabel(p.displayName)
                } else {
                    Text("只读")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.dimFaint)
                }
            }

            if p.patchId.isEmpty || p.readOnlyReason != nil {
                Text(NearPlugin.readOnlyMessage(p.readOnlyReason))
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dim)
            }
            if let report {
                Text(report)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                    .foregroundStyle(failed ? Palette.failDeep : Palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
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
    }
}
