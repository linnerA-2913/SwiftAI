import Foundation

/// 通用 OpenAI 兼容协议客户端。
///
/// 打 `POST {baseURL}/chat/completions`，按 SSE 解析 `choices[0].delta.content`。
/// 官方 DeepSeek、阿里云 DashScope（千问）、各类 free-api 桥接、Ollama、LM Studio 都能直接用。
struct OpenAICompatibleClient: ChatClient {

    private struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { let content: String? }
            let delta: Delta?
            let message: Message?
        }
        struct Message: Decodable { let content: String? }
        let choices: [Choice]
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            // 用 detached：即便调用方在 MainActor 上（例如设置里的「测试连接」），
            // SSE 逐行解析也不会占用主线程。
            let task = Task.detached(priority: .userInitiated) {
                do {
                    let url = try Self.completionsURL(base: request.baseURL)
                    var urlRequest = URLRequest(url: url)
                    urlRequest.httpMethod = "POST"
                    urlRequest.timeoutInterval = 120
                    urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    if !request.token.isEmpty {
                        urlRequest.setValue("Bearer \(request.token)", forHTTPHeaderField: "Authorization")
                    }

                    let messages = request.messages
                        .filter { $0.role != .system || !$0.text.isEmpty }
                    let lastUserIndex = messages.lastIndex { $0.role == .user }

                    // 有图片就按 OpenAI 多模态格式发：content 变成 [{type:text}, {type:image_url}]
                    let encoded: [[String: Any]] = messages.enumerated().map { index, message in
                        if index == lastUserIndex, !request.images.isEmpty {
                            var parts: [[String: Any]] = []
                            if !message.text.isEmpty {
                                parts.append(["type": "text", "text": message.text])
                            }
                            for data in request.images {
                                parts.append([
                                    "type": "image_url",
                                    "image_url": ["url": "data:image/jpeg;base64,\(data.base64EncodedString())"],
                                ])
                            }
                            return ["role": message.role.rawValue, "content": parts]
                        }
                        return ["role": message.role.rawValue, "content": message.text]
                    }

                    let payload: [String: Any] = [
                        "model": request.model,
                        "stream": true,
                        "messages": encoded,
                    ]
                    urlRequest.httpBody = try JSONSerialization.data(withJSONObject: payload)

                    let (bytes, response) = try await URLSession.shared.bytes(for: urlRequest)
                    guard let http = response as? HTTPURLResponse else {
                        throw ChatError.server(status: -1, message: "响应格式异常")
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        let detail = await HTTPErrorReader.read(bytes)
                        throw ChatError.server(status: http.statusCode, message: detail)
                    }

                    var got = false
                    for try await line in bytes.lines {
                        guard let payload = SSE.payload(from: line) else { continue }
                        if payload == "[DONE]" { break }
                        guard let object = SSE.jsonObject(payload) else { continue }

                        // 标准 SSE：只取增量，避免把整段重复追加。
                        if let chunk = try? JSONDecoder().decode(Chunk.self, from: Data(payload.utf8)),
                           let delta = chunk.choices.first?.delta?.content,
                           !delta.isEmpty {
                            got = true
                            continuation.yield(delta)
                            continue
                        }

                        // 少数兼容实现只在非流式字段里给整段内容。
                        if let text = object["choices"] as? [[String: Any]],
                           let message = text.first?["message"] as? [String: Any],
                           let content = message["content"] as? String, !content.isEmpty {
                            got = true
                            continuation.yield(content)
                        }
                    }

                    if !got { continuation.finish(throwing: ChatError.emptyStream) }
                    else { continuation.finish() }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func completionsURL(base: String) throws -> URL {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ChatError.notConfigured("Base URL 为空")
        }
        var string = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        if !string.hasSuffix("/chat/completions") {
            string += "/chat/completions"
        }
        guard let url = URL(string: string) else { throw ChatError.invalidURL(string) }
        return url
    }
}
