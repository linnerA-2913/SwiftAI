import AppKit
import SwiftUI

/// 侧边栏 / 卡片的系统材质背景。
struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .sidebar
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var isEmphasized: Bool = false

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .followsWindowActiveState
        view.isEmphasized = isEmphasized
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
        view.isEmphasized = isEmphasized
    }
}

/// 流式输出时跟在文字后面的闪动光标。
struct BlinkingCursor: View {
    @LocalState private var visible = true

    var body: some View {
        RoundedRectangle(cornerRadius: 1.1, style: .continuous)
            .fill(Color.primary.opacity(0.82))
            .frame(width: 2.5, height: 15)
            .opacity(visible ? 1 : 0)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true)) {
                    visible = false
                }
            }
    }
}

// MARK: - 本地状态

/// 背景：部分构建环境（关闭了 Swift 宏插件）里 `@State` 无法展开，
/// 这里提供一个语义等价的替代品：视图本地、可读写、修改会触发刷新，`$value` 也能取到 Binding。
/// 用法与 `@State` 完全一致；在有完整工具链的环境里可以整体换回 `@State`。
@propertyWrapper
struct LocalState<Value>: DynamicProperty {
    @StateObject private var box: LocalStateBox<Value>

    init(wrappedValue: Value) {
        _box = StateObject(wrappedValue: LocalStateBox(wrappedValue))
    }

    var wrappedValue: Value {
        get { box.value }
        nonmutating set { box.value = newValue }
    }

    var projectedValue: Binding<Value> {
        Binding(get: { box.value }, set: { box.value = $0 })
    }
}

final class LocalStateBox<Value>: ObservableObject {
    @Published var value: Value
    init(_ value: Value) { self.value = value }
}
