# 交接文档（HANDOFF）

最后更新：2026-11-29 10:00 · 交接给下一个会话／模型。**先读这一页再动代码。**

---

## 0. 一句话现状

功能面完整可用（对话、流式、网页版登录、侧栏搜索、Markdown/Mermaid/图片、并行多流、钥匙串）。
**工作区有大量未提交改动**（用户要求「验证通过后由他说提交才提交」），最后一次提交是
`d4c552d Move captured web credentials from UserDefaults into the keychain`。

已构建并安装到 `/Applications/SwiftAI.app`（Debug），App 正常运行，Debug/Release 均 **0 error / 0 warning**。

**当前安装/运行的版本**：侧栏顶部 = 搜索框 + 「下一轮用谁」开关，吸附条没有任何自绘背景
（`SidebarView` 只用 `safeAreaBar` + `VStack`）；开关 = 两块玻璃**各自独立**
（底板 `.regular.tint(black 0.45)`、focus `.regular.interactive()`、padding 布局、图标 `.overlay`）。
不要再塞进 `GlassEffectContainer`：融合会把 focus 的边缘糊成一条长渐变。见 §3、§4。

---

## 1. 工程、构建、诊断

- 路径 `/Users/rayxu/WorkBuddy/2026-11-27-20-21-54/SwiftAI/`，工程 `SwiftAI.xcodeproj`，scheme `SwiftAI`
- bundle id `com.rayxu.SwiftAI`；AppKit `NSWindow` + `NSHostingView`（`UI/Main/MainWindowController.swift`）
- 构建：

```bash
xcodebuild -project SwiftAI.xcodeproj -scheme SwiftAI -configuration Debug \
           -derivedDataPath /tmp/swiftai_finder build
# 安装：pkill -x SwiftAI; rm -rf /Applications/SwiftAI.app
#       ditto /tmp/swiftai_finder/Build/Products/Debug/SwiftAI.app /Applications/SwiftAI.app
```

- 不要回退的构建设置：`SWIFT_DEFAULT_ACTOR_ISOLATION = nonisolated`（否则整条网络链路跑主线程）、
  Debug 的 `SWIFT_OPTIMIZATION_LEVEL = -O`（否则 PoW 从 25ms 变 6s）
- `@State` 在本机工具链不可用（宏插件缺失），统一用项目自带的 `@LocalState`
- 诊断开关（写 `/tmp/swiftai_diag.json`，或启动环境变量）：
  `SWIFTAI_STREAM_LOG=1`、`SWIFTAI_PERF_FILE=/tmp/x.log`、`SWIFTAI_PROVIDER=mock|deepseekWeb|qwenWeb`、
  `SWIFTAI_MODEL=`、`SWIFTAI_BASE_URL=`、`SWIFTAI_AUTOSEND=`、`SWIFTAI_SNAPSHOT=/tmp/win.png`
- **本机没有录屏权限**：`screencapture` / ScreenCaptureKit 都拿不到画面；`cacheDisplay` 也拍不到
  材质与玻璃层（拍出来是白的）。所以「看起来对不对」只能靠用户截图，不要声称已验证视觉。

---

## 2. 本轮（11-29）已完成、未提交的改动

| 主题 | 文件 | 要点 |
|---|---|---|
| 流式正确性 | `Chat/Providers/DeepSeekStreamParser.swift`、`DeepSeekWebClient.swift`、`QwenWebClient.swift` | 按片段下标 + 已发字符数去重（修「联网搜索正文被吞」）；按 phase 分流（思考/检索/正文）；思考按累积数组做前缀 diff；`incremental_output=true`；`thinking_mode=Disabled`；首字节 25s；正文静默收尾 |
| 并行多流 | `Chat/ChatStore.swift` | `sessions: [UUID: StreamSession]`，每会话独立 buffer / heartbeat / task / watchdog / token；过期收尾按 token 丢弃；存档损坏先备份 |
| 渲染 | `UI/Shared/MarkdownText.swift`、`Support/MermaidRenderer.swift`(新)、`Support/RemoteImageLoader.swift`(新) | 图片块、Mermaid（内置 `Resources/mermaid.min.js`）、六级标题、表格列宽锁定、代码块 420pt / 表格 480pt 限高、token 分级淡入 |
| 动效 | `UI/Shared/StreamMotion.swift`、`ShimmerLabel.swift`(新) | 正文只淡入、组件淡入 + 6pt 上浮、`easeOut` 不用弹簧；「正在思考」用 CA 扫光 |
| 性能 | `StreamMotion.swift`(缓存)、`MarkdownText.swift` | 块解析 8 槽 LRU、AttributedString/Text/净化三层缓存、正文 16ms 一批、滚动 50ms、思考节流 5Hz |
| 安全 | `Support/Keychain.swift`、`UI/Main/SettingsView.swift` | iCloud 钥匙串同步开关（`kSecAttrSynchronizable`，默认关） |
| 侧栏开关 | `UI/Main/ProviderSwitch.swift`(新)、`Resources/{deepseek,qwen}-logo.svg`、`ChatStore.switchProvider(to:)` | 见 §4 |

新增文件都是 untracked，`git status` 可见。**没有 commit / push。**

---

## 3. 侧栏顶部吸附条背景：结论与红线

用户明确要求：**不要任何自绘**（材质、渐变遮罩都算），宁可保留系统原有的硬边。

已核实的事实（`NSScrollEdgeEffect.h` + 2026-11-29 10:10 的 hard/soft 对照采样）：

- `NSScrollEdgeEffectStyle` 只有三种：`automatic / hard / soft`，没有高度、透明度、模糊半径可调。
- **触发条件是「玻璃」，不是条的高度**（2026-11-29 10:15 A/B 实测，同样 6s 采样）：

  | 条里放了什么 | pocket 尺寸 | PocketMask / PocketBlur alpha |
  |---|---|---|
  | 只有搜索框 | 264×88 | 0.00 / 0.00（软边，正常） |
  | 搜索框 + 同样 38pt 高的**普通矩形** | 264×134 | 0.00 / 0.00（软边，正常） |
  | 只有搜索框 + 一枚 12pt 高的**玻璃** | 264×108 | 1.00 / 1.00（切成硬遮罩） |
  | 搜索框 + 玻璃 tab | 264×134 | 1.00 / 1.00（切成硬遮罩） |
  | 改成 `safeAreaInset` 承载 | 264×134 | 0.95 / 0.90（仍被遮罩） |

  结论：**只要 `safeAreaBar` 里出现 glassEffect，系统就把该区域的边缘效果切成硬遮罩**；
  条里换成普通视图（高度一样）软边立刻回来。

  **绕法（当前实现）**：顶部承载改用 `safeAreaInset(edge: .top)` 而不是 `safeAreaBar`。
  inset 不创建 pocket，列表自己那条边缘效果就回到柔和模式（实测 alpha 0.95 / 0.90），
  内容不再被硬裁；搜索框与 tab 的视觉完全不变。这是 2026-11-29 10:16 用户确认可用的版本。

- **`.hard` 与 `.soft` 的 pocket 视图树逐字段相同**，两者都是：
  `PocketMask hidden=true alpha=0.00 0×0`、`PocketBlur hidden=true alpha=0.00 0×0`、
  `NSHardPocketView hidden=true 0×0`，pocket 自身 `hidden=false innerOp=1.00`。
  也就是说**系统那层柔和模糊在这套宿主上根本不绘制**。
- 两者唯一的差别是**裁切行为**：`.hard` 把列表内容裁在条边界上（= 看到一条硬边）；
  `.soft` 不裁，内容继续往条里滑，于是从不透明的玻璃 tab 下面透出来（= tab 变脏）。
- SwiftUI 文档只有一句相关描述：`safeAreaBar` "extends the edge effect of any scroll views
  affected by the inset safe area"。效果本身没有可调参数。
- 结论：在「纯原生 + 不自绘 + 不动 tab」三个约束下，**柔和渐变没有可用实现**。
  要得到 Finder 那种效果，只能等系统在正确宿主下真正绘制 pocket blur，或者允许自绘一层材质渐隐。

现状：`UI/Main/SidebarView.swift` = `list.safeAreaBar(edge: .top) { VStack { SearchField; ProviderSwitch }.padding(10/6) }`，
**没有任何** `.scrollEdgeEffectStyle` / `.scrollEdgeEffectHidden` / `.background(.bar)` / `.mask`。
不要再加回去，用户会直接杀会话。

---

## 4. 侧栏「下一轮用谁」开关（ProviderSwitch）

结构（`UI/Main/ProviderSwitch.swift`，当前就是这个版本，与用户认可的截图一致）：

```
GlassEffectContainer(spacing: 6) {
    ZStack {
        1. 底板 Capsule  .glassEffect(.regular.tint(black 0.22))
        2. focus Capsule .glassEffect(.regular.interactive().tint(white 0.16))
                         frame(半格宽, 32) + padding(.leading, 3 + 半格×index)   ← 布局定位
    }
}
.overlay { 图标层 HStack（两枚 logo 固定不动的两半） }
.frame(height: 38)
```

关键结论（都是实测踩出来的，别再重复）：

1. **位置必须用布局（padding/frame），不能用 `.offset`**：液态玻璃由系统原生图层托管，
   transform 位移会让它画到「既不是旧位也不是新位」的地方（看起来偏出去还变宽）。
2. **不要给带 `glassEffect` 的视图加 `.geometryGroup()`**：会让玻璃渲染位置和布局脱节。
3. **底板与 focus 放进同一个 `GlassEffectContainer` 会被融合**：好处是有那条柔和过渡（用户喜欢），
   代价是 focus 自己的边被吃掉 → 所以 focus 需要 `tint(white 0.16)` 才能在融合体里读出来。
   若用户要求「focus 边界清楚」，把两者拆成独立玻璃（去掉容器、focus 去掉 tint），但那样底板会发白。
4. **图标层要用 `.overlay`**，不要只靠 ZStack 顺序：原生玻璃图层的层序不完全受 ZStack 控制，
   图标会被磨糊。
5. `ChatStore.startConversation(with:)`：切 tab = **用该通道开一条新对话**
   （内部先改 `settings.kind`，再走 `newConversation()`——已有空白会话就复用，不会堆一堆空的「新对话」）。
   正在生成的流不受影响：每条会话各有自己的 `StreamSession`。
6. 当前会话的 provider 不是网页版两家（API / 离线演示）时，`activeIndex == nil` → focus 玻璃 opacity 0。

---

## 5. 踩过的坑（省时间）

1. 默认 MainActor 隔离会让 async 代码跑主线程（"点发送先转几秒彩球"的元凶）。
2. Debug 的 `-Onone` 让纯计算慢 ~200 倍。
3. `URL.host` 丢端口 → 用 `ChatClient.swift` 的 `URL.originString`。
4. `List(selection:)` 会在行背后再画一层高亮 → 侧栏用自绘玻璃卡片 + `onTapGesture`。
5. 相邻 `ToolbarItem` 放进同一个 `ToolbarItemGroup` 会被合并成一颗大胶囊，必须拆开。
6. `titlebarAppearsTransparent` 必须是 `false`，否则系统滚动边缘效果完全不画（已实测）。
7. 裸 ``` 围栏曾被 `MarkdownSanitizer` 当「半截围栏」隐藏，导致代码块塌成正文（阈值已改成 ≤2）。

---

## 6. 待办

- [ ] 侧栏顶部吸附条背景：在纯原生约束下没有解，除非用户松口允许一层系统材质 + 短渐隐
- [ ] `ProviderSwitch` 玻璃形态还没定稿（融合 vs 分离，见 §4.3）
- [ ] 并行多流只做了单流 smoke test，需要用户手动「A 发长问题 → 切 B 发一条」验证
- [ ] 侧栏方向键移动选中（`onKeyPress`）
- [ ] 附件正文随消息存进 `conversations.json`，可考虑发完即丢
- [ ] 旧 bundle id 域名 / 旧钥匙串条目可清理

---

## 7. 回滚指引

```bash
# 只回滚侧栏（去掉开关）
git checkout -- SwiftAI/UI/Main/SidebarView.swift
# 彻底丢弃本轮全部未提交改动（慎用：会删掉 §2 的所有工作）
git checkout -- . && git clean -fd SwiftAI/Resources SwiftAI/Support SwiftAI/UI
```
