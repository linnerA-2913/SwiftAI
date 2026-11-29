import Foundation

// MARK: - SSE 解析

/// DeepSeek 的流是 JSON-Patch 风格：靠 `p`（路径）+ `o`（操作）+ `v`（值）传达增量。
/// 正文落在 `response/fragments/<下标>/content`（`-1` 表示最后一个片段）。
///
/// 联网搜索时服务端会「重启一次回答」：检索完成后它把从头到尾的 fragments 整段重发
/// （`o: "SET"`），其中正文片段可能比上次更长。所以去重不能按「发过正文就不再发」，
/// 必须**按片段下标记住已发出的字符数，只补发多出来的后缀**——否则搜索一结束，
/// 界面上的文字就停在那儿不动了（这也正是「只有联网搜索时才卡住」的原因）。
struct DeepSeekStreamParser {

    /// `ready` 事件里的响应消息 ID，续聊时作为 `parent_message_id`。
    private(set) var responseMessageID: Int?
    /// `hint` 事件里的错误（此时应中断流）。
    private(set) var failure: String?

    private let thinkingEnabled: Bool
    private var currentPath: String?

    /// 片段（按服务端数组下标 / 路径）已经发出的字符数。
    private var emitted: [String: Int] = [:]
    /// 片段下标 → 类型（THINK / RESPONSE / TOOL_SEARCH …）。
    private var types: [Int: String] = [:]
    /// APPEND 新片段时的下一个下标。
    private var nextIndex = 0

    /// 最近一次见到的片段类型。思考与正文走同一条路径，只能靠它区分来源。
    private var lastFragmentType = "RESPONSE"
    /// 最近一次输出过的片段下标：用来判断「同一个片段的类型延续」还是「新片段」。
    private var lastEmittedIndex: Int?
    /// 从工具碎片里「救回来」的正文（有序、上限 32 条），用于识别随后可能的重复重发。
    private var failOpenTexts: [String] = []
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
            let replay = (json["o"] as? String)?.uppercased() == "SET"
            return apply(json["v"], path: path, replay: replay)
        }

        // 2) 裸值：延续上一个路径继续追加
        if let text = json["v"] as? String {
            guard let path = currentPath else { return [] }
            return emit(text, path: path, replay: false)
        }

        // 3) 整段快照：{"v": {"response": {..., "fragments": [...]}}}
        if let value = json["v"] as? [String: Any],
           let response = value["response"] as? [String: Any] {
            var output: [String] = []
            if let fragments = response["fragments"] as? [[String: Any]] {
                for (index, fragment) in fragments.enumerated() {
                    output.append(contentsOf: emitFragment(fragment, index: index, replay: true))
                }
            } else if let content = response["content"] as? String, !content.isEmpty {
                output.append(contentsOf: emit(content, path: "response/content", type: "RESPONSE", replay: true))
            }
            return output
        }

        return []
    }

    // MARK: - 补丁取值

    /// 处理一个补丁的取值：碎片数组、单个碎片对象、补丁操作数组，或纯文本。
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
                    // 批量补丁里的路径是**相对**当前路径的，必须拼上父路径。
                    var sub = (dict["p"] as? String) ?? ""
                    if sub.hasPrefix("/") { sub.removeFirst() }
                    if !sub.hasPrefix("response") && !sub.hasPrefix("fragments") {
                        sub = path.isEmpty ? sub : path + "/" + sub
                    }
                    output.append(contentsOf: apply(dict["v"], path: sub, replay: replay))
                }
                return output
            }

            var output: [String] = []
            if replay {
                // 整段重放：下标就是它在数组里的位置。
                for (index, item) in items.enumerated() {
                    guard let fragment = item as? [String: Any] else { continue }
                    output.append(contentsOf: emitFragment(fragment, index: index, replay: true))
                }
                nextIndex = max(nextIndex, items.count)
            } else {
                for item in items {
                    guard let fragment = item as? [String: Any] else { continue }
                    let index = nextIndex
                    nextIndex += 1
                    output.append(contentsOf: emitFragment(fragment, index: index, replay: false))
                }
            }
            return output
        }

        if let dict = value as? [String: Any] {
            let index = indexFor(path) ?? max(0, nextIndex - 1)
            if let type = dict["type"] as? String {
                types[index] = type
                lastFragmentType = type
            }
            if let content = dict["content"] as? String, !content.isEmpty {
                return emit(content, path: path, type: types[index] ?? lastFragmentType, replay: replay)
            }
            return []
        }

        if let text = value as? String {
            return emit(text, path: path, replay: replay)
        }

        return []
    }

    private mutating func emitFragment(_ fragment: [String: Any], index: Int, replay: Bool) -> [String] {
        let type = fragment["type"] as? String
            ?? types[index]
            ?? lastFragmentType
        types[index] = type
        lastFragmentType = type
        guard let content = fragment["content"] as? String, !content.isEmpty else { return [] }
        return emit(content, path: "response/fragments/\(index)/content", type: type, replay: replay)
    }

    // MARK: - 输出

    private mutating func emit(
        _ text: String,
        path: String = "",
        type: String? = nil,
        replay: Bool = false
    ) -> [String] {
        guard !text.isEmpty else { return [] }

        var resolvedType: String
        if let type {
            resolvedType = type
        } else if path.contains("thinking") || path.hasSuffix("thinking_content") {
            resolvedType = "THINK"
        } else if let index = indexFor(path) {
            // 片段类型只知道「最近一次声明过的那一个」。碰到没声明过的下标，
            // 默认它是正文（搜索多轮时会直接对显式下标推正文，不带 type）。
            resolvedType = types[index] ?? (index == lastEmittedIndex ? lastFragmentType : "RESPONSE")
            types[index] = resolvedType
        } else {
            resolvedType = lastFragmentType
        }
        if let index = indexFor(path) { lastEmittedIndex = index }

        // 联网搜索时的 SEARCH / TOOL_SEARCH / TOOL_OPEN 碎片，其 content 是结果 JSON
        // 或中文进度描述，正常都该吞掉。
        //
        // 但搜索多轮时服务端会把「继续写的正文」挂在同一个 `-1` 路径下、且不带 type，
        // 这时它会被继承成工具类型，一刀切就会把回答截断——正是「一开搜索就断流」的形态。
        // 所以这里做一次保守放行：正文已经开始后，只要这段文本既不像 JSON
        // 也不像检索进度，就当正文收下。
        var fromFailOpen = false
        if Self.isToolFragment(resolvedType) {
            guard emittedResponse, !Self.looksLikeToolPayload(text) else { return [] }
            // 记下这段被「救回来」的正文：万一服务端稍后又把它以 RESPONSE 碎片重发一遍，
            // 这里能认出重复，避免同一段文字出现两次。
            let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty, !failOpenTexts.contains(normalized) else { return [] }
            failOpenTexts.append(normalized)
            if failOpenTexts.count > 32 { failOpenTexts.removeFirst() }
            resolvedType = "RESPONSE"
            fromFailOpen = true
        }

        // 去重表统一按「片段下标」做键：数组里追加的片段用的是 `f0`、`f1`，
        // 随后服务端可能改成 `fragments/-1/content` 推同一个片段，两者必须落到同一个键上，
        // 否则同一段正文会被当成两个片段，重放时又重复一遍。
        let key: String
        if let index = indexFor(path) {
            key = "f\(index)"
        } else if path.isEmpty {
            key = "f\(max(0, nextIndex - 1))"
        } else {
            key = path
        }
        let fresh = Self.newSuffix(text, already: replay, key: key, into: &emitted)

        if resolvedType == "THINK" {
            guard thinkingEnabled else { return [] }
            guard !fresh.isEmpty else { return [] }
            var output: [String] = []
            if !emittedThinking {
                emittedThinking = true
                output.append(StreamMarkers.thinkOn)
            }
            output.append(fresh)
            return output
        }

        guard isContentPath(path) else {
            // 非正文路径（例如 thinking_content 之外的字段）直接忽略。
            return []
        }

        // 正文还没开始（一个字都没发过）时，任何带检索语气的文本都不是回答。
        // 服务端偶发把搜索进度塞进 RESPONSE 碎片，这里按内容兜底拦住。
        if !emittedResponse, Self.looksLikeSearchProgress(fresh) { return [] }
        guard !fresh.isEmpty else { return [] }
        // 已经从工具碎片里救回来过的正文，不要在 RESPONSE 重发时再来一遍
        // （本次自己就是那次「救回来」，跳过这条检查）。
        if !fromFailOpen,
           failOpenTexts.contains(fresh.trimmingCharacters(in: .whitespacesAndNewlines)) { return [] }

        var output: [String] = []
        if emittedThinking && !closedThinking {
            closedThinking = true
            output.append(StreamMarkers.thinkOff)
        }
        emittedResponse = true
        output.append(fresh)
        return output
    }

    /// 计算这一片里「还没发过」的部分。
    ///
    /// - `replay == false`（APPEND 增量）：整段都是新的，直接发，并累加已发长度。
    /// - `replay == true`（整段重放）：只发超出上次长度的后缀；长度没变就什么都不发。
    private static func newSuffix(
        _ content: String,
        already replay: Bool,
        key: String,
        into table: inout [String: Int]
    ) -> String {
        if replay {
            let sent = table[key] ?? 0
            table[key] = content.count
            guard content.count > sent else { return "" }
            return String(content.dropFirst(sent))
        }
        table[key, default: 0] += content.count
        return content
    }

    // MARK: - 路径工具

    /// 从 `response/fragments/3/content` 里取出片段下标；`-1` 表示最后一个。
    ///
    /// 服务端有时不先发 `fragments` 数组、直接对 `-1` 推正文，这时要把「已有一个片段」
    /// 记进 `nextIndex`，否则后面真正 APPEND 的新片段会拿到同一个下标，两条内容撞键。
    private mutating func indexFor(_ path: String) -> Int? {
        guard let range = path.range(of: "fragments/") else { return nil }
        let tail = path[range.upperBound...]
        let digits = tail.prefix { $0.isNumber || $0 == "-" }
        guard !digits.isEmpty, let value = Int(digits) else { return nil }
        if value < 0 {
            if nextIndex == 0 { nextIndex = 1 }
            return max(0, nextIndex - 1)
        }
        return value
    }

    /// 正文路径判定。必须接受**任意下标**（`fragments/3/content`），
    /// 旧实现只认 `-1`，搜索多轮时服务端改带显式下标，正文就被整段丢掉——
    /// 表现就是「搜索时看着不动了」。
    private func isContentPath(_ path: String) -> Bool {
        if path.isEmpty { return true }
        if path.hasSuffix("/fragments") || path.hasSuffix("response/fragments") { return true }
        if path.hasSuffix("/content") || path == "content" { return true }
        return false
    }

    /// 工具碎片的典型载荷：结果 JSON、或「正在检索…」这类进度描述。
    /// 用来把「误标成工具碎片的正文字」区分出来。
    private static func looksLikeToolPayload(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") { return true }
        if trimmed.contains("\"url\"") || trimmed.contains("\"title\"") { return true }
        if trimmed.contains("http://") || trimmed.contains("https://") { return true }
        return looksLikeSearchProgress(trimmed)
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
