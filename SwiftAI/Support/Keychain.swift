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
            var status = write(value, account: account, service: service, synchronizable: synchronizable)
            if status != errSecSuccess, synchronizable {
                Perf.log("[keychain] 迁移到 iCloud 失败(\(status))，留在本机：\(account)")
                status = write(value, account: account, service: service, synchronizable: false)
            }
            if status != errSecSuccess {
                Perf.log("[keychain] 迁移写入失败(\(status))：\(account)")
            }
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
        store(value, account: account)
    }

    /// 写入，并在 iCloud 形态写不进去时退回本机。
    ///
    /// `kSecAttrSynchronizable` 的条目要求 App 带 `keychain-access-groups` 之类的
    /// 签名权限、且用户已登录 iCloud 钥匙串。签名不满足时 `SecItemAdd` 会返回
    /// -34018（errSecMissingEntitlement）之类的错误——早先这些返回值被直接忽略，
    /// 于是「登录成功、下次启动又要登录」：凭据根本没写进去。
    private static func store(_ value: String, account: String) {
        let wantsSync = iCloudSync
        var status = write(value, account: account, service: service, synchronizable: wantsSync)

        if status != errSecSuccess, wantsSync {
            Perf.log("[keychain] iCloud 写入失败(\(status))，改存本机：\(account)")
            status = write(value, account: account, service: service, synchronizable: false)
            if status != errSecSuccess {
                Perf.log("[keychain] 本机写入也失败(\(status))：\(account)")
            }
            return
        }
        if status != errSecSuccess {
            Perf.log("[keychain] 写入失败(\(status))：\(account)")
            return
        }
        // 另一份形态不能留着：关掉同步后云端还躺着一份旧凭据是最糟的情况。
        deleteVariant(account: account, service: service, synchronizable: !wantsSync)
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

    @discardableResult
    private static func write(
        _ value: String,
        account: String,
        service: String,
        synchronizable: Bool
    ) -> OSStatus {
        let data = Data(value.utf8)
        let base = query(account: account, service: service, synchronizable: synchronizable)
        if SecItemCopyMatching(base as CFDictionary, nil) == errSecSuccess {
            return SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        var insert = base
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(insert as CFDictionary, nil)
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
