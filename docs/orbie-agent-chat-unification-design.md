# Orbie 与 Agent Tab Chat 界面及通信共用方案

**状态**　已完成阶段 0–4 实施（基线 CtrlX 3.1.47，`b224616d`，含 `bfe329f7`）；`OrbieConversationView.swift`、`OrbiePanelComposer.swift` 与 `IOSOrbieChatHistory.swift` 已在确认零引用后移除。第 1、2 节保留改造前现状记录，第 3–8 节为设计与实现入口，第 9 节记录本次验证证据与未覆盖的现场/真机验收项。

**目标**　Orbie、Orbiter 和 Agent Tab Chat 共用会话显示、输入、回执和控制逻辑。同一项功能只维护一套行为测试，分别经过两个端点适配器运行。角色生命周期、委派权限和 Terminal/Chat 切换保留在各自入口。

**本次修订**　保留角色协议外壳，增加可独立查看的已保存记录。将原生投递、追问资格与回复归属分开处理，补齐文件来源验证、草稿恢复和 Mac Orbiter 管理页。实施按 0、1、2A、2B、3、4 推进，先验证只读能力，再切换写入。

现行行为参考 [Agent Tab Chat 服务说明](services-reference.md#agent-tab-chat-presentation-mac-host-mac-viewer-and-ios)、[Mac Orbie 会话窗口](services-reference.md#mac-orbie-conversation-window)、[Agent Chat 历史读取设计](agent-chat-history-design.md)、[Orbie 委派指南](orbie-work-context-and-delegation.md) 与 [飞书 Channel 接入方案](orbie-feishu-channel-design.md)。

---

## 1. 背景与问题

近期大量面向 Agent 对话体验的功能与缺陷修复仅落在了 Agent Tab Chat（例如 `62225fca` 忙态追问、`ed3d5ac6` 并发图片加载与 720px HTML 预览、`52ba624a` 乐观发送与立即清框、`1291225f` 多段回复拆气泡、`f6b6fe2c` Codex `<skill>` 卡片、`9a21bbed` Codex 原生 RPC 通道、`2704d21d` 原生问答表单、`678963ea` 首次滚动防跳动、`cff6e65a` iOS 紧凑资源、`23aacc61` 新 Composer 与导航、`bfe329f7` `AgentChatTextReader` 自动补全长文本与未读守卫）。

主要原因有三点。

1. 两个入口已有共用的传输、渲染和消息服务，但历史呈现、交互状态和回执判断仍由多个入口分别维护。
2. Agent Tab Chat 在 Mac 本地、Mac 远端与 iOS 上共用 [AgentChatPane](../CtrlxPackage/Sources/CtrlxCommon/UI/AgentChatPane.swift)。角色聊天有四个界面入口，Mac 本地的 [MacOrbiePanelView](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MacOrbiePanelView.swift) 和 [MacOrbitersView](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MacOrbitersView.swift) 直读角色服务，Mac 远端的 [MacRemoteOrbieChatView](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MacRemoteOrbieChatView.swift) 与 [IOSOrbieChatView](../CtrlxPackage/Sources/CtrlxFeature/Views/IOSOrbieChatView.swift) 使用远端端点。管理页与主面板共用部分消息视图，输入和操作仍独立。
3. [RichChatConversation](../CtrlxPackage/Sources/CtrlxCommon/UI/RichChatConversation.swift) 的 `plainReplies` 同时控制气泡、资源展示和布局优化。[AgentMessageService](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentMessageService.swift) 用 `chatDelivery != nil` 选择原生写入路径。各入口直接组装 UI 时还无法调用 `CtrlxCommon` 内部的输入、文本读取和草稿恢复方法。

---

## 2. 现状盘点

### 2.1 已共用部分

- **渲染与消息模型**　[RichChatMessage](../CtrlxPackage/Sources/CtrlxNetworking/Models/RichChatMessage.swift)、[RichChatConversation](../CtrlxPackage/Sources/CtrlxCommon/UI/RichChatConversation.swift)、[RichChatPendingStatus](../CtrlxPackage/Sources/CtrlxCommon/Models/RichChatPendingStatus.swift)、[chat.js](../CtrlxPackage/Sources/CtrlxCommon/Resources/OrbieChat/chat.js)、[chat.css](../CtrlxPackage/Sources/CtrlxCommon/Resources/OrbieChat/chat.css)、[AgentReplyReadModifier](../CtrlxPackage/Sources/CtrlxCommon/UI/AgentReplyReadModifier.swift)（含 `3c5e946d` 的非零可见面积校验）。
- **部分输入与样式组件**　Mac 端 `OrbiePanelComposer` 是 [ChatTextComposer](../CtrlxPackage/Sources/CtrlxCommon/UI/ChatTextComposer.swift) 的别名。发送按钮与主题色共用 [OrbieChatStyle](../CtrlxPackage/Sources/CtrlxCommon/UI/OrbieChatStyle.swift)。远端 Orbie 与 Agent Chat 共用 [ChatDrafts](../CtrlxPackage/Sources/CtrlxCommon/Models/OrbieChatDrafts.swift)（不同 namespace）。iOS Orbie 与 Agent Chat 共用 [ChatModelPicker](../CtrlxPackage/Sources/CtrlxCommon/UI/ChatModelPicker.swift)。
- **传输骨架与底层账本**　`ManageOrbieChat` 与 `ManageAgentChat` 共用 `usesFileRequestQueue`（[CommandModels](../CtrlxPackage/Sources/CtrlxNetworking/Models/CommandModels.swift)）、[RelayTrafficClass](../CtrlxPackage/Sources/CtrlxNetworking/Models/RelayTrafficClass.swift)、[ViewerFileRequestQueue](../CtrlxPackage/Sources/CtrlxCommon/Services/ViewerFileRequestQueue.swift)（含后台/交互排队区分）与 [ConditionalReadResponse](../CtrlxPackage/Sources/CtrlxNetworking/Models/ConditionalReadResponse.swift)。Host 端共用 [AgentMessageService](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentMessageService.swift)、[AgentMessageStore](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentMessageStore.swift)、[AgentInputWriter](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentInputWriter.swift)、`AgentReplyMonitor`、`handleAgentModels` 与 [AgentMessagePresentation](../CtrlxPackage/Sources/CtrlxServerFeature/Models/AgentMessagePresentation.swift)。

### 2.2 未共用部分对比

| 维度 | Agent Tab Chat | Orbie / Orbiter |
| --- | --- | --- |
| 界面入口 | 三端共用 `AgentChatPane` | 三端四个入口，Mac 主面板与管理页独立持有阅读位置 |
| 渲染开关 `plainReplies` | `true`（同时开启 `agent-chat` 与 iOS `mobile-chat`） | 默认 `false`（两者全关） |
| 输入框与工具栏 | `AgentChatInputTools`，iOS 用 `AgentWorkflowTextInput` | iOS 用 `TextField`，Mac 管理页用 `TextEditor`，主面板与远端用 `OrbiePanelComposer`，均未接入完整工具栏 |
| 附件 / 语音 / 短语 / `/` / `↑↓` | 全部支持（含图片粘贴、相册、文件暂存 `stageAttachments`） | 全部缺失（`.attachments` 仅为旧迁移附件只读列表） |
| 乐观发送与立即清框 | `clearComposer: true` + `OutgoingMessage` 占位 | 文本留在框内直到返回，无本地占位 |
| 提问 / 权限 / 计划审批 | `AgentChatFormView` + 独立 1s `controlsOnly` 轮询 + `.respond` | 完全缺失，仅提示前往终端/Tab |
| 停止与打断 | `.interrupt`（发 `Escape`）+ `.stopWaiting` | 仅 `.stop`（实际仅停止等待，无法打断） |
| Codex 原生 RPC 通道 | `chatDelivery != nil`，走 `writeNativeChat` | `chatDelivery == nil`，仍走 tmux 投递 |
| 忙态追问（follow-up） | 支持 `canSendWhileBusy` + `.followUp` | 有 pending 或 `.busy` 一律禁发 |
| 就绪探测与读取去重 | 只读请求通过 `AgentChatReadChecks` 对同一 pane 去重，写操作单独查验 | 角色刷新与发送可能触发全量目录刷新和终端探测 |
| 历史数据源与分页 | `AgentChatIndex` 原生增量索引 + 账本叠加，12 条/页 | 纯 `AgentMessageStore` 账本，本地 100 条 / 远端 3 条 |
| 长文本处理 | 4 KiB 预览、8 KiB 分块、自动补全上限 512 KiB、摘要与已读校验、复制排序 | 旧远端响应中单条 >512 KiB 或超帧可能去掉正文。Mac 本地直接读取账本 |
| 媒体与 HTML 加载 | `AgentChatArtifactReader`（并发去重 + 分片并行读 + 前后版本校验） | 3 份各自直调 `TerminalArtifactPreview.load()`，无去重 |
| 缓存与增量协议 | `AgentChatPageCache` + `knownHistoryPage` / `historyUnchanged` | 无页缓存、无 `knownHistoryPage` |
| 发送与快照 | `.send` / `.receipt` / `.stopWaiting` 独立返回 | 旧远端 `.send` / `.stop` 会重建快照，`.receipt` 可单独读取 |
| 模型展示 | 三端统一单行 `Model · Effort` 按钮 + `ChatModelPicker` | Mac 用 `AgentModelStatusBar`。iOS 仅滑块图标，不显示当前模型名 |

### 2.3 现有差异与回归样例

- [ViewerRelayClient](../CtrlxPackage/Sources/CtrlxCommon/Services/ViewerRelayClient.swift) 的通用 `send(_:paneId:)` 对 Orbie 只判断响应非空。远端端点直接走 `sendCommand` 并检查了 `success`。
- Mac 远端轮询缺少前台条件。它和 iOS 均未传入 `latestRequestID`。iOS 和 Mac 管理页的停等操作缺少确认。macOS 的 `RichChatWebView` 未接入 `onLoadEarlier`，Tab 需要可见的翻页按钮。

以下为基线代码的隔离测试观察，使用内存偏好和模拟写入。它们用于确定阶段 0 的回归用例，不代表新版已通过验收。

| 场景 | 现有结果 | 对应决策 |
| --- | --- | --- |
| 同一个拒绝提交的 `validate` 传入两个写入分支 | 终端写入 0 次。用现有 `.turn` 触发原生分支时发出 1 次模拟 RPC | D3 |
| 更新一个被委派的子任务 | 账本单条读取没有报告，分页读取有报告。报告变更时父 Agent 的 `chatRevision` 未变 | D2、D7 |
| 同一会话切换目录，或在新 pane 恢复同一会话和目录 | 前者显示来源匹配但文件校验拒绝，后者显示来源不匹配但文件校验允许 | D7 |
| 超时恢复后清空编辑器再输入同文，随后旧回执成功 | 新草稿被清空。未超时重输同文和超时改为不同内容均能保留 | D6 |
| 远端主 Orbie 在尚无原生会话 ID 时首次发送 | 可就绪但被 `matchesConversation` 拒绝。已绑定时重复提交同一 UUID 只写一次 | D4 |
| 停等后查回执，再重建 Orbie | 账本为 `cancelled`，旧回执失败标记为 `false`。重建后旧消息仍可见 | D2、D5、D6 |

---

## 3. 目标架构

```mermaid
flowchart LR
    subgraph Clients["界面入口（Mac / iOS）"]
        ML["MacOrbiePanelView"]
        MM["MacOrbitersView（管理页）"]
        MR["MacRemoteOrbieChatView"]
        IO["IOSOrbieChatView"]
        AT["Agent Tab（Mac 本地/远端、iOS）"]
    end

    subgraph Common["CtrlxCommon 共享层"]
        OS["OrbieChatShell"]
        AP["AgentChatPane（Terminal/Chat 切换）"]
        CV["ChatConversationView（共享会话内核）"]
        RC["RichChatConversation / chat.js / chat.css"]
        CC["ChatComposerView + ChatModelButton"]
        CF["AgentChatFormView"]
        ST["ChatPageCache / TextReader / ArtifactReader / ChatDrafts"]
    end

    subgraph Endpoints["端点适配器"]
        SA["ChatSessionAdapter"]
        OE["OrbieChatEndpoint（local / remote）"]
        AE["AgentChatEndpoint（local / remote）"]
    end

    subgraph Host["Mac Host（CtrlxServerFeature）"]
        HO["handleOrbieChat（角色壳）"]
        HA["handleAgentChat"]
        SH["共享对话子处理函数（快照/控制/问答/打断/附件/分块文本/帧裁剪）"]
        OR["OrbieService / OrbiterService（角色/恢复/委派）"]
        MS["AgentMessageService + AgentChatIndex + AgentMessageStore"]
        RP["角色历史呈现与文件来源验证"]
        FE["FeishuService（既有 v1）"]
    end

    ML --> OS
    MM --> OS
    MR --> OS
    IO --> OS
    OS --> CV

    AT --> AP
    AP --> CV

    CV --> RC
    CV --> CC
    CV --> CF
    CV --> ST
    CV --> SA

    SA --> OE
    SA --> AE
    OE --> HO
    AE --> HA
    FE --> HO
    HO --> RP
    RP --> MS
    HO --> OR
    HO --> SH
    HA --> SH
    OR --> MS
    SH --> MS
```

- **客户端**　`ChatConversationView` 管理轮询、读取、输入、表单、乐观发送与翻页。两个外壳通过 `ChatSessionAdapter` 提供可用操作、当前绑定、历史来源及角色专属动作。复用现有 SwiftUI 数据流，读取器和草稿辅助方法留在 `CtrlxCommon` 内部，外部只需接入视图和适配接口。
- **状态归属**　连接能力归属于当前 Host 连接。草稿、未决发送和模型切换状态按各自的目标身份共享。滚动位置、游标栈、焦点和通知导航意图按窗口或视图隔离。归档允许 `instance == nil`，禁止伪造活进程。
- **Host**　`handleOrbieChat` 负责角色解析、归属和权限。`handleAgentChat` 负责 Tab 目标解析。两者复用历史读取、表单校验、交互资格、回执判定、附件和帧裁剪。角色发送仍通过 `OrbieService` / `OrbiterService` 维护主请求、恢复和委派。飞书保持原有入口。

---

## 4. 共用规则与边界（D1–D10）

| 编号 | 决策 | 必须保持的行为 |
| --- | --- | --- |
| D1 | 角色协议承载共享操作 | v1/v2 兼容，协商结果仅在同一连接内有效 |
| D2 | 原生历史和已保存记录均可读 | 角色操作基于账本归属，委派报告随子任务更新 |
| D3 | 分离投递通道、追问资格与回复归属 | 追问只记录投递，原请求继续拥有回复、委派和恢复 |
| D4 | 新交互复核实时身份，历史操作验证原记录 | 空会话首发和原 UUID 查证分别处理 |
| D5 | 区分打断与停等 | 两者均需确认，停等不发送按键 |
| D6 | 设备草稿与提交记录分离 | 迟到回执不清除新输入，不自动重发 |
| D7 | 共用分页、分块、缓存和媒体加载 | 保留来源校验，旧端分页不变 |
| D8 | 渲染能力与样式分离 | 功能默认共用，大页保留渲染保护 |
| D9 | 共用输入、附件、模型和表单 | 保留跨视图模型互斥与本地一次性来源 |
| D10 | 共用可见性、轮询与裁剪 | 读写独立，按最外层实际帧计量 |

### D1. 角色协议、协商和请求队列

保留 [ManageOrbieChat](../CtrlxPackage/Sources/CtrlxNetworking/Models/OrbieChat.swift) v1 和 [ManageAgentChat](../CtrlxPackage/Sources/CtrlxNetworking/Models/AgentChat.swift) v2 的顶层结构及严格版本检查。Orbie 仍经角色服务写入，保留创建身份、预设首条、角色消息列表和委派校验。共享操作复用 `ManageAgentChat.Operation`，避免维护平行枚举。

**拟议协议增量**

| 位置 | 字段或操作 | 约束 |
| --- | --- | --- |
| Orbie 请求 | `chatProtocol: Int?`、`controlsOnly: Bool?`、`observesHistory: Bool?`、`knownHistoryPage: UUID?`、可选 `historySource` | 首次用原有 `.snapshot(conversationID:endingAt:)` 探测，携带 `chatProtocol = AgentChatWire.version`。来源可选原生或已保存记录 |
| Orbie 操作 | `.chat(conversationID: String, ManageAgentChat.Operation)` | 仅在当前连接收到匹配版本和对应能力后发送。Host 对内层操作逐项放行 |
| Orbie 快照 | `sharedChatVersion: Int?`、可选能力列表、`historySource`、`chat: AgentChatSnapshot?`、`textReferences: [AgentChatTextReference]?` | 已协商的原生页只填内层消息。已保存页只填外层消息、引用和账本游标。关闭态不构造内层实例 |
| Orbie 响应 | `text: AgentChatTextPage?`、`attachmentPaths: [String]?` | 复用分块与附件结果。发送、查证、停等按 D6 返回独立回执，打断只确认操作结果 |
| 两个入口的角色追问 | 查询时声明支持父请求绑定，快照返回可选 `followUpParentID`，发送时回传 `expectedParentMessageID` | Orbie 和 Tab 的请求外层都增加可选字段，保留已有 `.send(id:text:)`。只有支持父请求绑定的客户端才收到角色轮次的 `canSendWhileBusy = true`。旧客户端保留原有普通 Tab 行为 |

1. **连接内协商。** 以配对连接、Host UUID 和连接代次为界。首次连接或代次变化后清除能力、旧控制状态和在途请求结果，等待 `hasReceivedSessionState` 后重新探测。旧 Host 忽略新键，缺少匹配版本时只用原 v1 操作。已协商的 Host 分别声明只读历史、写入控制和角色追问等已实现能力，未声明的操作禁用。超时或重连不得把已发变更改用旧协议再发一次。
2. **向后兼容。** 旧 Viewer 和未传 `chatProtocol` 的 [FeishuService](../CtrlxPackage/Sources/CtrlxServerFeature/Services/Feishu/FeishuService.swift) 保持原有 v1 消息、分页和回执形状。新 Viewer 对旧 Host 保留原路由、可读可发和按 UUID 查证。仅协商到只读能力时，历史使用新读路径，发送前即选定原 v1 写入和查证路径。创建、关联、重置、恢复等角色操作保留外层入口。旧格式响应按 v1 解析，不得将其消息或游标混入新原生页。
3. **双重验证。** Host 校验角色、创建 ID、启用状态和允许操作，按角色解析目标，再交给共享处理函数。Viewer 同时校验外层 Host、角色或合法重定向、内层 Host 和实例。不接受未协商的嵌套写入。Orbie 默认拒绝 `insertCommand` 和 `navigate`，未来开放导航时须同时传递 `expectedNavigationSelection` 和 `AgentWorkflowInputGate.$receivedAt`。
4. **统一请求分类。** 两种命令共用 `isMutation`、`maximumEncodedBytes`、条件读与后台文本识别。`stageAttachments` 上限为 768 KiB，其他聊天请求为 256 KiB。嵌套 `snapshot`、`receipt`、`text` 纳入 [ConditionalReadResponse](../CtrlxPackage/Sources/CtrlxNetworking/Models/ConditionalReadResponse.swift)，区分目标、来源和游标。同步更新 [ViewerFileRequestQueue](../CtrlxPackage/Sources/CtrlxCommon/Services/ViewerFileRequestQueue.swift)，使两个入口的 `text` 合计最多占用 3 个现有的 4 个名额，保留 1 个交互名额。Relay 流量分类与本地并发限制分别测试。通用 `ViewerRelayClient.send` 对两个入口都检查 `success == true`。

### D2. 原生历史、角色账本和委派报告

**两种可独立访问的历史。** 活跃角色默认读取原生页，以便查看 TUI、Tab 直接发送的消息和新关联 Orbiter 的已有会话。始终提供“已保存记录”入口，使用 `AgentMessageStore.page(record.messageIDs)`，保留未进入原生日志的失败、取消、迁移附件、旧会话和重建前记录。关闭、恢复中或原生来源不可用时显示原因和可用的账本页。首次同步中的空页不代表没有历史。切换来源时重置游标和在途读取，明确标注当前来源。

**消息归属和呈现顺序**

1. 原生索引保留可展示的原始分段，不写入角色样式或动作，不导出原始 ANSI、侧链和隐藏思考。使用 [agentChatMessages](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+AgentChat.swift) 读取原生页，按已有 UUID 标记、原始 prompt 和会话证据识别账本消息。正文相同不能作为合并依据。
2. 叠加角色信息前还须确认消息属于所选角色。对已匹配的记录恢复干净的用户原文、`summaryOf` 标题、重试展示和 `recovery`。`give`、旧附件、委派、停等和角色跳转只对有相应证据的消息开放，执行时 Host 再核验。普通 Tab 行可阅读和复制。新 pane 恢复后若无法核实原生行的归属，仍能查阅原记录。
3. 原生叠加与账本页共用角色呈现函数。先从已验证原文提取 Agent 和 Workflow 跳转，再对每个显示段执行 `displayAnswer`，拼接并重新计算 UTF-16 的 `answerSegmentStarts`。最后执行 `AgentChatHistory.bounded`。分块读取须从相同来源重建相同显示文本，复制使用经核验的完整显示文本，`Give to Orbie` 仍由 Host 依据已验证的账本回复生成报告。
4. [委派报告](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbieDelegation.swift) 由子回执和恢复关联动态生成。`store.message(id)` 不包含派生报告。两类页面都要调用相同的报告生成逻辑，结合当前标题和等待用户状态，并从 Host 绑定、预览裁剪到客户端 `expandedMessages` 全程保留 `delegationReports`。动态信息的缓存策略见 D7。

### D3. 投递、写前校验与忙态追问

**三项决策分别处理。** 保留 `chatDelivery` 的既有语义。普通角色轮次为 `nil`，Tab 主轮次为 `.turn`，仅记录输入接收的追问为 `.followUp`。由 Host 根据已核实的调用来源和引擎选择本次投递通道，作为显式发送参数传给写入器。只影响本次调用的选择无需新增持久化 `usesNativeChat`。角色主请求需要持久化能否被追问的证据，旧记录缺失时按不可追问处理。Viewer 不能自行声明来源或授权。

| 调用来源 | 投递策略 | 追问策略 |
| --- | --- | --- |
| Agent Tab | 保持当前 Codex 原生 RPC 及其他引擎现有路径 | 保留普通 Tab 和原生忙态会话的既有行为。遇到角色主请求必须走下述角色规则 |
| 已协商的 Orbie / Orbiter 界面显式发送 | 已验证的 Codex 通道可用原生 RPC，保留终端草稿。其他引擎保留各自输入检查 | 仅开放已确认、可被追问的普通界面轮次 |
| 飞书、CLI、委派、汇总、自动重试、固定预设首条、未协商旧端 | 保留原投递语义和各自写前约束，具备等价校验后才能单独迁移 | 不主动追问，也不因用户切到 Tab 就允许对这些主请求追问 |

**写前校验。** 只读活跃页可复用 `inspectChatInput` 和 [AgentChatReadChecks](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentChatReadChecks.swift) 的单 pane 去重。首次发现、创建定位、恢复和手动 Recheck 保留必要的目录刷新。写操作独立查验，不复用只读授权。将角色启用、恢复、未开始请求等限制与依赖通道的输入就绪判断分开，防止旧 `availability` 预先挡住合法追问，或为追问放开全部阻塞。

- 在实际写入队列内复核目标进程、会话、工作目录、表单、Workflow 占用、账本和预期轮次。要求空闲的请求若排队期间变忙应拒绝，不能隐式变成追问。
- [AgentInputWriter](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentInputWriter.swift) 的原生分支现有 `authorize` 只覆盖部分约束。涉及委派时还要执行来源 `validate`，验证父消息仍在运行、来源进程与目录未变。自动恢复须保留调用方的 `inputClaim`。异步复核后再查目标，提交点检查可撤销授权。不得以原生队列自己的 claim 替代这些约束。普通界面原生输入继续与人工终端输入独立。
- 对新建、Fork、Resume、恢复和脚本启动的 Codex 分别验证原生绑定。要求原生投递时若缺少已验证通道，明确报错并保留草稿。已发 RPC 结果不确定时只查证，禁止回退 tmux 或重放。保留自动恢复的最新主请求、文件夹信任和一次性保护。

**追问与回复归属。** 设 A 是角色主请求，B 是追问。

1. Host 统一计算资格，快照、发送检查和账本插入共用同一规则。A 须为最新且允许追问的主请求，处于 `running`，已有 `submitted` 事件且无 issue。要求非空会话、同一绑定与目录、当前确实忙碌、无待答表单或审批、无 Workflow 或其他未决投递。终端通道仍检查空输入和人工输入代次。
2. B 使用独立 UUID 和持久的父请求关联，例如 `followUpTo = A.id`。账本插入和提交前都确认预期的 A 仍有效。两个入口都受此约束。A 完成或改变时拒绝已过期的 B，不把它转成新的普通轮次。B 尚未确认时拒绝新的追问。B 不追加到角色主轮次 `messageIDs`，不改 `pendingMessageID`、委派父请求、汇总或自动恢复目标。保留原生追问的纯文本输入和原回复监视器。
3. B 只确认投递，不生成独立已验证回复。查证或停等时，Host 可按 B 的已保存关联验证 A 属于该角色，不能只查 `messageIDs.contains(B.id)`。未确认的 B 优先阻塞下一次发送。若 CLI 合并了输入，界面撤去临时占位，不补造历史消息。已确认的 B 不妨碍 A 继续委派或汇总，失败恢复仍只跟随 A 的原有规则。

### D4. 新交互、查证与恢复的身份校验

| 操作 | Host 核验方式 |
| --- | --- |
| 新的 `send`、`respond`、`interrupt`、模型切换、`stageAttachments` 及 Tab 命令和导航 | 验证 Host、目标、`expectedInstance.matchesBinding(current)` 和目录。主 Orbie 验证当前 `expectedCreationID`，Orbiter 解析当前角色和合法别名，存在创建身份时一并核对。角色服务内部的发送检查也要同步调整。排队、附件暂存或模型发现后再次核验 |
| 首次输入创建原生会话 | 仅允许 `AgentWorkflowBridgeEvidence.createsConversationOnFirstInput` 支持的引擎。预期与当前均为空 ID 时，核实同一 Host、插件、稳定 pane、进程和运行时、目录及输入就绪状态。原生提交证据到达后才绑定新 ID。已绑定不得回退至空 ID |
| 同 UUID 再次到达或 `receipt` | 先核实原请求所属 Host、角色或父请求、原始绑定证据及 UUID。重复提交还需核对原提交内容。首次绑定、恢复到新 pane 或进程重启后仍可查证旧记录，不用旧身份授权新写入。无法证明关联就拒绝，不创建第二条消息 |
| `stopWaiting`、`restore`、`clearUnstarted` | 停等校验原 pending ID、保存的实例和目录以及角色归属，无需原进程仍存活。恢复及清理继续走角色的创建与恢复证据。清理前确认账本没有执行记录 |
| 表单回答与审批 | 精确绑定之外，再校验当前 request ID、问题或审批类型、插件上下文及对应的终端或原生证据。旧表单失效后不再投递 |
| 读取历史、分块和文件 | 异步读取后复核目标和来源。归档分块先按角色消息列表验证归属，再用同一呈现函数重建正文。不得直接用全局 UUID 查正文。文件另按 D7 核实工作区 |

### D5. 打断与停止等待

- **Interrupt** 在工作中、没有可发送内容、无表单和待答问题、无 Workflow 占用时显示。确认后复核目标与忙态，向对应 tmux pane 发送 `Escape`。保留草稿和会话，不承诺已经终止执行。
- **Stop Waiting** 在待处理提示或角色消息操作中提供。Mac 主面板、管理页、远端、iOS 和 Tab 均需确认。只停止本地等待，不发送按键，不代表 Agent 未执行。关闭态允许核验原记录后停等。旧端 `.stop` 保留原响应形状，内部共用停等判断。

### D6. 草稿、乐观发送与回执

**草稿归属与迁移**

- 使用 [ChatDrafts](../CtrlxPackage/Sources/CtrlxCommon/Models/OrbieChatDrafts.swift)，保留 Tab 与角色各自的命名空间。远端按配对路由及规范角色 ID 隔离，本地按 Host 和角色隔离。Mac 主面板与管理页共享同一草稿实例和待确认尝试。Tab 仅在同一进程首次绑定时把进程草稿迁至原生会话。角色恢复按 Host 确认的 `redirectedFrom` / `previousConversationIDs` 迁移。重建期间隔离旧尝试，禁止自动投给新目标。
- 本地切换时先停止旧编辑器的延迟保存和服务回写。按角色迁移非空旧草稿，保留现有文字、附件、未决尝试与编辑版本。写入带迁移标识的新值并回读确认后才清旧值，崩溃后重复执行不会重复拼接。两个不同未决 UUID 发生冲突时保留两份并要求核对。迁移不改变角色消息归属或 `clearUnstarted` 语义。
- 复用 [OrbiterCreation](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbiterStore.swift) 已有的 `initialInput`、`vocabularyTask`、`delegatedMessageID`。快照可提供 `initialDraft`、`fixedInitialMessageID`，仅在对应创建意图首次初始化时填充，用户主动清空后不回填。`beginSend` 支持由 Host 指定的预设首条 UUID，Host 再核对固定正文、ID 和首条状态。普通编辑不改变创建约束。
- CLI 委派到已有 Orbiter 前，Host 仍需检查本机未发草稿和未确认输入。新建委派只能消费与预留 ID 及初始正文完全一致的首条，用户修改后停止。通过本地草稿访问接口保留这些判断，远端发送不能消费 Mac 草稿。`Give to Orbie` 经 Host 验证回复后，追加到发起设备的主 Orbie 草稿，保存成功再切换。

**发送和回执状态**

发送时将 UUID、Host、创建身份、目标、正文和附件一起保存，使用 `clearComposer: true` 释放编辑器。`OutgoingMessage` 只显示在已验证目标的最新页，随 `latestRequestID` 滚动，不进入历史、缓存或已读判断。新协议的 `send`、`receipt`、`stopWaiting` 和 `interrupt` 独立返回，不等待整页快照。旧端继续按 D1 兼容。

| 结果 | 共享处理 |
| --- | --- |
| 已受理 | 校验所属尝试和 `hasChatReceipt`。普通轮次确认受理后继续监视原回复，追问在写入结果确定前仍未确认。仅结束对应 UUID 的提交状态 |
| 已失败 | 返回失败标记，恢复原文和附件。若已有新草稿，保留两份输入，不覆盖新内容 |
| 已取消或停止等待 | 新协议统一将 `cancelled` 计入 `acceptedMessageFailed`，另用可选状态区分取消与失败。保留可恢复输入，提示 Agent 仍可能执行。旧端缺少状态时按旧契约解释，不推断已经执行或未执行 |
| 未查到、断线、写入中或结果不确定 | 可见、前台且连接就绪时每 2 秒尝试查原 UUID。提供 Check 和 Discard，移除手动 Retry。Discard 保留草稿并提示重新发送可能重复执行。无回执不能证明未落账，不自动重发 |

**防止迟到回执误删草稿。** `restoreUnconfirmedInput` 仅在编辑器为空且没有新输入时恢复，并记录对应 attempt ID 和恢复时的编辑版本。每次用户编辑文字、清空或改动附件都推进版本。成功回执只可清理属于该次恢复且版本未变的内容。即使重新输入完全相同的文字，也要保留新草稿。重开应用和别名迁移保留此关系。旧数据无法证明编辑归属时保留内容，禁止单靠字符串相等清框。

### D7. 分页、长文本、缓存与文件

**分页。** 已协商的新页最多 12 条，翻页替换当前页。iOS 保留下拉加载更早，macOS 提供 Earlier、Newer 和 Latest。浏览旧页时显示新消息提示，保留阅读位置。通知明确指向最新页时，只在该次导航仍有效且成功加载后确认。发送后仅对仍选中的目标回到最新页。旧页迟到、读取失败或目标切换不得覆盖更新的选择。

| 来源 | 游标与返回路径 |
| --- | --- |
| 原生页 | 内层 `.snapshot(endingBefore:)` 不含锚点。客户端以已成功加载的游标栈返回较新页。来源代次或锚点失效时提供返回最新页 |
| 已保存记录 | 显式请求账本来源的外层 `.snapshot` 使用 `endingAt`，包含锚点。按角色消息顺序生成前后页位置，不能将原生游标直接传给账本 |
| 旧 Host / Viewer | 继续使用 v1 的 3 条页、`snapshotForward(startingAt:)` 和原帧裁剪规则。适配器处理旧响应，无需引入新的翻页 RPC |

**长文本。** 共用 [AgentChatHistory](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentChatHistory.swift) 的 4 KiB 正文预览、18 条活动预览、8 KiB UTF-8 分块，以及 [AgentChatTextReader](../CtrlxPackage/Sources/CtrlxCommon/Models/AgentChatTextReader.swift) 的串行后台补全。输入、回复和错误信息在 512 KiB 以内自动加载，活动明细按需读取。超限保留预览和显式读取或复制入口。每块检查引用、偏移、下一游标和连接代次，完整文本核验字节数和 SHA-256。跨 pane 复制沿用 `ClipboardClient.copyRequests` 排序。分块失败保留预览。最新回复或错误未补全、回复超出可渲染上限、当前为归档或只读缓存时，不清除当前 Agent 未读。其余情况保留最新页、完成轮次、可见面积和前台校验。

**缓存。** 以有类型的目标区分活跃绑定和已保存记录。键包含连接路由与代次、Host、角色和创建身份、来源、游标。活跃目标还包含稳定 pane、插件、进程、会话和工作目录。短期预览沿用 120 秒上限，不授予发送、文件、表单或已读权限。沿用原生页 ID、版本和代次校验，禁止跨来源恢复历史。首版对依赖委派、恢复状态、角色标题或待答状态的页禁用 `knownHistoryPage` 提前返回，在调用原生索引前就决定是否可跳过呈现。若不能在读前排除动态依赖，整类角色页先禁用该优化。只有最终页版本能覆盖全部依赖后才可恢复。

**文件和媒体。** 第一阶段只共用 [AgentChatArtifactReader](../CtrlxPackage/Sources/CtrlxCommon/Models/AgentChatArtifactReader.swift) 的并发去重、分片读取和前后版本检查，角色消息保留本地 `AgentMessageFileContext.resolve` 和远端 `.fileSource`。`RichChatMessage.Source.matches` 仅作显示归属判断。后续如需减少 RPC，Host 逐条核实保存时的 Host、插件、非空原生会话、工作目录及当前 pane 的项目上下文，明确返回哪些消息可以使用快照上下文。相同会话换目录要拒绝，恢复到新 pane 后可在原会话和原目录均获验证时使用。

原生消息使用已核验的当前原生来源。账本消息保留保存时的实例证据，不能用当前实例覆盖来源。图片、HTML 和点击文件链接共用上述判断，异步完成后再次检查连接代次、目标、消息及上下文。归档默认关闭依赖活跃工作区的文件操作，保留原有迁移附件只读入口。

### D8. 渲染、滚动与气泡

拆开 `plainReplies` 对功能和外观的控制。技能卡、720px HTML 预览及初始高度保持、原生多段回复与滚动修复默认共用。回复继续用独立的 `.answer-bubble`，统一 880px 阅读列，宽表格、图片和卡片在可用宽度内铺满。自动恢复和委派报告保留独立区块。

- iOS 在紧凑宽度启用 `mobile-chat` 的表格卡片和全屏代码、HTML、Mermaid 资源预览。Orbie 与 [WindowLayoutView](../CtrlxPackage/Sources/CtrlxFeature/Views/WindowLayoutView.swift) 一样处理 `ChatResourcePresentationKey`。
- 对不超过 24 条消息的页面提前布局正文，使用 `content-visibility: visible` 并提前 `renderAnswer`，消除初次滚动跳动。迁移期的本地大页和旧端超大页继续延迟布局。媒体只在视口附近加载，用户上翻时不强制滚到底部。
- 保留等待状态、恢复、委派、原始回复及角色动作。拆分气泡只改变视觉分段，消息 ID、复制范围和操作归属仍按完整消息处理。

### D9. 输入、模型、表单与来源

- **输入框。** Mac 统一 [ChatTextComposer](../CtrlxPackage/Sources/CtrlxCommon/UI/ChatTextComposer.swift)，保留图片粘贴、独立 `undoID`、焦点、输入法组合、Return 发送和 Shift+Return 换行。iOS 统一 [AgentWorkflowTextInput](../CtrlxPackage/Sources/CtrlxCommon/UI/Workflows/AgentWorkflowTextInput.swift)，保留键盘避让、编辑器滚动及紧凑高度下表单可提交的布局。
- **工具栏。** 从 [AgentChatInputTools](../CtrlxPackage/Sources/CtrlxCommon/UI/AgentChatInputTools.swift) 抽出 `ChatComposerView`，以适配器能力或闭包提供文件、相册、图片粘贴、语音纠错、快捷短语、刷新和模型操作。附件经 `AgentChatAttachmentStore` 暂存，上传完成后只写回原目标的草稿。仅 Tab 开启 `/` 原生命令和上下键，保留现有终端跳转及绑定校验。Orbie 保留打开对应 Tab 的入口。
- **模型。** 共用 `Model · Effort` 按钮、5 秒刷新和 [ChatModelPicker](../CtrlxPackage/Sources/CtrlxCommon/UI/ChatModelPicker.swift)。Mac 终端保留 `AgentModelStatusBar`，其与面板、管理页、远端、Tab 使用同一个按目标区分的 [AgentModelSwitches](../CtrlxPackage/Sources/CtrlxServerFeature/Models/AgentModelSwitches.swift) 或等价注入接口。切换中禁用该目标的发送按钮、Return 和管理页发送，提交前再查一次。弹窗关闭或视图重建不能提前解除互斥，其他会话仍可操作。
- **表单。** `AgentChatFormView` 与独立控制轮询共用。历史加载缓慢时可以根据已验证的最新控制信息答题。控制响应只更新匹配的目标，旧快照不得覆盖更新的问题或审批。执行时依 D4 复核。
- **本地来源。** Mac 主面板通过本地端点的专用参数保留 `takeOrigin()` 的一次性启动上下文，只对匹配的主 Orbie 显式发送生效。查证、重试和切换角色不得重复注入。远端协议不接受客户端自报的本地来源。

### D10. 可见性、轮询与帧裁剪

[OrbieChatEndpoint](../CtrlxPackage/Sources/CtrlxCommon/Models/OrbieChatEndpoint.swift) 增加本地适配、连接就绪和代次接口。远端使用 `hasReceivedSessionState`、`fileTransferEpoch`，本地适配器直接调用 Host 处理函数。仅当界面可见、应用在前台且连接已就绪时启动对应读取。隐藏、切换目标或代次变化时取消旧读取，并丢弃迟到结果。Host 的回复监视、委派和自动恢复独立运行。

- 快照通常每 2 秒一次，同步中缩短至 250 毫秒。支持 `controlsOnly` 时首次等待 200 毫秒，此后约每秒一次。发现 `historyRevision` 变化后刷新最新页，查看旧页时提示新消息。未确认回执独立每 2 秒查询，模型每 5 秒刷新。按 D1 的能力启用，旧端不发未知操作。
- 合并帧计量和裁剪，在 `Task.detached` 中按实际外层 `CommandResponseMessage`、命令 ID 和发送方标识计算加密帧大小。按翻页方向裁掉远离锚点的消息，同步删除失效引用、重算对应来源的游标、清空失效页 ID。超大表单沿用明确的终端操作提示。
- 新协议超长正文使用预览和引用。单条仍无法容纳时给出明确可恢复的提示，保留可用的目标和历史导航，不把空正文当成完整回复。保留未协商 v1 的裁剪行为。

---

## 5. 各入口保留的职责

| 入口 | 保留的职责 |
| --- | --- |
| 主 Orbie 与 Orbiter | 启用、创建、重置、清理未开始请求、tmux 分组、角色列表、Fork、关联、预设、关闭态恢复、委派汇总、Give to Orbie、旧迁移附件、自动恢复、飞书和 CLI |
| Mac 主面板 | 快捷键、侧栏、选择、焦点恢复、原始回复、启动来源和通知导航。通知仅在对应会话成功加载后确认，忙碌时保留导航意图，手动切换取消旧意图 |
| Mac Orbiter 管理页 | 保留管理表单、材料和恢复操作。聊天区使用相同的角色组件，同一角色共享草稿和发送状态，管理页翻页不改变主面板阅读位置 |
| Mac 远端和 iOS Orbie | 保留配对 Host 路由、平台导航、文件展示和系统交互。iOS 迁移时保留旧请求失效和乱序响应保护 |
| Agent Tab | 实验开关、各设备的模式偏好、Terminal / Chat 保活切换、命令与按键导航、iOS 切窗和底部手势。关闭 Tab 的实验开关不影响 Orbie |

---

## 6. 分阶段实施与退出条件

各阶段先保证原有入口和旧端可工作，再启用新能力。只对已验证的能力进行协商。新写入失败不能借切换协议或通道重试。

| 阶段 | 实施范围 | 退出条件 |
| --- | --- | --- |
| **0　固定回归用例** | 用测试夹具复现第 2.3 节的观察。为 Tab 和 Orbie 建立同一套参数化行为测试，记录基线对照与待修复场景 | 能复现已知差异，原有正确路径有对照。未修复项可追踪，不能把预期缺陷作为长期通过条件 |
| **1　渲染与媒体** | 按 D8 拆分样式开关，接入 iOS 资源展示。由 `CtrlxCommon` 提供可跨模块调用的媒体加载接口，保留原文件解析和写入通道。补停等确认、前台门控、`latestRequestID` 和通用发送结果判断 | 两类入口通过渲染与文件来源测试，Mac 管理页也有停等确认。旧 Host 无需升级 |
| **2A　协议与只读历史** | 落地 D1 协商、D2 两种历史和报告、D7 分块与缓存、D10 帧裁剪。接入本地端点与后台队列分类。保留原发送和草稿存储 | 新旧端四象限、重连降级、归档访问、委派变化、长文本、游标和帧测试通过。仅声明只读能力 |
| **2B　发送与控制** | 先统一 D4–D6 的身份、回执、草稿编辑版本和控制操作，再按 D3 切换显式原生发送。最后开放具备父请求校验的追问。每项单独验证后声明对应能力 | 发送资格、实际写入与回执规则一致。委派、恢复、飞书、手工草稿、取消、首次发送、表单和追问通过，原有 Tab 追问及终端输入无回归 |
| **3　共享会话组件** | 共用会话视图、输入、模型、表单、读页缓存、文本读取和乐观占位。先切换 `AgentChatPane`，在 Mac 补 Earlier、Newer、Latest | 共享行为测试通过。Tab 的终端保活、输入法、审批、已读和跨窗口模型互斥保持有效 |
| **4　迁移四个角色入口** | Mac 主面板与管理页同步迁移本地草稿，随后迁移 Mac 远端和 iOS。接入语音、短语、来源和角色动作。迁移旧测试，最后移除旧组件并更新服务说明和索引 | 两种适配器共用同一套行为测试，四个角色入口逐一验收。生产与测试均无旧类型引用，旧 Host 可读可发。记录 Mac、iOS 设备目标的编译与实际交互验证结果，区分二者 |

**迁移顺序约束。** 在管理页和主面板都接入新的草稿访问接口之前，不删除 `OrbiterService.drafts` 的现有消费者。替换本地写入时同时切换 CLI 的草稿保护，禁用旧编辑器的延迟回写。确认 `OrbieConversationView`、`OrbiePanelComposer`、`IOSOrbieChatHistory` 在生产与测试中无引用后才移除，旧端协议适配独立保留。

## 7. 回归与兼容验收

### 7.1 两个适配器共用的行为测试

同一组输入、时序和期望分别经 Tab 与角色适配器运行。能力差异显式列出预期，避免仅测试共享函数而遗漏某个入口的接线。新功能或修复至少增加一个覆盖两条路径的用例，并保留原本正确的路径作为对照。

| 场景 | 必须验证 |
| --- | --- |
| 发送和断网 | 同一 UUID 重复到达只写一次。发送成功但历史失败仍能查证。未收到回执不重发，追问未决不提前确认，取消后保留草稿 |
| 编辑、附件和恢复 | 立即重输同文、超时恢复后重输同文、改成其他内容、只改附件、重开应用、别名迁移均不误清新内容。跨会话上传不串入 |
| 历史与已读 | 翻页中发送、旧响应迟到、切换目标、旧页加载失败、回到最新页均不串页。未补全或超限正文、只读缓存、归档和不可见页面不清未读 |
| 文本和资源 | emoji、角色标记、多段回复的 UTF-16 偏移与分块摘要一致。跨页取消、跨 pane 复制顺序、并发媒体、移动端资源和首滚布局正确 |
| 交互与模型 | 历史阻塞时仍可回答，过期表单零写入。模型切换中从按钮、Return、管理页或重建后的视图均不能发送，切换结束可正常发送 |
| 请求并发 | 同一连接混合两种 text 读取，第 4 个后台读取排队时，答题或发送仍能占用剩余名额。取消、重连和不同 Host 之间互不影响 |

### 7.2 角色专属与混合版本场景

| 场景 | 必须验证 |
| --- | --- |
| 投递与恢复 | 父任务排队时失效、目录变化或恢复期间人工介入，两通道均零写入。原生丢响应不降级、不重放。普通原生显式发送不消耗终端草稿。登录失败恢复和首次文件夹信任仍受原保护 |
| 追问 | A → B → A 继续委派、收报告并汇总。A 失败时仅走原恢复链。B 失败或未确认可单独查证。两个入口对飞书、汇总、自动重试和未确认轮次均不能追问 |
| 历史与报告 | 已有关联 Tab 可见原生行。重建、恢复至新 pane、原生索引故障、失败、取消、旧附件都能访问已保存记录。父日志不变时，子任务待答、失败、恢复、完成仍更新报告。旧记录不能操作新目标 |
| 文件归属 | 同会话换目录拒绝，原会话和目录在新 pane 获验证后允许。跨角色 UUID 查正文或报告被拒绝。图片、HTML 与文件链接均覆盖 |
| 创建、迁移与多窗口 | 空 ID 合法首发，绑定后原 UUID 可查。预设首条固定 ID 与正文。迁移中断可重入，清空不回填，冲突尝试不丢。CLI 不覆盖手工草稿，本地来源仅注入一次。管理页游标独立，通知不覆盖后续手动导航 |
| 新旧端四象限 | 旧 Viewer × 旧 Host 保留基线，旧 Viewer × 新 Host 保留 v1，新 Viewer × 旧 Host 不发送新枚举，新 Viewer × 新 Host 按已协商能力工作。中途降级、换 Host 及过期响应不能沿用旧能力。飞书另验旧快照、发送、停等及验证回复 |
| 帧与分页 | 双向翻页、超大单条、超大表单、角色外层元数据及帧裁剪后无漏行、重复行、悬空文本引用或错误 unchanged。旧协议保持原有限制 |

### 7.3 优先复用的现有测试

- **共享界面与草稿**　[AgentChatPaneTests](../CtrlxPackage/Tests/CtrlxCommonTests/AgentChatPaneTests.swift)、[ChatDraftAttachmentTests](../CtrlxPackage/Tests/CtrlxCommonTests/ChatDraftAttachmentTests.swift)、[AgentChatTextReaderTests](../CtrlxPackage/Tests/CtrlxCommonTests/AgentChatTextReaderTests.swift)、[RichChatTests](../CtrlxPackage/Tests/CtrlxCommonTests/RichChatTests.swift)。将刻意区分两种渲染能力的旧断言改为共用能力加专属操作断言。
- **协议与队列**　[AgentChatProtocolTests](../CtrlxPackage/Tests/CtrlxNetworkingTests/AgentChatProtocolTests.swift)、[ConditionalReadResponseTests](../CtrlxPackage/Tests/CtrlxNetworkingTests/ConditionalReadResponseTests.swift)、[ViewerFileRequestQueueTests](../CtrlxPackage/Tests/CtrlxCommonTests/ViewerFileRequestQueueTests.swift)、[OrbieChatClientTests](../CtrlxPackage/Tests/CtrlxCommonTests/OrbieChatClientTests.swift)、[OrbieChatHostTests](../CtrlxPackage/Tests/CtrlxServerFeatureTests/OrbieChatHostTests.swift)。
- **提交与角色**　[AgentChatNativeInputTests](../CtrlxPackage/Tests/CtrlxServerFeatureTests/AgentChatNativeInputTests.swift)、[AgentChatFollowUpTests](../CtrlxPackage/Tests/CtrlxServerFeatureTests/AgentChatFollowUpTests.swift)、[OrbieDelegationTests](../CtrlxPackage/Tests/CtrlxServerFeatureTests/OrbieDelegationTests.swift)、[AgentStartupFolderTrustTests](../CtrlxPackage/Tests/CtrlxServerFeatureTests/AgentStartupFolderTrustTests.swift)、[FeishuDelegationTests](../CtrlxPackage/Tests/CtrlxServerFeatureTests/FeishuDelegationTests.swift)、[VocabularyOrbiterTaskTests](../CtrlxPackage/Tests/CtrlxServerFeatureTests/VocabularyOrbiterTaskTests.swift)。
- **旧组件消费者**　[OrbieChatReviewTests](../CtrlxPackage/Tests/CtrlxServerFeatureTests/OrbieChatReviewTests.swift)、[OrbiePanelTests](../CtrlxPackage/Tests/CtrlxServerFeatureTests/OrbiePanelTests.swift)、[OrbiePanelRedesignTests](../CtrlxPackage/Tests/CtrlxServerFeatureTests/OrbiePanelRedesignTests.swift)、[AgentMessageRecoveryTests](../CtrlxPackage/Tests/CtrlxServerFeatureTests/AgentMessageRecoveryTests.swift)、[IOSOrbieChatHistoryTests](../CtrlxPackage/Tests/CtrlxFeatureTests/IOSOrbieChatHistoryTests.swift)。保留乱序、重建、导航和输入法用例，迁移其挂载方式和断言。

---

## 8. 现有实现入口

以下路径按基线列出。新组件与字段使用第 3、4 节中的建议命名，移除旧文件须满足阶段 4 的检查条件。

- **CtrlxNetworking**
  - [AgentChat.swift](../CtrlxPackage/Sources/CtrlxNetworking/Models/AgentChat.swift)
  - [OrbieChat.swift](../CtrlxPackage/Sources/CtrlxNetworking/Models/OrbieChat.swift)
  - [RichChatMessage.swift](../CtrlxPackage/Sources/CtrlxNetworking/Models/RichChatMessage.swift)
  - [ConditionalReadResponse.swift](../CtrlxPackage/Sources/CtrlxNetworking/Models/ConditionalReadResponse.swift)
  - [CommandModels.swift](../CtrlxPackage/Sources/CtrlxNetworking/Models/CommandModels.swift)
  - [RelayTrafficClass.swift](../CtrlxPackage/Sources/CtrlxNetworking/Models/RelayTrafficClass.swift)
- **CtrlxCommon**
  - [AgentChatEndpoint.swift](../CtrlxPackage/Sources/CtrlxCommon/Models/AgentChatEndpoint.swift)
  - [OrbieChatEndpoint.swift](../CtrlxPackage/Sources/CtrlxCommon/Models/OrbieChatEndpoint.swift)
  - [AgentChatTextReader.swift](../CtrlxPackage/Sources/CtrlxCommon/Models/AgentChatTextReader.swift)
  - [AgentChatArtifactReader.swift](../CtrlxPackage/Sources/CtrlxCommon/Models/AgentChatArtifactReader.swift)
  - [AgentChatPageCache.swift](../CtrlxPackage/Sources/CtrlxCommon/Models/AgentChatPageCache.swift)
  - [AgentModelSwitches.swift](../CtrlxPackage/Sources/CtrlxCommon/Models/AgentModelSwitches.swift)（新增，从 `CtrlxServerFeature` 迁入并标准化空 `conversationID`）
  - [ChatSessionAdapter.swift](../CtrlxPackage/Sources/CtrlxCommon/Models/ChatSessionAdapter.swift)（新增，统一分页、快照与双向端点适配器）
  - [OrbieChatDrafts.swift](../CtrlxPackage/Sources/CtrlxCommon/Models/OrbieChatDrafts.swift)
  - [ViewerRelayClient.swift](../CtrlxPackage/Sources/CtrlxCommon/Services/ViewerRelayClient.swift)
  - [ViewerFileRequestQueue.swift](../CtrlxPackage/Sources/CtrlxCommon/Services/ViewerFileRequestQueue.swift)
  - [ClipboardClient.swift](../CtrlxPackage/Sources/CtrlxCommon/Services/ClipboardClient.swift)
  - [AgentChatPane.swift](../CtrlxPackage/Sources/CtrlxCommon/UI/AgentChatPane.swift)
  - [ChatConversationView.swift](../CtrlxPackage/Sources/CtrlxCommon/UI/ChatConversationView.swift)（新增，共享会话内核）
  - [OrbieChatShell.swift](../CtrlxPackage/Sources/CtrlxCommon/UI/OrbieChatShell.swift)（新增，四端角色会话共享外壳）
  - [AgentChatInputTools.swift](../CtrlxPackage/Sources/CtrlxCommon/UI/AgentChatInputTools.swift)
  - [AgentChatFormView.swift](../CtrlxPackage/Sources/CtrlxCommon/UI/AgentChatFormView.swift)
  - [RichChatConversation.swift](../CtrlxPackage/Sources/CtrlxCommon/UI/RichChatConversation.swift)
  - [AgentReplyReadModifier.swift](../CtrlxPackage/Sources/CtrlxCommon/UI/AgentReplyReadModifier.swift)
  - [ChatTextComposer.swift](../CtrlxPackage/Sources/CtrlxCommon/UI/ChatTextComposer.swift)
  - [ChatModelPicker.swift](../CtrlxPackage/Sources/CtrlxCommon/UI/ChatModelPicker.swift)
  - [AgentWorkflowTextInput.swift](../CtrlxPackage/Sources/CtrlxCommon/UI/Workflows/AgentWorkflowTextInput.swift)
  - [chat.js](../CtrlxPackage/Sources/CtrlxCommon/Resources/OrbieChat/chat.js)
  - [chat.css](../CtrlxPackage/Sources/CtrlxCommon/Resources/OrbieChat/chat.css)
- **CtrlxServerFeature**
  - [AppCoordinator+AgentChat.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+AgentChat.swift)
  - [AppCoordinator+OrbieChat.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+OrbieChat.swift)
  - [AppCoordinator+ChatQuestions.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+ChatQuestions.swift)
  - [AppCoordinator+Feishu.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+Feishu.swift)
  - [AppCoordinator+AgentInteraction.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+AgentInteraction.swift)
  - [AppCoordinator+Orbie.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+Orbie.swift)
  - [AppCoordinator+AgentRoleRecovery.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+AgentRoleRecovery.swift)
  - [AppCoordinator+AgentAutoResume.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+AgentAutoResume.swift)
  - [AppCoordinator+AgentModels.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+AgentModels.swift)
  - [AppCoordinator+WorkflowCatalog.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+WorkflowCatalog.swift)
  - [AgentMessageService.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentMessageService.swift)
  - [AgentMessageStore.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentMessageStore.swift)
  - [AgentChatHistory.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentChatHistory.swift)
  - [AgentChatIndex.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentChatIndex.swift)
  - [AgentChatIndexPage.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentChatIndexPage.swift)
  - [ChatIndexSession.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/ChatIndexSession.swift)
  - [AgentInputWriter.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentInputWriter.swift)
  - [AgentRoleRecovery.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentRoleRecovery.swift)
  - [AgentChatReadChecks.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentChatReadChecks.swift)
  - [AgentChatAttachmentStore.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentChatAttachmentStore.swift)
  - [AgentMessageAutoResume.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentMessageAutoResume.swift)
  - [OrbieService.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbieService.swift)
  - [OrbiterService.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbiterService.swift)
  - [OrbieAgentCatalog.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbieAgentCatalog.swift)
  - [AgentMessagePresentation.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Models/AgentMessagePresentation.swift)
  - [AgentModelSwitches.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Models/AgentModelSwitches.swift)
  - [OrbieStore.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbieStore.swift)
  - [OrbiterStore.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbiterStore.swift)
  - [OrbieQueryService.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbieQueryService.swift)
  - [OrbieDelegation.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbieDelegation.swift)
  - [OrbieDelegationMonitor.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbieDelegationMonitor.swift)
  - [OrbiePanelController.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbiePanelController.swift)
  - [FeishuService.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/Feishu/FeishuService.swift)
  - [AgentWorkflowInputGate.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/Workflows/AgentWorkflowInputGate.swift)
  - [AgentWorkflowBridge.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/Workflows/AgentWorkflowBridge.swift)
  - [ConnectedViewer.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Services/ConnectedViewer.swift)
  - [MacOrbieChatSupport.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MacOrbieChatSupport.swift)（新增，Mac 本地文件预览与附件加载辅助）
  - [MacOrbiePanelView.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MacOrbiePanelView.swift)
  - [MacOrbitersView.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MacOrbitersView.swift)
  - [AgentModelStatusBar.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Views/AgentModelStatusBar.swift)
  - [MacRemoteOrbieChatView.swift](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MacRemoteOrbieChatView.swift)
  - `OrbieConversationView.swift`（阶段 4 已移除）
  - `OrbiePanelComposer.swift`（阶段 4 已移除）
- **CtrlxFeature**
  - [IOSOrbieChatView.swift](../CtrlxPackage/Sources/CtrlxFeature/Views/IOSOrbieChatView.swift)
  - `IOSOrbieChatHistory.swift`（阶段 4 已移除）
  - [WindowLayoutView.swift](../CtrlxPackage/Sources/CtrlxFeature/Views/WindowLayoutView.swift)
- **CodexPluginCore**
  - [CodexNativeChatLaunch.swift](../CtrlxPackage/Sources/CodexPluginCore/CodexNativeChatLaunch.swift)
  - [CodexNativeChatClient.swift](../CtrlxPackage/Sources/CodexPluginCore/CodexNativeChatClient.swift)

---

## 9. 实施状态与验证记录

### 9.1 已完成阶段

| 阶段 | 落地内容 | 状态 |
| --- | --- | --- |
| 阶段 0 | 新增 [ChatDraftUnificationRegressionTests](../CtrlxPackage/Tests/CtrlxCommonTests/ChatDraftUnificationRegressionTests.swift) 与 [OrbieChatUnificationRegressionTests](../CtrlxPackage/Tests/CtrlxServerFeatureTests/OrbieChatUnificationRegressionTests.swift)，所有基线回归用例已移除 `withKnownIssue` 并通过 | 已完成 |
| 阶段 1 | `RichChatConversation` 默认 `plainReplies = true` 并拆出 `eagerLayoutLimit = 24`；`chat.css`/`chat.js` 放开资源卡片、并发图片与 720px HTML 预览；公开 `AgentChatArtifactReader` 并补充 `isSupported(path:html:)`；`ViewerRelayClient` 校验 `.manageOrbieChat` 的 `success == true` | 已完成 |
| 阶段 2A | 保留 `OrbieChat` v1 外壳，新增能力声明、历史源、`chat` 嵌套操作与条件读取/文件队列共享；新增 `OrbieChatNegotiation`、`OrbieChatEndpoint.local(...)` 与校验读取；补齐 `AgentMessageStore` 反向委派索引、`AgentChatHistory` 多段回复与 `delegationReports` 保留，以及 `AgentMessagePresentation.decorate` | 已完成 |
| 阶段 2B | 扩展 `ChatDrafts` 版本/归属/一次性初始草稿与幂等旧草稿迁移；`AgentInputWriter` / `AgentMessageService` 分离原生投递与 `validate` 后二次检查；`OrbieService` / `OrbiterService` 接入 `roleAvailability`、`useNativeChat`、`allowsFollowUp` 与 `LocalDraftAccess`；`AppCoordinator+OrbieChat` / `AppCoordinator+AgentChat` 共享附件/响应/中断/快照裁剪与预算控制 | 已完成 |
| 阶段 3 | 迁出 `AgentModelSwitches`；新增 `ChatPageCache`、`ChatSessionAdapter`、`ChatConversationView`、`OrbieChatShell`；解耦 `AgentChatInputTools` 并让 `ChatModelPicker` 观察共享模型切换互斥；`AgentChatConversationView` 改为 `ChatConversationView` 薄包装 | 已完成 |
| 阶段 4 | `MacOrbiePanelView`、`MacOrbitersView`、`MacRemoteOrbieChatView`、`IOSOrbieChatView` 全部迁至 `OrbieChatShell`；`AppCoordinator` 挂载 `localOrbieDrafts` 与 `OrbiePanelController.pagination`；`OrbieConversationView.swift`、`OrbiePanelComposer.swift`、`IOSOrbieChatHistory.swift` 已删除；新增双适配器参数化测试 [ChatConversationBehaviorTests](../CtrlxPackage/Tests/CtrlxCommonTests/ChatConversationBehaviorTests.swift)；同步更新 [services-reference.md](services-reference.md) 与 [README.md](README.md) | 已完成 |

### 9.2 已执行的自动化验证（编译、格式化与单元测试）

| 检查项 | 命令 | 结果 |
| --- | --- | --- |
| 脚本语法（阶段 1） | `node --check CtrlxPackage/Sources/CtrlxCommon/Resources/OrbieChat/chat.js` | 通过 |
| Swift 格式化 | `/opt/homebrew/bin/swiftformat <56 modified/added .swift files>`（以及后续单文件 `ContentView.swift`） | 通过（56 文件中格式化 14 个；`ContentView.swift` 0 变更） |
| 阶段 0–4 全量关联套件（修复 `AgentChatPaneTests` 与 UI 测试前） | `./scripts/unit-tests.sh -- --filter 'AgentChatPaneTests\|...\|VocabularyOrbiterTaskTests'`（28 个套件，含 `RichChatTests`、`ChatDraftAttachmentTests`、`AgentChatTextReaderTests`、`AgentChatEndpointTests`、`ViewerFileRequestQueueTests`、`ConditionalReadResponseTests`、`AgentChatNativeInputTests`、`AgentChatFollowUpTests`、`AgentChatHistoryTests`、`AgentStartupFolderTrustTests`、`AgentMessageRecoveryTests`、`AgentModelSwitchesTests`、`OrbieConversationTests`、`VocabularyOrbiterTaskTests`） | 其余 23 个套件通过；5 个套件失败，根因分别为 `ClipboardClient` 依赖捕获时机、打断按钮多余守卫、外层 `accessibilityIdentifier` 未设 `.accessibilityElement(children: .contain)` 与 3 处测试竞态/桩缺失 |
| 修复后重跑受影响套件 | `./scripts/unit-tests.sh -- --filter 'AgentChatPaneTests\|ChatConversationBehaviorTests\|AgentRoleResumeUITests\|OrbiePanelTests\|OrbiePanelRedesignTests\|OrbieChatReviewTests\|OrbieTests\|OrbiterTests\|OrbieManagementTests\|OrbieChatClientTests'` | `CtrlxCommonTests` 68/68（3 套件，含 `AgentChatPaneTests`）及 `AgentRoleResumeUITests`、`OrbieTests`、`OrbiterTests`、`OrbieManagementTests`、`OrbiePanelTests`、`OrbiePanelRedesignTests` 均通过；仅 `OrbieChatReviewTests` 暴露 `OrbiterService.launchOrbiter` 写入旧 `record.draft` 缺陷 |
| 最终单元测试（修复 `OrbiterService` 并完成 `swiftformat` 后） | `EXTERNAL_TOOLCHAINS_DIR=/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-v27.2.47.0.54z7Y1 ./scripts/unit-tests.sh -- --filter 'OrbieChatReviewTests\|OrbieChatUnificationRegressionTests\|OrbiterTests\|OrbieManagementTests\|OrbiePanelTests\|OrbiePanelRedesignTests\|OrbieChatHostTests\|OrbieDelegationTests\|FeishuDelegationTests\|ChatConversationBehaviorTests\|ChatDraftUnificationRegressionTests\|OrbieChatClientTests\|IOSOrbieChatHistoryTests\|AgentChatProtocolTests'` | **全部通过**（14 套件 135 个测试：`CtrlxServerFeatureTests` 98/9、`CtrlxNetworkingTests` 10/1、`CtrlxFeatureTests` 6/1、`CtrlxCommonTests` 21/3；注：`CtrlxServerFeatureTests` 含 16 条既有依赖警告，exit code 0） |
| macOS 编译检查（含 SwiftLint phase） | `EXTERNAL_TOOLCHAINS_DIR=... python3 scripts/local_build.py run -- /usr/bin/xcodebuild -workspace Ctrlx.xcworkspace -scheme CtrlxServer -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath .build-local/DerivedData/macOS -clonedSourcePackagesDirPath .build-local/SourcePackages -disablePackageRepositoryCache -onlyUsePackageVersionsFromResolvedFile -skipMacroValidation -skipPackagePluginValidation COMPILER_INDEX_STORE_ENABLE=NO INDEX_ENABLE_DATA_STORE=NO CODE_SIGNING_ALLOWED=NO build` | **BUILD SUCCEEDED**（exit code 0） |
| iOS 设备编译检查（含 Notification/Share 扩展与 SwiftLint phase） | `EXTERNAL_TOOLCHAINS_DIR=... python3 scripts/local_build.py run -- /usr/bin/xcodebuild -workspace Ctrlx.xcworkspace -scheme Ctrlx -configuration Debug -destination 'generic/platform=iOS' -derivedDataPath .build-local/DerivedData/iOS -clonedSourcePackagesDirPath .build-local/SourcePackages -disablePackageRepositoryCache -onlyUsePackageVersionsFromResolvedFile -skipMacroValidation -skipPackagePluginValidation COMPILER_INDEX_STORE_ENABLE=NO INDEX_ENABLE_DATA_STORE=NO CODE_SIGNING_ALLOWED=NO build` | **BUILD SUCCEEDED**（exit code 0） |
| 旧组件残留检查 | `rg -n 'OrbieConversationView\|OrbiePanelComposer\|IOSOrbieChatHistory' CtrlxPackage/ CtrlxServer/ Ctrlx/` | 仅剩 `IOSOrbieChatHistoryTests.swift` 第 7 行测试套件名，无生产引用 |
| Review 1 修复回归（#1–#11） | `/opt/homebrew/bin/swiftformat <17 touched .swift files>`；16 个受影响与对照套件分轮运行（含 `AgentChatPaneTests`、`ChatConversationBehaviorTests` 7/7、`OrbieChatClientTests`、`IOSOrbieChatHistoryTests` 7/7、`OrbieChatHostTests`、`OrbieChatUnificationRegressionTests`、`OrbieChatReviewTests`、`AgentChatFollowUpTests`、`AgentChatPendingMessageTests`、`OrbieDelegationTests`、`OrbiterTests`、`OrbieTests`、`OrbiePanelTests`、`OrbiePanelRedesignTests`、`AgentRoleResumeUITests`、`FeishuDelegationTests`）；macOS 与 iOS 设备 Debug 编译 | **全部通过**（`CtrlxServer` 与 `Ctrlx` `generic/platform=iOS` 均 `BUILD SUCCEEDED`；`git diff --check CtrlxPackage/` 无异常） |
| Review 2 修复回归（#2、#4、#6、#7、#10、#12、#13） | `/opt/homebrew/bin/swiftformat`（7 个改动 `.swift` 文件）；首轮 12 个套件（`CtrlxServerFeatureTests` 8 套件 79 用例、`IOSOrbieChatHistoryTests` 7 用例、`OrbieChatClientTests`、`ChatConversationBehaviorTests`、`AgentChatPaneTests`）后修正 2 处（Agent Tab 回执免受 `verified` 门控与测试周期轮询断言），再重跑 `ChatConversationBehaviorTests`、`OrbieChatClientTests` 与 4 项 `AgentChatPaneTests` 回执用例（28 用例）；macOS `CtrlxServer`（2m2s）与 iOS 设备 `Ctrlx` `generic/platform=iOS`（1m2s）Debug 编译 | **全部通过**（两轮合并覆盖 12 套件均通过，`CtrlxServer` 与 `Ctrlx` 均 `BUILD SUCCEEDED`；`git diff --check CtrlxPackage/` 无异常） |
| Review 3 修复回归（#7、#14） | `/opt/homebrew/bin/swiftformat`（7 个改动 `.swift` 文件，0 变更）；8 套件 91 用例一次通过（`CtrlxServerFeatureTests` 53/4：`OrbieChatHostTests`、`OrbiePanelTests`、`OrbiePanelRedesignTests`、`OrbieChatReviewTests`；`CtrlxFeatureTests` 7/1：`IOSOrbieChatHistoryTests`；`CtrlxCommonTests` 31/3：`OrbieChatClientTests`、`ChatConversationBehaviorTests` 及 `AgentChatPaneTests` 4 项回执用例）；macOS `CtrlxServer`（1m28s）与 iOS 设备 `Ctrlx` `generic/platform=iOS`（58s）Debug 编译 | **全部通过**（91/91 一次通过，`CtrlxServer` 与 `Ctrlx` 均 `BUILD SUCCEEDED`；`git diff --check` 无异常） |
| Review 4 修复回归（#7 Mac 菜单在途翻页） | `/opt/homebrew/bin/swiftformat`（5 个改动 `.swift` 文件，0 变更）；6 套件回归（`ChatConversationBehaviorTests`、`OrbieChatClientTests`、`IOSOrbieChatHistoryTests`、`OrbieChatReviewTests`、`OrbiePanelTests`、`OrbiePanelRedesignTests`；后者并发弹窗偶发抖动后单独重跑 12/12 通过）；macOS `CtrlxServer`（1m29s）与 iOS 设备 `Ctrlx` `generic/platform=iOS`（48s）Debug 编译 | **全部通过**（6 套件合并 69/69 通过，`CtrlxServer` 与 `Ctrlx` 均 `BUILD SUCCEEDED`；`git diff --check` 无异常） |

### 9.3 未执行的验收项

- **真实配对主机（新旧版本混连）与 Relay 端到端交互**：未启动独立签名 App 对真实 Mac Host / Mac Viewer / 旧版 v1 Host 进行在线交互、断线重连、原生问答、忙态追问与飞书联调。
- **iOS 真机交互验收**：未安装到物理 iPhone 验证下拉加载、附件/拍照、语音输入、模型切换器弹窗、720px HTML 预览及 `ChatResourcePresentationKey` 防下滑关闭手势（`CODE_SIGNING_ALLOWED=NO` 仅覆盖编译与资源校验）。
- **iOS Simulator 构建**：按仓库 `AGENTS.md` 约定，未额外执行 iOS Simulator 编译，改用 `generic/platform=iOS` 设备编译校验。
- **`swiftformat` 后的非核心套件重跑**：`AgentChatPaneTests`、`RichChatTests` 等其余 16 个套件已在 `OrbiterService.swift` 1 行修复及 `swiftformat` 之前通过；最终一轮仅重跑直接受影响的 14 个套件（所有测试目标均已完整重编）。
