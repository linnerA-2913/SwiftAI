import SwiftUI

/// 主窗口根视图：原生 `NavigationSplitView`（系统侧栏 + 详情区）。
struct MainWindowView: View {

    @ObservedObject var store: ChatStore
    @ObservedObject var settings: ProviderSettingsStore

    @LocalState private var isShowingSettings = false

    var body: some View {
        NavigationSplitView {
            SidebarView(store: store)
                .navigationSplitViewColumnWidth(min: 220, ideal: 264, max: 320)
        } detail: {
            ChatDetailView(
                store: store,
                settings: settings,
                onOpenSettings: { isShowingSettings = true }
            )
        }
        .navigationSplitViewStyle(.balanced)
        // 边缘效果交给系统（NSScrollPocket）：显隐由系统按滚动位置自己控制——
        // 没有内容滚到栏下面时它本来就不出现，不需要我们额外判断。
        // 统一用软渐变（`.soft`），和「照片」一致；`.hard` 会画一条近乎不透明的硬边界，
        // 静止在顶部时也看得见，正是要避免的。
        // 文档：`scrollEdgeEffectStyle` 作用于「这条层级里的 scroll view」，所以放在容器这一层。
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .frame(minWidth: 880, minHeight: 560)
        .sheet(isPresented: $isShowingSettings) {
            SettingsView(settings: settings)
                .frame(width: 560, height: 620)
        }
    }
}
