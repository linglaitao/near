import SwiftUI

// MARK: - 「AI 能用什么」页
//
// 这一页解决一个特别具体的困惑：模型在会话里说「本机没有音频输出通道 /
// 没装 ffmpeg / afplay，所以放不了歌」—— 它不是在拒绝，它是**真的没有那几条
// 工具**。可能的原因有三条，页面上得能当场分开：
//
//   1. App 的能力表里本来就没有（那是我的事）
//   2. 表里有，但 MCP 端点没登记进引擎（`mcp-manager.servers` 里没有 near-local）
//   3. 登记了，但引擎那头没连上 / 没把工具列出去
//
// 所以这页除了列清单，还要**实时自测**：点一下就连自己的 `/mcp`，走一次真实
// initialize + tools/list，检查 device 总入口或旧版逐项工具。
//
// 规矩：**只报测出来的东西。** 没测就是「没测」，不是「应该没问题」。

struct ToolListPage: View {

    var toast: (String) -> Void

    @State private var checking = false
    /// 自测结果：nil = 还没测
    @State private var probeLine: String?
    @State private var probeOK: Bool?
    /// 从 /mcp 拿回来的名字。空数组「测过但是零条」跟 nil「没测」是两件事
    @State private var remoteNames: [String]?
    @State private var expanded: Set<String> = []

    private var local: [NearAbility] { NearAbilityRegistry.all }
    private var viaDevice: Bool {
        remoteNames?.contains(NearAbilityRegistry.deviceName) ?? true
    }


    var body: some View {
        VStack(spacing: 18) {
            Color.clear.frame(height: 8)

            // 第一块：这一层跟引擎的关系，以及自测按钮
            group("引擎那边看得到吗", rows: [
                kv("本地能力表", "\(local.count) 条"),
                kv("MCP 端点", NearMCPServer.shared.isRunning
                    ? NearMCPServer.shared.endpoint
                    : "还没起来"),
                kv("登记名", NearMCPRegister.serverName),
                // **patch 里写的是不是当前端口 / 引擎有没有重启过。**
                // 0.2.2-rc.1 的 MCP 登记走 home 级 cordis.patch.yml，
                // 而那东西只在 boot 时读一次 —— 端口或文件晚于引擎启动，
                // 模型手上就还是没工具。这一行把「未生效」摆明
                kv("登记落点", NearMCPPatch.registeredPort().map {
                    $0 == NearMCPServer.shared.port
                        ? "cordis.patch.yml · :\($0)"
                        : "cordis.patch.yml · :\($0)（与当前端口不一致，待重启引擎）"
                } ?? "cordis.patch.yml · 还没写")
            ])

            selfTestCard

            // 第二块：清单
            ForEach(groups) { g in
                capabilityGroup(g.title, g.list)
            }

            Text("这里列出本机支持的命令。展开可查看调用方式和参数。")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .foregroundStyle(Palette.dimFaint)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.top, 2)
        }
        .task {
            // 进页面先自动测一次：主人看到这页就是为了知道「到底通没通」
            await runSelfTest()
        }
    }

    // MARK: 自测

    private var selfTestCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if checking {
                    ProgressView().scaleEffect(0.6).frame(width: 14, height: 14)
                } else if let ok = probeOK {
                    Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
                        .foregroundStyle(ok ? Palette.okText : Palette.failDeep)
                }

                Text(checking ? "正在连自己的 /mcp…" : (probeLine ?? "还没测"))
                    .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
                    .foregroundStyle(Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 8)

                Button {
                    Task { await runSelfTest(force: true) }
                } label: {
                    Text("重测")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(NearPill().fill(Color.white.opacity(0.9)))
                        .overlay(NearPill().strokeBorder(Palette.hairline.opacity(0.3), lineWidth: 1))
                }
                .buttonStyle(RowPressStyle())
                .disabled(checking)
            }

            // 自测直连 App，返回裸名。device 统一分发本地命令，旧端点才逐项比对。
            if let remote = remoteNames {
                let got = Set(remote)
                let missing: [String] = got.contains(NearAbilityRegistry.deviceName) ? []
                    : local.map { $0.name }.filter { !got.contains($0) }.sorted()
                if !missing.isEmpty {
                    Text("这个端点没列出：\(missing.joined(separator: "、"))")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.failDeep)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(viaDevice ? "端点自测通过，\(local.count) 条能力均经 device 调用。"
                                   : "端点自测通过，已列出全部 \(local.count) 条能力。")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.okText)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("注意：这只证明「App 里确实有」，不证明「引擎收到了」。"
                         + "引擎那头只能从会话里实际调一次才算数。")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.dimFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
        .contentCard(radius: 20)
        .padding(.horizontal, 16)
    }

    /// 真去连一次。走的是跟自己握手那条路（`NearMCPRegister.probe` 里同一套），
    /// 但这次还要把 `tools/list` 的结果拿回来。
    ///
    /// 标 `@MainActor`：它要改 `@State`，而这些 State 只许在主线程动
    @MainActor
    private func runSelfTest(force: Bool = false) async {
        if checking { return }
        checking = true
        defer { checking = false }

        let port = NearMCPServer.shared.port
        guard port > 0 else {
            probeOK = false
            probeLine = "MCP 端点还没起来（端口 0）—— 引擎那边现在看不到任何工具"
            // **失败时置 nil，不是空数组。** 空数组的意思是「测过了，一条都没有」，
            // 下面那段比对会把本地每一条都报成"引擎没收到" —— 那是假警报。
            // nil 才是「没测成」，界面就不摆比对结论
            remoteNames = nil
            return
        }
        if let why = await NearMCPRegister.probe(port: port) {
            probeOK = false
            probeLine = "自测没过：\(why)"
            remoteNames = nil
            return
        }
        // `listToolNames` 拿不到时也返回空数组 —— 跟「测过但是零条」区分不开。
        // 所以握手之后再自己判一次：真零条才当空
        let names = await NearMCPRegister.listToolNames(port: port)
        if names.isEmpty {
            probeOK = false
            probeLine = "握手通了，但 tools/list 是空的 —— 这条不对，得查"
            remoteNames = nil
        } else {
            probeOK = true
            probeLine = "握手通了，tools/list 回了 \(names.count) 条"
            remoteNames = names
        }
        if force { toast("测过了，看上面那行") }
    }

    // MARK: 清单

    /// 一组能力。**必须是具名 struct，不能拿元组。**
    ///
    /// `ForEach(grouped(), id: \.name)` 这种写法**编不过** ——
    /// Swift 的 key path 不能指向元组元素（`key path cannot refer to tuple
    /// element 'name'`）。同一类错在 `Array(x.enumerated())` 上也会犯（
    /// `\.element.xxx` 一样悬空）。所以分组结果用 struct 装
    private struct AbilityGroup: Identifiable {
        let title: String
        let list: [NearAbility]
        var id: String { title }
    }

    private var groups: [AbilityGroup] {
        var order: [String] = []
        var map: [String: [NearAbility]] = [:]
        for a in local {
            let g = Self.groupName(a.name)
            if map[g] == nil { order.append(g); map[g] = [] }
            map[g]?.append(a)
        }
        return order.map { AbilityGroup(title: $0, list: map[$0] ?? []) }
    }

    private static func groupName(_ n: String) -> String {
        if n.hasPrefix("character_") { return "角色" }
        if n.hasPrefix("calendar_") { return "日历" }
        if n.hasPrefix("reminder_") { return "提醒事项" }
        if n.hasPrefix("clipboard_") { return "剪贴板" }
        if n.hasPrefix("music_") { return "音乐" }
        if n.hasPrefix("map_") { return "攻击地图" }
        if n.hasPrefix("phone_") { return "操控手机" }
        switch n {
        case "speak": return "朗读"
        case "notify": return "通知"
        case "location_current": return "定位"
        case "device_status": return "设备"
        case "photo_latest": return "照片"
        case "app_context": return "App 上下文"
        default: return "其他"
        }
    }

    private func capabilityGroup(_ title: String, _ list: [NearAbility]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                    .tracking(0.6)
                    .foregroundStyle(Palette.dim)
                Text("\(list.count)")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dimFaint)
                Spacer()
            }
            .padding(.horizontal, 6)

            VStack(spacing: 0) {
                // **用下标，不用 `Array(list.enumerated())` + `\.element.name`。**
                // 元组不支持 key path（`key path cannot refer to tuple element`），
                // `ForEach(Array(x.enumerated()), id: \.element.xxx)` 这种看着很顺的
                // 写法在 Swift 里是编不过的
                ForEach(Array(list.indices), id: \.self) { i in
                    abilityRow(list[i])
                    if i < list.count - 1 {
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

    private func abilityRow(_ a: NearAbility) -> some View {
        let open = expanded.contains(a.name)
        let delivered = remoteNames.map { viaDevice || $0.contains(a.name) }
        return Button {
            if open { expanded.remove(a.name) } else { expanded.insert(a.name) }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(a.name)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(Palette.ink)
                    Spacer(minLength: 8)
                    if let d = delivered {
                        Image(systemName: d ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                            .foregroundStyle(d ? Palette.okText : Palette.failDeep)
                    }
                    Image(systemName: VisualTheme.isStudio ? "square" : "chevron.right")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .semibold))
                        .foregroundStyle(Palette.chevron)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }

                Text(a.summary)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dim)
                    .lineLimit(open ? nil : 1)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)

                if open {
                    let call = viaDevice
                        ? "\(Self.publicName(NearAbilityRegistry.deviceName))(name: \"\(a.name)\", args: {…})"
                        : Self.publicName(a.name)
                    Text("模型用它调：\(call)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(Palette.tagText)
                        .fixedSize(horizontal: false, vertical: true)

                    if !a.params.isEmpty {
                        Text(a.params.map { p in
                            p.key + (p.required ? "（必填）" : "")
                        }.joined(separator: " · "))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(Palette.dimFaint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
    }

    /// 引擎算出来的公开名。跟 `dsh-mcp-client` 里的 `publicToolName` 同一个规则：
    /// 非 `[A-Za-z0-9_-]` 换成 `_`，超 64 字就截断拼 12 位 sha256 前缀。
    /// 我们的名字都短、全小写下划线，所以永远是干净那一种 ——
    /// 但还是照规则算，别硬拼字符串，哪天加个带点的名字就错了
    static func publicName(_ raw: String) -> String {
        let joined = "mcp__\(NearMCPRegister.serverName)__\(raw)"
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        // `Character(_:)` 不吃 Unicode.Scalar，得先转成 String
        let normalized = String(joined.unicodeScalars.map {
            allowed.contains($0) ? Character(String($0)) : "_"
        })
        // 干净且不超长：原样就是公开名
        if normalized == joined && normalized.count <= 64 { return normalized }
        // **脏名字这一支算不准，就明说算不准。**
        //
        // 引擎那边是「截到 51 位 + `_` + 12 位 sha256 前缀」，我这儿没有现成的
        // sha256（不引 CryptoKit）。给个假的截断版最糟：它看着像个合法名字，
        // 比对永远 false，页面上报"引擎没收到"，而实际可能好得很 ——
        // 那是个**没有任何信号告诉你它错了**的假警报。
        // 宁可返回空串，页面见到空串就标「这个名字算不准，请看原始列表」
        return ""
    }

    // MARK: 小组件

    private struct KV: Identifiable {
        let k: String
        let v: String
        var id: String { k }
    }

    private func group(_ title: String, rows: [KV]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .tracking(0.6)
                .foregroundStyle(Palette.dim)
                .padding(.horizontal, 6)

            VStack(spacing: 0) {
                // 同 `capabilityGroup`：元组不支持 key path，用下标
                ForEach(Array(rows.indices), id: \.self) { i in
                    HStack(spacing: 12) {
                        Text(rows[i].k)
                            .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                            .foregroundStyle(Palette.ink)
                        Spacer(minLength: 8)
                        Text(rows[i].v)
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                            .foregroundStyle(Palette.dim)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)

                    if i < rows.count - 1 {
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

    private func kv(_ k: String, _ v: String) -> KV { KV(k: k, v: v) }
}
