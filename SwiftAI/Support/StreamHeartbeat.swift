import Foundation

/// 流式请求的「心跳」时间戳。
///
/// 只用来判断「服务端是不是真的没有反应了」：每收到一个 SSE 帧（正文、思考、
/// 搜索进度、工具结果都算）就打一次点。这样看门狗区分得开两种完全不同的情况——
/// - 搜索/推理阶段几十秒没有**正文**，但帧一直在来 → 正常，不能打断；
/// - 一个帧都不来了（网络黑洞、网页进程被系统回收）→ 真的卡住，要收尾。
final class StreamHeartbeat: @unchecked Sendable {

    static let shared = StreamHeartbeat()

    private let lock = NSLock()
    private var stamp = Date.distantPast
    private var frames = 0

    func reset() {
        lock.lock()
        stamp = Date.distantPast
        frames = 0
        lock.unlock()
    }

    func touch() {
        lock.lock()
        stamp = Date()
        frames += 1
        lock.unlock()
    }

    /// 距上一次心跳过去的秒数；从没跳动过时返回自 `fallback` 起算的秒数。
    func idleSeconds(since fallback: Date) -> TimeInterval {
        lock.lock()
        let last = stamp
        lock.unlock()
        return Date().timeIntervalSince(last == .distantPast ? fallback : last)
    }

    var frameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }
}
