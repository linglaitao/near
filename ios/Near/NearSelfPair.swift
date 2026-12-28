#if NEAR_DIRECT
import Foundation
import Darwin
import UIKit

/// 只在这台设备上发布、查找。系统批准、PIN 与原有配对记录验证仍由原生层完成。
@MainActor
final class NearSelfPair {
    private struct Advertisement: Decodable {
        let port: UInt16
        let name: String
        let txt: [String: String]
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
        let data = try await link.request(.prepare, data: Data([127, 0, 0, 1]))
        let ad = try JSONDecoder().decode(Advertisement.self, from: data)
        guard pairing === link, app.isProtectedDataAvailable else { throw CancellationError() }
        let txt = NetService.data(fromTXTRecord: ad.txt.mapValues { Data($0.utf8) })
        finishStage()
        finishStage = timings.start("发布配对服务")
        progress("正在发布本机配对服务…", nil)
        services.publish(ad.name, port: ad.port, txt: txt)
        for _ in 0..<60 {
            try checkService()
            if services.published { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try checkService()
        guard services.published, pairing === link else {
            throw NearPhoneFailure("配对服务未发布成功，无需切换到设置。请在 Near 本页重试。")
        }
        finishStage()
        finishStage = timings.start("等待系统连接配对服务")
        // LocalOnly 注册成功只说明本机服务就绪，无法得知「设置」是否发现或展示了它。
        progress("""
        本机服务已发布。打开系统「设置 → 隐私与安全性 → 开发者模式」。
        只有开关就回 Near 点「停止配对」，不用等弹窗。
        若有标明 Near 的临时配对项，点它。若提示输码，切回 Near 本页取码。
        """, nil)
        var connected = false
        var showingCode = false
        let poll = Task { @MainActor in
            while !Task.isCancelled {
                guard app.isProtectedDataAvailable, services.failure == 0 else {
                    stop()
                    return
                }
                if !connected && link.pairConnected {
                    connected = true
                    finishStage()
                    finishStage = timings.start("配对握手")
                    progress("已收到本机连接，正在协商配对，尚未生成配对码。", nil)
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
