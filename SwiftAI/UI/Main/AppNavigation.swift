import SwiftUI

/// 主窗口内的页面级导航状态。
///
/// 设置以前有两个形态：主窗口里的 sheet、以及独立的 `Settings` 场景窗口。
/// 现在统一成**主窗口详情区里的一页**——菜单、详情区的「打开设置」入口都走这里，
/// 不再弹窗、也不再单开窗口。
@MainActor
final class AppNavigation: ObservableObject {

    static let shared = AppNavigation()

    /// 详情区当前显示的是设置页而不是对话。
    @Published var showsSettings = false

    /// 打开设置（必要时先把主窗口叫到前台）。
    func openSettings() {
        MainWindowController.shared.show()
        showsSettings = true
    }

    func closeSettings() {
        showsSettings = false
    }
}
