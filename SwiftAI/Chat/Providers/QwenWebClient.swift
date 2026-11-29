import Foundation

/// 直连通义千问网页版（消费端账号）。
///
/// 两条通道，优先直连，401/403 时自动切到「已登录浏览器」：
/// - **直连**：`POST https://chat.qwen.ai/api/chat/completions`，凭据是登录后的
///   `tongyi_sso_ticket`（Bearer）+ 整串 Cookie；
/// - **浏览器通道**：在已登录的隐藏 WKWebView 里 `fetch` 同一个接口，
///   用的是同一份登录态与浏览器环境，因此即使接口加了按请求签名也不会被拒。
struct QwenWebClient: ChatClient {

    private static let defaultBase = "https://chat.qwen.ai"
    private static let chatPath = "/api/v2/chat/completions"
    private static let defaultModel = "qwen3.7-plus"

    private enum Transport { case direct, bridge }

    /// 把最终冒泡给用户的错误翻译成人话：风控 punish、网关黑洞这些形态
    /// 服务端返回的是 200 + JSON 或一长串原始报文，直接显示没有可读性。
    static func humanized(_ error: Error) -> Error {
        guard case ChatError.server(let status, let message) = error else { return error }
        if message.contains("自动续期超时") || message.contains("自动续期失败") {
            return ChatError.server(
                status: status,
                message: "千问登录态已过期，自动续期没成功。到设置里点「用浏览器登录」重新接管一次即可；"
                    + "如果 cookies 也失效了，需要重新登录 chat.qwen.ai。"
            )
        }
        let riskKeywords = ["FAIL_SYS_USER_VALIDATE", "RGV587", "punish", "captcha", "x5sec"]
        if riskKeywords.contains(where: { message.localizedCaseInsensitiveContains($0) }) {
            return ChatError.server(
                status: status,
                message: "千问风控拦截（需要过一次验证码）：短时间内请求太频繁或环境变了。"
                    + "用浏览器打开 chat.qwen.ai 发一句话过掉验证，或到设置里点「用浏览器登录」重新接管；稍等几分钟再试也可以。"
            )
        }
        if message.localizedCaseInsensitiveContains("time-out") || message.contains("504") {
            return ChatError.server(
                status: status,
                message: "千问网关超时（请求被挂起没响应）：到设置里点「用浏览器登录」，登录后发一句话抓真实请求，再点「验证并接管」。"
            )
        }
        return error
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            // 用 detached：即便调用方在 MainActor 上（例如设置里的「测试连接」），
            // SSE 逐行解析也不会占用主线程。
            let task = Task.detached(priority: .userInitiated) {
                do {
                    try await Self.run(request: request, continuation: continuation)
                } catch {
                    continuation.finish(throwing: Self.humanized(error))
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
        let t0 = Date()
        func mark(_ label: String) {
            Perf.log(String(format: "[qwen.t] %@ +%.3fs", label, Date().timeIntervalSince(t0)))
        }
        mark("run 开始")
        let base = try baseURL(request.baseURL)
        var request = request
        let key = request.sessionKey.isEmpty ? UUID().uuidString : request.sessionKey
        let cached = await QwenSessionCache.shared.chatID(for: key) ?? ""
        mark(cached.isEmpty ? "会话缓存未命中(将建会话)" : "会话缓存命中")
        // 网页的真实流程是：先 POST /api/v2/chats/new 建会话，
        // 再把 chat_id 作为 URL query 发给 /api/v2/chat/completions。
        // 少了这个 query，服务端会返回 "Field 'query -> chat_id': Field required"。
        var chatID = cached.isEmpty ? "" : cached
        var payload: [String: Any] = [:]

        // 两类可自愈的失败，各给一次重试机会：
        // - token 过期：隐藏 WebView 重载页面静默续期，拿到新 token 原样重发；
        // - 会话不存在（CHAT_NOT_FOUND）：丢弃缓存的 chatId 重建会话再发。
        var didRenewToken = false
        var didRecreateChat = false
        while true {
            do {
                if chatID.isEmpty {
                    chatID = try await ensureChatID(request: request, base: base, key: key)
                    mark("拿到 chatId")
                }
                if payload.isEmpty {
                    payload = makePayload(request: request, chatID: chatID)
                    mark("请求体就绪 search=\(request.search)")
                    if let first = (payload["messages"] as? [[String: Any]])?.first {
                        let type = (first["chat_type"] as? String) ?? "?"
                        let auto = (first["feature_config"] as? [String: Any])?["auto_search"] as? Bool ?? false
                        Perf.log("[qwen] chat_type=\(type) auto_search=\(auto)")
                    }
                }
                try await sendWithFallback(
                    base: base, payload: payload, request: request, key: key,
                    continuation: continuation, startedAt: t0
                )
                return
            } catch {
                if !didRenewToken, isTokenExpired(error) {
                    didRenewToken = true
                    Perf.log("[qwen] token 已过期，自动续期中…")
                    do {
                        let fresh = try await QwenTokenRefresher.shared.renew()
                        await ProviderSettingsStore.shared.renewWebCredentials(
                            token: fresh.token, cookies: fresh.cookies, for: .qwenWeb
                        )
                        request.token = fresh.token
                        if !fresh.cookies.isEmpty { request.cookies = fresh.cookies }
                        Perf.log("[qwen] 续期完成，重试本次请求")
                        continue
                    } catch {
                        Perf.log("[qwen] 自动续期失败：\(error.localizedDescription)")
                        throw Self.humanized(error)
                    }
                }
                if !didRecreateChat, isChatMissing(error) {
                    didRecreateChat = true
                    Perf.log("[qwen] 会话已失效，重建会话后重试")
                    await QwenSessionCache.shared.remove(key: key)
                    chatID = ""
                    payload = [:]
                    continue
                }
                throw Self.humanized(error)
            }
        }
    }

    /// token 过期：Bearer 寿命约 15 分钟，表现为 401 或 200 + `unauthorized` JSON。
    private static func isTokenExpired(_ error: Error) -> Bool {
        guard case ChatError.server(_, let message) = error else { return false }
        let keywords = [
            "Token has expired", "please log in again", "unauthorized",
            "登录态失效", "session has expired",
        ]
        return keywords.contains { message.localizedCaseInsensitiveContains($0) }
    }

    /// 缓存的 chatId 在服务端已不存在（在网页上删了对话、或换号后残留）。
    private static func isChatMissing(_ error: Error) -> Bool {
        guard case ChatError.server(_, let message) = error else { return false }
        let keywords = ["CHAT_NOT_FOUND", "此对话已删除", "chat not found"]
        return keywords.contains { message.localizedCaseInsensitiveContains($0) }
    }

    /// 选路与 DeepSeek 相同的原则：
    /// - 有抓包模板 → 直连优先。URLSession 的字节流是逐块平滑到达的，
    ///   浏览器通道则受页面心跳影响、观感一阵一阵；直连被拒时再回浏览器。
    /// - 没有模板 → 直连几乎必然被 WAF 黑洞（504 挂半分钟），浏览器通道优先。
    /// 记住「上一次真正跑通的通道」，下次直接用它。
    ///
    /// 之前每次都是「按模板有无决定首选，失败了再换另一条」：直连被阿里网关黑洞时
    /// 要等一次超时才切桥接，用户看到的就是「先卡十几秒才出字」。
    private enum TransportMemory {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var value: Transport?

        static func get() -> Transport? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        static func set(_ transport: Transport) {
            lock.lock()
            value = transport
            lock.unlock()
        }
    }

    private static func sendWithFallback(
        base: URL,
        payload: [String: Any],
        request: ChatRequest,
        key: String,
        continuation: AsyncThrowingStream<String, Error>.Continuation,
        startedAt: Date
    ) async throws {
        // 首选顺序：上次成功的通道 → 有抓包模板时直连 → 否则桥接。
        let remembered = TransportMemory.get()
        let first: Transport = remembered ?? (request.bodyTemplate != nil ? .direct : .bridge)
        let second: Transport = first == .direct ? .bridge : .direct

        do {
            try await send(transport: first, base: base, payload: payload, request: request, key: key,
                           continuation: continuation, startedAt: startedAt)
            TransportMemory.set(first)
        } catch {
            Perf.log("[qwen] \(first == .direct ? "直连" : "浏览器")通道失败，回退另一条：\(error.localizedDescription)")
            try await send(transport: second, base: base, payload: payload, request: request, key: key,
                           continuation: continuation, startedAt: startedAt)
            TransportMemory.set(second)
        }
    }

    private static func isAuthFailure(_ error: Error) -> Bool {
        guard case ChatError.server(let status, let message) = error else { return false }
        if status == 401 || status == 403 { return true }
        if status == -1 { return false }
        let keywords = ["session has expired", "token is no longer valid", "Unauthorized", "登录态"]
        return keywords.contains { message.localizedCaseInsensitiveContains($0) }
    }

    /// 直连被网关/WAF 拦下的形态。阿里 WAF 对缺风控头的请求常常不是拒绝而是
    /// 「黑洞」挂起到 504，所以这些形态也要切到浏览器通道，不能只认 401/403。
    private static func shouldFallbackToBridge(_ error: Error) -> Bool {
        if isAuthFailure(error) { return true }
        guard case ChatError.server(let status, let message) = error else { return false }
        if status == 405 || (500..<600).contains(status) { return true }
        let gatewayKeywords = ["gateway", "time-out", "timeout", "alibaba-ga", "waf"]
        return gatewayKeywords.contains { message.localizedCaseInsensitiveContains($0) }
    }

    // MARK: - 会话创建

    /// 新建一个网页会话并缓存 chatId；创建接口拿不到 id 时退回本地 UUID
    /// （服务端多数情况下也接受客户端生成的会话 id）。
    private static func ensureChatID(request: ChatRequest, base: URL, key: String) async throws -> String {
        var created = ""
        do {
            created = try await createChat(request: request, base: base)
        } catch {
            Perf.log("[qwen] 创建会话失败（改用本地 chatId）：\(error.localizedDescription)")
        }
        let chatID = created.isEmpty ? UUID().uuidString.lowercased() : created
        await QwenSessionCache.shared.save(key: key, chatID: chatID)
        return chatID
    }

    private static func createChat(request: ChatRequest, base: URL) async throws -> String {
        guard let url = URL(string: base.originString + "/api/v2/chats/new") else {
            throw ChatError.invalidURL(base.absoluteString)
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 30
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        urlRequest.setValue("Bearer \(request.token)", forHTTPHeaderField: "Authorization")
        if !request.cookies.isEmpty {
            urlRequest.setValue(request.cookies, forHTTPHeaderField: "Cookie")
        }
        urlRequest.setValue("web", forHTTPHeaderField: "source")
        urlRequest.setValue("2.1", forHTTPHeaderField: "Version")
        urlRequest.setValue(timezoneString(), forHTTPHeaderField: "Timezone")
        urlRequest.setValue("https://chat.qwen.ai", forHTTPHeaderField: "Origin")
        urlRequest.setValue("https://chat.qwen.ai/", forHTTPHeaderField: "Referer")
        urlRequest.applyCapturedHeaders(request.extraHeaders)
        // 抓包模板里的 X-Request-Id 是那一次请求的值，必须用本请求的 UUID 覆盖回去，
        // 否则每次请求都带同一个 id（服务端日志/风控都不友好）。
        urlRequest.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Id")

        let body: [String: Any] = [
            "chatId": "",
            "models": [request.model.isEmpty ? defaultModel : request.model],
            "project_id": "",
            "timestamp": Int(Date().timeIntervalSince1970 * 1000),
            // 会话本身的类型跟随联网搜索开关，和网页「开搜索后新建对话」的行为一致。
            "chat_type": request.search ? "search" : "t2t",
            "chat_mode": "normal",
        ]
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else {
            throw ChatError.server(
                status: status,
                message: String(decoding: data.prefix(300), as: UTF8.self)
            )
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ""
        }
        return findChatID(in: object) ?? ""
    }

    /// 响应里会话 id 的位置不固定（可能在 data 里、也可能叫 id），递归找一层。
    private static func findChatID(in object: [String: Any]) -> String? {
        for field in ["chatId", "chat_id", "id"] {
            if let value = object[field] as? String, !value.isEmpty { return value }
        }
        for value in object.values {
            if let nested = value as? [String: Any], let found = findChatID(in: nested) { return found }
        }
        return nil
    }

    // MARK: - 请求体

    /// 按网页真实请求（/api/v2/chat/completions）拼请求体。
    /// 网页 v2 接口靠 chatId / parentId 在服务端维护上下文，字段比 v1 多得多，
    /// 缺一个就可能 500，所以结构与抓到的模板保持一致。
    private static func makePayload(request: ChatRequest, chatID: String) -> [String: Any] {
        if let merged = payloadFromTemplate(request: request, chatID: chatID) { return merged }

        // v2 是会话制接口：上下文由服务端按 chatId/parentId 维护，
        // 每次只收一条新消息，多传会报 "Invalid input too many messages"。
        let latest = request.messages.last(where: { $0.role == .user }) ?? request.messages.last
        let chatType = request.search ? "search" : "t2t"
        let messages: [[String: Any]] = latest.map { message in
            [[
                "role": message.role.rawValue,
                "content": message.text,
                "chat_type": chatType,
                "sub_chat_type": chatType,
                "feature_config": featureConfig(request: request),
            ]]
        } ?? []
        return [
            "stream": true,
            "version": "2.1",
            "incremental_output": true,
            "chatId": chatID,
            "parentId": "",
            "chat_id": chatID,
            "chat_mode": "normal",
            "model": request.model.isEmpty ? defaultModel : request.model,
            "parent_id": NSNull(),
            "messages": messages,
            "timestamp": Int(Date().timeIntervalSince1970),
        ]
    }

    /// 服务端失败信息的可读提取。千问的形态有两种：
    /// 顶层 `{"message": ...}`，或嵌套 `{"success":false,"data":{"code":..,"details":..}}`
    /// （token 过期就是后者，不往下挖只能拿到一句"请求被拒绝"）。
    private static func errorText(from object: [String: Any]) -> String {
        if let data = object["data"] as? [String: Any] {
            let code = data["code"] as? String ?? ""
            let details = data["details"] as? String ?? ""
            if !code.isEmpty || !details.isEmpty {
                return details.isEmpty ? code : "\(code): \(details)"
            }
        }
        return (object["message"] as? String) ?? (object["code"] as? String) ?? "请求被拒绝"
    }

    /// 千问 v2 的思考由 4 个字段共同决定。只改 thinking_enabled 不管用：
    /// auto_thinking=true / thinking_mode="Auto" 会让服务端照样闷头想，
    /// 表现为「发起对话先卡 6~40 秒才出第一个字」。关思考必须整体联动关闭。
    private static func applyThinking(_ config: inout [String: Any], enabled: Bool) {
        config["thinking_enabled"] = enabled
        config["auto_thinking"] = enabled
        // 关闭思考时官方/社区实现用的是 "Disabled"（不是 "Off"）。
        // 取值不被识别时服务端可能退回 Auto，那就会白等一整轮推理才出字。
        config["thinking_mode"] = enabled ? "Auto" : "Disabled"
        if !enabled {
            config["output_schema"] = "phase"
            config["thinking_format"] = "summary"
        }
        Perf.log("[qwen] thinking=\(enabled) mode=\(enabled ? "Auto" : "Disabled")")
    }

    /// 联网搜索在千问网页版是消息级的 `chat_type`：网页里点开「联网搜索」
    /// 发的消息 chat_type 是 "search"（sub_chat_type 同步），关掉则回到 "t2t"。
    /// feature_config.auto_search 只是「让模型自动决定是否检索」的辅助开关，
    /// 只改它管不住手动搜索模式——两个都要一起动。
    private static func applySearch(_ item: inout [String: Any], enabled: Bool) {
        let chatType = enabled ? "search" : "t2t"
        item["chat_type"] = chatType
        item["sub_chat_type"] = chatType
        // 模板里的 extra.meta.subChatType 也要同步，否则服务端可能按旧类型处理。
        if var extra = item["extra"] as? [String: Any],
           var meta = extra["meta"] as? [String: Any] {
            meta["subChatType"] = chatType
            extra["meta"] = meta
            item["extra"] = extra
        }
        if var config = item["feature_config"] as? [String: Any] {
            config["auto_search"] = enabled
            item["feature_config"] = config
        }
    }

    private static func featureConfig(request: ChatRequest) -> [String: Any] {
        var config: [String: Any] = [
            "output_schema": "phase",
            "research_mode": "normal",
            "thinking_format": "summary",
            "auto_search": request.search,
        ]
        applyThinking(&config, enabled: request.thinking)
        return config
    }

    /// 以网页真实请求体为模板：字段结构原样保留，只把消息内容、chat_id、模型换掉。
    /// 服务端对字段非常敏感（多一个 / 少一个都可能 500），所以这一层比「自己拼」可靠。
    private static func payloadFromTemplate(request: ChatRequest, chatID: String) -> [String: Any]? {
        guard let template = request.bodyTemplate,
              let data = template.data(using: .utf8),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["messages"] is [[String: Any]] else {
            return nil
        }

        // 以网页真实发出的 user 消息为样本：fid / childrenIds / feature_config /
        // extra 这些字段服务端都可能校验，全部原样保留，只换角色与正文。
        var sample: [String: Any] = ["role": "user", "content": "", "chat_type": "t2t"]
        if let messages = object["messages"] as? [[String: Any]],
           let lastUser = messages.last(where: { ($0["role"] as? String) == "user" }) {
            sample = lastUser
        }

        // v2 是会话制：每次只发最后一条 user 消息，历史上下文由服务端按
        // chatId/parentId 维护。整段历史一起发会报 "Invalid input too many messages"。
        guard let latest = request.messages.last(where: { $0.role == .user }) ?? request.messages.last else {
            return nil
        }
        var item = sample
        item["role"] = latest.role.rawValue
        item["content"] = latest.text
        // 独立节点：复用模板里的 fid / 子节点会把服务端搞糊涂。
        item["fid"] = UUID().uuidString.lowercased()
        item["id"] = NSNull()
        item["parentId"] = NSNull()
        item["parent_id"] = NSNull()
        item["childrenIds"] = []
        // 联网搜索：模板可能是开着搜索时抓的，必须按开关现状整体覆写
        // （chat_type / sub_chat_type / extra.meta / auto_search 一起动）。
        applySearch(&item, enabled: request.search)
        if var config = item["feature_config"] as? [String: Any] {
            applyThinking(&config, enabled: request.thinking)
            item["feature_config"] = config
        } else {
            item["feature_config"] = featureConfig(request: request)
        }

        object["messages"] = [item]
        object["chatId"] = chatID
        object["chat_id"] = chatID
        object["parentId"] = ""
        object["parent_id"] = NSNull()
        object["stream"] = true
        // 必须为 true：抓包模板可能来自非流式请求（例如标题生成），
        // 少了它服务端会按「整段返回」处理，界面就会憋到最后一次性蹦出来。
        object["incremental_output"] = true
        object["version"] = "2.1"
        object["timestamp"] = Int(Date().timeIntervalSince1970)
        // 模型名以网页模板为准（网页正在用的那个一定可用）。
        return object
    }

    // MARK: - 发送

    private static func send(
        transport: Transport,
        base: URL,
        payload: [String: Any],
        request: ChatRequest,
        key: String,
        continuation: AsyncThrowingStream<String, Error>.Continuation,
        startedAt: Date
    ) async throws {
        // 每条流各有心跳（并行时不能用全局的）。
        let heartbeat = request.heartbeat ?? StreamHeartbeat.shared
        var got = false
        var sawFinish = false
        var gotFirstFrame = false
        var gotFirstContent = false
        /// 最近一次产出正文的时刻：连接活着但正文不再增长时用来收尾。
        var lastBodyAt = Date()
        /// 最近一次看到的阶段。千问有些帧不带 phase，缺省时应沿用上一个，
        /// 否则「检索中」的文本会被当成正文（这就是思考被污染进回答的来源）。
        var lastPhase = ""
        /// 思考区是否已经打开（用来配对开/关标记，保证思考永远进思考区）。
        var thinkingOpen = false
        /// 思考增量累加器：千问的 `extra.summary_thought.content` 是累积数组，
        /// 只把新增后缀送进思考区，思考才是逐句长出来的（而不是整段重复 N 遍）。
        var thinking = ThinkingAccumulator()
        var gotFirstThinking = false
        var collector = SearchReferenceCollector()
        var chatID = (payload["chat_id"] as? String) ?? ""
        let transportName = transport == .direct ? "直连" : "浏览器"

        func mark(_ label: String) {
            Perf.log(String(format: "[qwen.t] %@ %@ +%.3fs", transportName, label, Date().timeIntervalSince(startedAt)))
        }
        var frameSeq = 0
        /// 只有开了流日志 / 指定了 SSE dump 才逐帧格式化诊断串。
        let wantsFrameDump = Perf.enabled || (Diag.value("SWIFTAI_SSE_DUMP")?.isEmpty == false)

        /// 往思考区追加（自动补开标记）。
        func pushThinking(_ text: String) {
            guard request.thinking, !text.isEmpty else { return }
            var out = ""
            if !thinkingOpen {
                thinkingOpen = true
                out += StreamMarkers.thinkOn
            }
            out += text
            got = true
            continuation.yield(out)
        }

        /// 思考内容的增量推送：`full` 是「服务端此刻的完整思考文本」。
        func streamThinking(_ full: String) {
            guard request.thinking, !full.isEmpty else { return }
            guard let suffix = thinking.consume(full) else { return }
            if !gotFirstThinking {
                gotFirstThinking = true
                mark("首个思考字节")
            }
            pushThinking(suffix)
        }

        /// 关闭思考区（正文开始前必须调用，标记才能配对）。
        func closeThinking() {
            guard thinkingOpen else { return }
            thinkingOpen = false
            continuation.yield(StreamMarkers.thinkOff)
        }

        /// 诊断：把每帧的 phase/status/正文长度打到 SSE_DUMP（SWIFTAI_STREAM_LOG 下也进 Perf）。
        func dumpFrame(_ object: [String: Any]) {
            frameSeq += 1
            let delta = (object["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any]
            let phase = delta?["phase"] as? String ?? ""
            let status = delta?["status"] as? String ?? ""
            let content = delta?["content"] as? String ?? ""
            let extraKeys = (delta?["extra"] as? [String: Any])?.keys.sorted().joined(separator: ",") ?? ""
            let label = String(format: "#%d +%.2fs phase=%@ status=%@ len=%d extra=[%@]",
                               frameSeq, Date().timeIntervalSince(startedAt), phase, status, content.count, extraKeys)
            Perf.log("[qwen.f] " + label)
            if let path = Diag.value("SWIFTAI_SSE_DUMP"), !path.isEmpty {
                let url = URL(fileURLWithPath: path)
                let line = label + "\n"
                if let h = try? FileHandle(forWritingTo: url) {
                    h.seekToEndOfFile(); try? h.write(contentsOf: Data(line.utf8)); try? h.close()
                } else { try? Data(line.utf8).write(to: url) }
            }
        }

        func consume(_ object: [String: Any], status: Int, mayContainSources: Bool) throws {
            // 任何一帧都算「服务端还活着」（含检索/思考帧），供看门狗判断是否真卡死。
            heartbeat.touch()
            if !gotFirstFrame {
                gotFirstFrame = true
                mark("首个 SSE 帧")
            }
            if wantsFrameDump { dumpFrame(object) }
            // 千问联网时的搜索结果可能落在 extra / search_results / web_pages 等任意层级，
            // 递归扫描整帧抓出带 url + 标题的来源，随流发出结构化标记行。
            // 只有这一帧确实带 url 时才扫：正文帧占绝大多数，逐帧递归整棵树纯属浪费。
            if mayContainSources {
                for line in collector.ingest(object) where !line.isEmpty {
                    continuation.yield(line)
                }
            }
            // v2 响应里会话 id 可能叫 chatId 也可能叫 chat_id。
            for field in ["chat_id", "chatId"] {
                if let id = object[field] as? String, !id.isEmpty, id != chatID {
                    chatID = id
                    Task { await QwenSessionCache.shared.save(key: key, chatID: id) }
                    break
                }
            }
            if object["success"] as? Bool == false {
                throw ChatError.server(status: status, message: Self.errorText(from: object))
            }

            // v2 的正文位置可能随返回阶段变化：优先 choices[].delta.content，
            // 再退到 message.content / output.text / 顶层 content。
            var content: String?
            var phase = ""
            var statusText = ""
            if let choices = object["choices"] as? [[String: Any]], let first = choices.first {
                if let delta = first["delta"] as? [String: Any] {
                    content = delta["content"] as? String
                    phase = delta["phase"] as? String ?? ""
                    statusText = delta["status"] as? String ?? ""
                }
                if content == nil, let message = first["message"] as? [String: Any] {
                    content = message["content"] as? String
                    if phase.isEmpty { phase = message["phase"] as? String ?? "" }
                }
            }

            // answer 阶段的 finished 帧就是全文结束；服务端发完它可能不关流，
            // 必须自己识别并跳出循环，否则界面会一直转圈。
            if phase == "answer", statusText == "finished" {
                sawFinish = true
            }
            if content == nil, let output = object["output"] as? [String: Any] {
                content = output["text"] as? String
            }
            if content == nil { content = object["content"] as? String }
            if phase.isEmpty { phase = object["phase"] as? String ?? "" }

            // 缺省 phase 的帧沿用上一个阶段：千问的检索 / 思考帧并不总是带 phase，
            // 按「不知道就是正文」处理正是之前思考泄漏进回答的原因。
            if !phase.isEmpty { lastPhase = phase }
            let stage = phase.isEmpty ? lastPhase : phase

            // 1) 思考摘要：**只进思考区**，一个字都不许落到正文。
            //    千问在联网检索时会把「检索计划 / 参考了哪些网页」塞在这个阶段。
            if QwenPhase.isThinking(stage) {
                guard request.thinking else { return }
                if let summary = QwenPhase.thinkingSummary(in: object) {
                    streamThinking(summary)
                } else if let content, !content.isEmpty {
                    // 少数版本把思考文字放在 content 里（增量），拼到已发内容后面再 diff。
                    streamThinking(thinking.sent + content)
                }
                // thinking 阶段的 finished 帧：思考结束，立刻收拢思考区。
                if statusText == "finished" { closeThinking() }
                return
            }

            // 2) 检索 / 工具调用阶段：结果与过程描述都不是回答，整段丢弃。
            if QwenPhase.isTool(stage) { return }

            // 3) 真正的回答：只有到这里才允许进正文；先把思考区关掉。
            if let content, !content.isEmpty, QwenPhase.isAnswer(stage) {
                if !gotFirstContent {
                    gotFirstContent = true
                    mark("首个正文字节(phase=\(stage))")
                }
                closeThinking()
                got = true
                lastBodyAt = Date()
                continuation.yield(content)
            }
        }

        switch transport {
        case .direct:
            let escaped = chatID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? chatID
            let endpoint = URL(string: base.originString + chatPath + "?chat_id=" + escaped)
                ?? base.appendingPathComponent("api/v2/chat/completions")
            var urlRequest = URLRequest(url: endpoint)
            urlRequest.httpMethod = "POST"
            urlRequest.timeoutInterval = 180
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            urlRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            urlRequest.setValue("Bearer \(request.token)", forHTTPHeaderField: "Authorization")
            urlRequest.setValue("web", forHTTPHeaderField: "source")
            urlRequest.setValue("2.1", forHTTPHeaderField: "Version")
            urlRequest.setValue("no", forHTTPHeaderField: "X-Accel-Buffering")
            urlRequest.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Id")
            urlRequest.setValue(timezoneString(), forHTTPHeaderField: "Timezone")
            urlRequest.setValue("https://chat.qwen.ai", forHTTPHeaderField: "Origin")
            urlRequest.setValue("https://chat.qwen.ai/", forHTTPHeaderField: "Referer")
            urlRequest.setValue(
                "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
                + "(KHTML, like Gecko) Version/26.0 Safari/605.1.15",
                forHTTPHeaderField: "User-Agent"
            )
            let cookies = request.cookies.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cookies.isEmpty {
                urlRequest.setValue(cookies, forHTTPHeaderField: "Cookie")
            }
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: payload)
            // 网页真实请求里的 bx-ua / bx-v / bx-umidtoken 等风控头靠这一层补上；
            // 缺了它们直连会被阿里网关黑洞到 504。
            urlRequest.applyCapturedHeaders(request.extraHeaders)
            // 同上：风控头接管之后，X-Request-Id 要换回本请求的 UUID。
            urlRequest.setValue(UUID().uuidString, forHTTPHeaderField: "X-Request-Id")

            // 只在「等响应头」这一步限时：直连被黑洞时 25 秒就切桥接，
            // 而不是按 URLRequest 的 180 秒空闲超时干等（那就是用户说的「先卡十几秒」）。
            let (bytes, response) = try await FirstByteTimeout.run(seconds: 25) {
                try await URLSession.shared.bytes(for: urlRequest)
            }
            mark("收到 HTTP 响应头")
            guard let http = response as? HTTPURLResponse else {
                throw ChatError.server(status: -1, message: "响应格式异常")
            }
            guard (200..<300).contains(http.statusCode) else {
                let detail = await HTTPErrorReader.read(bytes)
                throw ChatError.server(
                    status: http.statusCode,
                    message: friendly(status: http.statusCode, detail: detail)
                )
            }
            let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? ""
            if !contentType.contains("event-stream") {
                let detail = await HTTPErrorReader.read(bytes)
                throw ChatError.server(
                    status: http.statusCode,
                    message: friendly(status: http.statusCode, detail: detail)
                )
            }

            for try await line in bytes.lines {
                guard let payloadText = SSE.payload(from: line), !payloadText.isEmpty else { continue }
                if payloadText == "[DONE]" { break }
                guard let object = SSE.jsonObject(payloadText) else { continue }
                try consume(object, status: http.statusCode, mayContainSources: payloadText.contains("url"))
                if sawFinish { break }
                // 联网搜索时千问会一直推 content 为空的心跳帧、从不发 finished：
                // 正文已经 25 秒没长过就当作结束，别让界面永远转圈。
                if gotFirstContent, Date().timeIntervalSince(lastBodyAt) > 45 {
                    mark("正文静默 45s，主动收尾")
                    StreamLog.note("qwen direct: 正文静默 45s 收尾 frames=\(heartbeat.frameCount)")
                    break
                }
            }

        case .bridge:
            var headers = request.extraHeaders
            // Cookie 由同源浏览器自动带（含 HttpOnly），手动设反而会被浏览器拒绝。
            if !request.token.isEmpty { headers["Authorization"] = "Bearer \(request.token)" }
            headers.removeValue(forKey: "Cookie")
            // 模板里的静态 X-Request-Id 换成本请求的 UUID。
            headers["X-Request-Id"] = UUID().uuidString

            let origin = base.originString
            let escaped = chatID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? chatID
            var loadAttempt = 0
            while true {
                do {
                    let stream = await WebBridge.shared.stream(
                        origin: origin,
                        path: chatPath + "?chat_id=" + escaped,
                        body: payload,
                        headers: headers
                    )
                    for try await event in stream {
                        guard let object = SSE.jsonObject(event.data) else { continue }
                        try consume(object, status: 200, mayContainSources: event.data.contains("url"))
                        if sawFinish { break }
                        if gotFirstContent, Date().timeIntervalSince(lastBodyAt) > 45 {
                            mark("正文静默 45s，主动收尾")
                            StreamLog.note("qwen bridge: 正文静默 45s 收尾 frames=\(heartbeat.frameCount)")
                            break
                        }
                    }
                    break
                } catch {
                    let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    let browserFailure = Self.looksLikeBrowserLoadFailure(text)
                    // 一个字都没收到 + 浏览器侧失败：多半是隐藏 WebView 的页面被回收 /
                    // 被导航走，导致 fetch 变成跨域空页面（`TypeError: Load failed`）。
                    // 重新加载站点页面后重试一次，这类失败基本上一次就好。
                    if browserFailure, !got, loadAttempt == 0 {
                        loadAttempt += 1
                        mark("页面加载失败，重载站点后重试")
                        StreamLog.note("qwen bridge: \(text.prefix(60))，重载站点重试")
                        await WebBridge.shared.invalidatePage(origin: origin)
                        continue
                    }
                    if browserFailure {
                        throw ChatError.server(
                            status: -1,
                            message: "浏览器通道加载失败（\(text)）。已重载 Qwen 页面重试仍失败——"
                                + "检查网络，或到设置里重新登录 Qwen。"
                        )
                    }
                    throw error
                }
            }
        }

        if !got {
            throw ChatError.server(status: -1, message: "服务没有返回正文内容（可能模型名不可用）")
        }
        mark("流结束")
        continuation.finish()
    }

    /// 浏览器侧（fetch 直接 reject）的失败：跟风控/参数无关，重载页面有意义。
    private static func looksLikeBrowserLoadFailure(_ text: String) -> Bool {
        let lower = text.lowercased()
        let keys = ["load failed", "typeerror", "网络连接已中断", "the network connection was lost",
                    "could not connect", "not connected", "timed out"]
        return keys.contains { lower.contains($0) }
    }

    /// 把服务端错误翻译成「下一步该做什么」。
    private static func friendly(status: Int, detail: String) -> String {
        if status == 500 {
            return detail + "（登录态是好的，这次是请求体被拒：到设置里点「用浏览器登录」，"
                + "在窗口里发一句话，让它抓到网页真实的请求体，再点「验证并接管」）"
        }
        if status == 504 || status == 405 {
            return detail + "（请求被阿里网关拦下：千问需要网页端的风控头。到设置里点「用浏览器登录」，"
                + "登录后随便发一句话让它抓真实请求，再点「验证并接管」）"
        }
        if status == 401 || status == 403 {
            return detail + "（登录态失效：点「用浏览器登录」重新登录一次）"
        }
        return detail
    }

    private static func baseURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed.isEmpty ? defaultBase : trimmed) else {
            throw ChatError.invalidURL(raw)
        }
        return url
    }

    /// `DateFormatter` 的构造很贵（内部要建 ICU 格式化器，毫秒级），
    /// 这里复用一份并加锁——每个请求都会用到它，不能每次新建。
    private static let timezoneFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE MMM dd yyyy HH:mm:ss 'GMT'Z"
        return formatter
    }()
    private static let timezoneLock = NSLock()

    private static func timezoneString() -> String {
        timezoneLock.lock()
        defer { timezoneLock.unlock() }
        return timezoneFormatter.string(from: Date())
    }
}

/// 千问的 `chat_id` 缓存，用来续聊（服务端保存上下文）。
actor QwenSessionCache {

    static let shared = QwenSessionCache()

    private var storage: [String: String] = [:]

    func chatID(for key: String) -> String? { storage[key] }

    func save(key: String, chatID: String) { storage[key] = chatID }

    func remove(key: String) { storage[key] = nil }
}
