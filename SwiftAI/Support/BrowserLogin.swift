import AppKit
import WebKit

/// 用内置浏览器窗口完成网页登录，然后把**网页自己发出去的请求头**接管过来。
///
/// 做法分两层：
/// 1. 注入脚本，拦下网页的 `fetch` / `XHR`，把真实的 `Authorization`、`Cookie`、
///    以及各种自定义头（`x-signature`、`version`、`source`…）记录下来；
/// 2. 同时在 `WKHTTPCookieStore` 里取全量 Cookie（含 HttpOnly）+ 读 `localStorage` 兜底。
///
/// 这样就不会再出现「猜哪个 cookie 才是 token」的情况：服务端改了鉴权方式，
/// 只要网页还能用，我们抓到的头就还是对的。
@MainActor
final class BrowserLoginController: NSObject {

    static let shared = BrowserLoginController()

    /// 登录并验证完成后的回调（成功 / 关闭）。
    var onFinish: ((Bool) -> Void)?

    private var window: NSWindow?
    private var webView: WKWebView?
    private var statusLabel: NSTextField?
    private var spinner: NSProgressIndicator?
    private var reloadButton: NSButton?
    private var pollTimer: Timer?
    private var kind: ProviderKind = .deepseekWeb
    private var didSucceed = false
    private var captured: [CapturedRequest] = []
    private var isVerifying = false
    /// 上一次尝试过的凭据指纹，避免 401 时每秒重试。
    private var lastAttempt = ""

    // 供隐藏续期 WebView 复用（public within module）。
    static let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    // MARK: - 对外

    func present(for kind: ProviderKind) {
        guard kind == .deepseekWeb || kind == .qwenWeb else { return }
        self.kind = kind
        didSucceed = false
        isVerifying = false
        captured.removeAll()

        if window == nil { buildWindow() }
        guard let window, let webView else { return }

        window.title = kind == .deepseekWeb ? "登录 DeepSeek" : "登录通义千问"
        setStatus("请正常登录；登录后在本窗口里随便发一句话（用来抓真实请求头）。", busy: true)
        reloadButton?.isEnabled = true

        let urlString = kind == .deepseekWeb
            ? "https://chat.deepseek.com/sign_in"
            : "https://chat.qwen.ai/"
        if let url = URL(string: urlString) {
            webView.load(URLRequest(url: url))
        }

        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startPolling()
    }

    func close() {
        stopPolling()
        window?.orderOut(nil)
        onFinish = nil
    }

    /// 诊断入口：自动打开登录窗口、等页面起来后替用户发一句话，
    /// 用来在没有人操作时抓到网页真实的 chat 请求（配合 SWIFTAI_CAPTURE_DUMP）。
    func autoProbe(for kind: ProviderKind) {
        present(for: kind)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            self?.sendProbe()
        }
    }

    // MARK: - 窗口

    private func buildWindow() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()

        let controller = WKUserContentController()
        controller.addUserScript(
            WKUserScript(
                source: Self.captureScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        controller.add(self, name: "swiftaiCapture")
        configuration.userContentController = controller

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = Self.desktopUserAgent
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        self.webView = webView

        let container = NSView()

        let statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.statusLabel = statusLabel

        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.startAnimation(nil)
        self.spinner = spinner

        let reloadButton = NSButton(title: "重新加载", target: self, action: #selector(reloadPage))
        reloadButton.bezelStyle = .rounded
        reloadButton.controlSize = .small
        self.reloadButton = reloadButton

        let probeButton = NSButton(title: "替我发一句", target: self, action: #selector(sendProbe))

        let verifyButton = NSButton(title: "验证并接管", target: self, action: #selector(harvestNow))
        verifyButton.bezelStyle = .rounded
        verifyButton.controlSize = .small

        let doneButton = NSButton(title: "完成", target: self, action: #selector(harvestNow))
        doneButton.bezelStyle = .rounded
        doneButton.controlSize = .small
        doneButton.keyEquivalent = "\r"

        let bar = NSStackView(views: [spinner, statusLabel, reloadButton, probeButton, verifyButton, doneButton])
        bar.orientation = .horizontal
        bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        bar.distribution = .fill
        bar.translatesAutoresizingMaskIntoConstraints = false
        webView.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(webView)
        container.addSubview(bar)

        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            bar.heightAnchor.constraint(equalToConstant: 44),
        ])

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 720),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentView = container
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 420, height: 520)
        window.delegate = self
        self.window = window
    }

    // MARK: - 采集

    private func startPolling() {
        stopPolling()
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            // 先把 weak self 固化成局部强引用常量，避免并发闭包引用「可变的捕获变量」
            // （Swift 6 语言模式下会变成编译错误）。
            guard let self else { return }
            Task { @MainActor in self.harvest() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private static let tokenScript = """
    (function () {
      try {
        var keys = ['userToken', 'user_token', 'token'];
        for (var i = 0; i < keys.length; i++) {
          var value = window.localStorage.getItem(keys[i]);
          if (value) { return String(value); }
        }
        return '';
      } catch (error) { return ''; }
    })();
    """

    /// 注入到每个页面的抓包脚本（实现放在 `WebCaptureScript`，便于单独验证）。
    private static let captureScript = WebCaptureScript.source

    private func harvest() {
        guard let webView, !didSucceed, !isVerifying, webView.url != nil else { return }

        webView.evaluateJavaScript(Self.tokenScript) { [weak self] result, _ in
            guard let self else { return }
            let raw = (result as? String) ?? ""
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                Task { @MainActor in
                    self.consume(rawLocalStorage: raw, cookies: cookies)
                }
            }
        }
    }

    private func consume(rawLocalStorage raw: String, cookies: [HTTPCookie]) {
        guard !didSucceed, !isVerifying else { return }

        let suffix = kind == .deepseekWeb ? "deepseek.com" : "qwen.ai"
        let relevant = cookies.filter { $0.domain.hasSuffix(suffix) }
        let cookieHeader = relevant.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")

        // 首选：网页自己发出去的请求头。
        let capturedSession = CapturedSession.pick(from: captured, kind: kind)

        let token: String
        let cookiesToUse: String
        var extra: [String: String] = [:]

        if let capturedSession, !capturedSession.bearer.isEmpty {
            token = capturedSession.bearer
            cookiesToUse = capturedSession.cookie.isEmpty ? cookieHeader : capturedSession.cookie
            extra = capturedSession.extraHeaders
            setStatus("已抓到网页真实请求头（\(extra.count) 个头），正在验证…", busy: true)
        } else {
            switch kind {
            case .deepseekWeb:
                token = Self.deepSeekToken(from: raw)
            default:
                token = Self.firstCookieValue(
                    in: relevant,
                    names: ["tongyi_sso_ticket", "login_aliyunid_ticket", "token", "buc_user"]
                ) ?? Self.qwenToken(fromLocalStorage: raw)
            }
            cookiesToUse = cookieHeader
        }

        guard !token.isEmpty else { return }

        // 同一份凭据不重复验证（否则会每秒打一次接口）。
        let signature = "\(token.prefix(16))|\(captured.count)|true"
        guard signature != lastAttempt else { return }
        lastAttempt = signature

        didSucceed = true
        stopPolling()

        let model = capturedSession?.model
        ProviderSettingsStore.shared.applyLogin(
            token: token,
            cookies: cookiesToUse,
            extraHeaders: extra,
            model: model,
            for: kind
        )

        if let capturedSession {
            WebCaptureStore.save(capturedSession, for: kind)
        }

        verify(token: token, cookies: cookiesToUse, extra: extra)
    }

    /// 用真实接口验证一次，避免「看起来登录成功、发消息却 401」。
    private func verify(token: String, cookies: String, extra: [String: String]) {
        isVerifying = true
        setStatus("正在用真实接口验证登录态…", busy: true)

        var request = ProviderSettingsStore.shared.makeRequest(
            messages: [ChatMessage(role: .user, text: "hi")]
        )
        request.extraHeaders = extra

        let provider = kind
        let client = ChatClientFactory.client(for: provider)

        Task { [weak self] in
            var failure: String?
            do {
                var received = false
                for try await delta in client.stream(request) where !delta.isEmpty {
                    received = true
                    break
                }
                if !received { failure = "接口没有返回内容" }
            } catch {
                failure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }

            guard let self else { return }
            self.isVerifying = false

            if let failure {
                Perf.log("[verify] provider=\(provider.rawValue) 失败: \(failure)")
                // 登录本身没问题、但接口仍拒绝：保持窗口开着，让用户在本窗口里发一句话，
                // 我们再抓一次真实请求头（通常这时就能拿到新的 Authorization / Cookie）。
                self.didSucceed = false
                self.setStatus("接口仍拒绝：\(failure.prefix(80))　→ 请在本窗口里发一句话后点「验证并接管」", busy: false)
                self.startPolling()
            } else {
                Perf.log("[verify] provider=\(provider.rawValue) 成功")
                self.setStatus("✅ 登录态可用，已接管", busy: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    guard let self else { return }
                    let callback = self.onFinish
                    self.close()
                    callback?(true)
                }
            }
        }
    }

    private static func firstCookieValue(in cookies: [HTTPCookie], names: [String]) -> String? {
        for name in names {
            if let match = cookies.first(where: { $0.name == name }), !match.value.isEmpty {
                return match.value
            }
        }
        return nil
    }

    /// DeepSeek 的 `localStorage.userToken` 常常是 `{"value":"eyJ...","__version":"0"}`。
    private static func deepSeekToken(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let data = trimmed.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let value = object["value"] as? String {
            return value
        }
        return trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    private static func qwenToken(fromLocalStorage raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count > 20 else { return "" }
        if trimmed.hasPrefix("eyJ") || trimmed.count > 60 { return trimmed }
        return ""
    }

    // MARK: - 状态

    private func setStatus(_ text: String, busy: Bool) {
        statusLabel?.stringValue = text
        if busy { spinner?.startAnimation(nil) } else { spinner?.stopAnimation(nil) }
    }

    // MARK: - 动作

    @objc private func reloadPage() {
        webView?.reload()
    }

    /// 在页面里替用户发一句话：只为拿到网页真实请求体 / 请求头，用来做模板。
    @objc private func sendProbe() {
        guard let webView else { return }
        setStatus("正在替你发一句…（如果没发出去，请手动输入一句）", busy: true)
        webView.evaluateJavaScript(Self.probeScript) { [weak self] result, error in
            guard let self else { return }
            if let error {
                self.setStatus("自动发送失败：\(error.localizedDescription)，请手动输入一句", busy: false)
                return
            }
            if let value = result as? String, value == "no-input" {
                self.setStatus("没找到输入框：请手动点进对话框输入一句", busy: false)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.harvestNow()
            }
        }
    }

    private static let probeScript = """
    (function () {
      var el = document.querySelector('textarea') || document.querySelector('[contenteditable="true"]');
      if (!el) { return 'no-input'; }
      var text = '你好';
      try {
        el.focus();
        if (el.tagName === 'TEXTAREA') {
          var setter = Object.getOwnPropertyDescriptor(window.HTMLTextAreaElement.prototype, 'value').set;
          setter.call(el, text);
        } else {
          el.innerText = text;
        }
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new InputEvent('input', { bubbles: true, data: text }));
      } catch (error) {}

      setTimeout(function () {
        try {
          el.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true }));
          el.dispatchEvent(new KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true }));
          var buttons = Array.prototype.slice.call(document.querySelectorAll('button'));
          var send = buttons.filter(function (button) {
            var label = (button.getAttribute('aria-label') || '') + (button.title || '') + (button.className || '');
            return /send|发送|submit/i.test(label);
          })[0];
          if (send) { send.click(); }
        } catch (error) {}
      }, 500);
      return 'ok';
    })();
    """

    @objc private func harvestNow() {
        setStatus("正在读取登录态…", busy: true)
        harvest()
    }
}

// MARK: - 抓包回调

extension BrowserLoginController: WKScriptMessageHandler {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "swiftaiCapture",
              let body = message.body as? [String: Any],
              let url = body["url"] as? String else { return }

        let headers = body["headers"] as? [String: String] ?? [:]
        let request = CapturedRequest(
            url: url,
            method: body["method"] as? String ?? "GET",
            headers: headers,
            body: body["body"] as? String ?? ""
        )

        // 只保留接口请求（静态资源不要），千问有时只靠 Cookie 鉴权，所以不强制 Authorization。
        guard url.contains("/api/") else { return }
        captured.append(request)
        if captured.count > 60 { captured.removeFirst(captured.count - 60) }
        Self.dumpCapture(request, headerKeys: Array(headers.keys))
        setStatus("已抓到一个带鉴权的请求（\(captured.count)），登录后点「验证并接管」", busy: true)
    }

    /// 诊断：把抓到的请求逐条落到 /tmp 文件（只记 URL / 方法 / 头的名字 / 请求体，
    /// **不写任何头的值**，凭据不会落到磁盘），供排查真实接口路径与请求体结构。
    private static func dumpCapture(_ request: CapturedRequest, headerKeys: [String]) {
        guard let path = Diag.value("SWIFTAI_CAPTURE_DUMP") else { return }
        let record: [String: Any] = [
            "url": request.url,
            "method": request.method,
            "headerKeys": headerKeys,
            "body": String(request.body.prefix(4000)),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: record),
              let line = String(data: data, encoding: .utf8) else { return }
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
            handle.closeFile()
        }
    }
}

// MARK: - 导航

extension BrowserLoginController: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !didSucceed, !isVerifying else { return }
        setStatus("页面已加载：登录后在本窗口里发一句话，再点「验证并接管」。", busy: true)
        harvest()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        setStatus("加载失败：\(error.localizedDescription)", busy: false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        setStatus("加载失败：\(error.localizedDescription)", busy: false)
    }
}

// MARK: - 关闭

extension BrowserLoginController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        stopPolling()
        let callback = onFinish
        onFinish = nil
        callback?(false)
    }
}
