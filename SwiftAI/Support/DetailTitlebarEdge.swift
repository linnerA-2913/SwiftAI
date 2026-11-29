import AppKit

/// 抑制详情列标题栏底边那条硬线。
///
/// macOS 26 的滚动边缘效果会在详情列标题栏的底边画一条 0.5pt、黑色 10% 的线
/// （一个名为 `Separator` 的 CALayer，owner 是 `_UIScrollEdgeEffectLayerDelegate`，
/// 挂在 `NSScrollPocket` 这个视图里，宽度正好等于详情栏）。
///
/// 有消息时内容会滚到栏下面，系统改用模糊过渡；空状态（新对话）里没有任何内容滚上去，
/// 这条线就裸露在白底上——看起来就是一条突兀的硬边。公开的开关都改不动它
/// （`titlebarSeparatorStyle = .none`、`scrollEdgeEffectStyle(.soft)`、
/// `scrollEdgeEffectHidden(true)` 实测均无效），所以这里在空状态把详情列的
/// 这个口袋视图整个隐藏掉：口袋是那条线的父视图，隐藏它之后线不会渲染。
/// 空状态本来也没有需要模糊的内容，隐藏后视觉上就是一片干净的背景。
@MainActor
enum DetailTitlebarEdge {

    /// 空状态时隐藏详情列的滚动口袋；有消息时恢复。
    static func setEmptyState(_ empty: Bool) {
        for window in NSApp.windows where window.isVisible {
            guard let content = window.contentView else { continue }
            walk(content.superview ?? content, hidden: empty)
        }
    }

    private static func walk(_ view: NSView, hidden: Bool) {
        if String(describing: type(of: view)) == "NSScrollPocket" {
            let frame = view.convert(view.bounds, to: nil)
            // 详情列：横向超过 300pt，且起点在侧栏右侧。
            if frame.width > 300, frame.minX > 200 {
                if view.isHidden != hidden {
                    view.isHidden = hidden
                    Perf.log("[edge] 详情列标题栏口袋 \(hidden ? "隐藏" : "恢复") \(Int(frame.width))x\(Int(frame.height))")
                }
            }
        }
        for sub in view.subviews { walk(sub, hidden: hidden) }
    }
}
