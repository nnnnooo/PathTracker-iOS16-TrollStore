import Foundation
import Security

/// 极简 Keychain 封装：只存通用密码项（generic password），用于保存 GitHub PAT 等敏感字符串。
///
/// TrollStore 伪签环境缺少部分 keychain-access-group 权限时，写入会返回
/// `errSecMissingEntitlement(-34018)`，此时调用方需要退回到非敏感存储，不能直接崩。
enum KeychainStore {
    struct Keys {
        let service: String
        let account: String
    }

    /// 读取字符串；不存在、无权限或解码失败都返回 nil
    static func string(_ keys: Keys) -> String? {
        var query = baseQuery(keys)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    /// 写入字符串，成功返回 true
    @discardableResult
    static func set(_ value: String, keys: Keys) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }

        let query = baseQuery(keys)
        let updateAttributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        // 后台同步需要「解锁过一次即可」，且不随 iCloud 钥匙串同步到其它设备
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    /// 删除，成功或本来就不存在都返回 true
    @discardableResult
    static func remove(_ keys: Keys) -> Bool {
        let status = SecItemDelete(baseQuery(keys) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private static func baseQuery(_ keys: Keys) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keys.service,
            kSecAttrAccount as String: keys.account
        ]
    }
}
