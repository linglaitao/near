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
// `initialize` + `tools/list`，把引擎那边**真正会看到**的名字拉回来跟本地表对。
// 对不上就在这儿说清楚，别让主人自己去猜。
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

    var body: some View {
        VStack(spacing: 18) {
            Color.clear.frame(height: 8)

            // 第一块：这一层跟引擎的关系，以及自测按钮
            group("引擎那边看得到吗", rows: [
                kv("本地能力表", "\(local.count) 条"),
                kv("MCP 端点", NearMCPServer.shared.isRunning
                    ? NearMCPServer.shared.endpoint
                    : "还没起来"),
                kv("登记名", NearMCPRegister.serverName)
            ])

            selfTestCard

            // 第二块：清单
            ForEach(grouped(), id: \.name) { g in
                capabilityGroup(g.name, g.list)
            }

            Text("能力表是唯一真相源：这里没有的，模型根本看不见 —— 不是「调用失败」，是「这事它不会」。")
                .font(.system(.caption))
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
                        .font(.system(.footnote))
                        .foregroundStyle(ok ? Palette.okText : Palette.failDeep)
                }

                Text(checking ? "正在连自己的 /mcp…" : (probeLine ?? "还没测"))
                    .font(.system(.footnote))
                    .foregroundStyle(Palette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 8)

                Button {
                    Task { await runSelfTest(force: true) }
                } label: {
                    Text("重测")
                        .font(.system(.caption, weight: .semibold))
                        .foregroundStyle(Palette.ink)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.9)))
                        .overlay(Capsule().strokeBorder(Palette.hairline.opacity(0.3), lineWidth: 1))
                }
                .buttonStyle(RowPressStyle())
                .disabled(checking)
            }

            // 对不上就摆出来：差哪几条，一眼能看见
            if let remote = remoteNames {
                let localNames = Set(local.map { $0.name })
                let missing = localNames.subtracting(remote).sorted()
                if !missing.isEmpty {
                    Text("引擎没收到：\(missing.joined(separator: "、"))")
                        .font(.system(.caption2))
                        .foregroundStyle(Palette.failDeep)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("本地 \(localNames.count) 条，引擎那边一条不少。")
                        .font(.system(.caption2))
                        .foregroundStyle(Palette.okText)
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
            remoteNames = []
            return
        }
        if let why = await NearMCPRegister.probe(port: port) {
            probeOK = false
            probeLine = "自测没过：\(why)"
            remoteNames = []
            return
        }
        let names = await NearMCPRegister.listToolNames(port: port)
        remoteNames = names
        if names.isEmpty {
            probeOK = false
            probeLine = "握手通了，但 tools/list 是空的 —— 这条不对，得查"
        } else {
            probeOK = true
            probeLine = "握手通了，tools/list 回了 \(names.count) 条"
        }
        if force { toast("测过了，看上面那行") }
    }

    // MARK: 清单

    /// 按名字前缀分组。`character_*` / `calendar_*` 这样分，
    /// 比一条条平铺好读
    private func grouped() -> [(name: String, list: [NearAbility])] {
        var order: [String] = []
        var map: [String: [NearAbility]] = [:]
        for a in local {
            let g = Self.groupName(a.name)
            if map[g] == nil { order.append(g); map[g] = [] }
            map[g]?.append(a)
        }
        return order.map { (name: $0, list: map[$0] ?? []) }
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
                    .font(.system(.caption))
                    .tracking(0.6)
                    .foregroundStyle(Palette.dim)
                Text("\(list.count)")
                    .font(.system(.caption2))
                    .foregroundStyle(Palette.dimFaint)
                Spacer()
            }
            .padding(.horizontal, 6)

            VStack(spacing: 0) {
                ForEach(Array(list.enumerated()), id: \.element.name) { i, a in
                    abilityRow(a)
                    if i < list.count - 1 {
                        Divider()
                            .overlay(Palette.hairline.opacity(0.14))
                            .padding(.leading, 16)
                    }
                }
            }
            .contentCard(radius: 20)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .padding(.horizontal, 16)
    }

    private func abilityRow(_ a: NearAbility) -> some View {
        let open = expanded.contains(a.name)
        // 引擎那边的 tools/list 里有没有这个名字 —— 这是这一页唯一"实测"的列
        let delivered = remoteNames?.contains(a.name)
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
                            .font(.system(.caption2))
                            .foregroundStyle(d ? Palette.okText : Palette.failDeep)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(.caption2, weight: .semibold))
                        .foregroundStyle(Palette.chevron)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }

                Text(a.summary)
                    .font(.system(.caption2))
                    .foregroundStyle(Palette.dim)
                    .lineLimit(open ? nil : 1)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)

                if open, !a.params.isEmpty {
                    Text(a.params.map { p in
                        p.key + (p.required ? "（必填）" : "")
                    }.joined(separator: " · "))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(Palette.dimFaint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPressStyle())
    }

    // MARK: 小组件

    private func group(_ title: String, rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(.caption))
                .tracking(0.6)
                .foregroundStyle(Palette.dim)
                .padding(.horizontal, 6)

            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { i, r in
                    HStack(spacing: 12) {
                        Text(r.0)
                            .font(.system(.subheadline))
                            .foregroundStyle(Palette.ink)
                        Spacer(minLength: 8)
                        Text(r.1)
                            .font(.system(.caption))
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
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .padding(.horizontal, 16)
    }

    private func kv(_ k: String, _ v: String) -> (String, String) { (k, v) }
}
