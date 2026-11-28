import FinderSync
import UniformTypeIdentifiers

/// 「发送到 SwiftAI」Finder 扩展。
///
/// 在 Finder 右键菜单里出现一个带 ✨ 图标的「发送到 SwiftAI」项：
/// - 只在选中的文件里**至少有一个是 SwiftAI 支持的附件类型**时才显示
///   （图片 / PDF / 一切文本类文件，与主 App 的附件能力一致）；
/// - 点击后把文件路径通过 `swiftai://attach?path=…` URL 交给主 App，
///   主 App 把它们装进当前对话的附件栏。
final class FinderSyncAction: FIFinderSync {

    override init() {
        super.init()

        let controller = FIFinderSyncController.default()
        // 监控整个根目录：所有文件夹里的文件都能用「发送到 SwiftAI」。
        // 类型过滤在 menu(for:) 里逐个检查（图片 / PDF / 文本类）。
        controller.directoryURLs = [URL(fileURLWithPath: "/")]
    }

    // MARK: - 菜单

    override func menu(for menuKind: FIMenuKind) -> NSMenu {
        // 只对「选中文件」的右键菜单出现；容器 / 侧栏给空菜单（Finder 不显示）。
        guard menuKind == .contextualMenuForItems else { return NSMenu(title: "SwiftAI") }

        let urls = FIFinderSyncController.default().selectedItemURLs() ?? []
        // 逐个类型检查：支持的文件一个都挑不出来就不显示菜单。
        guard urls.contains(where: { Self.isSupported($0) }) else { return NSMenu(title: "SwiftAI") }

        let menu = NSMenu(title: "SwiftAI")
        let item = NSMenuItem(
            title: "发送到 SwiftAI",
            action: #selector(performAction(_:)),
            keyEquivalent: ""
        )
        item.image = Self.sparkleIcon()
        item.toolTip = "把所选文件附加到 SwiftAI 对话"
        menu.addItem(item)
        return menu
    }

    /// 菜单项点击（Finder 会在这里把当前选中的文件递进来）。
    @objc func performAction(_ sender: AnyObject?) {
        let urls = FIFinderSyncController.default().selectedItemURLs() ?? []
        let supported = urls.filter { Self.isSupported($0) }
        guard !supported.isEmpty else { return }

        var components = URLComponents(string: "swiftai://attach")
        components?.queryItems = supported.map { URLQueryItem(name: "path", value: $0.absoluteString) }
        guard let url = components?.url else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - 类型过滤

    /// 与主 App 的附件能力对齐：图片 / PDF / 文本类（plainText、sourceCode、json、
    /// csv、yaml 都 conform 到 public.text，所以一个 `.text` 就能兜住）。
    private static func isSupported(_ url: URL) -> Bool {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: url.pathExtension)
        guard let type else { return false }
        return type.conforms(to: .image)
            || type.conforms(to: .pdf)
            || type.conforms(to: .text)
    }

    /// 菜单图标：✨（SF Symbol「sparkles」，模板渲染跟随菜单明暗）。
    private static func sparkleIcon() -> NSImage {
        let base = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "发送到 SwiftAI") ?? NSImage()
        let configured = base.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        ) ?? base
        configured.isTemplate = true
        configured.size = NSSize(width: 16, height: 16)
        return configured
    }
}
