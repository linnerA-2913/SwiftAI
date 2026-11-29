import Foundation
import Security

/// 极简 Keychain 封装：token 一律不出现在 UserDefaults / 日志里。
///
/// 支持两种落地形态：
/// - **本机**（默认）：只存在这台机器的登录钥匙串里；
/// - **iCloud 同步**（设置里可开）：条目带 `kSecAttrSynchronizable`，
///   会跟着 iCloud 钥匙串同步到同一 Apple 账号的其它设备。
///
/// 切换开关时会把已有条目就地搬过去（读出来 → 按新属性写入 → 删掉旧的那份），
/// 不需要重新登录。
enum Keychain {

    private static let service = "com.rayxu.SwiftAI"

    /// 改名前（SiriAIOverlay 时代）写入的条目还留在旧 service 下，
    /// 读到就顺手搬到新 service，用户不必重新登录。
    private static let legacyService = "com.rayxu.SiriAIOverlay"

    private static let syncDefaultsKey = "keychain.iCloudSync"

    // MARK: - iCloud 同步开关

    /// 是否把凭据同步到 iCloud 钥匙串。
    /// 默认关闭：把登录态复制到云端属于安全决策，交给用户显式开启。
    static var iCloudSync: Bool {
        get { UserDefaults.standard.bool(forKey: syncDefaultsKey) }
        set {
            guard newValue != iCloudSync else { return }
            UserDefaults.standard.set(newValue, forKey: syncDefaultsKey)
            rewriteAll(synchronizable: newValue)
            Perf.log("[keychain] iCloud 同步已\(newValue ? "开启" : "关闭")")
        }
    }

    /// 把已经存在的条目搬到目标属性下。
    private static func rewriteAll(synchronizable: Bool) {
        for account in knownAccounts() {
            guard let value = read(account: account, service: service, synchronizable: true)
                ?? read(account: account, service: service, synchronizable: false) else { continue }
            deleteBoth(account: account, service: service)
            write(value, account: account, service: service, synchronizable: synchronizable)
        }
    }

    /// 这个 App 会写进钥匙串的全部 account（用于迁移与开关切换）。
    private static func knownAccounts() -> [String] {
        var accounts: [String] = []
        for kind in ProviderKind.allCases {
            accounts.append("provider.\(kind.rawValue)")
            accounts.append("cookies.\(kind.rawValue)")
            accounts.append("capture.\(kind.rawValue)")
        }
        return accounts
    }

    // MARK: - 读写

    static func set(_ value: String, for account: String) {
        write(value, account: account, service: service, synchronizable: iCloudSync)
        // 另一份形态不能留着：关掉同步后云端还躺着一份旧凭据是最糟的情况。
        deleteVariant(account: account, service: service, synchronizable: !iCloudSync)
    }

    static func get(_ account: String) -> String? {
        for candidate in [service, legacyService] {
            if let value = read(account: account, service: candidate, synchronizable: true)
                ?? read(account: account, service: candidate, synchronizable: false) {
                if candidate == legacyService {
                    write(value, account: account, service: service, synchronizable: iCloudSync)
                    deleteBoth(account: account, service: legacyService)
                }
                return value
            }
        }
        return nil
    }

    static func delete(_ account: String, service: String? = nil) {
        deleteBoth(account: account, service: service ?? Self.service)
    }

    // MARK: - 底层

    private static func query(account: String, service: String, synchronizable: Bool?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        switch synchronizable {
        case .some(true):
            query[kSecAttrSynchronizable as String] = kCFBooleanTrue
        case .some(false):
            query[kSecAttrSynchronizable as String] = kCFBooleanFalse
        case .none:
            // 两种形态都匹配（用于整体清理）。
            query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        }
        return query
    }

    private static func write(_ value: String, account: String, service: String, synchronizable: Bool) {
        let data = Data(value.utf8)
        let base = query(account: account, service: service, synchronizable: synchronizable)
        if SecItemCopyMatching(base as CFDictionary, nil) == errSecSuccess {
            SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        } else {
            var insert = base
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(insert as CFDictionary, nil)
        }
    }

    private static func read(account: String, service: String, synchronizable: Bool) -> String? {
        var query = query(account: account, service: service, synchronizable: synchronizable)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func deleteVariant(account: String, service: String, synchronizable: Bool) {
        let query = query(account: account, service: service, synchronizable: synchronizable)
        SecItemDelete(query as CFDictionary)
    }

    private static func deleteBoth(account: String, service: String) {
        SecItemDelete(query(account: account, service: service, synchronizable: nil) as CFDictionary)
    }
}
