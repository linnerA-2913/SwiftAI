import AppKit
import SwiftUI

/// 服务商设置：原生 `Form`（grouped）+ 系统控件，不使用自定义容器与圆角。
struct SettingsView: View {

    @ObservedObject var settings: ProviderSettingsStore
    @Environment(\.dismiss) private var dismiss

    @LocalState private var isTesting = false
    @LocalState private var testResult: String?
    @LocalState private var testSucceeded = false
    @LocalState private var showManual = false
    @LocalState private var isLoggingIn = false

    private var isWebProvider: Bool {
        settings.kind == .deepseekWeb || settings.kind == .qwenWeb
    }

    var body: some View {
        Form {
            Section {
                Picker("服务", selection: $settings.kind) {
                    ForEach(ProviderKind.allCases) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                Text(settings.kind.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("切换服务商或模型只对之后新建的对话生效；已存在的对话保持创建时的模式与模型不变。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("服务商")
            }

            if isWebProvider {
                loginSection
            }

            Section {
                if settings.kind.usesBaseURL {
                    TextField("Base URL", text: $settings.baseURL, prompt: Text(settings.kind.defaultBaseURL))
                        .font(.system(.body, design: .monospaced))
                }
                if settings.kind.usesModel {
                    TextField("模型", text: $settings.model, prompt: Text(settings.kind.defaultModel))
                        .font(.system(.body, design: .monospaced))
                }
                if settings.kind == .openAICompatible {
                    SecureField(settings.kind.tokenLabel, text: $settings.token, prompt: Text("粘贴凭据"))
                        .font(.system(.body, design: .monospaced))
                }
            } header: {
                Text("连接")
            } footer: {
                if settings.kind.usesBaseURL {
                    Text("Base URL 需要带版本号，例如 https://api.deepseek.com/v1")
                }
            }

            if settings.kind == .openAICompatible {
                Section("快捷预设") {
                    ForEach(ProviderSettingsStore.Preset.all) { preset in
                        Button {
                            settings.applyPreset(preset)
                            testResult = nil
                        } label: {
                            HStack {
                                Text(preset.name)
                                Spacer()
                                Text(preset.model)
                                    .foregroundStyle(.secondary)
                                    .font(.system(.caption, design: .monospaced))
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if settings.kind == .deepseekWeb {
                Section("网页版增强") {
                    Toggle("深度思考", isOn: $settings.thinking)
                    Toggle("智能搜索", isOn: $settings.search)
                }
            }

            if isWebProvider {
                Section("手动填写（备用）") {
                    DisclosureGroup("凭据与 Cookie", isExpanded: $showManual) {
                        SecureField(settings.kind.tokenLabel, text: $settings.token, prompt: Text("一般不需要手填"))
                            .font(.system(.body, design: .monospaced))
                        TextField("Cookie（可选）", text: $settings.cookies, prompt: Text("粘贴 F12 里整串 Cookie"))
                            .font(.system(.body, design: .monospaced))
                        Button("从剪贴板粘贴 cURL / Cookie") { importFromPasteboard() }
                        Text("如果你已经在浏览器里登录，直接点上面的「用浏览器登录」即可，不需要这些。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let help = settings.kind.tokenHelp {
                Section("说明") {
                    Text(help)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section {
                HStack(spacing: 10) {
                    Button("测试连接") { test() }
                        .disabled(isTesting)
                    if isTesting {
                        ProgressView().controlSize(.small)
                    }
                    if let testResult {
                        Text(testResult)
                            .font(.caption)
                            .foregroundStyle(testSucceeded ? .green : .red)
                            .lineLimit(3)
                    }
                }
            }
        }
        .formStyle(.grouped)
        // 没有「完成」按钮：改动即时生效，关窗就落盘。
        .onDisappear { settings.persist() }
        // 但浮层里是以 sheet 打开的，没有关闭红绿灯，所以留一个隐形的 Esc 通道。
        .background {
            Button("关闭") { dismiss() }
                .keyboardShortcut(.escape, modifiers: [])
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    // MARK: - 登录

    private var loginSection: some View {
        Section {
            HStack(spacing: 10) {
                Button {
                    startLogin()
                } label: {
                    Label(isLoggingIn ? "登录窗口已打开…" : "用浏览器登录", systemImage: "person.badge.key")
                }
                .disabled(isLoggingIn)

                if isLoggingIn {
                    ProgressView().controlSize(.small)
                }
            }

            if settings.token.isEmpty {
                Label("还没有登录态", systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Label("已接管登录态：\(settings.token.prefix(10))…", systemImage: "checkmark.seal")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        } header: {
            Text("账号")
        } footer: {
            Text(
                settings.kind == .deepseekWeb
                    ? "点开后在内置浏览器里正常登录 chat.deepseek.com 即可，App 会自动接管 Cookie 与 userToken，无需开发者工具。"
                    : "点开后在内置浏览器里正常登录 chat.qwen.ai 即可，App 会自动接管 tongyi_sso_ticket 等 Cookie。"
            )
        }
    }

    private func startLogin() {
        isLoggingIn = true
        BrowserLoginController.shared.onFinish = { success in
            isLoggingIn = false
            if success {
                testResult = "已接管登录态"
                testSucceeded = true
            } else {
                testResult = "登录窗口已关闭（未获取到凭据）"
                testSucceeded = false
            }
        }
        BrowserLoginController.shared.present(for: settings.kind)
    }

    // MARK: - 剪贴板导入

    /// 支持两种文本：DevTools 的「Copy as cURL」，或一整串 `a=1; b=2` 的 Cookie。
    private func importFromPasteboard() {
        guard let raw = NSPasteboard.general.string(forType: .string) else { return }
        let parsed = CurlImport.parse(raw)

        if let authorization = parsed.authorization, !authorization.isEmpty {
            let token = authorization
                .replacingOccurrences(of: "Bearer ", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty { settings.token = token }
        }
        if let cookie = parsed.cookie, !cookie.isEmpty {
            settings.cookies = cookie
        }
        if settings.token.isEmpty && settings.cookies.isEmpty {
            testResult = "剪贴板里没找到 Authorization 或 Cookie"
            testSucceeded = false
        } else {
            settings.persist()
            testResult = "已从剪贴板读取凭据"
            testSucceeded = true
        }
    }

    // MARK: - 测试

    private func test() {
        settings.persist()
        isTesting = true
        testResult = nil

        let request = settings.makeRequest(messages: [ChatMessage(role: .user, text: "你好")])
        let client = ChatClientFactory.client(for: settings.kind)

        Task {
            do {
                var received = false
                for try await delta in client.stream(request) where !delta.isEmpty {
                    received = true
                    break
                }
                testSucceeded = received
                testResult = received ? "连接成功，模型已返回内容" : "连接成功，但没有返回内容"
            } catch {
                testSucceeded = false
                testResult = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            isTesting = false
        }
    }
}

/// 从 cURL / Cookie 文本里抠出请求头。
enum CurlImport {

    struct Result {
        var authorization: String?
        var cookie: String?
    }

    static func parse(_ raw: String) -> Result {
        var result = Result()

        // 1) 形如 -H 'Authorization: Bearer xxx' / -H "cookie: a=1; b=2"
        for header in headers(in: raw) {
            let parts = header.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            switch name {
            case "authorization": result.authorization = value
            case "cookie": result.cookie = value
            default: break
            }
        }

        // 2) curl 的 -b 'a=1; b=2'
        if result.cookie == nil, let range = raw.range(of: "-b '") {
            let rest = raw[range.upperBound...]
            if let end = rest.firstIndex(of: "'") {
                result.cookie = String(rest[..<end])
            }
        }

        // 3) 直接粘贴了一整串 Cookie
        if result.cookie == nil, looksLikeCookieString(raw) {
            result.cookie = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return result
    }

    /// 抓出所有 `-H` / `--header` 后面的引号内容。
    private static func headers(in raw: String) -> [String] {
        var output: [String] = []
        var remainder = Substring(raw)

        while let range = remainder.range(of: "-H ") ?? remainder.range(of: "--header ") {
            let after = remainder[range.upperBound...]
            guard let quote = after.first, quote == "'" || quote == "\"" else {
                remainder = after
                continue
            }
            let body = after.dropFirst()
            guard let end = body.firstIndex(of: quote) else { break }
            output.append(String(body[..<end]))
            remainder = body[end...].dropFirst()
        }
        return output
    }

    private static func looksLikeCookieString(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains("\n"), trimmed.count > 8 else { return false }
        return trimmed.contains("=") && (trimmed.contains(";") || trimmed.split(separator: "=").count == 2)
    }
}
