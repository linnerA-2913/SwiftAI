import Foundation

/// 离线演示服务商：不联网，逐字吐出带 Markdown 的示例回复。
/// 用来在没有 API Key 的情况下验证输入、流式、渲染与落库整条链路。
struct MockClient: ChatClient {

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            // 用 detached：即便调用方在 MainActor 上（例如设置里的「测试连接」），
            // SSE 逐行解析也不会占用主线程。
            let task = Task.detached(priority: .userInitiated) {
                let prompt = request.messages.last(where: { $0.role == .user })?.text ?? ""
                let reply = [
                    "收到：「\(prompt)」",
                    "",
                    "这是**离线演示**模式返回的文本，用来验证界面、流式链路与富文本渲染：",
                    "",
                    "## 公式",
                    "",
                    "行内：测得该态的概率为 \\(|\\alpha|^2\\)，而叠加态写作 \\(\\frac{1}{\\sqrt{2}}(|0\\rangle+|1\\rangle)\\)。",
                    "",
                    "独立公式：",
                    "",
                    "$$ x = \\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a} $$",
                    "",
                    "## 代码",
                    "",
                    "```swift",
                    "struct StreamingBuffer {",
                    "    private(set) var text = \"\"",
                    "    mutating func append(_ chunk: String) { text += chunk }",
                    "}",
                    "```",
                    "",
                    "## 表格",
                    "",
                    "| 通道 | 是否需要登录 | 备注 |",
                    "| --- | --- | --- |",
                    "| 离线演示 | 否 | 不联网，随点随回 |",
                    "| OpenAI 兼容 | 是 | 填 Base URL 与 Key |",
                    "",
                    "1. 输入框回车即可发送，右侧按钮可以中断生成；",
                    "2. 侧边栏会按「今天 / 昨天 / 更早」自动分组；",
                    "3. 到设置里换成 DeepSeek、千问或任意 OpenAI 兼容接口，就会走真实模型。",
                    "",
                    "> 目前没有任何网络请求，可以放心试。",
                ].joined(separator: "\n")
                for character in reply {
                    if Task.isCancelled { break }
                    continuation.yield(String(character))
                    try? await Task.sleep(for: .milliseconds(12))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
