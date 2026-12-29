#if NEAR_DIRECT
import Foundation
import Security

/// 和旧 iCTRL 的字符串钥匙、共享容器、VPN 配置完全分开。
enum NearPairStore {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "com.near.app") + ".remote-pairing",
         kSecAttrAccount as String: "this-iphone-v1",
         kSecAttrSynchronizable as String: false]
    }

    // 从实际钥匙串条目取得重签后的 AppIdentifierPrefix。旧版先写在应用默认组。
    // 原位移动失败时原条目保持可用，绝不将凭据写入 App Group 文件或传给 VPN。
    @discardableResult
    private static func shareIfEntitled() -> Bool {
        var request = query
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        request[kSecReturnAttributes as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess,
              let attrs = item as? [String: Any],
              let group = attrs[kSecAttrAccessGroup as String] as? String,
              let separator = group.firstIndex(of: "."), separator != group.startIndex else { return false }
        let prefix = String(group[..<separator])
        let shared = prefix + ".com.near.app.NearPair"
        if group == shared { return true }
        guard let bundle = Bundle.main.bundleIdentifier, group == prefix + "." + bundle else { return false }
        var old = query
        old[kSecAttrAccessGroup as String] = group
        return SecItemUpdate(old as CFDictionary, [kSecAttrAccessGroup as String: shared] as CFDictionary) == errSecSuccess
    }

    static var storageStatus: String {
        if !hasRecord { return "未读到配对记录" }
        return shareIfEntitled() ? "主应用可访问 NearPair 共享钥匙串" : "配对保存在主应用钥匙串，请核对 NearPair 签名"
    }

    static var hasRecord: Bool {
        var request = query
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(request as CFDictionary, nil) == errSecSuccess
    }

    static func load() throws -> Data {
        shareIfEntitled()
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { throw NearPhoneFailure("没有本机配对记录，请先配对。") }
        guard status == errSecSuccess, let data = item as? Data, (1...65536).contains(data.count) else {
            throw NearPhoneFailure("无法读取本机配对记录，请解锁后重试。")
        }
        return data
    }

    static func save(_ bytes: Data) throws {
        guard (1...65536).contains(bytes.count) else { throw NearPhoneFailure("配对记录无效。") }
        let attributes: [String: Any] = [
            kSecValueData as String: bytes,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NearPhoneFailure("配对记录未能存入本机钥匙串。") }
        shareIfEntitled()
    }

    static func forget() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NearPhoneFailure("配对记录未删除，请检查本机钥匙串。")
        }
    }
}
#endif
