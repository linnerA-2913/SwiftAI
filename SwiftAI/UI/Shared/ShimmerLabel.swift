import AppKit
import QuartzCore
import SwiftUI

/// 「正在思考」的扫光文字。
///
/// 视觉上等同 iOS 7 的「滑动来解锁」：一行暗色文字上有一道高光从左到右缓慢划过。
/// 实现完全交给 Core Animation——两层 `CATextLayer`（暗底 + 高光）叠一个会移动的
/// `CAGradientLayer` 遮罩，动画在渲染服务器上跑，主线程一次都不被唤醒
/// （之前用的是 SwiftUI 计时器切状态，每秒两次让整块界面重新求值）。
struct ShimmerLabel: NSViewRepresentable {

    var text: String
    var fontSize: CGFloat = 13
    var weight: NSFont.Weight = .regular
    /// 一圈扫光的时长。
    var period: CFTimeInterval = 1.8

    func makeNSView(context: Context) -> ShimmerLabelView {
        let view = ShimmerLabelView()
        view.apply(text: text, fontSize: fontSize, weight: weight, period: period)
        return view
    }

    func updateNSView(_ nsView: ShimmerLabelView, context: Context) {
        nsView.apply(text: text, fontSize: fontSize, weight: weight, period: period)
    }

    final class ShimmerLabelView: NSView {

        private let baseLayer = CATextLayer()
        private let glowLayer = CATextLayer()
        private let maskLayer = CAGradientLayer()
        private var configured: (text: String, size: CGFloat, weight: NSFont.Weight, period: CFTimeInterval)?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = false

            for textLayer in [baseLayer, glowLayer] {
                textLayer.contentsScale = window?.backingScaleFactor ?? 2
                textLayer.alignmentMode = .left
                textLayer.isWrapped = false
                layer?.addSublayer(textLayer)
            }

            // 高光层只透过遮罩的亮区显示出来。
            maskLayer.startPoint = CGPoint(x: 0, y: 0.5)
            maskLayer.endPoint = CGPoint(x: 1, y: 0.5)
            maskLayer.colors = [
                NSColor.white.withAlphaComponent(0).cgColor,
                NSColor.white.cgColor,
                NSColor.white.withAlphaComponent(0).cgColor,
            ]
            glowLayer.mask = maskLayer
        }

        required init?(coder: NSCoder) { nil }

        override var isFlipped: Bool { true }

        override var intrinsicContentSize: NSSize {
            let attributes = baseLayer.string as? NSAttributedString
            let size = attributes?.size() ?? NSSize(width: 80, height: fontSize)
            return NSSize(width: ceil(size.width), height: ceil(size.height))
        }

        private var fontSize: CGFloat = 13

        func apply(text: String, fontSize: CGFloat, weight: NSFont.Weight, period: CFTimeInterval) {
            if let configured, configured.text == text, configured.size == fontSize,
               configured.weight == weight, configured.period == period {
                syncFrames()
                return
            }
            configured = (text, fontSize, weight, period)
            self.fontSize = fontSize

            let font = NSFont.systemFont(ofSize: fontSize, weight: weight)
            let base = NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
            let glow = NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: NSColor.labelColor,
            ])
            baseLayer.string = base
            glowLayer.string = glow
            baseLayer.contentsScale = window?.backingScaleFactor ?? 2
            glowLayer.contentsScale = baseLayer.contentsScale

            invalidateIntrinsicContentSize()
            needsLayout = true
            addSweep(period: period)
        }

        override func layout() {
            super.layout()
            syncFrames()
        }

        private func syncFrames() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let size = bounds.size
            baseLayer.frame = CGRect(origin: .zero, size: size)
            glowLayer.frame = CGRect(origin: .zero, size: size)
            maskLayer.frame = CGRect(origin: .zero, size: size)
            CATransaction.commit()
        }

        private func addSweep(period: CFTimeInterval) {
            maskLayer.removeAnimation(forKey: "sweep")
            // 三道 stop：透明 → 亮 → 透明，整体左移一格宽度。
            // 用 locations 做动画，GPU 只更新遮罩参数，不重绘文字。
            maskLayer.locations = [-0.6, -0.3, 0.0]
            let sweep = CABasicAnimation(keyPath: "locations")
            sweep.fromValue = [-0.6, -0.3, 0.0]
            sweep.toValue = [1.0, 1.3, 1.6]
            sweep.duration = period
            sweep.repeatCount = .infinity
            sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            maskLayer.add(sweep, forKey: "sweep")
        }
    }
}
