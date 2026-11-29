import Foundation

/// 流式诊断日志（**不记录任何内容**）。
///
/// 只写「什么时候开始 / 什么时候结束 / 为什么结束 / 收到多少帧多少字」。
/// 联网搜索引起的截断往往几分钟才复现一次，没有这行记录就只能靠猜；
/// 这里刻意只记元信息，正文、提示词、token 一概不落盘。
///
/// 文件：`~/Library/Application Support/SwiftAI/stream.log`，
/// 超过 256KB 自动轮转成 `stream.0.log`（只保留一份旧文件）。
enum StreamLog {

    private static let lock = NSLock()

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    private static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwiftAI", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    private static var fileURL: URL { directory.appendingPathComponent("stream.log") }

    static func note(_ message: String) {
        lock.lock()
        defer { lock.unlock() }

        let line = formatter.string(from: Date()) + "  " + message + "\n"
        guard let data = line.data(using: .utf8) else { return }
        let url = fileURL

        // 轮转：只在超限时做一次，不额外维护状态。
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attributes[.size] as? Int, size > 256 * 1024 {
            let rotated = directory.appendingPathComponent("stream.0.log")
            try? FileManager.default.removeItem(at: rotated)
            try? FileManager.default.moveItem(at: url, to: rotated)
        }

        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}
