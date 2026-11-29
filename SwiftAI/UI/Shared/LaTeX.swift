import AppKit
import CoreText
import SwiftUI

// MARK: - 极简 LaTeX 数学排版

/// 把模型输出里常见的公式（分数、根号、上下标、希腊字母、求和积分、重音、括号）
/// 真正排成图形，再交给 `Text(Image(...))` 内联进段落。
///
/// 为什么不用 KaTeX / MathJax：那需要 WKWebView，一条消息一个网页既重又难以和文本混排；
/// 这里只需要覆盖对话里真实出现的那一小类写法，自绘反而更可控、也不引入依赖。
/// 遇到不认识的命令不会崩，也不会吞字——会原样按文字画出来。
indirect enum MathAtom {
    case run(String, italic: Bool, bold: Bool)
    case hbox([MathAtom])
    case frac(MathAtom, MathAtom)
    case sqrt(MathAtom)
    case script(base: MathAtom, sup: MathAtom?, sub: MathAtom?)
    case accent(MathAtom, String)
    /// 间距，单位是 em。
    case kern(CGFloat)
    case bigOp(String)
}

enum LaTeXParser {

    static func parse(_ source: String) -> MathAtom {
        let chars = Array(source)
        var index = 0
        return .hbox(parseList(chars, &index, terminator: nil))
    }

    // MARK: 解析主循环

    private static func parseList(_ chars: [Character], _ i: inout Int, terminator: Character?) -> [MathAtom] {
        var out: [MathAtom] = []
        var pending = ""
        var pendingItalic = false
        var pendingBold = false

        func flush() {
            guard !pending.isEmpty else { return }
            out.append(.run(pending, italic: pendingItalic, bold: pendingBold))
            pending = ""
        }

        func append(_ text: String, italic: Bool, bold: Bool = false) {
            if pendingItalic != italic || pendingBold != bold {
                flush()
                pendingItalic = italic
                pendingBold = bold
            }
            pending += text
        }

        while i < chars.count {
            let c = chars[i]
            if let terminator, c == terminator { i += 1; break }
            if c == "}" { break }

            switch c {
            case "{":
                flush()
                i += 1
                out.append(.hbox(parseList(chars, &i, terminator: "}")))

            case "^", "_":
                flush()
                i += 1
                let argument = parseArgument(chars, &i)
                let base: MathAtom = out.isEmpty ? .run("", italic: false, bold: false) : out.removeLast()
                out.append(attach(argument, isSuperscript: c == "^", to: base))

            case "\\":
                flush()
                parseCommand(chars, &i, into: &out)

            case " ", "\n", "\t", "&":
                i += 1

            default:
                append(String(c), italic: c.isLetter)
                i += 1
            }
        }

        flush()
        return out
    }

    private static func attach(_ argument: MathAtom, isSuperscript: Bool, to base: MathAtom) -> MathAtom {
        if case .script(let inner, let sup, let sub) = base {
            return .script(base: inner,
                           sup: isSuperscript ? argument : sup,
                           sub: isSuperscript ? sub : argument)
        }
        return .script(base: base,
                       sup: isSuperscript ? argument : nil,
                       sub: isSuperscript ? nil : argument)
    }

    private static func parseArgument(_ chars: [Character], _ i: inout Int) -> MathAtom {
        while i < chars.count, chars[i] == " " { i += 1 }
        guard i < chars.count else { return .run("", italic: false, bold: false) }
        if chars[i] == "{" {
            i += 1
            return .hbox(parseList(chars, &i, terminator: "}"))
        }
        if chars[i] == "\\" {
            var atoms: [MathAtom] = []
            parseCommand(chars, &i, into: &atoms)
            return atoms.count == 1 ? atoms[0] : .hbox(atoms)
        }
        let c = chars[i]
        i += 1
        return .run(String(c), italic: c.isLetter, bold: false)
    }

    // MARK: 命令

    private static func parseCommand(_ chars: [Character], _ i: inout Int, into out: inout [MathAtom]) {
        i += 1 // 跳过反斜杠
        guard i < chars.count else { return }

        // 单字符命令：\, \; \! \{ \} \\ 这类
        if !chars[i].isLetter {
            let c = chars[i]
            i += 1
            switch c {
            case ",": out.append(.kern(0.167))
            case ";", ":": out.append(.kern(0.222))
            case "!": out.append(.kern(-0.167))
            case " ": out.append(.kern(0.25))
            case "\\": out.append(.kern(0.5))
            case "{", "}", "%", "$", "&", "#", "_": out.append(.run(String(c), italic: false, bold: false))
            default: out.append(.run(String(c), italic: false, bold: false))
            }
            return
        }

        var name = ""
        while i < chars.count, chars[i].isLetter {
            name.append(chars[i])
            i += 1
        }

        switch name {
        case "frac", "dfrac", "tfrac":
            let numerator = parseArgument(chars, &i)
            let denominator = parseArgument(chars, &i)
            out.append(.frac(numerator, denominator))

        case "sqrt":
            // 忽略可选的根指数（\sqrt[3]{x}），按平方根排
            if i < chars.count, chars[i] == "[" {
                while i < chars.count, chars[i] != "]" { i += 1 }
                if i < chars.count { i += 1 }
            }
            out.append(.sqrt(parseArgument(chars, &i)))

        case "text", "mathrm", "operatorname", "textrm":
            out.append(upright(parseArgument(chars, &i)))

        case "mathbf", "textbf", "bm":
            out.append(setBold(parseArgument(chars, &i)))

        case "mathbb":
            out.append(.run(blackboard(parseArgument(chars, &i)), italic: false, bold: false))

        case "overline", "bar":
            out.append(.accent(parseArgument(chars, &i), "\u{203E}"))

        case "hat", "widehat":
            out.append(.accent(parseArgument(chars, &i), "\u{02C6}"))

        case "tilde", "widetilde":
            out.append(.accent(parseArgument(chars, &i), "\u{02DC}"))

        case "vec":
            out.append(.accent(parseArgument(chars, &i), "\u{2192}"))

        case "dot":
            out.append(.accent(parseArgument(chars, &i), "\u{02D9}"))

        case "sum", "prod", "int", "oint", "iint", "coprod":
            out.append(.bigOp(symbols[name] ?? name))

        case "lim", "max", "min", "sup", "inf", "log", "ln", "sin", "cos", "tan", "exp", "det", "dim":
            out.append(.run(name, italic: false, bold: false))

        case "quad": out.append(.kern(1.0))
        case "qquad": out.append(.kern(2.0))

        case "left", "right", "big", "Big", "bigg", "Bigg", "bigl", "bigr", "Bigl", "Bigr":
            // 只保留分隔符本身，尺寸缩放先不做
            guard i < chars.count else { return }
            if chars[i] == "\\" {
                var delimiter: [MathAtom] = []
                parseCommand(chars, &i, into: &delimiter)
                out.append(contentsOf: delimiter)
            } else if chars[i] != "." {
                out.append(.run(String(chars[i]), italic: false, bold: false))
                i += 1
            } else {
                i += 1
            }

        default:
            if let symbol = symbols[name] {
                out.append(.run(symbol, italic: false, bold: false))
            } else {
                // 未知命令：原样画出来，至少不会丢内容
                out.append(.run("\\" + name, italic: false, bold: false))
            }
        }
    }

    // MARK: 变换

    private static func upright(_ atom: MathAtom) -> MathAtom {
        switch atom {
        case .run(let text, _, let bold): return .run(text, italic: false, bold: bold)
        case .hbox(let children): return .hbox(children.map(upright))
        case .frac(let a, let b): return .frac(upright(a), upright(b))
        case .sqrt(let a): return .sqrt(upright(a))
        case .script(let base, let sup, let sub):
            return .script(base: upright(base), sup: sup.map(upright), sub: sub.map(upright))
        case .accent(let a, let mark): return .accent(upright(a), mark)
        default: return atom
        }
    }

    private static func setBold(_ atom: MathAtom) -> MathAtom {
        switch atom {
        case .run(let text, let italic, _): return .run(text, italic: italic, bold: true)
        case .hbox(let children): return .hbox(children.map(setBold))
        default: return atom
        }
    }

    private static func blackboard(_ atom: MathAtom) -> String {
        let map: [Character: Character] = [
            "R": "\u{211D}", "N": "\u{2115}", "Z": "\u{2124}",
            "Q": "\u{211A}", "C": "\u{2102}", "P": "\u{2119}",
        ]
        var result = ""
        if case .hbox(let children) = atom {
            for child in children {
                if case .run(let text, _, _) = child {
                    for character in text { result.append(map[character] ?? character) }
                }
            }
        } else if case .run(let text, _, _) = atom {
            for character in text { result.append(map[character] ?? character) }
        }
        return result
    }

    // MARK: 符号表

    private static let symbols: [String: String] = [
        // 希腊字母
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ε", "varepsilon": "ε",
        "zeta": "ζ", "eta": "η", "theta": "θ", "vartheta": "ϑ", "iota": "ι", "kappa": "κ",
        "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ", "pi": "π", "rho": "ρ", "sigma": "σ",
        "tau": "τ", "upsilon": "υ", "phi": "φ", "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π",
        "Sigma": "Σ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",

        // 运算符与关系
        "cdot": "·", "times": "×", "div": "÷", "pm": "±", "mp": "∓", "ast": "∗",
        "approx": "≈", "neq": "≠", "ne": "≠", "leq": "≤", "le": "≤", "geq": "≥", "ge": "≥",
        "ll": "≪", "gg": "≫", "equiv": "≡", "sim": "∼", "simeq": "≃", "propto": "∝",
        "infty": "∞", "partial": "∂", "nabla": "∇", "hbar": "ℏ", "ell": "ℓ",
        "to": "→", "rightarrow": "→", "leftarrow": "←", "Rightarrow": "⇒", "Leftarrow": "⇐",
        "leftrightarrow": "↔", "mapsto": "↦", "uparrow": "↑", "downarrow": "↓",
        "in": "∈", "notin": "∉", "subset": "⊂", "supset": "⊃", "subseteq": "⊆", "supseteq": "⊇",
        "cup": "∪", "cap": "∩", "emptyset": "∅", "forall": "∀", "exists": "∃", "neg": "¬",
        "sum": "∑", "prod": "∏", "int": "∫", "oint": "∮", "iint": "∬", "coprod": "∐",
        "langle": "⟨", "rangle": "⟩", "lfloor": "⌊", "rfloor": "⌋", "lceil": "⌈", "rceil": "⌉",
        "vert": "|", "Vert": "‖", "|": "‖",
        "ldots": "…", "cdots": "⋯", "dots": "…", "vdots": "⋮", "ddots": "⋱",
        "prime": "′", "angle": "∠", "circ": "∘", "bullet": "•", "star": "⋆",
        "oplus": "⊕", "otimes": "⊗", "perp": "⊥", "parallel": "∥", "cong": "≅",
        "degree": "°", "percent": "%", "quad": " ", "qquad": "  ",
    ]
}

// MARK: - 版面盒

/// 一块排好的数学版面：宽度、基线上方高度、基线下方深度，以及把自身画到指定基线上的闭包。
struct MathBox {
    let width: CGFloat
    let ascent: CGFloat
    let descent: CGFloat
    let render: (CGContext) -> Void
}

enum MathLayout {

    static func box(for atom: MathAtom, size: CGFloat, scriptLevel: Int = 0) -> MathBox {
        switch atom {
        case .run(let text, let italic, let bold):
            return textBox(text, size: size, italic: italic, bold: bold)

        case .hbox(let children):
            let boxes = children.map { box(for: $0, size: size, scriptLevel: scriptLevel) }
            return horizontal(boxes)

        case .frac(let numerator, let denominator):
            let childSize = size * 0.72
            return fraction(box(for: numerator, size: childSize, scriptLevel: scriptLevel + 1),
                            box(for: denominator, size: childSize, scriptLevel: scriptLevel + 1),
                            size: size)

        case .sqrt(let content):
            return radical(box(for: content, size: size, scriptLevel: scriptLevel), size: size)

        case .script(let base, let sup, let sub):
            let baseBox = box(for: base, size: size, scriptLevel: scriptLevel)
            let childSize = size * 0.7
            let supBox = sup.map { box(for: $0, size: childSize, scriptLevel: scriptLevel + 1) }
            let subBox = sub.map { box(for: $0, size: childSize, scriptLevel: scriptLevel + 1) }
            return scripted(baseBox, sup: supBox, sub: subBox, size: size)

        case .accent(let base, let mark):
            return accented(box(for: base, size: size, scriptLevel: scriptLevel), mark: mark, size: size)

        case .kern(let em):
            return MathBox(width: em * size, ascent: 0, descent: 0) { _ in }

        case .bigOp(let symbol):
            return textBox(symbol, size: size * 1.15, italic: false, bold: false)
        }
    }

    // MARK: 基础构件

    static func textBox(_ text: String, size: CGFloat, italic: Bool, bold: Bool) -> MathBox {
        guard !text.isEmpty else { return MathBox(width: 0, ascent: 0, descent: 0) { _ in } }
        let font = makeFont(size: size, italic: italic, bold: bold)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            // 让线条颜色来自 CGContext，这样同一份版面可以按浅色/深色分别出图
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        return MathBox(width: width, ascent: ascent, descent: descent) { context in
            context.textPosition = .zero
            CTLineDraw(line, context)
        }
    }

    static func horizontal(_ boxes: [MathBox]) -> MathBox {
        guard !boxes.isEmpty else { return MathBox(width: 0, ascent: 0, descent: 0) { _ in } }
        let width = boxes.reduce(0) { $0 + $1.width }
        let ascent = boxes.map(\.ascent).max() ?? 0
        let descent = boxes.map(\.descent).max() ?? 0
        return MathBox(width: width, ascent: ascent, descent: descent) { context in
            var x: CGFloat = 0
            for box in boxes {
                context.saveGState()
                context.translateBy(x: x, y: 0)
                box.render(context)
                context.restoreGState()
                x += box.width
            }
        }
    }

    static func fraction(_ numerator: MathBox, _ denominator: MathBox, size: CGFloat) -> MathBox {
        let rule = max(0.6, size * 0.045)
        let gap = size * 0.19
        let axis = size * 0.3
        let width = max(numerator.width, denominator.width) + size * 0.22

        let numeratorBaseline = axis + rule / 2 + gap + numerator.descent
        let denominatorBaseline = axis - rule / 2 - gap - denominator.ascent

        let ascent = numeratorBaseline + numerator.ascent
        let descent = -denominatorBaseline + denominator.descent

        return MathBox(width: width, ascent: ascent, descent: descent) { context in
            context.saveGState()
            context.setLineWidth(rule)
            context.move(to: CGPoint(x: 0, y: axis))
            context.addLine(to: CGPoint(x: width, y: axis))
            context.strokePath()
            context.restoreGState()

            context.saveGState()
            context.translateBy(x: (width - numerator.width) / 2, y: numeratorBaseline)
            numerator.render(context)
            context.restoreGState()

            context.saveGState()
            context.translateBy(x: (width - denominator.width) / 2, y: denominatorBaseline)
            denominator.render(context)
            context.restoreGState()
        }
    }

    static func radical(_ content: MathBox, size: CGFloat) -> MathBox {
        let hookWidth = size * 0.42
        let width = content.width + hookWidth + size * 0.12
        let ascent = content.ascent + size * 0.16
        let descent = max(content.descent, size * 0.05)

        return MathBox(width: width, ascent: ascent, descent: descent) { context in
            let bottom = -descent
            let top = ascent * 0.92
            let stroke = max(0.7, size * 0.05)

            context.saveGState()
            context.setLineWidth(stroke)
            context.setLineJoin(.round)
            context.move(to: CGPoint(x: size * 0.06, y: top * 0.52))
            context.addLine(to: CGPoint(x: hookWidth * 0.42, y: bottom + stroke))
            context.addLine(to: CGPoint(x: hookWidth * 0.86, y: top))
            context.addLine(to: CGPoint(x: width, y: top))
            context.strokePath()
            context.restoreGState()

            context.saveGState()
            context.translateBy(x: hookWidth + size * 0.1, y: 0)
            content.render(context)
            context.restoreGState()
        }
    }

    static func scripted(_ base: MathBox, sup: MathBox?, sub: MathBox?, size: CGFloat) -> MathBox {
        let supShift = max(base.ascent * 0.62, size * 0.34)
        let subShift = size * 0.18
        let supWidth = sup?.width ?? 0
        let subWidth = sub?.width ?? 0
        let gap = size * 0.04
        let width = base.width + gap + max(supWidth, subWidth)

        let ascent = max(base.ascent, sup.map { supShift + $0.ascent } ?? 0)
        let descent = max(base.descent, sub.map { subShift + $0.descent } ?? 0)

        return MathBox(width: width, ascent: ascent, descent: descent) { context in
            context.saveGState()
            base.render(context)
            context.restoreGState()

            if let sup {
                context.saveGState()
                context.translateBy(x: base.width + gap, y: supShift)
                sup.render(context)
                context.restoreGState()
            }
            if let sub {
                context.saveGState()
                context.translateBy(x: base.width + gap, y: -subShift)
                sub.render(context)
                context.restoreGState()
            }
        }
    }

    static func accented(_ base: MathBox, mark: String, size: CGFloat) -> MathBox {
        let markBox = textBox(mark, size: size * 0.9, italic: false, bold: false)
        let gap = size * 0.06
        let ascent = base.ascent + gap + markBox.ascent * 0.85
        return MathBox(width: max(base.width, markBox.width), ascent: ascent, descent: base.descent) { context in
            context.saveGState()
            base.render(context)
            context.restoreGState()

            context.saveGState()
            context.translateBy(x: (base.width - markBox.width) / 2,
                                y: base.ascent + gap + markBox.descent * 0.4)
            markBox.render(context)
            context.restoreGState()
        }
    }

    static func makeFont(size: CGFloat, italic: Bool, bold: Bool) -> NSFont {
        var font = NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
        if italic {
            let descriptor = font.fontDescriptor.withSymbolicTraits(.italic)
            font = NSFont(descriptor: descriptor, size: size) ?? font
        }
        return font
    }
}

// MARK: - 出图与缓存

/// 一张排好的公式图，附带基线信息，便于和正文文本对齐。
struct MathImage {
    let image: NSImage
    let ascent: CGFloat
    let descent: CGFloat
}

enum MathRenderer {

    private final class CacheEntry: NSObject {
        let value: MathImage?
        init(_ value: MathImage?) { self.value = value }
    }

    private static let cache: NSCache<NSString, CacheEntry> = {
        let cache = NSCache<NSString, CacheEntry>()
        // 公式图很小，但行内公式数量可以很多；给个上限防止无限增长。
        cache.countLimit = 400
        return cache
    }()

    /// 公式是否值得走排版（粗判：含反斜杠或上下标/花括号）。
    static func looksLikeMath(_ text: String) -> Bool {
        text.contains("\\") || text.contains("^") || text.contains("_") || text.contains("{")
    }

    static func render(_ latex: String, fontSize: CGFloat, color: NSColor, display: Bool = false) -> MathImage? {
        let size = display ? fontSize * 1.18 : fontSize
        let key = "\(latex)|\(Int(size * 4))|\(color.hashValue)|\(display)" as NSString
        if let hit = cache.object(forKey: key) { return hit.value }

        let parsed = LaTeXParser.parse(latex)
        let box = MathLayout.box(for: parsed, size: size)
        let result = draw(box, color: color)
        cache.setObject(CacheEntry(result), forKey: key)
        return result
    }

    private static func draw(_ box: MathBox, color: NSColor) -> MathImage? {
        let padding: CGFloat = 1.5
        let width = box.width + padding * 2
        let height = box.ascent + box.descent + padding * 2
        guard width > 0, height > 0 else { return nil }

        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(ceil(width * scale)),
            pixelsHigh: Int(ceil(height * scale)),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: width, height: height)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        if let context = NSGraphicsContext.current?.cgContext {
            // 注意：rep.size 已经是点数、像素是点数的 2 倍，这个上下文自带「点 → 像素」的映射，
            // 这里再 scaleBy 一次会把内容放大两倍并撑出位图（曾被裁掉过），所以直接按点绘制。
            context.setFillColor(color.cgColor)
            context.setStrokeColor(color.cgColor)
            context.translateBy(x: padding, y: padding + box.descent)
            box.render(context)
        }
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: NSSize(width: width, height: height))
        image.addRepresentation(rep)
        return MathImage(image: image, ascent: box.ascent + padding, descent: box.descent + padding)
    }
}
