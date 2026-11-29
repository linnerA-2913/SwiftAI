import Foundation

/// 一次对话请求所需的全部参数。
struct ChatRequest: Sendable {
    var messages: [ChatMessage]
    var baseURL: String
    var model: String
    var token: String
    /// 网页版服务商可选的 Cookie（风控严格时必填）。
    var cookies: String = ""
    /// DeepSeek 网页版的「深度思考」开关。
    var thinking: Bool = false
    /// DeepSeek 网页版的「智能搜索」开关。
    var search: Bool = false
    /// 会话标识：网页版服务商靠它在服务端续聊（不同会话互不串上下文）。
    var sessionKey: String = ""
    /// 从网页真实请求里抓到的额外头（如 x-signature / version / source），原样转发。
    var extraHeaders: [String: String] = [:]
    /// 从网页真实请求里抓到的请求体，作为字段模板复用（服务端对字段很敏感）。
    var bodyTemplate: String?
    /// 随最后一条用户消息一起发出去的图片（JPEG），只有支持看图的通道会用到。
    var images: [Data] = []
    /// 这条流自己的心跳（并行多条流时各算各的；为空时退化为全局心跳）。
    var heartbeat: StreamHeartbeat?
}

extension URL {
    /// `scheme://host[:port]`（`URL.host` 会丢掉端口，必须显式带上）。
    var originString: String {
        var components = URLComponents()
        components.scheme = scheme ?? "https"
        components.host = host
        components.port = port
        return components.string ?? "https://\(host ?? "")"
    }
}

extension URLRequest {
    /// 转发抓包得到的请求头；由 URLSession 自己管理的头（长度、连接、Cookie 等）跳过。
    mutating func applyCapturedHeaders(_ headers: [String: String]) {
        let blocked: Set<String> = [
            "host", "content-length", "connection", "cookie", "authorization",
            "content-type", "accept-encoding", "transfer-encoding",
        ]
        for (key, value) in headers {
            let lower = key.lowercased()
            if blocked.contains(lower) || lower.hasPrefix("sec-") || lower.hasPrefix(":") { continue }
            setValue(value, forHTTPHeaderField: key)
        }
    }
}

/// 对话服务错误。
enum ChatError: LocalizedError {
    case notConfigured(String)
    case invalidURL(String)
    case server(status: Int, message: String)
    case emptyStream

    var errorDescription: String? {
        switch self {
        case .notConfigured(let detail):
            "还没有配置好服务：\(detail)"
        case .invalidURL(let url):
            "地址无效：\(url)"
        case .server(let status, let message):
            "服务返回 \(status)：\(message)"
        case .emptyStream:
            "服务没有返回任何内容"
        }
    }
}

/// 所有服务商的统一入口：吐出增量文本。
protocol ChatClient: Sendable {
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error>
}

enum ChatClientFactory {
    static func client(for kind: ProviderKind) -> any ChatClient {
        switch kind {
        case .openAICompatible: OpenAICompatibleClient()
        case .deepseekWeb: DeepSeekWebClient()
        case .qwenWeb: QwenWebClient()
        case .mock: MockClient()
        }
    }
}

/// SSE 行解析的小工具：把 "data: {...}" 变成 JSON 对象。
enum SSE {
    /// 从一行 SSE 中取出 data 内容；非 data 行返回 nil。
    static func payload(from line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("data:") else { return nil }
        return String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
    }

    static func jsonObject(_ payload: String) -> [String: Any]? {
        guard let data = payload.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

/// 把非 200 的响应体读成一句人能看懂的话。
enum HTTPErrorReader {
    static func read(_ bytes: URLSession.AsyncBytes, limit: Int = 4096) async -> String {
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count >= limit { break }
            }
        } catch {
            // 读不到就算了，下面会给空串
        }
        let text = String(decoding: data, as: UTF8.self)
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = object["error"] as? [String: Any],
               let message = error["message"] as? String {
                return message
            }
            if let message = object["message"] as? String { return message }
        }
        return text.isEmpty ? "（无响应内容）" : text
    }
}
