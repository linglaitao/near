import Foundation
import Combine

// MARK: - 余额（账户平台）
//
// 路线图第②段最后一件。以前概览卡上写死「本机引擎不计费」——
// 那是**半对**：token 确实是引擎报的，但**钱在账户平台那边有真账**。
//
// 接口（`dsh-api-account-controller/lib/typert.remote-client.js`）：
//   POST /api/account/getBalance
//   args: { client: { version, locale, timezoneOffsetSeconds } }
//   → { normalWallets: [{ currency: "CNY"|"USD", balance: "12.34" }],
//       bonusWallets:  [{ currency, balance }] }
//
// 余额形状照 `dsh-deepseek-account-platform` 的 `wallet`：
//   · `currency` 只有 CNY / USD 两种
//   · `balance` 是**字符串**（不是数字）—— 平台那边刻意用字符串保精度，
//     转成 Double 再格式化会把 0.1+0.2 那类误差带出来
//
// **失败不是零余额。** 引擎那边 `parse` 的注释原话：
// 「failure never becomes a zero balance」—— 读不到就说读不到，
// 摆一个「¥0.00」会让人以为钱没了

/// 一个钱包
struct NearWallet: Equatable {
    var currency: String
    /// **保留字符串**：平台给的就是字符串，转成数字再格式化会掉精度
    var balance: String

    /// 带符号的显示串。认不出的币种原样写，不猜
    var display: String {
        switch currency {
        case "CNY": return "¥" + balance
        case "USD": return "$" + balance
        default: return balance + " " + currency
        }
    }
}

/// 账户余额
struct NearBalance: Equatable {
    /// 充值钱包
    var normal: [NearWallet] = []
    /// 赠送钱包（活动送的，会过期）
    var bonus: [NearWallet] = []

    var isEmpty: Bool { normal.isEmpty && bonus.isEmpty }

    /// 概览卡那一行：充值钱包全列出来，赠送钱包含并到一句
    ///
    /// **赠送要单独说。** 它不是你的钱，用完就没了；
    /// 混成一个数会让人以为余额比实际多
    var summaryLine: String {
        if isEmpty { return "余额读不到" }
        var parts: [String] = []
        if !normal.isEmpty {
            parts.append(normal.map(\.display).joined(separator: " + "))
        }
        if !bonus.isEmpty {
            let b = bonus.map(\.display).joined(separator: " + ")
            parts.append("（另有赠送 \(b)）")
        }
        return parts.joined()
    }
}

// MARK: - 读

@MainActor
final class NearBalanceReader: ObservableObject {

    static let shared = NearBalanceReader()

    @Published private(set) var balance: NearBalance?
    /// 最近一次读失败的原因。**nil ≠ 零余额**
    @Published private(set) var lastError: String?
    @Published private(set) var loading = false

    private init() {}

    /// 拉一次余额。
    ///
    /// `client` 三个字段都是 required（引擎 schema 里写了 `required`）——
    /// 少一个直接 `gateway/arguments-invalid`，跟 `_request` 那类不是一个坑
    func refresh() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }

        guard let base = NearEngine.shared.baseUrl,
              let token = NearEngine.shared.token else {
            lastError = "引擎没跑，余额读不到"
            return
        }
        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.1.0"
        // 引擎那边按「主语言子标签」选 Platform 的 wire locale，
        // 所以这里传完整 locale 也没事 —— 它自己截
        let locale = Locale.current.identifier
        let offset = TimeZone.current.secondsFromGMT()
        do {
            let reply = try await EngineState.shared.httpClient.call(
                base: base,
                token: token,
                endpoint: "account/getBalance",
                args: ["client": [
                    "version": version,
                    "locale": locale,
                    "timezoneOffsetSeconds": offset
                ]]
            )
            let value = reply.value as? [String: Any] ?? [:]
            balance = Self.parse(value)
            lastError = nil
        } catch {
            // **读不到不清空上一次的值**，但也绝不当成零余额说出来。
            // 界面那边看到 `lastError` 就把它显示成「读不到」
            lastError = Self.describe(error)
        }
    }

    /// 回包 → `NearBalance`。**纯函数**，好测
    static func parse(_ value: [String: Any]) -> NearBalance {
        var out = NearBalance()
        out.normal = wallets(value["normalWallets"])
        out.bonus = wallets(value["bonusWallets"])
        return out
    }

    private static func wallets(_ any: Any?) -> [NearWallet] {
        let rows = any as? [[String: Any]] ?? []
        return rows.compactMap { row in
            // `balance` 是字符串；万一哪个版本给了数字，也能收（转成串）
            var bal: String?
            if let s = row["balance"] as? String { bal = s }
            else if let n = row["balance"] as? NSNumber { bal = n.stringValue }
            guard let cur = row["currency"] as? String, !cur.isEmpty,
                  let bal, !bal.isEmpty else { return nil }
            return NearWallet(currency: cur, balance: bal)
        }
    }

    private static func describe(_ error: Error) -> String {
        if let failure = error as? SettingsRPCFailure { return failure.display }
        if let urlError = error as? URLError { return "连不上引擎：\(urlError.localizedDescription)" }
        return error.localizedDescription
    }
}
