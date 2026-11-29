import FinderSync
import UniformTypeIdentifiers
import os

/// 「发送到 SwiftAI」Finder 扩展。
///
/// 在 Finder 右键菜单里出现一个带 ✨ 图标的「发送到 SwiftAI」项：
/// - 只在选中的文件里**至少有一个是 SwiftAI 支持的附件类型**时才显示
///   （图片 / PDF / 一切文本类文件，与主 App 的附件能力一致）；
/// - 点击后把文件路径通过 `swiftai://attach?path=…` URL 交给主 App，
///   主 App 把它们装进当前对话的附件栏。
/// 扩展是独立进程，容器里的日志受 TCC 保护读不到；
/// 用 os_log 记录，排查时用 `OSLogStore` 从系统日志读回来。
enum FALog {
    private static let logger = Logger(subsystem: "com.rayxu.SwiftAI.FinderAction", category: "menu")

    static func write(_ message: String) {
        logger.notice("\(message, privacy: .public)")
    }
}

final class FinderSyncAction: FIFinderSync {

    override init() {
        super.init()

        let controller = FIFinderSyncController.default()
        // 监控用户主目录（桌面 / 文稿 / 下载都在里面）。
        //
        // 注意：沙箱里 `FileManager.homeDirectoryForCurrentUser` / `NSHomeDirectory()`
        // 返回的是扩展自己的容器（…/Library/Containers/com.rayxu.SwiftAI.FinderAction/Data），
        // 监控它等于什么都不监控——右键菜单永远不会出现。真实主目录只能从 passwd 取。
        var watched: [URL] = []
        if let home = Self.realHomeDirectory {
            watched.append(home)
        }
        // 外置卷 / 宗卷根目录，插着移动硬盘时也能用。
        watched.append(URL(fileURLWithPath: "/Volumes"))
        controller.directoryURLs = Set(watched)
        FALog.write("init watched=\(watched.map(\.path).joined(separator: ","))"
            + " effective=\(controller.directoryURLs.map(\.path).sorted().joined(separator: ","))")
    }

    // MARK: - 菜单

    override func menu(for menuKind: FIMenuKind) -> NSMenu {
        let selected = FIFinderSyncController.default().selectedItemURLs() ?? []
        FALog.write("menu kind=\(menuKind.rawValue) selected=\(selected.count) supported=\(selected.filter { Self.isSupported($0) }.count)")
        // 只对「选中文件」的右键菜单出现；容器 / 侧栏给空菜单（Finder 不显示）。
        guard menuKind == .contextualMenuForItems else { return NSMenu(title: "SwiftAI") }

        let urls = FIFinderSyncController.default().selectedItemURLs() ?? []
        // 逐个类型检查：支持的文件一个都挑不出来就不显示菜单。
        guard urls.contains(where: { Self.isSupported($0) }) else { return NSMenu(title: "SwiftAI") }

        let menu = NSMenu(title: "SwiftAI")
        // 菜单项是自建的，target 必须指向扩展自己：
        // 留空的话 action 会走 Finder 的响应链（那边没有这个 selector），
        // 菜单能弹出来但点了没反应。
        menu.autoenablesItems = false
        let item = NSMenuItem(
            title: "发送到 SwiftAI",
            action: #selector(performAction(_:)),
            keyEquivalent: ""
        )
        item.target = self
        item.image = Self.sparkleIcon()
        item.toolTip = "把所选文件附加到 SwiftAI 对话"
        item.isEnabled = true
        menu.addItem(item)
        return menu
    }

    /// 菜单项点击（Finder 会在这里把当前选中的文件递进来）。
    @objc func performAction(_ sender: AnyObject?) {
        let urls = FIFinderSyncController.default().selectedItemURLs() ?? []
        let supported = urls.filter { Self.isSupported($0) }
        guard !supported.isEmpty else { return }

        FALog.write("action supported=\(supported.count)")
        var components = URLComponents(string: "swiftai://attach")
        components?.queryItems = supported.map { URLQueryItem(name: "path", value: $0.absoluteString) }
        guard let url = components?.url else { return }
        NSWorkspace.shared.open(url)
    }

    /// 真实主目录（沙箱里 `NSHomeDirectory()` 会指向容器）。
    private static var realHomeDirectory: URL? {
        guard let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
    }

    // MARK: - 类型过滤

    /// 与主 App 的附件能力对齐：图片 / PDF / 文本类（plainText、sourceCode、json、
    /// csv、yaml 都 conform 到 public.text，所以一个 `.text` 就能兜住）。
    private static func isSupported(_ url: URL) -> Bool {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: url.pathExtension)
        guard let type else {
            FALog.write("unsupported(no type) \(url.lastPathComponent)")
            return false
        }
        return type.conforms(to: .image)
            || type.conforms(to: .pdf)
            || type.conforms(to: .text)
    }

    /// 菜单图标：✨（SF Symbol「sparkles」）。
    ///
    /// Finder 的右键菜单不会像普通 `NSMenu` 那样给模板图上色——直接放模板图，
    /// 深色菜单里就是一团黑。所以这里做成「绘制时才决定颜色」的图：
    /// 每次画的时候读当前 appearance，浅色用黑、深色用白，两种模式都跟得上。
    private static func sparkleIcon() -> NSImage {
        let canvas = NSSize(width: 16, height: 16)
        let image = NSImage(size: canvas, flipped: false) { rect in
            guard let symbol = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "发送到 SwiftAI")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)) else {
                return false
            }
            let isDark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let color: NSColor = isDark ? .white : .black

            let symbolSize = symbol.size
            let tinted = NSImage(size: symbolSize)
            tinted.lockFocus()
            symbol.draw(in: NSRect(origin: .zero, size: symbolSize))
            color.set()
            NSRect(origin: .zero, size: symbolSize).fill(using: .sourceAtop)
            tinted.unlockFocus()

            let scale = min(rect.width / symbolSize.width, rect.height / symbolSize.height)
            let drawSize = NSSize(width: symbolSize.width * scale, height: symbolSize.height * scale)
            let drawRect = NSRect(
                x: rect.midX - drawSize.width / 2,
                y: rect.midY - drawSize.height / 2,
                width: drawSize.width,
                height: drawSize.height
            )
            tinted.draw(in: drawRect)
            return true
        }
        image.isTemplate = false
        return image
    }
}
