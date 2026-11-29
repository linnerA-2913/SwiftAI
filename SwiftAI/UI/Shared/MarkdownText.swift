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
    /// 流式生成中（决定是否做 token 淡入）。
    var showsCaret: Bool = false
    /// 深度思考的过程文本：单独渲染成可折叠的思考区，不混进正文。
    var thinking: String? = nil

    /// 正文可用宽度（由下面的 preference 量出来），用于 Mermaid 按实际宽度渲染。
    @LocalState private var contentWidth: CGFloat = 640

    // MARK: 流式入场淡入
    //
    // SwiftUI 的 `Text` 是整体排版，没法给「最新几个字」单独挂动画；
    // 于是退一步：每次新内容到达，让最后一个块整体从 0.86 快速淡到 1。
    // 时长跟着「相邻两批内容的间隔」走——流快则淡入快（几乎无感），
    // 流慢则淡入慢（不会一个字一个字硬蹦出来）。
    /// 最近三批内容的字符数（最新在末尾）。
    ///
    /// 逐 token 淡入的关键：**按批次的「年龄」给不同透明度**，而不是给整段一个 alpha。
    /// 每来一批，旧批次自动降一级、最老的一批并入正文（实心）——
    /// 于是每个 token 都会经历 0.38 → 0.66 → 0.86 → 1 的过程，
    /// 而且渲染次数不变（本来每批就要重画一次）。
    @LocalState private var recentDeltas: [Int] = []
    /// 流停顿时把残留的半透明批次提到实心。
    @LocalState private var decayToken = 0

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
                    .transition(StreamMotion.componentInsert)
            }
            if hasBody {
                ForEach(blocks) { block in
                    let isLast = block.id == blocks.count - 1 && sources.isEmpty
                    view(for: block, isLast: isLast)
                        // 正文只淡入；代码块/表格/图片/图表这类「组件」带一点上浮。
                        .transition(block.isComponent ? StreamMotion.componentInsert : StreamMotion.insert)
                }
            }
            // 搜索引用块：来源先于正文到达时也能先显示（流式过程中逐步补齐）。
            if !sources.isEmpty {
                CitationBlockView(sources: sources)
                    .transition(StreamMotion.componentInsert)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: ContentWidthKey.self, value: proxy.size.width)
            }
        )
        .onPreferenceChange(ContentWidthKey.self) { width in
            if width > 1, abs(width - contentWidth) > 0.5 { contentWidth = width }
        }
        .onChange(of: text.count) { oldCount, newCount in
            guard showsCaret, newCount > oldCount else {
                recentDeltas.removeAll()
                return
            }
            recentDeltas.append(min(newCount - oldCount, 80))
            if recentDeltas.count > 3 { recentDeltas.removeFirst() }

            // 流停下来时（>200ms 没有新内容）把还没升到实心的批次拉满，
            // 否则暂停时最后几个字会一直半透明。
            decayToken &+= 1
            let token = decayToken
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard decayToken == token, !recentDeltas.isEmpty else { return }
                recentDeltas.removeAll()
            }
        }
        // 只在「块的数量」变化时开动画：文本增量不触发过渡，避免每个字都做布局动画。
        // 用短促缓出而不是弹簧——弹簧会过冲，插入块时整段会上下回弹一下。
        .animation(StreamMotion.settle, value: blocks.count)
        .animation(StreamMotion.settle, value: sources.count)
        .animation(StreamMotion.settle, value: thinking?.isEmpty ?? true)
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
            // 六级标题各有各的字号与字重（原来 1~6 级只差 1~2pt，几乎看不出层级）。
            let style = Self.headingStyle(level)
            rich(block.text, size: style.size)
                .lineSpacing(style.lineSpacing)
                .font(.system(size: style.size, weight: style.weight))
                .foregroundStyle(level >= 6 ? Color.secondary : color)
                .padding(.top, style.topPadding)
                .padding(.bottom, style.bottomPadding)

        case .paragraph:
            bodyText(block.text, size: 14, isTail: isLast)
                .lineSpacing(6.8)
                .foregroundStyle(color)

        case .listItem(let marker):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(marker)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 14, alignment: .trailing)
                bodyText(block.text, size: 14, isTail: isLast)
                    .lineSpacing(6.8)
                    .foregroundStyle(color)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 4)

        case .quote:
            HStack(alignment: .top, spacing: 9) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.primary.opacity(0.18))
                    .frame(width: 3)
                bodyText(block.text, size: 13.5, isTail: isLast)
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

        case .image(let url, let alt):
            RemoteImageBlock(urlString: url, alt: alt)

        case .mermaid(let code, let closed):
            MermaidBlock(code: code, closed: closed, availableWidth: contentWidth)
        }
    }

    /// 六级标题的字号 / 字重 / 间距（H1 明显大于正文，逐级递减）。
    private struct HeadingStyle {
        var size: CGFloat
        var weight: Font.Weight
        var lineSpacing: CGFloat
        var topPadding: CGFloat
        var bottomPadding: CGFloat
    }

    private static func headingStyle(_ level: Int) -> HeadingStyle {
        switch level {
        case 1:  return HeadingStyle(size: 21, weight: .bold, lineSpacing: 5, topPadding: 12, bottomPadding: 2)
        case 2:  return HeadingStyle(size: 18.5, weight: .bold, lineSpacing: 5, topPadding: 10, bottomPadding: 1)
        case 3:  return HeadingStyle(size: 16.5, weight: .semibold, lineSpacing: 4.5, topPadding: 8, bottomPadding: 1)
        case 4:  return HeadingStyle(size: 15, weight: .semibold, lineSpacing: 4, topPadding: 6, bottomPadding: 0)
        case 5:  return HeadingStyle(size: 14, weight: .medium, lineSpacing: 4, topPadding: 4, bottomPadding: 0)
        default: return HeadingStyle(size: 13, weight: .medium, lineSpacing: 4, topPadding: 3, bottomPadding: 0)
        }
    }

    private var color: Color {
        isError ? Color.red.opacity(0.9) : Color.primary
    }

    /// 把一段文字里的公式、行内代码切出来，拼成一个可换行的 `Text`。
    /// macOS 26 起 `Text + Text` 已弃用，改用 `Text("\(a)\(b)")` 插值拼接，
    /// 被插入的 Text 会保留各自的字体、颜色、基线偏移等样式。
    ///
    /// 结果按（字号 + 原文）缓存：流式过程中只有最后一段在变，
    /// 前面的段落每帧重建 `Text` 树纯属浪费——缓存后未变化的段落只剩一次查表。
    private func rich(_ string: String, size: CGFloat) -> Text {
        let key = "\(Int(size * 10))|\(string)" as NSString
        if let cached = Self.richCache.object(forKey: key) { return cached.text }
        let built = Self.buildRich(string, size: size)
        Self.richCache.setObject(TextBox(built), forKey: key)
        return built
    }

    private static func buildRich(_ string: String, size: CGFloat) -> Text {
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

        return result
    }

    private final class TextBox {
        let text: Text
        init(_ text: Text) { self.text = text }
    }

    /// 正文（段落 / 列表 / 引用）专用：把「本次新到的字符」切出来单独给一个透明度，
    /// 实现逐 token 淡入。
    ///
    /// SwiftUI 的 `Text` 不能只对其中一段做透明度动画，但可以拆成两个 `Text` 再拼起来：
    /// 仍然按同一段落排版（换行、对齐、选中都不变），只是新到的那一段 alpha 更低。
    private func bodyText(_ string: String, size: CGFloat, isTail: Bool) -> Text {
        guard showsCaret, isTail, !recentDeltas.isEmpty else {
            return rich(string, size: size)
        }

        // 从末尾往前切出最近几批；切点不安全就整体退回实心。
        var slices: [(text: String, alpha: Double)] = []
        var head = string
        let alphas: [Double] = [0.38, 0.66, 0.86]
        for (level, delta) in recentDeltas.reversed().enumerated() {
            // `recentDeltas` 记的是**整条消息**的增量，而这里拿到的是**单个块**的文本，
            // 两者长度没有可比性：最后一块往往比一批增量短，直接用 `head.count > delta`
            // 会一路 break，于是短块上根本看不到淡入。这里把增量夹到块的可用长度内。
            let take = min(delta, max(head.count - 1, 0))
            guard take > 0 else { break }
            let cut = head.index(head.startIndex, offsetBy: head.count - take)
            let offset = string.distance(from: string.startIndex, to: cut)
            guard Self.isSafeSplit(string, at: offset) else {
                return rich(string, size: size)
            }
            slices.append((String(head[cut...]), alphas[min(level, alphas.count - 1)]))
            head = String(head[..<cut])
        }
        guard !slices.isEmpty else { return rich(string, size: size) }

        var result = rich(head, size: size)
        for slice in slices.reversed() {
            let piece = rich(slice.text, size: size)
                .foregroundColor(color.opacity(slice.alpha))
            result = Text("\(result)\(piece)")
        }
        return result
    }

    /// 切分点不能落在 Markdown 标记中间，否则 `**` / 反引号会短暂漏出来。
    private static func isSafeSplit(_ text: String, at offset: Int) -> Bool {
        guard offset > 0, offset < text.count else { return false }
        let markers: Set<Character> = ["*", "_", "`", "~", "$", "\\"]
        var index = text.startIndex
        var position = 0
        var window: [Character] = []
        while index < text.endIndex, position <= offset + 1 {
            if position >= offset - 2 { window.append(text[index]) }
            index = text.index(after: index)
            position += 1
        }
        return !window.contains { markers.contains($0) }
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

            // 横纵都能滚：模型偶尔吐出几百行代码，全量摊开会把整个会话卡住。
          ScrollView([.horizontal, .vertical], showsIndicators: false) {
                Text(code)
                    .font(.system(size: 12.5, design: .monospaced))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 420)
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
        // 裁到圆角边界内：内部图标旋转 / 高光扫动不会溢出卡片。
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - 独立公式

struct MathBlockView: View {

    let latex: String
    var color: NSColor = .labelColor

    /// MathJax 渲染结果（异步）。拿到之前先用 mini 引擎出的图顶着，绝不闪源码。
    @LocalState private var image: NSImage?

    var body: some View {
        HStack {
            Spacer(minLength: 0)
            if let image {
                Image(nsImage: image)
                    .interpolation(.high)
            } else if let native = MathRenderer.render(latex, fontSize: 15, color: color, display: true) {
                Image(nsImage: native.image)
                    .interpolation(.high)
            } else {
                Text(latex)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        // MathJax 覆盖矩阵 / aligned / cases / 复杂定界符等 mini 引擎做不到的语法。
        .task(id: latex) {
            image = await MathJaxRenderer.shared.render(
                latex: latex,
                fontSize: 15,
                display: true,
                color: color
            )
        }
    }
}

// MARK: - 表格

struct MarkdownTable: View {

    let header: [String]
    let rows: [[String]]
    var color: Color = .primary

    /// 锁定的列宽。
    ///
    /// `Grid` 的列宽原本由「当前最宽的格子」决定，流式每补一行就可能整体重排一次，
    /// 看起来就是表格在抖动。这里在拿到「表头 + 第一行」后把列宽定死，后续补行只换内容不动宽度。
    @LocalState private var columnWidths: [CGFloat] = []

    var body: some View {
        ScrollView([.horizontal, .vertical], showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(header.enumerated()), id: \.offset) { index, cell in
                        cellView(cell, isHeader: true, index: index)
                    }
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    Divider().opacity(0.5)
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { column, cell in
                            cellView(cell, isHeader: false, index: column)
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
        // 行数很多的表（搜索结果汇总常见）限高滚动，避免一次布局几万像素。
        .frame(maxHeight: 480)
        // 表头 + 第一行到齐后锁定列宽（之后补行不再触发重排）。
        .task(id: widthLockKey) { lockColumnWidths() }
    }

    /// 只有「表头 + 第一行」参与定宽，因此这个 key 一旦稳定就不再变。
    private var widthLockKey: String {
        header.joined(separator: "\u{1F}") + "#" + (rows.first?.joined(separator: "\u{1F}") ?? "")
    }

    private func lockColumnWidths() {
        guard columnWidths.isEmpty, !header.isEmpty, let firstRow = rows.first else { return }
        columnWidths = header.indices.map { index in
            let head = Self.textWidth(header[index], weight: .semibold)
            let body = index < firstRow.count ? Self.textWidth(firstRow[index], weight: .regular) : 0
            // 上下留出内边距；太窄的列给个下限，太长的列封顶（超出靠换行）。
            return min(max(max(head, body) + 22, 84), 320)
        }
    }

    private static func textWidth(_ text: String, weight: NSFont.Weight) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 13, weight: weight)
        return (MarkdownSanitizer.plain(text) as NSString).size(withAttributes: [.font: font]).width
    }

    private func cellView(_ text: String, isHeader: Bool, index: Int) -> some View {
        let locked = columnWidths.indices.contains(index) ? columnWidths[index] : nil
        return Text(MarkdownSanitizer.plain(text))
            .font(.system(size: 13, weight: isHeader ? .semibold : .regular))
            .foregroundStyle(isHeader ? color : color.opacity(0.92))
            .lineSpacing(3)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: locked == nil ? .infinity : nil, alignment: .leading)
            .frame(width: locked, alignment: .leading)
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
        /// 独占一行的图片：`![alt](url)`（模型输出的配图 / Qwen 生图链接）。
        case image(url: String, alt: String)
        /// ```mermaid 代码块。`closed` 为 false 表示流式还没收尾，先按源码显示。
        case mermaid(code: String, closed: Bool)
    }

    /// 块的稳定身份：**序号**，而不是随机 UUID。
    ///
    /// 流式每次增量都会重新切块；若每块都生成新 UUID，SwiftUI 会认为「所有块都是新的」，
    /// 于是每一帧把整段回答的视图全部丢掉重建（长回答上是最大的那笔开销）。
    /// 用序号后，只有追加在末尾的新块是「新插入」，前面的块全部原样复用。
    var id: Int = 0
    let kind: Kind
    let text: String

    /// 代码块 / 表格 / 图片 / 图表 / 公式 / 分隔线属于「组件」：
    /// 它们是一次性出现的离散内容，入场可以带一点上浮。
    var isComponent: Bool {
        switch kind {
        case .code, .table, .image, .mermaid, .math, .divider: return true
        case .paragraph, .heading, .listItem, .quote: return false
        }
    }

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
                var closed = false
                index += 1
                while index < lines.count {
                    if lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                        closed = true
                        break
                    }
                    code.append(lines[index])
                    index += 1
                }
                index += 1
                let body = code.joined(separator: "\n")
                if language.lowercased().hasPrefix("mermaid") {
                    // 未闭合时先按源码显示：半张图渲染出来只会更难看。
                    blocks.append(MarkdownBlock(kind: .mermaid(code: body, closed: closed), text: body))
                } else {
                    blocks.append(MarkdownBlock(kind: .code(language.isEmpty ? nil : language), text: body))
                }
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

            if let (alt, url) = standaloneImage(line) {
                flushParagraph()
                blocks.append(MarkdownBlock(kind: .image(url: url, alt: alt), text: ""))
                index += 1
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
            paragraph.append(Self.linkifyInlineImages(bodyLine))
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

    /// `![alt](url)` 独占一行才算图片块；混在文字中间的不处理（避免把段落切碎）。
    private static let imageRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^!\[([^\]]*)\]\(([^)\s]+)\)$"#
    )

    private static func standaloneImage(_ line: String) -> (String, String)? {
        guard line.hasPrefix("!["), line.hasSuffix(")"), let regex = imageRegex else { return nil }
        let range = NSRange(location: 0, length: (line as NSString).length)
        guard let match = regex.firstMatch(in: line, range: range), match.numberOfRanges == 3 else { return nil }
        let ns = line as NSString
        let alt = ns.substring(with: match.range(at: 1))
        let url = ns.substring(with: match.range(at: 2))
        return (alt, url)
    }

    /// 段落里夹着的 `![alt](url)`：`AttributedString` 不支持内联图片，会静默吞掉，
    /// 这里退化成普通链接，至少内容不丢、还能点开。
    private static let inlineImageRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"!\[([^\]]*)\]\(([^)\s]+)\)"#
    )

    private static func linkifyInlineImages(_ line: String) -> String {
        guard line.contains("!["), let regex = inlineImageRegex else { return line }
        let range = NSRange(location: 0, length: (line as NSString).length)
        return regex.stringByReplacingMatches(in: line, range: range, withTemplate: "[$1]($2)")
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
    /// 思考超过 1.5s 才亮出实时窗口：太短的思考一闪而过反而干扰。
    @LocalState private var liveWindow = false

    // 净化结果缓存：`MarkdownSanitizer.plain()` 在 100KB 文本上要 12ms，
    // 展开状态下每次思考更新都会跑一遍，直接就是肉眼可见的顿挫。
    // 以文本本身为键，命中只要一次字符串哈希。
    private final class TextBox {
        let value: String
        init(_ value: String) { self.value = value }
    }

    private static let plainCache: NSCache<NSString, TextBox> = {
        let cache = NSCache<NSString, TextBox>()
        cache.countLimit = 12
        return cache
    }()

    /// 取最后 `limit` 个字符（尽量从整行开始），用于实时窗口。
    private static func recentTail(of text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let cut = text.index(text.endIndex, offsetBy: -limit)
        let lineBreak = text[cut...].firstIndex(of: "\n")
        let start = lineBreak.map { text.index(after: $0) } ?? cut
        return "…" + text[start...]
    }

    private static func cachedPlain(_ text: String) -> String {
        let key = text as NSString
        if let hit = plainCache.object(forKey: key) { return hit.value }
        let value = MarkdownSanitizer.plain(text)
        plainCache.setObject(TextBox(value), forKey: key)
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain.head.profile")
                        .font(.system(size: 11, weight: .medium))
                    // 思考进行中：和「正在思考」同一套扫光（CATextLayer + CAGradientLayer
                    // 遮罩动画，跑在渲染服务器上，主线程零唤醒）；结束后回到静态文字。
                    if streaming {
                        ShimmerLabel(text: "正在深度思考…", fontSize: 11.5, weight: .medium)
                            .frame(height: 14)
                            // 不让原生视图吃掉点击：整行仍是展开/收起的按钮。
                            .allowsHitTesting(false)
                    } else {
                        Text("已深度思考")
                            .font(.system(size: 11.5, weight: .medium))
                    }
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
                Text(Self.cachedPlain(text))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .padding(.horizontal, 11)
                    .padding(.bottom, 9)
            } else if streaming, liveWindow {
                // 实时思考窗口：固定高度，只显示最新的一段（贴底裁切）。
                // 既有「窗口」的实体感，又不会因为思考很长把气泡撑爆。
                Text(Self.cachedPlain(Self.recentTail(of: text, limit: 420)))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineSpacing(3.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 92, alignment: .bottom)
                    // 持续透明度渐变：越靠近书写位置越淡，向上逐渐变实——
                    // 新思考「浮出来」，旧思考随之上移并变实心，跟正文的 token 淡入同一套语言。
                    .mask(alignment: .bottom) {
                        LinearGradient(
                            stops: [
                                .init(color: .black, location: 0),
                                .init(color: .black, location: 0.45),
                                .init(color: .black.opacity(0.55), location: 0.82),
                                .init(color: .black.opacity(0.22), location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .clipped()
                    .padding(.horizontal, 11)
                    .padding(.bottom, 9)
                    .transition(.opacity)
            }
        }
        // 实时窗口出现/隐藏、思考结束收成折叠态、以及整块高度变化，都走淡入淡出。
        .animation(StreamMotion.settle, value: liveWindow)
        .animation(StreamMotion.settle, value: streaming)
        .animation(StreamMotion.settle, value: expanded)
        // 流式思考满 1.5s 才展开；思考一结束立刻收回折叠态。
        .task(id: streaming) {
            guard streaming else {
                liveWindow = false
                return
            }
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, streaming else { return }
            withAnimation(.easeOut(duration: 0.2)) { liveWindow = true }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
        // 裁到圆角边界内：内部图标旋转 / 高光扫动不会溢出卡片。
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - 错误

/// 错误 / 中断说明：和「已搜索到 N 个网页」同一套卡片外观，
/// 但没有可展开的内容——标题本身就是全文，图标换成故障三角。
struct ErrorBlockView: View {

    let text: String

    private static let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 11, weight: .medium))
                // 与文字首行视觉对齐
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 12.5))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        // 正常配色：和「已搜索到 N 个网页」那张卡片一致，靠图标和文案表达状态，不上红色。
        .foregroundStyle(.secondary)
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(Self.shape.fill(Color.primary.opacity(0.045)))
        .overlay(Self.shape.strokeBorder(Color.primary.opacity(0.07), lineWidth: 1))
        .clipShape(Self.shape)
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

// MARK: - 图片

/// 独占一行的图片块：异步下载、自适应宽度、点击用浏览器打开。
struct RemoteImageBlock: View {

    let urlString: String
    var alt: String = ""

    @LocalState private var image: NSImage?
    @LocalState private var failed = false

    private var url: URL? { URL(string: urlString) }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                    .onTapGesture { open() }
                    .help(alt.isEmpty ? "点击在浏览器中打开" : alt)
            } else if failed {
                placeholder(icon: "photo.badge.exclamationmark", text: alt.isEmpty ? "图片加载失败" : alt)
            } else {
                placeholder(icon: "photo", text: alt.isEmpty ? "正在加载图片…" : alt, spinner: true)
            }
        }
        // 换对话 / 换 URL 时重新加载；视图消失时任务自动取消。
        .task(id: urlString) { await load() }
    }

    private func load() async {
        guard let url else {
            failed = true
            return
        }
        if let cached = RemoteImageLoader.shared.cachedImage(for: url) {
            image = cached
            return
        }
        failed = false
        let loaded = await RemoteImageLoader.shared.image(for: url)
        image = loaded
        failed = loaded == nil
    }

    private func open() {
        if let url { NSWorkspace.shared.open(url) }
    }

    private func placeholder(icon: String, text: String, spinner: Bool = false) -> some View {
        HStack(spacing: 8) {
            if spinner {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: icon).font(.system(size: 12))
            }
            Text(text)
                .font(.system(size: 12))
                .lineLimit(2)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
        // 裁到圆角边界内：内部图标旋转 / 高光扫动不会溢出卡片。
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - Mermaid

/// Mermaid 图：等代码块闭合后交给 `MermaidRenderer` 出图；
/// 还在流式（未闭合）或渲染失败时回退成代码块，内容一个字都不丢。
struct MermaidBlock: View {

    let code: String
    var closed: Bool

    @LocalState private var image: NSImage?
    @LocalState private var failed = false

    var body: some View {
        Group {
            if !closed {
                CodeBlockView(code: code, language: "mermaid")
            } else if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    // 图表当成「插图」而不是「整屏」：宽高都收到 460pt 以内等比缩放，
                    // 竖向流程图也不会再把对话区占满。图形本身居中显示。
                    .frame(maxWidth: displayWidth, maxHeight: 460)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .frame(maxWidth: .infinity, alignment: .center)
            } else if failed {
                CodeBlockView(code: code, language: "mermaid（渲染失败）")
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在渲染图表…").font(.system(size: 12))
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(0.045))
                )
            }
        }
        .task(id: closed ? "\(Int(displayWidth))|\(code)" : "waiting") {
            guard closed, !code.isEmpty else { return }
            // 拖动窗口时宽度连续变化，每次都渲染会排队好几张图；等它停下来再说。
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            // 直接按「最终显示宽度」渲染：1:1 显示最清晰，也不用二次缩放。
            let rendered = await MermaidRenderer.shared.render(code: code, width: displayWidth)
            image = rendered
            failed = rendered == nil
        }
    }

    /// 由外层传进来的正文宽度（没有时按 640 估算）。
    var availableWidth: CGFloat = 640

    /// 图表最大显示宽度：正文宽度的七成、且不超过 460pt；
    /// 高度上限 460pt。两者一起等比约束，长流程图不会占满整屏。
    private var displayWidth: CGFloat {
        min(460, max(260, availableWidth * 0.7))
    }
}

/// 量正文宽度的 preference（Mermaid 用）。
private struct ContentWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 640
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
