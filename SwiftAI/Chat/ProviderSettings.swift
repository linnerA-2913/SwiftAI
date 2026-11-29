import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// 支持的服务商。
enum ProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    /// 通用 OpenAI 兼容接口：官方 DeepSeek、阿里云 DashScope（千问）、本地 free-api 桥接、Ollama 都走这里。
    case openAICompatible
    /// 直连 chat.deepseek.com 网页版（实验性，需要浏览器里的 userToken）。
    case deepseekWeb
    /// 直连 chat.qwen.ai 网页版（实验性，需要浏览器里的 tongyi_sso_ticket）。
    case qwenWeb
    /// 完全离线的演示服务商，用来在没有凭据时验证界面与流式流程。
    case mock

    var id: String { rawValue }

    /// 对话副标题用的模式名：DeepSeek Web / Qwen Web / API。
    var modeLabel: String {
        switch self {
        case .deepseekWeb: "DeepSeek Web"
        case .qwenWeb: "Qwen Web"
        case .openAICompatible: "API"
        case .mock: "离线演示"
        }
    }

    var displayName: String {
        switch self {
        case .openAICompatible: "OpenAI API"
        case .deepseekWeb: "DeepSeek Web"
        case .qwenWeb: "Qwen Web"
        case .mock: "Offline"
        }
    }

    var subtitle: String {
        switch self {
        case .openAICompatible: "使用 API Key 或本地桥接"
        case .deepseekWeb: "登录 Deepseek 账号以开始免费对话（相对稳定，可用性高）"
        case .qwenWeb: "登录 Qwen 账号以开始免费对话（由于阿里风控，Qwen Web 服务极不稳定）"
        case .mock: "离线模式"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .openAICompatible: "https://api.deepseek.com/v1"
        case .deepseekWeb: "https://chat.deepseek.com"
        case .qwenWeb: "https://chat.qwen.ai"
        case .mock: ""
        }
    }

    var defaultModel: String {
        switch self {
        case .openAICompatible: "deepseek-chat"
        case .deepseekWeb: "deepseek"
        case .qwenWeb: "qwen3-max"
        case .mock: "demo"
        }
    }

    var usesBaseURL: Bool {
        switch self {
        case .mock: false
        default: true
        }
    }

    var usesModel: Bool {
        switch self {
        case .mock: false
        default: true
        }
    }

    /// 附件选择器允许的格式。
    ///
    /// 文本类 / PDF 一律本地抽成文字；图片则看通道：
    /// - OpenAI 兼容（视觉模型）：直接把图片本体发过去；
    /// - 网页版（DeepSeek / 千问）：没法上传文件，改用系统 Vision 本地 OCR，把图里的文字发过去。
    var allowedAttachmentTypes: [UTType] {
        var types: [UTType] = [.plainText, .sourceCode, .json, .commaSeparatedText, .yaml]
        switch self {
        case .mock:
            types.append(.image)
        case .openAICompatible, .deepseekWeb, .qwenWeb:
            types.append(.pdf)
            types.append(.image)
        }
        return types
    }

    /// 这条通道能不能直接吃图片本体（而不是本地 OCR 后的文字）。
    var acceptsNativeImages: Bool {
        self == .openAICompatible
    }

    /// 副标题里跟在模型后面的通道说明（官方接口留空，避免重复）。
    var channelLabel: String {
        switch self {
        case .openAICompatible: ""
        case .deepseekWeb: "网页版"
        case .qwenWeb: "网页版"
        case .mock: "离线演示"
        }
    }

    var tokenLabel: String {
        switch self {
        case .openAICompatible: "API Key"
        case .deepseekWeb: "userToken"
        case .qwenWeb: "tongyi_sso_ticket"
        case .mock: "无需凭据"
        }
    }

    /// 获取 token 的操作提示，直接显示在设置面板里。
    var tokenHelp: String? {
        switch self {
        case .openAICompatible:
            """
            在服务商控制台创建 API Key（DeepSeek 开放平台 / 阿里云百炼），或以任意值填入本地桥接服务。
            需要带版本号的 Base URL，例如 https://api.deepseek.com/v1。
            """
        case .deepseekWeb:
            """
            基于网页登录态的路径不属于官方路径，可能随时失效，由此带来的风控或其它风险请用户自行承担。
            """
        case .qwenWeb:
            """
            基于网页端登录的千问同样支持同一会话的上下文，可自动续聊。
            
            基于网页登录态的路径不属于官方路径，可能随时失效，由此带来的风控或其它风险请用户自行承担。
            """
        case .mock:
            nil
        }
    }
}

/// 每个服务商各自记住的配置（凭据单独放 Keychain）。
struct ProviderConfig: Codable, Equatable {
    var baseURL: String
    var model: String
}

/// 服务商配置 + 凭据的读写入口。
@MainActor
final class ProviderSettingsStore: ObservableObject {

    static let shared = ProviderSettingsStore()

    private let defaults = UserDefaults.standard
    private let configsKey = "provider.configs"
    private let selectedKey = "provider.selected"

    @Published var kind: ProviderKind {
        didSet {
            defaults.set(kind.rawValue, forKey: selectedKey)
            reloadFields()
        }
    }

    /// 当前服务商对应的 Base URL。
    @Published var baseURL: String = ""
    /// 当前服务商对应的模型名。
    @Published var model: String = ""
    /// 当前服务商对应的凭据（持久化在 Keychain）。
    @Published var token: String = ""
    /// 网页版服务商可选的 Cookie 串（同样存 Keychain）。
    @Published var cookies: String = ""
    /// 从网页真实请求里抓到的额外请求头（例如 x-signature）。
    @Published var extraHeaders: [String: String] = [:]
    /// DeepSeek 网页版：深度思考。
    @Published var thinking: Bool = false {
        didSet { defaults.set(thinking, forKey: "provider.thinking") }
    }
    /// DeepSeek 网页版：智能搜索。
    @Published var search: Bool = false {
        didSet { defaults.set(search, forKey: "provider.search") }
    }

    /// 诊断用：`SWIFTAI_MODEL` 可在不动设置的前提下临时换模型名（比如测视觉模型）。
    private var modelOverride: String?

    private var configs: [String: ProviderConfig]

    private init() {
        LegacyMigration.migratePreferences()

        let raw = defaults.string(forKey: selectedKey) ?? ""
        // 诊断用：`SWIFTAI_PROVIDER=mock` 可在不改动用户设置的前提下临时切换服务商。
        if let override = Diag.value("SWIFTAI_PROVIDER"),
           let parsed = ProviderKind(rawValue: override) {
            kind = parsed
        } else {
            kind = ProviderKind(rawValue: raw) ?? .openAICompatible
        }

        if let data = defaults.data(forKey: configsKey),
           let decoded = try? JSONDecoder().decode([String: ProviderConfig].self, from: data) {
            configs = decoded
        } else {
            configs = [:]
        }

        thinking = defaults.bool(forKey: "provider.thinking")
        search = defaults.bool(forKey: "provider.search")
        reloadFields()
    }

    /// 当前模型是否看图：原生通道 + 模型名像视觉模型。
    ///
    /// 模型名没法枚举全，这里用常见命名规则兜一层；真正能不能看图由服务端判定，
    /// 猜错时也只是多送了 OCR 文本、不会报错。
    var supportsVision: Bool { supportsVision(provider: kind, model: model) }

    /// 按指定模式判断能否看图（一段对话的模型是固定的，不能拿当前设置去判断）。
    func supportsVision(provider: ProviderKind, model: String) -> Bool {
        guard provider.acceptsNativeImages else { return false }
        let name = model.lowercased()
        let markers = ["vl", "vision", "4o", "omni", "gemini", "claude", "llava",
                       "internvl", "pixtral", "minicpm-v", "glm-4v", "qvq", "vision-preview"]
        return markers.contains { name.contains($0) }
    }

    /// 页面副标题：只标模式（DeepSeek Web / Qwen Web / API），不写模型名。
    var subtitle: String { kind.modeLabel }

    /// 选中对话的模式标签（对话自带快照，切换设置不影响它）。
    func modeLabel(for conversation: Conversation?) -> String {
        (conversation?.provider ?? kind).modeLabel
    }

    /// 当前服务商是否已经可以发请求。
    var isConfigured: Bool { isConfigured(for: kind) }

    /// 「这条通道有没有配好凭据」的缓存。
    ///
    /// `isConfigured(for:)` 对非当前通道要读钥匙串（Security 框架调用，毫秒级、还跨进程），
    /// 而它在 `ProviderSwitch` 与输入区的 body 里被反复求值——开关每渲染一次就查两次钥匙串。
    /// 缓存后只在凭据真的变化时作废（见 `invalidateConfiguredCache()`）。
    private var configuredCache: [ProviderKind: Bool] = [:]

    /// 凭据变化后调用：登录、抓包接管、保存设置、切换 iCloud 同步都会改钥匙串。
    func invalidateConfiguredCache() {
        configuredCache.removeAll()
    }

    /// 指定模式是否已经配好凭据（对话绑定的模式可能不是当前设置里的那个）。
    func isConfigured(for provider: ProviderKind) -> Bool {
        if provider == kind { return configuredCurrent }
        if let hit = configuredCache[provider] { return hit }
        let value = computeConfigured(for: provider)
        configuredCache[provider] = value
        return value
    }

    private func computeConfigured(for provider: ProviderKind) -> Bool {
        switch provider {
        case .mock:
            return true
        case .deepseekWeb, .qwenWeb:
            return !(Keychain.get("provider.\(provider.rawValue)") ?? "").isEmpty
        case .openAICompatible:
            let token = Keychain.get("provider.\(provider.rawValue)") ?? ""
            let url = configs[provider.rawValue]?.baseURL ?? provider.defaultBaseURL
            let name = configs[provider.rawValue]?.model ?? provider.defaultModel
            return !token.isEmpty && !url.isEmpty && !name.isEmpty
        }
    }

    private var configuredCurrent: Bool {
        switch kind {
        case .mock:
            return true
        case .openAICompatible:
            return !token.isEmpty && !baseURL.isEmpty && !model.isEmpty
        case .deepseekWeb, .qwenWeb:
            return !token.isEmpty
        }
    }

    /// 从存储里重新读取当前服务商的三个字段。
    private func reloadFields() {
        let stored = configs[kind.rawValue]
        // 诊断用：`SWIFTAI_BASE_URL` 可临时把请求指到别处（例如故意指到打不通的地址）。
        baseURL = Diag.value("SWIFTAI_BASE_URL") ?? stored?.baseURL ?? kind.defaultBaseURL
        if let override = Diag.value("SWIFTAI_MODEL") { modelOverride = override }
        model = modelOverride ?? stored?.model ?? kind.defaultModel
        token = Keychain.get("provider.\(kind.rawValue)") ?? ""
        cookies = Keychain.get("cookies.\(kind.rawValue)") ?? ""
        extraHeaders = WebCaptureStore.load(for: kind)?.extraHeaders ?? [:]
    }

    /// 把界面上编辑过的值写回存储。
    func persist() {
        configs[kind.rawValue] = ProviderConfig(baseURL: baseURL, model: model)
        if let data = try? JSONEncoder().encode(configs) {
            defaults.set(data, forKey: configsKey)
        }
        if token.isEmpty {
            Keychain.delete("provider.\(kind.rawValue)")
        } else {
            Keychain.set(token, for: "provider.\(kind.rawValue)")
        }
        invalidateConfiguredCache()
        if cookies.isEmpty {
            Keychain.delete("cookies.\(kind.rawValue)")
        } else {
            Keychain.set(cookies, for: "cookies.\(kind.rawValue)")
        }
    }

    /// 当前设置对应的请求参数（设置面板的「测试连接」用）。
    func makeRequest(messages: [ChatMessage]) -> ChatRequest {
        makeRequest(messages: messages, provider: kind, model: model)
    }

    /// 按某条对话绑定的模式构建请求。
    /// 凭据、抓包模板都按该服务商分别读取——当前设置切到别的模式也不影响老对话。
    func makeRequest(
        messages: [ChatMessage],
        provider: ProviderKind,
        model: String
    ) -> ChatRequest {
        // 诊断覆盖：SWIFTAI_THINKING=0/1 用于对比深度思考对首字延迟的影响。
        let effectiveThinking = Diag.value("SWIFTAI_THINKING").map { $0 != "0" } ?? thinking
        // SWIFTAI_SEARCH=0/1：不点界面也能对照联网搜索开关的行为。
        let effectiveSearch = Diag.value("SWIFTAI_SEARCH").map { $0 != "0" } ?? search

        let resolvedBaseURL: String
        let resolvedToken: String
        let resolvedCookies: String
        let resolvedExtra: [String: String]
        if provider == kind {
            // 当前模式：用内存里的值（可能刚在设置里改过、还没落盘）。
            resolvedBaseURL = baseURL
            resolvedToken = token
            resolvedCookies = cookies
            resolvedExtra = extraHeaders
        } else {
            // 别的模式：从该模式自己的持久化配置里取。
            resolvedBaseURL = configs[provider.rawValue]?.baseURL ?? provider.defaultBaseURL
            resolvedToken = Keychain.get("provider.\(provider.rawValue)") ?? ""
            resolvedCookies = Keychain.get("cookies.\(provider.rawValue)") ?? ""
            resolvedExtra = WebCaptureStore.load(for: provider)?.extraHeaders ?? [:]
        }

        return ChatRequest(
            messages: messages,
            baseURL: resolvedBaseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            model: model.trimmingCharacters(in: .whitespacesAndNewlines),
            token: resolvedToken.trimmingCharacters(in: .whitespacesAndNewlines),
            cookies: resolvedCookies.trimmingCharacters(in: .whitespacesAndNewlines),
            thinking: effectiveThinking,
            search: effectiveSearch,
            sessionKey: "",
            extraHeaders: resolvedExtra,
            bodyTemplate: WebCaptureStore.load(for: provider)?.body
        )
    }

    /// 网页版 token 自动续期：把新凭据写回存储（空值不覆盖，防止误删登录态）。
    /// 续期可能发生在流式请求里（当前服务商之外），此时只写 Keychain。
    func renewWebCredentials(token: String, cookies: String, for target: ProviderKind) {
        guard target == .deepseekWeb || target == .qwenWeb else { return }
        if target == kind {
            if !token.isEmpty { self.token = token }
            if !cookies.isEmpty { self.cookies = cookies }
            persist()
        } else {
            if !token.isEmpty { Keychain.set(token, for: "provider.\(target.rawValue)") }
            if !cookies.isEmpty { Keychain.set(cookies, for: "cookies.\(target.rawValue)") }
        }
    }

    /// 浏览器登录成功后写入凭据（同时把当前服务商切过去）。
    func applyLogin(
        token: String,
        cookies: String,
        extraHeaders: [String: String] = [:],
        model: String? = nil,
        for kind: ProviderKind
    ) {
        if self.kind != kind { self.kind = kind }   // didSet 会重读该通道的凭据
        // 空值一律不覆盖：抓包那一瞬间 WKHTTPCookieStore / localStorage 可能还没同步完，
        // 早先用空 Cookie 覆盖会把已有登录态从钥匙串里删掉（表现为"登录成功却 token=空"）。
        if !token.isEmpty { self.token = token }
        if !cookies.isEmpty { self.cookies = cookies }
        if !extraHeaders.isEmpty { self.extraHeaders = extraHeaders }
        if let model, !model.isEmpty { self.model = model }

        persist()
    }

    /// 设置面板的快捷预设。
    func applyPreset(_ preset: Preset) {
        kind = .openAICompatible
        baseURL = preset.baseURL
        model = preset.model
        persist()
    }

    struct Preset: Identifiable {
        let id = UUID()
        let name: String
        let baseURL: String
        let model: String

        static let all: [Preset] = [
            Preset(name: "DeepSeek API", baseURL: "https://api.deepseek.com/v1", model: "deepseek-chat"),
            Preset(name: "千问 DashScope", baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1", model: "qwen-plus"),
            Preset(name: "本地 free-api 桥接", baseURL: "http://127.0.0.1:8000/v1", model: "deepseek"),
            Preset(name: "Ollama", baseURL: "http://127.0.0.1:11434/v1", model: "qwen3"),
        ]
    }
}
