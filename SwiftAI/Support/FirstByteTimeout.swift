import Foundation

/// 「等到第一个字节」的限时器。
///
/// 流式请求的 `URLRequest.timeoutInterval` 是**空闲**超时：连接被网关黑洞时
/// 它可能要等到 180 秒才报错，而这段时间用户只看到一个转圈的界面。
/// 这里只对「等响应头」这一步设上限，拿到响应之后长流不受影响
/// （后续的空闲判断交给 `StreamHeartbeat` 和各自的静默计时器）。
enum FirstByteTimeout {

    static func run<T>(seconds: Double, _ operation: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(1, seconds) * 1_000_000_000))
                throw ChatError.server(
                    status: -1,
                    message: "通道 \(Int(seconds)) 秒没有响应，已切换备用通道"
                )
            }
            do {
                guard let value = try await group.next() else {
                    throw ChatError.server(status: -1, message: "通道没有响应")
                }
                group.cancelAll()
                return value
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }
}
