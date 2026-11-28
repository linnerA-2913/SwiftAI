import Foundation

/// 千问 v2 流的「阶段」判定。
///
/// 千问把一次回答拆成若干阶段（`thinking_summary` / `web_search` / `answer` …），
/// 每个阶段的 `delta.content` 含义完全不同：检索阶段是「正在检索…参考了 N 个网页」，
/// 思考阶段是推理摘要，只有 `answer` 阶段才是真正要给用户看的回答。
///
/// 旧实现不看阶段，凡是 `content` 非空就当成正文——联网搜索时就会把检索过程
/// 直接写进回答里（用户看到的「思考污染」）。这里把判定集中成一处，
/// 顺带可以离线断言，避免以后再退化。
enum QwenPhase {

    /// 思考阶段：只允许进思考区。
    static func isThinking(_ phase: String) -> Bool {
        let p = phase.lowercased()
        guard !p.isEmpty else { return false }
        return p.contains("thinking") || p.contains("reasoning") || p.contains("thought")
    }

    /// 检索 / 工具阶段：整段丢弃。
    static func isTool(_ phase: String) -> Bool {
        let p = phase.lowercased()
        guard !p.isEmpty else { return false }
        let keys = ["search", "tool", "brows", "retriev", "fetch", "cite", "plugin", "mcp"]
        return keys.contains { p.contains($0) }
    }

    /// 回答阶段。
    ///
    /// 空字符串按回答处理：老版本服务端存在不带 phase 的正文帧，
    /// 若当成未知丢弃，会出现「有内容却一个字都不显示」。
    static func isAnswer(_ phase: String) -> Bool {
        if phase.isEmpty { return true }
        let p = phase.lowercased()
        if isThinking(p) || isTool(p) { return false }
        return p.contains("answer")
            || p.contains("generat")
            || p.contains("response")
            || p.contains("finish")
            || p == "t2t"
    }

    /// 从一帧里取出思考摘要。
    ///
    /// 结构：`extra = { summary_title: { content: ["…"] }, summary_thought: { content: ["…"] } }`，
    /// `extra` 可能挂在 `choices[].delta` / `choices[].message` / 顶层，逐层找。
    static func thinkingSummary(in object: [String: Any]) -> String? {
        var candidates: [[String: Any]] = []
        if let choices = object["choices"] as? [[String: Any]], let first = choices.first {
            if let delta = first["delta"] as? [String: Any],
               let extra = delta["extra"] as? [String: Any] { candidates.append(extra) }
            if let message = first["message"] as? [String: Any],
               let extra = message["extra"] as? [String: Any] { candidates.append(extra) }
        }
        if let extra = object["extra"] as? [String: Any] { candidates.append(extra) }
        for extra in candidates {
            if let summary = summary(from: extra) { return summary }
        }
        return nil
    }

    static func summary(from extra: [String: Any]) -> String? {
        var lines: [String] = []
        for key in ["summary_title", "summary_thought"] {
            guard let box = extra[key] as? [String: Any],
                  let pieces = box["content"] as? [String] else { continue }
            for piece in pieces {
                let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { lines.append(trimmed) }
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

/// 思考文本的增量累加器。
///
/// 千问的思考内容是**累积数组**（每帧都回传「到目前为止的全部文字」），
/// 直接把每帧内容追加到 UI 上会让同一段话重复 N 遍；这里负责算出「这一帧真正新增的后缀」。
struct ThinkingAccumulator {

    private(set) var sent = ""

    /// 返回本次需要追加到 UI 的新文本；没有新增时返回 nil。
    mutating func consume(_ full: String) -> String? {
        guard !full.isEmpty else { return nil }
        let suffix: String
        if full.hasPrefix(sent) {
            suffix = String(full.dropFirst(sent.count))
        } else if sent.isEmpty {
            suffix = full
        } else {
            // 服务端改写了前面的内容（重排摘要）：另起一行，避免两段文字粘在一起。
            suffix = "\n" + full
        }
        sent = full
        return suffix.isEmpty ? nil : suffix
    }
}
