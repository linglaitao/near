#if NEAR_DIRECT
import Foundation
import Darwin
import UIKit

/// 只接受同一 Wi-Fi 接口的本机 IPv4。IPv6-only、多个候选或地址变化均停止。
@MainActor
final class NearSelfPair: NSObject, NetServiceDelegate, NetServiceBrowserDelegate {
    private struct Advertisement: Decodable {
        let port: UInt16
        let name: String
        let txt: [String: String]
    }

    private var publication: NetService?
    private var browser: NetServiceBrowser?
    private var resolving: [NetService] = []
    private var failure: NearPhoneFailure?
    private var wifi = Data()
    private var pairing: NearDeviceLink?
    private var published = false

    private static func wifiAddress() throws -> Data {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { throw NearPhoneFailure("读取本机地址失败。") }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor?.pointee {
            cursor = entry.ifa_next
            guard String(cString: entry.ifa_name) == "en0",
                  let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            return Data(bytes: &ip, count: 4)
        }
        throw NearPhoneFailure("请连接可信的 IPv4 无线局域网后再试。")
    }

    func stop() {
        pairing?.stop()
        pairing = nil
        publication?.delegate = nil
        publication?.stop()
        publication = nil
        browser?.delegate = nil
        browser?.stop()
        browser = nil
        for service in resolving { service.delegate = nil; service.stop() }
        resolving.removeAll()
    }

    func pair(on link: NearDeviceLink, progress: @escaping @MainActor (String?) -> Void) async throws {
        wifi = try Self.wifiAddress()
        pairing = link
        let app = UIApplication.shared
        let hold = app.beginBackgroundTask(withName: "Near 配对授权") { [weak self] in
            Task { @MainActor in self?.stop() }
        }
        defer {
            stop()
            progress(nil)
            if hold != .invalid { app.endBackgroundTask(hold) }
        }
        let data = try await link.request(.prepare, data: wifi)
        let ad = try JSONDecoder().decode(Advertisement.self, from: data)
        guard pairing === link, app.isProtectedDataAvailable else { throw CancellationError() }
        let service = NetService(domain: "local.", type: "_remotepairing-pairable-host._tcp.",
                                 name: ad.name, port: Int32(ad.port))
        service.delegate = self
        publication = service
        guard service.setTXTRecord(NetService.data(fromTXTRecord: ad.txt.mapValues { Data($0.utf8) }))
        else { throw NearPhoneFailure("无法发布本机配对信息。") }
        service.publish(options: .noAutoRename)
        for _ in 0..<40 {
            if let failure { throw failure }
            if published { break }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        guard published, pairing === link else { throw NearPhoneFailure("发布超时，请检查本地网络权限。") }
        progress(nil)
        let poll = Task { @MainActor in
            while !Task.isCancelled {
                guard app.isProtectedDataAvailable, (try? Self.wifiAddress()) == wifi else {
                    stop()
                    return
                }
                if let pin = link.pin { progress(pin) }
                do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
            }
        }
        defer { poll.cancel() }
        var record = try await link.request(.accept)
        defer { record.resetBytes(in: 0..<record.count) }
        try Task.checkCancellation()
        guard pairing === link, app.isProtectedDataAvailable,
              try Self.wifiAddress() == wifi else { throw CancellationError() }
        try NearPairStore.save(record)
    }

    func localPort() async throws -> UInt16 {
        wifi = try Self.wifiAddress()
        let search = NetServiceBrowser()
        browser = search
        defer { stop() }
        search.delegate = self
        search.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        // 保留一个发现静默窗口，已发现的服务都解析完后不再固定等满 4.5 秒。
        var settled = 0
        for _ in 0..<45 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if let failure { throw failure }
            guard browser === search else { throw CancellationError() }
            if !resolving.isEmpty && resolving.allSatisfy({ $0.port > 0 && $0.addresses?.isEmpty == false }) {
                settled += 1
                if settled >= 3 { break }
            } else { settled = 0 }
        }
        guard browser === search, try Self.wifiAddress() == wifi else { throw CancellationError() }
        let ports = Set(resolving.compactMap { service -> UInt16? in
            guard let port = UInt16(exactly: service.port), port >= 49152, port != 62078,
                  service.addresses?.contains(where: { bytes in
                      bytes.count >= MemoryLayout<sockaddr_in>.size && bytes[1] == UInt8(AF_INET)
                          && bytes[4..<8].elementsEqual(wifi)
                  }) == true else { return nil }
            return port
        })
        guard ports.count == 1, let port = ports.first else {
            throw NearPhoneFailure("没有找到唯一的本机 RemotePairing 端口。请检查本地网络权限、配对和开发者模式。")
        }
        return port
    }

    func netServiceDidPublish(_ sender: NetService) {
        if sender === publication { published = true }
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        guard sender === publication else { return }
        failure = NearPhoneFailure("Bonjour 发布失败，请检查本地网络权限。")
        pairing?.stop()
    }

    func netServiceBrowser(_ sender: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        if sender === browser { failure = NearPhoneFailure("Bonjour 查找失败，请检查本地网络权限。") }
    }

    func netServiceBrowser(_ sender: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard sender === browser, resolving.count < 32 else { return }
        resolving.append(service)
        service.delegate = self
        service.resolve(withTimeout: 3)
    }

    func netServiceBrowser(_ sender: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard sender === browser else { return }
        resolving.removeAll { $0 == service }
    }
}
#endif
