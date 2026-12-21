# Agent 身份标识加固与清理技术方案

- **版本**：v1.0
- **日期**：2026-12-21
- **适用分支 / 代码基线**：`control-plane`（`4a6b1b12`）
- **关联文档**：
  - [Agent Identity Contract](agent-identity.md)
  - [Agent Session Control Plane Design](agent-session-control-plane-design.md)
  - [Moving Agent Tabs](agent-tab-room-move-design.md)

---

## 1. 背景与目标

CtrlX 的 Agent 身份体系以 **持久化 Agent Tab / Pane 标识 `AgentID(hostID, paneID)`** 作为产品级长期主键，使同一个 Agent Tab 内重启进程、`/new` 换对话、移动窗口、重启 tmux 恢复，乃至退出旧 Agent 换启动另一类型 Agent（如 Codex → Claude Code），都能保持产品层的连续归属；同时在其上叠加三层运行时身份围栏，保障写操作、审批与资源授权不会跨进程或跨会话误发。

在完成 `agent-session-control-plane` 落地后，对 `control-plane` 分支做全仓身份审计，确认核心分层架构正确，但仍存在 **5 类历史债与边界缺口**：

1. **`claudeSessionID` 与 `agentControlTarget` 双轨口径分裂及多 Tab 歧义**：`MirrorWindowManager.paneId(forClaudeSessionID:)` 采用无序首个匹配；`AgentModelStatusBar` 与 iOS `WindowLayoutView` 菜单守卫存在双轨/漏检；`PaneState` 缺少清晰的只读语义区分。
2. **Workflow / Orbie / 模型显示缓存的 `windowID` 误判**：`AgentWorkflowTarget` 的默认 `Equatable` 含 `windowID`，有 4 处运行时比对直接写成 `target ==`（以及 `AgentModelDisplayCache.Key` 包含 `windowID`），导致把同一个运行中的 Agent Tab 拖到其他窗口时，虽 `AgentID`、进程、对话、目录全部未变，却触发误拒绝或缓存失效。
3. **Host 与插件侧裸 `%pane` 内存缓存的剪枝缺口**：`MirrorWindowManager.updatePaneStates(from:)` 剪枝遗漏 `verifiedWriterSessionsByPane` 与 `localRoundTimer`；`AppCoordinator` 的 `openCodeControlRuntimeByPane`、`agentModelCatalogs`、`skippedCodexHookReviews`、`windowRenameRevisions`/`windowRenameTitles` 以及 `OpenCodePluginCore.rootSessions`、`AntigravityPluginCore.lsEndpointsByPane`/`pendingStops` 在 pane 关闭时未及时清理。
4. **`agentID` / `AgentID` 语义混用**：多处纯 Swift 符号把 `pluginID`（如 `"codex"`）或 `OrbiterRecord.id`（聊天会话 ID）命名为 `agentID` / `scrollingAgentID` / `selectedAgentID`，极易在维护中与持久化 `AgentID(hostID, paneUUID)` 混淆。
5. **Hook-owned 会话在 Agent 异常崩溃且无 `SessionEnd` 时的状态滞留**：进程硬退出（`SIGKILL`/OOM）回到交互式 shell 后，在启动下一个 Agent 前，侧边栏与状态栏持续残留旧 Agent 态，且可能放大多 Tab `claudeSessionID` 冲突。

### 1.1 非目标与兼容性红线

为贯彻 KISS / YAGNI 并保障跨版本 Mac / iOS / 持久化数据平滑兼容，本方案明确**不做**以下改动：

- **禁止破坏 Codable Wire 与磁盘格式**：
  - `PaneState.claudeSessionID` 的 JSON 键名保持 `"claudeSessionID"` 不变；
  - `AgentWorkflowTarget` 保持 `(hostID, windowID, paneID)` 三个字段与默认 `Equatable` 不变（保持 `AgentIDTests.legacyTargetPreservesWireAndExtractsIdentity` 通过）；
  - `ResourceTabRequest.Operation`（`.sendPath(..., agentID:)` / `.authorize(..., agentID:)`）的 Codable 键名保持不变；
  - `AgentUpdateReminderStore` 持久化键名保持不变。
- **禁止放宽任何写操作安全围栏**：所有涉及输入注入、改名、切模型、Workflow 审批、Browser/Simulator 授权的路径，依然强制校验活体进程（`pluginID + processID + runtimeID`）与当前对话（`conversationID`）。
- **禁止把 Host 运行时 `paneStates` 全面改键为 `AgentID`**：tmux 协议原语以 `%pane` 为索引，强行重写会引入高风险大面重构；改为**收口剪枝生命周期 + 明确访问守卫契约**。

---

## 2. 身份分层契约与不变量

在所有改动中，以下四层身份职责与边界作为全仓统一不变量，不得混层：

```mermaid
flowchart TD
    L1["L1 长期产品身份<br/>AgentID(hostID, paneUUID)<br/>跨进程 / 跨 Agent 类型 / 跨窗 / 跨 tmux 恢复"]
    L2["L2 活体 Pane 围栏<br/>WorkspacePaneIdentity.isSamePane<br/>(serverID + paneUUID)"]
    L3["L3 活体进程实例<br/>AgentProcessBinding<br/>(pane + pluginID + pid + runtimeID)"]
    L4A["L4a 实时控制目标<br/>PaneState.agentControlTarget<br/>(workspacePane + pluginID + runtimeID + verified conversationID)"]
    L4B["L4b 持久会话 / 遥测 / 资源授权<br/>PaneState.claudeSessionID / AgentForkSource / AgentResourceIdentity"]

    L1 --> L2
    L2 --> L3
    L3 --> L4A
    L3 --> L4B
```

| 身份对象 | 是否允许跨 Agent 类型 | 是否允许跨 Window 移动 | 允许的使用场景 | 禁止的使用场景 |
|---|---|---|---|---|
| `AgentID(hostID, paneUUID)` | ✅ 允许 | ✅ 允许 | Orbie / 普通 Orbiter 归属、Workflow 定义槽位、通知定位、资源 Tab 分组 | 直接授权写操作、直接替代审批/并发锁校验 |
| `WorkspacePaneIdentity` (`isSamePane`) | ❌ 需叠加 L3 | ✅ 允许（忽略 `windowID`） | 确认操作落在同一活体 tmux server 的同一 pane；模型展示/切换锁键 | 用全字段 `==` 判断“是否同一 Agent” |
| `AgentProcessBinding` | ❌ 禁止 | ✅ 允许（通过 `isSamePane`） | 进程切换检测、取消旧审批/提问表单、作为 L4 前置围栏 | 跳过同进程 `/new` / `/resume` 引起的对话切换检查 |
| `PaneState.agentControlTarget` | ❌ 禁止 | ✅ 允许（随刷新更新 `workspacePane`） | 改名、切模型/Effort、前端菜单与状态栏活跃目标感知（支持 Codex 首轮前原生 Thread） | 直接作为 Fork/Resume 磁盘 rollout 凭证或 OTLP Join Key |
| `PaneState.claudeSessionID` | ❌ 禁止 | ✅ 允许 | Fork/Resume、OTLP 遥测与 PermissionMode Join、Hook 关联、Agent Chat 持久对话校验 | 在未校验 `agentControlTarget` 时单独作为首轮前控制面真相；多 pane 命中时取 `.first` |

---

## 3. 专项方案一：双轨对话 ID 收口与歧义保护

### 3.1 `MirrorWindowManager.paneId(forClaudeSessionID:)` 唯一性解析

**现状问题**（`CtrlxPackage/Sources/CtrlxServerFeature/Managers/MirrorWindowManager.swift:1534–1586`）：
```swift
public func paneId(forClaudeSessionID sessionID: String) -> String? {
    paneStates.first(where: { $0.value.claudeSessionID == sessionID })?.key
}
```
`paneStates` 是无序 `Dictionary`。当用户在两个 Tab 同时 `--resume` 同一对话、或旧 Tab 异常退出暂未清除时，`applyTelemetry`、`applyPermissionMode`、`projectName`、`detectedProjectPath` 及 `AppCoordinator` 的 Milestone 通知（`AppCoordinator.swift:2397, 2403, 2430, 2557`）会随机落到字典里的第一个 pane，违反 `docs/agent-identity.md`「歧义必须拒绝，禁止任意取首个」的原则。

**修改方案**：
1. 在 `MirrorWindowManager` 中新增唯一性解析方法（复用 `CtrlxNetworking.AgentResolution`）：
   ```swift
   public func resolvePaneId(forClaudeSessionID sessionID: String) -> AgentResolution<String> {
       guard !sessionID.isEmpty else { return .missing }
       var matched: String?
       for (paneId, state) in paneStates where state.claudeSessionID == sessionID {
           if matched != nil {
               return .ambiguous
           }
           matched = paneId
       }
       return matched.map(AgentResolution.found) ?? .missing
   }

   public func paneId(forClaudeSessionID sessionID: String) -> String? {
       switch resolvePaneId(forClaudeSessionID: sessionID) {
       case let .found(paneId):
           ambiguousClaudeSessionIDs.remove(sessionID)
           return paneId
       case .missing:
           ambiguousClaudeSessionIDs.remove(sessionID)
           return nil
       case .ambiguous:
           if ambiguousClaudeSessionIDs.insert(sessionID).inserted {
               logger.warning("Multiple panes match sessionID \(sessionID, privacy: .private); refusing to stamp telemetry/mode")
           }
           return nil
       }
   }
   ```
2. `ambiguousClaudeSessionIDs: Set<String>` 仅用于日志去重（防止高频 OTLP 刷屏），并在 `paneStates` 剪枝或 session 唯一恢复时自动移出（当 count 超过 128 时清空重计作为上限保护）。
3. 所有现有 4 个调用方（`applyTelemetry`、`applyPermissionMode`、`projectName`、`detectedProjectPath`）以及 `AppCoordinator` Milestone 路径自动继承歧义拒绝语义，无需改动签名。

### 3.2 `AgentModelStatusBar.displayKey` 守卫与键口径统一

**现状问题**（`CtrlxPackage/Sources/CtrlxServerFeature/Views/AgentModelStatusBar.swift:32–50`）：
```swift
if let expectedInstance {
    guard
        identity.isSamePane(as: expectedInstance.workspacePane),
        pane?.agentSession?.processRuntimeID == expectedInstance.processRuntimeID,
        (pane?.claudeSessionID ?? "") == expectedInstance.conversationID else { return nil }
}
return .init(
    hostID: hostID ?? "local",
    pane: identity,
    pluginID: pluginID,
    runtimeID: pane?.agentSession?.processRuntimeID,
    conversationID: pane?.agentControlTarget?.conversationID ?? pane?.claudeSessionID
)
```
存在两处隐患：
1. `expectedInstance` 分支漏检 `pluginID == expectedInstance.pluginID`；
2. 守卫读 `pane?.claudeSessionID`，而构键读 `pane?.agentControlTarget?.conversationID ?? pane?.claudeSessionID`。若未来有调用方传入 `expectedInstance` 但不传自定义 `modelRequest`，且处于 Codex 首轮前或原生对话已更新阶段，守卫与构键会出现分裂。

**修改方案**：
1. 在 `PaneState` 上新增只读计算属性，清晰区分两个语义（不改动 `claudeSessionID` 存储字段和 wire 编码）：
   ```swift
   /// Verified live conversation ID published by the control plane, if any.
   /// Independent of `claudeSessionID` (which backs Fork/Resume and OTLP joins).
   public var verifiedControlConversationID: String? {
       agentControlTarget?.conversationID
   }

   /// Best-effort conversation identifier for UI state keys and menu guards:
   /// prefers the verified live control-plane conversation ID when present.
   public var effectiveControlConversationID: String? {
       agentControlTarget?.conversationID ?? claudeSessionID
   }
   ```
2. 在 `AgentModelStatusBar.displayKey` 中收口守卫：
   - 明确补上 `pluginID == expectedInstance.pluginID`；
   - 若 `expectedInstance.conversationID` 非空，校验 `(pane?.claudeSessionID == expectedInstance.conversationID) || (pane?.verifiedControlConversationID == expectedInstance.conversationID)`，且当 `pane?.verifiedControlConversationID` 与 `pane?.claudeSessionID` 均非空时要求二者一致（防止切换瞬间的脏匹配）；
   - 若 `expectedInstance.conversationID.isEmpty`（首轮前场景），要求 `(pane?.claudeSessionID ?? "").isEmpty`，并允许 `verifiedControlConversationID` 为原生 pre-first-turn Thread ID；
   - 构键统一使用 `pane?.effectiveControlConversationID`。

### 3.3 iOS `WindowLayoutView.windowActionsMenu` 对齐 macOS `TerminalContentMenu`

**现状问题**（`CtrlxPackage/Sources/CtrlxFeature/Views/WindowLayoutView.swift:1460–1474`）：
macOS 的 `TerminalContentMenuTarget`（`TerminalContentMenu.swift:12–22`）已捕获 `agentControlTarget`，但 iOS `windowActionsMenu` 仅捕获了 `sourceIdentity`、`sourceRuntime` 与 `sourceConversation = sourcePane?.claudeSessionID`，未捕获 `pluginID` 与 `agentControlTarget`。若 Codex 在首轮前通过原生通道切换了 Thread，而 `claudeSessionID` 仍为 `nil`，菜单点击守卫感知不到会话变化。

**修改方案**：
在 `windowActionsMenu(_:)` 中补齐捕获与比对：
```swift
let sourcePluginID = sourcePane?.agentSession?.pluginID
let sourceRuntime = sourcePane?.agentSession?.processRuntimeID
let sourceConversation = sourcePane?.claudeSessionID
let sourceControlTarget = sourcePane?.agentControlTarget
```
在 `choose` 闭包中同步要求：
```swift
current.agentSession?.pluginID == sourcePluginID,
current.agentSession?.processRuntimeID == sourceRuntime,
current.claudeSessionID == sourceConversation,
current.agentControlTarget == sourceControlTarget
```

### 3.4 Agent Chat 边界明确化（保持严格，不混用）

核查 `AgentChatEndpoint.swift`（lines 70–81, 118）与 `AppCoordinator+AgentChat.swift`（lines 440–515）：
- Agent Chat 的 `AgentWorkflowInstance.conversationID` 代表持久会话 ID（首轮前为 `""`，由 `inspectChatInput` 另行验证 `CodexNativeChatClient.binding(pid, runtimeID)`）。
- `PaneState.agentControlTarget` 独立存储、绝不回写 `PaneState.claudeSessionID`，因此不会破坏 Agent Chat 的 `(pane.claudeSessionID ?? "") == instance.conversationID` 校验。
- 本次只需在 `AgentChatEndpoint.target(pane:)` 与 `AppCoordinator+AgentChat.validateChatTarget` 旁补充简洁注释，说明此处刻意读取持久对话键 `claudeSessionID` 而非控制面临时目标，防止后续误改。

---

## 4. 专项方案二：解耦跨 Window 移动时的 `windowID` 误判

### 4.1 现状与问题定位

`AgentWorkflowTarget` 定义为 `(hostID: UUID, windowID: UUID, paneID: UUID)`，其 `.agentID` 为 `AgentID(hostID, paneID)`（刻意不含 `windowID`）。`AgentWorkflowDefinition.instance(for:in:)` 已正确按 `target.agentID` 解析，但以下 **5 处** 仍把包含 `windowID` 的结构用于相等判定：

| 位置 | 当前代码 | 触发问题 |
|---|---|---|
| `CtrlxNetworking/Models/AgentWorkflowApproval.swift:21` | `target.target == instance.target` | 待审批期间把 Agent Tab 移到别的窗口，审批提交被误拒 |
| `CtrlxServerFeature/Services/Workflows/AgentWorkflowStore.swift:1051` | `expected.target == live.target` | 选中角色与启动提交之间移动窗口，Workflow 启动被误拒 |
| `CtrlxServerFeature/Services/Workflows/AgentWorkflowStore.swift:217–218` | `startSelections?[requestID] == expectedInstances` 与 `run.definition.agentTargets?[$0.key] == $0.value` | 窗口移动后同 `requestID` 幂等重试被误判为“不同启动参数” |
| `CtrlxServerFeature/Services/OrbieQueryService.swift:312` | `target == instance.target` | Orbie 发现 Agent 后至发起操作前移动窗口，校验被误拒 |
| `CtrlxServerFeature/Models/AgentModelDisplayCache.swift:8–40` | `Key.pane: WorkspacePaneIdentity` 全字段 Hash/Eq 及 `prune` | 移动窗口即缓存失效、触发多余模型重读（与 `AgentModelSwitches.Target` 口径不一致） |

### 4.2 精确修正方案

**原则**：保持 `AgentWorkflowTarget` 的 3 字段 Wire 编码与默认 `Equatable` 完全不变，仅修正上述 5 处语义比对：

1. **`AgentWorkflowApproval.matches(_:)`**：
   ```swift
   public func matches(_ instance: AgentWorkflowInstance) -> Bool {
       target.matchesBinding(instance)
           && target.agentID == instance.agentID
           && target.paneID == instance.paneID
           && target.workingDirectory == instance.workingDirectory
   }
   ```
   > 安全性核验：`matchesBinding(instance)` 已强校验 `hostID`、`pluginID`、`processID`、`processRuntimeID`、`workspacePane.isSamePane`（即 `serverID + paneUUID`）及 `conversationID`；移除 `windowID` 不放宽任何安全围栏。

2. **`AgentWorkflowStore.start(...)`**：
   ```swift
   return expected.agentID == live.agentID
       && expected.matchesBinding(live)
       && expected.workingDirectory == live.workingDirectory
   ```

3. **`AgentWorkflowStore.existingStart(...)`**：
   - 角色目标比较改为 `agentID`：
     ```swift
     roleBindings?.allSatisfy({ run.definition.agentTargets?[$0.key]?.agentID == $0.value.agentID }) ?? true
     ```
   - `startSelections?[requestID]` 比较改为语义比对辅助 `sameStartSelection(_:_:)`：
     - 两边同时为 `nil` 返回 `true`；仅一边为 `nil` 返回 `false`；
     - Key 集合相同，且对每个 role 的 `(saved, incoming)` 满足：`saved.id == incoming.id && saved.agentID == incoming.agentID && saved.matchesBinding(incoming) && saved.workingDirectory == incoming.workingDirectory`。
   - 同时检查 `OrbieManagementService.resolveRoleBindings`：在 replay 场景下 `original?[role]` 依然能命中 `selection.matches(candidate)`（见下条）。

4. **`OrbieDiscoveredAgent.matches(_:)`**：
   ```swift
   func matches(_ instance: AgentWorkflowInstance) -> Bool {
       target.agentID == instance.agentID
           && instanceID == instance.id
           && runtimeID == instance.processRuntimeID
           && pluginID == instance.pluginID
           && conversationID == instance.conversationID
           && project == instance.workingDirectory
           && id == "\(instance.hostID.uuidString)/\(instance.agentID.paneID.uuidString)"
   }
   ```

5. **`AgentModelDisplayCache.Key` 对齐 `AgentModelSwitches.Target`**：
   - 将内部存储字段收窄为 `serverID: String` + `paneID: UUID`（忽略 `sessionID` 与 `windowID`），保留现有便捷构造签名 `init(hostID: String, pane: WorkspacePaneIdentity, pluginID: String, runtimeID: String? = nil, conversationID: String? = nil)` 以实现零调用方改动：
     ```swift
     struct Key: Hashable {
         let hostID: String
         let serverID: String
         let paneID: UUID
         let pluginID: String
         var runtimeID: String? = nil
         var conversationID: String? = nil

         init(
             hostID: String,
             pane: WorkspacePaneIdentity,
             pluginID: String,
             runtimeID: String? = nil,
             conversationID: String? = nil
         ) {
             self.hostID = hostID
             self.serverID = pane.serverID
             self.paneID = pane.paneID
             self.pluginID = pluginID
             self.runtimeID = runtimeID
             self.conversationID = conversationID
         }
     }
     ```
   - `AgentModelSwitches.Target.init(_ key:)` 直接读取 `key.serverID` 与 `key.paneID`。
   - `AgentModelDisplayCache.store` 与 `prune(hostID:identities:)` 同步改为按 `(serverID, paneID)` 匹配，确保跨窗口移动不驱逐缓存，而 tmux server 重启或 pane 关闭时立刻清理。

---

## 5. 专项方案三：裸 `%pane` 内存缓存统一剪枝与防回归护栏

### 5.1 全仓 Host / 插件按 `%pane` / `windowUUID` 缓存盘点

| 模块与字段 | 键类型 | 当前清理状态 | 本次处理 |
|---|---|---|---|
| `MirrorWindowManager.paneStates` 等 9 个内部表 | `%pane` | 已在 `updatePaneStates(from:)` 剪枝 | 保持 |
| `MirrorWindowManager.verifiedWriterSessionsByPane` | `%pane` | **遗漏**（仅在 `clearAgentSessionState` 清，pane 直接关闭时不清理） | **补入 `updatePaneStates(from:)` 剪枝** |
| `MirrorWindowManager.localRoundTimer` | `%pane` | **仅惰性清理**（只在下次 `recordLocalRound` 调用 `retain`） | **补入 `updatePaneStates(from:)` 同步 `retain`** |
| `AppCoordinator.agentConfigWriteLock` | `%pane` | 已在 `chainTail` 完成时自清理 | 不改动 |
| `AppCoordinator.agentModelRequests` / `agentHookTrustRequests` / `terminalInteractionProbeTasks` / `pendingTerminalInteractionProbes` | `%pane` / key | 已在 `defer` / 任务结束时自清理 | 不改动 |
| `AppCoordinator.openCodeControlRuntimeByPane` | `%pane` | **从未按关闭 pane 剪枝** | **接入统一剪枝回调** |
| `AppCoordinator.agentModelCatalogs` | `%pane` | 仅在后续 `handleAgentModels` 时惰性过滤 | **接入统一剪枝回调** |
| `AppCoordinator.skippedCodexHookReviews` | `%pane` | **从未按关闭 pane 剪枝** | **接入统一剪枝回调** |
| `AppCoordinator.windowRenameRevisions` / `windowRenameTitles` | `windowUUID` | **从未剪枝** | **接入统一剪枝回调（按存活 windowUUID）** |
| `OpenCodePluginCore.rootSessions` | `%pane` | 仅在 `deactivate()` 清空 | **接入 `PluginCore.pruneClosedPanes`** |
| `AntigravityPluginCore.lsEndpointsByPane` & `pendingStops` | `%pane` | 仅在 `deactivate()` 清空（单 pane 内部有 16 条上限） | **接入 `PluginCore.pruneClosedPanes`** |

### 5.2 统一剪枝管线设计

```mermaid
flowchart LR
    A["MirrorWindowManager.updatePaneStates(from:)<br/>识别 stalePaneIds"] --> B["内部剪枝<br/>补齐 verifiedWriterSessionsByPane<br/>+ localRoundTimer.retain"]
    B --> C["提取明确关闭目标<br/>closedPanes: [ClosedPanePruneTarget]<br/>含旧进程身份、旧 serverPID 与 observedAt"]
    C --> D["onClosedPanesPruned(closedPanes, prunedWindowIDs)"]
    D --> E["AppCoordinator.pruneClosedPaneCaches<br/>执行前扣减当前 paneStates.keys 与存活 windowIDs<br/>仅删除仍确认关闭的 Host 缓存"]
    D --> F["PluginRegistry.pruneClosedPanes(activeClosed, livePaneIDs:, isProcessAlive:)"]
    F --> G["OpenCodePluginCore: 按实例/刷新时刻/进程存活精准剪枝 rootSessions"]
    F --> H["AntigravityPluginCore: 精准剪枝 lsEndpointsByPane + 取消旧 pendingStops"]
```

### 5.3 关键防竞态细节（必须遵守）

1. **使用带实例上下文的明确关闭目标（防并发新窗格与同号复用误删）**：
   `IngressSocketServer` 先调用 `PluginCore.handleIngress` 记录新窗格状态（例如 `%3` 或换服复用后的 `%0` 写入 `OpenCodePluginCore.rootSessions` / `AntigravityPluginCore.lsEndpointsByPane`），再等待 sidecar 翻译并派发给 Host。若采用白名单过滤，或仅按裸窗格号盲删，都会在「异号并发启动」或「tmux 重启复用同号 `%0` 且新实例仍在翻译中」时误删新实例。
   因此剪枝契约统一传递 `ClosedPanePruneTarget`（含 `paneID`、旧进程 `pluginID`/`processID`/`runtimeID`、旧 tmux `serverProcessID` 与刷新开始时刻 `observedAt`）：
   - Host 侧 `TmuxService.captureAgentProcessSnapshot()` 同时拉取 `#{pid}:#{start_time}`（并兼容旧 5 字段桩下从 `ps` 的 `tmux` 父进程推导 `serverProcessID`），`MirrorWindowManager`（进程对齐、`paneLiveness` 死亡回收、`restoreNativeAgentIdentities`）与 `AgentProcessBinding` 均校验扫描结果与当前 `paneStates[paneID]?.workspaceIdentity` 属于同一 tmux 服务器，避免旧空快照到达前将新服务器进程错绑到旧窗格并拼入 `ClosedPanePruneTarget`；`wirePaneRefresh`、周期校验（`startPeriodicSessionValidation`）及事件驱动刷新入口统一传入 `observedAt: tmuxService.lastRefreshStartedAt`；
   - Host 侧 `AppCoordinator.pruneClosedPaneCaches` 与 `PluginRegistry.pruneClosedPanes` 在清理及每次插件 `await` 前均扣减已重新出现在 `windowManager.paneStates.keys` 的窗格；
   - 插件侧按 `ClosedPanePruneTarget.shouldEvict` 依次判定：① 若命中旧窗格已核实的同插件 `(processID, runtimeID)` 立即删除；② 若记录晚于 `observedAt` 则保留；③ 若条目的内核 `peer` 链在旧 `serverProcessID` 之前仍含存活进程（或无 `peer` 时所记进程仍存活），则确认为新活体实例并保留，仅清理已退出/无活体证据的旧条目与旧 `pendingStops`。
2. **保护 in-flight 窗口重命名修订号**：
   `windowRenameRevisions` / `windowRenameTitles` 仅在某 `windowUUID` 不在 `liveWindowIDs` 中、且当前无进行中的该窗口重命名写锁时删除；为简单可靠，可仅剪枝已明确从 `previousWindowIDs` 消失（即本次 `stalePaneIds` 涉及、且不再有任何存活 pane 指向该 `windowUUID`）的窗口键，避免误删首次同步前的预写记录。
3. **插件协议零破坏扩展**：
   在 `CtrlxPackage/Sources/CtrlxPluginProtocol/PluginCore.swift` 中定义 `ClosedPanePruneTarget` 并为 `PluginCore` 协议增加带默认空实现的方法：
   ```swift
   /// Prunes per-pane runtime state for tmux panes confirmed closed by the Host.
   func pruneClosedPanes(
       _ targets: [ClosedPanePruneTarget],
       isProcessAlive: @escaping @Sendable (_ processID: Int32, _ runtimeID: String) -> Bool
   ) async
   ```
   ```swift
   public extension PluginCore {
       func pruneClosedPanes(
           _: [ClosedPanePruneTarget],
           isProcessAlive _: @escaping @Sendable (_ processID: Int32, _ runtimeID: String) -> Bool
       ) async { }
   }
   ```
   - 所有外部/内置 sidecar 与不持有按 pane 状态的插件自动继承空实现，零编译破坏。
   - `OpenCodePluginCore` 与 `AntigravityPluginCore`（含 `PendingStop`）均记录 `recordedAt` 与 `peer`，通过 `ClosedPanePruneTarget.shouldEvict` 精准清理旧实例并保留活体新实例。
   - `PluginRegistry` 新增 `pruneClosedPanes(_:livePaneIDs:isProcessAlive:)`，在遍历已激活 `cores.values` 扇出前逐个扣减当前存活 pane。
4. **明确区分两个剪枝回调**：`onClosedPanesPruned` 仅在确实有窗格被关闭（`!closedTargets.isEmpty`）时触发缓存与插件清理，稳态 0 开销；原有的 `onPaneStatesPruned` 继续在 `!stalePaneIds.isEmpty || layoutChanged` 时触发 badge 下降通知，互不干扰。

---

## 6. 专项方案四：消除 `agentID` / `AgentID` 语义混用

### 6.1 统一命名规范（写入 `docs/agent-identity.md`）

| 概念 | 强制命名 | Swift 类型 |
|---|---|---|
| 持久化 Agent Tab 身份 | `agentID` | `AgentID`（`hostID: UUID, paneID: UUID`） |
| Agent 插件 / 引擎类型（如 `"codex"`, `"claude-code"`） | `pluginID` | `String` |
| Orbie / Orbiter 侧栏对话条目标识（`OrbiterRecord.id`） | `chatID` | `String`（与现有 `record(forChatID:)` / `previousChatIDs` 统一） |
| tmux 裸窗格标识（如 `"%5"`） | `paneID` / `tmuxPane` | `String` |

### 6.2 具体重命名清单（仅限纯 Swift 内存符号，零 Wire / 持久化影响）

1. **滚动与终端视图层（原误叫 `agentID` / `scrollingAgentID`，实际存 `pluginID`）**：
   - `CtrlxCommon/Services/TerminalMouseScroll.swift`：`rowsPerEvent(agentID:alternateScreen:)` → `rowsPerEvent(pluginID:alternateScreen:)`
   - `CtrlxFeature/Views/InteractiveTerminalView.swift`、`LiveTerminalView.swift`、`WindowLayoutView.swift`：`scrollingAgentID` → `scrollingPluginID`
   - `CtrlxServerFeature/Views/InteractiveTerminalView.swift`、`RemoteTerminalContainerView.swift`、`RemoteWindowPaneLayoutView.swift`、`TerminalContainerView.swift`：`scrollingAgentID` → `scrollingPluginID`
   - 同步更新对应测试（`MacTerminalThemeTests.swift`、`TerminalMouseScrollRoutingTests.swift` 等；注意检查 `main` 分支是否有并行修改以减少未来合并冲突）。
2. **Orbie / Orbiter 面板层（原误叫 `selectedAgentID` / `historyAgentID`，实际存 `OrbiterRecord.id` 即 `chatID`）**：
   - `CtrlxServerFeature/Services/OrbiePanelController.swift`：`selectedAgentID` → `selectedChatID`，`resolveSelectedAgentID(_:)` → `resolveSelectedChatID(_:)`
   - `CtrlxServerFeature/Services/OrbiterService.swift`：`historyAgentID` → `historyChatID`
   - 同步更新 `MacOrbiePanelView.swift`、Orbie 面板与热键相关测试。
3. **表单 / 设置视图内部状态（原误叫 `selectedAgentID` / `launchingAgentID`，实际存 `pluginID`）**：
   - `CtrlxCommon/Views/DirectoryRoomForm.swift`：`selectedAgentID` → `selectedPluginID`，`agentID` → `pluginID`
   - `CtrlxCommon/Views/NewAgentTabPanel.swift`：`launchingAgentID` → `launchingPluginID`，私有方法参数 `agentID:` → `pluginID:`
   - `CtrlxServerFeature/Views/AgentsSettingsView.swift`：`selectedAgentID` → `selectedPluginID`

### 6.3 显式排除（冻结兼容）

以下位置因涉及 Codable Wire 协议或持久化存储键，**严禁改名**，仅通过注释阐明含义：
- `PaneState.claudeSessionID`（Wire JSON 字段）
- `ResourceTabRequest.Operation.sendPath(tabID:path:agentID:)` / `.authorize(kind:tabID:agentID:)`（Wire Codable enum 关联值键名）
- `AgentUpdateReminderStore` 持久化键

---

## 7. 专项方案五：Hook-owned 崩溃孤儿会话的安全回收

### 7.1 现状与绝对安全红线

当前 `MirrorWindowManager.reconcileDetectedAgentSessions`（`MirrorWindowManager.swift:1408–1445`）为了避免「单次 `ps` 漏检把 Hook 接管的 working/waiting 会话抹掉」，规定进程消失时只清理 `processDetectedPaneIds`（纯进程扫描发现的会话），绝不清理 hook-owned 会话。

当一个 Hook 接管的 Agent 遭遇 `SIGKILL` / OOM / 终端强制中断而未能发送 `SessionEnd`、pane 已退回 `zsh`/`bash` 时，旧状态会一直滞留，直到用户手动再启动一个新 Agent 进程覆盖它。

任何自动回收设计必须同时守住 **4 条绝对红线**：
1. **单次空快照/瞬态 `ps` 失败绝不误清**：`AgentProcessReconciliationTests.pluginStateTakesOwnership` 必须继续 100% 通过。
2. **从未被进程树确认过归属的 Hook 会话绝不猜测回收**：例如通过自定义 wrapper 名称启动、不在 `process_names` 列表里的 Agent，系统无法观察其 PID，则维持保守策略不自动回收。
3. **Agent 运行子命令或 `exec` 自替换时绝不误清**：子命令运行期间父 Agent PID 依然存活；`exec` 替换进程时 PID 与 start time（`runtimeID`）保持不变。
4. **新 Hook 到达立刻中止回收计时**：若在两次扫描之间收到 `applyState`，立即清零死亡计数。

### 7.2 「正向死亡证明（Positive Proof of Death）」机制

不依赖「没扫到就认为死了」，而是要求 **正向、内核级证据链**：

#### Step 1：零额外开销扩展 `TmuxService.captureAgentProcessSnapshot()`

`TmuxService.swift:1344` 当前执行：
```swift
"list-panes", "-a", "-F", "#{pane_id}\(sep)#{pane_pid}\(sep)#{pane_current_path}"
```
将其扩展为单次 tmux 命令同时拉取 `#{pane_current_command}` 与 `#{pane_dead}`（路径留在最后字段，与 `agentPaneRoute` 一致，用 `omittingEmptySubsequences: false` 解析）：
```swift
"list-panes", "-a", "-F",
"\(fields.joined(separator: sep))"
// #{pane_id}, #{pane_pid}, #{pane_current_command}, #{pane_dead}, #{pane_current_path}
```

定义快照附带的存活证据结构：
```swift
public struct PaneProcessLiveness: Sendable, Equatable {
    public let shellPID: String
    public let foregroundCommand: String
    public let isDead: Bool
}

public struct AgentProcessScanResult: Sendable {
    public let detected: [String: DetectedAgentPane]
    public let paneLiveness: [String: PaneProcessLiveness]
    public let capturedAt: ContinuousClock.Instant
}
```
- 新增 `detectAgentProcessScanIfAvailable(processNamesByPlugin:refreshSnapshot:onlyPaneID:) async -> AgentProcessScanResult?`（当 `tmux` 或 `ps` 失败时仍返回 `nil`）。
- 原有 `detectAgentPanesIfAvailable(...)` 直接委派调用上述方法并返回 `?.detected`，现有 15+ 调用点零改动。

#### Step 2：记录已核实的 Hook 归属进程

在 `MirrorWindowManager` 中维护：
```swift
private struct VerifiedHookOwner {
    let pluginID: String
    let processID: String
    let runtimeID: String
    var firstDeadObservedAt: ContinuousClock.Instant?
    var consecutiveDeadScans: Int = 0
}

private var verifiedHookOwners: [String: VerifiedHookOwner] = [:]
```
生命周期规则：
- **写入/刷新**：在 `reconcileDetectedAgentSessions` 中，当某个 pane 为 hook-owned（`!processDetectedPaneIds.contains(paneId)` 且 `paneStates[paneId]?.agentSession != nil`），且进程扫描对该 pane 检测到**单一匹配进程**（`info.processIDs.count == 1 && info.pluginID == session.pluginID`）且拿到非空 `runtimeID` 时：
  - 写入 `verifiedHookOwners[paneId] = VerifiedHookOwner(pluginID: info.pluginID, processID: pid, runtimeID: runtime)`（隐式清零 `firstDeadObservedAt` 与 `consecutiveDeadScans`）。
- **收到 Hook `applyState` 时**：
  - 若 `pluginID` 改变：移除 `verifiedHookOwners[paneId]`（不能把旧插件的 PID 套在新插件上，同时直接保护 `pluginStateTakesOwnership` 场景）；
  - 若 `pluginID` 未变且存在 `verifiedHookOwners[paneId]`：清零 `firstDeadObservedAt = nil`、`consecutiveDeadScans = 0`；如果当前 `agentIdentities.runtimeID(owner.processID) != owner.runtimeID`（说明原记录的 PID 已死而新 Hook 来自其他存活进程），直接移除旧 `verifiedHookOwners[paneId]`，等待后续扫描重新核实新归属！
- **清理**：`clearAgentSessionState` 与 `updatePaneStates(from:)` 剪枝 `stalePaneIds` 时同步 `verifiedHookOwners.removeValue(forKey: paneId)`。

#### Step 3：五重条件门控回收判定

`reconcileDetectedAgentSessions` 增加默认参数（向后兼容所有既有单测调用）：
```swift
@discardableResult
public func reconcileDetectedAgentSessions(
    _ panes: [String: TmuxService.DetectedAgentPane],
    paneLiveness: [String: TmuxService.PaneProcessLiveness]? = nil,
    capturedAt: ContinuousClock.Instant? = nil
) -> Bool
```

当 `paneLiveness != nil`（即来自可信的完整 `AgentProcessSnapshot`）时，对每个存在 `verifiedHookOwners[paneId]` 且**不在 `panes` 中**、仍处于 hook-owned 状态的 pane，依次校验 **5 条必要条件**：

```mermaid
flowchart TD
    S["hook-owned pane 不在 detected 中<br/>且存在 verifiedHookOwners[paneId]"] --> C1{"1. owner.pluginID ==<br/>session.pluginID ?"}
    C1 -->|否| K["保留（移除过期 owner）"]
    C1 -->|是| C2{"2. paneLiveness[paneId] 存在 ?"}
    C2 -->|否| K2["保留（等 prune 处理关闭 pane）"]
    C2 -->|是| C3{"3. runtimeID(owner.pid)<br/>!= owner.runtimeID ?"}
    C3 -->|否：进程仍存活| R["清零 deadScan 计数，保留"]
    C3 -->|是：内核确认原进程已死| C4{"4. liveness.isDead == true ?"}
    C4 -->|是：pane 已死| CL["立即清理<br/>clearAgentSessionState +<br/>invalidateSavedConversation"]
    C4 -->|否| C5{"4b. EditorOverride.isKnownShell<br/>(foregroundCommand) ?"}
    C5 -->|否：前景非 shell| R2["清零 deadScan 计数，保留"]
    C5 -->|是：前景已退回 shell| C6{"5. consecutiveDeadScans >= 2<br/>且距首次观测 >= 2s ?"}
    C6 -->|否| INC["记录/累加 deadScan，等待下次快照"]
    C6 -->|是| CL
```

**时序与节拍核验**：
- `MirrorWindowManager` 后台周期对账间隔为 **10 秒**（`Self.agentReconciliationInterval`），`TmuxService` 进程快照缓存寿命为 **1 秒**（`agentProcessSnapshotLifetime`）。
- 要求 `consecutiveDeadScans >= 2` 且 `capturedAt - firstDeadObservedAt >= .seconds(2)`：
  - 彻底免疫 1 秒内复用缓存快照或连续两次按需探针在 100ms 内误判；
  - 正常崩溃后，最多经历 2 个后台周期（10–20 秒；若期间有按需刷新则最快 ~2 秒）即自动清理孤儿态，侧边栏平滑回到普通终端图标，并释放旧的 `claudeSessionID` 与 `agentControlTarget`。
- 当 `liveness.isDead == true`（开启 `remain-on-exit` 且进程已结束）时，tmux 已直接宣告命令退出，无需等待 2 秒即可在首次扫描立即清理。

---

## 8. 风险分析与边界核查

| 潜在风险 | 缓解措施 |
|---|---|
| 1. `paneId(forClaudeSessionID:)` 在两 Tab 同 session 场景下返回 `nil`，用户看不到 OTLP 遥测 | 本身两个 Tab 共享同一 `session.id` 时，OTLP 无法区分归属哪个 Tab；拒写优于随机错写。同时专项五清理崩溃孤儿 Tab 后，旧 Tab 残留导致的假冲突会大幅减少 |
| 2. Workflow 跨窗移动后 `existingStart` 幂等比对过宽，导致同一 `requestID` 误接受不同角色绑定 | `sameStartSelection` 依然强校验角色 key 集合、`instance.id`、`agentID`、`matchesBinding`（含 `serverID + paneUUID + pluginID + pid + runtimeID + conversationID`）与 `workingDirectory`，仅放开 `windowID` 变动 |
| 3. `pruneClosedPanes` 误删并发启动或 tmux 重启复用同号且尚在 sidecar 翻译中的新 pane | 传递显式 `ClosedPanePruneTarget`（含旧进程身份、旧 `serverProcessID` 与刷新开始时刻 `observedAt`），Host 在清理前及插件扇出前扣减当前 `paneStates.keys`，插件侧按旧实例匹配 + `observedAt` + 非旧 server 进程存活判定精准删除，绝不使用白名单或按裸窗格号盲删 |
| 4. Hook-owned 回收误杀使用非标准 shell（如自定义脚本名）或短时重启的 Agent | 仅当 `EditorOverride.isKnownShell(foregroundCommand)` 为真（`bash`/`zsh`/`fish`/`sh` 等已知 shell）且原进程 `runtimeID` 已被内核证实死亡且持续 ≥ 2s、2 次独立快照才清理；未知命令或 wrapper 绝不触发 |
| 5. `scrollingAgentID` 改名可能与 `main` 分支未提交的 `TerminalMouseScrollRoutingTests.swift` 产生合并冲突 | 该改动放在最后一个独立 Phase（或独立 commit），并在提交前检查目标分支 diff，保持改动机械、局部、易 rebase |

---

## 9. 分阶段实施顺序

按风险收益比和依赖关系拆分为 **3 个独立可验证的阶段**，每阶段独立提交、独立跑单测：

### Phase 1：正确性收口与内存剪枝（最高价值、最小改动面）
1. **双轨口径与歧义保护**：
   - `MirrorWindowManager.resolvePaneId(forClaudeSessionID:)` + 去重告警；
   - `PaneState.verifiedControlConversationID` / `effectiveControlConversationID`；
   - `AgentModelStatusBar.displayKey` 补齐 `pluginID` 校验与双轨一致守卫；
   - iOS `WindowLayoutView.windowActionsMenu` 补齐 `pluginID` 与 `agentControlTarget` 校验。
2. **跨窗 `windowID` 解耦**：
   - 修正 `AgentWorkflowApproval.matches(_:)`、`AgentWorkflowStore.start`、`AgentWorkflowStore.existingStart`、`OrbieDiscoveredAgent.matches(_:)`、`AgentModelDisplayCache.Key`。
3. **裸 `%pane` 缓存统一剪枝**：
   - `MirrorWindowManager.updatePaneStates(from:observedAt:)` 补齐 `verifiedWriterSessionsByPane`、`verifiedHookOwners` 与 `localRoundTimer.retain` 剪枝，并在 `!closedTargets.isEmpty` 时触发 `onClosedPanesPruned(closedTargets, prunedWindowIDs)`；
   - `PluginCore.pruneClosedPanes(_:isProcessAlive:)` 默认空实现 + `ClosedPanePruneTarget` + `PluginRegistry` / `OpenCodePluginCore` / `AntigravityPluginCore` 实例感知清理实现；
   - `AppCoordinator` 在 `onClosedPanesPruned` 中统一剪枝 Host 缓存并扇出给 `PluginRegistry`（保持 `onPaneStatesPruned` 专职 badge 下降通知）。

### Phase 2：Hook-owned 崩溃孤儿会话回收
1. `TmuxService` 扩展 `captureAgentProcessSnapshot()` 拉取 `pane_current_command` 与 `pane_dead`，新增 `detectAgentProcessScanIfAvailable`。
2. `MirrorWindowManager` 实现 `verifiedHookOwners` 跟踪与 5 重条件正向死亡证明清理，接入 `refreshDetectedAgentSessions`。

### Phase 3：命名去歧义与契约文档同步
1. 纯 Swift 符号重命名：`TerminalMouseScroll` / `scrollingPluginID`、`OrbiePanelController.selectedChatID` / `OrbiterService.historyChatID`、`DirectoryRoomForm` / `NewAgentTabPanel` / `AgentsSettingsView` 内部 `pluginID`。
2. 更新 `docs/agent-identity.md` 补充命名规范与 L4 双轨对话 ID 契约，并按需登记到 `docs/README.md`。

---

## 10. 测试与验收矩阵

所有阶段均使用 `./scripts/unit-tests.sh` 运行定向与相关全量单元测试，并新增以下回归用例：

| 覆盖项 | 验收用例 |
|---|---|
| **多 Tab 相同 `claudeSessionID` 歧义** | 两个 pane 持有相同 `claudeSessionID` 时，`resolvePaneId` 返回 `.ambiguous`，`paneId(forClaudeSessionID:)` 返回 `nil`，`applyTelemetry` / `applyPermissionMode` 不落盘到任一 pane；关闭其中一个 pane 后立即恢复正常落盘 |
| **`AgentModelStatusBar` 守卫** | `expectedInstance` 的 `pluginID` 不匹配返回 `nil`；Codex 首轮前 `expectedInstance.conversationID == ""` 且 `agentControlTarget` 已有原生 Thread ID 时守卫与 `displayKey` 一致 |
| **iOS 窗口菜单守卫** | 打开菜单后 `agentControlTarget?.conversationID` 在首轮前变化（`claudeSessionID` 仍为 `nil`）或 `pluginID` 变化，菜单点击动作被拦截不执行 |
| **跨 Window 移动兼容性** | ① 移动运行中 Agent Tab 到另一窗口（仅 `windowID` 变化），`AgentWorkflowApproval.matches`、`AgentWorkflowStore.start`、`existingStart` 幂等重放、`OrbieDiscoveredAgent.matches` 全部通过；② 同场景下若进程或对话变更则仍被拒绝；③ `AgentModelDisplayCache` 跨窗移动命中缓存、切换 `serverID` 或 `runtimeID` 失效；④ 既有 `AgentIDTests.legacyTargetPreservesWireAndExtractsIdentity` 保持通过 |
| **裸 `%pane` 缓存剪枝与同号复用** | ① 关闭旧窗格 `%2` 触发 `updatePaneStates` 后：`verifiedWriterSessionsByPane`、`openCodeControlRuntimeByPane`、`agentModelCatalogs`、`skippedCodexHookReviews`、`windowRenameRevisions`/`Titles`、`OpenCodePluginCore.rootSessions`、`AntigravityPluginCore.lsEndpointsByPane`（含取消 `pendingStops`）均被清除，即便同 tmux server 仍在存活；② 并发启动 `%3`（sidecar 翻译中或回调前入表）与同号已重绑 `%2` 均不受影响；③ tmux 重启复用 `%0`（无论旧 `%0` 是普通 shell 还是已核实 Agent 窗格，且涵盖独立进程扫描先于旧空快照返回、经由 `wirePaneRefresh` 与周期校验两条刷新入口的重叠时序）时，关闭目标不包含新服务器进程，旧记录与旧 `pendingStops` 清除，新实例端点、根会话与新 `pendingStops` 完整保留 |
| **Hook-owned 孤儿回收** | ① 既有 `AgentProcessReconciliationTests.pluginStateTakesOwnership` 保持通过；② Hook 接管且 `verifiedHookOwners` 确认单进程后，模拟进程死亡（`runtimeID` 变更）+ 前景为 `zsh`：第 1 次快照不清理，间隔 < 2s 的第 2 次快照不清理，间隔 ≥ 2s 的第 2 次快照清理并同步清 `claudeSessionID`/`agentControlTarget`；③ 两次快照间收到新 `applyState` 重置计数不清理；④ 前景为非 shell 命令（如自定义 wrapper）不清理；⑤ `pane_dead == true` 首次快照立即清理；⑥ 从未被进程扫描确认过归属的 Hook 会话永不误清 |
| **命名去歧义** | `CtrlxCommon`、`CtrlxFeature`、`CtrlxServerFeature` 及所有测试靶点无编译警告，Wire Codable 往返测试（`AgentWorkflowWireTests`、`ResourceTab`、`PaneState`）全部通过 |
