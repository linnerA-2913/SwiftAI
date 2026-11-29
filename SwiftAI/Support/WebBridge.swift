import AppKit
import Foundation
import WebKit

/// 一条 SSE 事件。
struct SSEEvent {
    var event: String?
    var data: String
}

/// 在「已登录的隐藏浏览器」里发请求，把流式响应搬回 App。
///
/// 为什么需要它：消费端网页的鉴权常常不止一个 Bearer —— 还有 HttpOnly Cookie、
/// 按请求计算的签名、以及 TLS / 指纹层面的风控。用 URLSession 复刻请求头很容易被拒（401）。
/// 这里直接让网页自己 `fetch`，用的是同一份登录态、同一个浏览器环境，因此只要网页能用，
/// 这条通道就能用。
@MainActor
final class WebBridge: NSObject {

    static let shared = WebBridge()

    private var window: NSWindow?
    private var webView: WKWebView?
    private var readyOrigin: String?
    private var pendingLoads: [() -> Void] = []

    /// 每个请求独立的累积缓冲（SSE 分块可能把一行切开）。
    private var buffers: [String: String] = [:]
    private var continuations: [String: AsyncThrowingStream<SSEEvent, Error>.Continuation] = [:]
    private var textWaiters: [String: CheckedContinuation<String, Error>] = [:]

    /// 千问 v2 发完正文后可能不关流（只推空心跳帧），JS 的 reader 永远不 done。
    /// 出了正文后若长时间没有新的正文，就主动收尾，避免界面一直转圈。
    private var silenceTimers: [String: DispatchWorkItem] = [:]
    /// 「多久没有收到数据」计时器：每次 feed 到数据都会重置。
    /// 以前这里是一个 90 秒的**总时长**上限，联网搜索的回答（检索 + 长文）经常超过它，
    /// 会被半路掐断——看起来就是「搜索时回答卡住/断掉」。
    private var progressTimers: [String: DispatchWorkItem] = [:]
    /// 首个字节的等待上限（建连 + 服务端排队）。
    private static let firstByteTimeout: TimeInterval = 75
    /// 已经出过数据之后，允许的最长静默。
    private static let idleTimeout: TimeInterval = 40
    private lazy var sseDumpPath: String? = {
        guard let p = Diag.value("SWIFTAI_SSE_DUMP"), !p.isEmpty else { return nil }
        return p
    }()

    // MARK: - 对外

    /// 在指定站点的登录态里发起一个 POST，返回 SSE 事件流。
    func stream(
        origin: String,
        path: String,
        body: Any,
        headers: [String: String]
    ) -> AsyncThrowingStream<SSEEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { @MainActor in
                do {
                    try await self.ensureLoaded(origin: origin)
                    self.dispatch(
                        origin: origin,
                        path: path,
                        body: body,
                        headers: headers,
                        continuation: continuation
                    )
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    /// 在登录态里发一个普通（非流式）POST，返回响应体。
    func postJSON(
        origin: String,
        path: String,
        body: Any,
        headers: [String: String]
    ) async throws -> [String: Any] {
        var attempt = 0
        while true {
            do {
                return try await postJSONOnce(origin: origin, path: path, body: body, headers: headers)
            } catch {
                // 浏览器侧失败（`TypeError: Load failed` 等）：页面多半被回收/导航走，
                // 重载站点后重试一次即可。建会话这类关键请求走这里，值得多一层保险。
                if attempt == 0, Self.isPageLoadFailure(error) {
                    attempt += 1
                    StreamLog.note("bridge postJSON: 页面加载失败，重载站点重试")
                    invalidatePage(origin: origin)
                    continue
                }
                throw error
            }
        }
    }

    private func postJSONOnce(
        origin: String,
        path: String,
        body: Any,
        headers: [String: String]
    ) async throws -> [String: Any] {
        try await ensureLoaded(origin: origin)
        guard let webView else {
            throw ChatError.server(status: -1, message: "浏览器通道未就绪")
        }

        let id = UUID().uuidString
        let bodyJSON = (try? JSONSerialization.data(withJSONObject: body)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let headersJSON = (try? JSONSerialization.data(withJSONObject: headers)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"

        let text: String = try await withCheckedThrowingContinuation { continuation in
            textWaiters[id] = continuation
            let script = """
            window.__swiftaiBridgeJSON(\(Self.jsString(id)), \(Self.jsString(origin + path)), \(Self.jsString(bodyJSON)), \(headersJSON));
            """
            webView.evaluateJavaScript(script) { _, error in
                guard let error else { return }
                Task { @MainActor in
                    WebBridge.shared.failText(id: id, message: "注入脚本失败：\(error.localizedDescription)")
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                self?.failText(id: id, message: "浏览器通道请求超时")
            }
        }

        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ChatError.server(status: -1, message: "通道返回了非 JSON 内容：\(text.prefix(200))")
        }
        return object
    }

    private func failText(id: String, message: String) {
        textWaiters[id]?.resume(throwing: ChatError.server(status: -1, message: message))
        textWaiters[id] = nil
    }

    // MARK: - 页面准备

    private func ensureLoaded(origin: String) async throws {
        // 缓存不能只看 `readyOrigin`：网页进程被回收、页面被导航走之后，
        // webView 还活着但里面已经不是那个站点了。此时发 fetch 会是跨域/空页面，
        // 直接抛 `TypeError: Load failed`。所以这里再核对一次真实 URL。
        if readyOrigin == origin, let webView,
           webView.url?.absoluteString.hasPrefix(origin) == true { return }
        if readyOrigin == origin { readyOrigin = nil }

        if webView == nil { build() }
        guard let webView else {
            throw ChatError.server(status: -1, message: "无法创建浏览器通道")
        }
        guard let url = URL(string: origin) else {
            throw ChatError.invalidURL(origin)
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var resumed = false
            let resume = {
                guard !resumed else { return }
                resumed = true
                continuation.resume()
            }
            pendingLoads.append(resume)
            webView.load(URLRequest(url: url))
            // 保底：3 秒后无论加载结果如何都继续（页面可能已经在缓存里）。
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { resume() }
        }

        // 等到页面真正可用（document.readyState）。
        for _ in 0..<20 {
            let state = try? await webView.evaluateJavaScript("document.readyState") as? String
            if state == "complete" { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        if webView.url?.absoluteString.hasPrefix(origin) != true,
           webView.url?.absoluteString.hasPrefix("about:") != false {
            throw ChatError.server(status: -1, message: "浏览器通道无法加载 \(origin)（检查网络或地址）")
        }
        readyOrigin = origin
        if Perf.enabled {
            let href = (try? await webView.evaluateJavaScript("location.href")) as? String ?? "?"
            Perf.log("[bridge] 页面就绪 \(href)")
        }
    }

    /// 作废「页面已就绪」的缓存，让下一次请求重新加载站点页面。
    ///
    /// `TypeError: Load failed` 基本都是 WebKit 层失败（网页进程被回收、页面被导航走、
    /// 网络瞬断），站点页面重新加载一次就恢复；重试前先调用这里。
    func invalidatePage(origin: String? = nil) {
        guard origin == nil || readyOrigin == origin else { return }
        readyOrigin = nil
        webView?.stopLoading()
        Perf.log("[bridge] 页面缓存已作废，下次请求重新加载站点")
    }

    /// 这类错误来自浏览器侧（fetch 直接 reject），跟风控/参数无关，重试有意义。
    static func isPageLoadFailure(_ error: Error) -> Bool {
        let text = ((error as? ChatError).map { "\($0)" } ?? error.localizedDescription).lowercased()
        let keys = ["load failed", "typeerror", "网络连接已中断", "the network connection was lost",
                    "could not connect", "timed out", "not connected"]
        return keys.contains { text.contains($0) }
    }

    private func build() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.userContentController.add(self, name: "swiftaiBridge")
        configuration.userContentController.addUserScript(
            WKUserScript(source: Self.bridgeScript, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        )

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1024, height: 768), configuration: configuration)
        webView.customUserAgent =
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
            + "(KHTML, like Gecko) Version/26.0 Safari/605.1.15"
        webView.navigationDelegate = self
        self.webView = webView

        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 1024, height: 768),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = webView
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        self.window = window
    }

    // MARK: - 发请求

    private func dispatch(
        origin: String,
        path: String,
        body: Any,
        headers: [String: String],
        continuation: AsyncThrowingStream<SSEEvent, Error>.Continuation
    ) {
        guard let webView else {
            continuation.finish(throwing: ChatError.server(status: -1, message: "浏览器通道未就绪"))
            return
        }

        let id = UUID().uuidString
        continuations[id] = continuation
        buffers[id] = ""

        let bodyJSON: String
        if let data = try? JSONSerialization.data(withJSONObject: body),
           let text = String(data: data, encoding: .utf8) {
            bodyJSON = text
        } else {
            bodyJSON = "{}"
        }
        let headersJSON: String
        if let data = try? JSONSerialization.data(withJSONObject: headers),
           let text = String(data: data, encoding: .utf8) {
            headersJSON = text
        } else {
            headersJSON = "{}"
        }

        let script = """
        window.__swiftaiBridgeStart(\(Self.jsString(id)), \(Self.jsString(origin + path)), \(Self.jsString(bodyJSON)), \(headersJSON));
        """

        continuation.onTermination = { _ in
            Task { @MainActor in WebBridge.shared.finish(id: id, cancelOnly: true) }
        }

        webView.evaluateJavaScript(script) { _, error in
            guard let error else { return }
            Task { @MainActor in
                WebBridge.shared.fail(id: id, message: "注入脚本失败：\(error.localizedDescription)")
            }
        }

        armProgressTimer(id: id, seconds: Self.firstByteTimeout, label: "首个响应")
    }

    private func finish(id: String, cancelOnly: Bool = false) {
        cancelSilenceTimer(id: id)
        cancelProgressTimer(id: id)
        if cancelOnly {
            continuations[id]?.finish()
        }
        continuations[id] = nil
        buffers[id] = nil
    }

    private func fail(id: String, message: String) {
        cancelSilenceTimer(id: id)
        cancelProgressTimer(id: id)
        guard let continuation = continuations[id] else { return }
        continuations[id] = nil
        buffers[id] = nil
        continuation.finish(throwing: ChatError.server(status: -1, message: message))
    }

    /// 网页进程没了之后的统一善后：所有在途请求立刻失败（而不是等 90 秒超时），
    /// 并把通道标记为未就绪，下一次请求会重新建 WebView 再试。
    private func recoverFromProcessTermination(reason: String) {
        sseDump("PROCESS_TERMINATED", reason)

        let pendingStreams = Array(continuations.keys)
        for id in pendingStreams {
            fail(id: id, message: reason + "，本次回复已中断（可重试）")
        }
        let pendingTexts = Array(textWaiters.keys)
        for id in pendingTexts {
            failText(id: id, message: reason)
        }

        // 重建通道：旧 webView 已经不可用，留着只会让后续请求继续卡。
        continuations.removeAll()
        buffers.removeAll()
        silenceTimers.removeAll()
        progressTimers.removeAll()
        readyOrigin = nil
        pendingLoads.removeAll()
        webView = nil
        window?.orderOut(nil)
        window = nil
        Perf.log("[bridge] 网页进程终止：\(reason)，通道已重置")
    }

    /// 诊断用：把 SSE 帧原样落盘（只在 SWIFTAI_SSE_DUMP 指定路径时启用）。
    private func sseDump(_ kind: String, _ text: String) {
        guard let path = sseDumpPath else { return }
        let line = kind + "\t" + String(text.prefix(600)) + "\n"
        let url = URL(fileURLWithPath: path)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            try? handle.write(contentsOf: Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    /// 千问 v2 帧特征：choices[].delta 里有 phase。DeepSeek 没有这个字段，
    /// 因此下面所有「语义收尾」逻辑都只对千问生效，不会干扰已跑通的 DeepSeek。
    private func qwenFrame(_ payload: String) -> (phase: String, status: String, content: String)? {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let delta = choices.first?["delta"] as? [String: Any],
              let phase = delta["phase"] as? String else { return nil }
        return (
            phase: phase,
            status: delta["status"] as? String ?? "",
            content: delta["content"] as? String ?? ""
        )
    }

    /// 「还有没有数据」计时器。首个字节给 75 秒（建连 + 排队），
    /// 一旦开始出数据就按 40 秒静默续期——联网搜索的长回答因此不会再被总时长掐断。
    private func armProgressTimer(id: String, seconds: TimeInterval, label: String = "数据") {
        progressTimers[id]?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.sseDump("PROGRESS_TIMEOUT", "\(label) \(Int(seconds))s 无数据")
            self.fail(id: id, message: "浏览器通道 \(Int(seconds)) 秒没有收到数据（\(label)）")
        }
        progressTimers[id] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func cancelProgressTimer(id: String) {
        progressTimers[id]?.cancel()
        progressTimers[id] = nil
    }

    /// 出了正文之后重置静默计时器。千问发完最后一个字后若不关流、只定期推
    /// content:"" 的心跳，reader.read() 永远不返回 done；这里兜底主动结束。
    private func armSilenceTimer(id: String) {
        silenceTimers[id]?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.sseDump("SILENCE_FINISH", "正文静默超时，主动收尾")
            self.finishStream(id: id)
        }
        silenceTimers[id] = item
        // 30 秒：Qwen 写长代码块时正文可能停顿十几秒，20 秒会误伤。
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: item)
    }

    private func cancelSilenceTimer(id: String) {
        silenceTimers[id]?.cancel()
        silenceTimers[id] = nil
    }

    /// 统一收尾：取消计时器、清理缓冲、结束 continuation。
    private func finishStream(id: String) {
        cancelSilenceTimer(id: id)
        cancelProgressTimer(id: id)
        guard let continuation = continuations[id] else { return }
        continuations[id] = nil
        buffers[id] = nil
        continuation.finish()
    }

    /// 把累积到的文本切成行，解析成 SSE 事件。
    private func feed(id: String, chunk: String) {
        guard let continuation = continuations[id] else { return }
        // 有数据就续期：只有真的「不再有任何数据」才算超时。
        armProgressTimer(id: id, seconds: Self.idleTimeout)
        var buffer = buffers[id] ?? ""
        buffer += chunk
        // 兜底：服务端若一直不吐换行，这个缓冲会无限增长吃内存。
        if buffer.utf8.count > 4 * 1024 * 1024 {
            fail(id: id, message: "流数据异常（单行超过 4MB），已中断")
            return
        }

        var event: String?
        while let newline = buffer.firstIndex(of: "\n") {
            let rawLine = String(buffer[..<newline]).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            buffer = String(buffer[buffer.index(after: newline)...])

            sseDump("LINE", rawLine)
            if rawLine.isEmpty {
                event = nil
                continue
            }
            if rawLine.hasPrefix("event:") {
                event = String(rawLine.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                continue
            }
            // 千问 v2 有些帧是裸 JSON 行（没有 data: 前缀），也要当成事件收。
            let payload: String
            if rawLine.hasPrefix("data:") {
                payload = String(rawLine.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            } else if rawLine.hasPrefix("{") {
                payload = rawLine
            } else {
                continue
            }
            if payload == "[DONE]" {
                sseDump("DONE_MARKER", "[DONE]")
                finishStream(id: id)
                return
            }

            // 千问 v2 语义收尾：answer 阶段的 finished 帧就是全文结束。
            // 服务端发完它之后常常不关流（reader 永远不 done），必须主动收。
            if let frame = qwenFrame(payload) {
                if frame.phase == "answer", frame.status == "finished" {
                    sseDump("FINAL_FRAME", payload)
                    continuation.yield(SSEEvent(event: event, data: payload))
                    finishStream(id: id)
                    return
                }
                if frame.phase == "answer", !frame.content.isEmpty {
                    armSilenceTimer(id: id)
                }
            }

            continuation.yield(SSEEvent(event: event, data: payload))
            event = nil
        }
        buffers[id] = buffer
    }

    private static func jsString(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              var text = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        // 去掉外层的 []，留下 JSON 字符串字面量（含转义）。
        text.removeFirst()
        text.removeLast()
        return text
    }

    // MARK: - 注入脚本

    private static let bridgeScript = """
    (function () {
      if (window.__swiftaiBridgeInstalled) { return; }
      window.__swiftaiBridgeInstalled = true;

      function post(message) {
        try { window.webkit.messageHandlers.swiftaiBridge.postMessage(message); } catch (error) {}
      }

      window.__swiftaiBridgeJSON = function (id, url, body, headers) {
        var merged = { 'Content-Type': 'application/json', 'Accept': 'application/json' };
        Object.keys(headers || {}).forEach(function (key) { merged[key] = headers[key]; });
        fetch(url, {
          method: 'POST',
          credentials: 'include',
          headers: merged,
          body: body
        }).then(function (response) {
          return response.text().then(function (text) {
            post({ id: id, text: text });
          });
        }).catch(function (error) {
          post({ id: id, error: String(error) });
        });
      };

      window.__swiftaiBridgeStart = function (id, url, body, headers) {
        var merged = { 'Content-Type': 'application/json', 'Accept': 'text/event-stream' };
        Object.keys(headers || {}).forEach(function (key) { merged[key] = headers[key]; });
        merged['Content-Type'] = 'application/json';
        merged['Accept'] = 'text/event-stream';

        fetch(url, {
          method: 'POST',
          credentials: 'include',
          headers: merged,
          body: body
        }).then(async function (response) {
          var type = response.headers.get('content-type') || '';
          if (!response.ok || type.indexOf('event-stream') < 0) {
            var text = '';
            try { text = await response.text(); } catch (error) {}
            post({ id: id, error: 'HTTP ' + response.status + ' ' + text.slice(0, 600) });
            return;
          }
          var reader = response.body.getReader();
          var decoder = new TextDecoder('utf-8');
          while (true) {
            var result = await reader.read();
            if (result.done) { break; }
            post({ id: id, chunk: decoder.decode(result.value, { stream: true }) });
          }
          post({ id: id, done: true });
        }).catch(function (error) {
          post({ id: id, error: String(error) });
        });
      };
    })();
    """
}

// MARK: - 回调

extension WebBridge: WKScriptMessageHandler {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "swiftaiBridge",
              let body = message.body as? [String: Any],
              let id = body["id"] as? String else { return }

        if let chunk = body["chunk"] as? String {
            sseDump("CHUNK", "len=\(chunk.count) " + chunk.replacingOccurrences(of: "\n", with: "\\n"))
            feed(id: id, chunk: chunk)
            return
        }
        if let text = body["text"] as? String {
            textWaiters[id]?.resume(returning: text)
            textWaiters[id] = nil
            return
        }
        if let error = body["error"] as? String {
            sseDump("ERROR", error)
            if textWaiters[id] != nil {
                failText(id: id, message: error)
                return
            }
            cancelSilenceTimer(id: id)
            fail(id: id, message: error)
            return
        }
        if body["done"] as? Bool == true {
            sseDump("READER_DONE", "true")
            finishStream(id: id)
        }
    }
}

extension WebBridge: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let callbacks = pendingLoads
        pendingLoads.removeAll()
        callbacks.forEach { $0() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let callbacks = pendingLoads
        pendingLoads.removeAll()
        callbacks.forEach { $0() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let callbacks = pendingLoads
        pendingLoads.removeAll()
        callbacks.forEach { $0() }
    }

    /// 网页进程被系统回收（内存压力、崩溃）。
    ///
    /// 现象就是控制台里那串 `Connection with remote prompt field terminated
    /// (com.apple.ViewBridge.error error 18)`：WKWebView 的渲染进程没了，
    /// `evaluateJavaScript` 不再回调、`reader.read()` 永远不会返回 done。
    /// 如果不在这儿收尾，在途的流会一直挂着，界面就一直转圈（「卡住」）。
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        recoverFromProcessTermination(reason: "网页进程被系统回收")
    }
}
