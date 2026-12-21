# Agent Session 控制面升级技术方案：Tab 会话重命名与 Model / Effort 切换

- **状态**：已实施（v1.5，Phase 0、Phase 1 与 Phase 2［OpenCode / Antigravity］已在 `control-plane` 分支落地并完成回归与真机 Codex 隔离验收）
- **日期**：2026-12-21
- **源码核对基线**：`84095227`
- **适用范围**：CtrlX macOS Host（`CtrlxServerFeature`）、iOS / macOS Viewer（`CtrlxFeature` / `CtrlxCommon`）、跨端协议层（`CtrlxNetworking`）、插件协议层（`CtrlxPluginProtocol`）、各 Agent 插件核与 Sidecar 桥接（`CodexPluginCore`［含 `codex` / `traex`］、`ClaudeCodePluginCore`、`AntigravityPluginCore`、`OpenCodePluginCore`、`PiPluginCore`）

> **核心目标**：通过**更可靠的原生带外控制能力（Out-of-Band Control Plane）**提升 Tab 自动同步会话名与 Model / Reasoning Effort 切换的成功率，确保**用户看到的目标会话能从 Host 发布、Viewer 捕获、协议传输一直保留到实际写入**；同时严守身份校验、原子并发与 Workflow 授权、标题新鲜度、不确定写入禁降级及 Session-only 写入边界，并将 Tab 改名与 Agent 会话改名解耦为非阻塞交互。

---

## 1. 问题背景与现状根因剖析

### 1.1 典型日常报错现象

用户在以下高频操作中容易遇到弹窗报错或控件不可用：

1. **双击 Tab 重命名（同步 Agent Session 名称）**
   - 弹出模态框 `Terminal Error`：
     - `Tab renamed. The active Agent conversation could not be verified. Try saving the title again when the Agent is ready.`
     - `Tab renamed. The Agent conversation or terminal changed, or its identity is unverified. Reopen the current tab's menu.`
     - `Tab renamed. Save the title again when the Agent is idle and its input is empty.`
     - `Tab renamed. The active Agent or terminal input changed. Save the title again when it is ready.`
2. **快捷栏 / 面板 / Agent Chat / Orbie 切换 Model 或 Reasoning Effort**
   - 弹出 `Model Change Failed` 或长期提示不可切换：
     - `Wait for the Agent to finish before switching models.`
     - `Switch models when the Agent is idle and its input is empty.`
     - `The terminal input changed. Nothing was sent.`
     - `The Agent did not confirm the model change. Check its terminal before trying again.`
     - `The active conversation changed. Reopen its model controls.` / `Model controls are refreshing. Try again shortly.`

### 1.2 现状调用链与失败路径

```mermaid
flowchart TD
    A["用户操作: 双击 Tab 改名 / 点击 Model 或 Effort"] --> B["Host AppCoordinator"]
    B --> C{"校验会话身份与并发锁"}
    C -->|"Tab 重命名: AgentForkSource(pane) == nil"| E1["报错: active Agent conversation could not be verified"]
    C -->|"captureAgentForkIdentity 失败 / 会话身份未就绪"| E2["报错: conversation changed / unverified"]
    C -->|"并发写 / 写进行中新进读撞上 agentModelRequests"| E3["报错: Model controls are refreshing"]
    C -->|"通过身份校验"| D{"强校验空闲与空输入框"}
    D -->|"Agent 正在 working / 有草稿 / 窄屏截断 / 样式变动"| E4["报错: idle and input empty"]
    D -->|"通过"| F["tmux if-shell 光标/尺寸锁 (仅改名含 pane_active) + send-keys"]
    F -->|"双击/聚焦重绘导致 cursor_x/y 或尺寸变化"| E5["返回 ctrlx-model-input-changed 报错"]
    F -->|"按键送达 TUI"| G["轮询 capture-pane 抓取菜单/状态行/ANSI 高亮确认"]
    G -->|"超时 / 状态栏隐藏 / 多步菜单失步"| E6["报错: did not confirm / dialog could not be verified"]
```

### 1.3 四大结构性根因（源码定位）

| 序号 | 根因分类 | 源码位置 | 具体机制与触发场景 |
| :--- | :--- | :--- | :--- |
| **R1** | **核心架构错配：控制面走终端数据面** | `CtrlxPluginProtocol/AgentSessionRenaming.swift`、`AgentModelProviding.swift` | 协议层把改名写死为 `inline`/`dialog` 终端命令，把切模型写死为 `AgentModelTerminal`（抓屏 + 敲键盘）。即便 Agent 原生提供结构化 RPC/SDK/HTTP 控制接口，也必须走 PTY 键盘注入。 |
| **R2** | **会话身份发布与前提错配（截图报错直接来源）** | `AppCoordinator+AgentTabRename.swift` (L35–38, L62)、`AgentFork.swift` (L53–68)、`AppCoordinator+AgentRestart.swift` (L73–110)、`AppCoordinator+AgentModels.swift` (L34–40, L77)、`RelayMessages.swift` (L31–45, L651) | Tab 重命名复用了为 **Fork / Resume 历史文件** 设计的 `AgentForkSource` + `captureAgentForkIdentity`，依赖 `pane.claudeSessionID` 已落盘且命中 `agent-session-identities.json`。首轮前 Codex 0.179.0 虽然已在 `native_chat` binding 中拥有可用原生 Thread ID，但尚无 rollout 文件与 Hook 回调，`pane.claudeSessionID` 为空——既导致 Viewer 拿不到可捕获的原生会话目标，也会直接触发截图报错并被 `handleAgentModels` (L38, L77) 的旧比较拦截。 |
| **R3** | **TUI 屏抓与多步按键编排的固有脆弱性** | `AgentWorkflowComposerInspection.swift` (L148–334)、`AgentModelTmuxSubmission.swift` (L28–55)、`ClaudeCodePluginCore+Models.swift` (L83–127)、`OpenCodeModelPicker.swift` | 走终端注入必须严格要求 Agent 空闲且输入框为空，无法支持工作态或有草稿时操作；重命名与切模型均未复用 `settledCapture`，聚焦/Fit 重绘易触发 `cursor_x/y` 或尺寸变化导致 `ctrlx-model-input-changed`；窄屏/隐藏状态栏会导致底部状态行回读失效；OpenCode 需逐帧解析 ANSI 粗体与背景色，Claude Code 需多步菜单按键及二次打开回读验证。 |
| **R4** | **端到端目标透传、能力门控、超时与 UX 缺口** | `CommandModels.swift` (L864–879)、`AgentModelControls.swift` (L28–67)、`AgentChat.swift` (L83)、`OrbieChat.swift` (L42, L68)、`AgentChatEndpoint.swift` (L84–105)、`OrbieChatEndpoint.swift` (L124–160)、`ChatSessionAdapter.swift` (L308–398, L742, L1218, L1226)、`ChatConversationView.swift` (L871–882)、`AppCoordinator+Workflows.swift` (L80–88)、`ViewerRelayClient.swift` (L621)、`MainViewModifiers.swift` (L153) | ① `SetWindowName`、`AgentModelControls`、`ManageAgentChat`、`ManageOrbieChat`（含两个 Endpoint 构造点）及 Workflow `loadModels → configureModel` 链路缺少完整的原始原生会话目标透传；② `AgentModelSnapshot` 缺少原生能力位与 `allowsSwitchWhileWorking`，且 Mac/iOS 状态栏、`ChatConversationView` 外层 `modelButton`、Agent Chat / Orbie (`messages.availability`) 在工作态一律拦截，且终端模型路径仅查 `openForm` 未覆盖 `pendingQuestionIDs`（`needsHumanResponse`）；③ Viewer 默认命令超时（15s）短于现有 Native Chat helper 超时（20s）；④ Tab 改名已成功但附属同步失败却弹 `Terminal Error` 模态弹窗。 |

> **现状核验说明（经源码、单测与 tmux 语义确认）**：
> - `AgentModelReadRequests.waitForRead`（`AgentModelReadRequests.swift` L19–28，回归测试 `AgentModelReadRequestsTests.switchDuringRead`）已让写请求等待当前静默读完成，而非直接撞锁；`sharedRead` 亦要求单读者取消不中断共享读。因此本方案**不预设读取消/写抢占或轮询调度重写**，待复现真实竞态或延迟瓶颈后再按数据决策。
> - tmux 的 `#{pane_active}` 表示“该 pane 是否为所属窗口的活动窗格”，与 `#{window_active}`（窗口是否为会话前台 Tab）含义不同。隔离 tmux 3.7b 已实测后台窗口可同时满足 `window_active=0` 与 `pane_active=1`，因此无需放宽改名路径已有的 `#{pane_active}` 守卫；同时需如实注意：**现有 TUI 模型路径尚未启用 `#{pane_active}`**（`AgentModelTmuxSubmission.commands` 未传 `activeWindow`，后续 `sendAgentModelKeys` 仅走 `WorkspaceTerminalInputGuard` 校验 `paneID`），需按调用方作用域补齐（见 §4.1.4）。

---

## 2. 设计原则与安全不变量

### 2.1 严格遵循身份分层与四态会话模型

依据 `docs/agent-identity.md` 与 `AGENTS.md`，进程实例归属（`AgentProcessBinding`）、实时控制目标（`PaneState.agentControlTarget`）与历史 Fork 身份（`PaneState.claudeSessionID` / `AgentForkSource`）各自保持独立契约；同时，**绝不能将 `conversationID == nil` 笼统视作“首次启动待水合”**：

- 同一进程执行 `/new`、`/resume`、`/fork` 或 `thread/unsubscribe` 时，`native_chat.py`（L199–210, L234–235）与 `MirrorWindowManager.swift`（L1139–1144, L1256–1261）都会将 `conversationID` 置空后再写入新 UUID；
- 经实测核验：当前 `native_chat.py` 的 `unverified` 仅存在于内存对象 `Selection`，未对外发布到 binding JSON，导致**首次启动前与 `/resume` 切换期间落盘的 binding JSON 完全相同（`"conversationID": null`）**；
- `CodexProcessSessionReader.navigationSessionIDAtLaunch() == ""` 仅能证明当前未发现可写 rollout 文件句柄，**不能证明该进程从未创建过会话**。

#### 2.1.1 四态会话身份模型与严格判定证据

控制面必须显式区分以下 4 种状态，**缺少可信首次启动历史证据一律按 `unknown` 处理**：

| 状态 | 权威判定证据 | 允许的控制操作 |
| :--- | :--- | :--- |
| **`verified(id)`** | 已通过原生控制通道（如 `native_chat.py` `selectionState == "verified"` 且 `conversationID == id`）、已鉴权 Hook 或原生锁句柄验证的当前会话 ID。**Host 将已验证目标同步发布到 `PaneState.agentControlTarget`（与 `claudeSessionID` / Fork 解耦），原生路径以已验证的 native binding 为权威来源，不要求 `pane.claudeSessionID` 先有 rollout 文件。** | 允许执行 Native Control（需匹配请求携带的原始目标会话 ID）与 TUI 降级通道。 |
| **`initialUnbound`** | **仅当存在可信且单调的首次启动标记**时成立：例如 `native_chat.py` 对外发布的 `selectionState == "initial"` **且** 单调字段 `hasHadConversation == false`（`selectionEpoch == 0`）。**一旦该进程发生过任何会话绑定、切换或 `thread/unsubscribe`，首次启动资格永久失效。** | Phase 0 不依赖等待、直接保守返回未就绪；Phase 1 允许针对具备该可信标记的会话做短时有界等待（≤ 3s）。 |
| **`switching`** | 同一进程正在切换会话（如 `native_chat.py` 对外发布 `selectionState == "switching"` 或 `selectionState == "unverified"`，或观测到 `/new` / `/resume` / `thread/unsubscribe` 进行中）。`PaneState.agentControlTarget` 立即清空。 | **Phase 0 起一律拒绝自动写入与自动补全**；Tab 改名仅保存 Tab 名称，Model 写请求拒绝。 |
| **`unknown`** | 身份未知、证据歧义、或缺少可信首次启动历史证据（例如普通进程扫描未建立归属、非 `native_chat` 进程无 rollout 文件、Host 重启后未恢复身份）。`PaneState.agentControlTarget` 为 `nil`。 | **Phase 0 起一律拒绝原生写入与自动 `nil → validID` 补全**；Tab 改名仅保存 Tab 名称；任何入口不得将缺失 `conversationID` 的 Model 快照视作可写快照。 |

#### 2.1.2 共享 `PluginResponseContext` 红线

- **禁止放宽共享 `PluginResponseContext`**（`CtrlxPackage/Sources/CtrlxServerFeature/Plugins/PluginResponseContext.swift`）。该结构同时守护权限审批、YOLO 自动批准、提问回答、Agent Chat 响应与 Sidecar RPC 路由（`AppCoordinator.swift` L2654、`AppCoordinator+ChatQuestions.swift` L15、`AppCoordinator+AgentChat.swift` L255、`SidecarPluginCore.swift`）。
- 四态身份判定与原生绑定解析仅在会话控制面内部执行，不改动 `PluginResponseContext.validate` 的严格等值约束。

#### 2.1.3 按操作类型划分的身份边界（Native 与 TUI 口径严格一致）

| 操作类型 | 必须验证的身份边界 | 无法证明原始会话时的行为 |
| :--- | :--- | :--- |
| **Tmux Tab 重命名** | `WorkspacePaneIdentity`（window 级） | 与 Agent 会话解耦，永远独立完成窗口改名。 |
| **附属 Agent 会话重命名（Native & TUI）** | `AgentProcessBinding` + 请求捕获的原始 `AgentSessionControlTarget`（`workspacePane`、`pluginID`、`runtimeID`、`conversationID`）+ 当前为 `.verified(target.conversationID)` + 标题新鲜度校验（见 §4.3.3）；Native 通道额外要求对端鉴权（`LOCAL_PEERPID` / `0600` / CSRF） | `expectedAgentTarget == nil`（无论来自旧端还是在 shell / 未验证状态下打开编辑框）或当前会话不匹配原始目标时，**一律仅改 Tab 名、零 RPC 且零终端按键写入**。 |
| **Model / Effort 写入（Native & TUI，全入口）** | `AgentProcessBinding` + 请求捕获并透传的原始 `expectedConversationID` + 当前为 `.verified(expectedConversationID)` + `expectedSelection` + 并发串行与原子授权边界 | **无法证明原始会话（`expectedConversationID == nil` 或不匹配）时，Native 与 TUI 两条写路径均拒绝**（零 RPC、零终端按键写入）；旧端保留只读查看能力并提示升级。 |
| **Fork / Exit & Resume** | 保持现有完整 `AgentForkSource` + `AgentSessionIdentity`（继续使用 `PaneState.claudeSessionID`） | 不做任何放松。 |

### 2.2 必须坚守的安全与正确性不变量

1. **端到端原始目标贯通**：用户打开改名框、读取模型快照、在 Agent Chat / Orbie 选模型、或 Workflow 准备阶段所见的原始原生会话 ID，必须完整传递到最终写入点复核，**严禁用执行时现读的当前会话替代原始目标**。
2. **绝不把斜杠命令误发为模型 Prompt**：TUI 降级通道必须验证前台进程、非 copy-mode 与原生空 composer（窗口活动窗格调用方同步校验 `#{pane_active}`），绝不清空或覆写用户草稿。
3. **绝不持久化全局模型默认配置**：严格保持 **Session-only** 语义（Codex 使用 `thread/settings/update` 而非 `config/value/write`；Claude Code 继续用 `/model` 菜单 `'s'` 键而非 `Enter`）。
4. **不确定写入严禁降级重放**：原生通道超时、连接中断或结果未知（`uncertain`）时，**只允许通过原生只读接口回读确认**，严禁自动降级到 TUI 重放斜杠命令或按键。
5. **未回读不得虚报已确认**：`.applied` 仅保留给经过权威回读确认的写入；TUI inline `/rename` 仅确认送达 PTY、无回读证据时返回 `.sent`，不得宣称 `.applied`。
6. **严守并发锁序、标题新鲜度与原子授权边界**：Workflow 原生配置写必须嵌套在 `gate.perform(claim) { authorization.performConfiguration(launch) }` 内；普通用户写的 `workflowAgents` 占用检查必须同锁原子执行；全局严格遵守 **`AgentWorkflowInputGate` → `ConfigWriteLock` → 同步叶锁** 的单向获取顺序（严禁持有 `ConfigWriteLock` 等待输入队列）；连续改名必须通过窗口改名版本与 live 标题校验防止旧标题覆盖新标题。
7. **保留权威原生回读与统一 `needsHumanResponse` 阻断**：Claude Code 保留二次打开 `/model` 核对 `✔`（禁用上轮 OTLP 或提交前焦点替代）；Host 快照、最终写入前与 Mac/iOS/Chat 前端统一以 `agentSession.needsHumanResponse`（覆盖 `openForm != nil` 与工作中未答 `pendingQuestionIDs`）拦截待人工响应态，且前端一律尊重 `snapshot.unavailableReason`。
8. **私有控制通道零越权**：所有本机控制 socket 位于当前用户 `0700` 目录、权限 `0600`，校验 `LOCAL_PEERPID` 与内核 `runtimeID`；凭证/CSRF Token 仅驻留内存，不落盘、不进日志、不发给 Viewer。
9. **明确不做（Non-Goals）**：
   - 不引入长时后台静默排队向终端注入斜杠命令的延迟重放机制（已取消通用 15 分钟 TUI 延迟重放）；
   - 不对无法提供原始会话绑定的旧端开放模型写路径（或若产品另行决定保留旧端无目标 TUI 写入，则须单独立项记录同模型 A→B 残余风险，不得宣称“杜绝旧端跨会话误写”）；
   - 不直接改写各 Agent 正在写入的原生 JSONL / SQLite 文件；
   - 不改动 Relay 协议与转发逻辑；
   - 不引入 ViewModel（严格遵循 SwiftUI MV + `@Observable` + `@DependencyClient` + Swift Concurrency，零 GCD）。

---

## 3. 总体目标架构

```mermaid
flowchart LR
    subgraph UI["Mac / iOS Client (MV)"]
        TabRename["双击 Tab / 菜单重命名\n(捕获 PaneState.agentControlTarget + 非阻塞提示 + 纯同步重试)"]
        ModelBar["AgentModelStatusBar / iOS Model Panel\nChatConversationView + ChatModelPicker / Agent Chat / Orbie\n(工作态能力门控 + 保留非忙碌阻断 + 透传原始会话 ID)"]
    end

    subgraph Wire["CtrlxNetworking (跨端模型，单向依赖无环)"]
        WireTypes["PaneState.agentControlTarget / AgentSessionControlTarget\nAgentControlTransport / AgentSessionRenameFeedback / SyncAgentSessionTitle\nAgentModelSnapshot / AgentModelControls / ManageAgentChat / ManageOrbieChat 扩展"]
    end

    subgraph Host["Host Control Plane (AppCoordinator + Workflow)"]
        RenameCoord["Tab & Session Rename 协调\n(Tab 与 Agent 解耦 + 原始目标强校验 + 窗口改名版本新鲜度校验)"]
        ModelCoord["Model / Effort 协调\n(保留 AgentModelReadRequests + 同会话配置写串行\n+ 嵌套原子 gate.perform / performConfiguration\n+ Native & TUI 均拒绝无目标写入 + Workflow Prepared 透传)"]
    end

    subgraph Proto["CtrlxPluginProtocol (依赖 CtrlxNetworking)"]
        RenameProto["AgentSessionRenaming\n(7 态结果: applied / sent / unsupported / notSent / deferred / rejected / uncertain)"]
        ModelProto["AgentModelProviding\n(仅发送前不可用降级 TUI，uncertain 禁降级)"]
    end

    subgraph Native["通道 A: Native Out-of-Band Control"]
        CodexRPC["Codex (distribution == .codex)\n复用 native_chat.py app-server RPC\n(发布单调 selectionState -> PaneState.agentControlTarget)"]
        OpenCodeCtl["OpenCode (Phase 2)\nctrlx.js 私有控制 Socket -> SDK client"]
        PiCtl["Pi (Phase 2)\nctrlx.ts 私有控制 Socket -> ExtensionAPI"]
        AgyHTTP["Antigravity (Phase 2)\n本机 LS ConversationService HTTP"]
    end

    subgraph Fallback["通道 B: TUI Fallback (Traex / Claude Code / 旧版 CLI)"]
        TUIGuard["AgentProcessBinding + 原始会话目标校验 + settledCapture\n+ 窗口级调用补齐 #{pane_active} + 仅首步零写入有限重试\n+ 保留原生回读验证"]
    end

    TabRename --> Wire
    ModelBar --> Wire
    Wire --> RenameCoord
    Wire --> ModelCoord
    RenameCoord --> RenameProto
    ModelCoord --> ModelProto

    RenameProto -->|"优先"| Native
    ModelProto -->|"优先"| Native
    RenameProto -->|"仅发送前不可用降级"| Fallback
    ModelProto -->|"仅发送前不可用降级"| Fallback
```

---

## 4. 详细设计

### 4.1 模块归属、协议契约与写入结果语义

#### 4.1.1 SPM 模块依赖方向与类型归属（无循环依赖）

当前 `CtrlxPackage/Package.swift`（L332–346）的依赖方向严格为：

```text
CtrlxPluginProtocol ──▶ CtrlxNetworking ──▶ CtrlxEncryption / Crypto (Linux + Apple 跨平台)
```

所有跨端编解码类型统一定义在 `CtrlxNetworking`（纯 `Foundation`，不影响 Linux Relay 构建图），由 `CtrlxPluginProtocol` 与各端直接引用：

- **定义在 `CtrlxNetworking`**：
  - `AgentControlTransport`（`.nativeControl` / `.terminalCommand`）
  - `AgentSessionControlTarget`（统一表示已验证的实时控制目标：`workspacePane`、`pluginID`、`runtimeID`、`conversationID`，同时用于 `PaneState.agentControlTarget`、`SetWindowName.expectedAgentTarget` 与 `SyncAgentSessionTitle.target`）
  - `AgentSessionRenameFeedback`（含 7 态 `Outcome`、`message`、`canRetry`）
  - `SyncAgentSessionTitle`（纯同步手动重试命令，绝不调用 `tmux rename-window`）
  - `PaneState.agentControlTarget`、`AgentModelSnapshot`、`AgentModelControls`、`SetWindowName`、`ManageAgentChat`、`ManageOrbieChat`、`SessionStateMessage`、`CommandResponseMessage` 的向后兼容可选字段
- **定义在 `CtrlxPluginProtocol`**（`import CtrlxNetworking`）：
  - `AgentConversationIdentityState`
  - `AgentSessionControlContext`
  - `AgentControlWriteOutcome<Value>`
  - `AgentControlBeforeWrite`
  - `AgentNativeModelState`
  - `AgentSessionRenaming`、`AgentModelProviding` 扩展方法

#### 4.1.2 身份状态与统一写入结果语义（区分 `applied` 与 `sent`）

```swift
// CtrlxPluginProtocol
public enum AgentConversationIdentityState: Sendable, Equatable {
    /// 具备可信、单调的首次启动证据（从未建立或切换过会话）
    case initialUnbound
    /// 同一进程正在 /new、/resume、/fork 或 thread/unsubscribe 切换会话
    case switching
    /// 身份未知、证据歧义或缺少首次启动历史证据
    case unknown
    /// 已验证的当前原生会话 ID（原生通道优先取已验证 native binding）
    case verified(String)
}

public struct AgentSessionControlContext: Sendable, Equatable {
    public let paneID: String
    public let workspacePane: WorkspacePaneIdentity
    public let pluginID: String
    public let processID: String
    public let runtimeID: String
    public let identityState: AgentConversationIdentityState
    public let workingDirectory: String
}

public enum AgentControlWriteOutcome<Value: Sendable & Equatable>: Sendable, Equatable {
    /// 已写入且通过权威原生回读确认生效（如 Codex thread/read 确认 name / model / effort）
    case applied(Value)
    /// 命令已安全送达终端，但该 TUI 路径无权威回读手段（如 TUI inline /rename），不得宣称已回读确认
    case sent(Value)
    /// 当前插件、发行版（如 Traex）或运行中 CLI 能力位不支持该原生控制
    case unsupported(reason: String)
    /// 在任何写入发出前即中止（身份变化、标题过期、前置校验失败、无原生通道或授权撤销），保证零副作用
    case notSent(reason: String, fallbackEligible: Bool = false)
    /// 暂未就绪（如忙碌/草稿/短时启动等待超时），保留 Tab 名称并可在已捕获原始目标时由用户手动重试
    case deferred(reason: String, canRetry: Bool)
    /// 对端原生服务明确拒绝（参数非法、目标 thread 未加载、策略拒绝），未改变状态
    case rejected(reason: String)
    /// 写入已发出但超时、连接中断、取消或回读失败，无法确认对端是否已应用
    case uncertain(reason: String)
}
```

**降级与重试严格状态转移表**：

| 写入结果 | 是否允许自动降级 TUI | 允许的后续动作 |
| :--- | :--- | :--- |
| **`applied`** | 否（已权威确认） | 更新展示缓存与客户端状态。 |
| **`sent`** | 否（已发送至 PTY） | 仅用于无回读能力的 TUI inline `/rename`；不报错、不重放，也不伪造“已回读确认”状态。 |
| **`unsupported`** | **允许**（仅当该插件支持对应 TUI 路径且已验证原始会话目标；例如 Traex 模型切换仍拒绝内联命令） | 进入 TUI 降级路径，或提示不支持原因。 |
| **`notSent`** | **仅当 `fallbackEligible == true`**（即尚未发包、仅因原生通道未建立/未启用，且原始目标已验证）才允许；因原始目标缺失/变更、标题过期、Workflow 授权撤销或 `expectedSelection` 冲突导致的 `notSent` **禁止降级** | 直接返回明确失败或非阻塞提示。 |
| **`deferred`** | **否** | Tab 改名保留新名称并展示非阻塞轻提示；仅当 `canRetry == true`（已捕获原始 `AgentSessionControlTarget`）时展示手动“重试同步”按钮；Phase 1 可仅对可信 `initialUnbound` 做有界短时等待。 |
| **`rejected`** | **否** | 直接回报原生拒绝原因，不重放、不降级。 |
| **`uncertain`** | **严禁自动降级到 TUI 重放** | 仅允许调用只读原生接口（如 `thread/read`）做有限回读确认；若回读证明与目标一致可转归 `applied`，否则原样回报 `uncertain` 提示用户核查。 |

#### 4.1.3 插件协议签名

```swift
// CtrlxPluginProtocol
public typealias AgentControlBeforeWrite = @MainActor @Sendable (@Sendable () throws -> Void) throws -> Void

public protocol AgentSessionRenaming: AgentWorkflowProviding {
    nonisolated var sessionRenameCommand: AgentSessionRenameCommand { get }
    /// 返回的 Value 为确认的新标题 String
    func renameSessionNative(
        _ title: String,
        context: AgentSessionControlContext,
        beforeWrite: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<String>
}

public struct AgentNativeModelState: Sendable, Equatable {
    public let models: [AgentModelOption]
    public let selection: AgentModelSelection?
    public let conversationID: String
    public let allowsSwitchWhileWorking: Bool
}

public protocol AgentModelProviding: PluginCore {
    // 既有 TUI 方法全部保留作为兼容与降级实现...

    func readNativeModels(
        _ context: AgentSessionControlContext,
        forceRefresh: Bool
    ) async throws -> AgentNativeModelState?

    func selectModelNative(
        _ selection: AgentModelSelection,
        expectedSelection: AgentModelSelection?,
        context: AgentSessionControlContext,
        beforeWrite: @escaping AgentControlBeforeWrite
    ) async -> AgentControlWriteOutcome<AgentModelSelection>
}
```

#### 4.1.4 并发锁序、嵌套原子 Workflow 授权、待答问题阻断、标题新鲜度与 Helper 在途边界

原生通道仅解除终端数据面限制（无需 Agent 空闲、无需输入框为空、无需进入终端人类键入排队），但**必须以与现有 TUI 路径同等的原子性保留控制面安全边界**：

1. **同会话配置写串行化与全局锁顺序不变量（防 AB-BA 死锁）**：
   - Host 按 `paneID` 维护专用的**配置写串行锁 `ConfigWriteLock`**（不阻塞终端打字，但严格串行化同一会话的所有配置写：本地 Mac、远程 Viewer、Chat/Orbie、Workflow 的 model/effort 与 rename 写入）。
   - **严格三层锁获取顺序**：
     ```text
     AgentWorkflowInputGate (外层异步队列) ──▶ ConfigWriteLock (内层异步串行) ──▶ gate 内部 OSAllocatedUnfairLock (同步叶锁)
     ```
   - **核心铁律**：`AgentInputWriter`（L113, L141–145）会先占 `gate.workflow` 再调用 `configureModel`（获取 `ConfigWriteLock`）。因此**严禁任何路径在持有 `ConfigWriteLock` 期间等待 `AgentWorkflowInputGate`（`gate.human` / `gate.workflow`）**：
     - 原生路径仅在明确 `.unsupported` 或确认零写入且 `fallbackEligible == true` 的 `.notSent` 时转入 TUI：
       - **若存在 `workflowInput`**（已在 `AgentInputWriter.write` 外层持有 `gate.workflow(claim)`）：**直接复用已持有的外层输入队列、原 `claim` 与 `authorization` 在队列内完成 TUI 降级**，严禁在同一窗格再次调用 `gate.human` 或 `gate.workflow`（避免自死锁）；
       - **未持有输入队列的外部调用方**：**必须先释放 `ConfigWriteLock`**，再进入 `gate.human`（其中**自动改名与 `SyncAgentSessionTitle` 纯同步手动重试须显式传入 `editsInput: false`**，不递增窗格 `generation`；手动 TUI 模型切换与真实人工键入沿用默认 `editsInput: true`），在输入队列内重新获取 `ConfigWriteLock`；
       - 所有降级分支在最终提交前均按操作类型完整复核身份、标题新鲜度（§4.3.3）或 `expectedSelection`、`needsHumanResponse` 与授权（或遇占用冲突直接返回 `.notSent`）。
2. **`expectedSelection`、原始目标与 `needsHumanResponse` 联合校验**：
   - 拿到 `ConfigWriteLock` 后、进入写入之前及 `beforeWrite` 发射前，必须同时校验：① 当前已验证会话 ID 等于原始 `expectedConversationID`；② 当前选型匹配 `expectedSelection`；③ **`pane.agentSession?.needsHumanResponse != true`**（统一覆盖 `state.openForm != nil` 与工作态下未答 `pendingQuestionIDs` 非空，防止打开选择器后新增工具问题仍被放行）。任一不符返回 `.notSent(..., fallbackEligible: false)`。
   - **Workflow 路径**：`AgentWorkflowTerminalTransport` 在 `prepare` 阶段保存 `loadModels` 返回快照中的原始 `(conversationID, expectedSelection, runtimeID)`，在 `write` 阶段传入 `configureModel` 复核（详见 §5.1.4），不得用执行时现读的当前会话替代原始目标。
3. **标题新鲜度校验（防止并发连续改名时旧标题覆盖新标题）**：
   - 首次自动同步与手动重试共用同一校验：Host 维护按窗口 UUID 的单调改名版本号 `windowRenameRevision[windowUUID]: UInt64`（在 `tmux rename-window` 提交成功后同步递增）。
   - 在取得 `ConfigWriteLock` 后、以及 `beforeWrite` 发射写入前（降级 TUI 时在重新获取锁后再次复核），检查 **① 当前 `windowRenameRevision[windowUUID]` 未前进（对首次自动同步）** 且 **② 当前 tmux 窗口名仍等于本次提交的标题**；若已落后于更新的改名，直接跳过写入返回过期 `.notSent`。
4. **嵌套原子 Workflow 授权与普通用户占用拦截（消除 TOCTOU 竞态）**：
   - **Workflow 配置写入（`workflowInput != nil`）**：严禁将 `gate.validate` 与 `performConfiguration` 拆成先后两步；必须严格沿用 `AppCoordinator+AgentModels.swift`（L240–246, L302–307）的**嵌套原子模式**：
     ```swift
     try gate.perform(workflowInput.claim) {
         try workflowInput.authorization.performConfiguration(launch)
     }
     ```
   - **普通用户原生配置写入（`workflowInput == nil`）**：在 `AgentWorkflowInputGate` 新增原子辅助方法 `performNativeControl(agentID:paneID:write:)`（对齐现有 `performChatNavigation` L43–54），在 `state.withLockUnchecked` 同步叶锁内检查 `!state.workflowAgents.contains(agentID)`、`state.restarts[paneID] == nil` 与最终身份/`needsHumanResponse`/标题新鲜度复核后同步调用 `try launch()`。
5. **Python Helper 启动后的在途与撤销边界**：
   - `ProcessRunner.runWithLaunch(..., beforeWrite)` 保护的同步提交边界是 **helper 进程启动瞬间**（与 `AgentWorkflowWriteAuthorization.swift` L6–7 既定契约一致：一旦 `performConfiguration(launch)` 放行，配置写入即进入 **in-flight 不可撤销态**）。
   - **发送前最后门禁**：helper 在发送 `thread/name/set` 或 `thread/settings/update` 帧前，再次复核 `binding(pid, runtime).conversationID == threadId`、`threadId in loaded`、`expectedSelection` 与 `thread/read` 当前值一致；失配时在零字节 mutating RPC 发出前退出并返回 `notSent`（`fallbackEligible = false`）。
   - **发送后 / 外部撤销边界**：一旦进入 `attempted = True`（或 Host 在 `runWithLaunch` 通过后收到 Workflow 暂停/取消），Host 不得假定 `notSent`、不得重放、不得降级 TUI；仅通过只读 `thread/read` 核查，无法确认时上报 **`uncertain`**。
6. **TUI 活动窗格守卫（`#{pane_active}`）按调用方作用域精确区分**：
   - **窗口活动窗格调用方**（Tab 重命名，以及 Mac 终端状态栏 / iOS 终端模型面板发起的 TUI 模型切换）：首步 `AgentModelTmuxSubmission.commands` 传入 `activeWindow`（补齐 `#{window_id}` 与 `#{pane_active}`），且后续会提交选择的菜单按键（如 Claude `'s'`、OpenCode `Enter`）同样带上 `#{window_id}` 与 `#{pane_active}` 守卫；仅清理已打开菜单的 `Escape` 豁免 `requireActivePane` 以便安全收尾。
   - **固定窗格寻址调用方**（Workflow `configureModel`、Agent Chat、Orbie）：直接按固定 `WorkspacePaneIdentity.paneID` + `AgentProcessBinding` + 原始 `conversationID` 寻址，**不要求 `#{pane_active}`**（与现有 `AgentWorkflowTmuxSubmission.swift` 保持一致，避免用户切到同窗口另一分屏时中断后台 Workflow 或 Chat 切换）。

| 校验 / 保护项 | `nativeControl` 通道 | `terminalCommand` 降级通道 |
| :--- | :--- | :--- |
| `WorkspacePaneIdentity` 一致 | 必须 | 必须 |
| `AgentProcessBinding`（`pluginID` + `pid` + `runtimeID`） | 必须 | 必须 |
| 原始会话目标绑定（`expectedConversationID` / `expectedAgentTarget`） | **必须非空且匹配 `.verified(id)`（缺目标一律拒绝）** | **必须非空且匹配 `.verified(id)`（缺目标一律拒绝 / 改名仅改 Tab；不放宽 `PluginResponseContext`）** |
| 同会话配置写串行与锁顺序 | **必须（`ConfigWriteLock` → 同步叶锁；`workflowInput` 降级直接复用外层 `gate.workflow` 不二次入队，外部调用方降级前须先释放 `ConfigWriteLock`）** | **必须（`AgentWorkflowInputGate` → `ConfigWriteLock` → 同步叶锁；自动改名与纯同步重试显式传 `editsInput: false`）** |
| 待人工响应拦截（`needsHumanResponse`） | **必须（覆盖 `openForm != nil` 与工作中未答 `pendingQuestionIDs`）** | **必须（覆盖 `openForm != nil` 与工作中未答 `pendingQuestionIDs`）** |
| 标题新鲜度校验（改名路径） | **必须（`windowRenameRevision` + live 窗口名校验）** | **必须（`windowRenameRevision` + live 窗口名校验）** |
| `expectedSelection` 校验（模型路径，含 Workflow） | **必须（Host + helper 发送前双重复核）** | **必须** |
| Workflow 授权 & 占用原子检查 | **必须（嵌套 `gate.perform { performConfiguration(launch) }` / 同锁 `workflowAgents` 检查）** | **必须** |
| Helper 启动后撤销/超时处理 | **进入 `in-flight`；发送前失配返 `notSent`，发出后不明返 `uncertain` 仅回读确认** | 仅首步零写入（`ctrlx-model-input-changed`）可重试，已发送步骤仅清理不重放 |
| `isActiveWorking == false` | **不要求**（能力位声明 `allowsSwitchWhileWorking` 且 `needsHumanResponse == false` 时放行） | 必须 |
| `AgentWorkflowComposerInspection == .ready` | **不要求** | 必须（接入 `settledCapture`） |
| 活动窗格守卫（`#{pane_active}`） | **不要求** | **窗口级调用方（改名 / 终端栏模型首步及提交按键）必须；清理 `Escape` 与固定窗格寻址调用方（Workflow / Chat / Orbie）不要求** |
| `uncertain` 时降级 TUI | **严禁**（仅允许只读回读确认） | 不适用（不自动重放） |

---

### 4.2 各 Agent 控制通道策略（覆盖全部 6 个内置/捆绑 Agent）

#### 4.2.1 Codex（`distribution == .codex` —— Phase 0 核心落地）

- **已验证能力基线（`codex-cli 0.179.0`）**：
  - 使用真实 TUI、独立临时环境与本地模拟模型已确认：首轮前已有可用 Thread ID 支持原生改名；工作期间支持原生改名与 `thread/settings/update`；下一轮通过 TUI 或 Native Chat 提交均使用新设置；终端草稿完整保留、全局配置未变；仅修改名称与模型不触发模型请求。
  - `thread/settings/update` 仍为实验性接口，严禁按版本号白名单，必须依赖运行时 schema 探测。
- **实现设计**：
  1. **严格限定 `distribution == .codex`**：在 `CodexPluginCore` 中显式门控，绝不影响 `CodexDistribution.traex`。
  2. **`native_chat.py` 发布单调会话选择状态**：
     - 在 `Selection` 中维护并同步落盘到 `/tmp/ctrlx-native-chat-<uid>/<pid>.json`：
       - `selectionState`：`"initial"` → `"switching"`（`thread/start` / `resume` / `fork` 待回复）→ `"verified"`（合法非临时 `threadSource == "user"`）或 `"unverified"`（缺失可信源元数据或 `thread/unsubscribe` / 断连）；
       - `hasHadConversation`（`Bool`，单调置 `true`，一旦曾进入 `"verified"` 或发生过线程选择/切换即永久失效首次启动资格）；
       - `selectionEpoch`（`Int`，单调自增）。
     - `CodexNativeChatBinding` 将新字段解码为可选属性（兼容旧进程与现有 35 个 Native Chat 单测）；缺失新字段的旧 binding 若 `conversationID == nil` 一律归为 `.unknown`。
  3. **向 `PaneState.agentControlTarget` 发布已验证原生目标（解决首轮前 Viewer 无法捕获目标）**：
     - 当 `CodexNativeChatBinding` 满足 `selectionState == "verified"` 且 `conversationID` 非空时，Host 将 `AgentSessionControlTarget(workspacePane, pluginID: "codex", runtimeID, conversationID)` 同步更新到 `PaneState.agentControlTarget` 并推送 `SessionStateMessage`（**不修改 `PaneState.claudeSessionID`**，保持 Fork / OTLP 契约不变）。
     - 当 binding 进入 `switching` / `unverified`、进程退出或重启时，Host 立即清空 `PaneState.agentControlTarget` 并推送状态更新。
     - Host 原生控制路径（改名与模型控制）以已验证的 `CodexNativeChatBinding` 为权威会话 ID 来源，不再因首轮前尚无 rollout（`pane.claudeSessionID == nil`）而被 `handleAgentModels`（L38, L77）拦截；当 `pane.claudeSessionID` 也非空时，两者必须一致（不一致则拒绝写入）。
  4. **扩展 `native_chat.py` 运行时能力探测与子命令**：
     - 在 `protocol_issue()` 保留原有必需 Chat 协议校验不变，新增可选 `controlCapabilities` 探测并写入 binding JSON：`threadNameSet`、`threadSettingsUpdate`、`modelList`、`threadReadSettings`（任一缺失仅关闭对应扩展项，不降级原有 Native Chat）。
     - `rename <pid> <runtimeID> <conversationID> <titleFile>`：核验 `binding` + `thread/loaded/list` → `thread/name/set` → `thread/read(includeTurns: false)` 回读校验 `name`；发送后超时/断连仅做一次有界 `thread/read` 回读，确认返回 `applied`，否则 `uncertain`。
     - `models <pid> <runtimeID> <conversationID>`：`model/list` + `thread/read(includeTurns: false)` 返回结构化目录、当前 `model` / `reasoningEffort` 与 `conversationID`。
     - `set-model <pid> <runtimeID> <conversationID> <payloadFile>`：核验 `binding` + `thread/loaded/list` + `thread/read` 匹配 `expectedSelection` → `thread/settings/update` → `thread/read` 确认；发送前失配返 `notSent`，发送后超时/断连仅尝试一次 `thread/read` 回读核对，绝不重发、绝不降级 TUI。
  5. **封装到 `CodexNativeChatClient`**：所有写方法经 `ProcessRunner.runWithLaunch(..., beforeWrite)` 接入 §4.1.4 的嵌套原子授权、标题新鲜度校验与 §5.2 超时预算。

#### 4.2.2 Traex（`distribution == .traex` —— 明确兼容隔离）

- **原生 `app-server` 控制通道**：不启用（强制 `distribution == .codex` 门控）。
- **Tab / 会话重命名**：验证到 `claudeSessionID` 时同步发布 `PaneState.agentControlTarget`，走 TUI `/rename`（返回 `.sent`），享受到 Phase 0 的 Tab 解耦、原始目标绑定、标题新鲜度校验与非阻塞提示。
- **Model / Effort 切换**：严格保留 `CodexPluginCore+Models.swift`（L94）与 `docs/plugins/traex.md` 契约——继续显式拒绝内联 `/model <id> --reasoning=<effort>`，引导用户在终端使用原生 `/model` 选择器。

#### 4.2.3 OpenCode（Phase 2，前置独立实测后接入）

- 利用进程内插件 `plugins/opencode/opencode-bridge/ctrlx.js` 持有的 SDK `client` 建立每进程私有控制 Unix socket（`/tmp/ctrlx-agent-ctl-<uid>/opencode-<pid>.sock`，`0600` + `LOCAL_PEERPID` + `runtimeID` 鉴权），按 §2.1.1 对外发布单调身份状态（启动合成帧 `%paneID` 绝不发布到 `agentControlTarget`）。
- 重命名走 `client.session.update({ path: { id }, body: { title } })` + `client.session.get` 回读确认；Model / Variant 视 1.18 SDK 独立实测结论决定。

#### 4.2.4 Pi（Phase 2，前置独立实测后接入）

- 对称于 OpenCode，在 `plugins/pi/pi-bridge/ctrlx.ts` 暴露私有控制 socket（`0600` + `LOCAL_PEERPID` + `runtimeID`），经实测确认 `pi 1.7.x` `ExtensionAPI` 运行态安全后接入 `pi.setSessionName` / `pi.setModel` / `pi.setThinkingLevel` 与结构化回读。

#### 4.2.5 Antigravity (`agy`)（Phase 2，前置独立实测后接入）

- 先独立验证 `--no-server` 下 `SessionStart` Hook 是否稳定导出回环地址 `ANTIGRAVITY_LS_ADDRESS` 与 `ANTIGRAVITY_CSRF_TOKEN`；若可用，仅在 Host 内存登记（不落盘、不写日志、不传 Viewer），重命名调用 `ConversationService/UpdateConversation` + `GetConversation` 回读确认；Model / Effort 在上游开放运行中会话 API 前保留 `/model <nativeID>`。

#### 4.2.6 Claude Code（Phase 2 定向评估 + 长期稳健 TUI 契约）

- 不直接向运行中进程正在写入的 `~/.claude/projects/.../<id>.jsonl` 盲写 `custom-title`。
- 重命名走 Tab 改名解耦 + 原始目标绑定 + 标题新鲜度校验 + 非阻塞提示（inline `/rename` 返回 `.sent`）。
- Model / Effort 严格保留 `'s'` 仅当前会话语义，并在获得同等可靠的原生回读证据前**明确保留二次打开 `/model` 核对 `✔` 与 effort**，禁止使用上轮 OTLP 遥测或提交前焦点替代。

---

### 4.3 Tab 改名解耦、原始目标绑定、纯同步重试与标题新鲜度校验

> **明确取消通用 15 分钟 TUI 延迟重放机制**，避免长间隔后意外往终端注入斜杠命令。

#### 4.3.1 原始 Agent 控制目标的发布与捕获（覆盖首轮前 Viewer）

1. **Host 发布 `PaneState.agentControlTarget`**：
   - Host 在窗格刷新、Native binding 变更及 Hook 鉴权状态变更时维护 `PaneState.agentControlTarget: AgentSessionControlTarget?`：
     - Codex（`distribution == .codex`）：优先由 `CodexNativeChatBinding`（`selectionState == "verified"` 且 `conversationID` 非空）填充，**首轮前无 rollout 时即可立即可用**；若无 `native_chat` 则在存在已验证进程+会话身份时填充；
     - 其余支持改名的 Agent：在存在已验证进程绑定与已验证会话 ID 时填充；
     - 进程退出、重启、切换会话（`switching` / `unverified`）或失去验证时立即置 `nil` 并推送 `SessionStateMessage`。
   - **不触碰 `PaneState.claudeSessionID`**，保持 Fork / Recovery / OTLP 原有契约不变。
2. **编辑器打开时捕获双层目标**：
   - **窗口目标**：`windowId` + `expectedWorkspacePane`（用于 `tmux rename-window`，仅校验窗口身份）。
   - **原始 Agent 目标**：直接从当前 `PaneState.agentControlTarget` 捕获（Mac 与 iOS Viewer 无需先打开模型面板即可在首轮前获取 Codex 原生 Thread ID）。若此时为纯 shell、未验证或切换中，则捕获值为 `nil`。
3. **Host 两阶段严格解耦执行**：
   - **阶段 A（Tab 重命名）**：仅校验窗口身份执行 `tmuxService.renameWindow(...)`，成功后**同步递增 `windowRenameRevision[windowUUID]`** 并记录本次提交的 `(revision, title)`，再刷新窗格并推送状态；绝不因阶段 B 失败回滚 Tab 名或弹出 `Terminal Error`。
   - **阶段 B（附属 Agent 会话同步）**：
     - **`expectedAgentTarget == nil`（含旧端未发目标、或在纯 shell / 未验证状态下打开编辑框）**：**直接结束阶段 B，仅完成 Tab 改名（零 RPC、零终端按键写入）**，不向后续新启动或新验证的会话补写，也不返回可执行的重试按钮（`canRetry = false`）。
     - **`expectedAgentTarget != nil`**：先在 `ConfigWriteLock` 内尝试原生通道（校验 **① 标题新鲜度（见 §4.3.3）** 且 **② 当前活动 pane 的进程与权威已验证会话严格匹配 `expectedAgentTarget`**）；若期间执行了 `/new`、`/resume`、重启或切换 pane，直接返回 `.notSent(..., fallbackEligible: false)`，绝不误写到新会话。**若原生通道返回 `.unsupported` 或 `.notSent(fallbackEligible: true)` 需要降级 TUI，必须先释放 `ConfigWriteLock`，再按 `AgentWorkflowInputGate → ConfigWriteLock` 顺序进入 `gate.human(paneID: paneID, editsInput: false)` 并重新复核标题新鲜度、身份与 Workflow 占用（防与 Workflow AB-BA 互锁且不误废除已准备好的 Workflow `claim`）。**

#### 4.3.2 纯同步手动重试（绝不重复改 tmux 窗口名）

仅当编辑器打开时已捕获非空 `expectedAgentTarget`，且阶段 B 因可恢复原因（如忙碌、有草稿）返回 `.deferred(..., canRetry: true)` 时，客户端在非阻塞轻提示中展示**“重试同步会话名”**按钮（未捕获到目标时只保存 Tab、**不展示**该按钮）：
- 点击重试发送纯同步命令 `SyncAgentSessionTitle(windowId, expectedTitle, target: AgentSessionControlTarget)`，**绝不调用 `tmux rename-window`**；
- Host 按与阶段 B 相同的并发锁序执行（原生路径持 `ConfigWriteLock`；需降级 TUI 时先释放 `ConfigWriteLock`，再以 `gate.human(paneID: paneID, editsInput: false)` 入队后重新获取 `ConfigWriteLock`），并在 `beforeWrite` 同步校验：
  1. 当前 tmux 窗口标题仍等于 `expectedTitle`（标题新鲜度校验，防止覆盖期间新改的 Tab 名）；
  2. 当前活动 pane 的进程与权威已验证会话仍严格等于 `target`（防止重试前切会话误写新目标）且无 Workflow 占用冲突。

#### 4.3.3 连续改名的标题新鲜度校验（防旧标题 `X` 覆盖新标题 `Y`）

当 Mac 将窗口改名为 `X` 并在 `refreshPanes()` / `pushSessionStateToAll()` 处挂起、iOS 随后改名为 `Y` 并先完成会话同步时，Mac 恢复进入阶段 B 即使进程与会话身份仍匹配，也绝不能把会话名改回 `X`：
- Host 在阶段 A `tmux rename-window` 提交成功的同步临界区内递增 `windowRenameRevision[windowUUID] &+= 1`，本次阶段 B 携带提交时获得的 `committedRevision` 与 `title`。
- 阶段 B 在拿到同会话配置写锁后以及 `beforeWrite` 发射前，同时校验：
  1. `windowRenameRevision[windowUUID] == committedRevision`；
  2. 当前窗口最新名称仍等于 `title`。
- 若任一不符，说明已有更新的改名请求提交，当前陈旧请求立即跳过（零写入），确保最终 Tab 名称与 Agent 会话名一致收敛为最新值 `Y`。

#### 4.3.4 两类严格受限的自动等待 / 重试边界（Phase 1）

1. **短时首次启动等待（Phase 1，可选优化）**：仅当 `identityState == .initialUnbound`（具有 §2.1.1 单调首次启动标记，绝不含 `.switching` / `.unknown`）且已明确归属时，允许在本次请求预算内短时等待（≤ 3s）。**Phase 0 直接拒绝 `unknown` / `switching`，不引入自动等待。**
2. **TUI 零写入有限重试（Phase 1，严格限定于整操作首步）**：仅当整个 TUI 改名或切模型操作**尚未向 PTY 写入任何字节（第 1 条提交命令）**即被 `if-shell` 拒绝返回 `ctrlx-model-input-changed`、且 `gate.validate(claim)` 仍通过时，重新 `settledCapture` 最多重试 **2 次**（间隔 120ms）。多步流程（OpenCode `.dialog`、Claude / OpenCode 模型选择器）一旦第 1 步送入 PTY，后续任何失败仅执行清理（`Escape` / `BSpace`）并中止，严禁重放完整流程。

```mermaid
sequenceDiagram
    actor User as 用户 (Mac / iOS)
    participant UI as Client UI (读取 PaneState.agentControlTarget)
    participant Coord as Host AppCoordinator
    participant Tmux as TmuxService
    participant Plugin as PluginCore (Native / TUI)

    Note over Coord,UI: Host 随 SessionStateMessage 发布 PaneState.agentControlTarget = A（含首轮前无 rollout 的 Codex）
    User->>UI: 双击 Tab 打开重命名框（捕获 target A），输入 "X" 并保存
    UI->>Coord: SetWindowName(windowId, "X", expectedAgentTarget: A)
    Coord->>Tmux: renameWindow(windowId, "X") -> 同步递增 windowRenameRevision = R1
    Tmux-->>Coord: 成功（Tab 名称立即更新）

    alt expectedAgentTarget == nil（旧端或 shell/未验证时打开）
        Coord-->>UI: 仅完成 Tab 改名（零 RPC / 零按键，canRetry: false）
    else 进入阶段 B（获取配置写串行锁 + 校验 revision == R1 且 live 标题 == "X" 且会话仍为 A）
        alt 已被更新的改名 "Y" 覆盖 (revision != R1) 或期间切到会话 B
            Coord-->>UI: feedback(.notSent, canRetry: false)（直接跳过，绝不覆盖 Y 或误写 B）
        else 匹配 A 且标题新鲜 -> Native 通道可用
            Coord->>Plugin: renameSessionNative("X", context A, beforeWrite[再核 revision+标题+身份])
            alt RPC 成功并经 thread/read 确认
                Plugin-->>Coord: .applied("X")
                Coord-->>UI: feedback(.applied)
            else 超时/断连 -> 只读 thread/read 仍无法确认
                Plugin-->>Coord: .uncertain（绝不降级 TUI）
                Coord-->>UI: feedback(.uncertain, canRetry: false)
            end
        else 仅 .unsupported 或 发送前无原生绑定 (.notSent, fallbackEligible: true)
            Coord->>Coord: 先释放 ConfigWriteLock -> 进入 gate.human(paneID, editsInput: false) -> 重新获取锁并复核 revision+标题+身份（防 AB-BA 死锁且不递增 generation）
            Coord->>Coord: 进入 TUI 降级路径（仅首步零写入最多重试 2 次）
            alt TUI 空闲且空输入框（inline /rename 无回读）
                Coord-->>UI: feedback(.sent)
            else TUI 忙碌或有草稿
                Coord-->>UI: feedback(.deferred, canRetry: true)
                UI-->>User: 非阻塞轻提示 + “重试同步”按钮
                Note over User,Coord: 点击重试发送 SyncAgentSessionTitle(windowId, "X", target: A)，核对 live 标题与 target A，不改 tmux 窗口名
            end
        end
    end
```

---

### 4.4 TUI 兼容路径稳定性与明确保留的安全守卫

1. **Tab 改名解耦与非阻塞轻提示（Phase 0）**：Mac（`MainView.swift`）与 iOS（`WindowLayoutView.swift`）将 `SetWindowName` 的附属同步反馈从 `attachError`（`Terminal Error` 模态 Alert）剥离，改为非阻塞轻提示；仅在 `canRetry == true`（且已捕获非空 `AgentSessionControlTarget`）时提供纯同步手动重试按钮。
2. **`settledCapture` 与首步零写入有限重试（Phase 1）**：在 TUI 路径进入首步发送前接入 `AgentWorkflowComposerInspection.settledCapture(composer:)`；仅对整操作第 1 步零写入拒绝允许最多 2 次重试，多步流程中途失败只清理不重放。
3. **明确保留与补齐的安全守卫（不做削弱）**：
   - 保留 `PluginResponseContext` 原有严格校验（不放宽 `conversationID` 等值检查）；
   - 保留改名路径的 `#{pane_active}` 守卫，并为窗口级 TUI 模型调用方（首步及提交按键）补齐 `#{pane_active}`（清理 `Escape` 与固定窗格寻址的 Workflow/Chat/Orbie 除外）；
   - 保留 `AgentModelReadRequests.waitForRead` 共享读与写等待契约（不提前引入读取消/写抢占或轮询重写）；
   - 保留 Claude Code 二次打开 `/model` 原生回读确认（禁用 OTLP 遥测或提交前焦点替代）。

---

## 5. 跨端协议、目标透传、超时预算与全入口覆盖

### 5.1 `CtrlxNetworking` 跨端协议扩展（全可选字段，向后兼容）

#### 5.1.1 `PaneState` 原生控制目标发布与能力版本协商

1. **`SessionStateMessage`（`CtrlxNetworking/Models/RelayMessages.swift`）**：
   - 新增可选字段 `agentControlProtocolVersion: Int?`（新 Host 广播 `2`；旧 Host 为 `nil`）。
2. **`PaneState`（`CtrlxNetworking/Models/RelayMessages.swift`）**：
   - 新增可选字段：
     ```swift
     /// 已验证的实时控制目标（由 Host 随原生绑定或已鉴权身份更新，切换/失验时清空）。
     /// 与 `claudeSessionID`（Fork / Recovery / OTLP 契约）保持独立。
     public var agentControlTarget: AgentSessionControlTarget?
     ```
3. **严格无目标写拦截（Native 与 TUI 双路径闭环）**：
   - **Model 写请求**：`AgentModelControls.selection != nil` 时，若无法证明原始会话身份（`expectedConversationID == nil` 或为空），**Host 在 Native 与 TUI 两条写路径均拒绝**（返回明确错误提示升级客户端，零 RPC 且零终端按键写入），彻底消除旧端同模型 A → B 延迟误写；旧 Viewer 的只读模型查看不受影响。
   - **Tab 改名请求**：`SetWindowName.expectedAgentTarget == nil` 时，Host **一律仅修改 tmux Tab 名称，不触发任何 Agent 会话同步**，同时兼容旧 Viewer 正常改 Tab 名且彻底封堵“shell 打开编辑框 → 启动 Agent → 保存误改名”。
   - **新端硬约束**：新端不得将 `snapshot.conversationID == nil` 的模型快照视作可写快照；改名编辑框打开时若 `pane.agentControlTarget == nil`，仅发 `expectedAgentTarget: nil` 改 Tab，不展示手动同步重试按钮。
   - **新 Viewer 连接旧 Host 门控（反向版本组合闭环）**：旧 Host（`agentControlProtocolVersion == nil` 或 `< 2`）的 `SetWindowName` 会忽略 `expectedAgentTarget` 并直接向到达时的当前 Agent 注入 `/rename`，且旧 Host 不存在可证明“仅改 Tab 不触发 `/rename`”的命令。按仓库 `ViewerRelayClient.swift`（L803–804 `supportsGuardedTerminalTabClose`）既有先例，**新 Viewer 连接旧 Host 时在 UI 入口与 `ViewerRelayClient` 发送队列边界拦截远程 `SetWindowName` 并提示升级 Host Mac**（杜绝 `shell → B` 与 `A → B` 反向误改名）。若产品后续决定放开对旧 Host 的远程改名，须在 §5.1.5 显式标注该组合的残余跨会话风险并把严格保证限定在 `Host >= v2`。

#### 5.1.2 `AgentModelSnapshot`、`AgentModelControls` 与 `AgentSessionControlTarget`（均在 `CtrlxNetworking`）

```swift
// CtrlxNetworking/Models/AgentModelControls.swift
public enum AgentControlTransport: String, Codable, Sendable, Equatable {
    case nativeControl
    case terminalCommand
}

public struct AgentSessionControlTarget: Codable, Equatable, Sendable {
    public let workspacePane: WorkspacePaneIdentity
    public let pluginID: String
    public let runtimeID: String
    public let conversationID: String
}

public struct AgentModelSnapshot: Codable, Equatable, Sendable {
    public let runtimeID: String
    public let models: [AgentModelOption]
    public let selection: AgentModelSelection?
    public let unavailableReason: String?
    public let catalogWarning: String?
    // --- 新增可选字段（向后兼容）---
    /// 已验证的当前原生会话 ID；nil 时任何客户端均不得视作可写快照
    public let conversationID: String?
    public let controlTransport: AgentControlTransport?
    /// 是否支持在 Agent 普通工作态切换下一轮 Model / Effort
    public let allowsSwitchWhileWorking: Bool?
}

public struct AgentModelControls: CommandSpec, Equatable {
    public let workspacePane: WorkspacePaneIdentity
    public var runtimeID: String?
    public var selection: AgentModelSelection?
    public var expectedSelection: AgentModelSelection?
    public var refresh: Bool
    // --- 新增可选字段 ---
    /// 客户端所见快照对应的已验证原生会话 ID；所有写路径（Native & TUI）必填
    public var expectedConversationID: String?
}
```

#### 5.1.3 `SetWindowName`、`SyncAgentSessionTitle` 与 `CommandResponseMessage`（均在 `CtrlxNetworking`）

```swift
// CtrlxNetworking/Models/CommandModels.swift
public struct AgentSessionRenameFeedback: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable, Equatable {
        case applied
        case sent
        case unsupported
        case notSent
        case deferred
        case rejected
        case uncertain
    }
    public let outcome: Outcome
    public let message: String?
    public let canRetry: Bool
}

public struct SetWindowName: CommandSpec, Equatable {
    public let windowId: String
    public let name: String
    /// 打开改名编辑器时从 PaneState.agentControlTarget 捕获的原始目标；nil 时仅改 Tab
    public let expectedAgentTarget: AgentSessionControlTarget?
}

/// 纯同步手动重试命令：绝不再次修改 tmux 窗口名称
public struct SyncAgentSessionTitle: CommandSpec, Equatable {
    public typealias Response = CommandResponseMessage
    public let windowId: String
    public let expectedTitle: String
    public let target: AgentSessionControlTarget
}
```

- `CommandResponseMessage` 新增可选字段 `agentSessionRenameFeedback: AgentSessionRenameFeedback?`。

#### 5.1.4 Agent Chat、Orbie Chat 与 Workflow 的完整目标传递契约

为防止快照中的原生 `conversationID` 与 `expectedSelection` 在 Endpoint 包装层、适配层或准备阶段丢失，补齐以下三条非直接命令链路的端到端透传：

1. **Agent Chat（`ManageAgentChat` + `AgentChatEndpoint` + `ChatSessionAdapter` + `AppCoordinator+AgentChat`）**：
   - 在 `ManageAgentChat`（`CtrlxNetworking/Models/AgentChat.swift`，紧随 `expectedInstance`）新增向后兼容的可选顶层字段 `expectedModelConversationID: String?`（遵循该结构已有的 additive optional 字段约定，不破坏旧端 enum 编解码）。
   - 在 **`AgentChatEndpoint.request(...)`**（`CtrlxCommon/Models/AgentChatEndpoint.swift` L84–105）增加可选参数 `expectedModelConversationID: String? = nil`，在构造 `ManageAgentChat(...)` 时写入顶层字段。
   - `ChatSessionAdapter.swift`（L740–749）在把 `AgentModelControls` 转为 `ManageAgentChat.Operation.models` 时，将 `request.expectedConversationID` 传入 `endpoint.request(..., expectedModelConversationID: request.expectedConversationID)`。
   - `AppCoordinator+AgentChat.swift`（L148–156）保留 `expected.matchesBinding(current)` 校验，在调用 `handleAgentModels` 时传入 `request.expectedModelConversationID`（不再依赖首轮前可能为空字符串的 `current.conversationID`），且 Host 原生路径将其与已验证 native binding 核对，**绝不用执行时现读会话替代原始目标**。
2. **Orbie / Orbiter Chat（`ManageOrbieChat` + `OrbieChatEndpoint` + `ChatSessionAdapter` + `AppCoordinator+OrbieChat`）**：
   - 在仓库实际顶层请求类型 **`ManageOrbieChat`**（`CtrlxNetworking/Models/OrbieChat.swift` L42, L89–132，紧随 `expectedParentMessageID`）新增向后兼容的可选顶层字段 `expectedModelConversationID: String?`（明确区别于 Orbie 的角色 `conversationID`）。
   - 在 **`OrbieChatEndpoint.request(...)`**（`CtrlxCommon/Models/OrbieChatEndpoint.swift` L124–160）增加可选参数 `expectedModelConversationID: String? = nil`，在构造 `ManageOrbieChat(...)` 时写入顶层字段。
   - `ChatSessionAdapter.swift`（L1215–1236）在 negotiated `.chat(conversationID:, .models(...))` 与 legacy `.models(conversationID:, ...)` 两条分支均透传 `expectedModelConversationID: request.expectedConversationID`。
   - `AppCoordinator+OrbieChat.swift`（L334–347, L552–561）保留角色校验（`validateRoleMutationTarget` / `roleBlockReason` / `matchesExpectedSendTarget`），同时向 `handleAgentModels` 传入 `request.expectedModelConversationID` 做原生会话强核验。
3. **Chat 快照外层按钮能力映射（含双 Orbie 分支）**：
   - 在 `AgentChatSnapshot` / `OrbieChatSnapshot`（或对应的 `AgentWorkflowInstance` 能力字段）新增可选 `supportsWorkingModelSwitch: Bool?`（仅当目标已验证为支持工作态原生切换且 `needsHumanResponse == false` 时为 `true`）；
   - 在 `ChatSessionAdapter.swift`（L308–398）的 **`ChatPageSnapshot.from(agent:)`** 与 **`ChatPageSnapshot.from(orbie:requested:)` 的两条映射分支（negotiated `orbie.chat` 与 legacy `orbie`）** 均将该能力位映射到 `ChatPageSnapshot.supportsWorkingModelSwitch`，直达 `ChatConversationView` 外层 `modelButton`。
4. **Workflow（`AppCoordinator+Workflows` + `AgentWorkflowTerminalTransport`）**：
   - 修改 `loadModels`（`AppCoordinator+Workflows.swift` L80–84、`AgentWorkflowTerminalTransport.swift` L31, L128–131）返回 `AgentModelSnapshot` 而非丢弃结果。
   - 在 `AgentWorkflowTerminalTransport.Prepared` 中持久化准备阶段读取到的 `PreparedModelTarget(runtimeID: snapshot.runtimeID, conversationID: snapshot.conversationID, expectedSelection: snapshot.selection)`（若 `snapshot.conversationID == nil` 则准备阶段直接拒绝，不允许无目标进入写阶段）。
   - `write` 阶段将 `PreparedModelTarget` 传给 `configureModel`（`AppCoordinator+Workflows.swift` L86–89），由 `handleAgentModels` 完整核验原始 `conversationID`、`runtimeID` 与 `expectedSelection`，**绝不用 `write` 时刻现读的当前会话替代准备阶段的原始目标**。

#### 5.1.5 新旧端兼容矩阵

| 组合 | 兼容表现 |
| :--- | :--- |
| **新 Host ↔ 新 Viewer** | 双方均为 `agentControlProtocolVersion >= 2`：完整享受 `PaneState.agentControlTarget` 捕获、原生工作态控制、防跨会话误写、标题新鲜度与 `SyncAgentSessionTitle` 纯同步重试。 |
| **新 Host ↔ 旧 Viewer** | 旧 Viewer 忽略新增可选字段；Tab 重命名因 `expectedAgentTarget == nil` **仅安全改 Tab 名**（零误写）；Model 只读快照正常工作，但无 `expectedConversationID` 的 Model 写请求在 Native 与 TUI 两条路径均被拒绝并提示升级 Viewer，彻底消除同进程同模型 A → B 跨会话误写。 |
| **旧 Host ↔ 新 Viewer** | `agentControlProtocolVersion == nil`（或 `< 2`）时：新 Viewer 在 UI 与 `ViewerRelayClient` 发送边界**拦截远程 `SetWindowName` 并提示升级 Host Mac**（对齐 `supportsGuardedTerminalTabClose` 先例，防止旧 Host 在 `shell → B` / `A → B` 时无目标注入 `/rename`）；不发送 `SyncAgentSessionTitle`；`allowsSwitchWhileWorking == nil` 保持工作态禁用。*（注：若产品决策改为放开旧 Host 远程改名，须显式记录此组合存在 `shell → B` / `A → B` 残余误改名风险，严格防误写保证仅覆盖 `Host >= v2`。）* |
| **Relay** | 零改动（现有 E2EE 命令与响应信封透传）。 |

### 5.2 端到端超时预算（内层严格小于外层 Viewer 超时）

| 链路 | 外层 Viewer 超时 | Host 内层总预算 | 内层细分预算 | 超时语义 |
| :--- | :--- | :--- | :--- | :--- |
| **`SetWindowName`（含附属改名）** | 新端显式 **20s**（兼容旧端 15s 默认） | 附属会话同步 **≤ 8s**（确保 tmux rename + 同步总计 < 10s，兼容旧端 15s） | Native helper 总超时 **7s**（单次 RPC 4s + 失败只读回读 2.5s）；Phase 1 若加短时启动等待（≤ 3s），则从同一 8s 预算切分，不叠加超限 | 窗口已成功改名；同步超时按 `uncertain` / `deferred` 返回 `AgentSessionRenameFeedback`，Viewer 不超时报错 |
| **`SyncAgentSessionTitle`（手动重试）** | **20s** | **≤ 10s** | Native helper **8s**（RPC 5s + 回读 2.5s）；TUI fallback ≤ 8s | 返回结构化 `AgentSessionRenameFeedback` |
| **`AgentModelControls`（全入口读 / 切）** | **25s**（Mac、iOS、Chat、Orbie 全入口统一） | Native **≤ 12s**；TUI 保持现有 20s 上限 | Native helper **10s**（`model/list` 或 `thread/settings/update` 6s + 只读 `thread/read` 回读 3s） | 发送后超时仅走只读回读，无法确认返回 `uncertain` |

### 5.3 全端模型控制 UI 与 Coordinator 入口覆盖清单

> **核心不变量**：前端任何选择器都**不得**因为 `allowsSwitchWhileWorking == true` 而忽略 `snapshot.unavailableReason`。改为由 Host 侧在 `performAgentModels` 生成快照与最终写入前统一校验 **`agentSession.needsHumanResponse`**（覆盖 `state.openForm != nil` 及工作态未答 `pendingQuestionIDs`）：当且仅当目标为 `nativeControl && allowsSwitchWhileWorking == true && needsHumanResponse == false` 时不因普通 `isActiveWorking` 填充 `unavailableReason`，从而确保 Workflow 占用、待审批、未答问题与身份失效等真实阻断原因在 Mac、iOS 与 Chat 全部一致生效。

| 入口 | 源码位置 | 必需改造 |
| :--- | :--- | :--- |
| **Mac 终端状态栏** | `CtrlxServerFeature/Views/AgentModelStatusBar.swift` (L80–84, L394–405) | 仅当 `snapshot?.allowsSwitchWhileWorking != true` 时因本地 `isActiveWorking == true` 阻断；将 `state.openForm != nil` 升级为 **`agentSession?.needsHumanResponse == true`**；继续严格尊重 `snapshot?.unavailableReason`；写请求回传 `expectedConversationID: snapshot.conversationID`；`snapshot.conversationID == nil` 时禁写。 |
| **iOS 模型面板** | `CtrlxFeature/Views/TerminalAgentModelPanel.swift` (L106–109, L180–188) | 同步 `allowsSwitchWhileWorking` 普通忙碌放行、统一 `needsHumanResponse` 阻断、严格尊重 `unavailableReason`、`expectedConversationID` 回传、`conversationID == nil` 禁写与 25s 超时。 |
| **Chat 外层模型按钮** | `CtrlxCommon/UI/ChatConversationView.swift` (L871–882) | 将 `snapshot?.instance?.readiness != .ready` 细化为：仅当 `readiness == .ready || (readiness == .busy && snapshot?.supportsWorkingModelSwitch == true)` 时放开入口（注意 Chat 在 `needsHumanResponse == true` 时已将 `readiness` 置为 `.awaitingHuman`）；**严格保留** `!canOperate`、`isSwitchingModel`、`!adapter.supportsModels()`、`snapshot?.workflowID != nil`、`.awaitingHuman`、`.unavailable` 与 `.draft` 的禁用逻辑。 |
| **共享 Chat 模型选择器** | `CtrlxCommon/UI/ChatModelPicker.swift` (L76–95) | 写请求回传 `expectedConversationID: snapshot.conversationID`；`snapshot.conversationID == nil` 时禁写；**保留 `.disabled(isSwitching || snapshot.unavailableReason != nil)` 不绕过 `unavailableReason`**。 |
| **Chat 适配层与 Endpoint 构造点** | `CtrlxCommon/Models/ChatSessionAdapter.swift` (L308–398, L742, L1218, L1226)、`AgentChatEndpoint.swift` (L84–105)、`OrbieChatEndpoint.swift` (L124–160) | Endpoint `request(...)` 接收并写入顶层 `expectedModelConversationID`；Adapter 在 Agent Chat、Orbie negotiated、Orbie legacy 三分支透传；`ChatPageSnapshot.from(agent:)` 与 `from(orbie:requested:)` 双分支映射 `supportsWorkingModelSwitch`。 |
| **Agent Tab Chat 协调入口** | `CtrlxServerFeature/Coordinators/AppCoordinator+AgentChat.swift` (L148–156, L481–489) | 目标具备原生工作态切换能力且 `needsHumanResponse == false` 时，不再因 `messages.availability` 的普通进行中消息阻断；将 `request.expectedModelConversationID` 透传给 `handleAgentModels` 并保留 `expected.matchesBinding(current)` 与 Workflow 占用拦截。 |
| **Orbie / Orbiter Chat 协调入口** | `CtrlxServerFeature/Coordinators/AppCoordinator+OrbieChat.swift` (L334–347, L552–561) | 目标具备原生工作态切换能力且 `needsHumanResponse == false` 时放开 `messages.availability` 的普通进行中消息阻断，**完整保留 `roleBlockReason`、角色绑定与 Workflow 占用保护**，并透传 `request.expectedModelConversationID`。 |
| **Workflow 模型配置入口** | `CtrlxServerFeature/Coordinators/AppCoordinator+Workflows.swift` (L80–88)、`AgentWorkflowTerminalTransport.swift` (L128–131, L170–173) | `loadModels` 返回 `AgentModelSnapshot`，在 `Prepared` 保存 `(conversationID, expectedSelection, runtimeID)` 并在 `configureModel` 复核。 |

---

## 6. 分阶段实施路线图与验收标准

### Phase 0 — Tab 改名解耦、端到端目标闭环与 Codex 原生控制（优先落地）

- **交付范围**：
  1. **跨端协议与 `PaneState.agentControlTarget` 发布（无循环依赖）**：在 `CtrlxNetworking` 定义 `AgentControlTransport`、`AgentSessionControlTarget`、`AgentSessionRenameFeedback`、`SyncAgentSessionTitle`，扩展 `PaneState.agentControlTarget`、`SetWindowName`、`AgentModelSnapshot`、`AgentModelControls`、`ManageAgentChat`、`ManageOrbieChat`、`SessionStateMessage`（`agentControlProtocolVersion`）与 `CommandResponseMessage`；Native 与 TUI 双写路径均拒绝无原始目标请求；新 Viewer 连接旧 Host 时在 UI 与 `ViewerRelayClient` 发送边界拦截远程 `SetWindowName` 并提示升级 Host。
  2. **Tab 改名解耦、目标绑定与标题新鲜度校验**：打开改名框从 `PaneState.agentControlTarget` 捕获原始目标；阶段 A 递增 `windowRenameRevision`，阶段 B 与纯同步 `SyncAgentSessionTitle` 共用标题新鲜度 + 原始目标复核；无目标时仅改 Tab 且不展示重试按钮；非阻塞轻提示退出 `Terminal Error` 弹窗。
  3. **写入结果 7 态语义与不降级铁律**：落地 `applied / sent / unsupported / notSent / deferred / rejected / uncertain`，`uncertain` 只读回读禁降级 TUI，TUI inline `/rename` 返回 `.sent`。
  4. **原子并发锁序、Workflow 授权与统一 `needsHumanResponse` 阻断**：同会话 `ConfigWriteLock`、严格全局锁序（`AgentWorkflowInputGate → ConfigWriteLock → 同步叶锁`；`workflowInput` 降级复用外层 `gate.workflow` 队列与原 `claim` 不二次入队，外部调用方降级前先释放 `ConfigWriteLock` 且自动改名/纯同步重试显式传 `editsInput: false`）、嵌套原子 `gate.perform(claim) { performConfiguration(launch) }`、普通用户同锁 `performNativeControl`、helper 启动后 `in-flight` 边界与发送前二次核验、Workflow `Prepared` 透传原始 `conversationID` + `expectedSelection`、全入口统一校验 `agentSession.needsHumanResponse`。
  5. **Codex 原生控制与全入口覆盖（严格限定 `distribution == .codex`，隔离 `Traex`）**：
     - `native_chat.py` 对外发布单调 `selectionState` / `hasHadConversation` / `selectionEpoch` 与 `controlCapabilities`（含实验性 `thread/settings/update`）；
     - 落地 `rename` / `models` / `set-model` 子命令与 §5.2 嵌套超时预算；
     - Host 原生路径以已验证 native binding 为权威会话来源，并将已验证目标发布至 `PaneState.agentControlTarget`（保持 `claudeSessionID` / Fork 不变）；Phase 0 即拒绝 `unknown` 与 `switching` 身份；
     - 覆盖 §5.3 全部 UI、Endpoint 构造点、适配层与 Coordinator 入口（含 `AgentChatEndpoint`、`OrbieChatEndpoint`、`ChatPageSnapshot`、`ChatConversationView` 外层按钮、Agent Chat、Orbie、Workflow）。
- **Phase 0 必过验收用例（单测 `./scripts/unit-tests.sh` + 隔离环境实测）**：
  - [ ] **旧端与无目标 A → B 延迟写防护（Native & TUI 双路径）**：同进程、同模型、同 effort 从 A `/resume` 到 B，无 `expectedConversationID` 的延迟模型写请求在 Native 与 TUI 均被拒绝（RPC 与终端按键写入次数均为 0）；
  - [ ] **新 Viewer ↔ 旧 Host 反向改名防护**：用基线旧 Host 配新 Viewer 分别覆盖 `shell → B` 与 `A → B`，确认严格模式下旧 Host 不会收到可触发附属同步的 `SetWindowName`；新 Host 配旧 Viewer 仍可仅改 Tab，新新组合同目标正常同步；
  - [ ] **纯 shell 打开编辑框 → 启动 Agent → 保存防护**：在纯 shell 打开重命名框、启动 Agent 后再点击保存，验证仅修改 Tab 名称（原生 RPC 与终端按键写入次数均为 0），且不展示纯同步重试按钮；
  - [ ] **首轮前未打开模型面板直接改名（Mac & iOS Viewer）**：Codex 首轮前已验证原生 Thread ID、尚无 rollout（`claudeSessionID == nil`），Mac/iOS Viewer 从未打开模型面板直接双击 Tab 改名成功；编辑期间切换会话或无目标时保存，不得向新会话补写；
  - [ ] **编辑框打开后 `/new` 与手动重试前切会话防护**：编辑框打开后 `/new` 不误改新会话；手动重试前切换会话或再次改名，`SyncAgentSessionTitle` 拒绝同步且不重复改 tmux 窗口名；
  - [ ] **连续并发改名防旧覆盖新**：人为延迟 Mac 改名 `X` 的阶段 B，让 iOS 改名 `Y` 先完成阶段 A + 阶段 B，再恢复 `X`，最终 Tab 名称与会话名均为 `Y`，不得补写 `X`；
  - [ ] **Endpoint 编码与 Chat / Orbie / Workflow 全入口目标传递**：在 Endpoint `perform` 边界验证 Agent Chat、Orbie negotiated、Orbie legacy 三种请求编码后均保留原生快照 ID `A`（实例 ID 为空且角色 ID 不变）；三入口与 Workflow 分别验证同目标成功、切会话拒绝、选型变化拒绝、缺字段旧请求拒绝；
  - [ ] **工作态待答问题与 Chat 外层按钮一致性**：分别覆盖普通工作态、工作中出现未答 `pendingQuestionIDs`（`openForm == nil`）、问题解除后恢复、以及打开选择器后新增问题四种场景；Mac、iOS 与 Agent Chat / Orbie 外层按钮行为完全一致，Workflow 占用与身份失效仍禁用；
  - [ ] **Workflow 嵌套原子授权、在途边界、自身降级与防 AB-BA 互锁**：① 配置准备期间收到人工输入或暂停，验证嵌套 `gate.perform { performConfiguration }` 原子阻断；② helper 发送前失配返 `notSent`，发出后响应丢失仅走只读 `thread/read` 回查且绝不重复写/降级 TUI；③ **Workflow 自身降级**：分别让 `configureModel` 收到 `.unsupported` 与 `.notSent(fallbackEligible: true)`，验证复用外层队列与原 `claim`（不二次入队）、授权有效时仅执行一次 TUI 配置、撤销后零写入且后续同窗格人工输入正常完成；④ **跨请求防 AB-BA 互锁**：可控暂停让 Workflow 先占输入队列、令同窗格改名走原生不可用降级分支再恢复 Workflow，验证两者在预算内完成或明确拒绝、无互锁且后续输入正常；
  - [ ] **附属改名降级不破坏 Workflow `claim`（`editsInput: false`）**：先取得 Workflow `claim`，再让自动改名或 `SyncAgentSessionTitle` 降级排队后因标题过期而零写入跳过，确认零写入、`generation` 不变且原 `claim` 仍能通过校验；对照验证真实人工编辑仍递增 `generation` 并使同一 `claim` 失效；
  - [ ] **Codex 0.179.0 隔离实测 & Traex 隔离回归**：真实 TUI + 私有 tmux socket 复验工作态改名/切模型、草稿保留、全局配置不变、不触发模型请求；`distribution == .traex` 永不进入 Codex 原生控制通道。

### Phase 1 — 统一插件控制协议、短时启动等待与 TUI 稳定性改进

- **交付范围**：
  1. 将 Phase 0 的原生控制模式沉淀为 `CtrlxPluginProtocol` 统一多插件接口；
  2. 基于已发布的单调 `initialUnbound` 证据（`selectionState == "initial" && hasHadConversation == false`），按需补充短时有界启动等待（≤ 3s，计入 8s 内层预算）；
  3. TUI 降级路径接入 `settledCapture`、为窗口活动窗格模型调用方（首步及提交选择按键，清理 `Escape` 与固定窗格寻址的 Workflow/Chat/Orbie 除外）补齐 `#{pane_active}` 守卫，以及**仅限整操作首步零写入**的有限重试（最多 2 次）；明确保留共享 `PluginResponseContext` 原样不变与 Claude Code 二次 `/model` 回读。
- **Phase 1 必过验收用例**：
  - [ ] **TUI 模型活动窗格守卫**：在首次提交前和菜单确认前分别切换活动分屏，过期窗口级操作不得继续提交；同时保留「后台窗口中活动窗格可操作」及「Workflow 在非活动分屏中仍可按固定 `paneID` 执行」的对照用例；
  - [ ] **多步 TUI 部分执行不重放**：TUI 多步操作（如 OpenCode `.dialog` 或模型选择器）第 1 步送出后在第 2～4 步失败，确认只做清理（`Escape` / `BSpace`），绝不重放完整操作；
  - [ ] **单调首次启动资格失效**：进程发生过任意会话切换后，即便 `conversationID` 暂时为空，`initialUnbound` 资格永久失效并归为 `switching` / `unknown`；
  - [ ] **既有 `PluginResponseContextTests`、`AgentModelReadRequestsTests`、Claude Code / Traex TUI 回归全绿**。

### Phase 2 — OpenCode、Pi、Antigravity、Claude Code 按实测能力逐个接入

- **交付范围（须各自先完成 §7.2 独立前置实测）**：
  1. **OpenCode**：`plugins/opencode/opencode-bridge/ctrlx.js` 私有控制 socket + `client.session.update` 改名（Model/Variant 视 1.18 SDK 实测决定）；
  2. **Pi**：`plugins/pi/pi-bridge/ctrlx.ts` 私有控制 socket + `ExtensionAPI` 改名与模型控制；
  3. **Antigravity (`agy`)**：实测 `--no-server` 下 `ConversationService/UpdateConversation` 可达性与内存凭证隔离后接入改名；
  4. **Claude Code**：实测新版 CLI 是否存在不污染全局且具备同等权威回读的原生能力；无实证前保持既有二次 `/model` 回读不变。

### 按需延后项（不提前引入复杂度）

- **通用长时延迟收敛机制**：已取消；
- **`AgentModelReadRequests` 读取消 / 写抢占与状态栏轮询调度重构**：待定位到真实竞态或延迟瓶颈后再基于实测数据决策。

---

## 7. 已有验证证据与待实测确认项

### 7.1 已有验证证据（基线 `84095227` & Codex CLI `0.179.0`）

1. **Codex CLI `0.179.0`（真实 TUI + 独立临时环境 + 本地模拟模型）**：
   - 首轮对话前已有可用 Thread ID，支持原生改名；
   - 工作期间支持改名及 `thread/settings/update`；
   - 下一轮经 TUI 或 Native Chat 提交均使用新设置；
   - 终端草稿完整保留，全局配置未改变；
   - 仅修改名称与模型不触发模型请求；
   - `thread/settings/update` 仍为实验性接口，需要运行时 schema 能力检测。
2. **现有 Native Chat 测试与状态机核验**：
   - 现有 Native Chat 35 个测试在基线 `84095227` 全部通过；
   - 独立复现并确认现有 `native_chat.py` `Selection` 状态机在首次启动前与会话切换期间发布的 binding JSON 无法区分（`unverified` 未对外发布），已在本版 §2.1.1 与 §4.2.1 补齐单调状态发布设计。
3. **tmux 3.7b 隔离实测**：
   - 后台窗口可同时满足 `window_active=0` 与 `pane_active=1`，确认现有 `#{pane_active}` 守卫无需放宽。

### 7.2 仍需独立前置实测的确认项（Open Questions）

1. **Codex TUI 外部更新后的视觉刷新（Phase 0 验收核对）**：确认外部调用 `thread/settings/update` 与 `thread/name/set` 后，TUI 底部状态栏/标题展示是否实时同步（不影响服务端下一轮已生效的既定事实）。
2. **OpenCode 1.18 插件 SDK 能力边界（Phase 2 前置）**：实测 `client.session.update` 改名后 TUI 标题刷新表现，以及 SDK 是否支持驱动当前会话 Model / Variant。
3. **Pi 1.7.x `ExtensionAPI` 运行态安全（Phase 2 前置）**：实测外部控制 socket 回调中调用 `pi.setSessionName` / `pi.setModel` / `pi.setThinkingLevel` 的并发安全与 TUI 同步表现。
4. **Antigravity (`agy` 1.6) `--no-server` 下 `ConversationService` 可达性（Phase 2 前置）**：实测 `SessionStart` Hook 子进程是否稳定获取回环 `ANTIGRAVITY_LS_ADDRESS` 与 `ANTIGRAVITY_CSRF_TOKEN`。
5. **Claude Code 2.1.346+ 原生回读能力（Phase 2 前置）**：实测是否存在不污染全局设置且具备同等权威回读证据的原生方案；否则保持二次打开 `/model` 不变。

---

## 8. 关键源码索引

- SPM 依赖图：`CtrlxPackage/Package.swift`
- 跨端命令、窗格状态与模型协议：`CtrlxPackage/Sources/CtrlxNetworking/Models/AgentModelControls.swift`、`CommandModels.swift`、`RelayMessages.swift`、`AgentChat.swift`、`OrbieChat.swift`、`AgentSession.swift`、`AgentFork.swift`
- 插件协议定义：`CtrlxPackage/Sources/CtrlxPluginProtocol/AgentSessionRenaming.swift`、`AgentModelProviding.swift`
- 重命名协调与输入守卫：`CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+AgentTabRename.swift`、`Services/AgentTabRenameInput.swift`、`Views/MainView.swift`、`CtrlxFeature/Views/WindowLayoutView.swift`
- 模型控制协调与全端入口：`CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+AgentModels.swift`、`AppCoordinator+AgentChat.swift`、`AppCoordinator+OrbieChat.swift`、`Models/AgentModelReadRequests.swift`、`Views/AgentModelStatusBar.swift`、`CtrlxFeature/Views/TerminalAgentModelPanel.swift`、`CtrlxCommon/UI/ChatConversationView.swift`、`CtrlxCommon/UI/ChatModelPicker.swift`、`CtrlxCommon/Models/ChatSessionAdapter.swift`、`CtrlxCommon/Models/AgentChatEndpoint.swift`、`CtrlxCommon/Models/OrbieChatEndpoint.swift`、`CtrlxCommon/Services/ViewerRelayClient.swift`
- Workflow 模型准备、授权与输入门控：`CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+Workflows.swift`、`Services/Workflows/AgentWorkflowTerminalTransport.swift`、`Services/Workflows/AgentWorkflowWriteAuthorization.swift`、`Services/Workflows/AgentWorkflowInputGate.swift`、`Services/Workflows/AgentWorkflowTmuxSubmission.swift`、`Services/AgentInteraction/AgentInputWriter.swift`、`Services/AgentInteraction/AgentMessageService.swift`
- 终端快照与原子提交守卫：`CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentModelTmuxSubmission.swift`、`Services/Workflows/AgentWorkflowComposerInspection.swift`、`Services/WorkspaceRecovery/WorkspaceTerminalInputGuard.swift`
- 进程绑定与会话身份：`CtrlxPackage/Sources/CtrlxServerFeature/Models/AgentProcessBinding.swift`、`Plugins/PluginResponseContext.swift`、`Services/AgentSessionIdentityClient.swift`、`Services/CodexProcessSessionReader.swift`、`Managers/MirrorWindowManager.swift`
- 插件与原生通道：`CtrlxPackage/Sources/CodexPluginCore/Resources/native_chat.py`、`CodexNativeChatClient.swift`、`CodexPluginCore+Models.swift`、`CodexDistribution.swift`、`ClaudeCodePluginCore+Models.swift`、`plugins/opencode/opencode-bridge/ctrlx.js`、`plugins/pi/pi-bridge/ctrlx.ts`、`plugins/antigravity/scripts/hook.py`、`docs/plugins/traex.md`

---

## 9. 实施记录与验证证据

- **Phase 0 / Phase 1 已落地**：
  - 跨端协议（`CtrlxNetworking`）：`AgentControlWire.protocolVersion = 2`、`AgentControlTransport`、`AgentSessionControlTarget`、`AgentSessionRenameFeedback`（7 态）、`SyncAgentSessionTitle`、`SetWindowName.expectedAgentTarget`、`SessionStateMessage.agentControlProtocolVersion`、`PaneState.agentControlTarget`、`AgentModelSnapshot` 能力字段、`AgentModelControls.expectedConversationID`、`ManageAgentChat/ManageOrbieChat.expectedModelConversationID`、`AgentChatSnapshot/OrbieChatSnapshot.supportsWorkingModelSwitch`、超时对齐（20s / 25s）与旧 Host 门禁。
  - 插件协议与 Codex 原生通道（`CtrlxPluginProtocol` / `CodexPluginCore`）：四态身份（`initialUnbound` / `switching` / `unknown` / `verified`）、`AgentSessionControlContext`、`AgentControlWriteOutcome`（7 态）、`native_chat.py` 单调状态发布 + 运行时 schema 探测 + `rename` / `models` / `set-model` 原生 RPC 与 post-send 只读回查；`distribution == .traex` 严格隔离。
  - Host 控制面与锁序（`CtrlxServerFeature`）：`AgentPaneConfigWriteLock`、`AgentWorkflowInputGate` 单锁原子校验与 `performNativeControl`、二阶段解耦 Tab 改名 + 标题新鲜度守卫 + 有限首次启动等待（≤ 3s）+ 纯同步重试 `SyncAgentSessionTitle`、原生优先模型读写与 `.uncertain` 禁降级、Workflow `PreparedModelTarget` 保留与 TUI 自回退复用外层租约、TUI 首步最多 2 次零写入重试与 `#{pane_active}` 窗口活动守卫。
  - Mac / iOS / Chat UI（`CtrlxCommon` / `CtrlxServerFeature` / `CtrlxFeature`）：共享非阻塞 `AgentSessionRenameBannerView`（仅 `canRetry && target != nil` 时展示重试）、`needsHumanResponse` 与 `allowsSwitchWhileWorking` 放行规则、旧 Host 门禁与空 `conversationID` 禁用。
- **Phase 2 已落地与实测能力边界**：
  - **OpenCode（实测 CLI `1.18.21`）**：在 `plugins/opencode/opencode-bridge/ctrlx.js`（同步至 `PluginBundles`）暴露按进程隔离的私密 Unix 控制 socket（`0700`/`0600` + `LOCAL_PEERPID` 鉴权），通过 `client.session.update` + `client.session.get` 实现原生改名并保留 TUI dialog 回退。
  - **Antigravity（实测 CLI `1.6.1`）**：`plugins/antigravity/scripts/hook.py`（同步至 `PluginBundles`）仅向私密 ingress 传递 loopback LS 凭据，`AntigravityPluginCore` 在转发 sidecar 前剥离凭据并仅驻留内存，提供 `ConversationService/UpdateConversation` + `GetConversation` 原生改名并保留 `/rename` 回退。
  - **Claude Code（实测 CLI `2.1.346`）**：维持 Session-only `'s'` 提交与二次打开 `/model` 权威回读。
  - **Pi**：本机未安装 `pi` CLI，未宣称原生控制能力，保持既有 TUI 路径。
- **隔离真机 `codex-cli 0.179.0` + `tmux 3.7b` 验收证据**：
  - 使用独立 `HOME`/`CODEX_HOME`、独立 tmux socket 与本地 loopback 模拟 Provider 验证：首轮对话前已发布 `selectionState="verified"`、`hasHadConversation=true`、`selectionEpoch=1` 及 4 项原生控制能力；终端存在未发送草稿时 `rename` 返回 `applied`、`models` 返回 12 个模型且 `allowsSwitchWhileWorking=true`、陈旧 `expectedModel` 返回 `notSent(fallbackEligible: false)`、`set-model` 成功切换并经 `thread/read` 回读确认；全程终端草稿完好、`config.toml` 字节零变更、模拟 Provider 收到 0 次模型请求；`/new` 后 `selectionEpoch` 递增且针对旧 `conversationID` 的改名被 `notSent(fallbackEligible: false)` 拦截。
