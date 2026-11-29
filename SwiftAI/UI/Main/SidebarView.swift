import SwiftUI

/// 左侧会话列表：原生 `List` + `.sidebar` 样式，选中态与键盘操作交给系统，
/// 只有「一行对话长什么样」自己画——时间小字 + 标题，装在一张略带描边的卡片里。
struct SidebarView: View {

    @ObservedObject var store: ChatStore

    @LocalState private var renamingID: UUID?
    @LocalState private var renameText: String = ""

    var body: some View {
        // 顶部承载用 `safeAreaInset`，**不是** `safeAreaBar`。
        //
        // 实测（见 HANDOFF.md §3）：bar 会因为条里存在玻璃而被系统切成硬遮罩；
        // 换成 inset 后这条区域的边缘效果恢复成柔和过渡（PocketMask/PocketBlur 的
        // alpha 从 1.00 掉到 0.90 附近，内容不再被硬裁），搜索框与 tab 的视觉一点没变。
        list
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 8) {
                    SearchField(text: $store.searchText)
                    ProviderSwitch(store: store)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
    }

    private var list: some View {
        // 不用 List 自带的 selection：它会在行背后再画一层圆角高亮，
        // 和我们这张 16pt 的玻璃卡片套在一起就是「双 container」。
        // 选中态改由玻璃自己上色，点击/右键菜单/分组全部保留。
        List {
            // 搜索没命中时给一句系统样式的说明（和「天气」搜索无结果一致）。
            if store.groups.isEmpty, !store.activeSearchText.isEmpty {
                ContentUnavailableView.search(text: store.activeSearchText)
                    .listRowSeparator(.hidden)
            }

            ForEach(store.groups) { group in
                Section(group.title) {
                    ForEach(group.items) { conversation in
                        ConversationCard(
                            conversation: conversation,
                            isSelected: store.selectedID == conversation.id
                        )
                        .equatable()
                        .onTapGesture { store.select(conversation.id) }
                        .contextMenu {
                            Button("重命名…") {
                                renameText = conversation.title
                                renamingID = conversation.id
                            }
                            Button("删除", role: .destructive) {
                                store.delete(conversation.id)
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .alert("重命名对话", isPresented: Binding(
            get: { renamingID != nil },
            set: { if !$0 { renamingID = nil } }
        )) {
            TextField("标题", text: $renameText)
            Button("取消", role: .cancel) { renamingID = nil }
            Button("保存") {
                if let id = renamingID { store.rename(id, to: renameText) }
                renamingID = nil
            }
        }
    }
}

/// 侧栏里的一行：上面一行是时间（次要色），下面是会话标题，整体装在一张玻璃卡片里。
///
/// 卡片用的是系统液态玻璃 `.regular`，形状指定为 16pt 连续曲率圆角；
/// 不叠自绘填充、描边或渐变，浅色/深色模式与背后的侧栏材质都由系统处理。
/// 列表本身仍是 `.sidebar` 样式的 `List`，选中、键盘、右键菜单都归系统管。
private struct ConversationCard: View, Equatable {

    let conversation: Conversation
    let isSelected: Bool

    /// 只有标题、时间、选中态会改变这一行的长相；正文/来源变化不该让所有卡片重建玻璃。
    static func == (lhs: ConversationCard, rhs: ConversationCard) -> Bool {
        lhs.isSelected == rhs.isSelected
            && lhs.conversation.id == rhs.conversation.id
            && lhs.conversation.title == rhs.conversation.title
            && lhs.conversation.updatedAt == rhs.conversation.updatedAt
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(Self.stamp.string(from: conversation.updatedAt))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Text(conversation.title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        // 系统原生的液态玻璃，圆角 16pt 连续曲率；不自绘填充。
        .glassEffect(.regular.interactive(), in: Self.shape)
        // 选中态用系统那种浅蓝色细描边，而不是给玻璃上色。
        .overlay {
            if isSelected {
                Self.shape.strokeBorder(Self.selectionStroke, lineWidth: 1.5)
            }
        }
        .contentShape(Self.shape)
        // 侧栏 List 自带约 16pt 的行内边距；用负值抵掉，让卡片铺满行容器
        // （左右只留 6pt 余量），行与行之间回到 3pt。
        .listRowInsets(EdgeInsets(top: 3, leading: -10, bottom: 3, trailing: -10))
        // 让卡片与顶部搜索框 / 开关**等宽**（实测：开关 244pt、卡片 232pt，差 12pt）。
        // 注意：`listRowInsets` 的负值到 -10 左右就被 List 夹住了，再负也不变宽；
        // 所以改用负的 `padding`——它不受 List 夹取，能真的往外扩。
        .padding(.horizontal, -6)
        .listRowSeparator(.hidden)
    }

    private static let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

    /// macOS 选中/聚焦那种浅蓝描边。
    private static let selectionStroke = Color(nsColor: .controlAccentColor).opacity(0.85)

    /// 参考样式是 `7.18 12:00PM`，所以固定在 en_US_POSIX 下按 `M.d h:mma` 排，
    /// 不受系统语言影响、也不会退化成中文长日期。
    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "M.d h:mma"
        return formatter
    }()
}


/// 系统搜索框（`NSSearchField`）：放大镜、清除按钮、焦点环都是 macOS 原生行为。
private struct SearchField: NSViewRepresentable {

    @Binding var text: String
    var placeholder: String = "搜索对话"

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = placeholder
        field.controlSize = .large
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        if field.stringValue != text {
            field.stringValue = text
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        private let text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            text.wrappedValue = field.stringValue
        }
    }
}
