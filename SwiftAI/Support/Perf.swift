import Foundation
import QuartzCore

/// 轻量诊断探针：只在 `SWIFTAI_STREAM_LOG=1` 时输出。
///
/// 输出同时写到 stdout 和 `SWIFTAI_PERF_FILE` 指定的文件（从 Xcode 或 `open` 启动时
/// stdout 常常收不到，文件更可靠）。
///
/// 用法：
/// - `Perf.mark("发送-准备请求")`：给主线程当前步骤打个标签；
/// - `Perf.time("xxx") { ... }`：包裹一段同步代码，超过阈值就打印耗时；
/// - `Perf.stamp("xxx", since: t0)`：异步阶段打点。
/// 看门狗（`StallWatchdog`）检测到卡顿时，会把这个标签一起打出来。
enum Perf {

    /// 主线程当前步骤。看门狗读到它就知道卡在哪一步。
    nonisolated(unsafe) static var phase: String = "idle"

    static var enabled: Bool { Diag.flag("SWIFTAI_STREAM_LOG") }

    private static let fileHandle: FileHandle? = {
        guard let path = Diag.value("SWIFTAI_PERF_FILE") else { return nil }
        FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path)
    }()

    private static let lock = NSLock()

    /// 统一输出口：stdout + 诊断文件。
    static func log(_ message: String) {
        guard enabled else { return }
        print(message)
        guard let fileHandle else { return }
        lock.lock()
        defer { lock.unlock() }
        if let data = (message + "\n").data(using: .utf8) {
            fileHandle.seekToEndOfFile()
            fileHandle.write(data)
        }
    }

    @inline(__always)
    static func mark(_ name: String) {
        if enabled { phase = name }
    }

    /// 包裹一段同步代码，超过 `threshold`（毫秒）才打印，避免刷屏。
    @inline(__always)
    @discardableResult
    static func time<T>(_ name: String, threshold: Double = 8, _ body: () -> T) -> T {
        guard enabled else { return body() }
        let start = CFAbsoluteTimeGetCurrent()
        let result = body()
        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
        if ms >= threshold { log(String(format: "[perf] %@ %.1fms", name, ms)) }
        return result
    }

    /// 异步阶段打点：相对某个起点的时间。
    static func stamp(_ name: String, since start: Date) {
        guard enabled else { return }
        log(String(format: "[perf] %@ +%.3fs", name, Date().timeIntervalSince(start)))
    }
}
