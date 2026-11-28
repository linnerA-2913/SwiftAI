import SwiftUI

/// SwiftAI 风格输入浮层的视图。
///
/// 结构非常薄：一个 `GlassEffectContainer` + 一颗 `.regular` 液态玻璃胶囊，
/// 胶囊内部只有一个原生 `TextField` 和一个装饰性的右侧图标（默认 `arrow.up.circle.fill`）。
///
/// 材质、模糊、光照、边缘折射全部由系统（SwiftUI / NSGlassEffectView）绘制，
/// 玻璃本身**没有任何 tint**。唯一的"额外"处理是压在玻璃之上的一层纯黑纵向梯度
/// （见 `scrim`）与下沿高光（见 `edgeLight`）—— 因为系统 regular 玻璃比 Siri
/// 实际使用的浮层要透得多，不加这两层观感差距明显，详见 README。
struct OverlayView: View {

    @ObservedObject var model: OverlayModel

    /// 玻璃过渡用的命名空间。
    @Namespace private var glassNamespace

    @FocusState private var isFieldFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // MARK: - 动效参数

    /// 出现：与 Siri 一致的轻弹簧，略有回弹但不夸张。
    private var appearance: Animation {
        reduceMotion
            ? .easeOut(duration: 0.16)
            : .spring(response: 0.42, dampingFraction: 0.80, blendDuration: 0.12)
    }

    /// 收起：比出现更快、更干脆。
    private var disappearance: Animation {
        .easeIn(duration: reduceMotion ? 0.12 : 0.18)
    }

    var body: some View {
        GlassEffectContainer(spacing: 0) {
            ZStack {
                if model.isPresented {
                    shadow

                    bar
                        .background(scrim)
                        .overlay(edgeLight)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .glassEffectTransition(.materialize)
                        .glassEffectID(OverlayMetrics.glassID, in: glassNamespace)
                }
            }
        }
        .frame(width: OverlayMetrics.windowWidth, height: OverlayMetrics.windowHeight)
        .scaleEffect(scale)
        .opacity(model.isPresented ? 1 : 0)
        .blur(radius: blurRadius)
        .animation(model.isPresented ? appearance : disappearance, value: model.isPresented)
        .animation(.spring(response: 0.24, dampingFraction: 0.72), value: model.isPressing)
        .onChange(of: model.isPresented) { _, presented in
            if presented {
                // 玻璃刚开始 materialize 时再抢焦点，避免光标比浮层先出现。
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(60))
                    isFieldFocused = true
                }
            } else {
                isFieldFocused = false
            }
        }
    }

    /// 出现时从 93% 轻轻放大 + 淡入 + 轻微模糊"凝结"；提交时轻微下压。
    private var scale: CGFloat {
        guard model.isPresented else { return reduceMotion ? 1 : 0.93 }
        return model.isPressing ? 0.975 : 1
    }

    /// 收起 / 出现时的模糊量：Siri 的玻璃是"凝结"出来的，不是硬切。
    private var blurRadius: CGFloat {
        guard !model.isPresented, !reduceMotion else { return 0 }
        return 8
    }

    // MARK: - 胶囊

    private var bar: some View {
        HStack(spacing: OverlayMetrics.interItemSpacing) {
            TextField(
                "",
                text: $model.text,
                prompt: Text(OverlayMetrics.placeholder)
                    .foregroundStyle(OverlayMetrics.placeholderColor)
            )
            .textFieldStyle(.plain)
            .font(.system(size: OverlayMetrics.fontSize, weight: .regular))
            .foregroundStyle(OverlayMetrics.textColor)
            .tint(.white)
            .focused($isFieldFocused)
            .focusEffectDisabled()
            .onSubmit { model.submit() }
            .accessibilityLabel(OverlayMetrics.placeholder)

            Image(systemName: OverlayMetrics.trailingIconName)
                .font(.system(size: OverlayMetrics.trailingIconSize, weight: .regular))
                .foregroundStyle(OverlayMetrics.trailingIconColor)
                .accessibilityHidden(true)
        }
        .padding(.leading, OverlayMetrics.leadingInset)
        .padding(.trailing, OverlayMetrics.trailingInset)
        .frame(width: OverlayMetrics.barWidth, height: OverlayMetrics.barHeight)
        .contentShape(Capsule())
        .onTapGesture { isFieldFocused = true }
    }

    // MARK: - 深色梯度

    /// 叠在玻璃之上的纯黑色纵向梯度：顶部压到接近纯黑，底部只留一点压暗，
    /// 与 Siri 的浮层完全一致。留 1pt 边距是为了不盖住玻璃自带的边缘高光。
    @ViewBuilder
    private var scrim: some View {
        if OverlayMetrics.usesOverlayScrim {
            Capsule()
                .fill(
                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(OverlayMetrics.scrimTopOpacity), location: 0),
                            .init(color: .black.opacity(OverlayMetrics.scrimBottomOpacity), location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .padding(1)
                .allowsHitTesting(false)
        }
    }

    /// 胶囊边缘高光：上沿一丝极淡的亮线，下沿是明显更亮的柔光。
    /// 强度为 0 时整层不绘制，完全交回系统玻璃自己的边缘表现。
    @ViewBuilder
    private var edgeLight: some View {
        if OverlayMetrics.rimOpacity > 0 || OverlayMetrics.rimTopOpacity > 0 {
            edgeLightShape
        }
    }

    private var edgeLightShape: some View {
        Capsule()
            .strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: .white.opacity(OverlayMetrics.rimTopOpacity), location: 0),
                        .init(color: .white.opacity(0.02), location: 0.18),
                        .init(color: .white.opacity(0.03), location: OverlayMetrics.rimStart),
                        .init(color: .white.opacity(OverlayMetrics.rimOpacity), location: 1),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 1
            )
            .blur(radius: OverlayMetrics.rimBlur)
            .padding(0.5)
            .allowsHitTesting(false)
    }

    // MARK: - 投影

    /// 玻璃本身不带投影，这里用一层模糊的黑色胶囊模拟 Siri 浮层下方的柔和阴影。
    private var shadow: some View {
        Capsule()
            .fill(OverlayMetrics.shadowColor)
            .frame(
                width: OverlayMetrics.barWidth - OverlayMetrics.shadowInsetX,
                height: OverlayMetrics.barHeight - OverlayMetrics.shadowInsetY
            )
            .blur(radius: OverlayMetrics.shadowRadius)
            .offset(y: OverlayMetrics.shadowOffsetY)
            .allowsHitTesting(false)
    }
}
