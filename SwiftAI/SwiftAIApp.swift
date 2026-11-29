import AppKit
import Carbon.HIToolbox
import SwiftUI

@main
struct SwiftAIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // 主窗口由 MainWindowController 用 AppKit 管理，浮层由 OverlayPanelController 管理。
        // 这里保留一个空的 Settings 场景，让 `⌘,` 等系统行为有落点。
        Settings {
            SettingsView(settings: .shared)
                .frame(width: 560, height: 620)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建对话") {
                    ChatStore.shared.newConversation()
                    MainWindowController.shared.show()
                }
                .keyboardShortcut("n", modifiers: .command)
            }

            CommandMenu("SwiftAI") {
                Button("显示浮层") { OverlayPanelController.shared.toggle() }
                    .keyboardShortcut(.space, modifiers: .option)
                Button("打开主窗口") { MainWindowController.shared.show() }
                    .keyboardShortcut("0", modifiers: [.command, .shift])
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusItemController: StatusItemController?
    private var globalHotKey: GlobalHotKey?

    /// URL 事件要赶在「App 是被 URL 拉起的」那条事件送达之前就注册好，
    /// 因此放在 willFinishLaunching，而不是 didFinishLaunching。
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Diag.load()
        // 抓包凭据历史上是明文存在 UserDefaults 里的：启动时统一搬进钥匙串并清掉明文。
        WebCaptureStore.migrateAll()
        WebCaptureStore.migrateLegacyDomain()
        // 建任何 WKWebView 之前先搬旧的网站数据，内置浏览器的登录态才不会丢。
        LegacyMigration.migrateWebStore()
        NSApp.setActivationPolicy(.regular)

        OverlayPanelController.shared.prepare()
        statusItemController = StatusItemController()

        // ⌥Space 唤起 / 收起浮层（与 Siri 一致），无需辅助功能权限。
        globalHotKey = GlobalHotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey)) {
            OverlayPanelController.shared.toggle()
        }

        // 启动即打开主窗口。
        MainWindowController.shared.show()

        // 启动横幅：方便确认当前跑的是哪一版（Xcode 控制台可见）。
        Perf.log("[SwiftAI] build 2026-11-27.2225 · stream=off-main · pow=parallel · watchdog=\(Perf.enabled ? "on" : "off")")
        if !Perf.enabled { print("[SwiftAI] build 2026-11-27.2225") }
        // 启动时报告服务商与凭据状态（只报长度，不落 token 内容）。排查"为什么是离线模式"用。
        do {
            let ps = ProviderSettingsStore.shared
            let cred = ps.token.isEmpty ? "空" : "已读(\(ps.token.count)字符)"
            let cookie = ps.cookies.isEmpty ? "无" : "有(\(ps.cookies.count)字符)"
            // capture：抓包模板还在不在（凭据已搬进钥匙串，这里只报「有几个头 / 有无模板」）。
            let captured = WebCaptureStore.load(for: ps.kind)
            let capture = "extra=\(captured?.extraHeaders.count ?? 0)头 template=\(captured?.body == nil ? "无" : "有")"
            Perf.log("[SwiftAI] provider=\(ps.kind.rawValue) model=\(ps.model) token=\(cred) cookies=\(cookie) \(capture) thinking=\(ps.thinking) search=\(ps.search)")
            if !Perf.enabled { print("[SwiftAI] provider=\(ps.kind.rawValue) model=\(ps.model) token=\(cred)") }
        }

        // 诊断：自动打开登录窗口替用户发一句话，抓网页真实请求（无需人工操作）。
        // SWIFTAI_QWEN_PROBE=1 + SWIFTAI_CAPTURE_DUMP=/tmp/xxx.jsonl
        if Diag.flag("SWIFTAI_QWEN_PROBE") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                BrowserLoginController.shared.autoProbe(for: .qwenWeb)
            }
        }

        // 诊断：把自己的窗口截下来，用于在没有录屏权限的情况下核对视觉效果。
        if let path = Diag.value("SWIFTAI_SNAPSHOT") {
            Task { @MainActor in
                // 默认 2.5s；需要等模型把长回复流完时，用 SWIFTAI_SNAPSHOT_DELAY 调大。
                let delay = Double(Diag.value("SWIFTAI_SNAPSHOT_DELAY") ?? "") ?? 2.5
                try? await Task.sleep(for: .seconds(delay))
                for window in NSApp.windows where window.isVisible && window.title != "" {
                    guard let view = window.contentView,
                          let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    if let data = rep.representation(using: .png, properties: [:]) {
                        try? data.write(to: URL(fileURLWithPath: path))
                        Perf.log("[snapshot] wrote \(path) \(rep.pixelsWide)x\(rep.pixelsHigh)")
                    }
                }
                exit(0)
            }
        }

        if Perf.enabled {
            StallWatchdog.start()
            // 诊断：把主窗口里滚动口袋（NSScrollPocket 及其 PocketBlur/PocketMask）的真实状态打出来，
            // 用来确认 scrollEdgeEffectStyle 到底有没有生效。
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                for window in NSApp.windows where window.isVisible {
                    var lines: [String] = []
                    // 访问 AppKit 视图属性（layer/bounds/isHidden/alphaValue/subviews）
                    // 必须在主 actor 上；嵌套函数不会自动继承外层 Task 的隔离。
                    @MainActor func walk(_ view: NSView) {
                        let name = String(describing: type(of: view))
                        if name.contains("Pocket") {
                            // 内层图层的 opacity 才是"系统到底画没画"的直接指标：
                            // 0.00 = 效果被关掉，1.00 = 正在绘制。
                            let inner = view.layer?.sublayers?.first
                            let layerInfo = inner.map {
                                String(format: " innerOp=%.2f innerF=%.0fx%.0f",
                                       $0.opacity, $0.frame.width, $0.frame.height)
                            } ?? ""
                            lines.append(String(format: "%@ %.0fx%.0f hidden=%@ alpha=%.2f%@",
                                                name, view.bounds.width, view.bounds.height,
                                                view.isHidden ? "true" : "false", view.alphaValue,
                                                layerInfo))
                        }
                        for sub in view.subviews { walk(sub) }
                    }
                    // 口袋挂在主题框（contentView 的父视图）里，不在 contentView 内。
                    if let content = window.contentView {
                        walk(content.superview ?? content)
                    }
                    if !lines.isEmpty {
                        Perf.log("[pocket] \(window.title): " + lines.joined(separator: " | "))
                    }
                }
            }
        }

        // 诊断用：`SWIFTAI_AUTOSEND="你好"` 启动后自动发一条，方便在无人值守时复现卡顿。
        if let text = Diag.value("SWIFTAI_AUTOSEND") {
            let delay = Double(Diag.value("SWIFTAI_AUTOSEND_DELAY") ?? "") ?? 1.5
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                Perf.log("[autosend] sending: \(text)")
                ChatStore.shared.startConversation(with: text)
            }
        }
    }

    /// 关掉窗口不退出：⌥Space 浮层仍然可用，点 Dock 图标能再把窗口叫回来。
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            MainWindowController.shared.show()
        }
        return true
    }

    // MARK: - swiftai:// URL（Finder「发送到 SwiftAI」扩展入口）

    @objc private func handleGetURLEvent(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let raw = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: raw),
              url.scheme?.lowercased() == "swiftai",
              url.host?.lowercased() == "attach" else { return }

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        // path=<file-url> 可重复出现：Finder 里多选几个文件一次送进来。
        let files = (components?.queryItems ?? []).filter { $0.name == "path" }
            .compactMap { URL(string: $0.value ?? "") }
            .filter { $0.isFileURL }
        guard !files.isEmpty else { return }

        // 先排队再亮窗口：窗口重新出现时 ChatDetailView 的 onAppear 会取走队列。
        IncomingIntake.shared.enqueue(files)
        Perf.log("[intake] queued \(files.count) file(s): " + files.map(\.lastPathComponent).joined(separator: "、"))
        MainWindowController.shared.show()
    }
}
