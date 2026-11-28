import Foundation
import SwiftUI

/// 侧边栏的一个分组。
struct ConversationGroup: Identifiable {
    let id: String
    let title: String
    let items: [Conversation]
}

/// 会话仓库：负责列表、选中、落库，以及驱动流式对话。
@MainActor
final class ChatStore: ObservableObject {

    static let shared = ChatStore()

    @Published private(set) var conversations: [Conversation] = []
    @Published var selectedID: UUID?
    @Published var searchText: String = ""

    /// 正在流式生成的 assistant 消息 id（用于显示光标与"停止"按钮）。
    @Published private(set) var streamingMessageID: UUID?
    @Published private(set) var isStreaming = false
    @Published var lastError: String?

    /// 正在生成的那条消息的增量（单独发布，避免每个 token 重建整个窗口）。
    let streamBuffer = StreamingBuffer()

    private let settings = ProviderSettingsStore.shared
    private var streamTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    /// 流静默看门狗：负责把「卡死的流」收尾，不让界面永远转圈。
    private var stallWatchdog: Task<Void, Never>?
    /// 多久连一个帧都没收到就判定卡死。搜索 / 深度思考阶段虽然没有正文，
    /// 但帧一直在来（搜索进度、思考碎片），所以不会被这条规则误杀。
    private static let streamSilenceTimeout: TimeInterval = 45
    /// 待发给模型的图片（messageID → JPEG）。只在内存里，重启即丢。
    private var pendingImages: [UUID: [Data]] = [:]
    /// 生成期间的「App Nap 豁免」：窗口被挡住时系统会把后台任务的调度压到极低，
    /// 流式输出就会一顿一顿。声明成用户发起的活动即可避免。
    private var activityToken: NSObjectProtocol?

    private let fileURL: URL

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SwiftAI", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        LegacyMigration.migrateConversations(into: support)
        fileURL = support.appendingPathComponent("conversations.json")
        load()
        if conversations.isEmpty {
            // 和 Siri 一样：打开就有一条「新对话」待用。
            conversations = [Conversation(
                title: "新对话",
                provider: settings.kind,
                model: settings.model
            )]
        }
        selectedID = conversations.first?.id
    }

    // MARK: - 读取

    var selectedConversation: Conversation? {
        guard let selectedID else { return nil }
        return conversations.first { $0.id == selectedID }
    }

    var selectedIndex: Int? {
        guard let selectedID else { return nil }
        return conversations.firstIndex { $0.id == selectedID }
    }

    /// 选中对话绑定的模式（切换设置不影响已有对话）。
    var selectedProvider: ProviderKind { selectedConversation?.provider ?? settings.kind }
    var selectedModel: String { selectedConversation?.model ?? settings.model }
    /// 副标题：用对话自己的模式，而不是当前设置里的模式。
    var selectedModeLabel: String { selectedProvider.modeLabel }

    /// 某条对话绑定的模式（兼容没有快照的老存档）。
    private func binding(for index: Int) -> (provider: ProviderKind, model: String) {
        let conversation = conversations[index]
        return (conversation.provider ?? settings.kind, conversation.model ?? settings.model)
    }

    /// 侧边栏展示用：按搜索词过滤，再按时间分组。
    var groups: [ConversationGroup] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = conversations.filter { conversation in
            guard !keyword.isEmpty else { return true }
            if conversation.title.lowercased().contains(keyword) { return true }
            return conversation.messages.contains { $0.text.lowercased().contains(keyword) }
        }

        let calendar = Calendar.current
        let sorted = filtered.sorted { $0.updatedAt > $1.updatedAt }
        var today: [Conversation] = []
        var yesterday: [Conversation] = []
        var earlier: [Conversation] = []

        for conversation in sorted {
            if calendar.isDateInToday(conversation.updatedAt) {
                today.append(conversation)
            } else if calendar.isDateInYesterday(conversation.updatedAt) {
                yesterday.append(conversation)
            } else {
                earlier.append(conversation)
            }
        }

        var result: [ConversationGroup] = []
        if !today.isEmpty { result.append(ConversationGroup(id: "today", title: "今天", items: today)) }
        if !yesterday.isEmpty { result.append(ConversationGroup(id: "yesterday", title: "昨天", items: yesterday)) }
        if !earlier.isEmpty { result.append(ConversationGroup(id: "earlier", title: "更早", items: earlier)) }
        return result
    }

    // MARK: - 选中 / 增删改

    func select(_ id: UUID?) {
        selectedID = id
        lastError = nil
    }

    @discardableResult
    func newConversation() -> UUID {
        // 已经有一条空白会话就复用它，避免侧栏堆满空的「新对话」。
        // 空白会话视作「下一次对话」：按当前设置刷新模式快照。
        if let emptyIndex = conversations.firstIndex(where: { $0.isEmpty }) {
            conversations[emptyIndex].provider = settings.kind
            conversations[emptyIndex].model = settings.model
            selectedID = conversations[emptyIndex].id
            scheduleSave()
            return conversations[emptyIndex].id
        }
        let conversation = Conversation(
            title: "新对话",
            provider: settings.kind,
            model: settings.model
        )
        conversations.insert(conversation, at: 0)
        selectedID = conversation.id
        scheduleSave()
        return conversation.id
    }

    func delete(_ id: UUID) {
        conversations.removeAll { $0.id == id }
        if selectedID == id {
            selectedID = conversations.first?.id
        }
        scheduleSave()
    }

    func rename(_ id: UUID, to title: String) {
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        conversations[index].title = trimmed.isEmpty ? conversations[index].title : trimmed
        scheduleSave()
    }

    // MARK: - 对话

    /// 从浮层进来的入口：开一个新会话并立刻发问。
    func startConversation(with prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        stopStreaming()

        let id = newConversation()
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        conversations[index].title = Conversation.makeTitle(from: trimmed)
        conversations[index].messages.append(ChatMessage(role: .user, text: trimmed))
        conversations[index].updatedAt = Date()
        selectedID = id

        beginStreaming(conversationIndex: index)
        scheduleSave()
    }

    /// 主窗口输入框发送（可带附件）。
    func send(_ text: String, attachments: [ChatAttachment] = []) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }

        var target = selectedIndex
        if target == nil {
            let id = newConversation()
            target = conversations.firstIndex(where: { $0.id == id })
        }
        guard let index = target else { return }

        stopStreaming()

        // 一段对话里的模式是固定的：附件能不能直接走视觉通道，按这条对话
        // 绑定的服务商/模型判断，不能拿设置里刚切换的模式去判断。
        let bound = binding(for: index)
        let canSeeImages = settings.supportsVision(provider: bound.provider, model: bound.model)

        let attachmentTitle = attachments.map(\.name).joined(separator: "、")
        if conversations[index].messages.isEmpty {
            conversations[index].title = Conversation.makeTitle(
                from: trimmed.isEmpty ? attachmentTitle : trimmed
            )
        }

        var message = ChatMessage(role: .user, text: trimmed)
        if !attachments.isEmpty {
            message.attachmentNames = attachments.map(\.name)
            // 能直接看图的通道：图片走本体，文本块里就不再重复贴 OCR 结果
            let inlineText = canSeeImages
                ? attachments.filter { !$0.isImage }
                : attachments
            let block = AttachmentLoader.contextBlock(for: inlineText)
            message.attachmentContext = block.isEmpty ? nil : block
            if canSeeImages {
                let images = attachments.compactMap(\.imageData)
                if !images.isEmpty { pendingImages[message.id] = images }
            }
        }
        conversations[index].messages.append(message)
        conversations[index].updatedAt = Date()

        beginStreaming(conversationIndex: index)
        scheduleSave()
    }

    func stopStreaming() {
        stopStreaming(reason: nil)
    }

    /// 停止生成。`reason` 非空表示是「被动中断」（超时 / 通道断开），
    /// 会写进消息末尾，让用户知道这不是回答正常结束。
    func stopStreaming(reason: String?) {
        streamTask?.cancel()
        streamTask = nil
        stallWatchdog?.cancel()
        stallWatchdog = nil
        let streamed = streamBuffer.finish()
        // 按「正在生成的那条消息 id」跨会话找，而不是只看当前选中的会话：
        // 流式期间切到别的对话再按停止，旧写法会在选中的会话里找不到消息，
        // 已经收到的正文就整段丢了。
        if let streamingMessageID,
           let index = conversations.firstIndex(where: { conversation in
               conversation.messages.contains { $0.id == streamingMessageID }
           }),
           let messageIndex = conversations[index].messages.firstIndex(where: { $0.id == streamingMessageID }) {
            if conversations[index].messages[messageIndex].text.isEmpty {
                conversations[index].messages[messageIndex].text = streamed
            }
            // 手动停止时也要保住已经收到的来源 / 思考（finishStreaming 随后会再写一次，无害）。
            if !streamBuffer.sources.isEmpty {
                conversations[index].messages[messageIndex].sources = streamBuffer.sources
            }
            if !streamBuffer.thinking.isEmpty {
                conversations[index].messages[messageIndex].thinking = streamBuffer.thinking
            }
            if let reason {
                let current = conversations[index].messages[messageIndex].text
                if current.isEmpty {
                    conversations[index].messages[messageIndex].text = reason
                    conversations[index].messages[messageIndex].isError = true
                } else {
                    conversations[index].messages[messageIndex].text = current + "\n\n[中断] " + reason
                }
                lastError = reason
            }
            if conversations[index].messages[messageIndex].text.isEmpty {
                conversations[index].messages.remove(at: messageIndex)
            }
        }
        streamingMessageID = nil
        isStreaming = false
        endActivity()
        scheduleSave()
    }

    /// 看门狗：`StreamHeartbeat` 是「每收到一个 SSE 帧就打一次点」，
    /// 所以它衡量的是「服务端还有没有任何反应」，而不是「有没有正文」。
    /// 网络黑洞、网页进程被回收、服务端挂住连接不发数据，都会在这里被收尾。
    private func startStallWatchdog(startedAt: Date) {
        stallWatchdog?.cancel()
        stallWatchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isStreaming else { return }
                let idle = StreamHeartbeat.shared.idleSeconds(since: startedAt)
                guard idle >= Self.streamSilenceTimeout else { continue }
                Perf.log(String(format: "[stall] 静默 %.0fs（已收 %d 帧），判定卡死并收尾",
                                idle, StreamHeartbeat.shared.frameCount))
                self.stopStreaming(reason: "服务端 \(Int(idle)) 秒没有任何响应，已自动停止（已收到的内容保留）")
                return
            }
        }
    }

    private func beginActivity() {
        guard activityToken == nil else { return }
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled, .suddenTerminationDisabled],
            reason: "正在生成回答"
        )
    }

    private func endActivity() {
        guard let activityToken else { return }
        ProcessInfo.processInfo.endActivity(activityToken)
        self.activityToken = nil
    }

    private func beginStreaming(conversationIndex index: Int) {
        Perf.mark("发送-准备请求")
        // 用这条对话自己绑定的服务商/模型，而不是设置里当前选中的那个。
        let bound = binding(for: index)
        let client = ChatClientFactory.client(for: bound.provider)
        let context = conversations[index].messages
        var request = Perf.time("makeRequest") {
            settings.makeRequest(messages: context, provider: bound.provider, model: bound.model)
        }
        request.sessionKey = "\(bound.provider.rawValue):\(conversations[index].id.uuidString)"
        Perf.log("[mode] conversation=\(conversations[index].id.uuidString.prefix(8)) "
            + "provider=\(bound.provider.rawValue) model=\(bound.model)")

        // 图片：交给支持看图的通道，挂到最后一条用户消息上（发完就丢掉，不落盘）。
        if let userMessage = conversations[index].messages.last(where: { $0.role == .user }),
           let images = pendingImages[userMessage.id] {
            request.images = images
            pendingImages[userMessage.id] = nil
        }

        // 附件正文不显示在气泡里，但要让模型看到：拼到最后一条用户消息后面。
        if let attachments = conversations[index].messages.last(where: { $0.role == .user })?.attachmentContext,
           !attachments.isEmpty,
           let lastUser = request.messages.lastIndex(where: { $0.role == .user }) {
            request.messages[lastUser].text += "\n\n" + attachments
        }

        let assistant = ChatMessage(role: .assistant, text: "")
        conversations[index].messages.append(assistant)
        conversations[index].updatedAt = Date()
        streamingMessageID = assistant.id
        isStreaming = true
        lastError = nil
        streamBuffer.reset()
        StreamHeartbeat.shared.reset()
        beginActivity()
        // 先起看门狗再发请求：万一请求阶段就挂住（建会话 / 拿 PoW / 桥接没响应），
        // 同样会被收尾，不会出现「点了发送什么都没发生」。
        let streamStartedAt = Date()
        startStallWatchdog(startedAt: streamStartedAt)
        Perf.mark("发送-已插入气泡")

        let conversationID = conversations[index].id
        let assistantID = assistant.id
        let buffer = streamBuffer

        // 关键：网络读取必须真在后台。
        //
        // 之前「点发送先转几秒彩球」的根因就是这里：工程模板把
        // `SWIFT_DEFAULT_ACTOR_ISOLATION` 设成了 `MainActor`，于是所有没标注的
        // async 函数（建会话、领 PoW、求解、SSE 逐行解析）都隐式跑在主线程上，
        // 连 `Task.detached` 里调到它们也会被拉回主线程。
        // 现在默认隔离改成 nonisolated，再加上这一层 detached + 批量回主线程，
        // 主线程只负责把攒好的文本贴到界面上。
        streamTask = Task.detached(priority: .userInitiated) { [weak self] in
            var failure: Error?
            let startedAt = Date()
            Perf.stamp("stream task started", since: startedAt)
            var loggedFirstToken = false
            var pending = ""
            var lastPush = Date.distantPast
            var deltaCount = 0

            do {
                for try await delta in client.stream(request) {
                    if Task.isCancelled { break }
                    if !loggedFirstToken {
                        loggedFirstToken = true
                        Perf.stamp("first token", since: startedAt)
                    }
                    deltaCount += 1
                    pending += delta

                    // 每 80ms 或攒够 400 字才回主线程一次：既逐字显示，又不淹没主线程。
                    let now = Date()
                    if now.timeIntervalSince(lastPush) >= 0.08 || pending.count >= 400 {
                        let chunk = pending
                        pending = ""
                        lastPush = now
                        await buffer.push(chunk)
                    }
                }
            } catch {
                failure = error
            }

            if !pending.isEmpty {
                let chunk = pending
                pending = ""
                await buffer.push(chunk)
            }
            Perf.stamp("stream finished (\(deltaCount) deltas)", since: startedAt)

            await self?.finishStreaming(conversationID: conversationID, messageID: assistantID, failure: failure)
        }
    }

    private func finishStreaming(conversationID: UUID, messageID: UUID, failure: Error?) {
        defer {
            streamingMessageID = nil
            isStreaming = false
            streamTask = nil
            stallWatchdog?.cancel()
            stallWatchdog = nil
            endActivity()
            scheduleSave()
        }

        let streamed = streamBuffer.finish()
        let collectedSources = streamBuffer.sources

        guard let index = conversations.firstIndex(where: { $0.id == conversationID }),
              let messageIndex = conversations[index].messages.firstIndex(where: { $0.id == messageID }) else { return }

        // 看门狗可能已经先收尾并写下「[中断] …」；这种情况下不要把那段说明覆盖掉。
        let existing = conversations[index].messages[messageIndex].text
        if !existing.contains("[中断]") {
            conversations[index].messages[messageIndex].text = streamed
        }
        conversations[index].messages[messageIndex].sources = collectedSources.isEmpty ? nil : collectedSources
        conversations[index].messages[messageIndex].thinking = streamBuffer.thinking.isEmpty ? nil : streamBuffer.thinking
        conversations[index].updatedAt = Date()

        if let failure, !(failure is CancellationError) {
            let description = (failure as? LocalizedError)?.errorDescription ?? failure.localizedDescription
            lastError = description
            let current = conversations[index].messages[messageIndex].text
            // 看门狗已经写过「[中断] …」时，取消动作会让 URLSession 再抛一个
            // URLError.cancelled，这里不能再叠一条说明。
            let alreadyNoted = current.contains("[中断]")
            let isCancellation = (failure as? URLError)?.code == .cancelled
            if current.isEmpty {
                conversations[index].messages[messageIndex].text = description
                conversations[index].messages[messageIndex].isError = true
            } else if !alreadyNoted && !isCancellation {
                conversations[index].messages[messageIndex].text = current + "\n\n[中断] " + description
            }
        }

        if conversations[index].messages[messageIndex].text.isEmpty {
            conversations[index].messages.remove(at: messageIndex)
        }
    }

    // MARK: - 持久化

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        guard let decoded = try? JSONDecoder().decode([Conversation].self, from: data) else { return }
        var migrated = decoded
        var touched = false

        // 升级前的存档没有模式快照：补成「首次升级时的当前模式」，之后就固定住了，
        // 不会随设置来回变（否则老对话每次切服务商都换模型）。
        if migrated.contains(where: { $0.provider == nil }) {
            for index in migrated.indices where migrated[index].provider == nil {
                migrated[index].provider = settings.kind
                migrated[index].model = settings.model
            }
            touched = true
        }

        // 旧版本把思考以 `> 思考：` 引用块混在正文里，会污染消息本体；
        // 迁移成独立的 thinking 字段（UI 渲染成可折叠的思考区）。
        for ci in migrated.indices {
            for mi in migrated[ci].messages.indices where migrated[ci].messages[mi].thinking == nil {
                if let split = Self.splitLegacyThinking(migrated[ci].messages[mi].text) {
                    migrated[ci].messages[mi].text = split.body
                    migrated[ci].messages[mi].thinking = split.thinking
                    touched = true
                }
            }
        }

        if touched {
            conversations = migrated
            scheduleSave()
        } else {
            conversations = decoded
        }
    }

    /// 旧版本把思考以 `> 思考：` 引用块混进正文；统一交给 MarkdownSanitizer 拆。
    /// 单独留一层转发，方便 load() 与 UI 兜底共用同一套规则。
    static func splitLegacyThinking(_ text: String) -> (body: String, thinking: String)? {
        MarkdownSanitizer.splitLegacyThinking(text)
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            self?.saveNow()
        }
    }

    private func saveNow() {
        let snapshot = conversations
        let url = fileURL
        Task.detached(priority: .utility) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? encoder.encode(snapshot) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }
}


/// 流式增量容器：按 80ms 合并后整体替换 `text`，只让订阅它的那条气泡刷新。
///
/// 正文流里内联着两类不可见标记（不带换行，不会切断正文）：
/// - 搜索来源片段 `REF + JSON`：剥离成结构化 `sources`；
/// - 思考开/关标记：把思考文本分离到 `thinking`，正文彻底不含思考。
/// 流式合批可能在任意字节处切断标记，所以未闭合的片段先留在 `carry` 里，
/// 下一块再拼；只有完整片段才被剥离解析，半截元数据永远不会漏进正文。
@MainActor
final class StreamingBuffer: ObservableObject {

    @Published private(set) var text = ""
    @Published private(set) var sources: [SearchSource] = []
    @Published private(set) var thinking = ""

    /// 思考文本当前是否在到达中（用于「正在深度思考…」的提示）。
    @Published private(set) var thinkingActive = false

    private var carry = ""
    private var inThinking = false

    func reset() {
        text = ""
        sources = []
        thinking = ""
        thinkingActive = false
        carry = ""
        inThinking = false
    }

    /// 便于气泡侧判断是否要渲染思考区。
    var hasThinking: Bool { !thinking.isEmpty }

    func push(_ chunk: String) {
        var remaining = carry + chunk
        carry = ""
        var output = ""

        scan: while true {
            // 找最早的标记起始（所有标记都以记录分隔符开头）。
            guard let start = remaining.range(of: StreamMarkers.escape) else {
                if inThinking { thinking += remaining } else { output += remaining }
                break
            }
            let head = String(remaining[remaining.startIndex..<start.lowerBound])
            if inThinking { thinking += head } else { output += head }

            // 依次尝试匹配三种完整标记。
            let rest = String(remaining[start.lowerBound...])
            if rest.hasPrefix(SearchReferences.marker) {
                let body = rest.dropFirst(SearchReferences.marker.count)
                guard let end = body.range(of: SearchReferences.terminator) else {
                    carry = rest   // 片段没收完：整段暂存，下个 chunk 再拼。
                    break
                }
                appendSource(json: String(body[body.startIndex..<end.lowerBound]))
                remaining = String(body[end.upperBound...])
                continue
            }
            if rest.hasPrefix(StreamMarkers.thinkOn) {
                inThinking = true
                thinkingActive = true
                remaining = String(rest.dropFirst(StreamMarkers.thinkOn.count))
                continue
            }
            if rest.hasPrefix(StreamMarkers.thinkOff) {
                inThinking = false
                thinkingActive = false
                remaining = String(rest.dropFirst(StreamMarkers.thinkOff.count))
                continue
            }

            // 有分隔符但还看不出是哪个标记：可能是被切断的半截标记，
            // 等下个 chunk 拼齐再说；普通正文里不该出现这个控制符。
            carry = rest
            break
        }

        if !output.isEmpty { text += output }
    }

    /// 收尾：把余量并入并返回完整文本。
    func finish() -> String {
        if !carry.isEmpty {
            // 极端情况：流中断导致片段一直没闭合。含控制符的按元数据丢弃，
            // 不显示乱码；不含的（几乎不可能出现）并回正文。
            if !carry.contains(StreamMarkers.escape) {
                text += carry
            }
            carry = ""
        }
        thinkingActive = false
        return text
    }

    private func appendSource(json: String) {
        guard let source = SearchReferences.decode(json: json),
              !sources.contains(where: { $0.url == source.url }) else { return }
        sources.append(source)
        sources.sort { $0.index < $1.index }
    }
}
