import AppKit

/// 远程图片（模型输出的图片链接、Qwen 生图结果）的加载与缓存。
///
/// - 内存缓存用 `NSCache`（按内存压力自动回收）；
/// - 磁盘缓存直接复用 `URLSession` 的 `URLCache`，不需要自己写文件；
/// - 同一 URL 并发请求会合并成一次下载。
@MainActor
final class RemoteImageLoader {

    static let shared = RemoteImageLoader()

    private final class ImageBox {
        let image: NSImage
        init(_ image: NSImage) { self.image = image }
    }

    private let cache = NSCache<NSURL, ImageBox>()
    private var inflight: [URL: Task<NSImage?, Never>] = [:]

    private init() {
        cache.countLimit = 48
    }

    func cachedImage(for url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)?.image
    }

    func image(for url: URL) async -> NSImage? {
        if let cached = cachedImage(for: url) { return cached }
        if let running = inflight[url] { return await running.value }

        let task = Task<NSImage?, Never> { [weak self] in
            var request = URLRequest(url: url)
            request.timeoutInterval = 25
            // 有些图床会按 UA 拒绝请求，带上与网页一致的标识更稳。
            request.setValue(
                "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
                + "(KHTML, like Gecko) Version/26.0 Safari/605.1.15",
                forHTTPHeaderField: "User-Agent"
            )
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse).map({ (200..<400).contains($0.statusCode) }) ?? true,
                  let image = NSImage(data: data),
                  image.size.width > 1 else {
                await MainActor.run { self?.inflight[url] = nil }
                return nil
            }
            await MainActor.run { self?.inflight[url] = nil }
            return image
        }

        inflight[url] = task
        let image = await task.value
        if let image {
            cache.setObject(ImageBox(image), forKey: url as NSURL)
        }
        return image
    }
}
