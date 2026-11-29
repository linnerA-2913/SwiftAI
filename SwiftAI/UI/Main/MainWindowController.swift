import AppKit
import SwiftUI

/// 主窗口（会话列表 + 对话区）。
///
/// 用 AppKit 管理窗口而不是 SwiftUI `Window` scene，原因是：
/// 浮层提交后需要"从任意上下文立刻把窗口叫出来"，直接持有 NSWindow 最简单可靠。
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {

    static let shared = MainWindowController()

    private var window: NSWindow?

    var isVisible: Bool { window?.isVisible ?? false }

    /// 显示主窗口（必要时创建），并把它带到前台。
    func show() {
        if window == nil { makeWindow() }
        NSApp.activate(ignoringOtherApps: true)
        // 窗口缩到 Dock 里时 `makeKeyAndOrderFront` 不会把它还原回来，
        // 表现为「点 Dock 图标 / 按 ⌥Space 没反应」，必须显式 deminiaturize。
        if let window, window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window?.makeKeyAndOrderFront(nil)
        configureToolbar()
        // SwiftUI 的工具栏是视图出现之后才挂到窗口上的，首帧还拿不到；
        // 这里补两次，保证把显示模式压成「仅图标」。
        DispatchQueue.main.async { [weak self] in self?.configureToolbar() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.configureToolbar() }
    }

    /// 工具栏固定成「仅图标」，并且关掉用户修改显示方式 / 自定义工具栏的入口。
    ///
    /// 右键（或在标题栏空白处右键）工具栏时，系统会弹一个
    /// 「Icon and Text / Icon Only」的显示模式菜单——那是 `NSToolbar` 内置的。
    /// `allowsDisplayModeCustomization = false` 让显示模式不再由用户改动，
    /// `allowsUserCustomization = false` 同时收掉「Customize Toolbar…」，
    /// 两者都关掉之后这个右键菜单就没有内容可显示了。
    private func configureToolbar() {
        guard let toolbar = window?.toolbar else { return }
        if toolbar.displayMode != .iconOnly {
            toolbar.displayMode = .iconOnly
        }
        if toolbar.allowsDisplayModeCustomization {
            toolbar.allowsDisplayModeCustomization = false
        }
        if toolbar.allowsUserCustomization {
            toolbar.allowsUserCustomization = false
        }
        Perf.log("[toolbar] displayMode=\(toolbar.displayMode.rawValue) 可改显示模式=\(toolbar.allowsDisplayModeCustomization) 可自定义=\(toolbar.allowsUserCustomization)")
    }

    func windowDidBecomeKey(_ notification: Notification) {
        configureToolbar()
    }

    func close() {
        window?.performClose(nil)
    }

    private func makeWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "SwiftAI"
        // 必须是 false——这一行决定了系统滚动边缘效果会不会绘制。
        //
        // 实测（macOS 27.0.1，以 20Hz 采样 NSScrollPocket 内层图层的 opacity）：
        //   同一份窗口与内容，titlebarAppearsTransparent = true  → 内层 opacity 恒为 0.00，
        //   NSScrollPocket 里的 PocketBlur / PocketMask 始终 hidden、0×0，效果完全不画；
        //   改成 false                                          → 内层 opacity 恒为 1.00，效果正常出现。
        // 与宿主方式无关（NSHostingView / NSHostingController / SwiftUI WindowGroup 结论一致），
        // 只与这一个开关有关。此前为了"让侧栏材质透到标题栏"而设成 true，代价是整个系统的
        // 滚动边缘效果被关掉，才不得不在详情区顶部补一块实心色块去模仿它。
        window.titlebarAppearsTransparent = false
        // 标题（会话名 + 模型）和工具栏按钮在同一行：交给系统的 unified 样式，
        // 不自己画标题，也不用自定的行高。
        window.titleVisibility = .visible
        window.toolbarStyle = .unified
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 880, height: 560)
        window.tabbingMode = .disallowed
        window.setFrameAutosaveName("SwiftAIMainWindow")
        // 先把上次的位置/尺寸还原回来；只有第一次启动（没有保存帧）才居中。
        // 之前无条件 center() 会把恢复出来的位置立刻覆盖掉，等于从不记忆窗口位置。
        if !window.setFrameUsingName("SwiftAIMainWindow") {
            window.center()
        }

        window.contentView = NSHostingView(
            rootView: MainWindowView(store: .shared, settings: .shared)
        )
        window.delegate = self

        self.window = window
    }
}
