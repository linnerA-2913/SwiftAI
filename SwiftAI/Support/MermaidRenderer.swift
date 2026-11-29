import AppKit
import WebKit

/// Mermaid 图表渲染。
///
/// 用**一个**离屏 `WKWebView` 跑内置的 `mermaid.min.js`（打包在 App 里，离线可用），
/// 渲染完直接截图成 `NSImage` 返回。这样：
/// - 正文里不需要嵌任何 web 视图，滚动与选中行为完全和普通文本一致；
/// - 每个源码只渲染一次，结果进 `NSCache`；
/// - 所有调用串行排队（同一个 webView 不能并行渲染）。
@MainActor
final class MermaidRenderer: NSObject {

    static let shared = MermaidRenderer()

    private override init() { super.init() }

    private var webView: WKWebView?
    private var loaded = false
    private var loadingContinuation: CheckedContinuation<Bool, Never>?

    private var inFlight = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private let cache: NSCache<NSString, ImageBox> = {
        let cache = NSCache<NSString, ImageBox>()
        // 一张 2x 位图可能好几 MB，不设上限会一直堆着。
        cache.countLimit = 24
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()

    private final class ImageBox {
        let image: NSImage
        init(_ image: NSImage) { self.image = image }
    }

    // MARK: - 对外

    /// 渲染一段 mermaid 源码。宽度用于换行与字号匹配；失败返回 nil（调用方回退成代码块）。
    func render(code: String, width: CGFloat) async -> NSImage? {
        let key = Self.cacheKey(code: code, width: width)
        if let cached = cache.object(forKey: key) { return cached.image }

        await enterGate()
        defer { exitGate() }

        // 排队期间可能已经被别的调用渲染好了。
        if let cached = cache.object(forKey: key) { return cached.image }
        guard await ensureLoaded() else { return nil }

        let image = await snapshot(code: code, width: width)
        if let image {
            if let dump = ProcessInfo.processInfo.environment["SWIFTAI_MERMAID_DUMP"] ?? Diag.value("SWIFTAI_MERMAID_DUMP"),
               let tiff = image.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: dump))
            }
            let pixels = image.size.width * image.size.height * 4
            cache.setObject(ImageBox(image), forKey: key, cost: Int(pixels))
            Perf.log(String(format: "[mermaid] 渲染成功 %.0fx%.0f（源码 %d 字）",
                            image.size.width, image.size.height, code.count))
        } else {
            Perf.log("[mermaid] 渲染失败（源码 \(code.count) 字）")
        }
        return image
    }

    /// 预热：第一次出现图表时不必等 webView 建好。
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
        guard let script = Bundle.main.url(forResource: "mermaid.min", withExtension: "js") else {
            Perf.log("[mermaid] 缺少 mermaid.min.js 资源")
            return false
        }

        let view: WKWebView
        if let webView {
            view = webView
        } else {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            view = WKWebView(frame: NSRect(x: 0, y: 0, width: 760, height: 400), configuration: configuration)
            view.underPageBackgroundColor = .clear
            view.navigationDelegate = self
            webView = view
        }

        let html = """
        <!doctype html><html><head><meta charset="utf-8">
        <style>
          html, body { margin: 0; padding: 0; background: #1c1c1f; }
          body { font-family: -apple-system, "PingFang SC", sans-serif; color: #e6e6e6; }
          svg { max-width: 100%; height: auto; display: block; }
        </style>
        <script src="mermaid.min.js"></script>
        <script>
          mermaid.initialize({
            startOnLoad: false,
            theme: 'dark',
            securityLevel: 'loose',
            fontFamily: '-apple-system, "PingFang SC", sans-serif',
            flowchart: { htmlLabels: true, useMaxWidth: true },
            sequence: { useMaxWidth: true },
          });
          window.__renderDiagram = async function (code, width) {
            document.body.style.width = width + 'px';
            document.body.innerHTML = '';
            const id = 'd' + Math.random().toString(36).slice(2);
            const { svg } = await mermaid.render(id, code);
            document.body.innerHTML = svg;
            const el = document.querySelector('svg');
            if (el) {
              // 保持 mermaid 的自然尺寸（它自带 max-width），只把显示方式规整一下。
              // 强行拉伸到容器宽度会让竖向流程图变得又高又空，反而更占地方。
              el.style.display = 'block';
            }
            const rect = el ? el.getBoundingClientRect() : { width: width, height: document.body.scrollHeight };
            return { w: Math.ceil(rect.width), h: Math.ceil(rect.height) };
          };
        </script></head><body></body></html>
        """

        loaded = false
        let ok = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            loadingContinuation = continuation
            view.loadHTMLString(html, baseURL: script.deletingLastPathComponent())
            // 兜底：5 秒还没 didFinish 就放弃本次渲染（页面通常在本地，几乎不会走到）。
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, let pending = self.loadingContinuation else { return }
                self.loadingContinuation = nil
                pending.resume(returning: false)
            }
        }
        loaded = ok
        return ok
    }

    private func finishLoading(_ ok: Bool) {
        loaded = ok
        guard let continuation = loadingContinuation else { return }
        loadingContinuation = nil
        continuation.resume(returning: ok)
    }

    private func snapshot(code: String, width: CGFloat) async -> NSImage? {
        guard let webView else { return nil }
        webView.setFrameSize(NSSize(width: width, height: 400))

        var natural = NSSize(width: width, height: 0)
        do {
            let value = try await webView.callAsyncJavaScript(
                "return await window.__renderDiagram(code, width);",
                arguments: ["code": code, "width": Double(width)],
                contentWorld: .page
            )
            guard let info = value as? [String: Any],
                  let w = info["w"] as? NSNumber,
                  let h = info["h"] as? NSNumber else { return nil }
            natural = NSSize(width: CGFloat(w.doubleValue), height: CGFloat(h.doubleValue))
        } catch {
            Perf.log("[mermaid] 渲染失败：\(error.localizedDescription)")
            return nil
        }
        guard natural.height > 4 else { return nil }

        // 只裁到图形本身的包围盒：右边不要留一片空白底色。
        let size = NSSize(
            width: min(max(natural.width, 80), width),
            height: min(natural.height, 6000)
        )
        webView.setFrameSize(size)

        let image = await withCheckedContinuation { (continuation: CheckedContinuation<NSImage?, Never>) in
            let configuration = WKSnapshotConfiguration()
            configuration.rect = NSRect(origin: .zero, size: size)
            // snapshotWidth 是「CSS 点数」，输出像素还要再乘屏幕倍率（Retina=2x），
            // 所以这里传点宽即可得到 2x 位图；传两倍会变成 4x，白占内存。
            configuration.snapshotWidth = NSNumber(value: Double(size.width))
            webView.takeSnapshot(with: configuration) { image, _ in
                continuation.resume(returning: image)
            }
        }
        image?.size = size
        return image
    }

    private static func cacheKey(code: String, width: CGFloat) -> NSString {
        // 朴素但足够：源码 + 宽度决定位图。哈希用 Swift 自带的（进程内随机，够用）。
        "\(Int(width.rounded()))|\(code.hashValue)|\(code.count)" as NSString
    }
}

// MARK: - 导航回调

extension MermaidRenderer: WKNavigationDelegate {

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishLoading(true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishLoading(false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishLoading(false)
    }

    /// 网页进程被系统回收：丢掉这个 webView，下次渲染时重建。
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        self.webView = nil
        loaded = false
        finishLoading(false)
    }
}
