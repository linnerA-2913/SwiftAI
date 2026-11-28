# SwiftAI（浮层 + 主窗口）

复刻 macOS Siri 的悬浮输入条，再长成一个能真正对话的客户端：
**⌥Space 唤起浮层 → 输入即开新对话 → 主窗口里看流式回答**。
UI 全部 Swift / SwiftUI + AppKit；布局、控件、样式一律用 macOS 原生，
对话既能走官方 OpenAI 兼容接口，也能直接用**消费端网页账号**（DeepSeek / 千问）。

![主窗口](DesignCheck/main-window-chat.png)
![浮层对比](DesignCheck/reference-vs-implementation.png)

## 运行

Xcode 打开 `SwiftAI.xcodeproj` 直接 Run（macOS 26+），启动即打开主窗口。

| 操作 | 行为 |
| --- | --- |
| `⌥ Space` | 唤起 / 收起浮层（全局热键，无需辅助功能权限） |
| 浮层里回车 | 开新会话并立刻流式回答，同时把主窗口带到前台 |
| `Esc` / 点浮层外部 / 失焦 | 收起浮层 |
| `⌘ N` / `⌘ 0` | 新建对话 / 打开主窗口 |
| `⌘ ,` | 设置（原生 Settings 场景） |
| 主窗口 `↩` | 发送；生成中按钮变「停止」 |
| 侧栏顶部搜索框 | 过滤会话（标题或正文命中） |
| 对话台 `+` | 打开 Finder 选择附件（文本 / 源码 / JSON / CSV / YAML / PDF / 图片） |
| 侧栏右键会话 | 重命名 / 删除 |

数据：`~/Library/Application Support/SwiftAI/conversations.json`；
凭据：Keychain，不进 UserDefaults。

## 从 SiriAIOverlay 改名成 SwiftAI

工程、target、scheme、产物（`SwiftAI.app`）、bundle id（`com.rayxu.SwiftAI`）、
代码里的类型名（`OverlayMetrics` / `OverlayView` / `OverlayPanel` / `OverlayPanelController` / `OverlayModel`）
和所有界面文案都换成了 SwiftAI。

改名会让旧数据「找不到」，所以 `Support/LegacyMigration.swift` 在首次启动时各搬一次（新位置为空才搬）：

| 数据 | 旧 → 新 |
| --- | --- |
| 会话记录 | `Application Support/SiriAIOverlay/` → `Application Support/SwiftAI/` |
| 服务商偏好 | UserDefaults 域 `com.rayxu.SiriAIOverlay` → 当前域 |
| 内置浏览器登录态 | `~/Library/WebKit/com.rayxu.SiriAIOverlay` → `…/com.rayxu.SwiftAI`（建 WKWebView 之前搬） |
| 网页版 token | Keychain service 旧名读不到时兜底读旧条目并迁移（`Keychain.get`） |

如果哪一步没搬成功，最省事的修法是重新点一次设置里的「用浏览器登录」——
内置浏览器里大概率还是已登录状态，点「验证并接管」即可。

## 接模型

设置里选服务商。**要免费就用「消费端网页版」**，要稳定就用「OpenAI 兼容」。

### A. 消费端账号直连（免费，用你自己的网页账号）

**消费端网页版的正确用法：点「用浏览器登录」，不要手抄 Cookie**

设置里选好服务商 → 点 **「用浏览器登录」** → 在内置窗口里正常登录 → 在该窗口里随便发一句话 →
点「验证并接管」。整个过程不需要开发者工具、不需要复制任何字符串。

它做三件事：

1. 从 `WKHTTPCookieStore` 取全量 Cookie（含 HttpOnly），并读 `localStorage` 兜底；
2. 注入脚本拦下网页的 `fetch` / `XHR`，**直接抓网页自己发出的** `Authorization`、`Cookie`、
   `x-signature`、`version` 等头，以及**请求体原文**；
3. 用真实接口验证一次，失败时窗口保持开启并给出原文，不会出现「看起来登录成功、发消息却 401」。

抓到的请求体会作为**模板**复用：字段结构原样保留，只把 `messages`、`chat_id`、模型换掉。
服务端对字段很敏感（多一个少一个都可能 500），这一层比「自己拼 JSON」可靠得多。

**流式输出**

- 请求体显式带 `stream: true`，并设置 `Accept-Encoding: identity`（gzip 会把 SSE 攒起来，
  表现为「等半天、然后一次性吐出」）；
- `ChatStore` 把增量按 80ms / 400 字合并后回主线程刷新，既不卡又保证逐字出现；
- 想排查延迟到底发生在哪一段：`SWIFTAI_STREAM_LOG=1` 启动，会打印
  `[perf] session created / pow solve / first token / stream finished (+x.xxs)`。

**两条通道（自动切换）**

| 通道 | 说明 |
|---|---|
| 直连 | `URLSession` 复刻请求（带抓来的头），日常最快 |
| 浏览器通道 | 直连被 401/403 拒绝时，改在已登录的隐藏 `WKWebView` 里 `fetch`，用同一份登录态与浏览器环境 |

**DeepSeek 网页版**：链路是建会话 → 领 PoW 挑战 → 本地求解（`DeepSeekHashV1`，keccak-23，
跳过第 0 轮）→ 带 `x-ds-pow-response` 发起对话；上下文由服务端按会话保存，
`parent_message_id` 续聊，会话失效会自动重建一次。

**千问网页版**：`POST /api/chat/completions`，`chat_id` 续聊；请求体以抓包模板为准。

**附件为什么不走原生上传**：网页版上传文件要先过 `upload_file` 这类未公开接口 + 各自的 PoW/签名，
不稳；所以文本类统一在本地抽成文字（`Chat/Attachment.swift`）再随消息发出，对所有通道都成立。
图片在 OpenAI 兼容的视觉模型上走原生 `image_url`；网页版退化为本地 OCR。

### B. OpenAI 兼容接口（稳定，可换任意模型）

| 预设 | Base URL | 模型 |
| --- | --- | --- |
| DeepSeek 官方 | `https://api.deepseek.com/v1` | `deepseek-chat` |
| 千问 DashScope | `https://dashscope.aliyuncs.com/compatible-mode/v1` | `qwen-plus` |
| 本地 free-api 桥接 | `http://127.0.0.1:8000/v1` | `deepseek` |
| Ollama | `http://127.0.0.1:11434/v1` | `qwen3` |

### C. 离线演示

不联网，逐字吐固定文本，用来验证 UI / 流式 / 落库链路。

## 性能：彩球到底从哪来

之前「无论请求成不成功，点发送先转几秒彩球，然后才开始出字」，根因不在网络，而在
**主线程被 PoW 求解堵住了**：

- 工程模板默认 `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`，所有没显式标注的
  async 函数（建会话、领挑战、求解、SSE 逐行解析）都隐式跑在主线程；
- 即便把它们塞进 `Task.detached`，只要目标函数是 `@MainActor` 的，调用仍会被拉回主线程；
- DeepSeek 的挑战难度是 144 000，Debug（`-Onone`）下单次哈希约 200µs，
  最坏要跑十几秒——这就是那颗彩球。

修复三处：

1. 把默认隔离改成 `nonisolated`（工程设置），网络与解析真正离开主线程；
   `ChatStore` 再用一层 `Task.detached` + 批量回主线程，主线程只负责贴文本。
2. `DeepSeekHash` 重写求解器：裸指针复用工作区（不再每个 nonce 建数组）、
   按 CPU 核数并行搜索、命中即收手。
3. Debug 配置改用 `-O`（`SWIFT_OPTIMIZATION_LEVEL`）。Debug 的 `-Onone` 会让这段
   纯计算慢上百倍；全工程只有 5 千行，`-O` 构建依旧几秒，需要单步调试时可临时改回 `-Onone`。

实测（本机，DeepSeek 网页版真实账号）：PoW 从「6.4s 且占满主线程」变成「0.01s 在后台」，
首字延迟 7.0s → 0.5s，全程主线程最大停顿 0.06s（看门狗无告警）。

### 复现 / 自测开关

| 开关 | 作用 |
| --- | --- |
| `SWIFTAI_STREAM_LOG=1` | 打开诊断输出（含主线程停顿看门狗） |
| `SWIFTAI_PERF_FILE=/tmp/swiftai.log` | 诊断输出同时写文件（从 Finder 启动时 stdout 收不到） |
| `SWIFTAI_PROVIDER=mock` | 临时切换服务商，不动你的设置 |
| `SWIFTAI_AUTOSEND="你好"` | 启动后自动发一条，无人值守也能复现 |
| `SWIFTAI_BASE_URL=...` | 把请求指到别处（例如故意指到打不通的地址测失败路径） |

环境变量从 Finder 启动带不进去，可以写成 `/tmp/swiftai_diag.json`：
`{ "SWIFTAI_STREAM_LOG": "1", "SWIFTAI_PERF_FILE": "/tmp/swiftai.log", "SWIFTAI_AUTOSEND": "你好" }`。
卡顿发生时会打印 `[stall] 6.38s while: 发送-已插入气泡`——后半句就是当时主线程在做的事。

## 界面：全部走原生

- 布局：`NavigationSplitView` + `List(.sidebar)`（系统侧栏、侧栏折叠按钮、选中态、
  Section 分组、右键菜单都是系统的）；设置是 `Form(.grouped)` 的 sheet。
- 搜索：侧栏里直接放一个 **`NSSearchField`**（系统搜索控件，放大镜/清除按钮/焦点环都是原生的），
  固定在列表上方；过滤逻辑仍是 `ChatStore.groups`。
  早先用 `.searchable(placement: .sidebar)`，它会在侧栏顶部生成一块系统 pocket 背景（一块实心带），
  和「照片」的观感不符，所以改成把控件放进内容里。
- 顶栏：全部交给系统工具栏——`[侧栏开关][新建]` 在导航区，`[更多选项]` 在右侧操作区，
  都是系统尺寸（36pt 圆形玻璃），没有任何自定宽高。
  注意相邻的两个 `ToolbarItem` 若放进同一个 `ToolbarItemGroup`，macOS 26 会把它们并成一颗大胶囊，
  所以两个按钮必须分成两个 `ToolbarItem`。
- 标题：用系统标题栏而不是自绘标题——`navigationTitle` 放会话名、`navigationSubtitle` 放模型，
  窗口设 `toolbarStyle = .unified` + `titleVisibility = .visible`，标题和按钮因此落在同一行。
- 按钮：`.buttonStyle(.glass)` / `.glassProminent`，形状、圆角、内边距、hover 反馈都由 macOS 决定。
- 对话台：三块各自是系统玻璃，高度统一取 `ComposerMetrics.height = 36` ——
  左 `+` 圆形玻璃钮（新对话）、中间输入胶囊、右发送/停止圆钮。
  圆钮用 `.glassEffect(.regular, in: .circle)`，输入条 `.frame(height: 36)` 保持默认胶囊；
  发送键可点时叠 accent 着色，生成中变成 `stop.fill`。
- 附件：`+` 打开 `NSOpenPanel`，`allowedContentTypes` 由服务商决定（`ProviderKind.allowedAttachmentTypes`）；
  选好的文件在输入框上方排成玻璃小胶囊，可逐个移除，发送后清空。
  文件在本地抽成文字随消息发送（PDF 用 PDFKit，纯文本直接读，单文件 12k 字截断），
  用户气泡里只显示回形针 + 文件名，正文只进提示词、不刷屏。
- 图片：两条路自动选。**能看图**的通道（OpenAI 兼容 + 模型名像视觉模型，如 `qwen-vl-max`）
  直接把图片按 `image_url` 的 base64 发（长边缩到 1568、JPEG 0.8）；
  网页版没法传文件，就用系统 **Vision 本地 OCR** 把图里的文字认出来当文本发，
  认不出字时直接提示换视觉模型。
- 更多菜单：入口在工具栏右侧（就是原来的搜索按钮位），`⋯` 上挂
  `.popover(arrowEdge: .bottom)`（按钮在顶部，浮层向下展开）；
  里面是「图标 + 标题 + 一行说明 + 开关」的行，行间原生 `Divider()`——
  和「天气 / 预览」的更多菜单同一种语汇。深度思考、联网搜索都收在这里，界面上没有常驻芯片。
  搜索不再占工具栏按钮：它常驻在侧栏顶部（`.searchable`），所以放大镜是多余的。
- 设置：没有「完成」按钮——改动即时生效、关窗即落盘；sheet 里留了一个隐形的 Esc 关闭通道。
- 侧栏行：一行对话就是一张系统玻璃卡片（`glassEffect(.regular, in: .rect(cornerRadius: 16, style: .continuous))`），
  里面两行——时间小字（`M.d h:mma`，次要色）+ 会话标题（13pt medium）；选中态在玻璃上叠强调色。
  **这里刻意没有用 `List(selection:)`**：它会在行背后再画一层圆角高亮，和玻璃卡片套在一起就是双 container。
  现在选中靠 `onTapGesture` + **1.5pt 浅蓝描边**（`controlAccentColor`），不给玻璃上色；
  `.listStyle(.sidebar)`、Section 分组、右键菜单都保留。
  卡片用 `listRowInsets(top: 3, leading: -10, bottom: 3, trailing: -10)` 抵掉侧栏 List 自带的 16pt 行内边距，
  左右各留 6pt 余量 —— 宽度和原来的行容器一致，行间 6pt。
  代价：侧栏不再响应上下方向键（需要的话可以补 `onKeyPress`）。
- 遮罩：左侧渐变、右侧硬边。
  - 侧栏：列表套一层 `.mask { 顶部 52pt 由透明渐变到实心 }`，内容是**变透明**露出侧栏材质，
    不是叠一层同材质（那样看不出任何变化 —— 这是之前"没修"的真正原因）。
    实测：在应用内截自己的窗口，侧栏顶部亮度 0.27 → 0.37 → 0.46 → 0.48 逐级变亮，渐变确实在。
  - 详情区：顶部 52pt 一块 `windowBackgroundColor` 实心遮罩（hard），`ignoresSafeArea(edges: .top)` 顶进标题栏；
    离屏渲染实测顶部 52pt 最大亮度 0.12（无文字）、下方 0.87。
- 排版：字号统一用语义字号（`.body` / `.caption` / `.title2`），没有硬编码的 13.5、11.5 之类。

## 浮层规格（录屏逐像素测得）

录屏 2940×1912px = 1470×956pt @2x。

| 项 | 实测 | 常量 |
| --- | --- | --- |
| 胶囊 | 1054×174px → 528×88pt，完整胶囊 | `barWidth` / `barHeight` |
| 顶边距屏幕上沿 | 350px → 175pt | `topInset` |
| 文字左内边距 | 74px → 37pt | `leadingInset` |
| 字号 | 占位符宽 105pt → 22.5pt | `fontSize` |
| 面板内部 | `#081822` → `#1A5073` | 深色梯度 |

这是**唯一**保留自绘尺寸的地方：浮层要的是"和 Siri 一模一样"，而系统玻璃比 Siri 实际浮层透得多，
所以额外叠了一层纯黑纵向梯度（0.82→0.12）压暗。开关在 `OverlayMetrics`。

## 代码结构

```
SwiftAI/
├─ SwiftAIApp.swift              App 入口 + AppDelegate + 原生菜单命令
├─ OverlayMetrics.swift          浮层设计规格
├─ OverlayModel.swift            浮层状态
├─ Chat/
│  ├─ Conversation.swift         会话 / 消息模型
│  ├─ ChatStore.swift            会话仓库：分组、选中、落库、流式编排
│  ├─ ChatClient.swift           provider 协议 + SSE / 错误解析
│  ├─ ProviderSettings.swift     服务商配置（UserDefaults + Keychain）
│  ├─ PoW/DeepSeekHash.swift     Keccak-23（DeepSeekHashV1）与求解器
│  └─ Providers/                 OpenAI 兼容 / DeepSeek 网页 / 千问网页 / 离线演示
├─ UI/
│  ├─ OverlayView.swift          浮层视图
│  ├─ OverlayPanel.swift         无边框 nonactivating 面板
│  ├─ OverlayPanelController.swift  定位、动效时序、外部点击收起
│  ├─ Main/                      MainWindowController / MainWindowView / SidebarView /
│  │                             ChatDetailView / SettingsView
│  └─ Shared/                    LocalState、MarkdownText、VisualEffectView
└─ Support/                      GlobalHotKey、StatusItemController、Keychain、
                                  BrowserLogin、WebBridge、WebCapture、
                                  Perf / Diag / StallWatchdog（诊断）、
                                  LegacyMigration（改名后的数据搬家）
```

### 两处工程取舍

1. **`@LocalState` 而不是 `@State`**：本机在无 Swift 宏插件的环境里构建，`@State` 无法展开，
   所以 `Shared/Controls.swift` 提供了一个语义等价的属性包装器。有完整工具链时可整体换回。
2. **主窗口用 AppKit 管**：浮层提交后要能从任意上下文立刻把窗口叫出来，持有 `NSWindow` 最直接。

## 已验证 / 未验证

已验证（本机）：

- `DeepSeekHashV1` 与公开逆向样例逐字节一致
  （`ba086ad9cd785ce30506_1778827137414_111232` → `25993986747b46f9…`），
  SHA3-256 输出与 Python `hashlib.sha3_256` 一致；`-O` 下 14.4 万次求解 ≈ 25ms（10 核并行）。
- DeepSeek 网页版真实对话：首字 0.5s、整段 1.3s，主线程无停顿；故意打不通时 10ms 内报错，同样不卡。
- 浮层视觉与参考录屏逐像素比对、出现/收起动效、`⌥Space`、点击外部与失焦收起。
- 主窗口原生布局与两种状态渲染、Markdown 分块渲染。
- 浮层 → 新会话 → 流式 → 落盘整条链路（用离线演示提供者跑通）。

千问网页版的端到端请求还没在真实账号上跑过（本机只有 DeepSeek 的登录态）。
若第一次跑就报错，把设置里「测试连接」的报错原文发我，通常只差 Cookie 或 token 过期。

## 与真实 Siri 的差异

1. 浮层光标用系统原生（保证输入法/选区正确），Siri 的带外发光。
2. Siri 的检索结果列表、建议 chip、语音波形未实现——本工程聚焦"输入即对话"。
3. 网页版直连属于非公开接口，随时可能失效；长期建议用 OpenAI 兼容接口。
