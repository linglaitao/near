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
            delete(key)
            return true
        }

        guard let data = trimmed.data(using: .utf8) else { return false }

        // 先删再写：SecItemUpdate 在条目不存在时会返回 errSecItemNotFound，
        // 与其分两种情况写，不如一律覆盖
        delete(key)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecValueData as String: data,
            // 只在这台设备上能解，不跟着 iCloud 钥匙串同步到别的机器
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    /// 取。取不到就返回 nil，不区分「没存过」和「读失败」
    func get(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else {
            return nil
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
                set(old, for: key)
            }
            UserDefaults.standard.removeObject(forKey: key)
        }

        UserDefaults.standard.set(true, forKey: flag)
    }
}
