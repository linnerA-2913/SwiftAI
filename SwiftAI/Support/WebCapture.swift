import Foundation

/// 网页端真实发出的一次请求（由注入的脚本在浏览器里截获）。
struct CapturedRequest: Codable {
    var url: String
    var method: String
    var headers: [String: String]
    var body: String
}

/// 从截获的请求里提炼出的「可复用登录态」。
///
/// 这是最可靠的一条路：不去猜哪个 cookie 才是 Bearer，而是直接拿网页自己发出的
/// `Authorization` / `Cookie` / 其它自定义头（例如 `x-signature`、`version`、`source`），
/// 这样即使服务端加了新的风控头，我们也不用改代码。
struct CapturedSession: Codable {
    var authorization: String
    var cookie: String
    var headers: [String: String]
    var model: String?
    var path: String?
    /// 网页真实发出的请求体（作为模板复用字段结构，避免服务端 500）。
    var body: String?
    var capturedAt: Date

    /// 不应转发的头：由 URLSession 自己生成，或由我们去重设置。
    private static let blockedHeaders: Set<String> = [
        "host", "content-length", "connection", "accept-encoding", "cookie", "authorization",
        "content-type", "accept", "origin", "referer",
    ]

    var extraHeaders: [String: String] {
        headers.filter { key, _ in
            let lower = key.lowercased()
            if Self.blockedHeaders.contains(lower) { return false }
            if lower.hasPrefix("sec-") || lower.hasPrefix(":") { return false }
            return true
        }
    }

    var bearer: String {
        authorization
            .replacingOccurrences(of: "Bearer ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 从 `a=1; b=2` 形态的 Cookie 串里取值。
    static func cookieValue(named name: String, in cookie: String) -> String? {
        for part in cookie.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard let separator = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<separator])
            guard key == name else { continue }
            let value = String(trimmed[trimmed.index(after: separator)...])
            return value.isEmpty ? nil : value
        }
        return nil
    }

    /// 从截获列表里挑出最适合复用的一条。
    static func pick(from requests: [CapturedRequest], kind: ProviderKind) -> CapturedSession? {
        let candidates: [CapturedRequest]
        switch kind {
        case .qwenWeb:
            // 真实接口是 /api/v2/chat/completions；注意 XHR 抓到的 method 可能是小写 "post"。
            // 优先精确匹配路径，抓不到时再退到「请求体带 messages 的 /api/ POST」，
            // 以兼容以后接口路径再次改版。
            let exact = requests.filter {
                $0.method.uppercased() == "POST"
                    && $0.url.lowercased().contains("/api/v2/chat/completions")
                    && !$0.body.isEmpty
            }
            candidates = exact.isEmpty
                ? requests.filter {
                    $0.method.uppercased() == "POST"
                        && $0.url.contains("/api/")
                        && $0.body.contains("\"messages\"")
                }
                : exact
        default:
            candidates = requests.filter { $0.url.contains("api/v0/chat/completion") }
        }

        // 不强制要求 Authorization：千问有时只靠 Cookie 鉴权。
        guard let best = candidates.last else { return nil }

        var headers: [String: String] = [:]
        for (key, value) in best.headers { headers[key] = value }

        var authorization = headers.first { $0.key.lowercased() == "authorization" }?.value ?? ""
        let cookie = headers.first { $0.key.lowercased() == "cookie" }?.value ?? ""

        // 没有 Authorization 时，用 Cookie 里的票据拼一个（保住「网页能过、我们也能过」）。
        if authorization.isEmpty {
            for name in ["tongyi_sso_ticket", "login_aliyunid_ticket", "userToken", "token"] {
                if let value = cookieValue(named: name, in: cookie) {
                    authorization = "Bearer \(value)"
                    break
                }
            }
        }

        var model: String?
        if let data = best.body.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            model = object["model"] as? String
        }

        return CapturedSession(
            authorization: authorization,
            cookie: cookie,
            headers: headers,
            model: model,
            path: URL(string: best.url)?.path,
            body: best.body.isEmpty ? nil : best.body,
            capturedAt: Date()
        )
    }
}

/// 截获登录态的持久化。
///
/// **拆分存放**：凭据类字段（`Authorization` / `Cookie` / 风控头 / 请求体模板）
/// 全部进钥匙串，`UserDefaults` 只留 `model` / `path` / `capturedAt` 这类非敏感元数据。
///
/// 之前整条 `CapturedSession` 直接写进 `UserDefaults`，等于把同一份 Bearer
/// 一边加密存在钥匙串、一边明文摊在 `~/Library/Preferences/com.rayxu.SwiftAI.plist`
/// 里（0600 权限挡不住同用户下的其它进程，也会被备份/云盘同步带走）。
enum WebCaptureStore {

    private static let defaults = UserDefaults.standard

    /// 非敏感元数据（明文）。
    private static func metaKey(for kind: ProviderKind) -> String {
        "captured.meta.\(kind.rawValue)"
    }

    /// 旧版本整条 blob 的键：只为迁移而存在，迁移完立刻删除。
    private static func legacyKey(for kind: ProviderKind) -> String {
        "captured.\(kind.rawValue)"
    }

    /// 钥匙串 account：`capture.<kind>`（service 与其它凭据一致，复用同一次 ACL 授权）。
    private static func keychainAccount(for kind: ProviderKind) -> String {
        "capture.\(kind.rawValue)"
    }

    /// 元数据。
    private struct Meta: Codable {
        var model: String?
        var path: String?
        var capturedAt: Date
    }

    /// 凭据部分：整条编码后作为**一个**钥匙串条目存，
    /// 避免一次读取触发多次 ACL 校验。
    private struct Secrets: Codable {
        var authorization: String
        var cookie: String
        var headers: [String: String]
        var body: String?
    }

    static func save(_ session: CapturedSession, for kind: ProviderKind) {
        let meta = Meta(model: session.model, path: session.path, capturedAt: session.capturedAt)
        if let data = try? JSONEncoder().encode(meta) {
            defaults.set(data, forKey: metaKey(for: kind))
        }

        let secrets = Secrets(
            authorization: session.authorization,
            cookie: session.cookie,
            headers: session.headers,
            body: session.body
        )
        if let data = try? JSONEncoder().encode(secrets),
           let json = String(data: data, encoding: .utf8) {
            Keychain.set(json, for: keychainAccount(for: kind))
        }

        // 旧格式（含明文凭据）用完即删。
        defaults.removeObject(forKey: legacyKey(for: kind))
    }

    static func load(for kind: ProviderKind) -> CapturedSession? {
        if let meta = meta(for: kind), let secrets = secrets(for: kind) {
            return CapturedSession(
                authorization: secrets.authorization,
                cookie: secrets.cookie,
                headers: secrets.headers,
                model: meta.model,
                path: meta.path,
                body: secrets.body,
                capturedAt: meta.capturedAt
            )
        }
        // 老版本只写过合并 blob：读出来当场拆库并清掉明文。
        guard let legacy = legacySession(for: kind) else { return nil }
        save(legacy, for: kind)
        Perf.log("[capture] 已把 \(kind.rawValue) 的凭据迁移进钥匙串")
        return legacy
    }

    /// 启动时把所有服务商的旧格式（明文）条目一次性迁走。
    ///
    /// `load` 是按需触发的，若只迁当前选中的服务商，其它服务商的明文会一直留着；
    /// 这里主动扫一遍，迁完即删明文。
    static func migrateAll() {
        for kind in ProviderKind.allCases {
            if defaults.data(forKey: legacyKey(for: kind)) != nil {
                _ = load(for: kind)
            }
            // 诊断：确认「钥匙串回读」这条路是通的（headers 个数 / 模板是否存在）。
            if Perf.enabled, defaults.data(forKey: metaKey(for: kind)) != nil {
                let session = load(for: kind)
                Perf.log("[capture] \(kind.rawValue) 钥匙串回读 headers=\(session?.extraHeaders.count ?? -1)"
                    + " template=\(session?.body == nil ? "无" : "有")")
            }
        }
    }

    /// 老 bundle id（SiriAIOverlay）的域里也可能躺着明文抓包数据。
    /// 扫到就搬进钥匙串并从前一个域里删掉，免得旧域里一直留着一份 Bearer。
    static func migrateLegacyDomain() {
        guard let legacy = UserDefaults(suiteName: "com.rayxu.SiriAIOverlay") else { return }
        for kind in ProviderKind.allCases {
            guard let data = legacy.data(forKey: legacyKey(for: kind)),
                  let session = try? JSONDecoder().decode(CapturedSession.self, from: data) else { continue }
            save(session, for: kind)
            legacy.removeObject(forKey: legacyKey(for: kind))
            Perf.log("[capture] 已清理旧域中 \(kind.rawValue) 的明文抓包数据")
        }
        legacy.synchronize()
    }

    static func clear(for kind: ProviderKind) {
        defaults.removeObject(forKey: metaKey(for: kind))
        defaults.removeObject(forKey: legacyKey(for: kind))
        Keychain.delete(keychainAccount(for: kind))
    }

    // MARK: - 拆包

    private static func meta(for kind: ProviderKind) -> Meta? {
        guard let data = defaults.data(forKey: metaKey(for: kind)) else { return nil }
        return try? JSONDecoder().decode(Meta.self, from: data)
    }

    private static func secrets(for kind: ProviderKind) -> Secrets? {
        guard let json = Keychain.get(keychainAccount(for: kind)),
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Secrets.self, from: data)
    }

    private static func legacySession(for kind: ProviderKind) -> CapturedSession? {
        guard let data = defaults.data(forKey: legacyKey(for: kind)) else { return nil }
        return try? JSONDecoder().decode(CapturedSession.self, from: data)
    }
}


/// 注入网页的抓包脚本（只记录，不修改请求）。
///
/// 挂在 `fetch` 与 `XMLHttpRequest` 上，把 URL / 方法 / 请求头 / 请求体
/// 通过 `window.webkit.messageHandlers.swiftaiCapture` 发给 App。
enum WebCaptureScript {
    static let source = """

    (function () {
      if (window.__siriHooked) { return; }
      window.__siriHooked = true;

      function send(payload) {
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.swiftaiCapture) {
            window.webkit.messageHandlers.swiftaiCapture.postMessage(payload);
          }
        } catch (error) {}
      }

      function record(url, method, headers, body) {
        try {
          var plain = {};
          Object.keys(headers || {}).forEach(function (key) { plain[key] = String(headers[key]); });
          send({ url: String(url), method: String(method || 'GET'), headers: plain,
                 body: body ? String(body).slice(0, 6000) : '' });
        } catch (error) {}
      }

      function normalize(headers) {
        var out = {};
        if (!headers) { return out; }
        if (typeof headers.forEach === 'function' && !Array.isArray(headers)) {
          headers.forEach(function (value, key) { out[key] = value; });
        } else if (Array.isArray(headers)) {
          headers.forEach(function (pair) { out[pair[0]] = pair[1]; });
        } else {
          Object.keys(headers).forEach(function (key) { out[key] = headers[key]; });
        }
        return out;
      }

      var originalFetch = window.fetch;
      window.fetch = function (input, init) {
        try {
          var url = typeof input === 'string' ? input : (input && input.url);
          var method = (init && init.method) || (input && input.method) || 'GET';
          record(url, method, normalize((init && init.headers) || (input && input.headers)),
                 init && init.body);
        } catch (error) {}
        return originalFetch.apply(this, arguments);
      };

      var open = XMLHttpRequest.prototype.open;
      var setHeader = XMLHttpRequest.prototype.setRequestHeader;
      var sendBody = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function (method, url) {
        this.__siri = { method: method, url: url, headers: {} };
        return open.apply(this, arguments);
      };
      XMLHttpRequest.prototype.setRequestHeader = function (key, value) {
        if (this.__siri) { this.__siri.headers[key] = value; }
        return setHeader.apply(this, arguments);
      };
      XMLHttpRequest.prototype.send = function (body) {
        if (this.__siri) { record(this.__siri.url, this.__siri.method, this.__siri.headers, body); }
        return sendBody.apply(this, arguments);
      };
    })();
    
    """
}
