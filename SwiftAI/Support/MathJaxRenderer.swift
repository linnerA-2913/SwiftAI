import AppKit
import WebKit

/// 公式渲染（MathJax）。
///
/// 手写的那个 mini TeX 引擎（`MathRenderer`）只覆盖常见子集：矩阵、`aligned`、`cases`、
/// 复杂定界符与间距都做不到。这里改用内置的 **MathJax（tex-svg-full）**：
/// - 打包在 App 里，离线可用；
/// - 输出 SVG，用同一个离屏 `WKWebView` 截图成图片，正文里不嵌任何 web 视图；
/// - 每个（公式 + 字号 + 颜色）只渲染一次，结果进 `NSCache`；
/// - 所有调用串行排队（一个 webView 不能并行渲染）。
///
/// 调用方（`MathBlockView`）策略：先用 mini 引擎同步出一张图顶着，MathJax 好了再替换，
/// 所以不会出现「先看到源码、闪一下再变公式」。
@MainActor
final class MathJaxRenderer: NSObject {

    static let shared = MathJaxRenderer()

    private override init() { super.init() }

    private var webView: WKWebView?
    private var loaded = false

    private var inFlight = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private let cache: NSCache<NSString, ImageBox> = {
        let cache = NSCache<NSString, ImageBox>()
        cache.countLimit = 200
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    private final class ImageBox {
        let image: NSImage
        init(_ image: NSImage) { self.image = image }
    }

    // MARK: - 对外

    /// 渲染一段 TeX。`display` 为 true 时按行间公式排版（大号运算符、居中）。
    func render(latex: String, fontSize: CGFloat, display: Bool, color: NSColor) async -> NSImage? {
        let hex = Self.hexString(color)
        let key = "\(Int(fontSize * 10))|\(display ? 1 : 0)|\(hex)|\(latex)" as NSString
        if let cached = cache.object(forKey: key) { return cached.image }

        await enterGate()
        defer { exitGate() }

        if let cached = cache.object(forKey: key) { return cached.image }
        guard await ensureLoaded() else { return nil }

        let image = await snapshot(latex: latex, fontSize: fontSize, display: display, color: hex)
        if let image {
            let pixels = image.size.width * image.size.height * 4
            cache.setObject(ImageBox(image), forKey: key, cost: Int(pixels))
        } else {
            Perf.log("[mathjax] 渲染失败（\(latex.count) 字）")
        }
        return image
    }

    func prepare() {
        Task { @MainActor in _ = await ensureLoaded() }
    }

    // MARK: - 串行闸门

    private func enterGate() async {
        if !inFlight {
            inFlight = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func exitGate() {
        if waiters.isEmpty {
            inFlight = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    // MARK: - WebView

    private func ensureLoaded() async -> Bool {
        if loaded, webView != nil { return true }
        guard let script = Bundle.main.url(forResource: "mathjax.min", withExtension: "js") else {
            Perf.log("[mathjax] 缺少 mathjax.min.js 资源")
            return false
        }

        let view: WKWebView
        if let webView {
            view = webView
        } else {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            view = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 200), configuration: configuration)
            view.underPageBackgroundColor = .clear
            view.setValue(false, forKey: "drawsBackground")
            webView = view
        }

        let html = """
        <!doctype html><html><head><meta charset="utf-8">
        <script src="\(script.lastPathComponent)"></script>
        <style>
          html, body { margin: 0; padding: 0; background: transparent; }
          /* 页面自己留一圈白边：截图直接取整页，不再依赖「元素框」和「视口」对齐，
             之前就是这两个坐标系不一致，公式上下被裁掉一截。 */
          body { padding: 6px 8px; }
          /* `width: max-content` 让容器正好裹住公式：block 布局不会引入基线间隙，
             宽度又不会撑满整页（否则截图会带一大片透明）。 */
          #box { display: block; width: max-content; line-height: 0; }
          #box svg { display: block; max-width: none; }
          /* MathJax 会套一层 `mjx-container`，它自带 `display:inline-block`、外边距和
             基线偏移——之前量的是里面那层 svg，结果容器把公式往下顶，截图就少了下面一截。
             这里把容器压成普通块级、去掉所有间距，量的就是真实占位。 */
          #box mjx-container {
            display: block !important;
            margin: 0 !important;
            padding: 0 !important;
            line-height: 0 !important;
            text-align: left !important;
          }
          #box mjx-container > svg { display: block; }
        </style>
        </head><body><div id="box"></div>
        <script>
          window.__renderMath = async function (tex, size, display, color) {
            const box = document.getElementById('box');
            box.style.color = color;
            box.innerHTML = '';
            try {
              await MathJax.startup.promise;
              // 先解析，失败会直接抛错（调用方据此回退）
              const node = await MathJax.tex2svgPromise(tex, {
                display: display,
                em: size,
                ex: size * 0.43,
                containerWidth: 2000,
              });
              box.appendChild(node);
              const svg = box.querySelector('svg');
              if (!svg) return { w: 0, h: 0 };
              svg.style.maxWidth = 'none';
              svg.style.height = 'auto';
              // 量 #box（正好包住公式），再加上 body 的 8/6 内边距，
              // 截图就是「整页内容」，不会因为视口尺寸（600×200）而多出一圈透明。
              const rect = box.getBoundingClientRect();
              const svgRect = svg.getBoundingClientRect();
              const wrapRect = node.getBoundingClientRect();
              const w = Math.ceil(Math.max(rect.width, box.scrollWidth, svgRect.width, wrapRect.width));
              const h = Math.ceil(Math.max(rect.height, box.scrollHeight, svgRect.height, wrapRect.height));
              return {
                w: w + 16,
                h: h + 12,
                debug: [rect.width, rect.height, box.scrollHeight, svgRect.width, svgRect.height,
                        svg.getAttribute('width'), svg.getAttribute('height')].join(','),
              };
            } catch (error) {
              box.textContent = '';
              return { w: 0, h: 0, error: String(error) };
            }
          };
        </script></body></html>
        """

        let base = script.deletingLastPathComponent()
        view.loadHTMLString(html, baseURL: base)

        // 等页面与 MathJax 都就绪：`startup.promise` 是 Promise，
        // 必须用 `callAsyncJavaScript` 去 await，`evaluateJavaScript` 拿到的是闭包对象。
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(120))
            let value = try? await view.callAsyncJavaScript(
                "if (typeof MathJax === 'undefined' || !MathJax.startup) { return 'wait'; }"
                    + " await MathJax.startup.promise; return 'ready';",
                arguments: [:],
                contentWorld: .page
            )
            if (value as? String) == "ready" {
                loaded = true
                self.webView = view
                return true
            }
        }
        Perf.log("[mathjax] MathJax 初始化超时")
        return false
    }

    private func snapshot(latex: String, fontSize: CGFloat, display: Bool, color: String) async -> NSImage? {
        guard let webView else { return nil }

        var size = NSSize(width: 0, height: 0)
        do {
            let value = try await webView.callAsyncJavaScript(
                "return await window.__renderMath(code, size, display, color);",
                arguments: [
                    "code": latex,
                    "size": Double(fontSize),
                    "display": display,
                    "color": color,
                ],
                contentWorld: .page
            )
            guard let info = value as? [String: Any],
                  let w = info["w"] as? NSNumber,
                  let h = info["h"] as? NSNumber else { return nil }
            size = NSSize(width: CGFloat(w.doubleValue), height: CGFloat(h.doubleValue))
        } catch {
            Perf.log("[mathjax] 渲染出错：\(error.localizedDescription)")
            return nil
        }
        guard size.width > 1, size.height > 1 else { return nil }

        // 截图策略：**宁大勿小**。
        //
        // MathJax 的 svg 带 `overflow: visible`，量出来的盒子比真正画出来的内容小一截
        // （分数式的分母、cases 的第二行都会被算漏）。所以这里不去猜精确尺寸：
        // 视口给足、截图范围给足，拿到位图后按 alpha 通道**裁到内容边界**。
        let viewport = NSSize(width: max(size.width + 48, 160), height: max(size.height + 48, 96))
        webView.setFrameSize(viewport)
        try? await Task.sleep(for: .milliseconds(60))

        let raw = await withCheckedContinuation { (continuation: CheckedContinuation<NSImage?, Never>) in
            let configuration = WKSnapshotConfiguration()
            configuration.rect = NSRect(origin: .zero, size: viewport)
            // snapshotWidth 传点宽，输出像素再乘屏幕倍率 → 2x 位图。
            configuration.snapshotWidth = NSNumber(value: Double(viewport.width))
            webView.takeSnapshot(with: configuration) { image, _ in
                continuation.resume(returning: image)
            }
        }
        guard let raw else { return nil }
        return Self.trimTransparent(raw)
    }

    /// 把位图裁到「非透明像素」的边界，顺带去掉四周留白。
    private static func trimTransparent(_ image: NSImage) -> NSImage? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let cg = rep.cgImage else { return image }

        let width = cg.width
        let height = cg.height
        guard width > 1, height > 1 else { return image }

        // 取 alpha 通道做一遍扫描（2x 位图，几千像素宽，耗时可忽略）。
        var pixels = [UInt8](repeating: 0, count: width * height)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
        ) else { return image }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))

        let threshold: UInt8 = 8
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            let row = y * width
            for x in 0..<width where pixels[row + x] > threshold {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }

        // CGImage 的 y 轴向下，cropping 用左上原点，直接可用。
        let rect = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        guard let cropped = cg.cropping(to: rect) else { return image }

        // 位图是 2x 的，尺寸按点给回去。
        let scale = CGFloat(cropped.width) / max(image.size.width, 1)
        let pointSize = NSSize(
            width: CGFloat(cropped.width) / max(scale, 1),
            height: CGFloat(cropped.height) / max(scale, 1)
        )
        return NSImage(cgImage: cropped, size: pointSize)
    }

    // MARK: - 颜色

    private static func hexString(_ color: NSColor) -> String {
        let resolved = color.usingColorSpace(.sRGB) ?? .labelColor
        let r = Int((resolved.redComponent * 255).rounded())
        let g = Int((resolved.greenComponent * 255).rounded())
        let b = Int((resolved.blueComponent * 255).rounded())
        return String(format: "#%02x%02x%02x", r, g, b)
    }
}
