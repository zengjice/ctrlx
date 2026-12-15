# Agent Tab 跨 Room 移动方案

**状态**　同一 Host 内的单 pane 移动已实现。下文区分自动化验证范围和需要多设备验收的场景。

**可以在同一 Host 上，把运行中的 Agent Tab 移到已有或新建的普通 Room。** 用户选定目标后即可继续原来的对话和任务。移动只改变 Tab 的归属，保留原进程、工作目录、Git 分支和 worktree。

## 1. 用户收益与优先级

例如，在 `dev` 里启动的 `bugfix-dev` 从一次临时排查变成了长期任务。用户可以把它移入「故障排查」，与负责复现、修复的其他 Agent 放在一起。正在跑的测试继续输出，下一条消息仍发给原来的 Agent，代码仍写入原来的 worktree。

| 场景 | 移动带来的收益 |
| --- | --- |
| 创建 Agent 时选错 Room | 直接纠正归属，省去重建会话或 Fork 的步骤 |
| 一个 Room 里的任务越来越多 | 按项目或业务拆分，缩短查找和切换 Tab 的路径 |
| 临时任务需要长期跟进 | 等待回答、执行命令期间也能整理，无需等任务结束 |
| 多个 Agent 共同处理一项任务 | 将相关 Tab 集中到同一 Room，方便对照进度，保留各自的对话和目录 |

| 评估维度 | 初评（满分 10 分） | 判断依据 |
| --- | --- | --- |
| 技术可行性 | 9 | 已有运行中移动窗口的实现，Agent 身份不依赖 Room |
| 多 Room 重度用户收益 | 9 | 长任务可以随时整理，保留上下文和运行进度 |
| 开发复杂度 | 5 | 底层操作简单，主要成本在多端同步、资源授权和重启恢复 |

建议优先覆盖同时使用多个 Room、经常运行长任务的用户。单 Room 用户的直接收益较小。评分是基于使用场景和代码的估计，尚无使用频次数据。评审时可让用户在任务运行中完成一次整理，观察能否找到入口、预判工作目录，并继续操作原 Agent。

## 2. 交互设计

Mac 可以把单个 Agent Tab 拖到侧边栏中同一 Host 的另一个普通 Room。目标行高亮后松手即可移动。长列表可将指针停在上下边缘滚动。拖到列表最后一行下方的空白处会显示虚线框，松手后输入名称，确认即可移入原 Host 上的新 Room。取消命名会保留原 Tab。

当前 Room、其他 Host 和不符合移动条件的 Room 均禁止放置。把 Tab 放在这些行或分区标题上，不会移动 Tab 或弹出独立窗口。拖出工作台、在标签栏内排序和用侧边栏手柄调整 Room 顺序的操作保持不变。

也可在 Mac 上右键点击 Agent Tab，或在 iOS 的 Tabs 列表中长按 Agent Tab，选择 **Move to Room…（移动到 Room…）**。

```text
移动到 Room…
  ✓ dev             当前 Room
    故障排查
    发布
  ─────────────
  ＋ 新建 Room…

移动后仍使用原工作目录
```

1. 仅列出当前 Host 可用的普通 Room。当前 Room 打勾且不可选。选择已有目标后直接移动，无需再次确认。
2. 选择「新建 Room…」时输入名称，创建成功后直接移入。目标以移入的 Agent 为首个 Tab，不留下空白终端，也不启动第二个 Agent。
3. 执行期间禁用重复操作。Host 确认后，发起操作的客户端打开目标 Room 并聚焦原 Tab，保持原来的 Chat 或 Terminal 模式。移入已有 Room 时将 Tab 追加到末尾，不打乱其他 Tab 的相对顺序。
4. 其他客户端同步两个 Room 的布局，保留仍有效的当前选择。如果正在查看的 Tab 已移走，则在原 Room 选取可用项。原 Room 已消失时返回 Room 列表。

## 3. 移动边界

| 对象 | 首版规则 |
| --- | --- |
| 普通 Agent Tab | 支持空闲、运行中和等待回答的单 pane Tab。Mac 工作台左右分栏中的独立 Tab 可以分别移动 |
| 进程和对话 | 保留 Agent 身份、终端内容及原生对话。移动本身不发送按键、不重放消息、不执行 `cd` 或切换分支 |
| Chat、Workflow 和通知 | 保留本机未发草稿及原 Workflow 参与者。通知按最新位置打开，回答仍须核对原会话和当前请求 |
| Agent 关联资源 | 绑定该 pane 的 Files、Browser、Simulator 跟随移动，保留原资源身份及运行状态 |
| Room 独立资源 | 用户独立创建的资源和 Room 便签留在原处。解除移出 Agent 对原 Room 人工资源的临时授权，目标 Room 的权限也不自动授予 |
| 跨 Host、跨 tmux server | 不支持。目标列表只展示当前 Host 的合格 Room |
| 特殊归属 | 排除 Orbie／Orbiter 专属 Room、被多个位置链接的窗口及单个 Tab 内包含多个 tmux pane 的情况，避免误移其他任务 |

**移走最后一个终端时**，若原 Room 还有独立资源，保留原 Room UUID 及其资源。若已空，沿用现有空 Room 生命周期，移动前在目标列表提示原 Room 将从列表消失。移动不得触发「关闭整个 Room」或清理便签。目标为仅有独立资源的 Room 时，应沿用其 UUID 建立终端会话，防止创建同名的第二个 Room。

## 4. 实现依据与成本

[Agent 身份规则](agent-identity.md)以 Host 和持久化 pane UUID 标识 Agent。Room 和窗口描述它当前所在的位置。已有关联可以继续使用同一 Agent 身份，操作时仍要核对当前进程、原生会话和授权。

| 工作项 | 成本预估 | 实现要点 |
| --- | --- | --- |
| Host 移动窗口 | 低 | 复用 Orbie 已有的 tmux 移动与身份核验逻辑，普通 Tab 不写入 Orbie 专属归属 |
| Mac 与 iOS 菜单 | 低 | 复用 Tab 菜单和 Room 选择入口，显示原目录不变及最后一个 Tab 的影响 |
| 远程命令和多端同步 | 中 | Host 声明能力，旧 Host 不展示入口。移动后刷新两个 Room 的布局、选中项和资源路由 |
| Chat、Workflow 与资源 | 中 | 按稳定身份重新定位，避免短暂缺失被当成关闭或删除，重新检查 Room 范围内的授权 |
| 恢复与异常处理 | 中高 | 将移动结果写入恢复快照，覆盖最后一个 Tab、并发移动、丢失回执和重启后的状态 |

现有 `editRoomTabLayout` 处理一个 Room 内的排序和分组。跨 Room 移动使用单独的 `moveAgentTab` 命令。Host 通过 `SessionStateMessage.agentTabMoves` 发布可移动的 pane、可选的 Room 和会消失的源 Room。只有拿到带身份的权威快照时 Viewer 才显示入口。Host 正在恢复工作区时暂不开放移动，以免未完成的恢复记录重新创建源窗口。

1. **执行前核验。** 以持久化身份定位源 Room、窗口、pane 和目标 Room。执行时再次检查窗口仍只有一个 pane、未被链接，目标未被删除或同名替换。条件不符时停止并刷新列表。
2. **移动并回读。** 参考 `TmuxService.moveRolePane` 对整窗使用 `move-window`。回读并确认同一个 pane 唯一出现在目标 Room，再更新布局、资源、恢复快照并向各 Viewer 发布结果。
3. **处理不确定结果。** 若执行后断连或回执丢失，重连后先按原 Agent 身份查找实际位置。已移入就显示目标，仍在原处才允许重试。无法唯一定位时明确提示，不重复创建 Agent，不因清理临时窗口而关闭用户任务。

相关实现可查阅 [Orbie 移动逻辑](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbieSessionPlacement.swift)、[Room 内布局编辑](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+RoomTabLayout.swift)、[独立资源归属](file-browser.md#independent-human-resource-tabs)和[工作现场恢复设计](workspace-recovery-design.md)。

## 5. 已验证的底层行为

在 macOS、tmux 3.7b 的隔离 socket 中创建两个工作目录不同的 session。源 pane 运行持续输出递增数字的普通进程。移动前后比较 PID、当前路径、窗口和 pane 标识、持久化 UUID 及输出进度。

| 隔离实验 | 观察结果 |
| --- | --- |
| 用 `move-window` 移动单 pane 窗口 | 进程 PID、原工作目录、窗口及 pane 的标识和 UUID 均保持不变，计数继续增长 |
| 用 `break-pane` 从分屏中拆出单个 pane | 进程、目录和 pane 身份保留，目标创建新窗口，其他 pane 留在原处。首版暂不提供拆分入口 |
| 移走源 session 最后一个窗口 | 源 tmux session 消失，目标保留移入的窗口。CtrlX 需要单独处理独立资源与恢复记录 |

### 应用实现与验证范围

- [Host 协调逻辑](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+AgentTabMove.swift)在工作区恢复事务内处理两个 Room，拒绝有交叉的布局编辑。原 Room 仅剩便签时也会保留，最后一条便签删除且没有其他资源后可正常回收。
- [tmux 操作](../CtrlxPackage/Sources/CtrlxServerFeature/Services/TmuxService+AgentTabMove.swift)在 tmux 执行队列中核对身份和窗口结构。创建目标会话时先启动短暂的占位进程，移入后只清理带本次随机标记的占位 pane。已有目标使用最后一个窗口索引之后的位置。
- [Viewer](../CtrlxPackage/Sources/CtrlxCommon/Models/AgentTabMove.swift)按原 Host、server、窗口和 pane 身份确认新位置。回执不确定时只请求状态，不重发移动。等待超时后提示检查当前归属。Mac 发起端在主工作台聚焦该 Tab，不发送切换 tmux 活动窗口的命令。
- [Mac 侧边栏拖放](../CtrlxPackage/Sources/CtrlxServerFeature/Views/MainViewComponents/SidebarAgentTabDrop.swift)仅接受本机应用内的 Tab 拖拽。开始拖拽时记录来源身份和可用目标，松手时重新核对当前窗口、Host 和 Room，再复用菜单的移动请求。[侧边栏测试](../CtrlxPackage/Tests/CtrlxServerFeatureTests/SidebarAgentTabDropTests.swift)覆盖同名目标、连接失效、列表落点，以及首屏只有离线 Host 时首次拖拽到边缘的自动滚动。
- [隔离测试](../CtrlxPackage/Tests/CtrlxServerFeatureTests/WorkspaceTerminalInputTests.swift)使用私有 tmux socket，覆盖移动、进程和目录保持、重名、临时分屏或链接以及过期请求。[布局测试](../CtrlxPackage/Tests/CtrlxServerFeatureTests/WindowReorderTests.swift)和 [Viewer 状态测试](../CtrlxPackage/Tests/CtrlxCommonTests/ViewerWorkspaceInputTests.swift)覆盖顺序、能力降级和过期定位。
- [资源与便签测试](../CtrlxPackage/Tests/CtrlxServerFeatureTests/IndependentResourceTests.swift)覆盖首次回读仍返回旧位置、原窗口关闭和 tmux server 更换。只有同一 server 上的原窗口和 pane 出现在新 Room 时，才按移动保留原 Room 的便签。
- [实时输出测试](../CtrlxPackage/Tests/CtrlxServerFeatureTests/WorkspaceStreamLifetimeTests.swift)在隔离 tmux 中验证已有 Viewer 和后加入的 Viewer 都能收到移动后的输出，原 Viewer 也能通过有序快照补回切换期间的内容。移走最后一个 Tab 和重命名 Room 分开验证。
- [Browser 测试](../CtrlxPackage/Tests/CtrlxServerFeatureTests/PaneBrowserOpeningTests.swift)和 [Simulator 测试](../CtrlxPackage/Tests/CtrlxServerFeatureTests/SimulatorPaneViewingTests.swift)使用模拟服务验证临时授权回收和独立资源保留。[恢复测试](../CtrlxPackage/Tests/CtrlxServerFeatureTests/WorkspaceRecoveryControllerTests.swift)验证移动等待进行中的快照写入。若下一次 tmux 读取失败，Host 把已核验的目标位置写进原快照，模拟重启后只恢复到新位置。写入也失败时，Host 明确提示 Tab 已移动但未保存恢复位置。

下表仍是实际 Agent 和多设备联调的验收标准。

## 6. 首版验收标准

| 场景 | 通过条件 |
| --- | --- |
| Mac 拖拽与菜单 | 拖到同一 Host 的目标行与从菜单选择目标的结果一致。检查列表滚动、空白处新建和取消、禁止放置、Tab 排序和拖出独立窗口 |
| 运行中移入已有 Room | 对 Codex、Claude Code、Antigravity 分别验证。进程和原生会话不变，输出连续，可继续输入，原工作目录和分支不变 |
| 等待回答或正在执行 Workflow | 移动前收到的通知能定位到新位置，原问题可回答一次，过期回答被拒绝，Workflow 不重跑、不丢步骤 |
| Mac Host、Mac Viewer、iOS Viewer | 分别从三端发起，发起端跟随，其余端不被强制跳转。Chat 草稿、终端输入和分栏焦点不串到其他 Tab |
| 关联与独立资源共存 | 关联资源随行，独立资源仍可用。移出 Agent 不能继续使用原 Room 的临时授权 |
| 新建目标或移走最后一个 Tab | 无额外空终端、重复 Room 或误删资源。仅有资源的 Room 继续使用原 UUID |
| 竞争与中断 | 两端同时移动、目标同名重建、回执丢失时，最终只有一个原 Agent，且不会误移其他窗口 |
| 重连与恢复 | 分别覆盖 Viewer 重连、Host App 重启和从快照恢复。目标仅出现一次，原 Room 不重新生成已移走的 Tab |
| 不支持的组合 | 旧 Host、跨 Host、专属 Room、链接窗口及多 pane Tab 均不能误触发移动 |

后续可根据实际使用频率评估批量移动，以及多 pane Tab 的「移动整个 Tab」和「仅移出当前 Agent」两种操作。
