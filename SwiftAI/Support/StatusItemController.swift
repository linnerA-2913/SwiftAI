import AppKit

/// 菜单栏入口。常驻系统菜单栏，随时能唤起主窗口 / 浮层。
@MainActor
final class StatusItemController: NSObject {

    private let statusItem: NSStatusItem
    private var menu: NSMenu?

    override init() {
        // 固定正方形宽度：`variableLength` 会跟着内容浮动，在拥挤的菜单栏里位置不稳，
        // 也更容易被刘海挤掉。
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // 记住用户 ⌘-拖动后的位置（重启后仍在那儿）。
        statusItem.autosaveName = "SwiftAI.StatusItem"
        super.init()

        if let button = statusItem.button {
            button.image = Self.makeIcon()
            // 模板图：系统按菜单栏明暗自动反色（浅色栏黑、深色栏白），
            // 不需要跟随外观切换两套图。
            button.image?.isTemplate = true
            // 符号的固有尺寸偏大（22×24），在菜单栏里会显得顶到上下边缘；
            // 收到 18pt，和系统图标一致的观感。
            button.image?.size = NSSize(width: 18, height: 18)
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = "SwiftAI"
            button.setAccessibilityLabel("SwiftAI")
        }
        buildMenu()
    }

    /// 菜单栏图标：实心鸟形。
    ///
    /// 原来用 `sparkles`，笔画太细，在菜单栏里几乎看不见；实心剪影在小尺寸下
    /// 轮廓清楚。整张图是模板图，颜色交给系统，所以亮 / 暗菜单栏都合适。
    private static func makeIcon() -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        if let bird = NSImage(systemSymbolName: "bird.fill", accessibilityDescription: "SwiftAI")?
            .withSymbolConfiguration(config) {
            return bird
        }
        // 没有这个符号时退回星形，至少不会空一块。
        return NSImage(systemSymbolName: "sparkles", accessibilityDescription: "SwiftAI")
    }

    private func buildMenu() {
        let menu = NSMenu()
        // 全部自己实现 action，不让 AppKit 走响应链校验（否则可能被灰掉）。
        menu.autoenablesItems = false

        menu.addItem(item("打开主窗口", #selector(showMainWindow), "0", [.command]))
        menu.addItem(item("新建对话", #selector(newConversation), "n", [.command]))
        menu.addItem(item("显示浮层", #selector(showPanel), " ", [.option]))

        menu.addItem(.separator())

        menu.addItem(item("设置…", #selector(openSettings), ",", [.command]))
        menu.addItem(item("检查更新…", #selector(checkForUpdates), "", []))

        menu.addItem(.separator())

        menu.addItem(item("退出 SwiftAI", #selector(quit), "q", [.command]))

        self.menu = menu
        statusItem.menu = menu
    }

    private func item(
        _ title: String,
        _ action: Selector,
        _ key: String,
        _ modifiers: NSEvent.ModifierFlags
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        return item
    }

    // MARK: - 动作

    @objc private func showMainWindow() {
        MainWindowController.shared.show()
    }

    @objc private func newConversation() {
        ChatStore.shared.newConversation()
        MainWindowController.shared.show()
    }

    @objc private func showPanel() {
        OverlayPanelController.shared.show()
    }

    @objc private func openSettings() {
        AppNavigation.shared.openSettings()
    }

    @objc private func checkForUpdates() {
        MainWindowController.shared.show()
        Task { @MainActor in
            await UpdateChecker.shared.check()
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
