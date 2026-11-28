import AppKit
import SwiftUI

/// 浮层的生命周期控制器：创建面板、定位、出现 / 收起的时序、点击外部关闭。
@MainActor
final class OverlayPanelController: NSObject, NSWindowDelegate {

    static let shared = OverlayPanelController()

    /// 视图与控制器共享的状态。
    let model = OverlayModel()

    private var panel: OverlayPanel?
    private var outsideClickMonitor: Any?
    private var isHiding = false

    /// 最近一次从浮层提交的内容。
    private(set) var lastQuery: String?

    // MARK: - 初始化

    /// 提前创建面板，避免首次唤起时卡顿。
    func prepare() {
        guard panel == nil else { return }

        let panel = OverlayPanel(
            contentRect: NSRect(x: 0, y: 0, width: OverlayMetrics.windowWidth, height: OverlayMetrics.windowHeight)
        )
        panel.delegate = self
        panel.animator().alphaValue = 0

        let host = NSHostingView(rootView: OverlayView(model: model))
        host.frame = NSRect(x: 0, y: 0, width: OverlayMetrics.windowWidth, height: OverlayMetrics.windowHeight)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host

        // 浮层 → 主窗口：提交即开一个新会话并立刻开始流式回答。
        model.onSubmit = { [weak self] query in
            self?.lastQuery = query

            MainWindowController.shared.show()
            ChatStore.shared.startConversation(with: query)

            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(90))
                self?.hide()
            }
        }

        self.panel = panel
        installOutsideClickMonitor()
    }

    // MARK: - 显示

    var isVisible: Bool { panel?.isVisible ?? false }

    func toggle() {
        isVisible ? hide() : show()
    }

    func show() {
        prepare()
        guard let panel, !panel.isVisible else {
            panel?.makeKey()
            return
        }

        isHiding = false
        model.reset()
        position(panel, on: activeScreen())

        panel.alphaValue = 0
        // nonactivating panel：拿到键盘焦点，但不激活本 App。
        panel.makeKeyAndOrderFront(nil)

        // 窗口整体淡入（0.12s）+ 内部玻璃 materialize（弹簧），两者叠加最接近 Siri。
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }, completionHandler: nil)

        withAnimation(appearanceAnimation) {
            model.isPresented = true
        }
    }

    // MARK: - 收起

    func hide() {
        guard let panel, panel.isVisible, !isHiding else { return }
        isHiding = true

        withAnimation(.easeIn(duration: 0.16)) {
            model.isPresented = false
        }

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(170))

            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.09
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            }, completionHandler: nil)

            try? await Task.sleep(for: .milliseconds(100))
            panel.orderOut(nil)
            panel.alphaValue = 1
            model.reset()
            isHiding = false
        }
    }

    private var appearanceAnimation: Animation {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? .easeOut(duration: 0.16)
            : .spring(response: 0.42, dampingFraction: 0.80, blendDuration: 0.12)
    }

    // MARK: - 定位

    /// 多显示器时出现在鼠标所在的那块屏幕上。
    private func activeScreen() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    private func position(_ panel: NSPanel, on screen: NSScreen) {
        let size = NSSize(width: OverlayMetrics.windowWidth, height: OverlayMetrics.windowHeight)
        let frame = screen.frame

        // 胶囊水平居中；顶边距屏幕上沿 topInset（窗口顶部还要减去投影留白）。
        let x = frame.midX - size.width / 2
        let top = frame.maxY - (OverlayMetrics.topInset - OverlayMetrics.shadowPadding)
        panel.setFrame(NSRect(x: x, y: top - size.height, width: size.width, height: size.height), display: false)
    }

    /// 胶囊在窗口坐标系中的矩形，用于判断点击是否落在浮层内。
    private var barRectInWindow: NSRect {
        NSRect(
            x: OverlayMetrics.shadowPadding,
            y: OverlayMetrics.shadowPadding,
            width: OverlayMetrics.barWidth,
            height: OverlayMetrics.barHeight
        )
    }

    // MARK: - 事件

    /// 点击胶囊以外的区域（含窗口四周的透明投影留白）收起。
    private func installOutsideClickMonitor() {
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible, event.window === panel else { return event }
            if !self.barRectInWindow.contains(event.locationInWindow) {
                self.hide()
                return nil
            }
            return event
        }
    }

    /// 切到别的 App / 别的窗口时自动收起。
    func windowDidResignKey(_ notification: Notification) {
        guard !isHiding else { return }
        hide()
    }
}
