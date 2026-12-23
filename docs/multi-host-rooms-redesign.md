# 多 Host 场景 Rooms 界面与交互重构方案

**状态**　已完成阶段 1–4 代码落地与自动化验证（基于基线 `d89965fe`）；第 10 节记录本次测试/双端编译结果及待现场/真机验收项。本文档记录已确认的产品交互、协议扩展、共享活跃度模型、双端（iOS + macOS）UI 改造与分阶段实施计划，作为后续开发的单一事实来源。

**目标**　解决多 Host、多 Room 场景下（尤其是 iOS 小屏）活跃 Room 被大量休眠 Room 淹没的问题：
1. 在 `CtrlxCommon` 建立跨 Host 统一活跃度分层与排序模型，**iOS 完整改版 + macOS 侧边栏与 `Cmd+K` 同步联动**；
2. 保持界面**简洁无顶部筛选胶囊**，首屏直接呈现跨 Host「活跃中」与独立可折叠的「最近活跃」，下方各 Host 默认折叠并保留全部 Host 级能力；
3. 新增**跨端同步的 Room 置顶（`@ctrlx-pinned`）**与 **Host 侧真实用户交互时间（`lastUserInteractionAt`）透传**，让纯终端、纯资源与 Agent Room 都能基于高信噪比信号准确参与活跃感知，彻底避免后台空闲 TUI 重绘或 App 重启污染 `Recent`，同时严格控制 Relay 流量与老 Host 兼容边界。

现行相关参考：[Architecture](architecture.md)、[Services](services-reference.md)、[Room naming migration](room-migration-design.md)、[Workspace recovery](workspace-recovery-design.md)、[Relay communication audit](relay-communication-audit.md)。

---

## 1. 背景与现状痛点

当前 Rooms 列表在 iOS 与 macOS 上均采用**严格按 Host 展开平铺**的结构：

- **iOS**：[RoomListView](../CtrlxPackage/Sources/CtrlxFeature/Views/RoomListView.swift) 顶部为独立的 `Workflows` Section，随后对 `settings.pairedHosts` 逐个渲染不可折叠的 `HostRoomsSection`。每个 Host 分区还附带 `WorktreeStatusButton` 与 `UsageOverviewView`，在配对 3–5 台 Host、每台 8–15 个 Room 时，排在前方的不活跃 Host 会占据数屏高度，真正处于 `waiting` / `working` 的 Room 被埋在深处。
- **macOS**：[MainView](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MainView.swift) 侧边栏同样按 `This Mac` + 多个 [RemoteHostSidebarSection](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MainViewComponents/RemoteHostSidebarSection.swift) 全部展开，Host 无法折叠，且缺乏跨 Host 活跃聚合视图；[RoomSwitcherView](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MainViewComponents/RoomSwitcherView.swift)（`Cmd+K`）默认未按跨 Host 活跃度优先排列。
- **已有辅助入口的局限**：
  - [IOSPendingAttentionView](../CtrlxPackage/Sources/CtrlxFeature/Views/IOSPendingAttentionView.swift)（铃铛弹窗）只覆盖 `waiting` / `doneWorking`，不包含正在 `working` 或刚刚交互过的 Room，也不是主列表入口；
  - iOS Rooms 列表缺少跨 Host 搜索（`.searchable`），且新建 Room（`+`）绑在各 Host 分组头，多 Host 下操作路径过深；
  - 当前线上传输只有 `PaneState.lastAgentActivityAt`（仅 Agent hook 写入），没有普通终端的 tmux 活跃时间，也缺少跨端一致的 Room 置顶（Pin）能力。

---

## 2. 已确认的核心产品决策

| 编号 | 决策项 | 确认结论 |
| --- | --- | --- |
| D1 | 落地范围 | `CtrlxCommon` 抽共享跨 Host 活跃模型；**iOS 完整改版 + macOS 侧边栏（含 `Cmd+K` 切换器）同步支持** |
| D2 | 「最近活跃」形态 | 作为「活跃中」紧下方的**独立可折叠小节**（`Recent`，30 分钟内有活动或本机刚打开过的 Room，最多 5 条），解决 `markHandled()` 导致刚读完的 Room 瞬间跳走的问题 |
| D3 | Pin 存储方式 | **跨端同步**：Host 侧以 tmux session 级选项 `@ctrlx-pinned` 持久化（同步覆盖 `ResourceRoom` 与工作现场恢复），经 `SetSessionPinned` 命令读写并由能力位 `supportsSessionPinning` 门控 |
| D4 | 纯终端与跨端最近活跃时间 | **高信噪比真实业务信号（方案 A）**：去除 tmux `#{session_activity}` / `#{window_activity}` 原始输出采集，改为由 Host 记录并持久化 **真实用户交互时间 `lastUserInteractionAt`**（1 秒精度，覆盖终端输入、Chat/审批回复、新建/切换 Room 与资源变更，随 `SessionState` 跨端同步），仅参与「最近活跃」与排序，不误判为 `Working` |
| D5 | 界面形态 | **简洁的无胶囊版**：不增加顶部横向 Host 筛选胶囊条；采用「跨 Host 活跃中 + 可折叠最近活跃 + 可折叠 Host 目录 + 原生 `.searchable` 搜索 + 顶部统一 `+`」 |
| D6 | Orbie 系统 Room | 沿用现有定位：各 Host 折叠头右侧保留 `✨` Orbie 入口；`isOrbie` 底层 Room 默认不占「活跃中 / 最近活跃」坑位，**仅当其本身处于 `needsAttention`（等待用户回复/审批）时浮出提醒** |

---

## 3. 整体架构与数据流

```mermaid
flowchart LR
    subgraph Host["Mac Host (CtrlxServerFeature)"]
        TM["TmuxService (list-panes -a)"]
        MW["MirrorWindowManager"]
        WR["WorkspaceRecoverySnapshot / WorkspaceTmuxClient"]
        RR["HostResourceRoomStore"]
        AC["AppCoordinator (SessionStateMessage / SetSessionPinned)"]
    end

    subgraph Wire["Wire & Models (CtrlxNetworking)"]
        PS["PaneState (+ isPinned, lastUserInteractionAt)"]
        RM["ResourceRoom (+ isPinned, lastUserInteractionAt)"]
        SM["SessionStateMessage (+ supportsSessionPinning)"]
        CM["SetSessionPinned CommandSpec"]
    end

    subgraph Common["Shared Logic (CtrlxCommon)"]
        RS["RoomStore (+ hostsSupportingSessionPinning)"]
        VT["RoomVisitHistory (localLastVisitedAt)"]
        CG["CrossHostRoomGrouping / RoomActivityTier"]
    end

    subgraph UI["Clients"]
        IOS["iOS RoomListView (Activity First / By Host)"]
        MAC["macOS MainView Sidebar + RoomSwitcherView"]
    end

    TM -->|"@ctrlx-pinned"| MW
    RR -->|"isPinned, lastUserInteractionAt"| AC
    MW --> AC
    MW <--> WR
    AC <--> Wire
    Wire <--> RS
    RS --> CG
    VT --> CG
    CG --> IOS
    CG --> MAC
    MW --> CG
```

---

## 4. 协议、持久化与防流量放大设计

### 4.1 跨端 Pin 持久化与协议（`@ctrlx-pinned` + `SetSessionPinned`）

完全对齐现有 `@ctrlx-color` / `@ctrlx-emoji` / `@ctrlx-description` 路径，避免造新轮子：

1. **tmux 存储**（[TmuxService](../CtrlxPackage/Sources/CtrlxServerFeature/Services/TmuxService.swift)）：
   - 新增 session 级 user option `private static let pinnedOptionKey = "@ctrlx-pinned"`。
   - 置顶写入 `"1"`；取消置顶通过 `set-option -u` 清除（通过现有 `setSessionOption` 先清理可能残留的 window 级覆盖）。
   - `setSessionPinned(_ pinned: Bool, for sessionName: String, expectedWorkspacePane: WorkspacePaneIdentity? = nil)` 经 `runWorkspaceCommand(..., scope: .session)` 校验会话身份，防止并发重建后误标新 Room。
   - 在 `paneListFormat` 末尾追加 `#{\(Self.pinnedOptionKey)}`（**必须追加在末尾作为可选字段**，确保既有测试与旧解析器索引不错位）。

2. **纯资源 Room 支持**（[ResourceTabs](../CtrlxPackage/Sources/CtrlxNetworking/Models/ResourceTabs.swift)、[HostResourceRoomStore](../CtrlxPackage/Sources/CtrlxServerFeature/Services/HostResourceRoomStore.swift)）：
   - `ResourceRoom` 增加可选字段 `public var isPinned: Bool? = nil`（默认 `nil`，老对端容错解码）。
   - 当对仅含独立资源标签、无 tmux pane 的 Room 执行 Pin 时，直接更新 `HostResourceRoomStore` 中的 `isPinned` 并触发快照刷新；当同一 Room 同时有 tmux pane 与 `ResourceRoom` 时，两侧保持同步。

3. **工作现场恢复**（[WorkspaceRecoverySnapshot](../CtrlxPackage/Sources/CtrlxServerFeature/Services/WorkspaceRecovery/WorkspaceRecoverySnapshot.swift)、[WorkspaceTmuxClient](../CtrlxPackage/Sources/CtrlxServerFeature/Services/WorkspaceRecovery/WorkspaceTmuxClient.swift)）：
   - `WorkspaceTmuxClient.format` 追加 `#{@ctrlx-pinned}`；
   - `SavedSession` 增加 `var pinned: Bool?`（`decodeIfPresent` 兼容历史快照）；
   - 恢复 session 时若 `saved.pinned == true`，在 `WorkspaceTmuxClient` 重建命令链中写入 `set-option -t <target> @ctrlx-pinned 1`。

4. **Wire 模型与命令**（[RelayMessages](../CtrlxPackage/Sources/CtrlxNetworking/Models/RelayMessages.swift)、[CommandModels](../CtrlxPackage/Sources/CtrlxNetworking/Models/CommandModels.swift)）：
   - `PaneState` 新增：
     - `public var isPinned: Bool?`（仅在置顶时为 `true`，未置顶为 `nil`，不增加普通 pane 体积）；
     - `public var lastUserInteractionAt: Date?`（Unix 秒级时间戳，与 ISO-8601 线精度一致）。
   - `ResourceRoom` 同步新增 `public var lastUserInteractionAt: Date?`，使纯资源 Room 也能跨端同步最近交互时间。
   - `SessionStateMessage` 新增能力位：
     - `public let supportsSessionPinning: Bool?`（新 Host 返回 `true`，老 Host 缺省为 `nil`）。
   - `CommandModels` 新增 `SetSessionPinned(sessionName: String, pinned: Bool)`（以及 `RemoteCommand.setSessionPinned`），复用 `expectedWorkspacePane` 身份绑定校验；[AppCoordinator](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator.swift) 中按 `setSessionEmoji` 同模式处理并通过 `onSessionMetadataChanged` 广播 `pushSessionStateToAll()`。
   - `RoomStore` 新增 `public private(set) var hostsSupportingSessionPinning: Set<String> = []` 并在接收 `SessionStateMessage` 时维护。
   - `RemoteRoom` / `TmuxWindow` / `LocalRoom` / `RoomSidebarData` 暴露统一计算属性：
     - `isPinned: Bool`（任意 pane 为 `true` 或 `resourceRoom?.isPinned == true`）；
     - `lastUserInteractionAt: Date?`（结合 `resourceRoom?.lastUserInteractionAt` 与身份校验后的 pane `lastUserInteractionAt` 最大值）。

5. **CLI 对齐（可选随阶段 1 补齐）**（[RoomCommands](../CtrlxPackage/Sources/CtrlxCLI/Commands/RoomCommands.swift)）：
   - 本地 JSON-RPC 新增 `session.setPinned`（以及 `ctrlx set-room-pinned` 或 `ctrlx room pin` / `unpin`），并在 `list-rooms --json` 中输出 `pinned` 与 `last_user_interaction_at`。

6. **老 Host / 老 Viewer 兼容规则**：
   - **新 Viewer 连老 Host**：`supportsSessionPinning != true` 时，界面**不发送 `SetSessionPinned`**（隐藏或禁用远端 Pin 操作，避免本地/远端双真相源冲突）；`lastUserInteractionAt == nil` 时自动降级使用 `lastAgentActivityAt` + 本机 `localLastVisitedAt`，同时忽略老版本可能携带的噪声 `sessionActivityAt`。
   - **老 Viewer 连新 Host**：所有新增 Wire 字段均为可选属性，老 Viewer 自动忽略未知 JSON key，零破坏。

### 4.2 Host 侧真实用户交互时间（`lastUserInteractionAt`）与防流量放大策略

最初设计曾考虑透传 tmux 的 `#{session_activity}` / `#{window_activity}`，但在真实环境中验证发现两类严重噪声：
1. 空闲运行的 TUI（例如 `agy`、`htop`、带时钟状态栏等）会每秒向 PTY 重绘，导致未使用的 Room 的 `#{window_activity}` 永远保持为 `now`，且 60 秒分桶后与真正在用的 Room 时间打平并退化为字母序；
2. Mac App 重启重连 tmux 时，tmux 会把全部 session 的 `#{session_activity}` 集体刷新为重启时刻，导致长期休眠的 Room 误入 `Recent`。

因此改为**高信噪比真实业务信号（方案 A）**，完全移除 tmux 原始活动时间戳采集，改由 `RoomInteractionStore` + `MirrorWindowManager` 维护 `lastUserInteractionAt`：

1. **持久化与身份隔离（`RoomInteractionStore`）**：
   - 按持久 Room `sessionID: UUID` 存储 1 秒精度时间戳（与线上的 ISO-8601 精度完全一致），避免 60 秒分桶把不同时刻的真实操作抹平打成字母序；
   - Room 重命名自动保留，关闭重建同名 Room（新 `sessionID`）不会继承旧时间；Mac App 重启后精准恢复历史交互时间，未触碰的 Room 保持静默；
   - 保留 30 天 / 上限 500 条裁剪，跨 Room 切换立即落盘，同 Room 连续输入至少 5 秒节流落盘。
2. **仅记录真实用户交互，严格排除噪声**：
   - **记录来源**：Mac 本地切房/新建 Room/新建窗口/终端编辑输入（键入、粘贴、文件拖入、Note 粘贴、分屏）、远端 Viewer 终端编辑输入（`TmuxCommandExecutor` 非阻塞回调，通过 `AgentWorkflowInputGate.editsInput` 过滤焦点报告 `ESC[I`/`ESC[O` 与滚轮/悬停）、Agent Tab Chat 变更操作、人工审批/问答回复（排除 `automatic == true` 的 yolo 自动审批）、资源标签与 Note 变更、CLI 创建/切换 Room；
   - **明确排除**：后台 tmux PTY 输出、定期刷新与 App 重启重连、只读轮询（列表/帧拉取/快照查询）、Orbie 系统 Room。
3. **同房防抖与 Host → Viewer 合并广播节流**：
   - **同 Room 连续输入冷却（10 秒）**：在同一个 Room 内连续打字时，10 秒内不重复改写 `paneStates`、不触发 SwiftUI 侧栏重绘也不触发广播；一旦切换到另一 Room，立即突破冷却按秒级精度记录，保证先后顺序严格准确；
   - **广播节流**：切换 Room 或空闲恢复触发立即合并广播（全局最小间隔 **5 秒**，复用 `sessionActivityRevision` + `enqueueSessionStateBroadcast` 防止与单端快照竞态）；同 Room 持续输入最多每 **60 秒** 补发一次低频刷新；
   - **纯资源 Room 同步**：写入 `paneStates` 后、调度广播前同步更新 `HostResourceRoomStore` 中的 `ResourceRoom.lastUserInteractionAt`。
4. **语义隔离**：
   - `lastUserInteractionAt` **只用于「最近活跃」判断和列表时间排序**，永远不把普通 shell 误标为 `Working` 或 `Waiting`。

---

## 5. 共享跨 Host 活跃度模型（`CtrlxCommon`）

在 `CtrlxCommon/Models/` 新增共享模型（例如 `CrossHostRoomsLayout.swift` 与 `RoomVisitTracker.swift`），让 iOS `RoomListView`、macOS 侧边栏与 macOS `RoomSwitcherView` 共用同一套判定与排序规则。

### 5.1 复合身份与访问追踪

- **跨 Host 唯一键**：
  - 所有跨 Host 列表行 ID、置顶操作、本机访问记录均按复合键 `(hostKey, sessionName)` 索引（macOS 为 `Local / Remote(hostID)` + `sessionName`，iOS 为 `hostID` + `sessionName`），严禁仅按 `sessionName` 或 `paneId` 索引。
- **本机最近访问追踪（`RoomVisitTracker`）**：
  - 当用户在当前设备点击进入某个 Room（或返回时记录刚离开的 Room），记录轻量时间戳 `localLastVisitedAt[(hostKey, sessionName)] = now`（可持久化到本机偏好，Room 重命名时同步迁移 key，关闭/解除 Host 配对时清理）。
  - 作用：
    1. **立即防跳动**：刚点进去看过 `doneWorking` 的 Room，哪怕老 Host 未下发 `sessionActivityAt` 或 tmux 未产生新输出，退回列表时也立即稳留在「最近活跃」中；
    2. **离线/老 Host 兜底**：兼容未升级的 Host。

### 5.2 活跃分层定义（`RoomActivityTier`）

仅对**在线 Host**（macOS 的 `This Mac` 始终视为在线；远端 Host 需 `connection?.isHostConnected == true`）上的 Room 计算活跃分层：

| 层级 | 枚举值 | 判定条件（满足其一） | 所属展示区 |
| --- | --- | --- | --- |
| 1 | `.needsAttention` | `displayedState == .waiting`（提问/审批/完成未读/手动 Waiting）或 `hasPendingQuestions` 或 `activeWorkflowStatuses` 含待处理项 | 未置顶（或待处理 Orbie）→ **活跃中（Active）**；置顶非 Orbie → 固定留在 **已置顶（Pinned）** |
| 2 | `.working` | `displayedState == .working` 或 `effectiveProgress != nil`（`OSC 9;4` 进度）或存在运行中 Workflow | 未置顶 → **活跃中（Active）**；置顶非 Orbie → 固定留在 **已置顶（Pinned）** |
| 3 | `.pinned` | `isPinned == true`（非 Orbie，且不属于前两层） | **已置顶（Pinned）** |
| 4 | `.recent` | 不属于前三层，且 `effectiveRecencyTimestamp` 距当前时间 **≤ 30 分钟**（`1800s`） | **最近活跃（Recent）** |
| 5 | `.quiet` | 其余休眠/纯终端 Room，或离线 Host 的缓存 Room | 仅在对应 **Host 目录** 中展示 |

其中：
- `effectiveRecencyTimestamp = max(lastAgentActivityAt, lastUserInteractionAt, localLastVisitedAt)`（取非空最大值）。
- **Orbie 规则**：当 `room.isOrbie == true` 时：
  - 若 `tier == .needsAttention`：进入 **活跃中（Active）**，确保 Orbie 提问/审批不会被漏掉；
  - 其他状态：不进入 `Pinned` / `Active` / `Recent`，继续通过 Host 头部的 `✨` 入口或展开 Host 后列表底部的 Orbie 项访问。
- **离线 Host 规则**：远端 Host 未连接时，其缓存 Room 一律归入 `.quiet`（不进入顶部 `Pinned` / `Active` / `Recent`），并在 Host 折叠条中标注离线状态。

### 5.3 组内排序规则

- **已置顶（Pinned）**：
  1. 位于列表最顶部（仅在存在在线非 Orbie 置顶 Room 时展示），与 `Active` / `Recent` 严格互斥；
  2. 无论实时状态处于 `needsAttention`、`working` 还是 `idle`，均**固定停留在 `Pinned` 原位不跳走**，实时状态通过行内指示灯/进度条表达；
  3. 严格按固定空间序排列：**Host 顺序 → 该 Host 内手动顺序（`preferredSessionNames`）→ `sessionName` 字典序**，不随时间戳或点击访问重排。
- **活跃中（Active）**：
  1. 仅展示未置顶的 `.needsAttention` / `.working`（及处于 `.needsAttention` 的 Orbie）；
  2. **不按 `effectiveRecencyTimestamp` 重排，也不因 `waiting ↔ working` 切换互相换位**，与 `Pinned` 同样采用固定空间序（**Host 顺序 → 该 Host 内手动顺序 → `sessionName` 字典序**），彻底避免多 Agent 并行调工具或点击行时列表跳动；
  3. 不在跨 Host 聚合区启用跨 Host 手动拖拽。
- **最近活跃（Recent）**：
  1. 按 `effectiveRecencyTimestamp` 降序；
  2. **最多展示 5 条**（常量 `recentLimit = 5`），保持首屏紧凑；
  3. 仅展示 `Pinned` / `Active` 之外的在线 Room（与顶部区块严格互斥，避免重复）。
- **`Cmd+K` 快速切换器与跨 Host 搜索（`allEntries`）**：
  - 继续保留「在线优先 → 层级（`.needsAttention` > `.working` > `.pinned` > `.recent` > `.quiet`）→ `effectiveRecencyTimestamp` 降序 → 固定空间序」排序，方便一键跳转到最新待处理会话。
- **各 Host 目录内排序**：
  - 复用现有 `RoomSortData.sortedRemoteRooms` / `RoomSortData.sortedLocalRooms`：
    - 保留各 Host 自己的手动拖拽排序（`remoteSessionOrder(for:)` / `localSessionOrder`）；
    - 自动排序时，对同优先级的 `idle` 与纯终端 Room，使用 `max(lastAgentActivityAt, sessionActivityAt)` 作为 recency tie-breaker，并让 `isPinned` 在自动排序中优先于未置顶的同态 Room（`waiting > working > pinned > idle(recent) > plain terminal(recent)`，具体与现有排序模式兼容：`alphabetical` / `sessionName` 不打乱名称序）。
- **Host 折叠条摘要统计**：
  - 每个 Host 计算 `attentionCount`（`.needsAttention` 数量）、`workingCount`（`.working` 数量）、`activeCount = attentionCount + workingCount`、`totalCount`；
  - 有 `attentionCount > 0` 时摘要高亮橙色，仅有 `workingCount > 0` 时用主题强调色或次级高亮，全休眠时显示灰色总数（如 `11 rooms`）。

---

## 6. iOS 界面与交互规范（简洁无胶囊版）

目标文件：[RoomListView](../CtrlxPackage/Sources/CtrlxFeature/Views/RoomListView.swift)、[RoomSwipeActionsModifier](../CtrlxPackage/Sources/CtrlxFeature/Views/RoomSwipeActionsModifier.swift)、[IOSSettings](../CtrlxPackage/Sources/CtrlxFeature/Models/IOSSettings.swift)、[Symbols](../CtrlxPackage/Sources/CtrlxCommon/UI/Symbols.swift)。

### 6.1 导航栏与工具栏

- **标题**：`Rooms`（`.inline`）。
- **搜索**：原生 `.searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search rooms or hosts")`。
  - 搜索非空时，列表切换为**跨 Host 扁平搜索结果**（按 `sessionName`、`customDescription`、`agentSession.displayName`、`host.displayName` 模糊匹配，活跃 Room 优先），每行附带 Host 归属标签，点击直接导航进入。
- **Leading**：Settings（`gearshape`）。
- **Trailing**：
  1. `IOSDashboardStatusButton`（沿用：多 Host 连接概览 + 额度预警）；
  2. `IOSAttentionButton`（沿用：直达精确待回复/审批 Tab）；
  3. **`+` 新建 Room 按钮**（新增到顶栏）：
     - 仅有 1 台已连接 Host：点击直接打开该 Host 的 `ProjectPickerSheet`；
     - 多台已连接 Host：原生 `Menu` 列出在线 Host（按最近使用 / 配对序排列，附绿点），点选后打开对应 `ProjectPickerSheet`；
     - 0 台在线 Host 时置灰禁用。
  4. **`⋯` 更多菜单**（替代顶栏常驻的 `EditButton`）：
     - 视图模式切换：`Activity First`（默认） / `Grouped by Host`；
     - `Expand All Hosts` / `Collapse All Hosts`（多 Host 时显示）；
     - `Edit Order`（进入/退出 List 编辑态，用于已展开 Host 内的手动排序）；
     - `Workflows`（保留快捷入口）。

### 6.2 默认模式（`Activity First`）布局——多 Host（`pairedHosts.count > 1`）

**无顶部横向 Host 胶囊栏**，首屏直接展示核心内容：

```text
┌─────────────────────────────────────────────┐
│ ⚙      Rooms          [● 仪表盘] [🔔2] [+] [⋯] │
│ 🔍 Search rooms or hosts                    │
├─────────────────────────────────────────────┤
│ (仅存在订阅过期 / 版本不匹配 / 限流 Host 时显示) │
│ ⚠ Dev-Box needs updating                    │
├─────────────────────────────────────────────┤
│ PINNED · 1                                  │
│ ┃ 📌 api-server            MacBook Pro      │
│ ┃    Idle · 3m ago                          │
├─────────────────────────────────────────────┤
│ ACTIVE · 2                                  │
│ ┃ 🟠 ctrlx-ios             MacBook Pro      │
│ ┃    Questions · 1m ago                     │
│ ┃ ◐  vaka-eval             Mac Studio       │
│ ┃    Working · 60%   ━━━━━━━━━░░░░░         │
├─────────────────────────────────────────────┤
│ RECENT · 2                              ⌄   │
│ ┃ ✨ docs-refactor         Mac Studio · 5m  │
│ ┃ ⌘  deploy-shell          Linux-Dev  · 12m │
├─────────────────────────────────────────────┤
│ HOSTS                                       │
│ ▸ ● MacBook Pro       1 attention · 11 ✨ + │
│ ▸ ● Mac Studio        1 active · 8   ✨  +  │
│ ▸ ○ Linux-Dev         Offline        ✨  +  │
├─────────────────────────────────────────────┤
│ 🔀 Workflows                                │
└─────────────────────────────────────────────┘
```

各区块细则：

1. **Host 异常提示区（条件展示）**：
   - 仅当存在 `hostSubscriptionInactive` / `versionMismatch` / `relayAccessRestriction` 的 Host 时置顶展示紧凑行（点击重试/查看详情行为沿用现有 `HostVersionMismatchRow`）。
2. **`PINNED` 与 `ACTIVE` 区块**：
   - **`PINNED`（顶部独立固定区，有置顶项才显示）**：展示跨所有在线 Host 的非 Orbie 置顶 Room，按固定空间序（Host 顺序 → 手动顺序 → 房间名）排列，状态变化或点击访问均不跳位；
   - **`ACTIVE`（紧接 `PINNED` 下方）**：展示跨所有在线 Host 未置顶的 `.needsAttention` / `.working`（含待处理 Orbie），同样按固定空间序排列，不再因 `waiting ↔ working` 或 hook/点击时间戳频繁换位；
   - **行视觉**：复用 `RoomRowView` / `TerminalRowView`，新增可选参数 `hostBadge: String?`、`isPinned: Bool` 与 `activityTimestamp: Date?`：
     - 标题行右侧（紧贴或次级胶囊）显示紧凑 Host 名称（重名时自动带上 `@username`）；
     - 置顶项在标题旁显示轻量 `Symbols.pinFill.image`（`.caption2`，`.secondary` 或强调色）；
     - 保留现有左竖颜色条、Emoji、进度条、`WorkflowPaneStatusLabel`、`SessionTelemetrySummary`。
   - 当 `pinnedRooms`、`activeRooms`、`recentRooms` 均为空时，隐藏空区块并在 `HOSTS` 上方展示轻量单行提示 `"All rooms are quiet"`（避免空白大块占位）。
3. **`RECENT` 区块（独立可折叠）**：
   - 仅当 `!recentRooms.isEmpty` 时渲染；
   - 区块头可点击折叠/展开（默认**展开**，折叠偏好持久化到 `IOSSettings.isRecentRoomsSectionCollapsed`）；
   - 最多展示 5 条，每行带 Host 标签与相对时间（如 `5m ago`，借助可见期 60s 节拍刷新，超过 30 分钟自动平滑移出）。
4. **`HOSTS` 区块（默认全部折叠）**：
   - 每个 Host 渲染一个紧凑折叠行（约 48pt 高度）：
     - 左侧：展开指示箭头（`chevron.right` / `chevron.down`）+ 连接状态点（绿/黄/红/橙）+ Host 名；
     - 中间/副文案：活跃摘要（如橙色 `1 attention · 11` / 强调色 `2 active · 11` / 次级 `11 rooms` / `Offline`）；
     - 右侧：`✨`（打开该 Host 的 Orbie）与 `+`（在该 Host 新建 Room，离线禁用）。
   - 点击 Host 行展开后，依次呈现该 Host 的完整内容：
     - `WorktreeStatusButton`（若有）；
     - `UsageOverviewView`（若有）；
     - 该 Host 的**全部 Room**（不隐藏顶部已露出的 Room，符合空间一致性；支持该 Host 内拖拽重排与「恢复自动排序」）；
     - 若该 Host 在线且无 Room，显示 `"No active rooms"`；离线显示 `"Host offline"`。
   - **展开状态持久化**：保存在 `IOSSettings.expandedHostIDs`（默认空集合即全部折叠）；`Expand All` / `Collapse All` 同步更新。
5. **行手势与操作（[RoomSwipeActionsModifier](../CtrlxPackage/Sources/CtrlxFeature/Views/RoomSwipeActionsModifier.swift)）**：
   - **右滑（`.trailing`, `allowsFullSwipe: true`）**：`Pin` / `Unpin`（黄色/橙色 tint，图标 `pin` / `pinSlash`）；若该 Host 不支持 `supportsSessionPinning` 或已离线，则隐藏该右滑动作；
   - **左滑（`.leading`, `allowsFullSwipe: false`）**：保留现有 `Rename` / `More` / `Close`；同时在 `More` sheet 中加入 `Pin Room` / `Unpin Room` 项（同样受能力位门控），方便习惯点菜单的用户。
   - 以上手势在 `PINNED`、`ACTIVE`、`RECENT`、展开的 `HOSTS` 及搜索结果中保持行为一致。
6. **单 Host 降级简化（`pairedHosts.count <= 1`）**：
   - 不强制把唯一一台 Host 折叠进 `HOSTS` 折叠行：上方正常展示 `PINNED` / `ACTIVE` / `RECENT`（有内容时），下方直接展开该唯一 Host 的区块（保留其 Host Header、`✨`、`+`、Worktree 与 Usage），避免单机用户多点一次展开。
7. **`Grouped by Host` 经典模式**：
   - 用户通过 `⋯` 菜单切回后，按 Host 分区直接展开展示，但仍保留本次新增的：Host 可折叠、跨 Host 搜索、顶栏 `+`、跨端 Pin 与 `lastUserInteractionAt` 排序。

---

## 7. macOS 侧边栏与快速切换器规范

目标文件：[MainView](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MainView.swift)、[RemoteHostSidebarSection](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MainViewComponents/RemoteHostSidebarSection.swift)、[SectionHeader](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MainViewComponents/SectionHeader.swift)、[RoomSidebarRow](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MainViewComponents/RoomSidebarRow.swift)、[RemoteRoomSidebarRow](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MainViewComponents/RemoteRoomSidebarRow.swift)、[RoomSwitcherView](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MainViewComponents/RoomSwitcherView.swift)、[Settings](../CtrlxPackage/Sources/CtrlxServerFeature/Models/Settings.swift)。

### 7.1 侧边栏布局与交互（简洁无胶囊版）

1. **视图模式控制**（`AppSettings.sidebarGroupingMode`: `.activityFirst` / `.byHost`）：
   - 多 Host（`settings.hasRemoteHosts == true`）时默认 `.activityFirst`；仅本机无远端 Host 时默认保持 `.byHost`（用户亦可在侧边栏设置或顶部轻量图标菜单手动切换）。
   - 不在侧边栏塞入占高度的横向 Host 胶囊栏；在侧边栏顶部放一个极轻量的过滤/模式入口（或整合在 Sidebar 标题工具栏中），支持切换「活跃优先 / 按 Host 分组」与「展开/折叠全部 Host」。
2. **跨 Host `Pinned`、`Active` 与可折叠 `Recent` 区块**（`.activityFirst` 模式下出现于侧边栏顶部）：
   - 汇总 `This Mac` 与所有在线 Remote Hosts，复用 `CrossHostRoomGrouping`（规则与 iOS 完全一致）；
   - 每行复用 `RoomSidebarRow` / `RemoteRoomSidebarRow`，增加轻量 Host 来源徽章（`This Mac` 或远端 Host 名）与置顶图标 `pin.fill`；
   - 点击直接选中对应本地或远端 Room（复用 `sidebarRoomSelection` 的 `.local(sessionName:)` / `.remote(hostID:sessionName:)`）；
   - 右键菜单同步支持 `Pin Room` / `Unpin Room`、`Open in New Window`、重命名/颜色/Emoji/状态设置。
   - **选中态与双处出现处理**：SwiftUI `List(selection:)` 要求每个 tag 唯一，跨 Host 聚合区块的行 tag 与下方 Host 目录中的行不能冲突；方案：在 `Pinned` / `Active` / `Recent` 中使用独立 `Button` 触发 `sidebarRoomSelection` 并按当前选中态渲染 `SidebarSelectionBackground`（与现有 `RoomReorderableRows` 样式一致），或仅将 Host 目录行绑定为 `List` selection，确保双击重命名、键盘导航与右键菜单无冲突。
3. **可折叠的 Host 分组（`This Mac` + 各 Remote Host）**：
   - [SectionHeader](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MainViewComponents/SectionHeader.swift) 增加可选折叠能力（`isExpanded: Binding<Bool>?` + `collapsedSummary: String?` + `hasAttention: Bool`）；
   - 折叠状态持久化在 `AppSettings.collapsedSidebarHostIDs`（含 `"local"` 与各远端 `pairId`）；多 Host 首次进入 `.activityFirst` 时，远端不活跃 Host 可默认折叠（或用户点一次折叠后持久记住）；
   - 折叠时在 Header 右侧显示紧凑摘要（如橙色 `1 waiting` 或 `2 active · 9`），保留原有 `+` 新建、状态绿点与远端 Host 拖拽重排手柄（`line3Horizontal`）以及 `SidebarAgentTabDrop` 拖放能力。
4. **右键菜单新增 Pin**：
   - 本机 Room：调用 `windowManager.setSessionPinned(!data.isPinned, for: sessionName, expectedWorkspacePane: identity)`；
   - 远端 Room：当 `roomStore.hostsSupportingSessionPinning.contains(host.id)` 且在线时，发送 `SetSessionPinned(sessionName:pinned:)`；否则禁用并提示更新 Host。

### 7.2 `Cmd+K` 快速切换器与菜单栏联动

- **`RoomSwitcherView`（`Cmd+K`）**：
  - 列表项默认按 `CrossHostRoomsLayout` 顺序排列（`needsAttention` → `working` → `pinned` → `recent` → `quiet`），空查询时直接把跨 Host 活跃 Room 置顶；
  - 每行左侧展示 `RoomStatusIndicator`（或终端图标）与 `pin.fill` 标记，一眼识别当前正在等待或运行中的 Room。
- **`MenuBarExtraView`**：
  - 保持现有顶部 `Needs attention` + `All Rooms` 结构，通过 `RoomSortData` 自动继承 `isPinned` 与 `lastUserInteractionAt` 的统一排序逻辑，不在菜单栏增加额外复杂度。

---

## 8. 边界条件与守护规则

| 场景 | 预期行为 |
| --- | --- |
| 多 Host 同名 Room（如两台 Mac 都有 `ctrlx`） | 跨 Host `Pinned` / `Active` / `Recent` / 搜索结果均以 `(hostKey, sessionName)` 为 ID，行内清晰标出各自 Host 名（重名 Host 附 `@username`），点击路由、Pin、Rename 均严格作用于目标 Host |
| 查看 `doneWorking` Room 后返回 | `markHandled()` 使其转为 `idle`，但因 `localLastVisitedAt` 与 `lastAgentActivityAt` 均在 30 分钟内，该 Room 平滑落入 `RECENT` 首条，不会突然消失 |
| 某台 Host 突然断网/离线 | 其 Room 立即退出顶部 `PINNED` / `ACTIVE` / `RECENT`，在 `HOSTS` 列表显示红色/黄色状态点与 `Offline`；重连并收到新快照后自动恢复 |
| 后台纯终端或空闲 TUI 持续输出（如 `agy` 重绘、`tail -f`） | 不采集 tmux 原始 `window_activity` / `session_activity`，后台输出既不会挤进 `ACTIVE` 也不会污染 `RECENT`，且零 Relay 广播 |
| Room 重命名 | `@ctrlx-pinned` 附着在 tmux session 上自动跟随；`RoomInteractionStore` 按持久 `sessionID` 存储自动跟随；`RoomVisitHistory` 在重命名成功后迁移 `(hostKey, oldName) → (hostKey, newName)` |
| 仅有独立资源标签、无 tmux pane 的 Room | Pin 与交互时间持久化在 `ResourceRoom.isPinned` / `ResourceRoom.lastUserInteractionAt`（`HostResourceRoomStore` + `RoomInteractionStore`）；参与 `PINNED`（置顶）与 `RECENT` 跨端展示 |
| 连接旧版本 Host | `supportsSessionPinning` 缺失 → 隐藏/禁用远端 Pin，永不发送未知命令；`lastUserInteractionAt` 缺失 → 回退到 `lastAgentActivityAt` + `localLastVisitedAt`，并自动忽略老版本可能发送的噪声 `sessionActivityAt` |
| 单 Host 用户 | iOS 不额外折叠唯一 Host；macOS 默认保持展开，不引入多余操作层级 |
| 顶部相对时间与 `RECENT` 过期刷新 | 仅在 Rooms 视图可见且存在 `Pinned` / `Active` / `Recent` 项（或 iOS 搜索激活）时启用 60 秒低频刷新，后台零唤醒 |

---

## 9. 分阶段实施与验证计划

### 阶段 1 · 协议、Host 持久化与 `session_activity` 透传
- **涉及模块**：`CtrlxNetworking`、`CtrlxServerFeature`、`CtrlxCLI`（可选同步）。
- **核心改动**：
  - `RelayMessages.swift` / `CommandModels.swift` / `ResourceTabs.swift`：新增 `isPinned`、`sessionActivityAt`、`supportsSessionPinning`、`SetSessionPinned`；
  - `TmuxService.swift` / `PaneInfo.swift` / `MirrorWindowManager.swift` / `HostResourceRoomStore.swift` / `AppCoordinator.swift`：读写 `@ctrlx-pinned` 与 `#{session_activity}`（60s 量化 + 冷唤醒节流广播），处理 `SetSessionPinned`；
  - `WorkspaceRecoverySnapshot.swift` / `WorkspaceTmuxClient.swift`：快照保存与恢复 `@ctrlx-pinned`；
  - `Symbols.swift`：补充 `pin`、`pinFill`、`pinSlash`。
- **验证**：单元测试覆盖 `PaneInfo` 尾字段兼容解析、60s 量化分桶、持续输出不触发高频广播、冷唤醒触发广播、`SetSessionPinned` 身份校验、老 Host 编码兼容与工作现场恢复。

### 阶段 2 · 共享跨 Host 活跃度模型（`CtrlxCommon`）
- **涉及模块**：`CtrlxCommon`。
- **核心改动**：
  - 新增 `CrossHostRoomGrouping`（`RoomActivityTier`、`CrossHostRoomsLayout`）与 `RoomVisitTracker`；
  - `RoomStore` 接入 `hostsSupportingSessionPinning`；
  - `RemoteRoom` / `TmuxWindow` / `RoomSortData` 接入 `isPinned` 与 `sessionActivityAt`。
- **验证**：单元测试覆盖多 Host 优先级（Attention > Working > Pinned > Recent > Quiet）、Recent 30 分钟窗口与 5 条上限、防跳动（`markHandled` + `localLastVisitedAt`）、离线 Host 过滤、Orbie 过滤与待处理浮出、同名 Room 隔离、老 Host 降级。

### 阶段 3 · iOS Rooms 新界面与交互（`CtrlxFeature`）
- **涉及模块**：`CtrlxFeature`。
- **核心改动**：
  - `IOSSettings` 新增视图模式、展开 Host 集合、`Recent` 折叠状态与访问记录；
  - 重构 `RoomListView`（无胶囊版：`ACTIVE` + 可折叠 `RECENT` + 默认折叠 `HOSTS` + `.searchable` + 顶栏 `+` + `⋯` 菜单 + 单 Host 简化）；
  - `RoomSwipeActionsModifier` 新增右滑 `Pin / Unpin` 与 `More` 内置顶入口（能力位门控）；
  - `RoomRowView` / `TerminalRowView` 支持 Host 标签、Pin 标记与相对时间展示。
- **验证**：iOS 单元测试覆盖视图分层组装、搜索过滤、单/多 Host 模式切换、老 Host Pin 门控；按需执行真机编译检查（遵守 `AGENTS.md`，不额外跑 iOS Simulator 构建，除非显式要求）。

### 阶段 4 · macOS 侧边栏与 `Cmd+K` 联动（`CtrlxServerFeature`）
- **涉及模块**：`CtrlxServerFeature`。
- **核心改动**：
  - `AppSettings` 新增侧边栏视图模式与折叠 Host 集合；
  - `SectionHeader` 支持折叠/展开与折叠摘要徽标；
  - `MainView` 与 `RemoteHostSidebarSection` 接入顶部跨 Host `Active` / `Recent` 区块、可折叠 Host 与右键 Pin/Unpin；
  - `RoomSwitcherView` 接入活跃优先排序与状态/Pin 图标；
  - `LocalRoom` / `RoomSidebarData` / `RoomFieldsView` 接入 `isPinned` 与 `sessionActivityAt`。
- **验证**：macOS 单元测试覆盖侧边栏排序、折叠摘要、`Cmd+K` 活跃优先排序及本地/远端 Pin；执行 macOS `CtrlxServer` 构建验证。

### 阶段 5 · 回归与验收
- 运行 `./scripts/unit-tests.sh` 覆盖全量 Rooms / Sidebar / Recovery / Relay 相关测试套件；
- 验证关键手工/隔离验收场景：多 Host（含 1 台离线 + 1 台老 Host）下 iOS 与 macOS 双端 Pin 同步、纯终端新输出唤醒进入 `Recent`、持续输出无 Relay 风暴、`doneWorking` 查看后不跳走。

---

## 10. 实施与验证记录

- **代码落地范围**：
  - 阶段 1：`CtrlxNetworking`（`PaneState`、`ResourceRoom`、`SessionStateMessage`、`SetSessionPinned`、`APISessionInfo`）、`CtrlxCommon`（`Symbols`、`RoomStore`、`ViewerRelayClient`、`TmuxWindow`、`RemoteRoom`）、`CtrlxServerFeature`（`PaneInfo`、`LocalRoom`、`TmuxService`、`TmuxCommandExecutor`、`HostResourceRoomStore`、`MirrorWindowManager`、`ConnectedViewerManager`、`WorkspaceRecoverySnapshot`、`WorkspaceTmuxClient`、`APIRequestRouter`、`AppCoordinator`）、`CtrlxCLI`（`set-pinned`）。
  - 阶段 2：`CtrlxCommon/Models/CrossHostRoomGrouping.swift`、`RoomVisitHistory.swift`、`RoomSortData.swift`、`RoomFieldsView.swift`。
  - 阶段 3：`CtrlxFeature`（`IOSSettings`、`RoomWorkspaceDestination`、`RoomSwipeActionsModifier`、`RoomListView`）。
  - 阶段 4：`CtrlxServerFeature`（`Settings`、`RoomSidebarData`、`SectionHeader`、`RoomSidebarRow`、`RemoteRoomSidebarRow`、`RemoteHostSidebarSection`、`RoomSwitcherView`、`SidebarLayoutSettingsView`、`MainView`）。
  - Review 第 1 轮修复（`#1`–`#9`）：合并 `window_activity` 活动时间采集、广播节流合并补发与 revision 防误清、纯资源 Room 远端/CLI 置顶与重建终端继承 `@ctrlx-pinned`、排序比较器严格弱序、Mac 聚合行完整编辑菜单复用、仅本机分组切换入口与 `Cmd+K` 时钟刷新。
  - Review 第 2 轮修复（`P2-02`、`P2-09`、`P2-10`、`P2-11`、`P2-12`）：修复单端快照构建与全体活动广播重叠时丢新版本的竞态（广播携带最低目标 revision 并在确认覆盖前保留待发版本）、iOS 搜索期间相对时间时钟刷新、iOS `RemoteRoomPinTarget` 触发时冻结目标身份防同名替换误置顶、Mac 键盘切换按可见侧栏跳过折叠/告警分组并支持 `.activityFirst` 聚合区去重与复合滚动定位，以及本机纯资源 Room 通过 `currentLocalRoomName` 显示选中高亮。
  - Review 第 3 轮修复（`P2-13`、`P2-14`）：为 Mac 连续键盘切换引入 `SidebarRoomCycling.CycleSession` 稳定遍历顺序快照（含超时与手动切房/折叠变更重置），并在 `ConnectedViewerManager` 引入单调 `broadcastRequestGeneration` 确保任意写入触发的全体广播不复用写入前启动的单端旧快照。
  - Review 第 4 轮修复（`P2-15`、`P2-16`）：带终端 Room 置顶/取消置顶时先同步更新 `paneStates` 与 `resourceRooms` 再统一广播（消除取消置顶后 `independentResources` 仍携带旧 `isPinned = true`），并为键盘切换引入 `groupingMode` 与 `OrderContext` 校验，使 `.byHost` 及任意手动重排/恢复自动排序/切换排序模式立即按新顺序导航。
  - Review 第 5 轮修复（`P2-17`）：`LocalRoom.isPinned(paneStates:)` 优先采用身份匹配的 `PaneState.isPinned`，避免旧 `PaneInfo.isPinned` 缓存覆盖已确认的取消置顶写入，使本机侧栏与 CLI `session.list` 立即反映最新状态。
- **自动化验证结果**：
  - `swiftformat` 与 `git diff --check`：通过。
  - `./scripts/unit-tests.sh -- --filter 'CrossHostRoomGroupingTests|RoomPinAndActivityTests|ViewerRelayClientLivenessTests|IndependentResourceTests|RoomSortDataTests|RemoteAutomaticRoomSortTests|RoomStoreSortModeTests|RoomGroupingCacheTests|OrbieSessionOrderingTests|LocalRoomOrderTests|AgentActivityTests|WorkspaceTmuxRecoveryTests|RoomSidebarDataTests|RoomSidebarRenderingTests|SidebarRoomSelectionTests|SidebarSelectionBackgroundTests|APIRequestRouterTests'`：**17 个测试套件（`CtrlxServerFeatureTests` 11 套件 165 项 + `CtrlxCommonTests` 6 套件 33 项），共 198 项测试全部通过**。
  - iOS 真机目标编译检查（`xcodebuild -workspace Ctrlx.xcworkspace -scheme Ctrlx -configuration Debug -destination 'generic/platform=iOS' ... CODE_SIGNING_ALLOWED=NO build`，含 SwiftLint）：**BUILD SUCCEEDED**。
  - macOS App + CLI 编译检查（`xcodebuild -workspace Ctrlx.xcworkspace -scheme CtrlxServer -configuration Debug -destination 'platform=macOS,arch=arm64' ... CODE_SIGNING_ALLOWED=NO build`，含 SwiftLint）：**BUILD SUCCEEDED**。
- **未覆盖的现场验收边界**：
  - 未运行 iOS 模拟器构建（按 `AGENTS.md` 规定仅在显式请求时执行），也未在真实多台物理 Mac + iPhone 真机配对环境下做手工交互与跨端 Pin 现场验收。
