import Foundation
import Security

/// Key 不该躺在 UserDefaults 里。
///
/// UserDefaults 是明文的 plist，谁摸到 App 沙盒（越狱、备份、iTunes 提取）都能直接抄走。
/// Keychain 由系统保管，会跟着设备加密走，App 删了才清。
///
/// 这里只管字符串，够用了——现在存的就三样：API Key、接口地址、模型名。
final class Keychain {

    static let shared = Keychain()

    private let service = "com.near.app"

    private init() {}

    /// 存。空字符串等于删掉，别留个空壳在里面
    @discardableResult
    func set(_ value: String, for key: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return delete(key)
        }

        guard let data = trimmed.data(using: .utf8) else { return false }

        // 先更新，避免写入失败时把已有值一起丢掉。
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            // 只在这台设备上能解，不跟着 iCloud 钥匙串同步到别的机器
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        query.merge(attributes) { _, new in new }
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    /// 取。取不到就返回 nil，不区分「没存过」和「读失败」
    func get(_ key: String) -> String? {
        try? checkedValue(key)
    }

    /// 配置页需要区分没有保存和暂时读不到，避免把读取错误的空值写回。
    func checkedValue(_ key: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status == errSecSuccess ? errSecDecode : status))
        }
        return text
    }

    @discardableResult
    func delete(_ key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// 老版本把 Key 明文写在 UserDefaults 里，升上来第一次要搬一次，
    /// 搬完把明文那份抹掉。只搬一次，靠这个标记判断
    func migrateFromDefaultsIfNeeded() {
        let flag = "near.keychain.migrated"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }

        for key in ["near.apikey", "near.baseurl", "near.model"] {
            if let old = UserDefaults.standard.string(forKey: key),
               !old.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // 失败保留原值和迁移标记，下次启动重试。不要覆盖重试前用户新存的值。
                guard get(key) != nil || set(old, for: key) else { return }
            }
            UserDefaults.standard.removeObject(forKey: key)
        }

        UserDefaults.standard.set(true, forKey: flag)
    }
}
