import Foundation
import SwiftUI

/// 浮层的数据与状态模型。
///
/// 视图只描述"长什么样"，所有"什么时候出现、什么时候收起"的状态变化都由
/// `OverlayPanelController` 通过这个模型驱动，方便后续接入真正的搜索 / 对话逻辑。
///
/// 这里刻意使用 `ObservableObject`（而不是 `@Observable` 宏），
/// 以便在任意 Xcode / 命令行环境下都能直接编译。
final class OverlayModel: ObservableObject {

    /// 输入框内容。
    @Published var text: String = ""

    /// 胶囊是否处于"存在"状态。为 false 时玻璃会以 materialize 过渡消失。
    @Published var isPresented: Bool = false

    /// 提交瞬间的轻微下压反馈。
    @Published var isPressing: Bool = false

    /// 用户按下回车提交（已去除首尾空白，且保证非空）。
    var onSubmit: ((String) -> Void)?

    /// 重置为初始状态，用于每次重新唤起。
    func reset() {
        text = ""
        isPressing = false
    }

    /// 回车提交。
    func submit() {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }

        // Siri 在回车时会有一个很短的下压 + 回收动作。
        withAnimation(.spring(response: 0.22, dampingFraction: 0.7)) {
            isPressing = true
        }
        onSubmit?(query)
    }
}
