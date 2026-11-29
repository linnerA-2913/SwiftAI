import Foundation

/// 模型输出里「不该被用户看到」的格式字符，统一在这里处理。
///
/// 设计原则：**渲染是渐进的**——流式输出中标记常常只到了一半（`**`、反引号、
/// 围栏、`$`…），若原样显示就是一串冒犯的语法符号。这里在解析前把未闭合的
/// 标记藏起来（等后续字节补齐再正常显示），闭合的标记仍交给 Markdown 排版；
/// 同时剥离模型偶尔冒出的 HTML / 内部标签，并把旧版本混进正文的思考引用块拆出来。
enum MarkdownSanitizer {

    // MARK: - 旧存档 / 显示兜底

    /// 旧格式：`\n> 思考：\n> …（若干 `>` 开头的行）\n\n正文`。
    /// 返回 nil 表示没有可剥离的思考块。
    static func splitLegacyThinking(_ text: String) -> (body: String, thinking: String)? {
        // 快路径：绝大多数消息里根本没有这个标记，先做一次廉价的子串检查，
        // 避免每条气泡、每次重绘都整篇切行（长回答上是几十 KB 的分配）。
        guard text.contains("思考：") || text.contains("思考:") else { return nil }
        let lines = text.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces) == "> 思考："
        }) else { return nil }
        var thinkingLines: [String] = []
        var index = start + 1
        while index < lines.count, lines[index].hasPrefix(">") {
            let line = lines[index]
            thinkingLines.append(line.hasPrefix("> ") ? String(line.dropFirst(2)) : String(line.dropFirst(1)))
            index += 1
        }
        guard !thinkingLines.isEmpty else { return nil }
        var bodyLines = Array(lines[..<start]) + Array(lines[index...])
        while let first = bodyLines.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            bodyLines.removeFirst()
        }
        let thinking = thinkingLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !thinking.isEmpty else { return nil }
        return (bodyLines.joined(separator: "\n"), thinking)
    }

    // MARK: - 块级：整行净化

    /// 解析前净化整行；返回 nil 表示该行暂时隐藏（流式未闭合的围栏 / 标题起始符）。
    static func line(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return raw }
        // 刚输出 "`" / "``" 这种半截围栏，或孤零零的 "##"：先藏起来，等内容到齐。
        // 注意**不能**隐藏完整的 "```"——那是合法的围栏（很多模型不带语言标记），
        // 藏掉它会导致整段代码块塌成正文。
        if trimmed.count <= 2, trimmed.allSatisfy({ $0 == "`" || $0 == "~" }) { return nil }
        if trimmed.count <= 6, trimmed.allSatisfy({ $0 == "#" }) { return nil }
        return raw
    }

    // MARK: - 行内：显示前净化

    /// 在 `AttributedString(markdown:)` 之前调用：剥标签、藏未闭合标记、还原转义。
    static func inline(_ text: String) -> String {
        var s = text
        s = replaceLineBreakTags(s)
        s = stripTags(s)
        s = hideUnclosedMarkers(s)
        s = unescape(s)
        return s
    }

    /// 去掉成对标记本身、保留内容（表格单元格等只显示纯文本的地方用）。
    static func plain(_ text: String) -> String {
        var s = inline(text)
        for marker in ["**", "__", "~~", "`"] {
            s = s.replacingOccurrences(of: marker, with: "")
        }
        return s
    }

    private static func replaceLineBreakTags(_ s: String) -> String {
        var out = s
        let pairs: [(String, String)] = [
            ("<br>", "\n"), ("<br/>", "\n"), ("<br />", "\n"),
            ("</p>", "\n"), ("</div>", "\n"), ("</li>", "\n"), ("</tr>", "\n"),
        ]
        for (tag, replacement) in pairs {
            out = out.replacingOccurrences(of: tag, with: replacement, options: .caseInsensitive)
        }
        return out
    }

    /// 只删「看起来像标签」的尖括号片段：`<b>`、`</think>`、`<|im_start|>` 等。
    /// 要求紧跟 `<` 的是 `/`、字母或 `|`，所以数学里的 `a < b > c` 不会被误伤。
    private static func stripTags(_ s: String) -> String {
        // 正则只编译一次：流式里这段每帧都在跑，重复编译是纯浪费。
        guard s.contains("<") else { return s }
        guard let regex = tagRegex else { return s }
        let ns = s as NSString
        return regex.stringByReplacingMatches(
            in: s, range: NSRange(location: 0, length: ns.length), withTemplate: ""
        )
    }

    private static let tagRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:<\|[^>\n]{0,120}\|>|</?[A-Za-z][^>\n]{0,120}>)"#
    )

    /// 流式未闭合的成对标记：出现奇数次时去掉最后那一处，避免 `**` / `~~` 裸露。
    private static func hideUnclosedMarkers(_ s: String) -> String {
        var out = s
        for marker in ["**", "__", "~~"] {
            guard out.contains(marker) else { continue }
            let count = out.components(separatedBy: marker).count - 1
            if count % 2 == 1, let range = out.range(of: marker, options: .backwards) {
                out.removeSubrange(range)
            }
        }
        return out
    }

    /// 还原 markdown 转义（只处理确定是格式符的那几个，不碰 LaTeX 的 `\frac` 等）。
    private static func unescape(_ s: String) -> String {
        // 没有反斜杠的文本（绝大多数）直接原样返回，省掉一整轮字符数组拷贝。
        guard s.contains("\\") else { return s }
        let escapable: Set<Character> = ["*", "_", "`", "~", "#", "|", "\\"]
        var out = ""
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\", i + 1 < chars.count, escapable.contains(chars[i + 1]) {
                out.append(chars[i + 1])
                i += 2
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }
}
