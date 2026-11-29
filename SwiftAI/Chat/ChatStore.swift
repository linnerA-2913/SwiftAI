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
    @Published var searchText: String = "" {
        didSet { if searchText != oldValue { scheduleSearchFilter() } }
    }

    /// 实际用于过滤的关键词（比输入框滞后约 140ms）。
    ///
    /// 每敲一个字就重扫所有会话的全部消息，长回答一多就是肉眼可见的卡顿；
    /// 停顿一下再算，输入的手感立刻回来。
    @Published private(set) var activeSearchText: String = ""

    /// 每条会话各自一条流（可以并行：在 B 发消息不会打断 A 的后台生成）。
    @Published private(set) var sessions: [UUID: StreamSession] = [:]
    @Published var lastError: String?

    /// 当前选中会话正在生成的消息 id（没有就是 nil）。
    var streamingMessageID: UUID? {
        guard let id = selectedID else { return nil }
        return sessions[id]?.messageID
    }

    /// 当前选中会话是否正在生成（输入框据此切换发送/停止）。
    var isStreamingSelected: Bool { streamingMessageID != nil }

    /// 是否还有任何会话在生成。
    var isStreaming: Bool { !sessions.isEmpty }

    func session(for conversationID: UUID) -> StreamSession? { sessions[conversationID] }

    private let settings = ProviderSettingsStore.shared
    private var saveTask: Task<Void, Never>?
    /// App Nap 豁免的引用计数：并行多条流时不能谁先结束就把断言放掉。
    private var activityCount = 0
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

    private var searchTask: Task<Void, Never>?

    private func scheduleSearchFilter() {
        searchTask?.cancel()
        let text = searchText
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled else { return }
            guard let self, self.activeSearchText != text else { return }
            self.activeSearchText = text
        }
    }

    /// 某条对话绑定的模式（兼容没有快照的老存档）。
    private func binding(for index: Int) -> (provider: ProviderKind, model: String) {
        let conversation = conversations[index]
        return (conversation.provider ?? settings.kind, conversation.model ?? settings.model)
    }

    /// 侧边栏展示用：按搜索词过滤，再按时间分组。
    var groups: [ConversationGroup] {
        let keyword = activeSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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

    /// 侧栏开关：指定「下一轮」走哪个通道。
    ///
    /// 会话的模式本来是创建时快照下来的，所以只改设置里的 `kind` 对已有会话无效。
    /// 这里连选中会话的快照一起改：下一轮发出去就走新通道（正在跑的流不受影响，
    /// 它的请求在发送时就已经构造好了）。
    /// 侧栏开关：切到某个通道 = **用该通道开一条新对话**。
    ///
    /// 复用已有的空白会话（`newConversation()` 的逻辑），所以连点几次不会在侧栏
    /// 堆出一串空的「新对话」；当前会话已经有内容时才会真的新建一条。
    /// 正在生成的那条流不受影响：每条会话各有自己的 `StreamSession`。
    @discardableResult
    func startConversation(with provider: ProviderKind) -> UUID {
        if settings.kind != provider {
            // didSet 会持久化并重新读取该通道的 model / 凭据。
            settings.kind = provider
        }
        Perf.log("[provider] 新对话使用 \(provider.rawValue)（model=\(settings.model)）")
        return newConversation()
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
        // 这条会话如果还在生成，先停掉它（否则网络任务会继续跑、缓冲区悬空）。
        if sessions[id] != nil {
            stopStreaming(conversationID: id, reason: nil)
        }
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

        // 这里**不**停止其它会话的生成：每条会话各有自己的流，互不影响。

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
        stopStreaming(conversationID: selectedID, reason: nil)
    }

    /// 停止指定会话（默认当前会话）的生成。
    ///
    /// 每条会话各有自己的 buffer，所以停止一条不会影响其它会话正在跑的流。
    /// 同步写盘：只在退出流程里用。
    ///
    /// 平时的保存是 `Task.detached` 的，进程一退就没了；退出时要把最后的状态真正写到磁盘，
    /// 否则重开应用会丢掉刚刚那半截回答（甚至整条新会话）。
    func saveImmediately() {
        let snapshot = conversations
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    /// 停掉所有正在生成的会话（退出前用：把已收到的内容落盘，再让进程结束）。
    func stopAllStreaming(reason: String?) {
        for id in Array(sessions.keys) {
            stopStreaming(conversationID: id, reason: reason)
        }
    }

    func stopStreaming(conversationID: UUID?, reason: String?) {
        guard let id = conversationID ?? selectedID, let session = sessions[id] else { return }

        session.task?.cancel()
        session.watchdog?.cancel()
        let streamed = session.buffer.finish()

        if let index = conversations.firstIndex(where: { $0.id == id }),
           let messageIndex = conversations[index].messages.firstIndex(where: { $0.id == session.messageID }) {
            let current = conversations[index].messages[messageIndex].text
            if current.isEmpty {
                conversations[index].messages[messageIndex].text = streamed
            }
            if !session.buffer.sources.isEmpty {
                conversations[index].messages[messageIndex].sources = session.buffer.sources
            }
            if !session.buffer.thinking.isEmpty {
                conversations[index].messages[messageIndex].thinking = session.buffer.thinking
            }
            if let reason {
                let text = conversations[index].messages[messageIndex].text
                if text.isEmpty {
                    conversations[index].messages[messageIndex].text = reason
                    conversations[index].messages[messageIndex].isError = true
                } else {
                    // 不再往正文里拼「[中断] …」：单独存，界面渲染成错误卡片。
                    conversations[index].messages[messageIndex].errorNote = reason
                }
                lastError = reason
            }
            if conversations[index].messages[messageIndex].text
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                conversations[index].messages.remove(at: messageIndex)
            }
        }

        StreamLog.note("stop conv=\(id.uuidString.prefix(8)) reason=\(reason ?? "user")"
            + " chars=\(session.buffer.text.count) frames=\(session.heartbeat.frameCount)")
        sessions[id] = nil
        endActivity()
        scheduleSave()
    }

    /// 看门狗：`StreamHeartbeat` 是「每收到一个 SSE 帧就打一次点」，
    /// 所以它衡量的是「服务端还有没有任何反应」，而不是「有没有正文」。
    /// 每条流各有一个心跳，互不干扰（并行时不能用全局心跳，否则一条活着就把另一条的死活盖住了）。
    private func startStallWatchdog(session: StreamSession, startedAt: Date) {
        session.watchdog?.cancel()
        session.watchdog = Task { [weak self, weak session] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let session, self.sessions[session.conversationID] === session else { return }
                let idle = session.heartbeat.idleSeconds(since: startedAt)
                guard idle >= Self.streamSilenceTimeout else { continue }
                Perf.log(String(format: "[stall] 静默 %.0fs（已收 %d 帧），判定卡死并收尾",
                                idle, session.heartbeat.frameCount))
                self.stopStreaming(
                    conversationID: session.conversationID,
                    reason: "服务端 \(Int(idle)) 秒没有任何响应，已自动停止（已收到的内容保留）"
                )
                return
            }
        }
    }

    private func beginActivity() {
        activityCount += 1
        guard activityCount == 1, activityToken == nil else { return }
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled, .suddenTerminationDisabled],
            reason: "正在生成回答"
        )
    }

    private func endActivity() {
        activityCount = max(0, activityCount - 1)
        guard activityCount == 0, let activityToken else { return }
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

        let conversationID = conversations[index].id
        let assistantID = assistant.id
        let session = StreamSession(conversationID: conversationID, messageID: assistantID)
        let token = session.token
        // 心跳跟着这条流走：并行时各算各的。
        request.heartbeat = session.heartbeat

        sessions[conversationID] = session
        lastError = nil
        beginActivity()
        // 先起看门狗再发请求：万一请求阶段就挂住（建会话 / 拿 PoW / 桥接没响应），
        // 同样会被收尾，不会出现「点了发送什么都没发生」。
        let streamStartedAt = Date()
        StreamLog.note("start conv=\(conversationID.uuidString.prefix(8))"
            + " provider=\(bound.provider.rawValue) model=\(bound.model)"
            + " search=\(request.search) thinking=\(request.thinking)")
        startStallWatchdog(session: session, startedAt: streamStartedAt)
        Perf.mark("发送-已插入气泡")

        // 关键：网络读取必须真在后台。
        //
        // 之前「点发送先转几秒彩球」的根因就是这里：工程模板把
        // `SWIFT_DEFAULT_ACTOR_ISOLATION` 设成了 `MainActor`，于是所有没标注的
        // async 函数（建会话、领 PoW、求解、SSE 逐行解析）都隐式跑在主线程上，
        // 连 `Task.detached` 里调到它们也会被拉回主线程。
        // 现在默认隔离改成 nonisolated，再加上这一层 detached + 批量回主线程，
        // 主线程只负责把攒好的文本贴到界面上。
        session.task = Task.detached(priority: .userInitiated) { [weak self, weak session] in
            guard let session else { return }
            let buffer = session.buffer
            var failure: Error?
            let startedAt = Date()
            Perf.stamp("stream task started", since: startedAt)
            var loggedFirstToken = false
            var pending = ""
            var lastPush = Date.distantPast
            var deltaCount = 0
            /// 已经推给 UI 的字符数：用来给推送频率分档（不必每帧读主线程上的 buffer）。
            var pushedChars = 0

            do {
                for try await delta in client.stream(request) {
                    if Task.isCancelled { break }
                    if !loggedFirstToken {
                        loggedFirstToken = true
                        Perf.stamp("first token", since: startedAt)
                    }
                    deltaCount += 1
                    pending += delta
                    session.heartbeat.touch()

                    // 回主线程的节奏跟着文本体量自适应：
                    // - 短回答：16ms（≈60fps），文字连续流出；
                    // - 8KB 以上：33ms（≈30fps）；
                    // - 32KB 以上：50ms（≈20fps）。
                    //
                    // 每次推送都要重新切块 + 重排最后一段，成本随文本长度线性上升；
                    // 长回答仍按 60fps 推就是纯浪费（人眼也分辨不出），降频后同样顺滑，
                    // 主线程占用能降一半以上。
                    let cadence: TimeInterval = pushedChars > 32_000 ? 0.05
                        : (pushedChars > 8_000 ? 0.033 : 0.016)
                    let now = Date()
                    if now.timeIntervalSince(lastPush) >= cadence || pending.count >= 160 {
                        let chunk = pending
                        pending = ""
                        lastPush = now
                        pushedChars += chunk.count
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

            await self?.finishStreaming(
                conversationID: conversationID,
                messageID: assistantID,
                failure: failure,
                token: token
            )
        }
    }

    private func finishStreaming(conversationID: UUID, messageID: UUID, failure: Error?, token: UUID) {
        // 迟到的收尾回调（这条流已被停掉、甚至又开了新流）：直接丢弃，绝不碰当前缓冲。
        guard let session = sessions[conversationID], session.token == token else {
            Perf.log("[stream] 丢弃过期的收尾回调 conv=\(conversationID.uuidString.prefix(8))")
            return
        }
        StreamLog.note("end conv=\(conversationID.uuidString.prefix(8)) chars=\(session.buffer.text.count)"
            + " frames=\(session.heartbeat.frameCount)"
            + " failure=\(failure.map { "\($0)" } ?? "none")")
        defer {
            sessions[conversationID] = nil
            session.watchdog?.cancel()
            endActivity()
            scheduleSave()
        }

        let streamed = session.buffer.finish()
        let collectedSources = session.buffer.sources

        guard let index = conversations.firstIndex(where: { $0.id == conversationID }),
              let messageIndex = conversations[index].messages.firstIndex(where: { $0.id == messageID }) else { return }

        // 看门狗可能已经先收尾并写下「[中断] …」；这种情况下不要把那段说明覆盖掉。
        // 看门狗可能已经先收尾并写下了 errorNote；那种情况下不要把正文覆盖掉。
        if conversations[index].messages[messageIndex].errorNote == nil {
            conversations[index].messages[messageIndex].text = streamed
        }
        conversations[index].messages[messageIndex].sources = collectedSources.isEmpty ? nil : collectedSources
        conversations[index].messages[messageIndex].thinking = session.buffer.thinking.isEmpty ? nil : session.buffer.thinking
        conversations[index].updatedAt = Date()

        if let failure, !(failure is CancellationError) {
            let description = (failure as? LocalizedError)?.errorDescription ?? failure.localizedDescription
            lastError = description
            let current = conversations[index].messages[messageIndex].text
            // 看门狗已经写过「[中断] …」时，取消动作会让 URLSession 再抛一个
            // URLError.cancelled，这里不能再叠一条说明。
            let alreadyNoted = conversations[index].messages[messageIndex].errorNote != nil
            let isCancellation = (failure as? URLError)?.code == .cancelled
            if current.isEmpty {
                conversations[index].messages[messageIndex].text = description
                conversations[index].messages[messageIndex].isError = true
            } else if !alreadyNoted && !isCancellation {
                conversations[index].messages[messageIndex].errorNote = description
            }
        }

        // 只有空白（含纯换行）的回复不该留下一个空气泡。
        if conversations[index].messages[messageIndex].text
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            conversations[index].messages.remove(at: messageIndex)
        }
    }

    // MARK: - 持久化

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        guard let decoded = try? JSONDecoder().decode([Conversation].self, from: data) else {
            // 存档解析失败：先改名留档再继续。
            // 否则接下来的 scheduleSave 会直接把它覆盖掉，历史记录就彻底没了。
            let stamp = Int(Date().timeIntervalSince1970)
            let backup = fileURL.deletingLastPathComponent()
                .appendingPathComponent("conversations.corrupt-\(stamp).json")
            try? FileManager.default.moveItem(at: fileURL, to: backup)
            Perf.log("[store] 存档解析失败，已备份为 \(backup.lastPathComponent)")
            return
        }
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

        // 旧版本把「[中断] …」直接拼在正文末尾（红色文字、没有容器）。
        // 拆到独立的 `errorNote`，界面就能把它渲染成错误卡片。
        for ci in migrated.indices {
            for mi in migrated[ci].messages.indices
            where migrated[ci].messages[mi].text.contains("\n\n[中断] ") {
                let parts = migrated[ci].messages[mi].text.components(separatedBy: "\n\n[中断] ")
                migrated[ci].messages[mi].text = parts[0]
                migrated[ci].messages[mi].errorNote = parts.dropFirst().joined(separator: "；")
                touched = true
            }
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
    /// 思考文本的待发布缓冲。
    ///
    /// 思考输出比正文密得多（每秒几十个 chunk），逐帧推送会让思考组件反复重排。
    /// 这里最多每 200ms 发布一次——人眼读思考文字根本分辨不出 12Hz 和 5Hz，
    /// 但主线程的开销差了一倍多。
    private var thinkingPending = ""
    private var lastThinkingFlush = Date.distantPast

    func reset() {
        text = ""
        sources = []
        thinking = ""
        thinkingPending = ""
        thinkingActive = false
        carry = ""
        inThinking = false
        lastThinkingFlush = .distantPast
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
                if inThinking { thinkingPending += remaining } else { output += remaining }
                break
            }
            let head = String(remaining[remaining.startIndex..<start.lowerBound])
            if inThinking { thinkingPending += head } else { output += head }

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

        flushThinking(force: false)
        if !output.isEmpty { text += output }
    }

    /// 把待发布的思考文本按节流推到 UI；`force` 用于流结束。
    ///
    /// 第一段思考无条件立刻发布（否则「正在思考」会多停留 200ms），
    /// 之后最多 5 次/秒。
    private func flushThinking(force: Bool) {
        guard thinkingPending != thinking else { return }
        if !force, !thinking.isEmpty {
            let now = Date()
            guard now.timeIntervalSince(lastThinkingFlush) >= 0.2 else { return }
            lastThinkingFlush = now
        } else {
            lastThinkingFlush = Date()
        }
        thinking = thinkingPending
    }

    /// 收尾：把余量并入并返回完整文本。
    func finish() -> String {
        flushThinking(force: true)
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

/// 一条会话的流式上下文：缓冲、心跳、任务、看门狗都跟着会话走，
/// 这样多条会话可以同时生成，互不干扰。
@MainActor
final class StreamSession {

    let conversationID: UUID
    let messageID: UUID
    let buffer = StreamingBuffer()
    let heartbeat = StreamHeartbeat()

    /// 这条流的唯一标识：用来丢掉「上一代同会话流」迟到的收尾回调。
    let token = UUID()

    var task: Task<Void, Never>?
    var watchdog: Task<Void, Never>?

    init(conversationID: UUID, messageID: UUID) {
        self.conversationID = conversationID
        self.messageID = messageID
    }
}
