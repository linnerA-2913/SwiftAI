import Foundation

/// 改名前（工程叫 SiriAIOverlay）留在本机的数据，首次启动时搬一次。
///
/// 做这三件事是因为它们都跟着 **bundle id / 目录名 / keychain service** 走，
/// 换了名字就找不到旧数据：会话记录、服务商偏好、内置浏览器的登录态。
/// 全部是「新位置还没有才搬」，所以只会生效一次，失败了也不影响其他功能。
enum LegacyMigration {

    /// 改名前的 bundle id。
    static let oldBundleID = "com.rayxu.SiriAIOverlay"

    /// 会话记录：Application Support/SiriAIOverlay → Application Support/SwiftAI。
    static func migrateConversations(into directory: URL) {
        let target = directory.appendingPathComponent("conversations.json")
        guard !FileManager.default.fileExists(atPath: target.path) else { return }

        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let source = base.appendingPathComponent("SiriAIOverlay", isDirectory: true)
            .appendingPathComponent("conversations.json")
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        try? FileManager.default.copyItem(at: source, to: target)
    }

    /// 服务商偏好：从旧 bundle id 的 UserDefaults 域里取过来。
    static func migratePreferences() {
        let defaults = UserDefaults.standard
        let keys = ["provider.configs", "provider.selected", "provider.thinking", "provider.search"]
        guard keys.allSatisfy({ defaults.object(forKey: $0) == nil }) else { return }
        guard let legacy = UserDefaults(suiteName: oldBundleID) else { return }

        var copied = false
        for key in keys {
            guard let value = legacy.object(forKey: key) else { continue }
            defaults.set(value, forKey: key)
            copied = true
        }
        if copied { defaults.synchronize() }
    }

    /// 内置浏览器的登录态：WebKit 的网站数据目录名就是 bundle id。
    /// 在创建任何 WKWebView 之前调用，网页登录态就能原样续上。
    static func migrateWebStore() {
        let manager = FileManager.default
        guard let library = manager.urls(for: .libraryDirectory, in: .userDomainMask).first else { return }

        for folder in ["WebKit", "HTTPStorages"] {
            let source = library.appendingPathComponent(folder, isDirectory: true)
                .appendingPathComponent(oldBundleID, isDirectory: true)
            let target = library.appendingPathComponent(folder, isDirectory: true)
                .appendingPathComponent(Bundle.main.bundleIdentifier ?? "", isDirectory: true)
            guard manager.fileExists(atPath: source.path),
                  !manager.fileExists(atPath: target.path) else { continue }
            try? manager.copyItem(at: source, to: target)
        }
    }
}
