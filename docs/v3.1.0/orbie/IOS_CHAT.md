# iOS Orbie 聊天

状态：已实现，完成定向测试及两端编译，待 iPhone 实机 UI 验收。基线 `398c0f1e`，沿用现有 Host/Viewer 与 Agent 消息服务。

## 范围与实现顺序

- [x] 共享 RichChatMessage、富内容渲染与资源加载，保留 Mac 行为。
- [x] 增加版本门控的 Orbie 命令与响应、Host 路由和客户端 endpoint；所有操作绑定 Host，会话写入绑定当前 Agent，发送使用稳定消息 ID 防止重复。
- [x] Host 标题栏添加入口；iOS 原生导航、聊天与草稿，支持 Orbie/Orbiter 切换、历史、发送/停止、模型/推理设置、创建/启停/恢复 Orbie、终端入口。
- [x] 共用 Host Files 的有界读取和来源身份检查，支持图片/HTML 自动预览、repo 路径和文件预览。
- [x] 补充协议、草稿/幂等、会话/文件来源与共享渲染测试；完成 Mac 与 iOS device SDK 编译。
- [ ] iPhone 实机 UI 验收：Host 入口、键盘、旋转、重连、图片预览与 HTML 触摸交互。

## 约束

- 草稿按 Host 与会话保存在设备本地，不覆盖 Mac 上尚未发送的草稿；不自动重发超时消息。
- Host 能力未声明时提供更新提示，离线时保留草稿并禁用写入。
- iOS 不直接访问 Host 路径；复用现有加密命令通道和分块 Files 读取。聊天请求不能阻塞键盘命令队列。
- 原有 verified reply 到达时机、HTML 隔离边界与预览配额保持一致。

## 实现

- `RichChatMessage` 放在 Networking；Common 保留同名类型别名。Mac 和 iOS 共用 `RichChatConversation`、缓存资源、Markdown/SVG/Mermaid 和 HTML 隔离运行时，仅 WKWebView 容器与外部链接调用按平台适配。窄屏调整字号、间距及按钮触控区域。
- `SessionStateMessage.orbieChatVersion` 为可选能力；缺失时不发送新命令。`ManageOrbieChat` 通过既有加密命令连接进入 Host 的文件请求调度器，不占用键盘串行队列。
- Host 复用 OrbieService、OrbiterService、AgentMessageStore 和 AgentMessagePresentation。每页最多三条消息，后台构造富文本数据，按完整 CommandResponse、WebSocket 封装、ChaChaPoly 和 Base64 后的帧大小限制在 Relay 的 1 MiB 内；单条正文预览上限 512 KiB，完整编码仍超限时保留消息及 Agent 入口并显示说明。前向分页从下一条开始，按实际可容纳的消息数返回，避免缩页后跳过记录。远端分页不改变 Mac 选中的历史页。
- iOS 聊天内容区到顶后继续下拉，通过原生刷新控件加载更早一页。历史按消息 UUID 去重并接在当前内容上方，渲染器保留正在阅读的位置，包括图片延迟加载后的布局变化。没有更早消息时结束刷新；顶部导航栏原有的下拉退出交互保持不变。浏览历史期间继续轮询所选历史页，`Latest` 返回最新一页并清除累积范围。更多菜单不再提供 Original Replies、Earlier Messages 和 Model and Reasoning；模型与推理设置仍由输入区按钮打开。
- 分页读取绑定独立请求版本；发送、控制操作开始时及会话／页面被替换后，旧读取的成功结果和错误均不再回写界面。发送失败保留原浏览范围，后续轮询使用当前版本，避免首次 `Earlier` 与发送乱序完成时退回旧页。
- Orbiter 保留恢复前的聊天 ID，Host 对旧 ID 返回当前 ID 和历史映射；iOS 同步当前会话、草稿与未确认发送记录。立即恢复、延迟核验、页面关闭后重开均使用此映射，保留原消息 UUID 与发送绑定，不自动重发；Mac 继续使用现有 AgentID 与恢复流程。
- iOS 草稿按配对 Host 与角色保存，超时保留原消息 ID 和会话身份，可手动核验/重试或保留草稿放弃重试。远端发送不消费 Mac 草稿。输入上限 32 KB，网络恢复不自动发送。
- 新建/Fork Orbiter 使用共享 NewAgentTabPanel 和 Host 原有服务；可关联已存在的 Agent。回复可保存附件、复制、交给 Orbie、切换推荐 Orbiter 或打开推荐 workflow。问题/审批通过原 Agent 终端继续。
- 文件预览先请求该条消息的来源，Host 校验原生会话、当前工作区和 pane，再复用 Host Files 的分块、大小与修订检查。iOS 不把 Host 文件路径转换为本机 URL。Open in New Files Tab 在来源 session 创建独立标签。

## 验证

2026-11-28，当前工作区：

- `./scripts/unit-tests.sh -- --no-parallel --filter 'Orbie|Orbiter|RichChat|AgentMessage|AgentInteraction|AgentWorkflowEndpoint|ViewerWorkspaceInput|TerminalArtifact|RepositoryFile'`：190 项测试、24 个套件通过。覆盖新协议兼容、Host 身份变化、稳定消息 ID 重试、跨会话拒绝、设备草稿恢复、Mac 草稿保留、远端分页不改变 Mac 历史选区、文件来源核验，以及原有混合内容/HTML/SVG/Mermaid 回归。日志：`.build-local/orbie-ios-regression.log`。
- 依次准备三个 Mac 原生 helper 后，`CtrlxServer` Mac Debug 编译通过。日志：`.build-local/orbie-ios-mac-build.log`。
- `Ctrlx` Debug、`generic/platform=iOS`、`CODE_SIGNING_ALLOWED=NO` 编译通过，包含新增聊天页和 Host 标题栏入口。日志：`.build-local/orbie-ios-device-build.log`。这是 device SDK 编译，不是安装包或设备运行证明。
- SwiftFormat lint、JavaScript 语法、`git diff --check HEAD`、品牌/技术边界检查通过。
- 两端需要包含新能力的构建；旧 Host 未声明 `orbieChatVersion` 时显示更新提示，不发送新命令。

未运行 Simulator、完整 Mac E2E 或 iPhone 实机 UI 测试，未安装、提交或推送。为给 iOS 编译腾出空间，按仓库脚本预览并清理了本工作区编译缓存，保留测试日志及构建产物。

## 审查修复 round 1

- #1：复用共享 Relay 帧编码器，按实际发送方 Key ID、完整响应及加密外层计算分页预算；Host 发送前也拒绝超限帧。300/400/512 KiB 回复的双向翻页均验证无遗漏/重复，512 KiB 常规单条保留完整正文；JSON 转义导致单条超限时显示明确说明且 Host 原文不变。真实加密帧大小与预算一致，普通终端帧仍可往返解码。
- #2：持久保留 Orbiter 旧 ID，所有远端查询/写入先解析到当前记录；响应携带当前身份及历史映射。验证新建/关联 Orbiter 的立即和延迟恢复、重新加载 Host 记录、重新打开设备草稿、原发送绑定保留、旧/新 ID 幂等发送和 Mac 草稿/历史选区保留。
- #3：预览回调保留完整 TerminalFileLinkRequest，使用点击目标解析目的地；遵循预览偏好或创建 Files 标签。回归覆盖相对 Markdown、图片、普通文件、两个 Files 菜单动作及跨 Host/pane 拒绝。

`./scripts/unit-tests.sh -- --no-parallel --filter 'Orbie|Orbiter|RichChat|AgentMessage|AgentInteraction|AgentRoleRecovery|AgentWorkflowEndpoint|ViewerWorkspaceInput|TerminalArtifact|RepositoryFile|RelayPayloadLimits'`：203 项测试、26 个套件通过。日志：`.build-local/orbie-ios-repair-tests.log`。

修复版 Mac Host（CtrlxServer Debug）与 iOS device SDK（Ctrlx Debug、generic/platform=iOS）均编译通过，CODE_SIGNING_ALLOWED=NO。日志分别为 `.build-local/orbie-ios-repair-mac-build.log` 和 `.build-local/orbie-ios-repair-device-build.log`。SwiftFormat lint、JS 语法、diff 和品牌/技术边界检查通过。未安装 App、提交或推送，未进行 iPhone 实机 UI 验收。

## HTML 工作区资源补充（2026-11-29）

聊天内的 HTML 文件预览现共用本地 CSS、经典 JavaScript 和图片的相对资源加载。每项依赖继续按原消息的 Host／Agent 来源校验，复用既有 Files 通道，不增加 Relay 命令，也不在 iPhone 本地解析 Host 文件。缺失或不支持的依赖显示局部原因；完整文档的作者样式不再被卡片默认排版覆盖。限额、源码入口及验证边界见 [混合渲染第 19 节](RICH_CONTENT_RENDERING.md#19-工作区-html-的相对资源2026-11-29)。

## 通知进入聊天（2026-11-29）

Orbie／Orbiter 通知仍先按配对 Host 和稳定 AgentID 等待新鲜目录，再使用 Host 在 `SessionStateMessage.orbieChatTargets` 中发布的角色关联打开对应聊天。每次点击生成新的展示身份，初次读取绑定通知中的 Host UUID；不会因同名会话或重复的 tmux pane 编号跳到另一台 Host。普通 Agent 及不提供角色关联的旧 Host 保留终端导航。

Host 标题栏入口和通知共用根视图的聊天 sheet。设置、Dashboard、Workflow 与聊天之间的通知切换沿用关闭后再展示的路径；从聊天中明确选择 Open Agent Tab 仍打开终端。初始会话可为 Orbie 或选中的 Orbiter，草稿与未确认发送记录按原有 Host／会话键保存，不因通知跳转而发送。

本轮 87 项定向测试／13 个套件通过（`.build-local/orbie-notification-tests-final.log`），覆盖配对与 Host 隔离、旧 Host 兼容、重复点击、关闭终端后的角色聊天、冷启动关联读取，以及普通 Agent 的终端选择。Mac 远端聊天另通过离屏 SwiftUI／WKWebView 实际渲染验证：Orbie 和 Orbiter 分别读取指定会话、绑定 Host UUID、保留未发送草稿，打开时没有发送命令。

Mac Debug（arm64）及 iOS Debug device SDK 编译通过，均为 `CODE_SIGNING_ALLOWED=NO`；日志为 `.build-local/orbie-notification-mac-build-final-activation.log` 和 `.build-local/orbie-notification-ios-build.log`。Swift 格式、品牌／技术边界和差异检查通过。未安装或提交；未运行真实系统通知点击、完整 Mac App E2E 或 iPhone 实机验收。

## 下拉历史的模拟器验收（2026-11-29）

基于 `309db294`，使用 CtrlX 管理的隔离 iPhone 18 Pro／iOS 27.0 模拟器。隔离副本仅为原 `IOSOrbieChatView` 增加内存 endpoint 注入，以原生 sheet 展示；共用渲染器、历史模型及 JavaScript 与该提交逐字节一致，不连接真实 Host。

原生触摸验证通过：内容区连续下拉将历史范围从第 7–9 条推进到第 4–6 条、第 1–3 条；到达最早一页后继续下拉不关闭；`Latest` 返回最新页；不足一屏的短回复连续下拉三次仍保持打开。长、短两种聊天均可从现有顶部导航栏下拉退出，由 sheet 的 `onDismiss` 回调确认。

证据：`.build-local/orbie-gesture-native-evidence.json`、`.build-local/orbie-gesture-simulator-build.log`，以及 [历史加载截图](design/ios-history-pull-verified.png) 和 [短回复截图](design/ios-history-short-pull-verified.png)。这是竖屏模拟器与内存分页验收，未覆盖真实配对 Relay 或 iPhone 实机；本轮没有新增业务代码修改。

审查 #7 修复了 Mac 远端聊天把目录误送入文件预览的问题：现在先取得原回复的文件来源并交由 Host 解析，目录／工作区根目录直接打开 Files，普通文件进入 Files 并选中，支持的文档及图片继续使用原有预览。预览保留原来的 pane binding、连接 epoch 和来源校验。离屏 SwiftUI／WKWebView 回归实际点击了 Orbie、Orbiter 两类会话中的根目录、子目录、文本、Markdown 和图片链接，共 10 个案例；根目录／子目录在修复前失败，修复后通过。该测试仅注入聊天及文件 I/O，实际经过聊天链接回调、目标解析和 sheet 展示。

修复后 110 项定向测试／14 个套件通过（`.build-local/orbie-notification-directory-regression.log`），包括已有通知路由、Host 目录边界及预览回归。三个 native helper 按顺序准备后，Mac Debug（arm64、`CODE_SIGNING_ALLOWED=NO`）编译通过（`.build-local/orbie-notification-directory-mac-build.log`）；格式、品牌／技术边界和差异检查通过。本轮未改 iOS 代码、未重跑 iOS 构建，未安装或运行真实配对通知／文件访问 E2E。
