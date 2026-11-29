import AppKit
import Foundation

/// 从 GitHub Releases 检查 / 安装更新的轻量客户端。
///
/// 链路：`tag` → GitHub Actions 构建 Release → 打成 `SwiftAI.zip` → 挂到 Release 资产；
/// App 这边查 `releases/latest`，比较版本号，下载 zip，解压后用一个脱离进程的脚本
/// 替换 `/Applications/SwiftAI.app` 并重启自己（进程自己没法覆盖正在运行的 bundle）。
@MainActor
final class UpdateChecker: ObservableObject {

    static let shared = UpdateChecker()

    /// 仓库（公开仓库不需要 token；私有仓库要另配凭据，这里不做）。
    private let repo = "linnerA-2913/SwiftAI"

    enum State: Equatable {
        case idle
        case checking
        case upToDate(String)
        case available(Release)
        case downloading(Int)
        case installing
        case failed(String)
    }

    struct Release: Equatable {
        let version: String      // 1.1.0（去掉 v）
        let notes: String        // Release 正文前几百字
        let assetURL: URL        // SwiftAI.zip
        let pageURL: URL         // 人看的页面

        static func == (a: Release, b: Release) -> Bool { a.version == b.version }
    }

    @Published private(set) var state: State = .idle

    /// 当前版本（取自 Info.plist，由 MARKETING_VERSION 注入）。
    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    }

    var displayVersion: String { "\(currentVersion) (\(currentBuild))" }

    var availableRelease: Release? {
        if case .available(let release) = state { return release }
        return nil
    }

    // MARK: - 检查

    func check(userInitiated: Bool = true) async {
        if case .checking = state { return }
        state = .checking
        Perf.log("[update] 检查更新，当前 \(displayVersion)")

        do {
            let release = try await fetchLatest()
            guard let release else {
                state = .upToDate(currentVersion)
                return
            }
            if Self.isNewer(release.version, than: currentVersion) {
                Perf.log("[update] 有新版本 \(release.version)")
                state = .available(release)
            } else {
                state = .upToDate(currentVersion)
            }
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            Perf.log("[update] 检查失败：\(message)")
            state = .failed(message)
        }
    }

    private func fetchLatest() async throws -> Release? {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else {
            throw UpdateError.badResponse
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("SwiftAI-Updater", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw UpdateError.badResponse }
        // 仓库还没有任何 Release 时 GitHub 返回 404：当成「已是最新」，不要报错吓人。
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200 else { throw UpdateError.http(http.statusCode) }

        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = object["tag_name"] as? String else {
            throw UpdateError.badResponse
        }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag

        let assets = object["assets"] as? [[String: Any]] ?? []
        guard let zip = assets.first(where: {
            ($0["name"] as? String)?.lowercased().hasSuffix(".zip") == true
        }), let urlString = zip["browser_download_url"] as? String,
              let assetURL = URL(string: urlString) else {
            // Release 里没有可安装的资产（比如只是打 tag）：视为没有可用更新。
            Perf.log("[update] Release \(version) 没有 zip 资产")
            return nil
        }

        let pageURL = URL(string: (object["html_url"] as? String) ?? "https://github.com/\(repo)/releases")
            ?? URL(string: "https://github.com/\(repo)/releases")!
        let notes = (object["body"] as? String) ?? ""
        return Release(version: version, notes: notes, assetURL: assetURL, pageURL: pageURL)
    }

    // MARK: - 下载并安装

    func downloadAndInstall(_ release: Release) async {
        state = .downloading(0)
        do {
            let zip = try await download(release)
            state = .installing
            try install(zip: zip)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            Perf.log("[update] 安装失败：\(message)")
            state = .failed(message)
        }
    }

    private func download(_ release: Release) async throws -> URL {
        let (tempURL, response) = try await URLSession.shared.download(from: release.assetURL)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw UpdateError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftAI-Update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent("SwiftAI.zip")
        try FileManager.default.moveItem(at: tempURL, to: destination)
        state = .downloading(100)
        return destination
    }

    /// 解压 → 用脱离当前进程的脚本替换 `/Applications/SwiftAI.app` → 退出。
    private func install(zip: URL) throws {
        let folder = zip.deletingLastPathComponent()
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, folder.path]
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else { throw UpdateError.unzipFailed }

        let bundle = folder.appendingPathComponent("SwiftAI.app")
        guard FileManager.default.fileExists(atPath: bundle.path) else { throw UpdateError.unzipFailed }

        let target = URL(fileURLWithPath: "/Applications/SwiftAI.app")
        // 没有写权限时退回「在访达里显示新版本」，至少让用户手动拖。
        guard FileManager.default.isWritableFile(atPath: target.deletingLastPathComponent().path) else {
            NSWorkspace.shared.activateFileViewerSelecting([bundle])
            throw UpdateError.notWritable
        }

        // 自己没法覆盖正在运行的 bundle：交给一个脱离进程的 sh，
        // 它等我们退出后再替换、去隔离属性、重新打开。
        let script = folder.appendingPathComponent("apply.sh")
        let body = """
        #!/bin/sh
        # 等待旧进程退出（最多 15 秒）
        for i in $(seq 1 75); do
          if ! pgrep -x SwiftAI >/dev/null 2>&1; then break; fi
          sleep 0.2
        done
        rm -rf "\(target.path)"
        /usr/bin/ditto "\(bundle.path)" "\(target.path)" || exit 1
        /usr/bin/xattr -dr com.apple.quarantine "\(target.path)" 2>/dev/null
        /usr/bin/open "\(target.path)"
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let runner = Process()
        runner.executableURL = URL(fileURLWithPath: "/bin/sh")
        runner.arguments = [script.path]
        try runner.run()

        // 这次退出不要再弹「仍在生成的对话」确认框。
        AppDelegate.suppressQuitPrompt = true
        Perf.log("[update] 已启动替换脚本，准备退出")
        NSApp.terminate(nil)
    }

    // MARK: - 版本比较

    /// `1.2.10` > `1.2.9`：按数字段比，缺位补 0。
    static func isNewer(_ lhs: String, than rhs: String) -> Bool {
        let a = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let b = rhs.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(a.count, b.count)
        for index in 0..<count {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }

    enum UpdateError: LocalizedError {
        case badResponse
        case http(Int)
        case unzipFailed
        case notWritable

        var errorDescription: String? {
            switch self {
            case .badResponse: "GitHub 返回的数据看不懂（可能被代理拦了）"
            case .http(let code): "GitHub 返回 HTTP \(code)"
            case .unzipFailed: "解压失败：zip 里没找到 SwiftAI.app"
            case .notWritable: "没有写入 /Applications 的权限，已在新窗口里打开新版本"
            }
        }
    }
}
