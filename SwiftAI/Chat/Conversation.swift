import Foundation

/// 消息角色。
enum ChatRole: String, Codable, Sendable {
    case user
    case assistant
    case system
}

/// 一条消息。
struct ChatMessage: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var role: ChatRole
    var text: String
    var createdAt: Date = Date()
    /// 请求失败时把错误原文作为一条 assistant 消息展示，方便排错。
    var isError: Bool = false
    /// 回答中途被中断（看门狗 / 网络错误 / 用户停止）时的说明。
    /// 单独存一个字段，界面上才能把它渲染成容器卡片，而不是拼在正文里的红字。
    var errorNote: String?
    /// 这条用户消息带了哪些附件（只用于显示文件名）。
    var attachmentNames: [String]?
    /// 附件正文：不显示，只在发请求时拼进提示词。
    var attachmentContext: String?
    /// 这条回答引用过的网页来源（联网搜索时由流里的搜索碎片收集而来）。
    /// 可选以兼容升级前的存档；正文里只留角标，来源单独存，复制文本不会带控制字符。
    var sources: [SearchSource]?
    /// 深度思考的过程文本：单独存，不混进 `text`（旧版本曾以引用块混在正文里，
    /// 加载存档时会迁移到这个字段）。
    var thinking: String?
}

/// 一次会话。
struct Conversation: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var title: String
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var messages: [ChatMessage] = []

    /// 这条会话绑定的服务商 + 模型（创建时快照）。
    /// 设置里换服务商/模型只对之后新建的对话生效，已有会话永远用这里的值。
    /// 可选是为了兼容升级前的存档：nil 在首次加载时补成当时的当前模式。
    var provider: ProviderKind?
    var model: String?

    /// 会话是否还是空白（用于侧栏分组和"新对话"复用）。
    var isEmpty: Bool { messages.isEmpty }

    /// 用第一条用户消息生成标题。
    static func makeTitle(from text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = trimmed.split(separator: "\n").first.map(String.init) ?? trimmed
        return firstLine.count > 18 ? String(firstLine.prefix(18)) + "…" : firstLine
    }
}
