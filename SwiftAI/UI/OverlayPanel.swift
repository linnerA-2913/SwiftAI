import AppKit

/// 承载浮层的无边框面板。
///
/// 关键设置：
/// - `.nonactivatingPanel`：抢键盘焦点但不激活本 App，前台 App 的窗口不会被切走，
///   这正是 Siri 浮层的行为。
/// - `.borderless` + 全透明背景 + `hasShadow = false`：玻璃与投影都由 SwiftUI 绘制，
///   避免系统窗口阴影把胶囊"包死"，也保证圆角外完全透明。
/// - `level = .floating` + `canJoinAllSpaces`：浮在所有窗口与全屏 App 之上。
final class OverlayPanel: NSPanel {

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        acceptsMouseMovedEvents = true
        becomesKeyOnlyIfNeeded = false
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        // Siri 的浮层始终是深色玻璃（浅色模式下也不会变成乳白），
        // 因此固定深色外观；这属于系统的 appearance，不做任何自定义染色。
        appearance = NSAppearance(named: .darkAqua)
    }

    /// 允许成为 key window，否则无法输入文本。
    override var canBecomeKey: Bool { true }

    /// 但不需要成为 main window（本 App 没有主窗口）。
    override var canBecomeMain: Bool { false }

    /// Esc 收起，与 Siri 一致。
    override func cancelOperation(_ sender: Any?) {
        OverlayPanelController.shared.hide()
    }
}
