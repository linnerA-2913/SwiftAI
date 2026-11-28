import AppKit
import SwiftUI

/// 流式输出的动效参数。
///
/// 目标：**快、跟手、非线性**。全部用系统动画（SwiftUI 的 spring 在 macOS 上就是
/// Core Animation 弹簧时间函数，最终合成到图层上由 GPU 走），不做任何逐帧计时器，
/// 因此不占主线程、不打断文字排版。
enum StreamMotion {

    /// 结构变化（新块 / 新消息 / 展开收起）统一用这条弹簧：
    /// 落点快（0.32s）且不过冲（0.9 阻尼），看起来是「弹出并稳住」而不是橡皮筋。
    static let spring = Animation.spring(response: 0.32, dampingFraction: 0.9)

    /// 气泡整体入场的弹簧稍慢一点，位移更大，让「新消息」和「新块」有层次差别。
    static let rowSpring = Animation.spring(response: 0.42, dampingFraction: 0.86)

    /// 新内容入场：淡入 + 上浮 10pt。离开只淡出，不位移（避免塌陷感）。
    static let insert = AnyTransition.asymmetric(
        insertion: .opacity.combined(with: .offset(y: 10)),
        removal: .opacity
    )

    /// 轻量的展开 / 收起（折叠区用，不要弹簧以免抖）。
    static let fold = Animation.easeInOut(duration: 0.18)
}

/// 用 Core Animation 驱动的呼吸光标。
///
/// 之前的实现是 SwiftUI 里每 550ms 切一次 `@State`，那会让整段 Markdown 重新求值、
/// 重新排版（长回答上肉眼可见地掉帧）。这里改成给图层的 `opacity` 挂一条
/// `CABasicAnimation`：动画跑在渲染服务器上，主线程一次都不再被唤醒，
/// 时间曲线用系统同款 `easeInEaseOut`，并在两端各停留一小段，看起来才像「呼吸」。
struct PulsingCursor: NSViewRepresentable {

    var color: NSColor = .labelColor
    var size: NSSize = NSSize(width: 2.5, height: 15)
    var period: CFTimeInterval = 1.1
    /// 呼吸到的最低不透明度（不要归零，否则像在闪断）。
    var minimumOpacity: CGFloat = 0.12

    func makeNSView(context: Context) -> NSView {
        let view = CursorLayerView()
        view.apply(color: color, size: size, period: period, minimumOpacity: minimumOpacity)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? CursorLayerView)?
            .apply(color: color, size: size, period: period, minimumOpacity: minimumOpacity)
    }

    /// 图层直接承载一个圆角矩形；尺寸变化只改 frame，不重建动画。
    final class CursorLayerView: NSView {

        private let shape = CALayer()
        private var desiredSize: NSSize = NSSize(width: 2.5, height: 15)
        private var configured: (color: NSColor, period: CFTimeInterval, minimum: CGFloat)?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = false
            shape.cornerRadius = 1.1
            shape.cornerCurve = .continuous
            layer?.addSublayer(shape)
        }

        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { true }
        override var intrinsicContentSize: NSSize { desiredSize }

        func apply(color: NSColor, size: NSSize, period: CFTimeInterval, minimumOpacity: CGFloat) {
            // 只记尺寸、交给 layout() 同步图层：在 updateNSView 里直接改 frame
            // 容易和 SwiftUI 的布局循环打架。
            if desiredSize != size {
                desiredSize = size
                invalidateIntrinsicContentSize()
                needsLayout = true
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shape.backgroundColor = color.withAlphaComponent(0.82).cgColor
            CATransaction.commit()

            // 参数没变就别重挂动画（每次 updateNSView 都会调进来）。
            if let configured, configured.color == color, configured.period == period,
               configured.minimum == minimumOpacity {
                return
            }
            configured = (color, period, minimumOpacity)

            shape.removeAnimation(forKey: "breathe")
            let breathe = CABasicAnimation(keyPath: "opacity")
            breathe.fromValue = 1.0
            breathe.toValue = minimumOpacity
            breathe.duration = period / 2
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            // 系统光标的节奏：两端缓入缓出，中间不快不慢。
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            shape.add(breathe, forKey: "breathe")
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let width = bounds.width > 0 ? bounds.width : desiredSize.width
            let height = bounds.height > 0 ? bounds.height : desiredSize.height
            shape.frame = CGRect(x: 0, y: 0, width: width, height: height)
            CATransaction.commit()
        }
    }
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

    private var text: String?
    private var blocks: [MarkdownBlock] = []

    func blocks(for text: String) -> [MarkdownBlock] {
        if let cached = self.text, cached == text { return blocks }
        let parsed = MarkdownBlock.parse(text)
        self.text = text
        self.blocks = parsed
        return parsed
    }
}
