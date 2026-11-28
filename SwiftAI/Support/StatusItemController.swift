import AppKit

/// 菜单栏入口。App 以 accessory 方式运行（无 Dock 图标），
/// 常驻菜单栏以便随时唤起浮层。
@MainActor
final class StatusItemController {

    private let statusItem: NSStatusItem
    private var menu: NSMenu?

    init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "SwiftAI 浮层")
            button.image?.isTemplate = true
        }
        buildMenu()
    }

    private func buildMenu() {
        let menu = NSMenu()

        let openApp = NSMenuItem(title: "打开主窗口", action: #selector(showMainWindow), keyEquivalent: "0")
        openApp.target = self
        menu.addItem(openApp)

        let open = NSMenuItem(title: "显示浮层", action: #selector(showPanel), keyEquivalent: " ")
        open.keyEquivalentModifierMask = [.option]
        open.target = self
        menu.addItem(open)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        self.menu = menu
        statusItem.menu = menu
    }

    @objc private func showMainWindow() {
        MainWindowController.shared.show()
    }

    @objc private func showPanel() {
        OverlayPanelController.shared.show()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
