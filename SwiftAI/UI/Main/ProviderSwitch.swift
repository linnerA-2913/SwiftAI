import AppKit
import SwiftUI

/// 侧栏搜索框下方的「下一轮用谁」开关。
///
/// 三个图层（自下而上），全部由系统液态玻璃绘制，没有自绘填充或描边：
/// 1. 底板 —— 一枚压了薄薄深色雾的 `.regular` 玻璃胶囊，托住整条；
/// 2. focus 玻璃 —— 一枚独立的玻璃胶囊，宽度固定为半条，靠 `offset` 平移到
///    当前选中那一半。它是独立一层，所以滑动的是玻璃，不是图标；
/// 3. 图标层 —— 两枚官方 logo 固定排在左右两半，画在玻璃**之上**（不会被磨砂糊掉）。
///    玻璃停在谁那一半，谁的图标就是启用状态（主色 + 不透明）。
///
/// 两层玻璃都不放进同一个 `GlassEffectContainer`：容器会把距离近的玻璃按
/// metaball 方式融合，两者一融合 focus 的边缘就会被拉成一条长渐变（发糊）。
struct ProviderSwitch: View {

    @ObservedObject var store: ChatStore
    @ObservedObject private var settings = ProviderSettingsStore.shared

    @Namespace private var glassNamespace

    /// 只在网页版两家之间切换：它们都是「登录即用」的免费通道，切换成本最低。
    private static let options: [ProviderKind] = [.deepseekWeb, .qwenWeb]

    /// 当前会话实际绑定的通道（会话自带快照，可能和设置里的不同）。
    private var active: ProviderKind? {
        let kind = store.selectedProvider
        return Self.options.contains(kind) ? kind : nil
    }

    private var activeIndex: Int? {
        active.flatMap { Self.options.firstIndex(of: $0) }
    }

    private var slide: Animation {
        .spring(response: 0.32, dampingFraction: 0.86)
    }

    var body: some View {
        // 两块玻璃**各自独立**：focus 要的是清楚边界（截图里那种干净的胶囊边），
        // 一旦放进同一个 GlassEffectContainer，容器会把两块玻璃融成一团，
        // focus 的左边缘就被拉成一条长渐变 —— 就是「糊得要死」的来源。
        // 底板用系统默认玻璃（不加 tint，不自己压色），focus 用它自带的那点亮面。
        // 其余几何（3 / 38 / 32、半格宽、padding 定位）一律不动。
        ZStack {
            // 1. 底板
            Capsule(style: .continuous)
                .fill(.clear)
                // 系统默认玻璃，不加任何 tint：颜色完全由系统按背景推算。
                .glassEffect(.regular, in: .capsule)

            // 2. focus 玻璃：布局定位，边界由玻璃自身的折射勾出来
            GeometryReader { proxy in
                let inset: CGFloat = 3
                let pillWidth = max((proxy.size.width - inset * 2) / CGFloat(Self.options.count), 1)
                let pillHeight = max(proxy.size.height - inset * 2, 1)

                HStack(spacing: 0) {
                    Capsule(style: .continuous)
                        .fill(.clear)
                        .frame(width: pillWidth, height: pillHeight)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .opacity(activeIndex == nil ? 0 : 1)
                        .padding(.leading, inset + pillWidth * CGFloat(activeIndex ?? 0))
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
            .allowsHitTesting(false)
        }
        // 3. 图标层：overlay 属于外层修饰，一定画在所有原生玻璃图层之上。
        .overlay {
            HStack(spacing: 0) {
                ForEach(Self.options, id: \.self) { kind in
                    segment(kind)
                }
            }
            .padding(3)
        }
        .frame(height: 38)
        .animation(slide, value: activeIndex)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("下一轮使用的服务商")
    }

    private func segment(_ kind: ProviderKind) -> some View {
        let isActive = active == kind
        let configured = settings.isConfigured(for: kind)

        return Button {
            guard !isActive else { return }
            // 切 tab = 用该通道开一条新对话（已有空白会话就复用它）。
            store.startConversation(with: kind)
        } label: {
            ProviderGlyph(kind: kind, active: isActive, configured: configured)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(configured ? "下一轮使用 \(kind.modeLabel)" : "\(kind.modeLabel) 还没登录，先去设置里填凭据")
        .accessibilityLabel(kind.modeLabel)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
    }
}

/// 一个通道的图标：官方 SVG 以模板图渲染（矢量，任意尺寸都清晰，颜色跟着前景色走）。
private struct ProviderGlyph: View {

    let kind: ProviderKind
    let active: Bool
    let configured: Bool

    var body: some View {
        Group {
            if let logo = ProviderLogo.image(for: kind) {
                Image(nsImage: logo)
                    .resizable()
                    .renderingMode(.template)
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 19, height: 19)
            } else {
                // 资源缺失时的兜底：至少保留可点的形状。
                Image(systemName: "circle.hexagongrid.fill")
                    .font(.system(size: 15, weight: .semibold))
            }
        }
        .foregroundStyle(active ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
        // 没配凭据的通道再压暗一档，一眼能看出「点了也不通」。
        .opacity(active ? 1 : (configured ? 0.6 : 0.3))
        // 只有颜色与透明度过渡，位置永远不动。
        .animation(.easeOut(duration: 0.22), value: active)
    }
}

/// 官方 logo 的加载与缓存（SVG 由 AppKit 直接按矢量渲染）。
@MainActor
private enum ProviderLogo {

    private static var cache: [ProviderKind: NSImage] = [:]
    private static var missing: Set<ProviderKind> = []

    static func image(for kind: ProviderKind) -> NSImage? {
        if let hit = cache[kind] { return hit }
        guard !missing.contains(kind) else { return nil }

        let name: String
        switch kind {
        case .deepseekWeb: name = "deepseek-logo"
        case .qwenWeb: name = "qwen-logo"
        default: return nil
        }
        guard let url = Bundle.main.url(forResource: name, withExtension: "svg"),
              let data = try? Data(contentsOf: url),
              let image = NSImage(data: data) else {
            missing.insert(kind)
            Perf.log("[provider-switch] 缺少 logo 资源 \(name).svg")
            return nil
        }
        cache[kind] = image
        return image
    }
}
