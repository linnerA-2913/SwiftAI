import AppKit
import SwiftUI

/// 服务商设置：原生 `Form`（grouped）+ 系统控件，不使用自定义容器与圆角。
struct SettingsView: View {

    @ObservedObject var settings: ProviderSettingsStore
    @ObservedObject private var updater = UpdateChecker.shared
    /// 关闭设置页（应用内是一页，关掉就是切回对话）。
    var onClose: () -> Void = {}

    /// 用来切换暗色 / 亮色的品牌字标。
    @Environment(\.colorScheme) private var colorScheme

    @LocalState private var isTesting = false
    /// iCloud 钥匙串同步开关（直接读写 `Keychain.iCloudSync`，切换时即时搬迁条目）。
    @LocalState private var iCloudKeychain = Keychain.iCloudSync
    @LocalState private var testResult: String?
    @LocalState private var testSucceeded = false
    @LocalState private var showManual = false
    @LocalState private var isLoggingIn = false

    private var isWebProvider: Bool {
        settings.kind == .deepseekWeb || settings.kind == .qwenWeb
    }

    var body: some View {
        form
        // 没有「完成」按钮：改动即时生效，离开这一页就落盘。
        .onChange(of: iCloudKeychain) { _, value in Keychain.iCloudSync = value }
        .onAppear { iCloudKeychain = Keychain.iCloudSync }
        .onDisappear { settings.persist() }
        // 但这一页是盖在详情区上的，没有关闭红绿灯，所以留一个隐形的 Esc 通道。
        .background {
            Button("关闭") { onClose() }
                .keyboardShortcut(.escape, modifiers: [])
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    /// 顶部品牌区：字标水平居中，亮色用黑字标、暗色用白字标。
    private var brandHeader: some View {
        Group {
            if let logo = Self.logo(for: colorScheme) {
                Image(nsImage: logo)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(height: 32)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 26)
        .padding(.bottom, 6)
    }

    private var form: some View {
        Form {
            Section {
                Picker("服务", selection: $settings.kind) {
                    ForEach(ProviderKind.allCases) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
            } header: {
                // 品牌字标放在第一个分组的 header 里：header 不属于分组卡片，
                // 不会有灰底，而且跟着整页一起滚动（不是固定页头）。
                VStack(alignment: .leading, spacing: 14) {
                    brandHeader
                    sectionHeader("服务商")
                }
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
                sectionHeader("连接")
            }

            if settings.kind == .openAICompatible {
                Section {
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
                } header: {
                    sectionHeader("快捷预设")
                }
            }

            if settings.kind == .deepseekWeb {
                Section {
                    Toggle("深度思考", isOn: $settings.thinking)
                    Toggle("智能搜索", isOn: $settings.search)
                } header: {
                    sectionHeader("网页版增强")
                }
            }

            if isWebProvider {
                Section {
                    DisclosureGroup("凭据与 Cookie", isExpanded: $showManual) {
                        SecureField(settings.kind.tokenLabel, text: $settings.token, prompt: Text("一般不需要手填"))
                            .font(.system(.body, design: .monospaced))
                        TextField("Cookie（可选）", text: $settings.cookies, prompt: Text("粘贴 F12 里整串 Cookie"))
                            .font(.system(.body, design: .monospaced))
                        Button("从剪贴板粘贴 cURL / Cookie") { importFromPasteboard() }
                    }
                } header: {
                    sectionHeader("手动填写（备用）")
                }
            }

            if let help = settings.kind.tokenHelp {
                Section {
                    Text(help)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } header: {
                    sectionHeader("说明")
                }
            }

            Section {
                Toggle("通过 iCloud 钥匙串同步登录态", isOn: $iCloudKeychain)
            } header: {
                sectionHeader("安全")
            } footer: {
                // iCloud 同步要求 App 带 keychain-access-groups 等签名权限；
                // 当前是用 ad-hoc 签名构建的，写入会返回 -34018，功能实际不可用。
                Text("未使用 ADP 签名并构建应用，该功能不可用。")
            }

            Section {
                HStack {
                    Text("当前版本 \(updater.displayVersion)")
                    Spacer()
                    Button("检查更新") {
                        Task { await updater.check() }
                    }
                    .disabled(updater.state == .checking)
                }
                updateStatus
            } header: {
                sectionHeader("更新")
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
    }

    /// 品牌字标：亮色 / 暗色各一张 SVG，只读一次。
    private static let lightLogo: NSImage? = loadLogo("swiftai-logo-light")
    private static let darkLogo: NSImage? = loadLogo("swiftai-logo-dark")

    private static func loadLogo(_ name: String) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "svg") else {
            Perf.log("[settings] 缺少字标资源 \(name).svg")
            return nil
        }
        return NSImage(contentsOf: url)
    }

    private static func logo(for scheme: ColorScheme) -> NSImage? {
        scheme == .dark ? (darkLogo ?? lightLogo) : (lightLogo ?? darkLogo)
    }

    /// 设置里的分组标题（一级标题）。
    ///
    /// 系统 `Form` 的分组头默认是 caption 一级的小字，跟下面的标签几乎一样大——
    /// 分不清「这是新的一组」。这里统一放大到 17pt 半粗，层级一眼能看出来。
    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 17, weight: .semibold))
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
            sectionHeader("账号")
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

    /// 更新状态：一行说明 +（有新版本时）安装按钮。
    @ViewBuilder
    private var updateStatus: some View {
        switch updater.state {
        case .idle:
            EmptyView()
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在检查…").font(.caption).foregroundStyle(.secondary)
            }
        case .upToDate(let version):
            Text("已是最新（\(version)）。")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .available(let release):
            VStack(alignment: .leading, spacing: 6) {
                Text("发现新版本 \(release.version)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button("下载并安装") {
                        Task { await updater.downloadAndInstall(release) }
                    }
                    Button("查看说明") {
                        NSWorkspace.shared.open(release.pageURL)
                    }
                }
                if !release.notes.isEmpty {
                    Text(release.notes.prefix(300))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        case .downloading(let percent):
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在下载… \(percent)%").font(.caption).foregroundStyle(.secondary)
            }
        case .installing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在安装，App 会自行重启…").font(.caption).foregroundStyle(.secondary)
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 4) {
                Text("检查失败：\(message)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("重试") { Task { await updater.check() } }
                    .controlSize(.small)
            }
        }
    }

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
