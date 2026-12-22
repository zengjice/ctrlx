# CtrlX CLI 全量能力补齐技术方案

- **版本**：v1.0
- **状态**：Design Proposal
- **基线提交**：`259bd84d`（`control-plane` 已 fast-forward 合入 `main` / `v3.1.50`）
- **关联文档**：
  - [CLI 安装与入口说明](ctrlx-cli-api.md)
  - [完整 CLI 与 JSON-RPC 参考](../CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md)
  - [Agent 会话控制面设计](agent-session-control-plane-design.md)
  - [Agent 身份模型契约](agent-identity.md) 与 [身份加固方案](agent-identity-hardening-design.md)
  - [v3.1.34 CLI 五批次升级记录](v3.1.34/cli-upgrade/IMPLEMENTATION_PLAN.md)

---

## 1. 背景、现状与目标

### 1.1 现状与核心矛盾

截至基线 `259bd84d`，CtrlX Mac Host / Viewer / Relay 协议已经演进为包含 **59 个 `CommandType`**、实时 `SessionState` 快照、有序终端流、交互表单提交、Agent 会话控制面（原生改名 + 模型/Effort 切换）、Workflow 多步编排、Orbiter Bot 调度、Host 文件/资源 Tab、多 Host 远程协同与运维 Dashboard 的完整工作台。

与此同时，`CtrlxCLI` 目前拥有 22 个命令文件（覆盖基础 Room/Window/Pane/Input/Notify/Edit/Apply、Plugin/AgentPlugin、Room Notes、Cache/Relay 测速、只读 Hosts 诊断，以及面向特定调用进程的 `agent` / `workflow` / `orbie` / `context` / `browser` / `ios`），存在 **5 类结构性缺漏**：

1. **刚落地的 Agent 控制面与身份加固能力几乎未暴露到 CLI**：`agentModelControls`、`syncAgentSessionTitle`、`setYoloMode`、`trustAgentHooks`、`markHandled`、`restartAgentSession`、`recoverWorkspacePane` 全部缺失；`rename-window` 仍直调裸 `tmux.renameWindow` 绕过 `renameTerminalWindow`；`list-panes` / `identify` / `hosts workspace` 仍停留在 `has_agent_session` 或 `claudeSessionID`，未反映双轨 `agentControlTarget`。
2. **强进程树鉴权造成人类操作者与自动化脚本盲区**：`orbie`、`agent`、`workflow`、`context`、`browser`、`ios` 强绑定内核祖先进程（`LOCAL_PEERPID`），普通终端/脚本/CI 无法管理 Workflow、Orbiter Bot、指定窗格的 Agent 控制与 Fork；即便在 Orbie 内部，也缺 Orbiter Bot 生命周期（`saveBot`/`changeBotState`/`runBotNow`/`clearBotBaseline`）与 Workflow 删除/催办/审批/附件管理，且 `orbie workflows start` 漏暴露了 `--notify`。
3. **工作区与资源管理不完整**：Host 文件 Tab（`.browseFiles`）、资源 Tab 与授权（`.resourceTab`）、Tab 移动/分组/重排（`.moveAgentTab`/`moveTmuxWindows`/`editSessionTabLayout`/`setSharedTerminalLayout`）、`rename-room`、创建命令的 `--plugin`/`--provider`/`--worktree`、`paste`/`send-raw`/`drop-files`、以及 RPC-only 的 `system.set_env` / `pane.set_layout` 均未提供完整 CLI 入口。
4. **缺少跨 Host 转发、事件流订阅与运维状态查询**：`hosts workspace` 仅读本地 Viewer 缓存的只读快照，无 `--host <pairID>` 远程命令转发；Unix Socket 纯同步一问一答，无 `events` / `wait` / `stream` / 真推送 `plugin logs -f --json`；缺少 Dashboard/配额、App 更新、配对/订阅/Feishu 状态查询。
5. **CLI 契约一致性与现存缺陷**：`notify`/`identify`/`edit` 忽略 `--pane`；`edit` 忽略 `response.ok`；`--json` 错误与成功包络在多个命令间分裂；`LocalRPCCommand` 每次请求前多打一次 `system.capabilities` RTT；文档示例字段名（驼峰）与实际 JSON（snake_case）漂移。

### 1.2 设计目标与核心原则

1. **复用 Host 既有单一事实源（Zero Duplicate Business Logic）**：CLI 服务端路由只负责参数解析、权限校验与 DTO 映射，直接调用 `AppCoordinator` 与各既有 Service（`renameTerminalWindow`、`handleAgentModels`、`AgentWorkflowService`、`HostFileBrowser`、`ViewerConnectionManager` 等），不另起炉灶。
2. **安全优先，绝不破坏防 Agent 越权边界**：所有新增能力必须先纳入显式权限分层，防止运行在 tmux 内的编码 Agent 通过本地 Unix Socket 自我审批 Workflow、静默开启 YOLO、篡改其他 Host 或伪造身份。
3. **身份安全与零破坏兼容**：所有 Agent 配置写入必须遵循控制面 `protocolVersion == 2` 契约（强绑定 `expectedConversationID` + `runtimeID` + `WorkspacePaneIdentity`）；所有既有 CLI 子命令、旧别名（`list-sessions`/`--session`）、旧 JSON 字段（`has_agent_session`）与退出码（`0`/`1`/`2`/`3`）100% 保持兼容。
4. **KISS / YAGNI 与分阶段交付**：优先交付高收益的 P0（控制面 + 基础一致性修复），再按 Phase 1（操作者编排 + 文件资源 + 运维）与 Phase 2（NDJSON 订阅流 + `--host` 远程转发）逐步推进；不引入外部后台守护进程，不引入 Swift Package 循环依赖。

### 1.3 明确非目标（Out of Scope）

- **不构建脱离 Mac App 独立直连 Relay 的 CLI 客户端**：远程 Host 控制复用本机已配对的 Mac App（`ViewerConnectionManager`），避免在 CLI 内复制 E2EE 密钥管理、配对与会话同步状态机。
- **不提供绕过人机确认的静默提权开关**：Workflow 人工门禁审批（`decideApproval`）、开启 YOLO、Hook 信任、权限/Plan 审批、配对/解绑、App 更新安装，禁止任何 Agent 子进程调用，也禁止用无验证的 `--force` 绕过人工确认。
- **不暴露凭据、Token 或私密原始路径**：Dashboard、配对、订阅、Browser/Simulator、Host 诊断响应严禁输出 Keychain 密钥、Relay Token、License Key 明文、Browser CSRF/Cookie 或原生 transcript 私有路径。
- **暂不将实验性 Agent Chat 全量写控制纳入 P0**：沿用 [v3.1.34 CLI 升级结论](v3.1.34/cli-upgrade/IMPLEMENTATION_PLAN.md)，实验性 Chat 双视图的完整写控制待 UI/协议彻底收敛后再评估。

---

## 2. 安全与权限边界模型

### 2.1 核心威胁模型

macOS 上本机所有同 UID 进程均可连接 `$TMPDIR/ctrlx.sock`，这既包括用户在 Terminal / Raycast / 脚本中执行的命令，也包括**运行在 CtrlX 管理的 tmux pane 内的任意编码 Agent（及其子 shell / 工具进程）**。

因此，仅凭 Unix Socket 文件权限（`0600`）**不能**区分「人类操作者」与「受控 Agent」。如果将 `workflow approve`、`agent yolo on`、`orbiter save/run-now` 或 `--host <pairID>` 写命令无差别开放给所有本地 Socket 连接，则正在执行任务或等待人工审批的 Agent 即可自我提权。

### 2.2 四级调用者权限分层（`CLICallerAuthority`）

在 `APISocketServer` 层，对除 `system.ping`/`system.capabilities`/`system.diagnostics` 外的所有需要鉴权的请求统一采集内核 `LOCAL_PEERPID` 完整祖先链（复用 `PluginIngressPeerClient.capture(fd)`），由新建的轻量化分类器 `CLICallerAuthorizer`（位于 `CtrlxServerFeature/Services/`）按如下 4 级判定：

```mermaid
flowchart TD
    A["Unix Socket 请求到达 APISocketServer"] --> B["采集内核 PluginIngressPeer (LOCAL_PEERPID 祖先链)"]
    B --> C{"目标方法所需权限级别"}
    C -->|"Tier 0: General Local"| D["放行: 只读查询 / 基础 tmux / Notes / Cache / Relay 测速"]
    C -->|"Tier 1: Self-Agent"| E{"peer 精确匹配单一活跃 Agent 实例且对话已核实?"}
    E -->|"是"| F["放行: 仅限调用者自身实例 (agent/workflow/context/browser/ios)"]
    E -->|"否"| X["拒绝: agent_denied / workflow_denied"]
    C -->|"Tier 2: Orbie-Only"| G{"peer 匹配已启用主 Orbie 实例与当前对话?"}
    G -->|"是"| H["放行: orbie.* 委派/编排/词表"]
    G -->|"否"| X
    C -->|"Tier 3: Operator-Only"| I{"peer 祖先链是否落入任一受管 Agent 进程树或 Agent pane?"}
    I -->|"是 (Agent 子进程)"| Y["硬拒绝: operator_only (禁止 Agent 自我提权)"]
    I -->|"否 (非 Agent 操作者)"| J{"Tier 3A 还是 Tier 3B?"}
    J -->|"Tier 3A: 常规运维/编排"| K{"Host 设置允许 Operator CLI? (默认开或按项配置)"}
    K -->|"是"| L["放行: Workflow 启停 / Orbiter / 跨 pane 控制 / Files 写 / --host 转发"]
    K -->|"否"| Y
    J -->|"Tier 3B: 高危人工门禁"| M["触发 Host 确认弹窗并阻塞等待 (同 edit 模式) 或要求 App/iOS 确认"]
```

| 级别 | 允许调用方 | 校验机制（不信任 JSON 与环境变量） | 适用命令示例 |
| --- | --- | --- | --- |
| **Tier 0** | 任意同 UID 本机进程 | 无额外进程树限制（保留既有行为） | `list-rooms/windows/panes`、`identify`、`hosts list/workspace`、`dashboard`、`usage`、`notes`、`cache`、`relay speed-test`、`doctor`、`agent inspect`、`agent model list`、`workflow list/show/runs/run`、`orbiter list/show`、`events`、`wait` |
| **Tier 1** | 单个已核实活跃 Agent 进程自身 | `peer.contains(processID, runtimeID)` 精确命中唯一活跃实例 + `AgentForkSource` / `AgentSessionControlTarget` 复核 | `agent current/receipt/fork`、`context read`、`workflow status/attachments/complete-step/exit-loop/finish`、`browser`、`ios`、以及自控 `agent model set`（仍受 `AgentWorkflowInputGate` 拦截） |
| **Tier 2** | 已启用主 Orbie 进程 | `OrbieRecord.currentInstance` + `peer` + 原生对话 ID 校验（现有 `OrbieQueryService` 逻辑不变） | `orbie.*` 全部方法 |
| **Tier 3A** | 本机非 Agent 操作者（人类终端/脚本/CI） | **反向祖先校验**：`peer.processes` 中无任何 PID 命中活跃 Agent 实例或其所在 tmux pane 的 `pane_pid`；同时支持 `Settings → CLI` 总开关关闭外部写入 | `workflow start/pause/resume/end/save/delete/remind/accept-background`、`orbiter create/save/enable/disable/delete/run-now/clear-baseline`、跨 pane `agent model set` / `agent restart` / `agent recover` / `agent mark-handled` / `agent yolo off`、`move-tab`、`files save-markdown/upload`、`resources authorize/revoke`、`--host <pairID>` 写命令 |
| **Tier 3B** | 必须人工确认的高危门禁 | 满足 Tier 3A **且** Host 侧弹出确认 Sheet（展示目标 Host/Room/Pane/精确提案摘要，阻塞直到用户点确认或取消，超时自动取消） | `workflow approve/reject`（`decideApproval`）、`agent yolo on`、`agent trust-hooks`、`agent form respond`、`app update install`、`pairing code/unpair` |

### 2.3 关键防绕过边界说明

1. **为什么检查「Agent 进程树 + Agent pane shell 树」而不仅仅是 `$TMUX_PANE`？**
   - Agent 可以通过 `env -u TMUX_PANE` 擦除环境变量，但无法伪造内核 `LOCAL_PEERPID` 及其 `proc_pidinfo` 父进程链。
   - 分类器同时检查两处真实来源：① `AgentRuntimeCatalog` / `MirrorWindowManager` 中所有活跃 Agent 的 `(processID, runtimeID)`；② `TmuxService` 最近权威快照中已识别运行 Agent 的 pane 的 `pane_pid`（防止 Agent 通过背景子 shell 脱离自身直接进程树但仍归属于该 pane）。
   - 若 `peer` 采集失败（`peer == nil`），Tier 1 / 2 / 3 一律 **fail-closed** 拒绝。
2. **Tier 3B 的无界面/超时行为**：
   - 若 Mac 处于锁屏、无活跃确认或超过确认超时（默认 60 秒），返回结构化错误 `approval_cancelled` / `approval_timeout`，绝不自动降级为静默放行。
   - 允许在 `workflow approvals`（Tier 0）中查询待审批项详情及摘要，再通过 `workflow approve`（Tier 3B）拉起 Host 确认弹窗，既保持 CLI 工作流闭环，又恪守「只有人类能批准精确提案」的安全契约。

---

## 3. 协议层演进与一致性治理

### 3.1 JSON-RPC 统一契约与客户端清理

| 问题点 | 当前现状 | 改造方案（保持向后兼容） |
| --- | --- | --- |
| `--json` 错误格式分裂 | `apply`、`wait-ready`、`plugin install`、`edit`、`browser`、`ios` 在 `--json` 下遇本地/超时/参数校验错误输出纯文本到 stderr | 抽统一辅助 `CLIRunner.emitError(code:message:json:exitCode:)`：开启 `--json` 时一律向 stdout 输出标准 `{"id", "ok": false, "error": {"code", "message"}}` 并返回对应非零退出码（`apply` 保留 exit 2/3）。 |
| `ctrlx edit` 忽略 RPC 错误 | `EditCommand.swift:33` 丢弃 `SocketClient.send` 返回值 | 改走 `executeRequest(method: "editor.open", ...)`，校验 `response.ok`，失败时非零退出（匹配 `$VISUAL`/`git` 约定）；保留无超时阻塞等待用户提交。 |
| 全局 `--pane` 静默被忽略 | `notify`、`identify`、`edit` 直接读 `$TMUX_PANE` | 统一改为 `options.pane ?? options.callingPaneId`；`set-title`/`set-color`/`set-emoji`/`set-pinned` 显式接受 `--pane`（反查所属 Room）并拒绝 `--window`（报错提示，不再静默忽略）。 |
| `LocalRPCCommand` 能力预检 | `NotesCommands.swift:31` 在调用前发送 `system.capabilities` | 保留前置 `system.capabilities` 探测以兼容老版本 Host 与既有回归契约（`test_cli_upgrade.py` 要求对不支持 `notes.setReminderDate` 的老 Host 在单次探测后即拒绝 `--due`，避免参数被静默忽略）；`--host <pairID>` 远程模式同样通过 `CLIRemoteHostBridge` 返回远端能力集。 |
| 人类输出 vs `--json` 混淆 | `LocalRPCCommand` 子命令在未传 `--json` 时仍输出紧凑 JSON | 为 `hosts`、`notes list`、`agent inspect`、`agent model list`、`cache`、`relay`、`dashboard`、`doctor`、`workflow`、`orbiter` 补齐简洁 TSV/键值排版；`--json` 统一输出完整 `JSONRPCResponse` 包络。`find-emoji --json` 保留既有裸数组输出以防破坏老脚本，新增 `--envelope` 或在文档显式标注特例。 |
| `browser` / `ios` 选项隔离 | 不含 `GlobalOptions`（无 `--json`，`browser` 无 `--socket`） | 保持现有默认输出格式兼容（已深度集成在 `agent-browser`/`agent-ios` skill 中），为其补齐 `--socket`（`browser` 透传给引导 `browser.start`）与统一错误 JSON 结构化选项，不破坏现有 skill 解析。 |

### 3.2 NDJSON 增量订阅流协议（Phase 2）

保持 `AF_UNIX, SOCK_STREAM` 换行分隔 JSON 帧不变，零新增端口或协议栈：

- **请求格式**：普通 `JSONRPCRequest`，方法名属流式域（`events.subscribe`、`terminal.stream`、`plugin.logs.stream`）。
- **响应帧序列**：
  1. **握手帧**（1 帧）：
     ```json
     {"id":"req-1","ok":true,"stream":true,"result":{"subscription_id":"uuid","topics":["agent","workflow"]}}
     ```
  2. **事件帧**（0..N 帧）：
     ```json
     {"id":"req-1","event":"agent.status","seq":42,"ts":"2026-12-22T08:10:00Z","data":{"host":"local","pane_id":"%3","plugin_id":"codex","state":"idle","conversation_id":"..."}}
     ```
  3. **终止帧**（正常结束或服务端主动断开）：
     ```json
     {"id":"req-1","event":"stream.end","reason":"completed|client_closed|stream_lagged|host_shutting_down"}
     ```
- **背压与隔离护栏**：
  - `APISocketServer` 识别流式方法后，将该 `fd` 移交独立的 `APISubscriptionSession` Task，**不再占用普通请求循环**；
  - 每个连接配置有界缓冲（上限 256 帧 / 4 MiB）与单帧写超时（2 秒），慢消费者直接发送 `stream_lagged` 并关闭连接，**绝不反压 `MirrorWindowManager`、`PaneStreamManager` 或键盘输入循环**；
  - `SocketClient` 新增 `stream(_:onFrame:)` 逐行回调读取，并监听 `SIGINT`/`SIGTERM` 优雅关闭套接字。

### 3.3 多 Host 远程转发协议（`--host`，Phase 2）

```mermaid
flowchart LR
    CLI["ctrlx --host PAIR_ID <cmd>"] -->|"Unix Socket JSON-RPC\n(params.host = PAIR_ID)"| Sock["本机 APISocketServer\n(Tier 3A 鉴权)"]
    Sock --> Bridge["CLIRemoteHostBridge"]
    Bridge -->|"校验 connection & capability"| VCM["ViewerConnectionManager\n.connection(for: PAIR_ID)"]
    VCM -->|"E2EE CommandType"| Relay["Relay"]
    Relay -->|"E2EE"| Remote["远端 Mac Host\nAppCoordinator.handleCommand"]
    Remote -->|"CommandResponseMessage"| Bridge
    Bridge -->|"标准 JSONRPCResponse"| CLI
```

- **设计要点**：
  - `GlobalOptions` 新增 `@Option(name: .long, help: "Target Host: local (default) or a pair ID from hosts list") var host: String?`。
  - 默认 `nil` 或 `"local"` 走现有本机逻辑，**零性能与兼容影响**。
  - 指定非 `"local"` 的 `pairID` 时：
    1. 校验 `pairID` 属于 `settings.pairedHosts`，否则返回 `not_found`；
    2. 校验 `ViewerConnection.isHostConnected == true`，离线时**不静默重连**，直接返回 `host_offline`（另提供显式 `hosts reconnect <pairID>`）；
    3. 校验远端 `SessionState` 协商能力位（如 `supportsAgentModelControls`、`supportsAgentTabRenameV2`、`supportsRoomNotes`、`supportsBrowseFiles`），不支持时返回 `unsupported_on_remote_host`；
    4. 写操作强制要求 **Tier 3A**（禁止本机受管 Agent 跨机器横向操作远端 Host）；
    5. 通过 `ViewerConnection.sendCommand(...)` 透传既有 `CommandSpec`，响应包装回标准 `JSONRPCResponse`，并附加 `"host": pairID` 字段；
    6. **严格区分远端路径与本机路径**：`files list/read/search`、`new-room --path`、`start-project <path>` 等路径参数在远程模式下原样交由远端 Host 解析，CLI 不调用 `localCLIPath()` 展开本机 `~` 或拼接本机 CWD（本地文件上传/下载的本地侧路径才用 `localCLIPath()`）。

---

## 4. 分领域全量能力补齐详细设计

### 4.1 Phase 0（P0）：Agent 控制面 CLI + 基础模型增强 + 缺陷收口

#### 4.1.1 基础查询模型向后兼容增强

1. **扩展 `APIPaneInfo`**（影响 `list-panes`、`identify`）：
   - 保留全部既有字段（`id`, `index`, `is_active`, `command`, `cwd`, `width`, `height`, `window_id`, `has_agent_session`）。
   - 新增字段（全为可空或标量，旧解析器自动忽略）：
     - `plugin_id: String?`
     - `agent_state: String?`（`idle` / `working` / `waiting` / `unknown`）
     - `conversation_id: String?`（`PaneState.effectiveControlConversationID`，即双轨有效对话 ID）
     - `control_target: Object?`（`workspace_pane`, `plugin_id`, `runtime_id`, `conversation_id` — 来自 `PaneState.agentControlTarget`）
     - `yolo_mode: Bool?`
     - `permission_mode: String?`
     - `has_open_form: Bool`
     - `progress: Object?`（`kind`, `percent`）
2. **扩展 `hosts workspace`**（`HostDiagnosticsCLI.swift`）：
   - 在每条 pane 投影中保留既有 `conversation_id`（`claudeSessionID`），增补 `control_target`、`agent_state`、`yolo_mode`、`permission_mode`、`open_form`（仅含 `request_id`、`kind`、`title`，不含敏感输入正文）。
3. **新增 `ctrlx agent inspect [--pane %N]`（RPC: `agent.inspect`，Tier 0 只读）**：
   - 允许本机用户或脚本按 `--pane`（缺省 `$TMUX_PANE`）检查任意窗格的 Agent 运行身份、`control_target`、`claude_session_id`、当前状态、待答表单摘要、以及是否处于活跃 Workflow 占用中。

#### 4.1.2 Agent Session Control Plane 命令族

| CLI 命令 | JSON-RPC 方法 | 权限 | 复用 Host 入口 | 关键参数与语义 |
| --- | --- | --- | --- | --- |
| `ctrlx rename-window <id> <name> [--sync-agent] [--expected-conversation <id>] [--expected-runtime <id>]` | `window.set_name` | Tier 0（默认仅改 Tab；`--sync-agent` 仅同步已验证绑定） | `AppCoordinator.renameTerminalWindow` | 不带 `--sync-agent` 时传 `expectedAgentTarget: nil`（零破坏旧脚本，仅执行 Stage A 改 tmux Tab 名并推进 `windowRenameRevisions`）；带 `--sync-agent` 时复用 `windowManager.liveAgentControlTarget`（若传了 `--expected-conversation`/`--expected-runtime` 则强校验一致），执行 Stage A + Stage B 原生优先改名，返回 `{"renamed": true, "agent_sync": {"outcome", "message", "can_retry"}}`。Tab 改名成功即退出 0，调用方按 `agent_sync.outcome` 判定是否需重试。 |
| `ctrlx agent sync-title <window_id> <title> --conversation <id> --runtime <id>` | `agent.title.sync` | Tier 1（自控）或 Tier 3A | `AppCoordinator.syncAgentSessionTitle` | 纯同步手动重试：校验窗口与原始 `AgentSessionControlTarget`，**绝不再次调用 `tmux rename-window`**，返回完整 `AgentSessionRenameFeedback`。 |
| `ctrlx agent model list [--pane %N] [--refresh]` | `agent.model.list` | Tier 0 | `AppCoordinator.handleAgentModels`（`selection: nil`） | 返回完整 `AgentModelSnapshot`：`runtime_id`、`conversation_id`、`control_transport`、`allows_switch_while_working`、`selection`（`model`/`effort`）、`models[]`、`unavailable_reason`、`catalog_warning`。 |
| `ctrlx agent model set <model> [--effort <e>] [--pane %N] --expected-conversation <id> [--expected-runtime <id>] [--expected-model <m>] [--expected-effort <e>]` | `agent.model.set` | Tier 1（自控）或 Tier 3A | `AppCoordinator.handleAgentModels`（带 `selection`） | **强制要求 `--expected-conversation`**（与控制面 `protocolVersion == 2` 对齐，杜绝会话切换后误写）；复用 `AgentPaneConfigWriteLock`、`AgentWorkflowInputGate` 与原生/TUI 路由；超时期限 25 秒（与 `AgentModelControls.commandTimeout` 一致），超时不重试。 |
| `ctrlx agent model shortcuts <show\|hide> [--pane %N]` | `agent.model.shortcuts` | Tier 3A | `AppCoordinator` `.setAgentModelShortcuts` | 设置当前 pane 的模型快捷入口可见性。 |

#### 4.1.3 Agent 权限、状态与生命周期控制

| CLI 命令 | JSON-RPC 方法 | 权限 | 复用 Host 入口 | 说明 |
| --- | --- | --- | --- | --- |
| `ctrlx agent yolo status [--pane %N]` | `agent.yolo.get` | Tier 0 | `MirrorWindowManager.isYoloModeEnabled` | 查询当前窗格 YOLO 模式与权限模式。 |
| `ctrlx agent yolo <on\|off> [--pane %N]` | `agent.yolo.set` | `off`: Tier 3A；`on`: **Tier 3B** | `AppCoordinator` `.setYoloMode` | 开启 YOLO 会自动放行可自批权限，故强制 Tier 3B；关闭属降权，Tier 3A 即可执行。 |
| `ctrlx agent trust-hooks [--pane %N]` | `agent.hooks.trust` | **Tier 3B** | `AppCoordinator+HookTrust` | 触发受保护的 Hook 信任授权。 |
| `ctrlx agent mark-handled [--pane %N \| --room NAME]` | `agent.mark_handled` | Tier 3A | `AppCoordinator` `.markHandled` | 清除待处理红点并广播 iOS 角标更新。 |
| `ctrlx agent restart [--pane %N] [--logout]` | `agent.restart` | Tier 3A | `AppCoordinator+AgentRestart` | 重启并恢复当前已核实会话；`--logout` 对应 `logoutBeforeResume`。 |
| `ctrlx agent recover <resume\|shell> [--pane %N]` | `agent.recover` | Tier 3A | `AppCoordinator` `.recoverWorkspacePane` | 对崩溃/待恢复窗格执行恢复 Agent 或回退 Shell。 |
| `ctrlx agent handoff retry [--pane %N]` | `agent.handoff.retry` | Tier 3A | `AppCoordinator+AgentHandoff.retry` | 重试超时未投递的跨 Agent Handoff 续写提示。 |
| `ctrlx agent form list [--pane %N]` | `agent.form.list` | Tier 0 | `MirrorWindowManager.paneStates` | 列出当前打开的权限/问答/Plan 表单 `request_id`、选项与类型。 |
| `ctrlx agent form respond --request-id <id> --pane %N [--allow\|--deny\|--choice <idx>\|--text <str>]` | `agent.form.respond` | **Tier 3B** | `AgentResponseSubmissionGuard` + `deliverPluginResponse` | 校验 `openFormRequestID == request_id` 与实时工作区身份，经人类确认后投递，严禁 Agent 自我批准权限。 |

#### 4.1.4 P0 存量缺陷修复与文档同步

1. 修复 `NotifyCommand`、`IdentifyCommand`、`EditCommand` 忽略 `--pane`；
2. 修复 `EditCommand` 未检验 `response.ok` 且缺少 `--json` 错误输出；
3. `SetTitleCommand`、`SetColorCommand`、`SetEmojiCommand`、`SetPinnedCommand` 支持显式 `--pane` 反查 Room，并在传入 `--window` 时报错提示；
4. `OrbieWorkflowsStartCommand` 补齐 `--notify`（透传至 `orbie.workflows.start` 服务端已有字段 `notify`）；
5. 移除 `LocalRPCCommand` 每次请求前的冗余 `system.capabilities` 调用；
6. 同步修复 [ctrlx-cli-api.md](../CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md) 中的字段大小写漂移（`hasClaudeSession` → `has_agent_session` 等）、`capabilities` 示例与缺失的 `set-pinned` 章节，并更新 `plugin/ctrlx/skills/ctrlx-cli/`（同步运行 `scripts/check-agent-skill-versions.py` 与 `scripts/sync-codex-skills.sh`）。

---

### 4.2 Phase 1（P1）：操作者编排、工作区资源与运维查询

#### 4.2.1 面向本机操作者的 Workflow 与 Orbiter CLI

**设计决策**：不破坏既有 `ctrlx workflow`（5 个 Tier 1 参与者命令）和 `ctrlx orbie`（Tier 2 Orbie 专用命令）的权限与语义边界：

1. **在 `ctrlx workflow` 下新增操作者子命令**（Tier 0 只读 / Tier 3A 运维 / Tier 3B 人工审批），全部复用 `AppCoordinator.handleAgentWorkflowRequest(_:operatorName: "CLI")`：
   - **只读（Tier 0）**：
     - `workflow templates` / `workflow template <scenario> [--commit|--publish] [--no-artifacts] [--output FILE]`
     - `workflow list [--query Q] [--tag TAG] [--limit N] [--offset N]`
     - `workflow show <workflow_id>`
     - `workflow runs [<workflow_id>] [--limit N]`
     - `workflow run <run_id>`
     - `workflow invocations <run_id>` / `workflow text <run_id> --invocation <id> --kind input|result`
     - `workflow approvals [<run_id>]`（列出待审批门禁、变更摘要与产物校验状态）
   - **运维写操作（Tier 3A）**：
     - `workflow validate --file <json>` / `workflow save --file <json> [--revision N]` / `workflow delete <workflow_id> --revision N`
     - `workflow start <workflow_id> --revision N --request-id <uuid> --expires-at <iso8601> [--task STR|--task-file FILE] [--attachment <uuid>...] [--bindings FILE] [--notify]`
     - `workflow pause <run_id> --revision N` / `workflow resume <run_id> --revision N [--expires-at <iso8601>] [--round-limit N]` / `workflow renew <run_id> --revision N --expires-at <iso8601>`
     - `workflow remind <run_id> --revision N` / `workflow end <run_id> --revision N` / `workflow delete-run <run_id>`
     - `workflow background-result <run_id> [invocation_id]` / `workflow accept-background <run_id> [invocation_id] --revision N --sha256 <hex>`（`--sha256` 强制核对已审阅后台回复摘要，防 TOCTOU 盲确认）
     - `workflow attachment upload <file>`（返回 `attachment_id`，供 `workflow start --attachment <uuid>` 在启动冻结 `initialInput` 时关联） / `workflow attachment discard <attachment_id>`
   - **人工审批门禁（Tier 3B）**：
     - `workflow approve <run_id> --approval-id <uuid> [--note TEXT]` / `workflow reject <run_id> --approval-id <uuid> [--note TEXT]`：必须经 Tier 3B Host 人工确认弹窗核验精确提案后才调用 `.decideApproval`，绝不向 Agent 开放。
2. **新增独立顶层 `ctrlx orbiter` 命令组**（复用 `AppCoordinator+OrbieChat.swift` 与 `OrbiterBots.swift`）：
   - **只读（Tier 0）**：
     - `orbiter list` / `orbiter directory [--offset N]`（返回可复用的会话 ID `bot/<uuid>` 与状态）
     - `orbiter show <id>`（输出 `id: bot/<uuid>`、`revision` 等信息，供后续读写命令直接复用）
     - `orbiter settings [<id>]`（省略 `<id>` 时仅当存在唯一活跃 Orbiter 自动解析，否则 fail-closed 提示指定 `<id>`）
     - `orbiter history <id> [--limit N] [--ending-at <msg_uuid>]`（支持有界条数限制与游标翻页）
     - `orbiter draft <id> [--message-id <msg_uuid>]`（省略 `--message-id` 时仅当会话中存在唯一已验证回复时自动解析，否则需从 `orbiter history <id>` 指定 `--message-id`）
   - **管理写操作（Tier 3A，保留乐观锁 `--revision` 与基线防误删校验，版本号和基线 ID 均来自 `orbiter show <id> --json`）**：
     - `orbiter prepare <id> --revision N`
     - `orbiter save --file <json>`
     - `orbiter enable <id> --revision N` / `orbiter disable <id> --revision N` / `orbiter delete <id> --revision N`（复用 `.changeBotState`）
     - `orbiter run-now <id> --revision N [--message-id <uuid>]`（复用 `.runBotNow`）
     - `orbiter clear-baseline <id> --revision N --expected-baseline <msg_uuid>`（复用 `.clearBotBaseline`）
     - `orbiter send <id> (--text <str> | <text>) [--message-id <uuid>] [--revision N]`
     - `orbiter restore <id>` / `orbiter open <id>` / `orbiter dismiss-suggestion <id> --message-id <msg_uuid>`
   - **主 Orbie 开关与维护（Tier 3A）**：`orbiter main status|enable|disable|create|reset|clear-unstarted`（归口在 `orbiter main`，避免与 Tier 2 `ctrlx orbie` 混淆）。
3. **Orbie（Tier 2）内部补齐**：
   - 在不放宽人工审批隔离的前提下，为 `ctrlx orbie` 补齐 `orbie workflows invocations`、`orbie workflows text`、`orbie workflows background-result`，并在 `orbie agents list` 响应中透出 `botState`（active/disabled）与最近运行状态。

#### 4.2.2 工作区创建补齐、Tab 编排与高级终端输入

1. **对齐创建命令与 `CommandType` 参数**：
   - `new-room` 补齐：`--plugin <id>`、`--provider <id>`、`--worktree <name>`、`--emoji <e>`、`--pinned`、`--require-agent`（走与 `.createTmuxSession` 相同的准备管线，含 `RoomLaunchPreparation`）。
   - `new-window` 补齐：`--plugin <id>`、`--provider <id>`、`--resource-session <uuid>`（复用 `.createTmuxWindow`）。
   - `start-project` 补齐：`--provider <id>`、`--worktree <name>`、`--name <tab_name>`、`--room <existing_room>`（指定 `--room` 时在既有 Room 开新 Tab 而非强制建新 Room）。
   - `split-pane` 补齐：`--size-fraction <0.1...0.9>`。
   - 将既有 RPC-only 方法暴露为正式 CLI 子命令：
     - `ctrlx set-env <KEY=VALUE...> [--unset KEY...] [--room NAME]` → `system.set_env`
     - `ctrlx set-layout <layout> [--window ID]` → `pane.set_layout`
2. **Tab / Room 编排命令（Tier 3A）**：
   - `ctrlx rename-room <room> <new_name>`（`session.rename`，复用 `.renameTmuxSession`）
   - `ctrlx move-tab <window_id> (--to-room <room> | --new-room <name>)`（`window.move_to_room`，复用 `AppCoordinator+AgentTabMove.swift`）
   - `ctrlx reorder-windows --room <room> <window_id...>`（`window.reorder`，复用 `.moveTmuxWindows`）
   - `ctrlx tab-layout <move|move-to-end|group|ungroup|move-group> --room <room> ...`（`room.tab_layout`，复用 `AppCoordinator+RoomTabLayout.swift`）
   - `ctrlx workbench set-split --room <room> --left <id> --right <id> [--ratio 0.5]` / `ctrlx workbench clear --room <room>`（`room.workbench_layout`，复用 `.setSharedTerminalLayout`）
   - `ctrlx resize-pane --pane %N --width <cols> --height <rows>`（`pane.resize`，复用 `TmuxCommandExecutor` `.resizeTmuxPane`）
   - `ctrlx pane-processes [--pane %N | --window ID]`（`pane.processes`，Tier 0，复用 `.checkRunningProcesses`）
3. **高级终端输入**：
   - `ctrlx paste [--text STR | --file PATH | --stdin] [--pane %N]`（`input.paste`，复用 `.pasteTerminalText` bracketed-paste，解决多行代码/含特殊字符文本用 `send` 触发误换行或缩进错乱的问题）
   - `ctrlx send-raw --hex <HEX> [--pane %N]`（`input.send_raw`，复用 `.sendRawInput`）
   - `ctrlx drop-files <path...> [--pane %N]`（`input.drop_files`，复用 `.sendDroppedFiles`）

#### 4.2.3 Host 文件 Tab、资源 Tab 与 Notes 补齐

1. **新增 `ctrlx files` 命令组**（复用 `HostFileBrowser` / `.browseFiles`，受 `FileBrowserLimits` 有界约束，异步在 `HostFileBrowser` actor 上执行，绝不阻塞键盘循环）：
   - 只读（Tier 0）：
     - `files tabs [--room NAME_OR_UUID]`
     - `files list [path] [--pane %N | --room UUID] [--hidden] [--offset N]`
     - `files info <path>` / `files repo-info <path>`
     - `files read <path> [--offset N]` / `files download <path> --output <local_file>`
     - `files search <query> --path <dir> [--mode name|content] [--hidden]`
   - 写操作（Tier 3A）：
     - `files open [--pane %N | --room UUID] [path]` / `files close <tab_id>`
     - `files save-markdown <path> --revision <rev> (--text STR | --file <local_file>)`
     - `files upload <local_file> --to <target_dir_or_path> [--name <filename>] [--idle-timeout S]`（按 `FileBrowserLimits.chunkBytes` = 128 KiB 流式分片上传；优先走 `files.upload.stream` 按片进展重置空闲期限并在客户端断开时触发 `.cancel`，旧端自动回退一元 `files.upload`）
2. **新增 `ctrlx resources` 命令组**（复用 `AppCoordinator+ResourceTabs.swift` / `.resourceTab`）：
   - `resources list [--room NAME_OR_UUID]`（Tier 0）
   - `resources agents --room <uuid>`（Tier 0）
   - `resources open <files|browser|simulator> --room <uuid> [--location LOC]`（Tier 3A）
   - `resources send-path --room <uuid> --tab <tab_uuid> --path <path> --agent <agent_id>`（Tier 3A）
   - `resources authorize|revoke|return-control --room <uuid> --kind <kind> --tab <tab_uuid> [--agent <id>]`（`authorize`: Tier 3B；`revoke`/`return-control`: Tier 3A）
   - `resources close-room --room <uuid>`（Tier 3A）
3. **Room Notes 局部补齐**：
   - `notes patch <id> --revision <uuid> --file <patch_json>`（`notes.patch`，复用 `.savePatch`，允许局部修改带图笔记而无需整包导出回传）；
   - `notes thumbnail <id> --index <N> --output <file>`（`notes.thumbnail`）。

#### 4.2.4 运维 Dashboard、更新、状态与 Shell 补全

| CLI 命令 | JSON-RPC 方法 | 权限 | 复用 Host 入口 | 返回与约束 |
| --- | --- | --- | --- | --- |
| `ctrlx dashboard` | `host.dashboard` | Tier 0 | `AppCoordinator` `.readDashboard` | 返回 CPU/RAM/磁盘、运行中 Agent 数量、各 Provider 账号配额与 `usageOverview`（不含 Token/密钥）。 |
| `ctrlx app update check` | `app.update.check` | Tier 0 | `.checkCtrlXAppUpdate` | 返回当前版本、最新版本、发布说明摘要与可安装状态。 |
| `ctrlx app update install` | `app.update.install` | **Tier 3B** | `.installCtrlXAppUpdate` | 经人类确认后触发更新下载安装。 |
| `ctrlx pairing status` | `pairing.status` | Tier 0 | `PairingManager` / `AppSettings` | 只读列出已配对 Viewer/Host 设备名、在线状态、Relay 连接状态（无密钥）。 |
| `ctrlx pairing <code\|unpair>` | `pairing.code` / `pairing.unpair` | **Tier 3B** | `PairingManager` | 需 Host 确认后生成临时配对码或解除配对。 |
| `ctrlx license status` | `license.status` | Tier 0 | `LicenseManager` | 只读返回订阅状态、剩余试用天数、配额摘要（不返回 License Key）。 |
| `ctrlx feishu status` | `feishu.status` | Tier 0 | `AppCoordinator+Feishu` | 只读返回飞书桥接启用状态、连接健康度与绑定状态。 |
| `ctrlx completion <zsh\|bash\|fish>` | （离线本地） | 离线 | ArgumentParser `--generate-completion-script` | 输出对应 Shell 补全脚本，突破当前仅支持 zsh 手动重装的局限。 |

---

### 4.3 Phase 2（P2）：流式事件订阅、等待原语与多 Host 远程转发

#### 4.3.1 订阅与等待命令族（基于 §3.2 NDJSON 流协议）

1. **`ctrlx events [--topic agent,workflow,rooms,notes] [--pane %N] [--room NAME] [--json]`**（`events.subscribe`，Tier 0）：
   - 订阅 Host 实时状态变化（Agent 状态变更、打开/关闭表单、Room/Window/Pane 增删、Workflow 节点流转、Room Notes revision 变化）。
2. **`ctrlx wait agent [--pane %N] --until <idle|waiting|working|ended> [--timeout 300]`**（基于 `events.subscribe`）：
   - 收到初始快照若已满足条件立即退出 0；否则流式等待目标状态或超时（退出码 124），彻底消除脚本轮询 `capture-pane` / `list-panes` 的延迟与误判。
3. **`ctrlx wait workflow <run_id> [--until <completed|paused|approval_required|failed|ended>] [--timeout 1800]`**（基于 `events.subscribe`）：
   - 等待 Workflow 运行进入目标状态并输出终态摘要 JSON。
4. **`ctrlx stream [--pane %N] [--raw]`**（`terminal.stream`，Tier 0）：
   - 接入 `PaneStreamManager` 的有序快照 + 实时字节流（与 Viewer 共用同一 tmux control 有序管线，不额外创建 `pipe-pane`）。
5. **`ctrlx plugin logs <id> -f [--lines N] [--json]`**（`plugin.logs.stream`，Tier 0）：
   - 升级为服务端文件尾随推送 NDJSON 帧，解决当前 0.5 秒全量拉取与 `--json` 模式下 `-f` 被忽略的问题（老版 Host 自动降级回旧轮询以保持兼容）。

#### 4.3.2 多 Host 远程控制（`--host <pairID>`）

1. **新增连接管理子命令**：
   - `ctrlx hosts reconnect <pair_id>`（`host.reconnect`，Tier 3A）：显式触发 `ViewerConnection.reconnectImmediately()`。
2. **第一批支持 `--host <pairID>` 的命令矩阵**（远端 `system.capabilities` 由 `CLIRemoteHostBridge.RemoteMethod` 按目标 Host `SessionStateMessage` 能力动态生成，绝不宣告未实现方法）：
   - **只读（Tier 0）**：`list-rooms`、`list-windows`、`list-panes`、`capture-pane`（受 Relay 载荷上限有界截断，能力位 `supportsRemotePaneCapture`）、`pane-processes`、`agent inspect`、`agent model list`、`agent form list`、`notes rooms/list/show/export/thumbnail`、`files tabs/list/info/repo-info/read/download/search`、`resources list/agents`、`workflow templates/template/list/show/runs/run/invocations/text/approvals/background-result/validate`、`orbiter list/directory/show/settings/history/draft/main status`、`dashboard`。
   - **受控写入（Tier 3A，拒绝本机 Agent 祖先）**：`new-room`、`select-room`（能力位 `supportsRemoteSessionSelect`）、`rename-room`、`close-room`、`set-title/color/emoji/pinned`、`room-state`、`new-window`、`rename-window`、`select-window`、`close-window`、`move-tab`、`reorder-windows`、`tab-layout`、`workbench`、`split-pane`、`select-pane`、`resize-pane`、`send`、`send-key`、`paste`、`send-raw`、`drop-files`、`start-project`、`agent model set/shortcuts`、`agent sync-title`、`agent restart`、`agent recover`、`agent handoff retry`、`agent mark-handled`、`agent yolo off`、`notes add/update/patch/status/reminder/delete`、`files open/close/save-markdown/upload`、`resources open/send-path/revoke/return-control/close-room`、`workflow save/delete/start/pause/resume/renew/remind/end/delete-run/accept-background/attachment upload/discard`、`orbiter prepare/save/enable/disable/delete/run-now/clear-baseline/send/restore/open/dismiss-suggestion/main.*`。
   - **高危门禁（Tier 3B）**：远程 `workflow approve/reject`、`agent yolo on`、`agent trust-hooks`、`agent form respond`、`resources authorize` 同样必须先在本机弹出确认框展示 **目标 Host 名称 + `pairID` + 精确提案**，确认后再经 E2EE 发出。
   - **明确禁止 `--host` 的纯本机命令**：`ping`、`wait-ready`、`identify`、`current-room`、`set-env`、`set-layout`、`set-progress`、`doctor`、`version`、`cache`、`relay`、`plugin`、`agent-plugin`、`agent current/receipt/fork`、`context read`、`browser`、`ios`、`apply`、`edit`、`notify`、`find-emoji`、`hosts list/workspace/reconnect`、`app update`、`pairing`、`license`、`feishu`、`events`、`wait`、`stream`、`orbie`、Tier 1 `workflow status/attachments/complete-step/exit-loop/finish`。传入 `--host` 时在发包前立即报 `ValidationError`。

#### 4.3.3 Browser / iOS 非编码 Agent 与侧车扩展

- **侧车白名单统一走 manifest**：`AgentBrowserProcessClient` 与 `AgentSimulatorService` 将硬编码的进程名判断替换为读取已启用插件 manifest 的 `process_names`（与 `TmuxService.detectAgentProcessScanIfAvailable` 对齐），使 `opencode`/`pi`/`omp` 等侧车插件也能按能力声明使用 `ctrlx browser` / `ctrlx ios`。
- **人类浏览器 Tab 隔离**：如后续需要 CLI 操作人类浏览器（打开 URL、书签、扩展列表），统一放到 `ctrlx resources` 或独立 `ctrlx browser human ...`（Tier 3A），严禁混入 Agent 私有 Chromium Profile 或放松租约隔离。

---

## 5. 模块架构、依赖方向与代码落点

### 5.1 包依赖约束（零循环依赖）

```text
CtrlxNetworking (纯 Wire DTO: APIModels 扩展、AgentControlWire、CommandModels)
        ▲
        │
CtrlxPluginProtocol (PluginIngressPeer、ClosedPanePruneTarget、PluginCore)
        ▲
        │
CtrlxCommon (ViewerConnectionManager、ViewerConnection、共享模型)
        ▲
        │
CtrlxServerFeature (APISocketServer、CLICallerAuthorizer、APIRequestRouter、
                    AgentControlCLIService、WorkflowOperatorCLIService、
                    FilesCLIService、CLIRemoteHostBridge、APISubscriptionHub)

CtrlxCLI (ArgumentParser 命令组 + SocketClient 同步/流式传输 + 统一 JSON/表格输出)
   └─ 仅依赖 ArgumentParser、CtrlxSimulatorProtocol、Foundation（零引入 SwiftUI/AppKit）
```

### 5.2 新增与修改文件规划

| 阶段 | 模块 | 文件路径 | 职责说明 |
| --- | --- | --- | --- |
| P0 | `CtrlxNetworking` | `Sources/CtrlxNetworking/Models/APIModels.swift` | 向后兼容扩展 `APIPaneInfo`（`plugin_id`、`agent_state`、`conversation_id`、`control_target`、`yolo_mode`、`permission_mode`、`has_open_form`、`progress`） |
| P0 | `CtrlxServerFeature` | `Sources/CtrlxServerFeature/Services/CLICallerAuthorizer.swift`（新增） | 统一实现 Tier 0 / 1 / 2 / 3A / 3B 权限判定与反向 Agent 祖先检测 |
| P0 | `CtrlxServerFeature` | `Sources/CtrlxServerFeature/Services/AgentControlCLIService.swift`（新增） | 承载 `agent.inspect`、`agent.model.*`、`agent.title.sync`、`agent.yolo.*`、`agent.hooks.trust`、`agent.mark_handled`、`agent.restart`、`agent.recover`、`agent.handoff.retry`、`agent.form.*` |
| P0 | `CtrlxServerFeature` | `Sources/CtrlxServerFeature/Services/APISocketServer.swift` | 扩大 `requiresPeer` 覆盖所有 Tier 1/2/3 方法；Phase 2 扩展流式订阅移交 |
| P0 | `CtrlxServerFeature` | `Sources/CtrlxServerFeature/Services/APIRequestRouter.swift` & `Coordinators/AppCoordinator.swift` | `window.set_name` 接入 `renameTerminalWindow`（支持可选 `sync_agent` + `expected_*`）；接入 `AgentControlCLIService` |
| P0 | `CtrlxServerFeature` | `Sources/CtrlxServerFeature/Services/HostDiagnosticsCLI.swift` | `hosts workspace` 补齐 `control_target`、`agent_state`、`yolo_mode`、`open_form` |
| P0 | `CtrlxCLI` | `Sources/CtrlxCLI/Commands/AgentCommands.swift`、`WindowCommands.swift`、`EditCommand.swift`、`NotifyCommand.swift`、`UtilityCommands.swift`、`RoomCommands.swift`、`NotesCommands.swift`、`OrbieCommands.swift` | 新增控制面命令组；修复 `--pane` / `edit` / `--notify` / `--json` / 移除多余 `capabilities` RTT |
| P0 | Docs & Skills | `CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md`、`plugin/ctrlx/skills/ctrlx-cli/` | 修正字段名漂移、补齐新命令文档与技能参考，并按版本脚本递增技能包版本 |
| P1 | `CtrlxServerFeature` | `Sources/CtrlxServerFeature/Services/WorkflowOperatorCLIService.swift`（新增）、`OrbiterCLIService.swift`（新增）、`FilesCLIService.swift`（新增）、`HostOpsCLIService.swift`（新增） | 薄封装转发至 `AgentWorkflowService`、`OrbiterBots`、`HostFileBrowser`、`AppCoordinator` Dashboard/Update/Pairing/License/Feishu |
| P1 | `CtrlxCLI` | `Commands/WorkflowCommands.swift`、`OrbiterCommands.swift`（新增）、`FilesCommands.swift`（新增）、`ResourceCommands.swift`（新增）、`HostOpsCommands.swift`（新增）、`CompletionCommand.swift`（新增） | 操作者 Workflow/Orbiter、Files/Resources、Tab 编排、Dashboard/运维与 Shell 补全命令 |
| P2 | `CtrlxServerFeature` | `Sources/CtrlxServerFeature/Services/APISubscriptionHub.swift`（新增）、`CLIRemoteHostBridge.swift`（新增） | 有界背压 NDJSON 事件扇出、终端流桥接、`--host <pairID>` 远程命令转发 |
| P2 | `CtrlxCLI` | `SocketClient.swift`、`Commands/EventsCommands.swift`（新增）、`Commands/WaitCommands.swift`（新增）、`Commands/StreamCommand.swift`（新增）、`CtrlxCLI.swift` | `SocketClient.stream`、`events`/`wait`/`stream`、`GlobalOptions.--host` |

---

## 6. 兼容性、风险与缓解措施

| 风险 | 影响 | 缓解策略 |
| --- | --- | --- |
| **Agent 借本机 Socket 自我提权**（最严重） | Agent 自批 Workflow 发布门禁、自开 YOLO、或跨 `--host` 攻击其他机器 | 强制 `LOCAL_PEERPID` 内核祖先链校验（fail-closed）；Tier 3A 反向拦截所有受管 Agent 进程树及 Agent pane shell 树；Tier 3B 必须弹出 Host 确认框等待人工点击，不接受静默 `--yes`。 |
| **CLI 写模型/改名发生跨会话误写（TOCTOU）** | 会话执行 `/new` 或 `/resume` 后，CLI 写请求落到新对话 | `agent model set` 强制要求 `--expected-conversation`（复刻控制面 v2 强绑定）；`rename-window --sync-agent` 与 `agent sync-title` 完整复用 `renameTerminalWindow` / `syncAgentSessionTitle` 的 `windowRenameRevisions` 与 `AgentSessionControlTarget` 校验。 |
| **旧脚本破坏（字段/行为回归）** | 外部自动化脚本解析失败或 `rename-window` 意外触发 Agent 改名 | `APIPaneInfo` 仅增量追加新字段，保留 `has_agent_session`；`rename-window` 不带 `--sync-agent` 时保持纯 tmux 改名行为；保留 `list-sessions`/`--session` 等所有旧别名与 `apply` 退出码 `2`/`3`。 |
| **流式订阅慢消费者拖垮 Host UI/输入** | `events` 或 `stream` 卡死导致键盘延迟或内存暴涨 | 每连接独立 Task + 256 帧 / 4 MiB 有界缓冲 + 2 秒写超时，满队列直接回报 `stream_lagged` 并断开；绝不在 `@MainActor` 做阻塞 socket I/O。 |
| **跨 Host 路径混淆** | `--host remote` 时误将本机 `~` 或 CWD 传给远端 | 远程模式显式跳过 `localCLIPath()` 路径展开，所有远端路径由远端 Host 解析；本地下载/上传目标路径单独标注 `--local` / `--output`。 |
| **CLI 与 bundled Skill 文档/版本漂移** | Agent 调用不存在的参数或老旧说明 | 每个 Phase 结束同步更新 `ctrlx-cli-api.md` 与 `plugin/ctrlx/skills/ctrlx-cli/`，并执行 `python3 scripts/check-agent-skill-versions.py` 与 `scripts/sync-codex-skills.sh`。 |

---

## 7. 分阶段实施路线与验收测试矩阵

### 7.1 分阶段排期建议

1. **Phase 0（P0 — 最高 ROI，建议先行落地）**：
   - `CLICallerAuthorizer` 基础框架（Tier 0/1/2/3A/3B）
   - Agent 控制面 CLI（`rename-window --sync-agent`、`agent inspect/sync-title/model/yolo/trust-hooks/mark-handled/restart/recover/handoff/form`）
   - `APIPaneInfo` 与 `hosts workspace` 身份字段补齐
   - P0 存量缺陷修复（`--pane`、`edit`、`--notify`、`--json`、去多余 `capabilities` RTT）与文档/Skill 同步
2. **Phase 1（P1 — 释放完整操作者与资源能力）**：
   - 面向本机操作者的 `workflow` 与 `orbiter` 完整管理命令
   - `new-room`/`new-window`/`start-project`/`split-pane` 参数对齐、`set-env`/`set-layout`、Tab 编排、`paste`/`send-raw`/`drop-files`
   - `files`、`resources`、Notes `patch`/`thumbnail`
   - `dashboard`、`app update`、`pairing`/`license`/`feishu` 状态、`completion`
3. **Phase 2（P2 — 架构升级）**：
   - `APISocketServer` / `SocketClient` NDJSON 订阅协议 + `events` / `wait` / `stream` / 真推送 `plugin logs -f --json`
   - `--host <pairID>` 多 Host 远程转发 + `hosts reconnect`
   - `browser` / `ios` manifest 化白名单扩展与选项对齐

### 7.2 验收测试矩阵

| 类别 | 关键验收用例（均在隔离测试依赖与私有 tmux 套接字下验证） |
| --- | --- |
| **权限安全负面测试（P0 必过）** | ① 模拟运行在受管 Agent 进程树（含 `env -u TMUX_PANE` 擦除环境变量与子 shell 嵌套）调用 Tier 3A/3B 命令（`workflow approve`、`agent yolo on`、`agent trust-hooks`、`orbiter run-now`、`--host remote` 写入），全部返回 `operator_only` 且零副作用；② `peer == nil` 时 Tier 1/2/3 全部 fail-closed；③ Tier 3B 弹窗取消/超时返回 `approval_cancelled`/`approval_timeout` 且零写入。 |
| **Agent 控制面测试（P0）** | ① `rename-window` 不带 `--sync-agent` 时 0 次 Agent RPC/按键；带 `--sync-agent` 时复用 `renameTerminalWindow` 并返回 `AgentSessionRenameFeedback`，会话切换后返回 `notSent` 不误写；② `agent sync-title` 不调用 `tmux rename-window`；③ `agent model set` 缺 `--expected-conversation` 被拒，合法切换命中原生路径且 Workflow 占用期间被锁拒；④ `agent form respond` 校验 `openFormRequestID`，过期请求零按键。 |
| **存量缺陷回归（P0）** | ① `notify`/`identify`/`edit` 显式 `--pane` 优先生效；② `edit` 收到 RPC 错误时返回非零退出码并在 `--json` 下输出标准错误包络；③ `apply`/`wait-ready`/`plugin install` 在 `--json` 失败时输出合法 JSON；④ `LocalRPCCommand` 正常路径只发 1 次 RPC（无前置 `capabilities` 请求），老 Host 返回 `method_not_found` 时仍给出升级提示；⑤ `orbie workflows start --notify` 参数正确到达 `OrbieManagementService`。 |
| **操作者编排与资源测试（P1）** | ① 非 Agent 本机调用 `workflow start/pause/resume/end` 与 `orbiter run-now/enable/disable/clear-baseline` 成功并复用修订号/幂等 `requestID` 校验；② `files list/read/search/save-markdown/upload` 遵守 `FileBrowserLimits` 与 revision 校验；③ `move-tab`/`rename-room`/`paste`/`set-env`/`set-layout` 与现有 Host 服务测试对齐；④ `dashboard`/`license`/`pairing`/`feishu` 只读响应经断言不含任何 Token/Key 字段。 |
| **流式与远程转发测试（P2）** | ① `events` / `wait agent` / `wait workflow` 在状态迁移时实时收到 NDJSON 帧并按预期退出码退出；② 模拟慢消费者填满 256 帧队列，服务端断开并发送 `stream_lagged`，同时正常控制请求延迟无明显上升；③ `--host <pairID>` 在远端在线/离线/缺少能力位三种状态下行为准确，且远端路径不做本机展开。 |
| **文档与格式检查** | `swiftformat --lint` 0 新增告警；`./scripts/unit-tests.sh` 覆盖 `CtrlxCLITests`、`CtrlxServerFeatureTests`、`CtrlxNetworkingTests`、`CtrlxCommonTests`；`python3 scripts/check-agent-skill-versions.py` 通过。 |
