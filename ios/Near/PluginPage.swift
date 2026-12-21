import SwiftUI

// MARK: - 「插件」页
//
// 这一页以前写的是「引擎不支持」—— 那半对：
//   · **装 / 卸在 iOS 上真不行**（引擎原话 `ERR_OHOS_PLUGIN_INSTALL_UNAVAILABLE`：
//     装插件要 fork pnpm，iOS 起不了子进程）
//   · **列清单是可以的**（`pluginManager/listPlugins`），启停也可以
// 所以这页从「什么都不支持」改成「能看、能启停、不能装」。
//
// 规矩：**只报引擎说的。** 启停状态用引擎的 `enabled`（含被祖先组关掉的情况），
// 加载状态用 `fiberPhase`，坏了的原话用 `diagnostic` —— 一个都不自己推。

struct PluginPage: View {

    var toast: (String) -> Void

    @ObservedObject private var list = NearPluginList.shared
    @State private var expanded: Set<String> = []
    /// 正在启停的那一条（避免连点、也让按钮能转圈）
    @State private var savingId: String?

    var body: some View {
        VStack(spacing: 18) {
            Color.clear.frame(height: 8)

            // 第一块：这层到底能干什么。**先说清边界**，
            // 免得主人点了半天才发现「装不了」
            boundaries

            if list.lastError != nil, list.plugins.isEmpty {
                // `errorCard` 是 computed property（没参数），不是函数 ——
                // 这里原来写成 `errorCard(err)`，编译报
                // `cannot call value of non-function type 'some View'`
                errorCard
            }

            if !list.plugins.isEmpty {
                pluginGroup
            }

            footer
        }
        .task {
            // 进页面自动拉一次。`refresh` 自己有重入保护，
            // 反复进出不会叠请求
            await list.refresh()
        }
    }

    // MARK: 边界

    private var boundaries: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "info.circle")
                    .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                    .foregroundStyle(Palette.inkSoft)
                Text("iOS 上能做什么")
                    .font(VisualTheme.isStudio ? .studio() : .system(.subheadline, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                Spacer(minLength: 0)
            }

            bullet("能看", "引擎里现在有哪些插件、哪些在跑、哪些起不来（含引擎原话）。")
            bullet("能启停", "改了写回引擎的 profile patch，重启引擎后生效。")
            bullet("不能装、不能卸",
                   "装插件要 fork pnpm 跑子进程，iOS 上起不了。引擎自己会回 "
                   + "ERR_OHOS_PLUGIN_INSTALL_UNAVAILABLE —— 这一条不是 App 的限制。")
            bullet("不能装", "想加插件得连电脑，或者换可以跑 pnpm 的环境。")
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentCard(radius: 20)
        .padding(.horizontal, 16)
    }

    private func bullet(_ head: String, _ body: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Text("·")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .foregroundStyle(Palette.dimFaint)
            VStack(alignment: .leading, spacing: 2) {
                Text(head)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .semibold))
                    .foregroundStyle(Palette.inkSoft)
                Text(body)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: 清单

    private var pluginGroup: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("引擎里现在这些")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                    .tracking(0.6)
                    .foregroundStyle(Palette.dim)
                Text("\(list.plugins.count)")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dimFaint)
                Spacer()
                if list.loading {
                    ProgressView().scaleEffect(0.5).frame(width: 12, height: 12)
                }
            }
            .padding(.horizontal, 6)

            VStack(spacing: 0) {
                ForEach(Array(list.plugins.indices), id: \.self) { i in
                    pluginRow(list.plugins[i])
                    if i < list.plugins.count - 1 {
                        Divider()
                            .overlay(Palette.hairline.opacity(0.14))
                            .padding(.leading, 16)
                    }
                }
            }
            .contentCard(radius: 20)
            .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 20, style: .continuous))
        }
        .padding(.horizontal, 16)
    }

    private func pluginRow(_ p: NearPlugin) -> some View {
        let open = expanded.contains(p.entryId)
        // **能不能点开关**：引擎给了 patchId 才谈得上改。
        // 空 patchId = 这条不在 profile patch 里（装进来的依赖），改不动
        let switchable = !p.patchId.isEmpty
        let busy = savingId == p.entryId

        return VStack(alignment: .leading, spacing: 6) {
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
                } else if switchable {
                    Toggle("", isOn: Binding(
                        get: { p.enabled },
                        set: { on in Task { @MainActor in await toggle(p, to: on) } }
                    ))
                    .labelsHidden()
                    .tint(Palette.ink)
                    .disabled(savingId != nil)
                } else {
                    Text("改不动")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.dimFaint)
                }
            }

            // 状态一行。**坏了才铺开说原因**，好的只写一句
            Text(p.stateLine)
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(p.isBroken ? Palette.failDeep : Palette.dim)
                .lineLimit(open || p.isBroken ? nil : 1)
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
        .contentShape(Rectangle())
        .onTapGesture {
            if open { expanded.remove(p.entryId) } else { expanded.insert(p.entryId) }
        }
    }

    // MARK: 启停

    /// 启停一条。
    ///
    /// `pluginManager/setPluginEnabled`。**参数名是 `id` 和 `enabled`，扁平传**
    /// —— 照 `typert.remote-client.js` 里的声明：两个参数都是 `source: 'json'`，
    /// 意思是直接摆在最外层；跟 `session/projections` 那种包一层 `request` 的
    /// 不是一回事（那个接口的参数名就叫 `request`）。包错了引擎会直接拒。
    ///
    /// **写的是 profile patch，不是当场生效** —— 引擎要重启才重载，
    /// 所以写完立刻重拉清单，界面显示的还是引擎现在的真状态，
    /// 再补一句「重启后生效」，别让人以为点了没反应
    private func toggle(_ p: NearPlugin, to on: Bool) async {
        guard savingId == nil else { return }
        savingId = p.entryId
        defer { savingId = nil }
        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else {
            toast("引擎没跑，改不了")
            return
        }
        do {
            _ = try await EngineState.shared.httpClient.call(
                base: base,
                token: token,
                endpoint: "pluginManager/setPluginEnabled",
                args: ["id": p.entryId, "enabled": on]
            )
            await list.refresh()
            toast(on ? "「\(p.displayName)」已启用 · 重启引擎后生效"
                     : "「\(p.displayName)」已停用 · 重启引擎后生效")
        } catch {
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
                Task { @MainActor in await list.refresh() }
            } label: {
                Text("再拉一次")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                    .foregroundStyle(Palette.ink)
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentCard(radius: 20)
        .padding(.horizontal, 16)
    }

    private var footer: some View {
        Text("清单来自 pluginManager/listPlugins。启停写的是 profile patch，重启引擎后生效；"
             + "被别的组关掉的插件在这里会显示成停用 —— 那是引擎的有效值，不是配错。")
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
