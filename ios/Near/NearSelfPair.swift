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

    private func checkService() throws {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        if services.policyDenied {
            throw NearPhoneFailure("系统拒绝本机服务发现，请在设置 → 隐私与安全性 → 本地网络检查 Near 权限。")
        }
        if services.failure != 0 {
            throw NearPhoneFailure("本机 Bonjour 服务失败（\(services.failure)），请检查开发者模式和系统权限。")
        }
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
        guard services.published, pairing === link else { throw NearPhoneFailure("本机配对服务发布超时，请检查开发者模式。") }
        finishStage()
        finishStage = timings.start("等待系统连接配对服务")
        progress("服务已发布。请在 20 秒内响应系统邀请。iOS 27 及以上可到开发者模式页查看「与 Near 配对」。", nil)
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
                    progress("系统已连接，正在等待配对请求…", nil)
                }
                if !showingCode, let pin = link.pin {
                    showingCode = true
                    finishStage()
                    finishStage = timings.start("等待输码和系统确认")
                    progress("请将此码输入系统配对界面。如弹出「信任」或「允许」，核对后再确认。", pin)
                }
                do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            }
        }
        defer { poll.cancel() }
        var record: Data
        do { record = try await link.request(.accept) }
        catch {
            if services.failure != 0 { throw NearPhoneFailure("本机配对服务中断（\(services.failure)）。") }
            if Task.isCancelled { throw CancellationError() }
            if !app.isProtectedDataAvailable { throw NearPhoneFailure("设备已锁定，请解锁后重新配对。") }
            if showingCode { throw NearPhoneFailure("输码或系统确认未完成 · " + error.localizedDescription) }
            if link.pairConnected { throw NearPhoneFailure("系统已连接，配对握手失败 · " + error.localizedDescription) }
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
