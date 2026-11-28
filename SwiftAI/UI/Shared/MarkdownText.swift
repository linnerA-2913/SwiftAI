import AppKit
import SwiftUI

/// 轻量 Markdown 渲染。
///
/// SwiftUI 的 `Text(AttributedString)` 只处理行内样式（粗体、行内代码、链接），
/// 标题 / 列表 / 引用 / 代码块 / 表格这类块级结构会被拍平，公式更是原样显示成 `\frac{...}`。
/// 所以这里按行切块、自己排版：
/// - 行内：粗体等仍交给系统解析，公式与行内代码单独切出来；
/// - 公式：交给 `MathRenderer` 排成图形，再以 `Text(Image)` 内联，换行行为与普通文字一致；
/// - 代码块：等宽 + 横向滚动 + 复制按钮；
/// - 表格：按 `|` 切分，用 `Grid` 排版。
struct MarkdownText: View {

    let text: String
    /// 这条回答引用过的网页来源（联网搜索时由流里的搜索碎片收集而来）。
    var sources: [SearchSource] = []
    var isError: Bool = false
    /// 流式生成时在末尾显示呼吸光标。
    var showsCaret: Bool = false
    /// 深度思考的过程文本：单独渲染成可折叠的思考区，不混进正文。
    var thinking: String? = nil

    var body: some View {
        // 块级解析带缓存：流式里每次增量都会重算 body，但文本没变时（例如光标闪烁、
        // 悬停、父视图刷新）不该再切一遍块。缓存键就是文本本身，一次 memcmp 的代价。
        let blocks = MarkdownBlockCache.shared.blocks(for: text)
        // 不 trim 再判空（那会复制一整段字符串）：扫到第一个非空白就直接返回。
        let hasBody = text.contains { !$0.isWhitespace }

        VStack(alignment: .leading, spacing: 10) {
            // 深度思考区：思考先行到达时也能先显示（正文还在路上时标题显示「正在深度思考…」）。
            if let thinking, !thinking.isEmpty {
                ThinkBlockView(text: thinking, streaming: showsCaret && !hasBody)
                    .transition(StreamMotion.insert)
            }
            if hasBody {
                ForEach(blocks) { block in
                    let isLast = block.id == blocks.count - 1 && sources.isEmpty
                    view(for: block, isLast: isLast)
                        // 新块（代码块 / 表格 / 段落）落地时淡入并轻微上浮：
                        // 已有块不动，所以流式过程中不会整段重排闪烁。
                        .transition(StreamMotion.insert)
                }
            }
            // 搜索引用块：来源先于正文到达时也能先显示（流式过程中逐步补齐）。
            if !sources.isEmpty {
                CitationBlockView(sources: sources)
                    .transition(StreamMotion.insert)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // 只在「块的数量」变化时开动画：文本增量不触发过渡，避免每个字都做布局动画。
        .animation(StreamMotion.spring, value: blocks.count)
        .animation(StreamMotion.spring, value: sources.count)
        .animation(StreamMotion.spring, value: thinking?.isEmpty ?? true)
        // 正文里的引用角标是 swiftai-ref://N 链接，点它打开对应的真实网页。
        .environment(\.openURL, OpenURLAction { url in
            guard url.scheme == "swiftai-ref",
                  let number = Int(url.host ?? ""),
                  let target = sources.first(where: { $0.index == number }),
                  let link = target.link else { return .systemAction }
            NSWorkspace.shared.open(link)
            return .handled
        })
    }

    @ViewBuilder
    private func view(for block: MarkdownBlock, isLast: Bool) -> some View {
        switch block.kind {
        case .heading(let level):
            rich(block.text, size: level <= 1 ? 17 : (level == 2 ? 15.5 : 14.5), caret: isLast)
                .lineSpacing(4)
                .fontWeight(.semibold)
                .padding(.top, level <= 2 ? 6 : 2)

        case .paragraph:
            rich(block.text, size: 14, caret: isLast)
                .lineSpacing(5.5)
                .foregroundStyle(color)

        case .listItem(let marker):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(marker)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 14, alignment: .trailing)
                rich(block.text, size: 14, caret: isLast)
                    .lineSpacing(5.5)
                    .foregroundStyle(color)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 4)

        case .quote:
            HStack(alignment: .top, spacing: 9) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.primary.opacity(0.18))
                    .frame(width: 3)
                rich(block.text, size: 13.5, caret: isLast)
                    .lineSpacing(4.5)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)

        case .code(let language):
            CodeBlockView(code: block.text, language: language)

        case .math:
            // 独立公式：居中、留白，图本身由 MathRenderer 出图（2x 渲染）
            MathBlockView(latex: block.text, color: isError ? .systemRed : .labelColor)

        case .table(let header, let rows):
            MarkdownTable(header: header, rows: rows, color: color)

        case .divider:
            Divider().opacity(0.35)
                .padding(.vertical, 3)
        }
    }

    private var color: Color {
        isError ? Color.red.opacity(0.9) : Color.primary
    }

    /// 把一段文字里的公式、行内代码切出来，拼成一个可换行的 `Text`。
    /// macOS 26 起 `Text + Text` 已弃用，改用 `Text("\(a)\(b)")` 插值拼接，
    /// 被插入的 Text 会保留各自的字体、颜色、基线偏移等样式。
    ///
    /// 结果按（字号 + 是否带光标 + 原文）缓存：流式过程中只有最后一段在变，
    /// 前面的段落每帧重建 `Text` 树纯属浪费——缓存后未变化的段落只剩一次查表。
    private func rich(_ string: String, size: CGFloat, caret: Bool = false) -> Text {
        // 光标是否真的画出来，也必须是缓存键的一部分，否则「同一条消息先流式后收尾」
        // 会命中带光标的旧缓存。
        let wantsCaret = caret && showsCaret
        let key = "\(Int(size * 10))|\(wantsCaret ? 1 : 0)|\(string)" as NSString
        if let cached = Self.richCache.object(forKey: key) { return cached.text }
        let built = Self.buildRich(string, size: size, caret: wantsCaret)
        Self.richCache.setObject(TextBox(built), forKey: key)
        return built
    }

    private static func buildRich(_ string: String, size: CGFloat, caret: Bool) -> Text {
        var result = Text("")
        for run in InlineRun.split(string) {
            switch run {
            case .text(let chunk):
                // 正文里的 `[1]` / `【1】` / `[citation:1]` 解析成可点的小角标，
                // 不再是散落在段落里的裸文本。
                result = Text("\(result)\(textWithCitations(chunk, size: size))")
            case .code(let chunk):
                var attributed = AttributedString(chunk)
                attributed.font = .system(size: size * 0.92, design: .monospaced)
                attributed.backgroundColor = Color.primary.opacity(0.08)
                result = Text("\(result)\(Text(attributed))")
            case .math(let latex):
                if let math = MathRenderer.render(latex, fontSize: size, color: .labelColor) {
                    // 图片底边对齐基线，因此要下沉自己的 descent
                    result = Text("\(result)\(Text(Image(nsImage: math.image)).baselineOffset(-math.descent))")
                } else {
                    result = Text("\(result)\(Text(latex))")
                }
            }
        }

        if caret {
            // 光标并进这段 Text：位置紧贴最后一个字，且随行内公式一起流动。
            //
            // 这里**不做闪烁**：闪烁需要每秒改两次状态，而这段 Text 一改就要重新做一次
            // 整段排版（长回答上很明显）。改由气泡顶部的 PulsingCursor（Core Animation
            // 直接驱动图层 opacity）负责「还在生成」的动感，正文里的光标保持稳定。
            result = Text("\(result)\(Text("▌").foregroundColor(.accentColor.opacity(0.9)))")
        }
        return result
    }

    private final class TextBox {
        let text: Text
        init(_ text: Text) { self.text = text }
    }

    private static let richCache: NSCache<NSString, TextBox> = {
        let cache = NSCache<NSString, TextBox>()
        cache.countLimit = 512
        return cache
    }()

    /// 行内 Markdown → AttributedString，带缓存。
    ///
    /// `AttributedString(markdown:)` 会跑完整的行内解析器（正则 + 属性生成），
    /// 是这段渲染里最贵的一步。流式过程中只有**最后一段**在变，前面的段落每帧重复解析
    /// 纯属浪费，所以按原文缓存（NSCache 自动按内存压力回收，不用自己管上限）。
    private static func attributed(_ string: String) -> AttributedString {
        let key = string as NSString
        if let cached = attributedCache.object(forKey: key) { return cached.value }

        // 先净化：流式未闭合的 `**` / 反引号、HTML 标签、转义序列都在这里处理，
        // 解析失败时也不会把裸格式字符 fallback 给用户看。
        let cleaned = MarkdownSanitizer.inline(string)
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: true,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        let result = (try? AttributedString(markdown: cleaned, options: options))
            ?? AttributedString(cleaned)
        attributedCache.setObject(AttributedBox(result), forKey: key)
        return result
    }

    private final class AttributedBox {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private static let attributedCache: NSCache<NSString, AttributedBox> = {
        let cache = NSCache<NSString, AttributedBox>()
        cache.countLimit = 512
        return cache
    }()

    /// 引用角标：`[1]`、`【1】`、`[1,2]`、`[citation:1]`、`[ref:2]`、`[reference:0]`。
    /// 排除图片 `![1]` 与 Markdown 链接 `[1](url)`，编号限 1~99 避免误伤 `[2026]`。
    /// `reference:0` 是模型内部的「无来源」标记，编号 0 不在角标编号里，
    /// 于是整个标记会被吃掉，不会把 `[reference:0]` 原样漏给用户。
    /// 正则编译一次复用（每帧每段都编译一次是纯开销）。
    private static let citationRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<!!)(?:\[|【)(?:citation:|reference:|cite:|ref:|source:)?\s*(\d{1,2}(?:\s*[,，]\s*\d{1,2})*)\s*(?:\]|】)(?!\()"#
    )

    /// 把一段纯文字按引用角标切开，角标换成上标小胶囊（可点击跳到来源）。
    private static func textWithCitations(_ string: String, size: CGFloat) -> Text {
        // 没有 `[` / `【` 就不必进正则（正文大多数段落如此）。
        guard string.contains("[") || string.contains("【"),
              let regex = citationRegex else {
            return Text(attributed(string))
        }
        let ns = string as NSString
        let matches = regex.matches(in: string, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return Text(attributed(string)) }

        var result = Text("")
        var cursor = 0
        for match in matches {
            let range = match.range
            if range.location > cursor {
                let plain = ns.substring(with: NSRange(location: cursor, length: range.location - cursor))
                result = Text("\(result)\(Text(attributed(plain)))")
            }
            let rawNumbers = ns.substring(with: match.range(at: 1))
            let numbers = rawNumbers
                .components(separatedBy: CharacterSet(charactersIn: ",，"))
                .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                .filter { $0 > 0 }
            for number in numbers {
                result = Text("\(result)\(Text(citation(number, size: size)))")
            }
            cursor = range.location + range.length
        }
        if cursor < ns.length {
            result = Text("\(result)\(Text(attributed(ns.substring(from: cursor))))")
        }
        return result
    }

    private static func citation(_ number: Int, size: CGFloat) -> AttributedString {
        var attribute = AttributedString(" \(number) ")
        attribute.font = .system(size: size * 0.7, weight: .semibold)
        attribute.foregroundColor = .accentColor
        attribute.backgroundColor = Color.accentColor.opacity(0.13)
        attribute.baselineOffset = 2
        attribute.link = URL(string: "swiftai-ref://\(number)")
        return attribute
    }
}

// MARK: - 代码块

/// 代码块：语言标签 + 复制按钮 + 等宽正文（超宽横向滚动，不撑破气泡）。
struct CodeBlockView: View {

    let code: String
    let language: String?

    @LocalState private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language?.isEmpty == false ? language! : "代码")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 0)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.4))
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "square.on.square")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(copied ? "已复制" : "复制代码")
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)
            .padding(.bottom, 7)

            Divider().opacity(0.45)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(size: 12.5, design: .monospaced))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }
}

// MARK: - 独立公式

struct MathBlockView: View {

    let latex: String
    var color: NSColor = .labelColor

    var body: some View {
        HStack {
            Spacer(minLength: 0)
            if let math = MathRenderer.render(latex, fontSize: 15, color: color, display: true) {
                Image(nsImage: math.image)
                    .interpolation(.high)
            } else {
                Text(latex)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - 表格

struct MarkdownTable: View {

    let header: [String]
    let rows: [[String]]
    var color: Color = .primary

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(header.enumerated()), id: \.offset) { _, cell in
                        cellView(cell, isHeader: true)
                    }
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    Divider().opacity(0.5)
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            cellView(cell, isHeader: false)
                        }
                    }
                    .background(index % 2 == 1 ? Color.primary.opacity(0.025) : Color.clear)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
            )
            .padding(.vertical, 2)
        }
    }

    private func cellView(_ text: String, isHeader: Bool) -> some View {
        Text(MarkdownSanitizer.plain(text))
            .font(.system(size: 13, weight: isHeader ? .semibold : .regular))
            .foregroundStyle(isHeader ? color : color.opacity(0.92))
            .lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
    }
}

// MARK: - 行内切分

enum InlineRun {
    case text(String)
    case code(String)
    case math(String)

    /// 切出公式（\(...\)、\[...\]、$...$）与行内代码（`...`）。
    ///
    /// 直接按 `String.Index` 扫，不把整段转成 `[Character]`：
    /// 旧写法每帧每段都要分配一个字符数组（长段落上是几万个 Character），
    /// 而这里只是在找配对的分隔符，用 `range(of:range:)` 走的是内存查找，快一个量级。
    static func split(_ source: String) -> [InlineRun] {
        guard !source.isEmpty else { return [.text("")] }
        var runs: [InlineRun] = []
        var buffer = ""
        var index = source.startIndex

        func flush() {
            guard !buffer.isEmpty else { return }
            runs.append(.text(buffer))
            buffer = ""
        }

        while index < source.endIndex {
            let character = source[index]
            let next = source.index(after: index)

            // \( ... \) / \[ ... \]：未闭合时先藏起起始的两个字符（流式只到了开头）。
            if character == "\\", next < source.endIndex, source[next] == "(" || source[next] == "[" {
                let closing = source[next] == "(" ? "\\)" : "\\]"
                let bodyStart = source.index(after: next)
                if let end = source.range(of: closing, range: bodyStart..<source.endIndex) {
                    flush()
                    runs.append(.math(String(source[bodyStart..<end.lowerBound])))
                    index = end.upperBound
                } else {
                    index = bodyStart
                }
                continue
            }

            // $ ... $（避开 $$，那种由块级处理）。
            if character == "$", next < source.endIndex, source[next] != "$" {
                if let end = source.range(of: "$", range: next..<source.endIndex) {
                    let content = String(source[next..<end.lowerBound])
                    if MathRenderer.looksLikeMath(content) {
                        flush()
                        runs.append(.math(content))
                        index = source.index(after: end.lowerBound)
                        continue
                    }
                } else {
                    let following = source[next]
                    // 紧跟数字/空白的是货币符号（$5、$ 100），原样保留；
                    // 否则是流式里只到了一半的公式，先藏起来，不裸露 `$`。
                    if !(following.isNumber || following == " " || following == "," || following == ".") {
                        index = next
                        continue
                    }
                }
            }

            // `...`：未闭合的反引号先藏起来（流式只打出开头时最常见）。
            if character == "`" {
                if let end = source.range(of: "`", range: next..<source.endIndex) {
                    flush()
                    runs.append(.code(String(source[next..<end.lowerBound])))
                    index = source.index(after: end.lowerBound)
                } else {
                    index = next
                }
                continue
            }

            buffer.append(character)
            index = next
        }

        flush()
        return runs.isEmpty ? [.text(source)] : runs
    }
}

// MARK: - 块级切分

/// 一个排版块。
struct MarkdownBlock: Identifiable {
    enum Kind: Equatable {
        case heading(Int)
        case paragraph
        case listItem(String)
        case quote
        case code(String?)
        case math
        case table(header: [String], rows: [[String]])
        /// 水平分隔线：`---` / `***` / `___`。
        case divider
    }

    /// 块的稳定身份：**序号**，而不是随机 UUID。
    ///
    /// 流式每次增量都会重新切块；若每块都生成新 UUID，SwiftUI 会认为「所有块都是新的」，
    /// 于是每一帧把整段回答的视图全部丢掉重建（长回答上是最大的那笔开销）。
    /// 用序号后，只有追加在末尾的新块是「新插入」，前面的块全部原样复用。
    var id: Int = 0
    let kind: Kind
    let text: String

    static func parse(_ source: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var index = 0
        let lines = source.components(separatedBy: "\n")

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(MarkdownBlock(kind: .paragraph, text: paragraph.joined(separator: "\n")))
            paragraph.removeAll()
        }

        while index < lines.count {
            // 流式未闭合的围栏 / 标题起始符先整行隐藏，等字节到齐再显示。
            guard let raw = MarkdownSanitizer.line(lines[index]) else {
                index += 1
                continue
            }
            let line = raw.trimmingCharacters(in: .whitespaces)

            // 围栏代码块：``` 与 ~~~ 都支持；未闭合时把后续内容当代码（流式正常）。
            let fence: String? = line.hasPrefix("```") ? "```"
                : (line.hasPrefix("~~~") ? "~~~" : nil)
            if let fence {
                flushParagraph()
                let language = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                index += 1
                while index < lines.count,
                      !lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    code.append(lines[index])
                    index += 1
                }
                index += 1
                blocks.append(MarkdownBlock(kind: .code(language.isEmpty ? nil : language),
                                            text: code.joined(separator: "\n")))
                continue
            }

            // 独立公式：$$ ... $$ 或 \[ ... \]
            if line == "$$" || line == "\\[" {
                flushParagraph()
                let closing = line == "$$" ? "$$" : "\\]"
                var body: [String] = []
                index += 1
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces) != closing {
                    body.append(lines[index])
                    index += 1
                }
                index += 1
                blocks.append(MarkdownBlock(kind: .math, text: body.joined(separator: " ")))
                continue
            }

            // 单行写完的独立公式：$$ x^2 $$ 或 \[ x^2 \]
            if (line.hasPrefix("$$") && line.hasSuffix("$$") && line.count > 4)
                || (line.hasPrefix("\\[") && line.hasSuffix("\\]") && line.count > 4) {
                flushParagraph()
                let inner = line.dropFirst(2).dropLast(2).trimmingCharacters(in: .whitespaces)
                blocks.append(MarkdownBlock(kind: .math, text: inner))
                index += 1
                continue
            }

            // 水平分隔线：--- / *** / ___（至少三个同类符号，允许中间夹空格）。
            // 必须在表格之前判断，但表格分隔行带 `|`，不会被误判。
            if isHorizontalRule(line) {
                flushParagraph()
                blocks.append(MarkdownBlock(kind: .divider, text: ""))
                index += 1
                continue
            }

            if line.isEmpty {
                flushParagraph()
                index += 1
                continue
            }

            if let (level, content) = heading(line) {
                flushParagraph()
                blocks.append(MarkdownBlock(kind: .heading(level), text: content))
                index += 1
                continue
            }

            // 表格：连续的 `|` 行；也支持 `a | b` 这种无前导竖线、紧跟分隔行的写法。
            // 单行（流式还没写完）也渲染成表头，绝不把裸竖线留在正文里。
            if isTableStart(lines, at: index) {
                var rows: [[String]] = []
                while index < lines.count, let cells = tableCells(lines[index]) {
                    if !isSeparatorRow(lines[index]) { rows.append(cells) }
                    index += 1
                }
                flushParagraph()
                if let header = rows.first {
                    blocks.append(MarkdownBlock(kind: .table(header: header,
                                                            rows: Array(rows.dropFirst())),
                                                text: ""))
                }
                continue
            }

            if let (marker, content) = listItem(line) {
                flushParagraph()
                blocks.append(MarkdownBlock(kind: .listItem(marker), text: content))
                index += 1
                continue
            }

            if line.hasPrefix(">") {
                flushParagraph()
                var quoted: [String] = []
                while index < lines.count {
                    let current = lines[index].trimmingCharacters(in: .whitespaces)
                    guard current.hasPrefix(">") else { break }
                    quoted.append(String(current.dropFirst()).trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                blocks.append(MarkdownBlock(kind: .quote, text: quoted.joined(separator: "\n")))
                continue
            }

            // 单竖线行（| 说明 |）没构成表格时去掉首尾竖线，别让裸管道符留在正文里。
            var bodyLine = raw
            let trimmedBody = bodyLine.trimmingCharacters(in: .whitespaces)
            if trimmedBody.hasPrefix("|") {
                bodyLine = String(trimmedBody.dropFirst()).trimmingCharacters(in: .whitespaces)
                if bodyLine.hasSuffix("|") {
                    bodyLine = String(bodyLine.dropLast()).trimmingCharacters(in: .whitespaces)
                }
            }
            paragraph.append(bodyLine)
            index += 1
        }

        flushParagraph()
        if blocks.isEmpty {
            return [MarkdownBlock(kind: .paragraph, text: source)]
        }
        for index in blocks.indices { blocks[index].id = index }
        return blocks
    }

    private static func parseCells(_ line: String) -> [String] {
        var body = line.trimmingCharacters(in: .whitespaces)
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|") { body.removeLast() }
        return body.components(separatedBy: "|").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
    }

    /// 一行是否含至少两个单元格（能构成表格行）。
    private static func tableCells(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        let cells = parseCells(trimmed)
        return cells.count >= 2 ? cells : nil
    }

    /// `| --- | :---: |` 这种分隔行。
    private static func isSeparatorRow(_ line: String) -> Bool {
        guard let cells = tableCells(line) else { return false }
        return cells.allSatisfy { cell in
            let t = cell.trimmingCharacters(in: .whitespaces)
            return t.contains("-") && t.allSatisfy { $0 == "-" || $0 == ":" || $0 == " " }
        }
    }

    /// 是否从这里开始一段表格：带前导 `|`，或紧跟一条分隔行。
    private static func isTableStart(_ lines: [String], at index: Int) -> Bool {
        let line = lines[index].trimmingCharacters(in: .whitespaces)
        guard tableCells(line) != nil else { return false }
        if line.hasPrefix("|") { return true }
        return index + 1 < lines.count && isSeparatorRow(lines[index + 1])
    }

    /// 水平分隔线：只由一种符号（- / * / _）组成、至少三个。
    private static func isHorizontalRule(_ line: String) -> Bool {
        let compact = line.filter { !$0.isWhitespace }
        guard compact.count >= 3, let first = compact.first else { return false }
        guard first == "-" || first == "*" || first == "_" else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func heading(_ line: String) -> (Int, String)? {
        var level = 0
        for character in line {
            if character == "#" { level += 1 } else { break }
        }
        // CommonMark：`#` 后必须有空格；`#话题` 不算标题，避免误伤话题标签。
        guard level > 0, level <= 6 else { return nil }
        let rest = line.dropFirst(level)
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        var content = rest.trimmingCharacters(in: .whitespaces)
        // 部分模型写 `## 标题 ##`：去掉行尾闭合的 #，不让它留在标题里。
        while content.hasSuffix("#") { content.removeLast() }
        content = content.trimmingCharacters(in: .whitespaces)
        return content.isEmpty ? nil : (level, content)
    }

    private static func listItem(_ line: String) -> (String, String)? {
        // 任务列表要排在普通 `- ` 之前判断。
        let tasks: [(String, String)] = [
            ("- [ ] ", "☐"), ("- [x] ", "☑"), ("- [X] ", "☑"),
            ("* [ ] ", "☐"), ("* [x] ", "☑"), ("* [X] ", "☑"),
            ("+ [ ] ", "☐"), ("+ [x] ", "☑"),
        ]
        for (prefix, marker) in tasks where line.hasPrefix(prefix) {
            return (marker, String(line.dropFirst(prefix.count)))
        }
        for prefix in ["- ", "* ", "+ ", "• "] where line.hasPrefix(prefix) {
            return ("•", String(line.dropFirst(prefix.count)))
        }
        let digits = line.prefix { $0.isNumber }
        if !digits.isEmpty {
            let rest = line.dropFirst(digits.count)
            if rest.hasPrefix(". ") || rest.hasPrefix(") ") {
                return (String(digits) + ".", String(rest.dropFirst(2)))
            }
        }
        return nil
    }
}

// MARK: - 深度思考区

/// 思考过程单独成区，默认收起：正文不再被 `> 思考：` 引用块污染。
/// 流式思考中标题显示「正在深度思考…」；结束后点标题可展开灰色小字回看。
struct ThinkBlockView: View {

    let text: String
    /// 正文还没到达、思考仍在进行中。
    var streaming = false

    @LocalState private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain.head.profile")
                        .font(.system(size: 11, weight: .medium))
                    Text(streaming ? "正在深度思考…" : "已深度思考")
                        .font(.system(size: 11.5, weight: .medium))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                Text(MarkdownSanitizer.plain(text))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .padding(.horizontal, 11)
                    .padding(.bottom, 9)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }
}

// MARK: - 搜索引用块

/// 消息底部的来源列表：与网页版「已搜索到 N 个网页」同一层级的信息，
/// 正文角标编号与这里的序号一一对应，点任意一条打开原网页。
/// 默认**全部折叠**（和思考区一样只留一行标题），点标题才打开；
/// 打开后先给前几条预览，来源太多时再点「展开全部」，避免长列表淹没正文。
struct CitationBlockView: View {

    let sources: [SearchSource]

    /// 第一级展开最多展示的条数。
    private static let previewLimit = 5

    /// 是否展开列表（默认 false = 一条都不展示）。
    @LocalState private var isOpen = false
    /// 展开后是否显示全部（否则只给预览）。
    @LocalState private var showAll = false

    private var visibleSources: [SearchSource] {
        guard isOpen else { return [] }
        return showAll ? sources : Array(sources.prefix(Self.previewLimit))
    }

    private var hiddenCount: Int { max(0, sources.count - Self.previewLimit) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 整行标题就是开关：默认只看到这一行，点开才出列表。
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isOpen.toggle()
                    if !isOpen { showAll = false }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "globe")
                        .font(.system(size: 11, weight: .medium))
                    Text("已搜索到 \(sources.count) 个网页")
                        .font(.system(size: 11.5, weight: .medium))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOpen {
                Divider().opacity(0.45)

                ForEach(Array(visibleSources.enumerated()), id: \.element.id) { index, source in
                    if index > 0 { Divider().opacity(0.25) }
                    CitationRow(source: source)
                }

                if showAll || hiddenCount > 0 {
                    Divider().opacity(0.45)
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            if showAll {
                                // 收起：回到完全折叠，一点来源都不留。
                                isOpen = false
                                showAll = false
                            } else {
                                showAll = true
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(showAll ? "收起来源" : "展开全部 \(sources.count) 个来源")
                                .font(.system(size: 11.5, weight: .medium))
                            Image(systemName: showAll ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
        .padding(.top, 2)
    }
}

private struct CitationRow: View {

    let source: SearchSource
    @LocalState private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Text("\(source.index)")
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.accentColor)
                .frame(width: 18, height: 18)
                .background(Capsule().fill(Color.accentColor.opacity(0.13)))

            VStack(alignment: .leading, spacing: 2) {
                Text(source.displayTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                if !source.displaySite.isEmpty {
                    Text(source.displaySite)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if source.link != nil {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 3)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .background(hovering ? Color.primary.opacity(0.035) : Color.clear)
        .onHover { hovering = $0 }
        .onTapGesture {
            if let link = source.link { NSWorkspace.shared.open(link) }
        }
        .help(source.url)
    }
}
