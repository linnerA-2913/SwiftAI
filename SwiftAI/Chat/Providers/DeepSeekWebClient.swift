import Foundation

/// 直连 DeepSeek 网页版（消费端账号，非官方 API）。
///
/// 链路（与网页端一致）：
/// 1. `POST /api/v0/chat_session/create` 建会话（body `{}`）；
/// 2. `POST /api/v0/chat/create_pow_challenge` 领挑战（`target_path` = completion）；
/// 3. 本地求 `answer`（`DeepSeekHashV1`，keccak-23，见 `DeepSeekHash`）；
/// 4. `POST /api/v0/chat/completion`，头带 `x-ds-pow-response`（base64 的 JSON）。
///
/// 会话上下文由服务端保存：同一个 `chat_session_id` + `parent_message_id` 即可续聊。
/// 若直连被鉴权拦截（401/403），自动改走「已登录的隐藏浏览器」通道，用同一份登录态重试。
struct DeepSeekWebClient: ChatClient {

    private static let defaultBase = "https://chat.deepseek.com"
    private static let completionPath = "/api/v0/chat/completion"

    private enum Transport { case direct, bridge }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            // 用 detached：即便调用方在 MainActor 上（例如设置里的「测试连接」），
            // SSE 逐行解析也不会占用主线程。
            let task = Task.detached(priority: .userInitiated) {
                do {
                    try await Self.run(request: request, continuation: continuation)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - 主流程

    private static func run(
        request: ChatRequest,
        continuation: AsyncThrowingStream<String, Error>.Continuation
    ) async throws {
        let base = try baseURL(request.baseURL)
        let key = request.sessionKey.isEmpty ? UUID().uuidString : request.sessionKey
        let started = Date()

        do {
            try await flow(transport: .direct, base: base, key: key, request: request, continuation: continuation)
        } catch {
            guard isAuthFailure(error) else { throw error }
            Perf.stamp("direct transport rejected, switching to bridge", since: started)
            try await flow(transport: .bridge, base: base, key: key, request: request, continuation: continuation)
        }
    }

    private static func isAuthFailure(_ error: Error) -> Bool {
        guard case ChatError.server(let status, let message) = error else { return false }
        if status == 401 || status == 403 { return true }
        if status == 40002 || status == 40003 { return true }
        return message.contains("登录态已失效")
    }

    private static func flow(
        transport: Transport,
        base: URL,
        key: String,
        request: ChatRequest,
        continuation: AsyncThrowingStream<String, Error>.Continuation
    ) async throws {
        var lastError: Error?
        let started = Date()
        for attempt in 0..<2 {
            if attempt > 0 { await DeepSeekSessionCache.shared.remove(key: key) }

            let session: (id: String, lastMessageID: Int?)
            if let cached = await DeepSeekSessionCache.shared.session(for: key) {
                session = cached
            } else {
                let id = try await createSession(transport: transport, base: base, request: request)
                session = (id, nil)
                await DeepSeekSessionCache.shared.save(key: key, id: id, lastMessageID: nil)
                Perf.stamp("session created", since: started)
            }

            let powHeader = try await makePowHeader(transport: transport, base: base, request: request)
            Perf.stamp("pow header ready", since: started)

            do {
                try await runCompletion(
                    transport: transport,
                    base: base,
                    session: session,
                    powHeader: powHeader,
                    key: key,
                    request: request,
                    continuation: continuation
                )
                return
            } catch {
                lastError = error
                guard attempt == 0, isSessionFailure(error) else { throw error }
            }
        }
        throw lastError ?? ChatError.emptyStream
    }

    private static func isSessionFailure(_ error: Error) -> Bool {
        guard case ChatError.server(let status, let message) = error else { return false }
        if status == 422 { return true }
        let keywords = ["CHAT_SESSION", "chat_session", "message id", "MESSAGE_ID", "会话"]
        return keywords.contains { message.contains($0) }
    }

    // MARK: - 建会话

    private static func createSession(
        transport: Transport,
        base: URL,
        request: ChatRequest
    ) async throws -> String {
        let object = try await postJSON(
            transport: transport,
            base: base,
            path: "/api/v0/chat_session/create",
            body: [String: Any](),
            request: request
        )
        try checkEnvelope(object)

        guard let body = object["data"] as? [String: Any],
              let biz = body["biz_data"] as? [String: Any] else {
            throw ChatError.server(status: 200, message: "会话接口返回缺少 biz_data")
        }
        if let session = biz["chat_session"] as? [String: Any], let id = session["id"] as? String {
            return id
        }
        if let id = biz["id"] as? String { return id }
        throw ChatError.server(status: 200, message: "会话接口返回缺少 chat_session.id")
    }

    // MARK: - PoW

    private static func makePowHeader(
        transport: Transport,
        base: URL,
        request: ChatRequest
    ) async throws -> String {
        // 挑战接口偶尔会被限流 / 返回空 biz_data，重试一次再报错。
        var challenge: [String: Any]?
        var lastRaw = ""
        for attempt in 0..<2 {
            let object = try await postJSON(
                transport: transport,
                base: base,
                path: "/api/v0/chat/create_pow_challenge",
                body: ["target_path": completionPath],
                request: request
            )
            if let raw = try? JSONSerialization.data(withJSONObject: object),
               let text = String(data: raw, encoding: .utf8) {
                lastRaw = String(text.prefix(320))
            }
            if let code = object["code"] as? Int, code != 0 {
                throw ChatError.server(status: 200, message: describe(object, status: 200))
            }
            challenge = extractChallenge(object)
            if challenge != nil { break }
            if attempt == 0 { try? await Task.sleep(for: .milliseconds(900)) }
        }
        guard let challenge else {
            // 把服务端原样返回的内容带上，方便判断到底是限流、风控还是接口改版。
            throw ChatError.server(
                status: 200,
                message: "PoW 挑战返回格式不符（服务端原文：\(lastRaw.isEmpty ? "空" : lastRaw)）"
            )
        }

        let algorithm = challenge["algorithm"] as? String ?? ""
        guard algorithm == "DeepSeekHashV1" else {
            throw ChatError.server(status: 200, message: "不支持的 PoW 算法：\(algorithm)")
        }
        guard let challengeHex = challenge["challenge"] as? String,
              let salt = challenge["salt"] as? String,
              let difficulty = challenge["difficulty"] as? Int,
              let target = Data(hexString: challengeHex) else {
            throw ChatError.server(status: 200, message: "PoW 挑战缺少字段或 challenge 非法")
        }
        let expireAt = (challenge["expire_at"] as? Int) ?? 0
        let targetBytes = [UInt8](target)

        // 最坏 difficulty 次哈希（≈14.4 万，百毫秒级），放后台线程。
        let powStarted = Date()
        let answer: Int? = await Task.detached(priority: .userInitiated) {
            DeepSeekHash.solve(
                salt: salt,
                expireAt: expireAt,
                challenge: targetBytes,
                difficulty: difficulty
            )
        }.value
        if Perf.enabled {
            Perf.log(String(format: "[perf] pow solve %.2fs (difficulty=%d, answer=%@)",
                            Date().timeIntervalSince(powStarted), difficulty,
                            answer.map(String.init) ?? "nil"))
        }

        guard let answer else {
            throw ChatError.server(status: 200, message: "PoW 求解失败（difficulty=\(difficulty)）")
        }

        let payload: [String: Any] = [
            "algorithm": algorithm,
            "challenge": challengeHex,
            "salt": salt,
            "answer": answer,
            "signature": challenge["signature"] as? String ?? "",
            "target_path": challenge["target_path"] as? String ?? completionPath,
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: payload) else {
            throw ChatError.server(status: 200, message: "PoW 响应编码失败")
        }
        return json.base64EncodedString()
    }

    /// 从 `{data:{biz_data:{challenge:{…}}}}` 里取出挑战对象；
    /// 兼容 `biz_data` / `challenge` 被序列化成字符串的情况。
    private static func extractChallenge(_ object: [String: Any]) -> [String: Any]? {
        var biz: [String: Any]?
        if let data = object["data"] as? [String: Any] {
            if let code = data["biz_code"] as? Int, code != 0 { return nil }
            if let value = data["biz_data"] as? [String: Any] {
                biz = value
            } else if let text = data["biz_data"] as? String,
                      let bytes = text.data(using: .utf8),
                      let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] {
                biz = value
            }
        }
        if biz == nil { biz = object["data"] as? [String: Any] }
        guard let biz else { return nil }

        if let challenge = biz["challenge"] as? [String: Any] {
            return challenge["algorithm"] != nil ? challenge : nil
        }
        if let text = biz["challenge"] as? String,
           let bytes = text.data(using: .utf8),
           let value = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] {
            return value
        }
        // 少数版本直接把算法字段摊平在 biz_data 里
        return biz["algorithm"] != nil ? biz : nil
    }

    // MARK: - 对话

    private static func runCompletion(
        transport: Transport,
        base: URL,
        session: (id: String, lastMessageID: Int?),
        powHeader: String,
        key: String,
        request: ChatRequest,
        continuation: AsyncThrowingStream<String, Error>.Continuation
    ) async throws {
        var parser = DeepSeekStreamParser(thinkingEnabled: request.thinking)
        let prompt = request.messages.last(where: { $0.role == .user })?.text ?? ""

        var body: [String: Any] = [
            "stream": true,
            "chat_session_id": session.id,
            "parent_message_id": (session.lastMessageID as Any?) ?? NSNull(),
            "model_type": supportedModelType(request.model),
            "prompt": prompt,
            "ref_file_ids": [String](),
            "thinking_enabled": request.thinking,
            "search_enabled": request.search,
            "preempt": false,
        ]
        if request.model == "expert" { body["model_type"] = "expert" }
        if Perf.enabled {
            Perf.log("[deepseek] thinking=\(request.thinking) search=\(request.search)")
        }

        var got = false
        var collector = SearchReferenceCollector()

        func consume(event: String?, data: String, status: Int) throws {
            guard let object = SSE.jsonObject(data) else { return }
            let deltas = parser.handle(event: event, json: object)
            if let failure = parser.failure {
                throw ChatError.server(status: status, message: failure)
            }
            // 搜索结果和正文在同一条流里，但结果落在独立的 SEARCH / TOOL_SEARCH /
            // TOOL_OPEN 碎片中。先发出来源标记行，气泡在正文出现前就能显示引用块。
            for line in collector.ingest(object) where !line.isEmpty {
                continuation.yield(line)
            }
            for delta in deltas where !delta.isEmpty {
                got = true
                continuation.yield(delta)
            }
        }

        switch transport {
        case .direct:
            var urlRequest = URLRequest(url: base.appendingPathComponent("api/v0/chat/completion"))
            urlRequest.httpMethod = "POST"
            urlRequest.timeoutInterval = 180
            applyHeaders(&urlRequest, request: request)
            urlRequest.setValue(powHeader, forHTTPHeaderField: "x-ds-pow-response")
            // SSE 必须不压缩：gzip 解压器会攒够一整块才交给上层，看起来就是「一次性吐出」。
            urlRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
            urlRequest.applyCapturedHeaders(request.extraHeaders)

            let (bytes, response) = try await URLSession.shared.bytes(for: urlRequest)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let contentType = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") ?? ""
            if Perf.enabled { Perf.log("[perf] completion headers status=\(status)") }

            guard (200..<300).contains(status) else {
                let detail = await HTTPErrorReader.read(bytes)
                throw ChatError.server(status: status, message: detail + hint(status: status))
            }
            if !contentType.contains("event-stream") {
                var data = Data()
                for try await byte in bytes {
                    data.append(byte)
                    if data.count > 16_384 { break }
                }
                throw ChatError.server(status: status, message: describe(data, status: status))
            }

            var eventName: String?
            for try await line in bytes.lines {
                if line.hasPrefix("event:") {
                    eventName = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                    continue
                }
                if line.isEmpty { continue }
                guard let payload = SSE.payload(from: line), !payload.isEmpty else { continue }
                if payload == "[DONE]" { break }
                try consume(event: eventName, data: payload, status: status)
                eventName = nil
            }

        case .bridge:
            var headers = bridgeHeaders(request)
            headers["x-ds-pow-response"] = powHeader

            let origin = base.originString
            let stream = await WebBridge.shared.stream(
                origin: origin,
                path: "/api/v0/chat/completion",
                body: body,
                headers: headers
            )
            for try await event in stream {
                try consume(event: event.event, data: event.data, status: 200)
            }
        }

        if let messageID = parser.responseMessageID {
            await DeepSeekSessionCache.shared.save(
                key: key,
                id: session.id,
                lastMessageID: messageID
            )
        }
        if !got {
            throw ChatError.server(status: 200, message: "服务没有返回正文内容（流已结束）")
        }
        continuation.finish()
    }

    // MARK: - 传输

    private static func postJSON(
        transport: Transport,
        base: URL,
        path: String,
        body: Any,
        request: ChatRequest
    ) async throws -> [String: Any] {
        switch transport {
        case .direct:
            var urlRequest = URLRequest(url: base.appendingPathComponent(String(path.dropFirst())))
            urlRequest.httpMethod = "POST"
            urlRequest.timeoutInterval = 30
            applyHeaders(&urlRequest, request: request)
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
            urlRequest.applyCapturedHeaders(request.extraHeaders)

            let (data, response) = try await URLSession.shared.data(for: urlRequest)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard (200..<300).contains(status) else {
                throw ChatError.server(status: status, message: describe(data, status: status))
            }
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ChatError.server(status: status, message: "接口返回了非 JSON 内容")
            }
            return object

        case .bridge:
            let origin = base.originString
            return try await WebBridge.shared.postJSON(
                origin: origin,
                path: path,
                body: body,
                headers: bridgeHeaders(request)
            )
        }
    }

    private static func bridgeHeaders(_ request: ChatRequest) -> [String: String] {
        var headers = request.extraHeaders
        headers["Authorization"] = "Bearer \(request.token)"
        if !request.cookies.isEmpty { headers["Cookie"] = request.cookies }
        return headers
    }

    private static func supportedModelType(_ raw: String) -> String {
        raw == "expert" ? "expert" : "default"
    }

    // MARK: - 工具

    private static func baseURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed.isEmpty ? defaultBase : trimmed) else {
            throw ChatError.invalidURL(raw)
        }
        return url
    }

    private static func applyHeaders(_ request: inout URLRequest, request chat: ChatRequest) {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(chat.token)", forHTTPHeaderField: "Authorization")
        request.setValue("https://chat.deepseek.com", forHTTPHeaderField: "Origin")
        request.setValue("https://chat.deepseek.com/", forHTTPHeaderField: "Referer")
        request.setValue("zh_CN", forHTTPHeaderField: "x-client-locale")
        request.setValue("web", forHTTPHeaderField: "x-client-platform")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
            + "(KHTML, like Gecko) Version/26.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )

        let cookies = chat.cookies.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cookies.isEmpty {
            request.setValue(cookies, forHTTPHeaderField: "Cookie")
        }
    }

    private static func checkEnvelope(_ object: [String: Any]) throws {
        if let code = object["code"] as? Int, code != 0 {
            throw ChatError.server(status: 200, message: describe(object, status: 200))
        }
        if let data = object["data"] as? [String: Any],
           let bizCode = data["biz_code"] as? Int, bizCode != 0 {
            let message = data["biz_msg"] as? String ?? "未知业务错误"
            throw ChatError.server(status: 200, message: "code=\(bizCode) \(message)")
        }
    }

    private static func describe(_ data: Data, status: Int) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return describe(object, status: status)
        }
        let text = String(decoding: data.prefix(400), as: UTF8.self)
        return text.isEmpty ? "空响应" : text
    }

    private static func describe(_ object: [String: Any], status: Int) -> String {
        if let detail = object["detail"] as? [[String: Any]],
           let first = detail.first {
            let location = (first["loc"] as? [Any])?.map { "\($0)" }.joined(separator: ".") ?? "body"
            return "参数校验失败（\(location)）：\(first["msg"] as? String ?? "")"
        }
        if let data = object["data"] as? [String: Any],
           let bizCode = data["biz_code"] as? Int, bizCode != 0 {
            let bizMessage = data["biz_msg"] as? String ?? ""
            switch bizCode {
            case 1: return "会话已失效（\(bizMessage)），正在重建会话"
            case 2: return "账号或密码错误（\(bizMessage)）"
            case 5: return "空会话无法设置标题（\(bizMessage)）"
            case 26: return "消息 ID 无效（\(bizMessage)）"
            default: return "biz_code=\(bizCode) \(bizMessage)"
            }
        }
        let code = object["code"] as? Int ?? -1
        let message = object["msg"] as? String ?? object["message"] as? String ?? "未知错误"
        switch code {
        case 40002, 40003:
            return "登录态已失效（\(message)）：请到设置里点「用浏览器登录」重新登录一次"
        case 40301:
            return "INVALID_POW_RESPONSE（PoW 未被接受，可能算法版本又变了）"
        default:
            return "code=\(code) \(message)" + hint(status: status)
        }
    }

    private static func hint(status: Int) -> String {
        switch status {
        case 401, 403: return "（被风控/鉴权拦截：重新用浏览器登录一次，让 Cookie 一起更新）"
        case 429: return "（触发限流：稍后再试，或重新登录刷新 Cookie）"
        default: return ""
        }
    }
}

// MARK: - 会话缓存

/// 会话 ID 与最后一条消息 ID 的缓存（DeepSeek 侧保存上下文，这里只记指针）。
actor DeepSeekSessionCache {

    static let shared = DeepSeekSessionCache()

    private struct Entry {
        var id: String
        var lastMessageID: Int?
    }

    private var storage: [String: Entry] = [:]

    func session(for key: String) -> (id: String, lastMessageID: Int?)? {
        guard let entry = storage[key] else { return nil }
        return (entry.id, entry.lastMessageID)
    }

    func save(key: String, id: String, lastMessageID: Int?) {
        storage[key] = Entry(id: id, lastMessageID: lastMessageID)
    }

    func remove(key: String) {
        storage[key] = nil
    }
}

// MARK: - SSE 解析

/// DeepSeek 的流是 JSON-Patch 风格：靠 `p`（路径）+ `o`（操作）+ `v`（值）传达增量。
/// 正文在 `response/fragments/-1/content`（`-1` = 最后一个 fragment）。
struct DeepSeekStreamParser {

    /// `ready` 事件里的响应消息 ID，续聊时作为 `parent_message_id`。
    private(set) var responseMessageID: Int?
    /// `hint` 事件里的错误（此时应中断流）。
    private(set) var failure: String?

    private let thinkingEnabled: Bool
    private var currentPath: String?
    /// 当前 `fragments` 末位元素的类型（THINK / RESPONSE）。
    /// 关键：思考与正文用的是**同一条**路径，只能靠最近一次快照 / 新增 fragment 的 type 区分。
    private var lastFragmentType = "RESPONSE"
    private var emittedThinking = false
    private var emittedResponse = false
    private var closedThinking = false

    init(thinkingEnabled: Bool) {
        self.thinkingEnabled = thinkingEnabled
    }

    mutating func handle(event: String?, json: [String: Any]) -> [String] {
        if event == "ready" {
            if let id = json["response_message_id"] as? Int { responseMessageID = id }
            return []
        }
        if event == "hint" {
            if (json["type"] as? String ?? "") == "error" {
                failure = json["content"] as? String ?? "服务端返回错误"
            }
            return []
        }

        // 1) JSON-Patch：有显式路径
        if let path = json["p"] as? String {
            currentPath = path

            if let fragments = json["v"] as? [[String: Any]] {
                var output: [String] = []
                for fragment in fragments {
                    let type = fragment["type"] as? String ?? "RESPONSE"
                    lastFragmentType = type
                    if let content = fragment["content"] as? String, !content.isEmpty {
                        output.append(contentsOf: emit(content, type: type))
                    }
                }
                return output
            }

            if let text = json["v"] as? String {
                return emit(text, path: path, type: lastFragmentType)
            }
            return []
        }

        // 2) 裸值：延续上一个路径继续追加
        if let text = json["v"] as? String {
            guard let path = currentPath else { return [] }
            return emit(text, path: path, type: lastFragmentType)
        }

        // 3) 快照：{"v": {"response": {..., "fragments": [...]}}}
        // 快照是**全量重放**：服务端每次都把从头到尾的所有 fragments 再发一遍。
        // 已经发出过的内容绝不能发第二遍，否则思考会重复进 thinking，
        // 搜索进度文本还会在正文已开始后被误判成 RESPONSE 灌进消息正文。
        if let value = json["v"] as? [String: Any],
           let response = value["response"] as? [String: Any] {
            var output: [String] = []
            if let fragments = response["fragments"] as? [[String: Any]] {
                for fragment in fragments {
                    let type = fragment["type"] as? String ?? "RESPONSE"
                    lastFragmentType = type
                    guard let content = fragment["content"] as? String, !content.isEmpty else { continue }
                    if type == "RESPONSE" && emittedResponse { continue }
                    if type == "THINK" && emittedThinking { continue }
                    if Self.isToolFragment(type) { continue }
                    output.append(contentsOf: emit(content, type: type))
                }
            } else if let content = response["content"] as? String, !content.isEmpty {
                lastFragmentType = "RESPONSE"
                if !emittedResponse {
                    output.append(contentsOf: emit(content, type: "RESPONSE"))
                }
            }
            return output
        }

        return []
    }

    private mutating func emit(_ text: String, path: String = "", type: String? = nil) -> [String] {
        guard !text.isEmpty else { return [] }

        var resolvedType = type ?? (path.contains("thinking") ? "THINK" : "RESPONSE")
        if path.hasSuffix("thinking_content") { resolvedType = "THINK" }

        // 联网搜索时会出现 SEARCH / TOOL_SEARCH / TOOL_OPEN 碎片，其 content 是
        // 结果 JSON 或中文进度描述（「搜索到 22 个网页后显示…」），都不是回答正文。
        // 真正的正文总是以新增的 RESPONSE 碎片到来，所以工具碎片的一切文本一律吞掉，
        // 不给「快照重放/多轮搜索中途」把它们误判成正文留任何通道。
        if Self.isToolFragment(resolvedType) {
            return []
        }

        if resolvedType == "THINK" {
            guard thinkingEnabled else { return [] }
            // 思考不再以引用块混进正文（会污染消息），改用开/关标记随流传输，
            // 由 StreamingBuffer 分离到 ChatMessage.thinking 单独展示。
            var output: [String] = []
            if !emittedThinking {
                emittedThinking = true
                output.append(StreamMarkers.thinkOn)
            }
            output.append(text)
            return output
        }

        let isContentPath = path.isEmpty
            || path.hasSuffix("fragments/-1/content")
            || path.hasSuffix("response/content")
            || path.hasSuffix("fragments")
        guard isContentPath else { return [] }

        var output: [String] = []
        if emittedThinking && !closedThinking {
            closedThinking = true
            output.append(StreamMarkers.thinkOff)
        }
        emittedResponse = true
        output.append(text)
        return output
    }

    private static func isToolFragment(_ type: String) -> Bool {
        let upper = type.uppercased()
        return upper.hasPrefix("TOOL") || upper.contains("SEARCH")
    }
}
