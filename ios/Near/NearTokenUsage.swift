import Foundation

// MARK: - 用量（token 计数与上下文占用）
//
// 路线图第②段剩的最后一件「数据对得上」：**上下文用量（token 计数）**。
//
// 以前这一页写的是「引擎不支持」—— 那是**错的**。引擎自带三个投影，
// 打到 `session/projections` 就能取（`dsh-token-meter` 里定义的，
// `lib/types/usage-projection.js` 与 `lib/types/breakdown-projection.js`）：
//
//   · `tokenUsage`        累计用量，四个桶
//       totals: { uncachedInputTokens, outputTokens,
//                 cacheReadTokens, cacheWriteTokens }
//     每次 `assistant/message` / `assistant/attempt` 里带的 `usage` 累加
//
//   · `contextBreakdown`  当前**留存的**上下文按性质拆开
//       breakdown: { systemTokens, toolsTokens, messageTokens }
//
//   · `contextPressure`   窗口压力（这个才是「还能聊多久」）
//       { pressureTokens, projectedTokens, contextWindow }
//
// **三个都只读，一个字都不算。** 引擎给什么就是什么 ——
// 自己按字数估 token 就是编，编出来的数字比不显示更糟。

/// 用量快照。字段全是引擎原值；读不到就是 nil，不填 0 冒充
struct NearTokenUsage: Equatable {

    /// 累计：没走缓存的那部分输入
    var uncachedInputTokens: Int?
    /// 累计：输出
    var outputTokens: Int?
    /// 累计：命中缓存的读（便宜的那部分）
    var cacheReadTokens: Int?
    /// 累计：写缓存
    var cacheWriteTokens: Int?
    /// 累计：输入合计（引擎不给单独的 input 总计，四桶里第一个就是它）
    var inputTotal: Int? {
        uncachedInputTokens
    }

    /// 当前留存上下文按性质拆开
    var systemTokens: Int?
    var toolsTokens: Int?
    var messageTokens: Int?
    /// 三样加起来（引擎没给这个和，自己加是安全的：同一份拆分的三部分）
    var surfaceTokens: Int? {
        let parts = [systemTokens, toolsTokens, messageTokens].compactMap { $0 }
        return parts.isEmpty ? nil : parts.reduce(0, +)
    }

    /// 窗口压力：下一次请求大概占多少
    var pressureTokens: Int?
    /// 引擎按「样本 + 此后的留存变化」推出来的、下一次请求的实际占用
    var projectedTokens: Int?
    /// 模型窗口大小。这个除以 projected 才算出「还剩多少」
    var contextWindow: Int?

    /// 读到的这几个投影的原始 key（调试用：哪个投影没给一眼看出来）
    var missing: [String] = []

    /// 什么都没读到
    var isEmpty: Bool {
        uncachedInputTokens == nil && outputTokens == nil
            && cacheReadTokens == nil && cacheWriteTokens == nil
            && systemTokens == nil && toolsTokens == nil && messageTokens == nil
            && pressureTokens == nil && projectedTokens == nil && contextWindow == nil
    }

    /// 上下文用了多少（0…1）。**分子分母必须来自引擎同一份数据**
    var windowFraction: Double? {
        guard let w = contextWindow, w > 0 else { return nil }
        // 优先用 projected（引擎说这才是下一次请求的真实占用）；
        // 它没给才退回 pressure / surface
        guard let used = projectedTokens ?? pressureTokens ?? surfaceTokens, used > 0 else { return nil }
        return min(1, Double(used) / Double(w))
    }

    // MARK: 显示

    /// 一个整数，带千分位。几万 token 不加逗号读起来费劲
    static func num(_ v: Int?) -> String {
        guard let v else { return "—" }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = ","
        return f.string(from: NSNumber(value: v)) ?? "\(v)"
    }

    /// 累计那一段（设置页概览 / 聊天页角标都用它）
    var summaryLine: String {
        guard !isEmpty else { return "引擎还没报用量（这一轮还没跑完？）" }
        var parts: [String] = []
        if let i = inputTotal { parts.append("输入 \(Self.num(i))") }
        if let o = outputTokens { parts.append("输出 \(Self.num(o))") }
        if let r = cacheReadTokens, r > 0 { parts.append("命中缓存 \(Self.num(r))") }
        return parts.isEmpty ? "引擎还没报用量" : parts.joined(separator: " · ")
    }

    /// 上下文占用那一段
    var contextLine: String {
        guard let frac = windowFraction, let w = contextWindow else {
            return "上下文用量读不到（引擎没回 contextPressure）"
        }
        let used = projectedTokens ?? pressureTokens ?? surfaceTokens ?? 0
        let pct = Int((frac * 100).rounded())
        return "上下文 \(Self.num(used)) / \(Self.num(w))（\(pct)%）"
    }
}

// MARK: - 读

@MainActor
enum NearTokenUsageReader {

    /// 从 `session/projections` 取三个投影。
    ///
    /// **一次 HTTP 拿全。** 引擎的 projections 接口一次回所有投影的 values，
    /// 分三次打就是三次往返（主人报过「ai 调用系统 api 好慢」）
    static func load(sessionId: String) async -> NearTokenUsage? {
        guard !sessionId.isEmpty,
              let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else { return nil }
        do {
            let reply = try await EngineState.shared.httpClient.call(
                base: base,
                token: token,
                endpoint: "session/projections",
                args: ["request": ["sessionId": sessionId]]
            )
            guard let value = reply.value as? [String: Any],
                  let values = value["values"] as? [String: Any] else { return nil }
            return parse(values)
        } catch {
            return nil
        }
    }

    /// 从 projections 的 `values` 里拆出三个投影。
    ///
    /// **拆成纯函数是为了能测。** 上面那个 load 要真引擎，
    /// 这一段拿一份写死的 JSON 就能验，reverse 一改就红
    static func parse(_ values: [String: Any]) -> NearTokenUsage {
        var out = NearTokenUsage()

        if let u = values["tokenUsage"] as? [String: Any] {
            // 累计在 `totals` 里；有的版本可能直接平铺，两个都认
            let src = (u["totals"] as? [String: Any]) ?? u
            out.uncachedInputTokens = int(src["uncachedInputTokens"])
            out.outputTokens = int(src["outputTokens"])
            out.cacheReadTokens = int(src["cacheReadTokens"])
            out.cacheWriteTokens = int(src["cacheWriteTokens"])
            // **回头再读 `last`** —— `last` 是「最近一步」的桶，
            // 累计和最近一步混用会让数字看着像在倒退，所以只取 totals
        } else {
            out.missing.append("tokenUsage")
        }

        if let b = values["contextBreakdown"] as? [String: Any] {
            let src = (b["breakdown"] as? [String: Any]) ?? b
            out.systemTokens = int(src["systemTokens"])
            out.toolsTokens = int(src["toolsTokens"])
            out.messageTokens = int(src["messageTokens"])
        } else {
            out.missing.append("contextBreakdown")
        }

        if let p = values["contextPressure"] as? [String: Any] {
            out.pressureTokens = int(p["pressureTokens"])
            out.projectedTokens = int(p["projectedTokens"])
            out.contextWindow = int(p["contextWindow"])
        } else {
            out.missing.append("contextPressure")
        }

        return out
    }

    /// JSONSerialization 把数字桥成 NSNumber，直接 `as? Int` 有时会漏（浮点过来的时候）。
    /// 走 NSNumber 两条路都收
    private static func int(_ any: Any?) -> Int? {
        if let n = any as? NSNumber { return n.intValue }
        if let i = any as? Int { return i }
        if let d = any as? Double { return Int(d) }
        return nil
    }
}
