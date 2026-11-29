import SwiftUI

/// 单条消息。
struct MessageRow: View, Equatable {

    let message: ChatMessage
    let isStreaming: Bool
    /// 正在生成时，正文来自这个轻量容器（只有它变化，不会带着整个窗口一起重绘）。
    var buffer: StreamingBuffer? = nil

    /// 只比较「真正影响这一行长相」的三样东西。
    ///
    /// 流结束时会话数组整体变化（正文落地、`sessions` 清空），SwiftUI 会把列表里
    /// **每一行**的 body 重新求值一遍——几十个气泡同时重建玻璃图层，主线程会卡住
    /// 好几秒，看起来就是「回答结束后页面黑几秒」。声明相等性后，没变的行直接跳过。
    static func == (lhs: MessageRow, rhs: MessageRow) -> Bool {
        lhs.isStreaming == rhs.isStreaming
            && lhs.buffer === rhs.buffer
            && lhs.message == rhs.message
    }

    var body: some View {
        // 显示层兜底：即使存档被旧构建写回旧格式，也实时把 `> 思考：` 引用块
        // 拆成独立的思考区，正文里绝不再出现引用块语法字符。
        let split = message.role != .user && message.thinking == nil
            ? MarkdownSanitizer.splitLegacyThinking(message.text)
            : nil
        switch message.role {
        case .user:
            HStack(alignment: .top, spacing: 0) {
                Spacer(minLength: 72)
                VStack(alignment: .leading, spacing: 6) {
                    if let names = message.attachmentNames, !names.isEmpty {
                        ForEach(names, id: \.self) { name in
                            Label(name, systemImage: "paperclip")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    if !message.text.isEmpty {
                        Text(message.text)
                            .font(.body)
                            .textSelection(.enabled)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .glassEffect(.regular)
            }

        default:
            VStack(alignment: .leading, spacing: 10) {
                if isStreaming, let buffer {
                    StreamingAssistantRow(buffer: buffer, isError: message.isError)
                } else if message.isError {
                    // 整条回答就是一条错误：直接装进卡片，不再是裸红字。
                    ErrorBlockView(text: message.text)
                } else if !message.text.isEmpty {
                    MarkdownText(text: split?.body ?? message.text,
                                 sources: message.sources ?? [],
                                 thinking: message.thinking ?? split?.thinking)
                        .textSelection(.enabled)
                }
                // 回答中途被中断：正文照常显示，说明单独一张卡片挂在下面。
                if !message.isError, let note = message.errorNote {
                    ErrorBlockView(text: note)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// 正在生成的气泡：订阅 `StreamingBuffer`，逐字刷新。
struct StreamingAssistantRow: View {

    @ObservedObject var buffer: StreamingBuffer
    var isError: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if buffer.text.isEmpty && buffer.sources.isEmpty && !buffer.hasThinking {
                // 普通文字 + iOS 7「滑动来解锁」式的扫光，比单个方块光标自然得多；
                // 思考流一到就整体切到思考组件（下面的 transition 负责过渡）。
                ShimmerLabel(text: "正在思考", fontSize: 13)
                    .frame(height: 18)
                    .padding(.vertical, 4)
                    .transition(StreamMotion.insert)
            } else {
                // 流式过程中就走完整渲染（与收尾后的排版完全一致）：
                // 代码块、表格、公式、引用角标边收边排，结束时不会有"整段重排"的跳变。
                // 搜索来源 / 思考先于正文到达时，也能先显示对应的区块。
                MarkdownText(text: buffer.text,
                             sources: buffer.sources,
                             isError: isError,
                             showsCaret: true,
                             thinking: buffer.hasThinking ? buffer.thinking : nil)
            }
        }
        // 只在这两种「结构性」切换时开弹簧：占位提示 → 正文、思考区出现。
        .animation(StreamMotion.settle, value: buffer.text.isEmpty)
        .animation(StreamMotion.settle, value: buffer.hasThinking)
    }
}

/// 跟着流式文本滚动到底部（只有它在观察 buffer，避免整页重绘）。
struct StreamingScrollFollower: View {

    @ObservedObject var buffer: StreamingBuffer
    let proxy: ScrollViewProxy
    let bottomID: String

    @LocalState private var lastScroll = Date.distantPast

    var body: some View {
        Color.clear
            .frame(height: 0)
            .onChange(of: buffer.text) { _, _ in
                // 跟着正文推送频率走（~12 次/秒）：之前 4 次/秒时，
                // 内容是随着四次/秒的滚动一格一格往上跳的，那才是主要的顿挫感来源。
                let now = Date()
                guard now.timeIntervalSince(lastScroll) >= 0.05 else { return }
                lastScroll = now
                proxy.scrollTo(bottomID, anchor: .bottom)
            }
    }
}

/// 右侧对话区：顶栏 + 消息流 / 空白态 + 底部输入。
struct ChatDetailView: View {

    @ObservedObject var store: ChatStore
    @ObservedObject var settings: ProviderSettingsStore
    var onOpenSettings: () -> Void

    @LocalState private var draft: String = ""
    @LocalState private var showsOptionMenu = false
    /// 待发送的附件（抽好文字，只等发送）。
    @LocalState private var attachments: [ChatAttachment] = []
    @LocalState private var attachmentError: String?

    /// Finder「发送到 SwiftAI」等外部入口投递进来的文件队列。
    @ObservedObject private var intake = IncomingIntake.shared

    /// 每条会话各自的草稿（切走时暂存，切回来还原）。
    @LocalState private var drafts: [UUID: String] = [:]

    private let bottomID = "chat.bottom"

    var body: some View {
        // 顶部交给系统的滚动边缘效果（NSScrollPocket）；
        // 底部用 safeAreaInset 让对话台「浮」在消息流上：消息会从玻璃组件
        // 底下穿过（玻璃负责压暗与模糊），组件背后不再是一整条实色底。
        content
            .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .background(Color(nsColor: .windowBackgroundColor))
        // 外部投递的文件（Finder 扩展 / swiftai:// URL）自动进附件栏：
        // onAppear 兜住「队列先到、视图后建」的情况，onChange 兜住窗口已开着的情况。
        .onAppear {
            loadExternalFilesIfNeeded()
            syncTitlebarEdge()
        }
        // 空状态 ↔ 有消息、切换会话：都要重新对一次（口袋是系统在布局时造的，
        // 可能比视图晚一拍）。
        .onChange(of: store.selectedID) { _, _ in syncTitlebarEdge() }
        .onChange(of: store.selectedConversation?.messages.count ?? 0) { _, _ in syncTitlebarEdge() }
        // 切换会话：暂存当前草稿、还原目标会话的草稿，附件一律清空
        // （图片数据占内存，且很容易一不留神发到错误的会话）。
        .onChange(of: store.selectedID) { old, new in
            if let old { drafts[old] = draft }
            draft = new.flatMap { drafts[$0] } ?? ""
            attachments = []
            attachmentError = nil
        }
        .onChange(of: intake.pendingURLs) { _, _ in loadExternalFilesIfNeeded() }
        // 标题交给系统标题栏：主标题＝会话名，副标题＝模型。
        // 窗口用 unified 工具栏样式，标题与按钮因此落在同一行。
        .alert("附件没有添加成功", isPresented: Binding(
            get: { attachmentError != nil },
            set: { if !$0 { attachmentError = nil } }
        )) {
            Button("好", role: .cancel) { attachmentError = nil }
        } message: {
            Text(attachmentError ?? "")
        }
        .navigationTitle(store.selectedConversation?.title ?? "新对话")
        .navigationSubtitle(store.selectedModeLabel)
        // 两个按钮一左一右：新建在导航区（侧栏开关旁边），搜索在右侧操作区。
        // 分成两个 ToolbarItem 而不是一个 Group —— 相邻的按钮会被系统并成一颗更大的胶囊。
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    store.newConversation()
                    draft = ""
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .help("新建对话")
            }

            // 右侧这里是「更多选项」：深度思考 / 联网搜索都收在它下面。
            // 只在这条对话绑定的网页模式里出现（切到别的模式不影响老对话）。
            if store.selectedProvider == .deepseekWeb || store.selectedProvider == .qwenWeb {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showsOptionMenu = true
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .help("更多选项")
                    .popover(isPresented: $showsOptionMenu, arrowEdge: .bottom) {
                        optionMenu
                    }
                }
            }
        }
    }

    /// 空状态下屏蔽详情列标题栏底边那条硬线（见 `DetailTitlebarEdge`）。
    private func syncTitlebarEdge() {
        let empty = store.selectedConversation?.messages.isEmpty ?? true
        DetailTitlebarEdge.setEmptyState(empty)
        guard empty else { return }
        // 口袋由系统在布局时创建：再补两次，确保它建出来之后也被处理。
        DispatchQueue.main.async { DetailTitlebarEdge.setEmptyState(true) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { DetailTitlebarEdge.setEmptyState(true) }
    }

    // MARK: - 主区域

    @ViewBuilder
    private var content: some View {
        if let conversation = store.selectedConversation, !conversation.messages.isEmpty {
            messages(conversation)
        } else {
            emptyState
        }
    }

    private func messages(_ conversation: Conversation) -> some View {
        // 每条会话自己的流式上下文（缓冲、心跳、任务都在里面）。
        let session = store.session(for: conversation.id)
        return GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        ForEach(conversation.messages) { message in
                            MessageRow(
                                message: message,
                                isStreaming: message.id == session?.messageID,
                                buffer: session?.buffer
                            )
                            // 行内容没变就不重算 body（见 MessageRow 的 == 实现）：
                            // 流结束时只重绘真正变化的那一行，避免整屏气泡一起重建玻璃。
                            .equatable()
                            .id(message.id)
                            .transition(StreamMotion.insert)
                        }
                        // 只在「这条会话自己正在生成」时跟随滚动：
                        // 每条会话有独立缓冲，别的会话在后台生成不会拽动这一屏。
                        if let session {
                            StreamingScrollFollower(buffer: session.buffer, proxy: proxy, bottomID: bottomID)
                        }
                        Color.clear
                            .frame(height: 1)
                            .id(bottomID)
                    }
                    .animation(StreamMotion.settle, value: conversation.messages.count)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 22)
                    // 内容至少要有一屏高：短会话因此不会贴到视口底部，
                    // 长会话的高度本来就超过一屏，这条不起作用。
                    .frame(minHeight: viewport.size.height, alignment: .top)
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
                }
                // 初始锚点固定在底部：
                // - 短会话内容 = 一屏高，顶部对齐，看起来就是贴顶；
                // - 长会话第一帧就落在最底部，切换时没有「先顶部再跳下去」。
                .defaultScrollAnchor(.bottom)
                // 新消息追加时跟到底部（切换会话不会触发它——视图是重建的）。
                .onChange(of: conversation.messages.count) { _, _ in
                    proxy.scrollTo(bottomID, anchor: .bottom)
                }
                // 注意：这里**不**再监听最后一条消息的正文。流式期间每一次增量都滚一次，
                // 等于每秒十几次整页布局 + 玻璃气泡重绘；跟随滚动统一交给
                // StreamingScrollFollower（4 次/秒）就够了。
            }
        }
        // 每个会话一套独立的滚动视图。
        //
        // 否则滚动位置会在会话之间继承：从长会话切到短会话时，旧的偏移超出新内容高度，
        // 屏幕上就是一片空白，直到 scrollTo 兜底跑完——快速切换时尤其明显。
        .id(conversation.id)
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            Spacer()
            // 空状态用 App 图标里的那只燕子（模板图 → 跟随深浅色，透明度压到很轻）。
            if let mark = Self.emptyMark {
                Image(nsImage: mark)
                    .resizable()
                    .renderingMode(.template)
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 132, height: 132)
                    .foregroundStyle(Color.primary.opacity(0.075))
                    .accessibilityHidden(true)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 空状态水印：资源只读一次。
    private static let emptyMark: NSImage? = {
        guard let url = Bundle.main.url(forResource: "swallow-mark", withExtension: "png") else {
            Perf.log("[empty] 缺少 swallow-mark.png")
            return nil
        }
        return NSImage(contentsOf: url)
    }()

    // MARK: - 底部

    @ViewBuilder
    private var footer: some View {
        if settings.isConfigured(for: store.selectedProvider) {
            ComposerView(
                text: $draft,
                isStreaming: store.isStreamingSelected,
                placeholder: "给 SwiftAI 发消息…",
                attachments: attachments,
                onAddAttachment: pickAttachments,
                onRemoveAttachment: { id in attachments.removeAll { $0.id == id } },
                onSend: send,
                onStop: { store.stopStreaming() },
                onNewChat: {
                    store.newConversation()
                    draft = ""
                    attachments = []
                }
            )
        } else {
            Button {
                onOpenSettings()
            } label: {
                Text("SwiftAI 不可用。请打开“设置”检查状态。")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .padding(.bottom, 16)
        }
    }

    private func send() {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else { return }
        let files = attachments
        draft = ""
        attachments = []
        store.send(text, attachments: files)
    }

    // MARK: - 附件

    /// 打开 Finder 文件选择器，只允许当前协议支持、且能在本地抽成文字的格式。
    private func pickAttachments() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = store.selectedProvider.allowedAttachmentTypes
        panel.prompt = "添加"
        panel.message = "选择要发送的文件：文本 / PDF 会抽出内容；图片发给视觉模型或本地 OCR"

        guard panel.runModal() == .OK else { return }

        loadExternalFiles(panel.urls)
    }

    /// Finder 扩展投递进来的文件：有就取走，装进附件栏。
    private func loadExternalFilesIfNeeded() {
        let urls = intake.consume()
        guard !urls.isEmpty else { return }
        loadExternalFiles(urls)
    }

    /// 把文件装进附件栏（文件选择器与外部投递共用）。
    private func loadExternalFiles(_ urls: [URL]) {
        // 按这条对话绑定的模式判断能否看图（设置里刚切换的模式不影响老对话）。
        let mode = store.selectedProvider
        let canSeeImages = settings.supportsVision(provider: mode, model: store.selectedModel)
        // 解码 / 缩放 / OCR 都在后台，选完立刻回到输入框。
        Task { @MainActor in
            for url in urls {
                guard !attachments.contains(where: { $0.url == url }) else { continue }
                switch await AttachmentLoader.load(url) {
                case .success(let attachment):
                    // 不能看图的通道只送 OCR 文字，认不出字就没必要塞过去
                    if attachment.isImage, attachment.text.isEmpty, !canSeeImages {
                        attachmentError = AttachmentError.noTextInImage(attachment.name).errorDescription
                        continue
                    }
                    attachments.append(attachment)
                    Perf.log("[attach] added \(attachment.name) (\(attachment.text.count) 字)")
                case .failure(let error):
                    attachmentError = error.errorDescription
                    Perf.log("[attach] failed \(url.lastPathComponent): \(error.errorDescription ?? "未知错误")")
                }
            }
        }
    }

    // MARK: - 更多选项（工具栏）

    /// 参考「天气 / 预览」那种 popover：图标 + 标题 + 一行说明 + 右侧开关，中间用原生分隔线。
    private var optionMenu: some View {
        // Qwen Web 目前对深度思考 / 联网搜索这两项配置不生效，先整体禁用置灰，
        // 免得开关点了没反应误导用户；等服务端行为对齐后再放开。
        // 判断依据是当前「选中对话」绑定的模式，不是设置里当前选的模式。
        let enabled = store.selectedProvider != .qwenWeb
        return VStack(spacing: 0) {
            ComposerOptionRow(
                systemImage: "brain.head.profile",
                title: "深度思考",
                detail: "先推理再回答，慢一些但更准",
                isOn: $settings.thinking,
                isEnabled: enabled
            )

            Divider()

            ComposerOptionRow(
                systemImage: "globe",
                title: "联网搜索",
                detail: "让模型检索最新网页内容",
                isOn: $settings.search,
                isEnabled: enabled
            )
        }
        .padding(.vertical, 4)
        .frame(width: 292)
    }
}

/// 底部对话台：左侧圆形「+」（新对话），中间胶囊输入框，右侧圆形发送/停止。
///
/// 三块高度统一（同一份 `ComposerMetrics.height`），各自是一颗系统玻璃：
/// 两颗圆钮用 `.circle`，输入条保持默认胶囊。
struct ComposerView: View {

    @Binding var text: String
    let isStreaming: Bool
    let placeholder: String
    /// 已选好、待发送的附件。
    var attachments: [ChatAttachment] = []
    var onAddAttachment: () -> Void = {}
    var onRemoveAttachment: (UUID) -> Void = { _ in }
    var onSend: () -> Void
    var onStop: () -> Void
    var onNewChat: () -> Void

    @FocusState private var isFocused: Bool

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 发送键可点：有内容或正在生成（此时是「停止」）。
    private var isEnabled: Bool { canSend || isStreaming }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !attachments.isEmpty {
                attachmentBar
            }

            HStack(alignment: .center, spacing: 10) {
                ComposerCircleButton(systemName: "plus", help: "添加附件", action: onAddAttachment)

                field

                // 发送 / 停止：圆形玻璃，位置就是原先「更多」那里。
                Button {
                    if isStreaming { onStop() } else { onSend() }
                } label: {
                    Image(systemName: isStreaming ? "stop.fill" : "arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: ComposerMetrics.height, height: ComposerMetrics.height)
                }
                .buttonStyle(.plain)
                .foregroundStyle(isEnabled ? Color.white : Color.secondary)
                .glassEffect(
                    isEnabled ? .regular.tint(Color.accentColor).interactive() : .regular.interactive(),
                    in: .circle
                )
                .disabled(!isEnabled)
                .help(isStreaming ? "停止生成" : "发送")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 14)
        .onAppear { isFocused = true }
    }

    /// 已选附件：一颗颗小胶囊，点叉移除。
    private var attachmentBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(attachments) { attachment in
                    HStack(spacing: 6) {
                        Image(systemName: attachment.kind.symbolName)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text(attachment.name)
                            .font(.system(size: 11))
                            .lineLimit(1)
                        Button {
                            onRemoveAttachment(attachment.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("移除附件")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .glassEffect(.regular, in: .capsule)
                }
            }
        }
    }

    // MARK: - 输入胶囊

    private var field: some View {
        HStack(alignment: .center, spacing: 8) {
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.body)
                .focused($isFocused)
                .onSubmit(onSend)
        }
        .padding(.horizontal, 14)
        // 固定高度，和左右两颗圆钮完全对齐。
        .frame(height: ComposerMetrics.height)
        .glassEffect(.regular)
    }
}

/// 对话台三个组件的统一高度。
enum ComposerMetrics {
    static let height: CGFloat = 36
}

/// 对话台两侧的圆形玻璃按钮（`+` / 发送）。
private struct ComposerCircleButton: View {

    let systemName: String
    var help: String = ""
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .medium))
                .frame(width: ComposerMetrics.height, height: ComposerMetrics.height)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .help(help)
    }
}

/// popover 里的一行开关：图标 + 标题 + 说明 + 开关，整行可点。
private struct ComposerOptionRow: View {

    let systemImage: String
    let title: String
    let detail: String
    @Binding var isOn: Bool
    /// 禁用时整行置灰、开关不可点（例如 Qwen Web 暂不支持这两项配置）。
    var isEnabled: Bool = true

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 19))
                .frame(width: 26)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .onTapGesture { if isEnabled { isOn.toggle() } }
        // 系统禁用外观 + 整行淡化：图标、文字、开关一起变灰，明示不可操作。
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.5)
    }
}
