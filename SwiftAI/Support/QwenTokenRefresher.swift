import WebKit
import Foundation

/// 千问 token 自动续期。
///
/// 千问网页版的 Bearer token 寿命很短（实测约 15 分钟）；过期后旧做法只能
/// 重新打开登录窗口人工接管。这里改成一颗**隐藏的 WKWebView**（与登录窗口
/// 共用同一份 Cookie 存储）：重新加载 chat.qwen.ai，页面静默续期后，从
/// `localStorage` 或页面自己发出的 fetch 请求头里抓最新 token。
/// 全程无窗口、无人工操作，一次失败只影响当前这一轮对话。
@MainActor
final class QwenTokenRefresher: NSObject {

    static let shared = QwenTokenRefresher()

    struct Credentials {
        var token: String = ""
        var cookies: String = ""
        var isValid: Bool { !token.isEmpty }
    }

    private var webView: WKWebView?
    /// 抓包脚本从页面自己的 API 请求里递上来的 Authorization（保底通道）。
    private var capturedBearer = ""

    // MARK: - 主流程

    /// 重新加载页面并等一个新鲜 token（最多约 45 秒）。
    func renew() async throws -> Credentials {
        let webView = try ensureWebView()
        capturedBearer = ""

        if let url = URL(string: "https://chat.qwen.ai/") {
            webView.load(URLRequest(url: url))
        }

        let deadline = Date().addingTimeInterval(45)
        while Date() < deadline {
            try Task.checkCancellation()
            let raw = (try? await webView.evaluateJavaScript(Self.tokenScript)) as? String ?? ""
            let candidate = Self.bestToken(from: raw) ?? Self.jwt(in: capturedBearer)
            if let jwt = candidate, Self.isFresh(jwt) {
                let cookies = await Self.qwenCookieHeader()
                Perf.log("[qwen] 已抓到新鲜 token（长度 \(jwt.count)）")
                return Credentials(token: jwt, cookies: cookies)
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw ChatError.server(status: -1, message: "自动续期超时：页面没有给出新 token")
    }

    // MARK: - 隐藏 WebView

    private func ensureWebView() throws -> WKWebView {
        if let webView { return webView }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let controller = WKUserContentController()
        controller.addUserScript(
            WKUserScript(
                source: WebCaptureScript.source,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        controller.add(self, name: "swiftaiCapture")
        configuration.userContentController = controller

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 480, height: 640), configuration: configuration)
        webView.customUserAgent = BrowserLoginController.desktopUserAgent
        self.webView = webView
        return webView
    }

    // MARK: - Token 解析

    private static let tokenScript = """
    (function () {
      try {
        var keys = ['token', 'userToken', 'user_token', 'accessToken'];
        for (var i = 0; i < keys.length; i++) {
          var value = window.localStorage.getItem(keys[i]);
          if (value) { return String(value); }
        }
        return '';
      } catch (error) { return ''; }
    })();
    """

    /// localStorage 里可能直接是 JWT，也可能包了一层 JSON；正则兜底。
    private static func bestToken(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let jwt = jwt(in: trimmed) { return jwt }
        if let data = trimmed.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["token", "value", "accessToken", "access_token"] {
                if let value = object[key] as? String, let jwt = jwt(in: value) { return jwt }
            }
        }
        return nil
    }

    private static let jwtPattern = "eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+"

    private static func jwt(in text: String) -> String? {
        guard let range = text.range(of: jwtPattern, options: .regularExpression) else { return nil }
        return String(text[range])
    }

    /// 新鲜 = JWT 的 exp 还没到（留 2 分钟余量）。
    private static func isFresh(_ jwt: String) -> Bool {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return false }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = (object["exp"] as? NSNumber)?.doubleValue else { return false }
        return Date(timeIntervalSince1970: exp) > Date().addingTimeInterval(120)
    }

    private static func qwenCookieHeader() async -> String {
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        return cookies
            .filter { $0.domain.hasSuffix("qwen.ai") }
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")
    }
}

// MARK: - 页面请求抓包（保底：localStorage 没更新时，从页面自己的请求头里拿）

extension QwenTokenRefresher: WKScriptMessageHandler {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "swiftaiCapture",
              let body = message.body as? [String: Any],
              let headers = body["headers"] as? [String: String],
              let bearer = headers["Authorization"],
              bearer.hasPrefix("Bearer ") else { return }
        capturedBearer = String(bearer.dropFirst("Bearer ".count))
    }
}
