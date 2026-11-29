import SwiftUI

/// 主窗口根视图：原生 `NavigationSplitView`（系统侧栏 + 详情区）。
struct MainWindowView: View {

    @ObservedObject var store: ChatStore
    @ObservedObject var settings: ProviderSettingsStore

    @ObservedObject private var nav = AppNavigation.shared

    var body: some View {
        NavigationSplitView {
            SidebarView(store: store)
                .navigationSplitViewColumnWidth(min: 220, ideal: 264, max: 320)
        } detail: {
            detail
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
        // 选中任意对话就离开设置页（侧栏点击、⌘N 新建都算）。
        .onChange(of: store.selectedID) { _, _ in nav.closeSettings() }
    }

    /// 详情区：设置是这里的一页，不是弹窗。
    @ViewBuilder
    private var detail: some View {
        if nav.showsSettings {
            SettingsView(settings: settings, onClose: { nav.closeSettings() })
                .navigationTitle("设置")
                .toolbar {
                    // 返回按钮放在导航区（标题左侧），和系统「返回上一级」的位置一致。
                    ToolbarItem(placement: .navigation) {
                        Button {
                            nav.closeSettings()
                        } label: {
                            Image(systemName: "chevron.backward")
                        }
                        .help("返回对话")
                    }
                }
        } else {
            ChatDetailView(
                store: store,
                settings: settings,
                onOpenSettings: { nav.openSettings() }
            )
        }
    }
}
