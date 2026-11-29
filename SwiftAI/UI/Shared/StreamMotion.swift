import AppKit
import SwiftUI

/// 流式输出的动效参数。
///
/// 原则：**只做淡入、不做位移，不用弹簧**。流式内容每 80ms 就增长一次，
/// 任何带位移/过冲的入场都会把相邻块推来推去，累积起来就是「整段轻微上下抖」。
enum StreamMotion {

    /// 正文块入场：**只淡入**。
    ///
    /// 正文块在流式过程中会被反复重排，任何位移都会让人眼花，所以只做透明度。
    static let insert = AnyTransition.opacity

    /// 组件入场（代码块 / 表格 / 图片 / 图表 / 引用块 / 思考块）：
    /// 淡入 + 6pt 上浮。这些是「一次性出现」的离散内容，轻微上浮更像落地。
    static let componentInsert = AnyTransition.asymmetric(
        insertion: .opacity.combined(with: .offset(y: 6)),
        removal: .opacity
    )

    /// 结构变化用的短促缓出：不用弹簧，就不会有过冲和回弹。
    static let settle = Animation.easeOut(duration: 0.18)
}

/// `MarkdownBlock.parse` 的单条缓存。
///
/// 流式输出里 body 每秒要重算十几次，而文本只在每次增量后变化一次；
/// 光标呼吸、悬停、父视图刷新都会带来「文本其实没变」的重算。
/// 这里用文本本身当键（一次 memcmp，20KB 大约几微秒），命中就直接复用切好的块，
/// 顺带保证块的 id 稳定 —— SwiftUI 因此能复用已有块的视图，而不是每帧重建整段。
@MainActor
final class MarkdownBlockCache {

    static let shared = MarkdownBlockCache()

    /// 多槽 LRU。
    ///
    /// 之前只存「上一次的文本」：多条消息在同一轮重绘里交替求值时（滚动、切换会话），
    /// 每次都退化成重新切块（实测 0.47ms vs 命中 0.005ms）。
    /// 缓存键是文本本身，查找成本只有一次字符串比较（33KB 约 0.012ms）。
    private var storage: [String: [MarkdownBlock]] = [:]
    private var order: [String] = []
    private let limit = 8

    func blocks(for text: String) -> [MarkdownBlock] {
        if let hit = storage[text] {
            touch(text)
            return hit
        }
        let parsed = MarkdownBlock.parse(text)
        storage[text] = parsed
        order.append(text)
        while order.count > limit {
            let evicted = order.removeFirst()
            storage[evicted] = nil
        }
        return parsed
    }

    private func touch(_ text: String) {
        guard let index = order.firstIndex(of: text) else { return }
        order.remove(at: index)
        order.append(text)
    }
}
