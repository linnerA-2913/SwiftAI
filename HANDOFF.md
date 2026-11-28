# 交接文档（HANDOFF）

写于 2026-11-28 10:20，用于交接给下一个会话/模型。**先读这一页，再动代码。**

---

## 0. 一句话现状

SwiftAI 的功能面已经完整可用（对话、流式、网页版登录、侧栏搜索、会话卡片、附件、图片/OCR）。
唯一没有收敛的是**「系统原生滚动遮罩」的观感**：现在用的是"实心色块 + 渐变蒙版"的替代实现，
不是 AppKit 自己那套 `NSScrollPocket` 的模糊。用户对这一点的要求是「必须一模一样」，尚未达成。

---

## 1. 工程与运行

- 路径：`/Users/rayxu/WorkBuddy/2026-11-27-20-21-54/SwiftAI/`
- 工程：`SwiftAI.xcodeproj`，scheme `SwiftAI`，产物 `SwiftAI.app`
- bundle id：`com.rayxu.SwiftAI`（改名时从 com.rayxu.SiriAIOverlay 迁过来，旧数据由
  `Support/LegacyMigration.swift` 首次启动搬一次：会话记录、UserDefaults、WebKit 登录态、Keychain 旧 service）
- 构建验证命令（本机 Xcode 26 / macOS 26 SDK）：

  ```bash
  xcodebuild -project SwiftAI.xcodeproj -scheme SwiftAI -configuration Debug \
             -derivedDataPath /tmp/swiftai_build build
  ```

- 重要构建设置（不要回退）：
  - `SWIFT_DEFAULT_ACTOR_ISOLATION = nonisolated` —— 之前是 MainActor，导致整条网络链路跑主线程（见 §4）
  - Debug 配置 `SWIFT_OPTIMIZATION_LEVEL = -O` —— 否则 PoW 求解慢上百倍
- 主窗口是 **AppKit 创建的 NSWindow + NSHostingView**（`UI/Main/MainWindowController.swift`）。

---

## 2. 当前遮罩实现（用户不满意的部分）

### 2.1 代码位置

| 位置 | 文件:行 | 现在是什么 |
|---|---|---|
| 窗口配置 | `UI/Main/MainWindowController.swift:38` | `titlebarAppearsTransparent = true`、`toolbarStyle = .unified`、`.fullSizeContentView` |
| 详情区顶部（hard） | `UI/Main/ChatDetailView.swift:120-130` | `Color(nsColor: .windowBackgroundColor)` 实心层，高 52pt，`.ignoresSafeArea(edges: .top)` |
| 详情区底部 | `UI/Main/ChatDetailView.swift` footer | `.background(.bar)` 系统材质 |
| 侧栏顶部渐变 | `UI/Main/SidebarView.swift:25` | `list.mask { 顶部 52pt 线性渐变 clear→black }` |
| 系统 API 调用 | `UI/Main/MainWindowView.swift:25` | `.scrollEdgeEffectStyle(.hard, for: .top)` / `.soft, for: .bottom)` |

### 2.2 已验证的事实（别重复这些实验）

1. **`.scrollEdgeEffectStyle(.soft)` 在这套宿主里完全不绘制**。论证方式：同一份最小 demo，
   `soft` 与默认两种情况下**逐类名 diff 视图树完全一致**（0 处差异）；`NSScrollPocket` 里的
   `PocketMask` / `PocketBlur` 始终 `hidden=true, alpha=0`、`bounds 0×0`。
   试过的宿主：`NSHostingView`、`NSHostingController`、有/无导航容器、`titlebarAppearsTransparent` true/false、
   甚至纯 SwiftUI `WindowGroup` 场景 —— 全部一样。
2. `.hard` 只会把这两个子层的 `alpha` 设成 1，`bounds` 仍是 `0×0`、仍 `hidden`，观感上等于没画。
3. 纯 AppKit `NSScrollView`（甚至直接作为 `window.contentView`）在同一台机器上同样不激活 pocket blur。
4. `NSScrollPocket` 的高度对应两条系统栏：详情区 52pt、侧栏（搜索栏时代）98pt。
5. `.searchable(placement: .sidebar)` 会在侧栏顶部生成一块 **pocket 背景**（就是用户说的"实心带"），
   已改成在侧栏内容里放 `NSSearchField`（`SidebarView.swift` 里的 `SearchField`），pocket 随之消失。
6. **同材质叠同材质 = 零变化**：侧栏本来就是 `.sidebar` 材质，上面再叠一层 `NSVisualEffectView(.sidebar)`
   肉眼看不出来。侧栏渐变只能靠"让内容变透明"（`.mask`）实现，这条已生效（实测亮度 0.27→0.37→0.46→0.48 爬升）。
7. `.mask` 作用在 `List` 上是有效的（单独 demo 验证过）。

### 2.3 下一步该试什么（按优先级）

1. **换成真正的 AppKit 滚动视图**：用 `NSViewRepresentable` 包 `NSScrollView` 承载消息列表，
   让 pocket 有机会接管（`automaticallyAdjustsContentInsets = true`，容器顶到窗口顶）。
   注意：同机测试里裸 `NSScrollView` 也没激活，所以要先在"能真看到屏幕"的环境里确认。
2. **确认 pocket blur 是否只对窗口自身的 toolbar-scroll 集成生效**：检查 `NSWindow` 的
   `toolbar` 是否由 SwiftUI 建立（现在是的），尝试改成 AppKit `NSToolbar` + `NSToolbarItem`，
   或给窗口设 `titlebarSeparatorStyle`、`window.toolbar?.allowsExtensionItems`。
3. **验证 pocket blur 是否为"滚动瞬时态"**：iOS 26/macOS 26 的边缘效果通常在滚动时出现、停手后淡出。
   若如此，用户看到的"没有遮罩"其实是因为截图时已停止滚动；这需要在真机上滚动时录像确认。
4. 如果以上都不行，再回退到 §2.2 的替代实现（实心 hard + 渐变 mask），并在 README 里写清楚原因。

---

## 3. 功能面清单（已完成，勿回退）

- 流式对话：`Chat/ChatStore.swift`，`Task.detached` 读流 + 80ms/400 字批量回主线程（`StreamingBuffer`）
- 三个 provider：OpenAI 兼容 / DeepSeek 网页版（含 PoW）/ 千问网页版；`Chat/Providers/*`
- DeepSeek PoW：`Chat/PoW/DeepSeekHash.swift`，裸指针复用 + `DispatchQueue.concurrentPerform` 并行，
  `-O` 下 144k 次求解约 25ms
- 登录：`Support/BrowserLogin.swift` + `Support/WebBridge.swift`（抓包复用 Authorization/Cookie/请求体模板）
- 侧栏：`UI/Main/SidebarView.swift` —— `List(.sidebar)` + 自绘玻璃卡片（`.glassEffect(.regular, in: .rect(cornerRadius: 16, style: .continuous))`），
  **没有用 `List(selection:)`**（它会在行背后再画一层圆角高亮，形成"双 container"），
  选中靠 `onTapGesture` + 1.5pt 浅蓝描边；`listRowInsets(top: 3, leading: -10, bottom: 3, trailing: -10)` 抵掉 List 自带内边距。
  代价：侧栏不支持方向键移动选中。
- 搜索：侧栏内容里放 `NSSearchField`（`SidebarView.SearchField`），绑定 `ChatStore.searchText`
- 对话台：`[+] [输入胶囊] [↑]`，高度统一 `ComposerMetrics.height = 36`（`ChatDetailView.swift` 底部）；
  `+` 打开 `NSOpenPanel` 选附件
- 附件：`Chat/Attachment.swift`（文本/PDF 抽文字；图片走视觉模型 `image_url` 或本地 Vision OCR），
  正文拼进请求、气泡只显示文件名；图片本体只在内存，不落盘
- 工具栏：`[侧栏开关][新建]`（`.navigation`）+ `[更多选项 …]`（`.primaryAction`，popover 放深度思考/联网搜索）。
  **注意**：相邻两个 `ToolbarItem` 若放进同一个 `ToolbarItemGroup`，macOS 26 会合并成一颗大胶囊，必须拆开。
- 标题：`navigationTitle`（会话名）+ `navigationSubtitle`（模型），窗口 `.unified`

---

## 4. 踩过的坑（省时间用）

1. **默认 MainActor 隔离**：工程模板的 `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` 会让所有未标注的
   async 函数隐式跑主线程，`Task.detached` 也拉不回来 —— 这是"点发送先转 6 秒彩球"的元凶。
2. **Debug 的 `-Onone`** 让纯计算慢 ~200 倍，PoW 会从 25ms 变 6s。
3. `URL.host` 丢端口 → 统一用 `Chat/ChatClient.swift` 的 `URL.originString`。
4. SwiftUI 的 `@State` 在本机工具链无法展开（宏插件缺失），统一用项目自带的 `@LocalState`。
5. 视图树/几何排查工具：
   `SWIFTAI_STREAM_LOG=1` 开诊断、`SWIFTAI_PERF_FILE=/tmp/x.log` 落文件、
   `SWIFTAI_SNAPSHOT=/tmp/win.png` 让 App `cacheDisplay` 截自己窗口（材质/玻璃不会被渲染，但文字、实心层、蒙版可见）、
   `SWIFTAI_PROVIDER=mock|openAICompatible|deepseekWeb`、`SWIFTAI_MODEL=...`、`SWIFTAI_BASE_URL=...`、`SWIFTAI_AUTOSEND=...`
   从 Finder / `open` 启动时用 `/tmp/swiftai_diag.json` 写这些键。
6. 本机 **没有录屏权限**：`screencapture`、`CGWindowListCreateImage` 都拿不到画面；
   因此"看起来对不对"只能靠用户截图 + 上面的自截图/像素统计。

---

## 5. 沟通教训（对下一个模型）

- 用户要的是**系统原生效果一模一样**，不接受"接近/复刻"的替代品。
- 不要再声称"已实现"而没有客观证据。能给的证据只有两类：
  (a) 视图树里的真实 frame / hidden / alpha；(b) 像素统计（亮度分布）。
- 遇到"系统效果不出现"，先核对**窗口配置**（透明标题栏、fullSizeContentView、toolbarStyle、宿主方式），
  再怀疑 API，不要一头扎进"自己造一个"。
- 同材质叠加、`.mask` 作用对象这类"看起来对但视觉为零"的问题，必须用像素统计验证。

---

## 6. 待办

- [ ] 拿下面板遮罩的原生实现（见 §2.3）
- [ ] 侧栏恢复方向键移动选中（`onKeyPress`）
- [ ] 附件正文目前随消息存进 `conversations.json`，可考虑发完即丢
- [ ] `Application Support/SiriAIOverlay`、`com.rayxu.SiriAIOverlay.plist`、旧 keychain 条目可清理
