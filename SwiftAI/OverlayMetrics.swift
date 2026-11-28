import CoreGraphics
import SwiftUI

/// SwiftAI 输入浮层的设计规格。
///
/// 所有数值来自对参考录屏的逐像素测量（录屏 2940×1912px，为 1470×956pt 屏的 2x 截图），
/// 统一使用固定 point 值，而不是按屏幕比例缩放 —— 这样在 Retina / 非 Retina、
/// 不同分辨率与不同缩放模式的显示器上，浮层的物理尺寸始终与 Siri 保持一致。
enum OverlayMetrics {

    // MARK: - 胶囊本体（录屏实测 1054×174px @2x → 527×87pt，取整为 528×88）

    /// 胶囊宽度。
    static let barWidth: CGFloat = 528
    /// 胶囊高度；圆角取半高，得到与 Siri 完全一致的完整胶囊（radius = 44）。
    static let barHeight: CGFloat = 88
    /// 胶囊顶边到屏幕上沿的距离（录屏实测 350px @2x）。
    static let topInset: CGFloat = 175

    // MARK: - 窗口

    /// 窗口比胶囊四周各多留的透明区域，用于容纳投影。
    /// 窗口本身完全透明、无阴影，只有胶囊与自定义投影可见。
    static let shadowPadding: CGFloat = 44
    static let windowWidth: CGFloat = barWidth + shadowPadding * 2
    static let windowHeight: CGFloat = barHeight + shadowPadding * 2

    // MARK: - 内部排版

    /// 文本起始位置（光标）到胶囊左边缘的距离（录屏实测 74px @2x）。
    static let leadingInset: CGFloat = 36
    /// 右侧图标右边缘到胶囊右边缘的距离。
    static let trailingInset: CGFloat = 34
    /// 文本与右侧图标之间的最小间距。
    static let interItemSpacing: CGFloat = 20

    // MARK: - 字体与颜色

    /// 占位符 / 输入字号。录屏中占位符 "搜索或提问" 宽 105pt、字面高 19pt，对应 22pt 系统字体。
    static let fontSize: CGFloat = 22.5
    /// 右侧图标：SF Symbol 名称与字号（原来的麦克风，现改为上传/发送图标）。
    static let trailingIconName: String = "arrow.up.circle.fill"
    static let trailingIconSize: CGFloat = 22
    /// 占位符文案。
    static let placeholder: String = "向 AI 发送"
    /// 占位符颜色（录屏取样亮度 ≈ 61%，白色略降透明度效果最接近）。
    static let placeholderColor: Color = .white.opacity(0.55)
    /// 输入文字颜色。
    static let textColor: Color = .white
    /// 右侧图标颜色。
    static let trailingIconColor: Color = .white.opacity(0.62)

    // MARK: - 投影

    static let shadowColor: Color = .black.opacity(0.55)
    static let shadowRadius: CGFloat = 24
    static let shadowOffsetY: CGFloat = 12
    /// 投影胶囊相对本体的收缩量（左右 / 上下），让阴影只出现在四周而不是硬边。
    static let shadowInsetX: CGFloat = 14
    static let shadowInsetY: CGFloat = 4

    // MARK: - 深色梯度

    /// 是否叠加 Siri 那层由上到下的黑色梯度。
    ///
    /// 系统的 `.regular` 液态玻璃本身是半透明的（在亮背景上只会轻微压暗 + 模糊），
    /// 而 Siri 的浮层明显更暗：顶部接近纯黑、底部透出背景色。
    /// 这里用一层**纯黑色**（没有任何色相）的线性梯度补上这层压暗，
    /// 不改变玻璃材质本身。若想只看纯系统玻璃效果，把这里设为 false 即可。
    static let usesOverlayScrim: Bool = true
    /// 梯度顶部 / 底部的黑色不透明度（由录屏逐像素反解得到）。
    static let scrimTopOpacity: Double = 0.82
    static let scrimBottomOpacity: Double = 0.12

    /// 边缘高光（上沿细线 + 下沿柔光）。
    ///
    /// 系统玻璃自带的边缘光会被深色梯度压住，所以原本额外补了一层描边来还原 Siri 的折射感。
    /// 现在按需求把强度归零：两个不透明度都为 0 时整层高光不会被绘制，
    /// 只保留系统玻璃自身的边缘表现。想恢复的话把 rimOpacity 调回 0.5 左右即可。
    static let rimTopOpacity: Double = 0
    /// 下沿柔光的起点（0 = 顶部）。
    static let rimStart: Double = 0.45
    static let rimOpacity: Double = 0
    static let rimBlur: CGFloat = 1.8

    // MARK: - 玻璃

    /// 玻璃 id，用于 materialize 过渡。
    static let glassID: String = "siri.ai.bar"
}
