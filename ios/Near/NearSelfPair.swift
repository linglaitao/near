#if NEAR_DIRECT
import Foundation
import Darwin
import UIKit

/// 首配向 Bonjour 发布临时主机，原生层只接收同机连接。已配对端口仍只查本机。
@MainActor
final class NearSelfPair {
    private struct Advertisement: Decodable {
        let port: UInt16
        let name: String
        let txt: [String: String]

        func txtRecord() throws -> Data {
            var record = Data()
            for key in txt.keys.sorted() {
                let entry = Data("\(key)=\(txt[key] ?? "")".utf8)
                guard let length = UInt8(exactly: entry.count) else {
                    throw NearPhoneFailure("配对服务的 TXT 字段过长。")
                }
                record.append(length)
                record.append(entry)
            }
            return record
        }
    }

    private let services = NearLocalServices()
    private var pairing: NearDeviceLink?
    private var stopped = false

    var policyDenied: Bool { services.policyDenied }

    private func checkService() throws {
        try Task.checkCancellation()
        // 轮询发现服务错误时会先停止监听，仍要把具体原因带回页面。
        if policyDenied {
            throw NearPhoneFailure("系统限制了本机服务。请在系统「设置 → 隐私与安全性 → 本地网络」检查 Near 权限，再回本页重试。")
        }
        if services.failure != 0 {
            throw NearPhoneFailure("本机服务出错（\(services.failure)）。请在 Near 本页重试。")
        }
        guard !stopped else { throw CancellationError() }
    }

    func stop() {
        stopped = true
        pairing?.stop()
        pairing = nil
        services.stop()
    }

    func pair(on link: NearDeviceLink, progress: @escaping @MainActor (String, String?) -> Void) async throws {
        try checkService()
        pairing = link
        let app = UIApplication.shared
        let hold = app.beginBackgroundTask(withName: "Near 配对授权") { [weak self] in
            Task { @MainActor in self?.stop() }
        }
        defer {
            stop()
            if hold != .invalid { app.endBackgroundTask(hold) }
        }
        let timings = NearPhoneTimings.shared
        var finishStage = timings.start("准备本机配对")
        defer { finishStage() }
        progress("正在准备本机配对…", nil)
        let data = try await link.request(.prepareBonjour)
        let ad = try JSONDecoder().decode(Advertisement.self, from: data)
        guard pairing === link, app.isProtectedDataAvailable else { throw CancellationError() }
        let txt = try ad.txtRecord()
        let name = ad.txt["name"] ?? "Near"
        finishStage()
        finishStage = timings.start("发布配对服务")
        progress("正在检查本地网络权限和 Bonjour 发现。如系统询问，请允许本地网络。", nil)
        services.publish(ad.name, port: ad.port, txt: txt)
        var activeTicks = 0
        for _ in 0..<1200 {
            try checkService()
            if services.published && services.discovered { break }
            // 权限弹窗会让应用变为 inactive，不占用正常发现的 4 秒额度。
            if app.applicationState == .active { activeTicks += 1 }
            if activeTicks >= 80 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try checkService()
        guard services.published, services.discovered, pairing === link else {
            let reason = services.published ? "Bonjour 未回查到本次配对服务" : "系统未登记配对服务"
            throw NearPhoneFailure("\(reason)。请检查 Near 的本地网络权限、连接 Wi-Fi 后重试。")
        }
        finishStage()
        finishStage = timings.start("等待系统连接配对服务")
        // 回查不等于设置已列出该服务。只有 accept 收到同机连接才进入握手。
        progress("""
        打开系统「设置 → 隐私与安全性 → 开发者模式」，在「其他设备」点 \(name)。
        若提示输码，切回 Near 取码。没有该项可直接返回 Near。
        """, nil)
        var connected = false
        var showingCode = false
        var leftForSettings = false
        var returnedWithoutPeer = false
        let poll = Task { @MainActor in
            while !Task.isCancelled {
                guard app.isProtectedDataAvailable, services.failure == 0 else {
                    stop()
                    return
                }
                if !connected && link.pairConnected {
                    connected = true
                    services.stop()
                    finishStage()
                    finishStage = timings.start("配对握手")
                    progress("已收到本机连接，正在协商配对，尚未生成配对码。", nil)
                }
                if !connected {
                    if app.applicationState == .background { leftForSettings = true }
                    if leftForSettings && app.applicationState == .active {
                        do { try await Task.sleep(nanoseconds: 600_000_000) } catch { return }
                        if app.applicationState == .active && !link.pairConnected {
                            returnedWithoutPeer = true
                            link.stop()
                            return
                        }
                    }
                }
                if !showingCode, let pin = link.pin {
                    showingCode = true
                    finishStage()
                    finishStage = timings.start("等待输码和系统确认")
                    progress("切回系统「设置」，仅在刚才选择的 Near 配对请求中输入下方 6 位码。", pin)
                }
                do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            }
        }
        defer { poll.cancel() }
        var record: Data
        do { record = try await link.request(.accept) }
        catch {
            if Task.isCancelled { throw CancellationError() }
            if !app.isProtectedDataAvailable { throw NearPhoneFailure("设备已锁定，请解锁后重新配对。") }
            try checkService()
            if returnedWithoutPeer {
                throw NearPhoneFailure("未收到系统连接。请确认 Near 本地网络权限，连上 Wi-Fi 后重试并点选当次的 Near 配对项。")
            }
            if showingCode { throw NearPhoneFailure("输码或系统确认未完成，本次配对码已失效。") }
            if link.pairConnected { throw NearPhoneFailure("已收到连接，但配对协商失败。请在 Near 本页重新发起配对。") }
            throw error
        }
        poll.cancel()
        defer { record.resetBytes(in: 0..<record.count) }
        try checkService()
        guard pairing === link, app.isProtectedDataAvailable else { throw CancellationError() }
        finishStage()
        finishStage = timings.start("保存配对记录")
        progress("系统已确认，正在保存配对记录…", nil)
        try NearPairStore.save(record)
    }

    func localPort() async throws -> UInt16 {
        try checkService()
        services.browse()
        defer { stop() }
        var last: Int32 = 0
        var settled = 0
        for _ in 0..<30 {
            try await Task.sleep(nanoseconds: 100_000_000)
            try checkService()
            let value = services.port
            if value > 0, value == last {
                settled += 1
                if settled >= 3 { break }
            } else { settled = 0 }
            last = value
        }
        // 无本机公告时仅尝试已有诊断用的本机端口，不扫描、不联系外部设备。
        // 必须经 NearTunnel + 配对记录验签后才可开启屏幕服务。
        if services.port == 0 { return 49152 }
        guard settled >= 3, let port = UInt16(exactly: services.port), port >= 49152, port != 62078 else {
            throw NearPhoneFailure("没有唯一有效的本机配对端口，请确认系统配对状态。")
        }
        return port
    }
}
#endif
