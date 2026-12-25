import SwiftUI
import Foundation
import Combine

// MARK: - 定时任务（引擎 schedule）
//
// 2026-12-19 · 路线图第③段「她能干活」补的定时任务页。
//
// 引擎自带 `dsh-schedule`（`dsh-base` 里已经挂着，presets 里也有 `tool-schedule`），
// remote 接口在 `dsh-schedule/lib/typert.remote-client.js` 里写着：
//
//   schedule/list  { request: { active?, limit?, offset? } }
//     → { items: [ScheduleCatalogEntry], shown, total, limit, offset }
//   schedule/create { request: { title, prompt, timing, target? } }
//   schedule/edit  { request: { id, action: "update"|"delete", patch?, expectedUpdatedAt? } }
//   schedule/run   { request: { id } }
//   schedule/view  { request: { id } }
//
// 条目形状（ScheduleCatalogEntry）：
//   { id, kind: after|at|every|daily|weekly|cron|rrule, title, prompt,
//     scheduledAt（RFC3339）, afterSeconds / everySeconds / cron / daily / weekly…,
//     target: { kind: session|new_once|new, sessionId?, create? },
//     status: active|paused|ended, updatedAt?, executionActive?, lastDelivery? }
//
// 规矩照旧：**只显示引擎给的原话**，不编名字、不编时间。
// 「新建」只做最常用的两种：过多少秒/分钟的 `after`，和每隔多少分钟的 `every`；
// 发到哪 = 当前会话（target = { kind: "session", sessionId }）。
// 更复杂的 cron / rrule 交给引擎给 agent 的 `schedule_create` 工具，不去抢它的活。

struct NearScheduleTask: Identifiable, Equatable {
    var id: String
    var kind: String
    var title: String
    var prompt: String
    var scheduledAt: String
    /// active / paused / ended
    var status: String
    var targetKind: String
    var targetSession: String
    var everySeconds: Double?
    var afterSeconds: Double?
    var lastDeliveredAt: String?
    var lastTargetSession: String?

    var isActive: Bool { status == "active" }

    /// 什么时候／多久一次 —— 只用引擎给的字段拼，猜不出来的就照实写原字段
    var timingLine: String {
        switch kind {
        case "after":
            if let s = afterSeconds { return "\(s.formatted()) 秒后一次" }
        case "at":
            return "在 \(scheduledAt) 一次"
        case "every":
            if let s = everySeconds {
                if s >= 3600, s.truncatingRemainder(dividingBy: 3600) == 0 { return "每 \((s / 3600).formatted()) 小时" }
                if s >= 60, s.truncatingRemainder(dividingBy: 60) == 0 { return "每 \((s / 60).formatted()) 分钟" }
                return "每 \(s.formatted()) 秒"
            }
        case "daily":
            return "每天 · \(scheduledAt)"
        case "weekly":
            return "每周 · \(scheduledAt)"
        case "cron":
            return "cron · \(scheduledAt)"
        case "rrule":
            return "重复规则 · \(scheduledAt)"
        default:
            break
        }
        return scheduledAt.isEmpty ? kind : scheduledAt
    }

    var statusLine: String {
        switch status {
        case "active": return "在等"
        case "paused": return "已暂停"
        case "ended": return "已结束"
        default: return status.isEmpty ? "状态未知" : status
        }
    }

    func targetLine(currentSession: String) -> String {
        switch targetKind {
        case "session":
            if targetSession.isEmpty { return "未提供目标会话" }
            return targetSession == currentSession ? "发到当前会话" : "发到会话 \(targetSession)"
        case "new_once": return "新建一条会话重复用"
        case "new": return "每次新建一条会话"
        default: return targetKind.isEmpty ? "去向未知" : targetKind
        }
    }
}

@MainActor
final class NearSchedule: ObservableObject {

    static let shared = NearSchedule()

    @Published private(set) var tasks: [NearScheduleTask] = []
    @Published private(set) var loading = false
    @Published private(set) var lastError: String?
    @Published private(set) var total: Int = 0
    private var refreshVersion = 0

    private init() {}

    func refresh() async {
        // 编辑后必须重新拉取，较早发出的 list 即使晚到也不能覆盖新结果。
        guard !Task.isCancelled else { return }
        refreshVersion &+= 1
        let version = refreshVersion
        loading = true
        defer { if version == refreshVersion { loading = false } }
        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else {
            lastError = "引擎没跑，定时任务读不到"
            return
        }
        do {
            let reply = try await EngineState.shared.httpClient.call(
                base: base, token: token,
                endpoint: "schedule/list",
                args: ["request": ["limit": 200, "offset": 0]]
            )
            guard version == refreshVersion, !Task.isCancelled else { return }
            let obj = reply.value as? [String: Any] ?? [:]
            let rows = obj["items"] as? [[String: Any]] ?? []
            tasks = rows.compactMap(Self.parse)
            total = (obj["total"] as? NSNumber)?.intValue ?? tasks.count
            lastError = nil
        } catch {
            guard version == refreshVersion, !Task.isCancelled else { return }
            lastError = Self.describe(error)
        }
    }

    /// 一条 → `NearScheduleTask`。纯函数，好测
    static func parse(_ row: [String: Any]) -> NearScheduleTask? {
        guard let id = row["id"] as? String, !id.isEmpty else { return nil }
        let target = row["target"] as? [String: Any] ?? [:]
        let lastDelivery = row["lastDelivery"] as? [String: Any] ?? [:]
        return NearScheduleTask(
            id: id,
            kind: (row["kind"] as? String) ?? "",
            title: (row["title"] as? String) ?? id,
            prompt: (row["prompt"] as? String) ?? "",
            scheduledAt: (row["scheduledAt"] as? String) ?? "",
            status: (row["status"] as? String) ?? "",
            targetKind: (target["kind"] as? String) ?? "",
            targetSession: (target["sessionId"] as? String) ?? "",
            everySeconds: (row["everySeconds"] as? NSNumber)?.doubleValue,
            afterSeconds: (row["afterSeconds"] as? NSNumber)?.doubleValue,
            lastDeliveredAt: (lastDelivery["deliveredAt"] as? String),
            lastTargetSession: (lastDelivery["targetSessionId"] as? String)
        )
    }

    /// 新建：过 `minutes` 分钟 / 每隔 `minutes` 分钟，发到 `sessionId`
    /// 返回 nil = 建好了；字符串 = 为什么没建成
    func create(title: String, prompt: String, everyMinutes: Double, repeating: Bool,
                sessionId: String) async -> String? {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "起个名字" }
        guard !body.isEmpty else { return "要交代的事别空着" }
        guard everyMinutes.isFinite, everyMinutes > 0 else { return "间隔要大于 0（得是个正常的数）" }
        guard everyMinutes <= 60 * 24 * 365 else { return "间隔太大了，最多一年" }
        if repeating && everyMinutes < 1 { return "重复任务的间隔最少 1 分钟" }
        guard !sessionId.isEmpty else { return "还没有会话——先聊一句再定定时任务" }
        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else { return "引擎没跑" }

        // 引擎的 `every_seconds` 下限是 60 秒（schema 原话 never below one minute）——
        // 写小了会被拒，这里先夹到 60，别让主人填个 0.5 分钟就吃一条参数错
        let seconds = repeating ? max(60, everyMinutes * 60) : max(1, everyMinutes * 60)
        let timing: [String: Any] = repeating
            ? ["kind": "every", "every_seconds": seconds]
            : ["kind": "after", "after_seconds": seconds]
        let request: [String: Any] = [
            "title": name,
            "prompt": body,
            "timing": timing,
            "target": ["kind": "session", "sessionId": sessionId]
        ]
        do {
            _ = try await EngineState.shared.httpClient.call(
                base: base, token: token,
                endpoint: "schedule/create",
                args: ["request": request]
            )
            await refresh()
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    /// 暂停 / 恢复 / 删除 / 立刻跑一次
    func edit(id: String, action: String, active: Bool? = nil) async -> String? {
        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else { return "引擎没跑" }
        var request: [String: Any] = ["id": id, "action": action]
        if let active { request["patch"] = ["active": active] }
        do {
            _ = try await EngineState.shared.httpClient.call(
                base: base, token: token,
                endpoint: "schedule/edit",
                args: ["request": request]
            )
            await refresh()
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    func runNow(id: String) async -> String? {
        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else { return "引擎没跑" }
        do {
            _ = try await EngineState.shared.httpClient.call(
                base: base, token: token,
                endpoint: "schedule/run",
                args: ["request": ["id": id]]
            )
            await refresh()
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    private static func describe(_ error: Error) -> String {
        if let failure = error as? SettingsRPCFailure { return failure.display }
        if let e = error as? EngineStateFailure { return e.message }
        if let urlError = error as? URLError { return "连不上引擎：\(urlError.localizedDescription)" }
        return error.localizedDescription
    }
}

// MARK: - 设置页里那一页

struct SchedulePage: View {

    @ObservedObject var store: AppStore
    var toast: (String) -> Void

    @ObservedObject private var list = NearSchedule.shared
    @State private var title = ""
    @State private var prompt = ""
    @State private var minutes = "30"
    @State private var repeating = false
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Color.clear.frame(height: 6)

            createCard

            if let err = list.lastError, !err.isEmpty {
                Text("读不到定时任务：\(err)")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.failDeep)
                    .padding(.horizontal, 22)
            }

            listCard
        }
        .task { await list.refresh() }
    }

    private var createCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("定一个")
                .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .semibold))
                .foregroundStyle(Palette.ink)

            TextField("名字（例如：每天早上问天气）", text: $title)
                .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
                .textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 12).fill(Palette.cardSoft))

            TextField("要她做什么", text: $prompt, axis: .vertical)
                .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
                .textFieldStyle(.plain)
                .lineLimit(2...4)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 12).fill(Palette.cardSoft))

            HStack(spacing: 8) {
                Text("间隔（分钟）")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                    .foregroundStyle(Palette.dim)
                TextField("30", text: $minutes)
                    .font(VisualTheme.isStudio ? .studio() : .system(.footnote))
                    .keyboardType(.decimalPad)
                    .textFieldStyle(.plain)
                    .frame(width: 70)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 10).fill(Palette.cardSoft))
                Spacer()
                Toggle("重复", isOn: $repeating)
                    .labelsHidden()
                    .tint(Palette.ink)
                Text(repeating ? "每隔一次" : "只一次")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dim)
            }

            Text("发到当前会话" + (store.sessionId.isEmpty ? "（现在还没有会话）" : " · \(store.sessionId.prefix(16))…"))
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dimFaint)
                .lineLimit(1)

            Button {
                guard !busy else { return }
                busy = true
                let m = Double(minutes.trimmingCharacters(in: .whitespaces)) ?? 0
                let session = store.sessionId
                let draft = (title: title, prompt: prompt, repeating: repeating)
                Task { @MainActor in
                    defer { busy = false }
                    let why = await list.create(title: draft.title, prompt: draft.prompt, everyMinutes: m,
                                                repeating: draft.repeating, sessionId: session)
                    if let why {
                        toast("没建成：\(why)")
                    } else {
                        toast("定好了")
                        if title == draft.title, prompt == draft.prompt { title = ""; prompt = "" }
                    }
                }
            } label: {
                Text(busy ? "在存…" : "定下来")
                    .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(NearPill().fill(Palette.ink))
                    .contentShape(NearPill())
            }
            .buttonStyle(.plain)
            .disabled(busy)

            Text("计时由引擎的 dsh-schedule 管：任务存在引擎里，App 关着也还在；"
                 + "但引擎本身得在跑才会到点送达。更复杂的重复（cron / 每周）你在对话里说一声，让她用 schedule 工具建")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dimFaint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .contentCard(radius: 20)
        .padding(.horizontal, 16)
    }

    private var listCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("引擎里这些")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption))
                    .tracking(0.6)
                    .foregroundStyle(Palette.dim)
                Text("\(list.total)")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dimFaint)
                Spacer()
                if list.loading { ProgressView().scaleEffect(0.5).frame(width: 12, height: 12) }
            }
            .padding(.horizontal, 6)

            if list.tasks.isEmpty && !list.loading && list.lastError == nil {
                Text("还没有定时任务")
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dimFaint)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .contentCard(radius: 18)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(list.tasks.enumerated()), id: \.element.id) { i, t in
                        taskRow(t)
                        if i < list.tasks.count - 1 {
                            Divider().overlay(Palette.hairline.opacity(0.14)).padding(.leading, 16)
                        }
                    }
                }
                .contentCard(radius: 20)
                .clipShape(RoundedRectangle(cornerRadius: VisualTheme.isStudio ? 0 : 20, style: .continuous))
            }
        }
        .padding(.horizontal, 16)
    }

    private func taskRow(_ t: NearScheduleTask) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                NearPill(round: true)
                    .fill(t.isActive ? Palette.okText : Palette.dotGray)
                    .frame(width: 7, height: 7)
                Text(t.title)
                    .font(VisualTheme.isStudio ? .studio() : .system(.footnote, weight: .medium))
                    .foregroundStyle(Palette.ink)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(t.statusLine)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dim)
            }
            Text("\(t.timingLine) · \(t.targetLine(currentSession: store.sessionId))")
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                .foregroundStyle(Palette.dimSoft)
                .lineLimit(2)
                .truncationMode(.middle)
            if !t.prompt.isEmpty {
                Text(t.prompt)
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2))
                    .foregroundStyle(Palette.dimFaint)
                    .lineLimit(2)
            }
            HStack(spacing: 14) {
                if t.isActive {
                    Button("暂停") { act(t.id, "update", active: false, "已暂停") }
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .medium))
                        .foregroundStyle(Palette.ink)
                } else if t.status != "ended" {
                    Button("恢复") { act(t.id, "update", active: true, "恢复了") }
                        .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .medium))
                        .foregroundStyle(Palette.ink)
                }
                Button("立刻跑一次") {
                    Task { @MainActor in
                        if let why = await list.runNow(id: t.id) { toast("没跑起来：\(why)") }
                        else { toast("让它跑了") }
                    }
                }
                .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .medium))
                .foregroundStyle(Palette.link)
                Spacer()
                Button("删掉") { act(t.id, "delete", active: nil, "删掉了") }
                    .font(VisualTheme.isStudio ? .studio() : .system(.caption2, weight: .medium))
                    .foregroundStyle(Palette.failDeep)
            }
            .buttonStyle(.plain)
            .frame(minHeight: 30)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func act(_ id: String, _ action: String, active: Bool?, _ ok: String) {
        Task { @MainActor in
            if let why = await list.edit(id: id, action: action, active: active) {
                toast("没改成：\(why)")
            } else {
                toast(ok)
            }
        }
    }
}
