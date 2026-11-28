import Foundation

/// 主线程卡顿看门狗：只在 `SWIFTAI_STREAM_LOG=1` 时启用。
///
/// 每 0.05 秒打一次点，统计两次打点之间的最大间隔。间隔过大说明主线程被占用，
/// 是「沙滩球」的直接证据；数值会定期打印，方便判断是服务端慢还是界面卡。
///
/// 单次间隔超过 0.3 秒会立刻打印，并带上卡顿发生时主线程正在做的步骤
/// （由 `Perf.mark` 写入），这样就能定位到具体是哪一行把主线程堵住了。
@MainActor
enum StallWatchdog {

    private static var timer: Timer?
    private static var last = Date()
    private static var worst: TimeInterval = 0
    private static var reportTimer: Timer?
    /// 上一次打点时主线程的步骤：卡顿发生期间它保持不变，正好是「卡在哪」。
    private static var phaseAtLastBeat = "idle"

    static func start() {
        guard timer == nil else { return }
        last = Date()

        let ticker = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = Date()
                let gap = now.timeIntervalSince(last)
                last = now
                if gap > 0.3 {
                    Perf.log(String(format: "[stall] %.2fs while: %@", gap, phaseAtLastBeat))
                }
                if gap > worst { worst = gap }
                phaseAtLastBeat = Perf.phase
            }
        }
        RunLoop.main.add(ticker, forMode: .common)
        timer = ticker

        let reporter = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
            MainActor.assumeIsolated {
                Perf.log(String(format: "[watchdog] worst main-thread stall: %.2fs", worst))
                worst = 0
            }
        }
        RunLoop.main.add(reporter, forMode: .common)
        reportTimer = reporter
        Perf.log("[watchdog] started")
    }
}
