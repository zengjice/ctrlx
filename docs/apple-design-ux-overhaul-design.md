# CtrlX 双端界面与交互优化设计方案（Apple Design）

**日期**：2026-12-27
**状态**：已完成四阶段实施及第一、二轮验收评审全部 13 项问题（F01–F13）修复，并通过受影响单元测试、全量变更文件 SwiftFormat（0/130）、SwiftLint 严格校验（2,438 文件 0 违规）、仓库边界检查以及 Mac（`CtrlxServer`）与 iOS 设备 SDK（`Ctrlx`）双端 Debug 编译验证（未提交、未安装、未发布）。
**基线**：分支 `ux`，提交 `db79ef1b3bc05ba9a4fd693e2a8efdccf3a4292d`（`v3.1.58`），工作树 `/Users/zengjice/Projects/coding/ctrlx/.worktrees/ux`（进入本步骤时工作树干净）。
**参考规范**：`apple-design`（WWDC *Designing Fluid Interfaces*、*The Details of UI Typography*、*Designing Audio-Haptic Experiences*、*Principles of Great Design*）、[AGENTS.md](../AGENTS.md)、[Swift Patterns](swift-patterns.md)。

---

## 1. 基线记录

### 1.1 环境与目标平台
- **工具链与 SDK**：Xcode `27.2`（`27B52`），macOS `27.2` SDK、iOS `27.2` SDK。
- **最低系统版本**：[CtrlxPackage/Package.swift](../CtrlxPackage/Package.swift) 声明 `.macOS(.v15)` 与 `.iOS(.v18)`（所有 macOS 26 / iOS 26 特性均须使用 `#available` 渐进增强并提供原生降级）。
- **审计规模**：客户端三层共 938 个 Swift 文件，其中视图/UI 文件 326 个（`CtrlxCommon/UI` 与 `Views` 137 个、`CtrlxFeature` 106 个、`CtrlxServerFeature` 499 个含 81+ 视图组件）。

### 1.2 量化基线指标

| 维度 | `CtrlxCommon`（共享） | `CtrlxFeature`（iOS） | `CtrlxServerFeature`（Mac） | 基线问题摘要 |
| --- | --- | --- | --- | --- |
| 集中式设计 Token / 自定义 `ButtonStyle` | 0 / 0 | 0 / 0 | 0 / 0（42 处 `.buttonStyle(.plain)`） | 4 组冲突暖铜/蓝主色（`#B86E51`、`#AB6E52`、`#975b3f`/`#e0b295`、`#0169CC`）；12+ 散落圆角；按下无实时反馈 |
| 弹簧物理 vs 固定缓动 | 1 处弹簧 / 12 处缓动 | 仅 1 文件（`RoomListView`）用弹簧 / 6 处缓动 | 0 处弹簧 / 11 处缓动 | 动画整体机械且不可中途打断 |
| 自定义手势连续性（1:1 / 投射 / 橡皮筋） | — | 0 / 5 处跟手 | 0 / 1 处跟手 | 全部 6 处自定义切页手势仅在抬手 `.ended` 时按固定距离阈值硬切 |
| 材质纵深、Liquid Glass 与滚动边缘 | 0 处 Glass；全员 `.regularMaterial`；仅 1 处阴影 | 仅 1 处（`TerminalQuickActionOverlay`）用 iOS 26 Glass | 0 处 Glass；侧栏/顶栏/Tab 条被纯色盖住；65+ 硬 `Divider()` | 0 处 `scrollEdgeEffect`；Mac 禁用原生 `NSTableView` 选区活力感 |
| 触感反馈（Haptics） | 1 处（录音） | 3 处（资源导航、录音、未预热 Bell） | 0 处 | 复制、审批、发送、切页、边界碰触与拖拽落位无因果触感 |
| 系统视觉舒适度适配 | `ReduceMotion` 4 / `ReduceTransparency` 0 / `IncreasedContrast` 0 | `ReduceMotion` 1 / `ReduceTransparency` 1 / `IncreasedContrast` 0 | `ReduceMotion` 0 / `ReduceTransparency` 0 / `IncreasedContrast` 0 | 0 处高对比度；`WorkingSpinner` 与 `ScannerBar` 忽略减动效 |
| 排版与触控热区 | 13 处固定字号；0 处字距；Files/Browser/Simulator 图标无 44 pt 热区 | 9 处固定字号；键盘条 32 pt、语音 30 pt、Host 按钮 32 pt | 19 处固定字号；Tab 内微按钮 14×14 pt | Dynamic Type 易裁切；iOS 触屏误触风险高 |

### 1.3 审计发现的 9 项既有 P0 UI 缺陷

| 编号 | 现象与影响 | 代码定位 | 修复要求 |
| --- | --- | --- | --- |
| D1 | 错误空态页图标缺失（误传 SF Symbol `rawValue` 给 `image:` 而非 `symbol:`） | `CtrlxPackage/Sources/CtrlxFeature/ContentView.swift:35,56`、`CtrlxPackage/Sources/CtrlxCommon/UI/Workflows/AgentWorkflowsView.swift:225` | 改为 `symbol:` 初始化 |
| D2 | macOS 15 下 `.html` 文件预览空白（`#available(macOS 26, *)` 缺少 `else`） | `CtrlxPackage/Sources/CtrlxServerFeature/Views/FileBrowserView.swift:2096` | 补齐 macOS 15 回退渲染分支 |
| D3 | 隐藏的 Tab 关闭按钮与分屏按钮在 `opacity(0)` 时仍可响应点击并暴露给 AX | `CtrlxPackage/Sources/CtrlxServerFeature/Views/MainViewComponents/TabStripStyle.swift:74`、`CtrlxPackage/Sources/CtrlxServerFeature/Views/WindowPaneLayoutView.swift:234`、`CtrlxPackage/Sources/CtrlxServerFeature/Views/RemoteWindowPaneLayoutView.swift:229` | 补充 `.allowsHitTesting(isVisible)` 与 `.accessibilityHidden(!isVisible)` |
| D4 | 分屏分隔条悬停消失时泄漏 `NSCursor.resizeLeftRight`，而分屏按钮无条件 `NSCursor.pop()` 破坏光标栈 | `CtrlxPackage/Sources/CtrlxServerFeature/Views/MainViewComponents/SplitDetailContent.swift:49-55`、`CtrlxPackage/Sources/CtrlxServerFeature/Views/PaneSplitButtons.swift:46-51` | 改为状态配对或 SwiftUI `.pointerStyle` |
| D5 | 浅色终端主题下多 Pane 分屏线完全不可见（硬编码 `Color.white.opacity(0.3)`） | `CtrlxPackage/Sources/CtrlxServerFeature/Views/WindowPaneLayoutView.swift:266`、`CtrlxPackage/Sources/CtrlxServerFeature/Views/RemoteWindowPaneLayoutView.swift:245`、`CtrlxPackage/Sources/CtrlxFeature/Views/WindowLayoutView.swift:2636` | 改为主题感知语义边框色并适配高对比度 |
| D6 | Mac 额度 Popover 禁用动画且锚定到整个额度条；底部状态栏 Popover 倒置使用 `arrowEdge: .bottom` | `CtrlxPackage/Sources/CtrlxServerFeature/Views/DashboardQuotaPopover.swift:50,92`、`CtrlxPackage/Sources/CtrlxServerFeature/Views/TerminalQuickActionButtons.swift:57,91`、`CtrlxPackage/Sources/CtrlxServerFeature/Views/AgentModelStatusBar.swift:224` | 启用动画、精确锚定当前触发环、底部栏统一 `arrowEdge: .top` |
| D7 | `renameSyncNotice` 的 `.transition(...)` 永不播放（所有状态变更均未包在动画中） | `CtrlxPackage/Sources/CtrlxServerFeature/Views/MainView.swift:1244`、`CtrlxPackage/Sources/CtrlxFeature/Views/WindowLayoutView.swift:647` | 通过共享动效包装状态切换 |
| D8 | iOS 6 个弹窗遗漏 `.preferredColorScheme`，用户自定义外观模式在这些弹窗失效 | `CtrlxPackage/Sources/CtrlxFeature/ContentView.swift:509-534`、`CtrlxPackage/Sources/CtrlxFeature/Views/WindowLayoutView.swift:1000-1048`、`CtrlxPackage/Sources/CtrlxFeature/Views/RoomListView.swift:308` | 统一传播 `settings.appearanceMode.colorScheme` |
| D9 | Mac Orbie 使用 `.windowStyle(.hiddenTitleBar)`，左上角控件未避让交通灯按钮 | `CtrlxPackage/Sources/CtrlxServerFeature/Views/MacOrbiePanelView.swift:456-487`、`CtrlxPackage/Sources/CtrlxServerFeature/Views/OrbieChatSidebar.swift:31-133` | 补充交通灯标题栏安全区避让 |

---

## 2. 已确认的关键产品与技术决策

用户于 2026-12-27 明确确认“全按推荐”：

| 决策项 | 确认结论 |
| --- | --- |
| **D1 · 材质与 Liquid Glass 策略** | **方案 A**：双端采用 macOS 26 / iOS 26 渐进式原生 Liquid Glass（`.glassEffect`）与滚动边缘渐隐（`.scrollEdgeEffectStyle`），macOS 15 / iOS 18 自动降级为原生 `Material`；Mac 终端画布保持纯色终端主题，外围侧栏/顶栏/Tab 条/浮层恢复原生半透明活力感与活跃态区分，自动适配 Reduce Transparency 与 Increased Contrast。 |
| **D2 · 改造覆盖范围** | **方案 A**：Stage 1 → Stage 4 全量覆盖（共享设计基座与 P0 修复、iOS 工作区与手势/触感、Mac 工作台与浮层、全部共享高频页面）。 |
| **D3 · 4 项 Apple HIG 交互修正** | **方案 A（全部修正）**：① iOS 房间列表滑动对调为标准惯例（左滑 Pin / 右滑红色 Close）；② iOS 导航栏标题取消双击重命名以消除每次单击打开 Tabs 的 ~300 ms 延迟（重命名保留在 `…` 菜单与长按菜单）；③ iOS 自定义快捷键按钮取消长按 0.7 s 无确认删除，改为 `.contextMenu`（编辑/删除）；④ Mac 顶栏控件精简分组并消除顶栏与 Tab 条重复的 `+`/`×` 及多处冗余 Workflows 入口。 |
| **D4 · 验证与验收边界** | **方案 A（仓库默认规则）**：受影响测试目标单元测试 + 品牌/技术边界 & SwiftFormat & `git diff --check` + Mac Debug 编译 + iOS 设备 SDK 编译；不运行 iOS Simulator，不提交、合并、推送、安装、发布或部署。 |

---

## 3. 保留契约与明确排除范围

### 3.1 必须完整保留的既有产品契约
- **多 Host Rooms 活跃分层**（[multi-host-rooms-redesign.md](multi-host-rooms-redesign.md)）：不新增顶部横向 Host 筛选胶囊；保留 `Pinned` / `Active` 固定空间序不跳动、`Recent`（≤5 条、30 分钟窗口）可折叠、`Hosts` 折叠目录、`@ctrlx-pinned` 与 `lastUserInteractionAt` 协议语义及 Orbie 置底/待处理浮出规则。
- **Orbie 与 Agent Chat**（[CHAT_REDESIGN.md](v3.1.0/orbie/CHAT_REDESIGN.md)、[terminal-quick-actions.md](terminal-quick-actions.md)）：保留 Dots 视觉语境（暖铜用户气泡、中性回复、Agent Chat 880 pt 阅读列、持久 `WKWebView` 与滚动锚定、等待状态行呼吸点/减动效静止/44 pt 停止按钮）、Mac 统一 640×680 浮窗及 Terminal ↔ Chat 切换保留草稿与滚动位置。
- **Dashboard 业务口径**（[dashboard-design.md](dashboard-design.md)）：严格维持 Accounts（跨 Host 共享去重不相加）、Hosts（单机资源）、Observed Usage（Host 本地日期不推算账单）三实体隔离与稳定列表顺序，不制造假 `100%` 剩余量，不新增首页全局 Host 筛选器。
- **跨端终端与输入守则**（[swiftterm-ios-scrolling.md](swiftterm-ios-scrolling.md)、[terminal-quick-actions.md](terminal-quick-actions.md)）：iOS 浮层不抢占终端 First Responder 或收起键盘；不破坏系统左边缘返回（含 iOS 26 内容区交互式返回协调）与终端宽内容横滚优先。

### 3.2 本轮明确排除项
1. **不修改 Wire 协议、Relay 服务端或 E2EE 加密**：纯客户端展现与交互升级，保持新旧 Host/Viewer 100% 协议兼容，不新增网络请求或轮询频率。
2. **不改写业务架构与并发范式**：严守 SwiftUI MV 模式（无 ViewModel）、`@Observable`、`@DependencyClient`、`@MainActor` / actor（禁止 GCD）与 `Symbols` 枚举规范；不拆分 `MainView.swift` 中与本次 UI 改动无关的业务逻辑。
3. **不抬高最低系统版本、不增第三方 UI 依赖**：保持 `.macOS(.v15)` / `.iOS(.v18)`，不引入额外 SPM UI 包或自定义字体文件，不修改 SwiftTerm fork 版本，不重写 CEF / Simulator 底层渲染管线。
4. **不执行版本控制与发布动作**：不 commit、merge、push、install、publish 或 deploy，不替换本地运行中的 CtrlX App，不触碰真实线上会话与账号。

---

## 4. 四阶段详细工程设计

### Stage 1：共享设计基座、流体物理内核与 P0 修复（`CtrlxCommon` + 双端缺陷点）

在 `CtrlxPackage/Sources/CtrlxCommon/UI/DesignSystem/` 建立统一、轻量、Swift 6 `Sendable` 的原语层：

1. **色彩与语义表面（`CtrlxColors.swift`）**
   - 将 4 处漂移的暖铜色收敛为单一真源（同步 `Ctrlx/Assets.xcassets/AccentColor.colorset`、`CtrlxServer/Assets.xcassets/AccentColor.colorset`、`OrbieChatStyle.accent` 与 `CtrlxCommon/Resources/OrbieChat/chat.css`），为浅色、深色与高对比度（`colorSchemeContrast == .increased`）分别保证 ≥ 4.5:1 对比度。
   - 定义语义填充与边框 token（`surfacePrimary`、`surfaceElevated`、`surfaceTint`、`hairlineBorder`、`highContrastBorder`、`paneSplitBorder(for:)`）及统一三段额度色阶（`>20%` 绿、`10–20%` 橙、`≤10%` 红），淘汰散落的 `Color.gray.opacity(0.1)` 与 `Color.white.opacity(0.3)`。

2. **弹簧动效预设与流体物理数学库（`CtrlxMotion.swift`、`FluidPhysics.swift`）**
   - 预设弹簧严格对应 `apple-design` §4：
     - `CtrlxMotion.standard`：`.spring(response: 0.32, dampingFraction: 1.0)`（常规展开、切态、浮层，零多余回弹）；
     - `CtrlxMotion.snappy`：`.spring(response: 0.24, dampingFraction: 1.0)`（微交互、列表折叠、状态切换）；
     - `CtrlxMotion.momentum`：`.spring(response: 0.34, dampingFraction: 0.82)`（仅用于带惯性的手势释放/抽屉落位）；
     - `CtrlxMotion.reduced`：`.easeOut(duration: 0.16)`（Reduce Motion 统一降级，禁用位移/缩放弹性）。
   - 提供纯函数 `FluidPhysics`（全覆盖单元测试）：
     - `project(velocity:decelerationRate:)`：`velocity / 1000 * d / (1 - d)`（默认 `d = 0.998`，快切场景 `0.99`）；
     - `rubberband(overshoot:dimension:constant:)`：`(overshoot * dimension * c) / (dimension + c * abs(overshoot))`（`c = 0.55`）；
     - `relativeVelocity(gestureVelocity:remainingDistance:)`：归一化初始弹簧速度并防除零与过冲限幅；
     - `shouldCommitTransition(offset:velocity:dimension:commitRatio:)`：按投射落点决策切换或回弹。

3. **材质纵深与滚动边缘（`CtrlxSurfaceMaterial.swift`）**
   - 语义表面枚举：`.chromeBar`、`.floatingPanel`、`.popoverCard`、`.toastBanner`。
   - 4 档连续圆角（`RoundedRectangle(cornerRadius: ..., style: .continuous)`）：`xs = 6`、`sm = 10`、`md = 14`、`lg = 22`、`sheet = 26` + `capsule`。
   - 自动响应三项系统环境信号：
     - `accessibilityReduceTransparency == true` → 实底语义背景 + 清晰描边（移除模糊与 Glass）；
     - `#available(macOS 26, iOS 26, *)` 且未开启减透明 → 浮层/控件容器采用 `.glassEffect`（遵循 `GlassEffectContainer` 成组原则，不叠双层浅玻璃）；
     - macOS 15 / iOS 18 → 分层原生 `Material`（`.bar` / `.thinMaterial` / `.regularMaterial`）+ 顶沿微光描边；
     - `colorSchemeContrast == .increased` → 增强描边不透明度与文字对比度。
   - 封装 `.ctrlxScrollEdgeEffect()`：OS 26+ 使用 `.scrollEdgeEffectStyle(.soft, for: ...)` 替代滚动区相邻的生硬 `Divider()`。

4. **即时按压反馈与跨端热区按钮样式（`CtrlxButtonStyles.swift`）**
   - `CtrlxPressableButtonStyle`：响应 `configuration.isPressed` 在 pointer-down 当帧给出微缩放（`0.97`）或背景高光（Reduce Motion 下改为纯透明度/背景反馈，无缩放），替换核心自定义控件的 `.buttonStyle(.plain)`。
   - `CtrlxToolbarIconButtonStyle`：iOS 自动保证 `minWidth: 44, minHeight: 44` 触控热区；macOS 采用 `28×28` 紧凑热区并自带柔和悬停底色。
   - `CtrlxPillButtonStyle`：专用于键盘条与快捷操作胶囊，按下即刻反馈。

5. **排版规范与 P0 缺陷清零（`CtrlxTypography.swift` + 缺陷修复）**
   - 为指标大字号封装负字距（`tracking`）与 `.monospacedDigit()`，将关键固定尺寸徽章/图标切换为 `@ScaledMetric` 与语义文本样式。
   - 一次性修复第 1.3 节全部 **D1–D9** 缺陷，并为 `WorkingSpinner`（`RoomStatusIndicator.swift:136`）、`TerminalProgressBar` / `ScannerBar`（`TerminalProgressBar.swift:43,66`）、`UsageOverviewViews`、`PhotoLibraryPicker`、`RoomNotesView` 关闭动画、`RoomListView`、`VoiceInputButton`、`StopResponseView`、`ExitPlanModeResponseView` 补全 `accessibilityReduceMotion` 门控。

---

### Stage 2：iOS 流畅手势物理、触感与终端工作区交互（`CtrlxFeature`）

1. **5 处自定义滑页手势升级为 1:1 流体交互**
   - 覆盖 `TerminalWindowSwipeGesture`、`AgentChatWindowSwipe`、`PaneLinkedTabTitleSwipe`、`TerminalBarSwipeGesture`、`ResourceTabNavigationBar`。
   - **拖动中（`.changed`）**：实时驱动水平/垂直视觉位移（带方向提示与边缘预览）；抵达首/尾 Tab 时应用 `FluidPhysics.rubberband` 阻力反馈并在首次越界触发轻触感；不干扰终端 PTY 尺寸计算（仅变换容器视觉层 `offset`）。
   - **抬手时（`.ended`）**：读取 `UIPanGestureRecognizer.velocity(in:)` 经 `FluidPhysics.project` 计算投射落点决定切页或回弹，将残余速度交给 `CtrlxMotion.momentum` 弹簧完成平滑落位；飞行期间随时可再次抓取打断。
   - **守门保留**：保持 leading `>32 pt` 避让系统右滑返回、保持 `#available(iOS 26.0, *)` 对 `interactiveContentPopGestureRecognizer` 的协调、保持终端宽内容横滚优先。
   - **鼠标模式滚轮惯性**：将 `InteractiveTerminalView.swift:950` 的 `TerminalMouseScrollAnimator` 惯性减速从 `isCodexFullscreenScroll` 放开至所有启用鼠标滚轮上报的 TUI，保持 `touchesBegan` 瞬时打断。

2. **消除输入与点击延迟 + D3 HIG 修正**
   - 移除 `WindowLayoutView.swift:1556` 导航栏标题上的 `TapGesture(count: 2).exclusively(before: TapGesture())`，消除每次单击打开 Tabs 的 ~300 ms 判定等待；重命名保留在 `WindowActionsMenu`（`…`）及标题长按菜单中。
   - 移除 `PairingView.swift:193-196` 人为 `500 ms` 聚焦延时，改在视图就绪后直接聚焦。
   - `RoomSwipeActionsModifier.swift:48-100` 对调为标准 iOS 方向：`.leading` 放 Pin/Unpin，`.trailing` 放红色破坏性 Close。
   - `TerminalCustomButtonControls.swift:26-29,57-64` 移除无确认的 0.7 s 长按静默删除，改为标准 `.contextMenu`（编辑 / 删除，带破坏性角色，与 `TerminalQuickPhraseButton` 行为统一）。

3. **触控热区、工具栏减噪与单手可达性**
   - `WindowLayoutView.swift:1695-1840`：消除 `ViewThatFits` 包裹横向 `ScrollView` 的双重横向滚动；精简顶栏冗余图标（移除与 `…` 菜单重复且易误触的顶栏破坏性 `Close Tab ×` 等低频按钮，将顶栏收窄为高信噪比核心入口），并去掉固定 `.frame(height: 44)` 防 Dynamic Type 裁切。
   - `TerminalKeyboardBar.swift`：所有胶囊接入 `CtrlxPillButtonStyle` 按压即反馈；优化触摸热区与 `@ScaledMetric` 高度；在横向滚动条右侧加柔和边缘渐隐提示可继续滑动。
   - 补齐 `VoiceInputButton`（≥44 pt 触摸容器）、`HostDisclosureRow`（`RoomListView.swift:1286-1305`）、`WindowTabsPanel` 新建按钮、`AskUserQuestionResponseView` 上下题切换钮、`IOSPendingAttentionView` 关闭钮的 44×44 pt 触控热区。

4. **因果一致的触感体系（`sensoryFeedback`）**
   - 切 Tab 落位（`.selection`）、边界橡皮筋触底（`.impact(weight: .light)`）、权限/计划批准与拒绝（`.success` / `.warning`）、`Send` 发送与快捷键提交（`.impact(weight: .light)`）、Pin/Unpin（`.selection`）、复制成功（`.success` + 轻量 `Copied` 反馈条）、配对结果（`.success` / `.error`）；复用已 `.prepare()` 且带最小间隔节流的终端 Bell 触感生成器。

5. **Sheet、浮层与卡片一致性**
   - `WindowTabsPanel.swift` 改用原生 `NavigationStack` + `.toolbar` 顶栏；Tab 组展开/折叠接入 `CtrlxMotion.snappy`；修正 `IOSTabDropTarget.swift:61` 为 `.move` / `.forbidden`（去掉误导性绿色 `+`）。
   - `TerminalQuickActionOverlay.swift` 升级为 `CtrlxMotion.standard` 弹簧进出场 + 下拉手势可关闭 + 适度深色终端压暗层（在浅/深终端上均清晰分离）。
   - `ResponseViews/`（5 个视图）用语义表面填充替换 `Color.gray.opacity(0.1)`，建立主/次/破坏性 CTA 对比与步骤切换动画；`IOSOrbieOrbitersView` 消除双 `Form` 嵌套；补齐全部 6 处缺失的 `.preferredColorScheme`。

---

### Stage 3：macOS 材质纵深、工作台精简与原生交互打磨（`CtrlxServerFeature`）

1. **材质纵深与原生活力感恢复（D1-A）**
   - 终端画布继续忠实呈现用户所选 `TerminalTheme` 纯色背景，保障代码与 ANSI 配色对比度。
   - 外围结构区（侧边栏、窗口工具栏、Tab 条、状态栏）移除生硬全不透明色块覆盖，在 macOS 26 渐进启用原生 Liquid Glass 与 `.scrollEdgeEffectStyle`，macOS 15 使用分层原生 `Material` / 窗口背景活力感；移除 `SidebarSelectionBackground.swift:46-57` 对原生 `NSTableView` 选区与活跃/非活跃态的暴力屏蔽，保留清晰的前后台窗口层级感（所有效果自动服从 Reduce Transparency 与 Increased Contrast）。

2. **顶栏去重、横幅收敛与设置分层（D3 ④）**
   - `MainView.swift:3687-3773` 与 `WorkbenchTabToolbar.swift`：按功能语义（全局导航 / 状态与额度 / 当前页签动作）分组整理，移除顶栏与 Tab 条重复叠加的 `+` 与破坏性 `×` 按钮（保留 Tab 条 `+` 含统一新建菜单包含 `New Note`，保留 Tab 行内关闭及菜单/快捷键 `⌘W`），消除冗余重复的 Workflows 入口，释放顶栏横向空间（告别 `windowWidth - 800` 空间估算）。
   - `MainView.swift:984-992`：多条顶部通知横幅收敛为优先级队列（同一时刻仅突出最高优先级 1 条，其余以轻量计数/折叠入口提示），避免把主工作区挤扁。
   - `SettingsView.swift:89-93`：将 16 个平铺设置页按 4 个语义分组（General / Workspace、Agents & AI、Connectivity & Sync、System & About）呈现于侧栏。
   - 术语统一：清理残留的 `"Sessions"`、`"New Session"`、`"Select a Window"` / `"mirror"` 文案，与已落地的 `Room` / `Tab` 术语保持一致。

3. **Tab 条、分屏与拖拽物理感**
   - `WindowTabBar` / `RemoteWindowTabBar` / `TabStripStyle`：所有页签及内部动作钮接入悬停底色、pointer-down 反馈与统一 `16×16` 图标比例；统一本地与远端文件 Tab 关闭按钮的 hover/selected 显隐规则；选中指示条支持流畅过渡；将 `TabReturnToMainButton` 的易误解 `−` 图标替换为语义明确的归位符号（如 `arrow.down.right.and.arrow.up.left` 或 `rectangle.portrait.and.arrow.right`，注册于 `Symbols.swift`）。
   - `WorkbenchTabSwipe.swift`：双指横向滑动过程中实时提供轻量方向指示与边界阻力反馈，提交或触底时触发 `NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)`。
   - `WindowTabDragSource.swift` 与 `RoomReorderableRows.swift`：将 `animatesToStartingPositionsOnCancelOrFail` 改为 `true`，拖拽预览改为主题感知圆角卡片阴影；侧栏行重排接入临界阻尼弹簧过渡。
   - `SplitDetailContent.swift`：分隔条增加悬停/拖拽高亮指示条、双击 50/50 弹簧复位、接近中点轻量触感吸附与边界柔和反馈。

4. **浮层面板统一、空间锚定与弹窗规范**
   - 统一 4 类浮层控制器（`OrbiePanelController`、`WorkflowDetailPanelController`、`AgentNotesPanelController`、`ArchivedAgentsPanelController`）的圆角、材质背景、纵深阴影与淡入微缩放进出场动画（遵循 Reduce Motion / Reduce Transparency）。
   - `MacVoiceInputPress.swift`：按下当帧立即给予按钮高亮反馈，不再静默吞掉 350 ms 内的鼠标按下事件。
   - `RoomSwitcherView.swift`（`Cmd+K`）：升级为 Spotlight 风格悬浮命令面板，补齐鼠标悬停高亮、键盘上下切换平滑跟随与清晰结果层级。
   - `PromptEditorOverlay.swift`：加入柔和背景压暗层、进出场过渡与 `CtrlxMotion.standard` 弹簧自增长。
   - 弹窗规范收敛：移除 `CtrlxServerApp.swift` / `CheckForUpdatesView.swift` 的阻塞式 `NSAlert().runModal()`，消除 `SheetFocusFix.swift` 的 `DispatchQueue.main.async`，统一到原生 SwiftUI `.alert` / `.confirmationDialog`；恢复工作区期间给出清晰遮罩与进度状态。

---

### Stage 4：共享高频页面体验升级（`CtrlxCommon/UI` & `CtrlxCommon/Views`）

1. **Chat（`ChatConversationView`、`OrbieChatShell`、`OrbieChatStyle`、`AgentChatInputTools`、`AgentChatPane`、`AgentChatFormView`、`ChatModelPicker`、`chat.css`）**
   - 统一 `OrbieChatStyle` 与 `ChatConversationView` 的单一胶囊输入栏表面与暖铜品牌色，按平台区分紧凑度（Mac 紧凑工具高度，iOS 保持 44 pt 触控热区）。
   - 消除 `AgentChatInputTools.swift:287-327` 聚焦编辑框时附件/麦克风按钮的突兀跳行瞬移，改为平滑可预期布局过渡；附件删除钮在 iOS 保证 44 pt 扩展点击区。
   - Mac 端将 `ChatModelPicker`（`ChatConversationView.swift:542`）与 `ResourceAgentMenu`（`ResourceAgentMenu.swift:71`）改为锚定到触发按钮的 `.popover`（空间一致，不阻塞全屏工作台），并统一 effort 首字母大写格式。
   - `AgentChatFormView.swift` 建立明确的主操作（`.borderedProminent`）与破坏性操作（`.destructive`）层级；`AgentChatPane` 切换 Terminal ↔ Chat 加轻量淡入淡出过渡（遵循 Reduce Motion）。
   - `CtrlxCommon/Resources/OrbieChat/chat.css`：对齐统一暖铜变量、支持 Dynamic Type（`-apple-system-body`）、补齐 `@media (prefers-reduced-transparency: reduce)` 与 `@media (prefers-contrast: more)` 及菜单平滑显现。

2. **Dashboard（`DashboardView`、`UsageOverviewViews`、`DashboardQuotaRecoveryBanner`）**
   - 严格保持 3 实体分离、跨 Host 去重与稳定排序契约。
   - Mac 端在宽窗口下呈现自适应多列总览卡片网格（Accounts / Hosts / Observed Usage），iOS 保持紧凑清晰列表；大数字采用等宽表格式排版，进度条对齐 `>20%` / `10–20%` / `≤10%` 三色语义，使用 `TimelineView` 自动刷新相对时间，并将低额度提醒开关移至底部/设置区域不再打断 Accounts → Hosts 视觉流。
   - `DashboardQuotaRecoveryBanner` 接入统一材质与平滑进出场动画，iOS 端 `Mark as Read` 按钮升级为明确胶囊样式且热区 ≥ 44 pt。

3. **Files、Browser 与 Simulator（`WorkspaceFileBrowserView`、`RemoteBrowserView`、`RemoteSimulatorView`、`BrowserBookmarksButton`、`BrowserDownloadsButton`、`TerminalArtifactPreviewSheet`）**
   - `WorkspaceFileBrowserView`：合并冗余双行顶部输入框省出内容视野；Mac 文件树补齐当前预览文件选中态高亮与目录展开弹簧；iOS 补齐目录 → 预览平滑推进与右滑返回手势；清理 `795-800` 行的 100 ms 魔法 sleep 滚动恢复。
   - `RemoteBrowserView` & `RemoteSimulatorView`：全部工具按钮接入 `CtrlxToolbarIconButtonStyle`（iOS 44 pt / Mac 28 pt），iOS 窄屏自动将低频动作收进溢出 `Menu` 防止 10 图标挤压裁切；`RemoteControlButton` 升级为带清晰状态文案/胶囊样式的 `Controlling` / `View Only` 指示，不再依赖 iOS 不可见的 `.help()`。
   - `BrowserBookmarksButton`、`BrowserDownloadsButton`、`TerminalArtifactPreviewSheet` 统一原生 `NavigationStack` 顶栏与语义背景（移除 `Color(white: 0.118)` 与 25 ms 窗口轮询改尺寸 hack）。

4. **Workflows、Fork、New Agent 与 Room Notes**
   - `AgentWorkflowsView`：移除手绘 `.listRowBackground` 选区涂色以恢复原生列表活力感；内联 `TextField` 替换为原生 `.searchable`；列表行操作按钮在 iOS 保障 44 pt 热区。
   - `AgentWorkflowEditor` / `Diagram` / `Approval`：披露箭头折叠接入 `CtrlxMotion.snappy`；删除步骤钮补齐 iOS 44 pt 热区；流程图节点接入按压反馈与动态字号自适应高度；审批页隐藏原始 UUID 到详情区，突出主操作按钮并展示实时倒计时。
   - `NewAgentTabPanel` / `AgentForkPanel`：统一原生 `NavigationStack` 顶栏与贴底操作栏，Mac 端去掉写死的 `height: 420`，勾选行补齐按压反馈与 iOS 44 pt 高度。
   - `RoomNotesView` & `RoomNotesCollectionView`：复用统一色板/圆角/材质原语，Mac 编辑器工具栏改用紧凑桌面尺寸（不再硬编码 44×44），关闭动效补齐 Reduce Motion 门控。

---

## 5. 量化验收标准与验证计划

### 5.1 验收门禁

1. **设计基座与缺陷清零**：
   - 暖铜品牌主色在 Assets、SwiftUI Token 与 `chat.css` 完全收敛为单一定义；
   - 全部 9 项 P0 缺陷（D1–D9）修复并有回归验证。
2. **流畅交互与物理连续性**：
   - `FluidPhysics` 具备完整单元测试覆盖（速度投射、橡皮筋阻力、边界截断、相对速度交接、快划与反转决策）；
   - 双端 6 处切页手势支持 1:1 实时反馈、边界阻力、速度投射及可打断弹簧落位，且不回归系统返回与终端横滚优先；
   - 所有改动内常规过渡使用临界阻尼弹簧，手势释放使用轻度欠阻尼弹簧，无新增机械固定缓动替代物理手势；
   - 核心自定义按钮按下即响应（pointer-down 反馈），iOS 因果触感齐备且克制。
3. **材质纵深与无障碍全覆盖**：
   - 所有新增与改造材质/边框自动适配 `accessibilityReduceTransparency` 与 `colorSchemeContrast == .increased`；
   - 所有循环与位移动效（含 `WorkingSpinner`、`ScannerBar`、浮层进出场）响应 `accessibilityReduceMotion`；
   - 改造覆盖的 iOS 交互控件热区 ≥ 44×44 pt，在标准与大号 Dynamic Type 下无硬裁切。
4. **工程质量与双端编译（遵循 D4-A）**：
   - 受影响单元测试全通过：
     - `./scripts/unit-tests.sh --target CtrlxCommonTests`
     - `./scripts/unit-tests.sh --target CtrlxFeatureTests`
     - `./scripts/unit-tests.sh --target CtrlxServerFeatureTests`（按风险范围执行相关 UI / 交互回归套件）
   - 仓库边界与风格检查全通过：
     - `bash scripts/check-ctrlx-brand-boundary.sh`
     - `bash scripts/check-ctrlx-technical-boundary.sh`
     - `swiftformat --lint <changed-files>`
     - `git diff --check`
   - 双端编译通过（遵循仓库默认规则，不运行 iOS Simulator，不安装覆盖本地 App）：
     - Mac 端：按顺序准备原生 helper 后编译 `Ctrlx.xcworkspace` 的 `CtrlxServer`（Debug）；
     - iOS 端：编译 `Ctrlx.xcworkspace` 的 `Ctrlx`（`generic/platform=iOS`，设备 SDK Debug）。
   - 未验证边界显式记录：iOS 真机触感与实机流畅度、物理多屏与 macOS 15 / 26 跨版本真实渲染验收留待用户安装体验后确认。

---

## 7. 实施与验收记录（2026-12-27）

### 7.1 四阶段实施与四轮评审修复（F01–F13）摘要
- **阶段一（共享设计系统 + P0 缺陷 D1–D9）**：新增 `CtrlxPackage/Sources/CtrlxCommon/UI/DesignSystem/`（`CtrlxColors`、`FluidPhysics`、`CtrlxMotion`、`CtrlxSurfaceMaterial`、`CtrlxButtonStyles`、`CtrlxTypography`）；统一 WCAG AA ≥ 4.5:1 暖铜色系并同步双端 `AccentColor.colorset`、`OrbieChatStyle`、`chat.css` 与 `TerminalThemePalette`（移除 `codexLight` 蓝色工作区覆盖，保留终端 ANSI 配色，F10）；静态修复全部 9 项 P0 缺陷（D1–D9，含 Mac/iOS 重命名提示条减动效降级）。
- **阶段二（iOS 流体交互、全 TUI 滚轮惯性、多窗口安全与热区/触感）**：
  - 补齐 `WindowActionsMenu`（`…`）与标题长按 `Rename Tab…` 后移除双击等待；自定义快捷按钮改用 `.contextMenu`，并在 `TerminalCustomButtonStore` 增设跨窗口同步、写前重读、编辑前快照比对冲突拦截（`ValidationError.buttonModifiedExternally`，保留草稿拒绝覆盖）与发送前校验，彻底关闭 iPad 多窗口覆盖与旧命令误发（F01）。
  - 全 TUI 鼠标滚动惯性将所属场景/窗口活跃态（`scenePhase == .active && isActive` 与 `windowScene?.activationState == .foregroundActive`）同时接入 `InteractiveTerminalView`、`TerminalMouseScrollAnimator.tick` 及 `KeystrokeDebouncer.shouldSendMomentumScroll`，场景失活时同步停止动画器并清队列，保障多窗口 iPad 场景失活后不因全局应用活跃而继续入队/发送滚轮，同时保留键盘与粘贴 FIFO 顺序；补齐纯出队门控独立回归用例（不调用键盘/粘贴/显式取消，仅切换 `shouldSendMomentumScroll` 后推进时钟验证静默丢弃）（F02）。
  - 修正 `FluidPhysics.previewOffset` 为目标区间内 1:1 跟手、越界即时橡皮筋，并在 `CtrlxMotion.momentumAnimation` 接入 `FluidPhysics.relativeVelocity` 实现释放速度交接；iOS 顶层切页、资源导航栏（`ResourceTabNavigationBar`）与关联标题（`PaneLinkedTabTitleSwipe`）统一复用无副作用方向目标判定并接入速度交接；终端底栏移除双重阻尼（F03）。
  - 快捷操作浮层新增 `TerminalQuickActionDismissPolicy` 锁定纵向手势轴并拒绝编辑态及横向拖动误关闭（F08）。
  - 房间滑动保持 `.leading` 整滑置顶、`.trailing` 非整滑红色关闭 + 更多 + 重命名；键盘条全部控件、`AskUserQuestionResponseView`、`WorkspaceFileBrowserView`（文件树行 44 pt、预览返回与操作菜单）、`RemoteBrowserView`（音频/扩展/复制/粘贴/键盘）、`ResourceAgentMenu` 与 `BrowserDownloadsButton` 均补齐 iOS 44×44 pt 命中热区；iOS 紧凑宽度下 Files 顶栏自动将 Home/Refresh 收纳进 Options 菜单并为路径输入框保障最小可读宽度（仅限定 iOS，不撑宽 macOS 窄分屏栏），RemoteBrowser 紧凑栏同步收纳 Annotate 到溢出菜单并对控制按钮启用优先级与最小缩放因子；`chat.css` 在根元素 `html` 声明 `font: -apple-system-body` 并移除覆盖 `body` 的固定 `font-size`，使 `rem` 与正文完整响应 Dynamic Type（F07）；房间置顶、配对与权限响应触感均绑定实际确认结果（F11）。
- **阶段三（macOS 材质纵深、工作台精简与非阻塞交互）**：
  - 保留 `highlightSelectedSidebarSession` 偏好与跨房间拖放标记；拆窗拖拽动态控制取消回弹；Mac 触控板 `WorkbenchTabSwipeGesture` 抽离单一事实来源 `projectedDirection`，`WorkbenchTabSwipeView` 与 `MainView` 共用同一目标存在性与速度投射就绪态，阈值触感按方向锁存（单次划动同方向至多一次、无目标不触发），且提交前再次校验目标存在性——无目标时既不触发 `onSwipe` 也不修改 `isRightPaneFocused`（F03）。
  - 工作台精简（F05）：主工作台默认隐藏 `WorkbenchTabToolbar` 冗余 `+`/`×`（独立窗口仍保留 `showsTabLifecycleActions: true`）；新增 `WorkspaceNotificationQueue` 按优先级队列收敛顶部 5 类通知横幅；`DashboardQuotaToolbar` 移除魔数 `800`；新增 `MacNonBlockingAlert` 替换 `CtrlxServerApp` 与 `CheckForUpdatesView` 全部 6 处阻塞 `NSAlert.runModal()`，并在浮动面板完成路径显式清空 `contentViewController` / `delegate` 彻底消除强引用环（F13）；Tab 条与状态栏接入 `.ctrlxSurface(.chromeBar)`，Orbie 侧栏动画接入 `reduceMotion`（F10）。
- **阶段四（共享高频视图与异步失败恢复）**：
  - `DashboardOverview.todayUsageSummary(in:at:)` 统一区分无快照/跨日失效（`hasAnyData == false`）、真实零用量与部分主机覆盖（F04）。
  - `ViewerRelayClientError` 拆分新增 `.transportFailed(String)`，与明确远端拒绝的 `.commandFailed(String)` 彻底分离（同步收口 `ArchivedAgentsView` 与 `TerminalArtifactPreview` 同类分支）；`AgentWorkflowEndpoint` 增设 `UncertainResponseError` 区分协议/Host 失配与缺少工作流数据回执（保留 `request(...)` 对既有调用方的 `AgentWorkflowError` 契约）；`AgentWorkflowApprovalRecovery.classifyPostSendError` 将真实 `.commandFailed` 与本地 `AgentWorkflowError` 判为 `.hostRejected`，将 `.transportFailed`/超时/断连与无效/失配回执判为 `.outcomeUncertain`；`AgentWorkflowApprovalView` 在 `outcomeUncertain` 区块内直接展示刷新错误不再遮蔽（F09）。
  - iOS `WorkspaceFileBrowserView` 顶栏收敛为单行（搜索按需展开）并补齐目录↔预览平滑过渡及左缘右滑返回手势：新增 `FileBrowserPreviewSwipePolicy`、按次手势三态状态机 `FileBrowserPreviewSwipeTracker`（`undecided` / `active` / `rejected`）与 `FileBrowserPreviewPosition.allowsLeadingEdgeSwipeBack`，一旦本次拖动因内容存在水平滚动偏移、缩放、标注或起手方向/区域不满足而被拒绝（或中途被撤销），立即锁存 `.rejected` 直至抬手或取消复位，避免同一连续横滚回到左缘时中途激活误退预览；同时接入 `@GestureState` 与切换文件/进入标注/场景失活监听确保取消后复位，下一次从左缘发起的新手势可正常返回；iOS 紧凑屏 `RemoteBrowserView` 将音频/扩展/复制/粘贴/批注收进溢出菜单；Mac 端 `ChatModelPicker` 与 `ResourceAgentMenu` 改用 `.popover`；`AgentWorkflowsView` 改用原生 `List(selection:)` 与 `.searchable`；`NewAgentTabPanel` 改为弹性尺寸；`WorkspaceFileBrowserView` 改用 `onScrollGeometryChange` 恢复滚动；`TerminalArtifactPreviewSheet` 改用一次性 `NSWindow.didUpdateNotification`（F05）。

### 7.2 自动化验证结果（当前源码树）
- **受影响单元测试（macOS `swiftbuild` 运行态）**：
  - `./scripts/unit-tests.sh` 覆盖全部 3 个受影响目标，累计执行 **28 个核心受影响与新增回归套件（197 项测试，0 失败）**：
    - Round 4 针对 F05 最终源码定向复跑 `CtrlxCommonTests`（2 套件，7 项，0 失败）：`FileBrowserPreviewSwipePolicyTests`（4 项：含连续横滚至 `x == 0` 持续拒绝 + 下一次左缘起手正常返回、先纵后横与中途撤销不二次激活、边缘/缩放/标注优先与速度投射）、`FileBrowserSplitViewTests`（3 项）。
    - Round 3 全量受影响回归（未受 Round 4 改动影响的其余 26 套件，190 项，0 失败）：`CtrlxCommonTests` 其余 10 套件（`KeystrokeDebouncerMomentumTests` 5 项 + `CtrlxDesignSystemTests`、`DashboardTodayUsageSummaryTests`、`DashboardOverviewTests`、`AgentWorkflowApprovalRecoveryTests`、`AgentWorkflowEndpointTests`、`RemoteBrowserSessionTests`、`TerminalArtifactPreviewTests`、`ViewerRelayClientLivenessTests`、`ArchivedAgentsRelayCapabilityTests` 共 86 项）、`CtrlxFeatureTests` 8 套件（55 项）、`CtrlxServerFeatureTests` 8 套件（44 项）。
  - 前置重型 UI 套件回归（`AgentWorkflowUXUpgradeUITests`、`AgentWorkflowOperatorRecoveryUITests`、`AgentChatPaneTests`、`ChatConversationBehaviorTests`、`SidebarAgentTabDropTests`、`MacMainThreadPerformanceFixesTests`、`SettingsContentLayoutTests`、`MacVoiceInputPressTests`）已在第一轮修复末尾全部通过（其中 2 项对主线程墙钟计时敏感的用例在隔离复跑下 100% 通过）。
- **Mac 原生组件与 `CtrlxServer` Debug 完整构建（F06）**：
  - 依 `AGENTS.md` 顺序完成 `bash scripts/build-device-installer.sh`、`bash scripts/build-agent-browser.sh`、`bash scripts/build-agent-simulator.sh`；
  - `python3 scripts/local_build.py run -- xcodebuild -workspace Ctrlx.xcworkspace -scheme CtrlxServer -configuration Debug -destination 'platform=macOS' -derivedDataPath .build-local/DerivedData/macOS COMPILER_INDEX_STORE_ENABLE=NO INDEX_ENABLE_DATA_STORE=NO CODE_SIGNING_ALLOWED=NO -skipMacroValidation build` 通过（`BUILD SUCCEEDED`，产出 `.build-local/DerivedData/macOS/Build/Products/Debug/CtrlX.app`）。
- **iOS 设备 SDK Debug 完整构建**：
  - `python3 scripts/local_build.py run -- xcodebuild -workspace Ctrlx.xcworkspace -scheme Ctrlx -configuration Debug -destination generic/platform=iOS -derivedDataPath .build-local/DerivedData/iOS COMPILER_INDEX_STORE_ENABLE=NO INDEX_ENABLE_DATA_STORE=NO CODE_SIGNING_ALLOWED=NO -skipMacroValidation build` 通过（`BUILD SUCCEEDED`，覆盖 `CtrlxCommon`、`CtrlxFeature`、`CtrlxNotificationExtension`、`CtrlxShareExtension`、`Ctrlx` 及 Xcode SwiftLint 构建阶段）。
- **静态质量与边界检查（F12）**：
  - 全量 137 个变更 Swift 文件 `swiftformat --lint --cache ignore`：**0/137 需格式化（退出码 0）**。
  - `cd CtrlxPackage && swiftlint lint --strict --baseline .swiftlint-baseline.json`：**2,439 个文件 0 违规、0 错误**。
  - `git diff --check`、`bash scripts/check-ctrlx-brand-boundary.sh`、`bash scripts/check-ctrlx-technical-boundary.sh`、`cmp` 双端 `AccentColor.colorset` 一致性全部通过。

### 7.3 明确区分的静态检查与未验证运行态边界
- **兼容性基线说明**：`CtrlxPackage/Package.swift` 声明支持 macOS 15+，而既有 `Config/Shared-macOS.xcconfig` 保持 Mac App 最低系统为 macOS 26.0（本轮未改动该基线）；因此 macOS 15 回退分支（如 HTML 回退）目前仅能确认源码层面编译与逻辑兼容。
- **仅静态/编译校验项**：
  - `#if os(iOS)` 测试（含 `TerminalMouseScrollRoutingTests` 新增的“应用活跃但 iPad 单场景失活”停止回调测试、`TerminalInputControlLayoutTests`）不在 macOS `unit-tests.sh` 中运行；依 `AGENTS.md` 与 D4 决议未运行 iOS Simulator，对应生产源码已通过 `generic/platform=iOS` 设备 SDK 编译校验。
  - D1–D9 中的 UI 实机渲染细节（如 macOS 15 真实系统 HTML 回退渲染、弹窗打开期间外观热切换、红绿灯与 Orbie 面板多宽度避让、分屏线明暗高对比度观感、VoiceOver 实机朗读焦点）为代码路径核查 + 编译验证，未在实机/多系统版本中手工点测。
- **未执行项（受限于范围与非安装约束）**：
  - iOS 真机触感手感、120 Hz 跟手与速度交接体感、iPad 物理双窗口实操、Dynamic Type 极端字号与辅助功能开关（减弱动态效果、降低透明度、增强对比度）的端到端视觉验收，需待用户后续安装到本地 Mac 与物理 iPhone/iPad 后确认。
