import Foundation

/// 外部入口投递进来的文件队列。
///
/// Finder 的「发送到 SwiftAI」扩展（独立进程，无共享状态）把文件路径编成
/// `swiftai://attach?path=…` URL 打给主 App；AppDelegate 解析后 enqueue 到这里，
/// ChatDetailView 监听到变化就把文件加载进当前对话的附件栏。
@MainActor
final class IncomingIntake: ObservableObject {

    static let shared = IncomingIntake()

    /// 等待装入附件栏的文件。
    @Published private(set) var pendingURLs: [URL] = []

    func enqueue(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        pendingURLs.append(contentsOf: urls)
    }

    /// 取走全部待处理文件（取完即清空）。
    func consume() -> [URL] {
        let urls = pendingURLs
        pendingURLs = []
        return urls
    }
}
