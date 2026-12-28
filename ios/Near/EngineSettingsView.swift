import SwiftUI

// MARK: - 引擎设置：照 schema 渲染
//
// 这一页里**没有一个值是本地的**。屏幕上每一行都来自 `settings/describe`，
// 改一下就 `settings/update` 回去，回包立刻替换本地那条。
// 页面本身不知道有哪些字段 —— 字段是 schema 给的。

struct EngineSettingsPage: View {

    @ObservedObject private var settings = EngineSettings.shared
    @ObservedObject private var engine = NearEngine.shared

    var toast: (String) -> Void

    /// 默认展开这几个：改得最多的三个
    @State private var expanded: Set<String> = ["agent-default-model", "permission", "subagent"]
    @State private var editor: FieldEditor?
    @State private var rawBox: RawBox?
    @State private var busyNamespace: String?
    #if DEBUG
    @State private var selfCheck: [SettingsSelfCheckLine]?
    @State private var showSelfCheck = false
    #endif

    var body: some View {
        VStack(spacing: 16) {
            statusCard

            if settings.namespaces.isEmpty {
                emptyCard
            } else {
                ForEach(settings.namespaces) { ns in
                    namespaceCard(ns)
                }
            }

            #if DEBUG
            debugCard
            #endif
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .task {
            if settings.namespaces.isEmpty { await settings.refresh() }
        }
        .sheet(item: $editor) { box in
            FieldEditorSheet(box: box) { text in
                save(box, text: text)
            }
        }
        .sheet(item: $rawBox) { box in
            RawJSONSheet(box: box)
        }
    }

    // MARK: 顶部状态

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                NearPill(round: true)
                    .fill(tint)
                    .frame(width: 8, height: 8)
                Text(engine.phase == .running ? "引擎在跑 · 直接读写它" : "引擎没起来")
                    .font(VisualTheme.isStudio ? .studio() : .system(.subheadline, weight: .medium))
                    .foregroundStyle(Palette.ink)
                Spacer()
                Button {
                    Task { await settings.refresh() }
                } label: {
                    Text(settings.loading ? "读取中" : "重读")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                        .foregroundStyle(settings.loading ? Palette.dim : Palette.blue)
                }
                .disabled(settings.loading)
            }

            // writable / hasDocument 是引擎自己说的，照实摆，不粉饰
            HStack(spacing: 10) {
                tag(settings.writable ? "可写" : "只读", on: settings.writable)
                tag(settings.hasDocument ? "有配置文件" : "无配置文件", on: settings.hasDocument)
                tag("\(settings.namespaces.count) 个配置域", on: !settings.namespaces.isEmpty)
                Spacer()
            }

            if let err = settings.lastError {
                Text(err)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(Palette.failDeep)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let at = settings.updatedAt {
                Text("读于 \(Self.clock.string(from: at))" +
                     (settings.writable ? "" : " · 引擎说不可写"))
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.hintGray)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .contentCard(radius: 18)
    }

    private var tint: Color {
        if settings.lastError != nil { return Palette.fail }
        return engine.phase == .running ? Palette.green : Palette.dotGray
    }

    private func tag(_ text: String, on: Bool) -> some View {
        Text(text)
            .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .medium))
            .foregroundStyle(on ? Palette.okText : Palette.dim)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                NearPill().fill(on ? Palette.green.opacity(0.12) : Color(hex: 0x788CAA).opacity(0.10))
            )
    }

    private var emptyCard: some View {
        VStack(spacing: 10) {
            Text(settings.loading ? "正在读引擎的设置…" : "还没有读到任何配置域")
                .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                .foregroundStyle(Palette.ink)
            Text(engine.phase == .running
                 ? "点上面的「重读」再试一次"
                 : "先去「设置 → 引擎」把它启动起来")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .foregroundStyle(Palette.dim)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 26)
        .contentCard(radius: 18)
    }

    // MARK: 一个配置域

    private func namespaceCard(_ ns: SettingsNamespace) -> some View {
        let open = expanded.contains(ns.ns)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(Motion.spring(response: 0.22, dampingFraction: 0.86)) {
                    if open { expanded.remove(ns.ns) } else { expanded.insert(ns.ns) }
                }
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(SettingsNaming.sectionTitle(for: ns.ns))
                            .font(VisualTheme.isStudio ? .studio() : .system(.callout, weight: .medium))
                            .foregroundStyle(Palette.ink)
                        Text(ns.ns + " · rev \(ns.revision)" + (ns.isLive ? " · 改完立即生效" : " · \(ns.applies)"))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(Palette.hintGray)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    if busyNamespace == ns.ns {
                        ProgressView().scaleEffect(0.7)
                    }
                    Image(systemName: open ? "chevron.up" : "chevron.down")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .semibold))
                        .foregroundStyle(Palette.chevron)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(RowPressStyle())

            if open {
                Divider().overlay(Palette.hairline.opacity(0.14)).padding(.horizontal, 16)
                if let root = ns.root {
                    VStack(spacing: 0) {
                        ForEach(Array(root.fields.enumerated()), id: \.element.id) { index, field in
                            fieldRow(ns: ns, field: field, level: 0)
                            if index < root.fields.count - 1 {
                                Divider()
                                    .overlay(Palette.hairline.opacity(0.10))
                                    .padding(.leading, 16)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                } else {
                    Text("这个域的 schema 展开失败，只能看原始 JSON")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                        .foregroundStyle(Palette.dim)
                        .padding(16)
                }

                HStack(spacing: 12) {
                    Button("原始 value") {
                        rawBox = RawBox(title: ns.ns + " · value", text: ns.rawJSON(), mono: false)
                    }
                    Button("原始 schema") {
                        rawBox = RawBox(title: ns.ns + " · schema", text: ns.rawSchemaJSON(), mono: false)
                    }
                    Spacer()
                }
                .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                .foregroundStyle(Palette.blue)
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous).fill(Color.white)
        )
        .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 18, style: .continuous))
    }

    // MARK: 一行字段

    @ViewBuilder
    private func fieldRow(ns: SettingsNamespace, field: SettingsSchemaField, level: Int) -> some View {
        let node = field.node
        // 引擎说这是凭据（meta.role == secret，或 secrets 列表里有这条路径）：
        // 值读不回来，只给「已设置 / 未设置」
        let secretSet = ns.secretState(field.name)
        let isSecret = secretSet != nil || node.meta.role == "secret"

        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(field.title)
                        .font(.system(level > 0 ? .footnote : .callout))
                        .foregroundStyle(Palette.ink)
                    if ns.isUserSet(field.name) {
                        Text("改过")
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                            .foregroundStyle(Palette.blue)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(NearPill().fill(Palette.blue.opacity(0.10)))
                    }
                    if isSecret {
                        Text("凭据")
                            .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                            .foregroundStyle(Palette.warn)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(NearPill().fill(Palette.warn.opacity(0.16)))
                    }
                }
                if let hint = SettingsNaming.hint(for: field.name) ?? extraHint(node) {
                    Text(hint)
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.hintGray)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 8)

            trailingControl(ns: ns, field: field, level: level)
        }
        .padding(.leading, 16 + CGFloat(level) * 14)
        .padding(.trailing, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 50)
    }

    @ViewBuilder
    private func trailingControl(ns: SettingsNamespace, field: SettingsSchemaField, level: Int) -> some View {
        let node = field.node
        let current = ns.value[field.name]

        if let secretSet = ns.secretState(field.name), node.meta.role == "secret" || node.kind == .string {
            // 凭据：只能看状态。引擎明确 redact 了值，界面就不许假装能编辑
            Text(secretSet ? "已设置" : "未设置")
                .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                .foregroundStyle(secretSet ? Palette.okText : Palette.dim)
        } else if let values = node.enumValues {
            // union + 全 const = 枚举
            if values.count <= 3 {
                NearSegment(options: values, pick: Binding(
                    get: {
                        let now = ns.value[field.name] as? String
                        return values.firstIndex(of: now ?? "") ?? 0
                    },
                    set: { index in
                        guard values.indices.contains(index) else { return }
                        saveValue(ns: ns, field: field.name, value: values[index])
                    }
                ))
            } else {
                StudioMenu {
                    ForEach(values, id: \.self) { value in
                        Button {
                            saveValue(ns: ns, field: field.name, value: value)
                        } label: {
                            if (current as? String) == value {
                                Label(value, systemImage: "checkmark")
                            } else {
                                Text(value)
                            }
                        }
                    }
                } label: {
                    Text((current as? String) ?? "未设置")
                        .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                        .foregroundStyle(Palette.dim)
                        .lineLimit(1)
                }
            }
        } else {
            switch node.kind {
            case .boolean:
                NearSwitch(on: Binding(
                    get: { (ns.value[field.name] as? Bool) ?? false },
                    set: { next in saveValue(ns: ns, field: field.name, value: next) }
                ))

            case .number:
                Button {
                    editor = FieldEditor(
                        ns: ns.ns,
                        field: field.name,
                        title: field.title,
                        text: SettingsJSON.number(current).map { SettingsJSON.shortNumber($0) } ?? "",
                        numeric: true,
                        lower: node.meta.min,
                        upper: node.meta.max,
                        step: node.meta.step
                    )
                } label: {
                    Text(numberBadge(node, current))
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(Palette.dim)
                        .lineLimit(1)
                }

            case .string:
                Button {
                    editor = FieldEditor(
                        ns: ns.ns,
                        field: field.name,
                        title: field.title,
                        text: (current as? String) ?? "",
                        numeric: false,
                        lower: nil,
                        upper: nil,
                        step: nil
                    )
                } label: {
                    Text(shortText(current))
                        .font(VisualTheme.isStudio ? .studio() : .system(.subheadline))
                        .foregroundStyle(Palette.dim)
                        .lineLimit(1)
                }

            case .constant:
                Text(node.constText ?? "—")
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(Palette.inkMuted)
                    .lineLimit(1)

            case .object:
                Text("\(node.fields.count) 项")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                    .foregroundStyle(Palette.hintGray)

            case .dict, .array, .union, .unknown:
                // 结构太深的（llm-pi-ai.providers、mcp-manager.servers）不硬做编辑器：
                // 给一行摘要 + 原始 JSON，改去网页端改
                HStack(spacing: 8) {
                    Text(SettingsJSON.summary(current, limit: 60))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(Palette.dim)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                    Button("原始") {
                        rawBox = RawBox(
                            title: "\(ns.ns).\(field.name)",
                            text: rawFieldText(ns: ns, field: field),
                            mono: false
                        )
                    }
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .medium))
                    .foregroundStyle(Palette.blue)
                }
            }
        }
    }

    /// 数字一行：值 + 范围提示。范围是引擎给的，没有就不写
    private func numberBadge(_ node: SettingsSchemaNode, _ current: Any?) -> String {
        let text = SettingsJSON.number(current).map { SettingsJSON.shortNumber($0) } ?? "未设置"
        guard let lo = node.meta.min, let hi = node.meta.max, hi - lo <= 1_000_000_000 else {
            return text
        }
        return "\(text)  (\(SettingsJSON.shortCount(lo))~\(SettingsJSON.shortCount(hi)))"
    }

    private func shortText(_ any: Any?) -> String {
        guard let s = any as? String else {
            if let s = SettingsJSON.stringValue(any) { return s }
            return "未设置"
        }
        return s.isEmpty ? "（空）" : s
    }

    private func extraHint(_ node: SettingsSchemaNode) -> String? {
        switch node.kind {
        case .object:
            // 22 个域的顶层字段实测没有嵌套 object（都是标量 / dict / array / union），
            // 所以这里不做递归编辑器：只报项数 + 原始 JSON，别硬撑一个半成品
            return "嵌套对象，界面只读；要看结构点「原始」"
        case .dict: return "键值都可变，界面只读；要改去网页端"
        case .array: return node.isSimpleArray ? nil : "嵌套太深，界面只读；要改去网页端"
        case .unknown: return "引擎给了个认不出来的类型（\(node.rawType)），只读"
        default: return nil
        }
    }

    private func rawFieldText(ns: SettingsNamespace, field: SettingsSchemaField) -> String {
        var box: [String: Any] = [
            "ns": ns.ns,
            "field": field.name,
            "schemaType": field.node.rawType
        ]
        box["value"] = ns.value[field.name] ?? NSNull()
        box["base"] = ns.base[field.name] ?? NSNull()
        box["user"] = ns.user[field.name] ?? NSNull()
        return SettingsJSON.pretty(box) ?? "{}"
    }

    // MARK: 写入

    private func saveValue(ns: SettingsNamespace, field: String, value: Any) {
        Task { @MainActor in
            busyNamespace = ns.ns
            let error = await settings.updateRecoveringLock(ns: ns.ns, patch: [field: value])
            busyNamespace = nil
            if let error = error {
                Haptics.warn()
                toast(error)
            } else {
                Haptics.success()
                toast("\(SettingsNaming.label(for: field)) 改成 \(SettingsJSON.stringValue(value) ?? "…") 了")
            }
        }
    }

    private func save(_ box: FieldEditor, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if box.numeric {
            guard let parsed = Double(trimmed) else {
                toast("「\(trimmed)」不是数字")
                return
            }
            if let lo = box.lower, parsed < lo {
                toast("最小是 \(SettingsJSON.shortNumber(lo))")
                return
            }
            if let hi = box.upper, parsed > hi {
                toast("最大是 \(SettingsJSON.shortNumber(hi))")
                return
            }
            // 引擎对 `step: 1` 的字段做整数校验（实测 3.5 会被拒），这一层先挡
            if let step = box.step, step > 0, step <= 1 {
                let rounded = parsed.rounded()
                guard rounded == parsed else {
                    toast("这个字段要整数（引擎给的是 step 1）")
                    return
                }
                writeValue(box, value: Int(rounded))
                return
            }
            let whole = parsed == parsed.rounded()
            let payload: Any = whole ? Int(parsed) : parsed
            writeValue(box, value: payload)
        } else {
            writeValue(box, value: trimmed)
        }
    }

    private func writeValue(_ box: FieldEditor, value: Any) {
        Task { @MainActor in
            busyNamespace = box.ns
            let error = await settings.updateRecoveringLock(ns: box.ns, patch: [box.field: value])
            busyNamespace = nil
            if let error = error {
                Haptics.warn()
                toast(error)
            } else {
                Haptics.success()
                toast("\(box.title) 存进引擎了")
            }
        }
    }

    // MARK: DEBUG 自检

    #if DEBUG
    private var debugCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("schema 解析自检")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                    .foregroundStyle(Palette.dim)
                Spacer()
                Button(showSelfCheck ? "收起" : "跑一遍") {
                    if !showSelfCheck, let data = Self.fixtureData() {
                        selfCheck = EngineSettings.selfCheck(json: data)
                    }
                    withAnimation(.easeOut(duration: 0.18)) { showSelfCheck.toggle() }
                }
                .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                .foregroundStyle(Palette.blue)
            }

            if showSelfCheck {
                if let lines = selfCheck {
                    let failed = lines.filter { !$0.ok }.count
                    Text(failed == 0 ? "\(lines.count) 项全过" : "\(failed) 项没过")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .medium))
                        .foregroundStyle(failed == 0 ? Palette.okText : Palette.failDeep)
                    ForEach(lines) { line in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Image(systemName: line.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                                    .foregroundStyle(line.ok ? Palette.green : Palette.fail)
                                Text(line.title)
                                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .medium))
                                    .foregroundStyle(Palette.ink)
                            }
                            Text(line.detail)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(Palette.dim)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 2)
                    }
                } else {
                    Text("读不到 fixture（Resources/fixtures/settings-describe.json 没打进包里）")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.failDeep)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .contentCard(radius: 18)
    }

    private static func fixtureData() -> Data? {
        guard let url = Bundle.main.url(forResource: "settings-describe", withExtension: "json") else {
            return nil
        }
        return try? Data(contentsOf: url)
    }
    #endif

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

// MARK: - 编辑一个标量

struct FieldEditor: Identifiable {
    let id = UUID()
    let ns: String
    let field: String
    let title: String
    let text: String
    let numeric: Bool
    let lower: Double?
    let upper: Double?
    /// 引擎给的步长。实测 `step: 1` 的字段写 3.5 会被 `settings/rejected` 拒掉
    /// （"expected number multiple of 1 but got 3.5"），所以这一层先挡一次
    let step: Double?
}

private struct FieldEditorSheet: View {

    let box: FieldEditor
    var onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text: String = ""

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text(box.ns + "." + box.field)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(Palette.hintGray)

                TextField(box.numeric ? "数字" : "值", text: $text)
                    .font(.system(.body, design: box.numeric ? .monospaced : .default))
                    .keyboardType(box.numeric ? .numbersAndPunctuation : .default)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 12, style: .continuous)
                            .fill(Color(hex: 0xF2F4F7))
                    )

                if let lo = box.lower, let hi = box.upper, hi - lo <= 1_000_000_000 {
                    Text("引擎给的取值范围：\(SettingsJSON.shortNumber(lo)) ~ \(SettingsJSON.shortNumber(hi))")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.dim)
                }
                if let step = box.step, step > 0 {
                    Text("引擎要求步长 \(SettingsJSON.shortNumber(step))" +
                         (step <= 1 ? "（要整数）" : ""))
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                        .foregroundStyle(Palette.hintGray)
                }

                Spacer()
            }
            .padding(20)
            .navigationTitle(box.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("存") {
                        onSave(text)
                        dismiss()
                    }
                }
            }
            .onAppear { text = box.text }
        }
    }
}

// MARK: - 原始 JSON

struct RawBox: Identifiable {
    let id = UUID()
    let title: String
    let text: String
    let mono: Bool
}

private struct RawJSONSheet: View {

    let box: RawBox
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(box.text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Palette.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .navigationTitle(box.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关了") { dismiss() }
                }
            }
        }
    }
}

// MARK: - 模型：清单来自 llm-deepseek，切换写 agent-default-model

struct EngineModelPage: View {

    @ObservedObject private var settings = EngineSettings.shared

    var toast: (String) -> Void
    var push: (String) -> Void

    @State private var busy = false

    var body: some View {
        VStack(spacing: 16) {
            currentCard
            catalogCard
            effortCard
            channelCard
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .task {
            if settings.namespaces.isEmpty { await settings.refresh() }
        }
    }

    // MARK: 当前在用什么

    // **拆成小块。** 原来这一个 `currentCard` 表达式连着 40 多行、
    // 七八个 ?? 三元和链式修饰符，Xcode 26 的类型检查直接报
    // 「unable to type-check this expression in reasonable time」（2026-12-17 云端实测）。
    // 拆成 header / extras / 各自独立的 computed property 之后每个都够小
    private var currentCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            currentCardHeader
            currentCardExtras
            if let err = settings.lastError {
                Text(err)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(Palette.failDeep)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .contentCard(radius: 18)
    }

    private var currentCardHeader: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(currentModelTitle)
                    .font(VisualTheme.isStudio ? .studio() : .system(.title3, weight: .semibold))
                    .foregroundStyle(Palette.ink)
                Text(currentModelSubtitle)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(Palette.hintGray)
            }
            Spacer()
            Button {
                Task { await settings.refresh() }
            } label: {
                Text(settings.loading ? "读取中" : "重读")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .medium))
                    .foregroundStyle(Palette.blue)
            }
            .disabled(settings.loading)
        }
    }

    private var currentModelTitle: String {
        settings.currentModelEntry?.name ?? settings.currentModelId ?? "引擎没给模型"
    }

    private var currentModelSubtitle: String {
        let prov = settings.currentProvider ?? "—"
        let model = settings.currentModelId ?? "—"
        return "provider · " + prov + "   model · " + model
    }

    @ViewBuilder
    private var currentCardExtras: some View {
        if let summary = settings.currentModelEntry?.summary, !summary.isEmpty {
            Text(summary)
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .foregroundStyle(Palette.dim)
        }
        if let desc = settings.currentModelEntry?.description, !desc.isEmpty {
            Text(desc)
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.hintGray)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 清单

    private var catalogCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("引擎支持的模型")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .tracking(0.6)
                .foregroundStyle(Palette.dim)
                .padding(.horizontal, 6)

            VStack(spacing: 0) {
                let catalog = settings.modelCatalog
                if catalog.isEmpty {
                    Text(settings.namespaces.isEmpty
                         ? "还没有读到引擎的模型清单"
                         : "引擎的 llm-deepseek.models 是空的")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                        .foregroundStyle(Palette.dim)
                        .padding(16)
                } else {
                    ForEach(Array(catalog.enumerated()), id: \.element.id) { index, model in
                        Button {
                            select(model)
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(model.name)
                                        .font(VisualTheme.isStudio ? .studio() : .system(.callout, weight: .medium))
                                        .foregroundStyle(Palette.ink)
                                    Text(model.id + (model.summary.isEmpty ? "" : " · " + model.summary))
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(Palette.hintGray)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 6)
                                // **判据必须跟 `EngineModelEntry` 的身份一致。**
                                //
                                // `model.id` 是 `provider/model` 复合键（`uniqueId`），
                                // 而 `currentModelId` 是 `agent-default-model.model` 的
                                // **裸 modelId** —— 拿这两个比永远不相等：
                                // 勾选永远不亮、`disabled` 也永远不生效，
                                // 于是「点当前这条」会真的发一次多余的写。
                                //
                                // 复合对复合、裸对裸，两样都要对上：
                                // provider 相同 + modelId 相同
                                let isCurrent = model.modelId == settings.currentModelId
                                    && model.provider == (settings.currentProvider ?? "")
                                if isCurrent {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                                        .foregroundStyle(Palette.green)
                                } else if busy {
                                    ProgressView().scaleEffect(0.7)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(RowPressStyle())
                        .disabled(busy || (model.modelId == settings.currentModelId
                                           && model.provider == (settings.currentProvider ?? "")))

                        if index < catalog.count - 1 {
                            Divider()
                                .overlay(Palette.hairline.opacity(0.12))
                                .padding(.leading, 16)
                        }
                    }
                }
            }
            .contentCard(radius: 20)
            .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 20, style: .continuous))

            Text("清单来自 llm-deepseek.value.models，点一条就是 settings/update(\"agent-default-model\", {\"model\": …})")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.hintGray)
                .padding(.horizontal, 6)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 思考深度

    private var effortCard: some View {
        let options = ["", "low", "medium", "high"]
        let labels = ["不指定", "低", "中", "高"]
        let now = settings.currentReasoningEffort ?? ""
        return VStack(alignment: .leading, spacing: 8) {
            Text("思考深度")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .tracking(0.6)
                .foregroundStyle(Palette.dim)
                .padding(.horizontal, 6)

            HStack(spacing: 12) {
                NearSegment(options: labels, pick: Binding(
                    get: { options.firstIndex(of: now) ?? 0 },
                    set: { index in
                        guard options.indices.contains(index) else { return }
                        setEffort(options[index])
                    }
                ))
                Spacer(minLength: 6)
            }
            .padding(14)
            .contentCard(radius: 18)

            Text("reasoningEffort 在引擎侧是个自由字符串（不是枚举），所以界面只给这四档；空串就是让引擎自己挑")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.hintGray)
                .padding(.horizontal, 6)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 通道 / 预算（只读）

    private var channelCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("通道参数（llm-deepseek，只读）")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                .tracking(0.6)
                .foregroundStyle(Palette.dim)
                .padding(.horizontal, 6)

            VStack(spacing: 0) {
                readRow("最大输出 token", SettingsJSON.number(settings.namespace("llm-deepseek")?.value["maxTokens"])
                        .map { SettingsJSON.shortNumber($0) } ?? "—")
                Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
                readRow("默认上下文窗口", SettingsJSON.number(settings.namespace("llm-deepseek")?.value["defaultContextWindow"])
                        .map { SettingsJSON.shortCount($0) } ?? "—")
                Divider().overlay(Palette.hairline.opacity(0.12)).padding(.leading, 16)
                readRow("Key 来源", SettingsJSON.stringValue(settings.namespace("llm-deepseek")?.value["apiKeyEnv"]) ?? "—")
            }
            .contentCard(radius: 20)
            .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 20, style: .continuous))

            Button {
                push("engineconfig")
            } label: {
                HStack {
                    Text("引擎全部 22 个配置域")
                        .font(VisualTheme.isStudio ? .studio() : .system(.callout))
                        .foregroundStyle(Palette.ink)
                    Spacer()
                    Image(systemName: VisualTheme.isStudio ? "square" : "chevron.right")
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption, weight: .semibold))
                        .foregroundStyle(Palette.chevron)
                }
                .padding(16)
                .contentShape(Rectangle())
            }
            .buttonStyle(RowPressStyle())
            .contentCard(radius: 18)
        }
    }

    private func readRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
                .foregroundStyle(Palette.dim)
            Spacer()
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(Palette.ink)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: 动作

    private func select(_ model: EngineModelEntry) {
        busy = true
        Task { @MainActor in
            // **provider 跟着一起写。** 只改 model 不改 provider，引擎会拿旧
            // provider 配新模型，报 `pi-ai provider "a" has no configured model "…"`
            let error = await settings.selectModel(model)
            busy = false
            if let error = error {
                Haptics.warn()
                toast(error)
            } else {
                Haptics.success()
                toast("换成 " + model.name + " 了")
            }
        }
    }

    private func setEffort(_ value: String) {
        Task { @MainActor in
            let error = await settings.setReasoningEffort(value)
            if let error = error {
                Haptics.warn()
                toast(error)
            } else {
                Haptics.select()
                toast(value.isEmpty ? "思考深度交给引擎了" : "思考深度：" + value)
            }
        }
    }
}
