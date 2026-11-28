import Foundation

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
        if let rawPath = json["p"] as? String {
            let path = rawPath.hasPrefix("/") ? String(rawPath.dropFirst()) : rawPath
            currentPath = path
            // `o` 是补丁操作：SET 代表「整段重放」（等服务端快照），APPEND 只带新增内容。
            // 这个区分很关键：SET 必须去重，否则同一段正文/思考会被重放好几遍；
            // APPEND 绝不能去重，否则后续正文会被整段吞掉。
            let replay = (json["o"] as? String)?.uppercased() == "SET"
            return apply(json["v"], path: path, replay: replay)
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

    /// 处理一个补丁的取值：可能是碎片数组、单个碎片对象、补丁操作数组，或纯文本。
    ///
    /// 之前只认「碎片数组」和「纯文本」，另外两种形态会掉进空分支——
    /// 其中 `{"p":"response/fragments/-1","v":{"type":"TOOL_SEARCH"}}` 掉空的后果最严重：
    /// 碎片类型没更新，紧随其后的搜索进度文本就按上一片的 RESPONSE 类型进了正文。
    private mutating func apply(_ value: Any?, path: String, replay: Bool) -> [String] {
        guard let value else { return [] }

        if let items = value as? [Any] {
            // 补丁操作数组：[{"p":"content","v":"…"}]；碎片数组：[{"type":"…","content":"…"}]。
            let isOperationList = items.contains {
                guard let dict = $0 as? [String: Any] else { return false }
                return dict["p"] != nil && dict["type"] == nil
            }
            if isOperationList {
                var output: [String] = []
                for item in items {
                    guard let dict = item as? [String: Any] else { continue }
                    // 批量补丁里的路径是**相对**当前路径的（`{"p":"content"}` 指的是
                    // `response/fragments/-1/content`），必须拼上父路径，否则会被
                    // isContentPath 判成非正文路径而整段丢掉。
                    var sub = (dict["p"] as? String) ?? ""
                    if sub.hasPrefix("/") { sub.removeFirst() }
                    if sub.hasPrefix("response") || sub.hasPrefix("fragments") {
                        // 少数实现给的是绝对路径，直接用。
                    } else {
                        sub = path.isEmpty ? sub : path + "/" + sub
                    }
                    output.append(contentsOf: apply(dict["v"], path: sub, replay: replay))
                }
                return output
            }

            var output: [String] = []
            for item in items {
                guard let fragment = item as? [String: Any] else { continue }
                var type = fragment["type"] as? String ?? lastFragmentType
                if let explicit = fragment["type"] as? String { type = explicit }
                lastFragmentType = type
                guard !replay || !Self.isToolFragment(type) else { continue }
                guard let content = fragment["content"] as? String, !content.isEmpty else { continue }
                if replay, type == "RESPONSE", emittedResponse { continue }
                if replay, type == "THINK", emittedThinking { continue }
                output.append(contentsOf: emit(content, type: type))
            }
            return output
        }

        if let dict = value as? [String: Any] {
            // 单碎片对象：先更新类型，再按类型决定这段内容去哪。
            if let type = dict["type"] as? String { lastFragmentType = type }
            if Self.isToolFragment(lastFragmentType) { return [] }
            if let content = dict["content"] as? String, !content.isEmpty {
                if replay, lastFragmentType == "RESPONSE", emittedResponse { return [] }
                if replay, lastFragmentType == "THINK", emittedThinking { return [] }
                return emit(content, path: path, type: lastFragmentType)
            }
            return []
        }

        if let text = value as? String {
            return emit(text, path: path, type: lastFragmentType)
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

        // 最后一道闸：正文还没开始（一个字都没发过）时，任何带工具/检索语气的文本
        // 都不是回答。服务端偶发把搜索进度塞进 RESPONSE 碎片，这里按内容兜底拦住，
        // 保证「已搜索到 N 个网页…」这类过程描述永远进不了消息正文。
        if !emittedResponse, Self.looksLikeSearchProgress(text) {
            return []
        }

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
        return upper.hasPrefix("TOOL") || upper.contains("SEARCH") || upper.contains("RETRIEVAL")
            || upper.contains("BROWSE") || upper.contains("CITATION")
    }

    /// 搜索过程描述的典型措辞（只在正文开始前判定，正文里出现这些词不受影响）。
    ///
    /// 这里刻意只列「一看就是检索进度」的组合：像「参考了」「已阅读」这种
    /// 也可能是正常回答的开头，必须同时带上检索/网页这类宾语才算。
    private static func looksLikeSearchProgress(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count < 200 else { return false }

        let verbs = [
            "正在搜索", "搜索到", "已搜索", "并行搜索", "已返回结果",
            "正在检索", "检索到", "已检索", "正在查阅", "正在浏览",
        ]
        if verbs.contains(where: { trimmed.contains($0) }) { return true }

        let softVerbs = ["已阅读", "参考了", "查阅了"]
        let objects = ["网页", "资料", "来源", "站点", "文档"]
        if softVerbs.contains(where: { trimmed.contains($0) }),
           objects.contains(where: { trimmed.contains($0) }) {
            return true
        }
        return trimmed.contains("个网页")
    }
}
