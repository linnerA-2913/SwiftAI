import Foundation

/// 诊断开关的统一读取口。
///
/// 优先读环境变量（Xcode Scheme 里填 Environment Variables 即可），
/// 其次读 `/tmp/swiftai_diag.json`——从 Finder / `open` 启动时环境变量带不进去，
/// 用文件就能在「用户真实运行的那一份 App」上复现问题。
///
/// 文件示例：
/// ```json
/// { "SWIFTAI_STREAM_LOG": "1", "SWIFTAI_PERF_FILE": "/tmp/siri.log",
///   "SWIFTAI_PROVIDER": "mock", "SWIFTAI_AUTOSEND": "你好", "SWIFTAI_AUTOSEND_DELAY": "1.5" }
/// ```
enum Diag {

    private static var fileValues: [String: String] = [:]
    private static var loaded = false

    static let filePath = "/tmp/swiftai_diag.json"

    /// 必须在任何读取之前调用（`AppDelegate.applicationDidFinishLaunching` 最前面）。
    static func load() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        for (key, value) in object { fileValues[key] = "\(value)" }
    }

    static func value(_ key: String) -> String? {
        if let raw = ProcessInfo.processInfo.environment[key], !raw.isEmpty { return raw }
        load()
        return fileValues[key]
    }

    static func flag(_ key: String) -> Bool {
        guard let raw = value(key)?.lowercased() else { return false }
        return raw != "0" && raw != "false" && raw != "no"
    }
}
