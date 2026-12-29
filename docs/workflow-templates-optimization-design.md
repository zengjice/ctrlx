# CtrlX Workflow 场景模板优化方案

**工程设计与实现方案 · 2026-12-21 · Wire v13 / Ledger v16 合批实施**

本文档记录对首版[场景模板设计](workflow-scenario-templates-design.md)的根因剖析与合批优化设计。优化覆盖模板拓扑与 Prompt 语义、运行时契约、人工审批前置校验、模板元数据、Mac/iOS 共用界面及 Orbie CLI 编排接口，保持两条底层原则不变：

1. **模板展开为普通可编辑 DAG，调度器不按场景名称分派逻辑。**
2. **所有变更仅作用于之后应用模板的新配置；已有配置与运行中快照保持原样。**

---

## 1. 六大根因总览

| 编号 | 根因 | 现象与影响 |
| --- | --- | --- |
| R1 | 同角色步骤默认 `includesResult: true` + 大面积开启 `.explicit` 但底层静默 | 12 条同角色边产生自回声上下文膨胀；Agent 在 `.explicit` 步骤问用户问题或漏调 `complete-step` 时，`run.status` 仍为 `.running`、通知被抑制、巡检跳过、Orbie 无感知，造成无声死等；前置基线步骤结果也未直达 `Review` |
| R2 | 场景差异化仅停留在表层文本，关键门禁与异常退出缺失 | 5 个开发模板共用同一段通用 `Review` 提示；`InitialTask` 缺首轮作用域导致 Reviewer 看不到用户截图却在每轮循环重复贴文本；`Feature` 的 `Review design` 无法等待取舍决策；首步无 `allowsFinish`；`Commit` diff 变化时无法阻断假完成；单角色 `Code Review` 拆两步空转 |
| R3 | `Release --publish` 线性无回环 + 审批清单后置零容错校验 | Verifier 发现阻塞无法退回 `Prepare candidate` 修复；JSON 清单仅在人类点批准后才严格解码，LLM 包裹 ```` ```json ```` 即失败且无法恢复只能整单作废；Verifier 未收到 Publisher 工作目录；不检 tracked 脏工作区；非本地文件发布缺开关 |
| R4 | 模板展开即丢失身份/版本/提示元数据，新旧模板割裂 | `taskHint` 在 `StartView` 与二次编辑消失；Orbie 无法靠稳定标识复用对应场景配置；旧版 `AgentWorkflowReviewTemplate` 孤立在 `General` 分区且切换模板丢弃已选角色绑定 |
| R5 | “编辑可复用配置”与“按场景立即发起一次任务”心智混杂 | 编辑器引导把一次性任务与截图写死进可复用配置；Workflow Map 不显示角色名且随机按节点 UUID 上色；不合法节点仍展示“添加审批”按钮 |
| R6 | Orbie 模板落盘链冗长、运行结果缺步骤标签与首轮基线 | Orbie 需手工拆 `{"definition":...}` 包装；`templates` 目录未暴露可选开关与步骤结构；`workflows.run` 与 `OrbieWorkflowReport` 只取终轮结果，丢弃首轮复现/基线证据 |

---

## 2. 模板拓扑与 Prompt 语义重构

### 2.1 三条统一建图规则

1. **同角色相邻边默认 `includesResult: false`**：上下游属于同一 `agentInstanceID` 的 Agent 步骤只传递完成顺序，不回传完整答复；跨角色或涉及 `.approval`/`.content` 仍为 `includesResult: true`。
2. **精准收敛 `completion: .explicit`**：仅用于真正需要多轮澄清、方案确认或停步阻断的步骤（各场景首步、`Feature` 的 `Review design`、`Release` 的 `Confirm scope`、开发类 `Commit`）；明确目标的执行型步骤改为 `.replyEnded`。
3. **首轮基线直连 `Review` + 首步允许 `allowsFinish`**：利用调度器已支持的“首轮节点直连 `loopEntry`”规则，Bugfix / Hotfix / Refactor / Performance 的 Step 1 额外连一条 `includesResult: true` 到 `Review`（第 1 轮同时收到基线与修复结果，第 2 轮起只收 `Repair`）。需要支持“回退/无法复现/范围中止直接结单”的首步开启 `allowsFinish: true`。

### 2.2 八个场景的目标拓扑

```mermaid
flowchart LR
    subgraph Dev["Bugfix / Hotfix / Refactor / Performance"]
        D1["1. Baseline / Reproduce (Dev · explicit · finish)"] -.-> D2["2. Fix / Optimize (Dev · auto)"]
        D1 --> D3["3. Review (Reviewer · firstRoundOnly)"]
        D2 --> D3
        D3 --> D4["4. Judge findings (Dev · explicit)"]
        D4 -.-> D5["5. Repair (Dev · auto)"]
        D5 -->|Next round| D3
        D3 -->|exit-loop| D6["6. Delivery / Commit (Dev)"]
    end
```

```mermaid
flowchart LR
    subgraph Rel["Release --publish"]
        R1["1. Confirm scope (RM · explicit · finish)"] -.-> R2["2. Prepare candidate (RM · auto)"]
        R2 --> R3["3. Verify candidate (Verifier · firstRoundOnly)"]
        R3 -->|Blocked · next round| R2
        R3 -->|exit-loop + manifest| R4["4. Approve publication (Approval)"]
        R4 --> R5["5. Publish once (RM · auto)"]
        R5 --> R6["6. Verify publication (Verifier · auto)"]
    end
```

| 场景 | 角色 | 步骤与完成策略 | 循环与退出 |
| --- | --- | --- | --- |
| **Feature** | Developer, Reviewer | `Define acceptance`（explicit, finish）→ `Review design`（Reviewer, explicit, textAndAttachments）→ `Implement and verify`（Dev, auto）→ `Review`（Reviewer, omit）→ `Judge findings`（Dev, explicit）-.-> `Repair`（Dev, auto） | `Review → Repair` 最多 30 轮；`exit-loop` 到 `Delivery`（auto）或 `Commit`（explicit） |
| **Bugfix** | Developer, Reviewer | `Reproduce`（explicit, finish）-.-> `Fix and retest`（auto）；两者同连 `Review`（firstRoundOnly textAndAttachments）→ `Judge` -.-> `Repair` | 最多 20 轮；`exit-loop` 到 `Delivery` / `Commit` |
| **Hotfix** | Developer, Reviewer | `Check affected release`（explicit, finish）-.-> `Prepare minimal patch`（auto）；两者同连 `Review` → `Judge` -.-> `Repair` | 最多 10 轮；`exit-loop` 到 `Delivery` / `Commit` |
| **Refactor** | Developer, Reviewer | `Capture contract`（explicit, finish）-.-> `Refactor and compare`（auto）；两者同连 `Review` → `Judge` -.-> `Repair` | 最多 20 轮；`exit-loop` 到 `Delivery` / `Commit` |
| **Performance** | Developer, Reviewer | `Measure baseline`（explicit, finish）-.-> `Optimize and measure`（auto）；两者同连 `Review` → `Judge` -.-> `Repair` | 最多 20 轮；`exit-loop` 到 `Delivery` / `Commit` |
| **Investigation** | Investigator | `Collect evidence`（explicit, finish）-.-> `Test hypotheses`（auto） | 无循环 |
| **Code Review** | Reviewer | 单步 `Review changes`（auto, textAndAttachments） | 无循环 |
| **Release**（默认） | Release Manager, Verifier | `Confirm scope`（explicit, finish）-.-> `Prepare candidate`（auto）；两者同连 `Verify candidate`（Verifier, auto, textAndAttachments） | 无循环 |
| **Release**（`--publish`） | Release Manager, Verifier | `Confirm scope`（explicit, finish）-.-> `[Prepare candidate → Verify candidate]`（最多 10 轮）==▶ `Approve publication`（默认 `requiresArtifacts: true`，可通过 `--no-artifacts` 或编辑器关闭）→ `Publish once` → `Verify publication` | `Verify candidate` 阻塞时回流 `Prepare candidate`；通过时 `exit-loop` 进入审批 |

### 2.3 场景化 `Review` 门禁与通用争议裁决闭环（Template v7，保持 ≤80 词预算）

`Review → Judge findings (explicit) → Repair` 是一套不依赖外部 Skill、且与具体领域解耦的通用评审闭环（当前用于 5 个开发类场景，后续设计评审、技术调研、内容审稿与数据分析等非研发场景可直接复用同一闭环并替换 `reviewFocus`）：

- **聚焦本工作流与可触发边界/旁路排查**：`Review` 与 `Code Review` 限定审查本工作流改动，阻塞前先核实上下文，核对可触发的边界/并发/状态切换/失败缺陷及共享逻辑同级/旁路路径（跳过不可达假想边界），按编号报 P1–P3 实质问题，无 P1/P2 阻塞即 `exit-loop`；复审保留原编号，**不对作者/Developer 已 `Reject` 的项在无新证据时重复阻塞**，并遵循用户裁决。
- **场景级工程约束强化（Template v6）**：
  - **Performance**（`Optimize and measure`）：优先追求算法、消除冗余 I/O 与重复计算等数量级收益，再做微调；受底层物理/协议上限约束时以实测数据说明瓶颈。
  - **Refactor**（`Refactor and compare`）：减法优先——先删死代码、合并重复路径、去除多余抽象，不以牺牲可读性或错误处理换行数，保持同输入与旧数据行为等价。
  - **Feature**（`Define acceptance` / `Review design`）：先质疑局部实现惯性，核查是否存在更简单、从根因消除问题的范围内替代方案（禁止借机扩大需求范围），再审查交互、兼容性、失败处理与可测性。
- **问题与方案分离 + 最小验证剪枝 + 争议交由用户裁决**：`Judge findings` 保持独立 `.explicit` 只读门禁，将问题成立与建议方案分开评估，为 `Accept` 项明确本轮最小验证范围（仅涉改 target/用例及可复用的前轮证据）与共享变更的保留路径；若同一编号连续 2 轮维持 `Reject` 或 `Needs context`（或涉及工作区外产品决策），**不调用 `complete-step`**，停步触发 `"Waiting for reply"` 提醒交由用户裁决，裁决后再完成交接。
- **根因最小修订与增量验证（Template v7）**：`Repair` 按最小根因修订并收口同族路径，仅运行本轮触及目标/路径的定向检查加一条共享逻辑保留路径，未改动测试套件、平台构建与只读边界脚本直接沿用前轮证据；按编号回传修改结果、检查与沿用证据，以及本轮所有 `Reject` / `Needs context` / 用户裁决的简明理由。`Commit` 节点确认 diff 未变后，在提交前执行一次不改文件的只读卫生/边界检查，全部通过才本地提交并完成步骤；任一检查失败则保留现场、拒绝提交、不调用 `complete-step` 并停步汇报。

每个开发场景的 `Review` 节点还携带各自的一句话验收聚焦点：

- **Feature**：核对约定验收标准、测试证据与失败路径。
- **Bugfix**：核对根因、原失败用例前后结果及一条正常路径。
- **Hotfix**：核对最小影响面、无未发布功能混入、定向测试及回退可行性。
- **Refactor**：核对同输入与旧数据行为等价、错误兼容及结构简化。
- **Performance**：核对同条件前后基线、样本量、失败分母及质量/资源代价。

---

## 3. 运行时契约补齐

### 3.1 `.explicit` 停步可感知状态与通知

- **定义**：`AgentWorkflowRun.awaitingStepCompletionCalls` 识别当前轮次中 `status == .running && stepTurn?.stopped == true && stepTurn?.completionRequested == false && hasAskedQuestion != true` 的调用。
- **行为**：不暂停 Run（保持在终端直接对话继续的自然体验），但：
  1. `AgentWorkflowStore.commit` 在首次进入停步等待时生成一条 `.attention` 通知（标题 `Waiting for reply · <name>`，正文为 Agent 刚停止的回复摘要），并在保留通知过滤中兼容 `!run.awaitingStepCompletionCalls.isEmpty`；用户回复或步骤完成后自动清理。
  2. `AgentWorkflowRunSummary.awaitingStepCompletion`、`AgentWorkflowPaneStatus.awaitingStepCompletion`（标题 `Waiting for reply`、`needsAttention = true`）、`WorkflowToolbarBadge`（展示 `.attention` 徽标）及 `OrbieWorkflowReport`（`attention = true` 并说明等待回复的步骤）同步暴露该状态。
  3. `AgentWorkflowRunView` 展示等待横幅，支持直接 **Open Agent tab** 或 **Remind to complete step**（经 Host `remindStep` 操作发送 `AgentWorkflowPrompt.continuation`，无需先 Pause 再 Continue）。

### 3.2 `InitialTask` 首轮作用域

- `AgentWorkflowNode` 新增可选字段 `initialTaskScope: InitialTaskScope?`（`.everyRound` / `.firstRoundOnly`，`nil` 保持 `.everyRound` 兼容旧配置）。
- `AgentWorkflowDefinition.initialTask(for:round:)` 在 `round > 1 && node.initialTaskScope == .firstRoundOnly` 时返回 `.omit`。
- `AgentWorkflowPrompt.compose(..., round:)` 与 `preview(..., round:)` 统一按该策略组装初始任务与附件。
- Bugfix / Hotfix / Refactor / Performance 的 `Review` 与 `Release --publish` 的 `Verify candidate` 使用 `.textAndAttachments` + `.firstRoundOnly`：首轮收到完整文字与截图，第 2 轮起不再重复粘贴。

### 3.3 `Release --publish` 清单前置校验、容错解析与结构化审批

1. **共享容错解析**：`AgentWorkflowCandidate` 下沉至 `CtrlxNetworking`，提供 `parse(from:)` 与 `validateStructure()`。允许原始 JSON 或整段唯一的 ```` ```json ... ``` ```` 代码围栏，拒绝夹杂多余文本或多对象。
2. **前置校验可恢复**：在 `AgentWorkflowRunner.succeeded` 提交 `.succeeded` 之前，若该节点即将流向 `requiresArtifacts == true` 的审批节点（直连或已发起 `loopExitRequest`），先执行 `AgentWorkflowCandidate.parse` 与 `candidate.verify(in: publisherDirectory)`；失败则转为 `runner.failed`，暂停运行并保留现场，用户点击 Continue 时清除 `loopExitRequest` 重跑 `Verify candidate`，无需整单作废。
3. **显式注入 Publisher 目录**：`AgentWorkflowExecution.prepareInvocation` 为流向 `requiresArtifacts == true` 审批节点的上游 Agent 步骤注入一行 `Publisher working directory: <path>`，避免跨 worktree 路径偏差。
4. **已跟踪文件脏工作区检查**：`AgentWorkflowCandidate.verify(in:)` 增加 `git -C <root> status --porcelain --untracked-files=no` 检查，拒绝已跟踪文件的未提交改动，同时允许 `dist/` 等未跟踪打包产物存在。
5. **非本地文件发布选项**：`AgentWorkflowScenario.definition(hostID:commit:publish:requiresArtifacts:)`、CLI `--no-artifacts`、`orbie.workflows.template` 参数 `requiresArtifacts`、预览页与编辑器 `.approval` 节点开关均支持关闭本地文件校验，同时保留强制人工审批门与单次发布语义。
6. **结构化审批视图**：`AgentWorkflowApprovalView` 自动解析上游清单并分组展示 Target、Commit、Artifacts（路径与 SHA-256）、Evidence、Risk、Rollback，原始提案折叠保留以供核对。

### 3.4 `Commit` 差异变动与最终检查阻断

- `commit == true` 时，`Commit` 节点设为 `.explicit`。仅当确认 diff 与已评审版本一致、且最终不改文件的只读卫生/边界检查全部通过并完成本地提交后，才调用 `complete-step`；若 diff 发生变化或任一最终只读检查失败，Agent 均须保留现场、拒绝提交并直接停止汇报，触发 3.1 的停步等待提醒，不再误标为 `Completed`。

---

## 4. 模板元数据、共享界面与 Orbie 编排

### 4.1 模板元数据与入口统一

- `AgentWorkflowDefinition` 新增可选 `template: AgentWorkflowTemplateSource?`（`scenarioID`, `version`, `taskHint`）；`AgentWorkflowDefinitionSummary` 透传 `scenarioID`。
- 场景模板默认写入 `tags = [scenario.id]`（可编辑）。
- 旧版 `AgentWorkflowReviewTemplate` 作为 `General` 分组并入 `AgentWorkflowScenarios` 浏览器，并复用 `AgentWorkflowEditor.apply(...)`；切换模板时按角色名保留已绑定的 `agentTargets`。

### 4.2 编辑器、启动页与 Workflow Map

- **防配置污染**：应用模板后默认展开 `Roles` 而折叠 `Saved initial task`；`AgentWorkflowStartView` 展示 `definition.template?.taskHint`，并在存在保存的默认任务时提供一键清空；模板预览页检测同 `scenarioID` 已保存配置，提供直接启动已有配置的快捷入口。
- **角色可视化**：`AgentWorkflowDiagram` 卡片展示角色名而非通用 `"Agent"`，并按角色序号固定配色；预览页与启动页步骤标题标出角色名与完成方式。
- **审批按钮前置门控**：仅对满足审批约束的步骤启用 `Require human approval before this step`，否则置灰并给出简短原因。

### 4.3 Orbie 模板与跨轮证据接口

- `orbie.workflows.templates` 补全 `version`、`options`（支持的可选开关）、`steps`（`name`/`role`/`completion`）与 `loopMaxRounds`。
- `orbie.workflows.template` 新增可选布尔参数 `requiresArtifacts`（仅 `release` + `publish: true` 允许为 `false`）；CLI `ctrlx orbie workflows template` 新增 `--no-artifacts` 与 `--output <path>`（直接解包并原子写出 `definition` JSON）。
- `orbie.workflows.list` 透传 `scenarioID`。
- `orbie.workflows.run` 同时返回**第 1 轮非循环前置步骤**与**终轮步骤**的已核验结果，并附带 `nodeID`、`nodeName`、`roleName`、`round`。
- `OrbieWorkflowReport` 为每段结果加 `[StepName]` 标题，优先保留最终交付步骤全文，并将 `awaitingStepCompletion` 纳入 `attention`。

---

## 5. 协议版本与迁移

- `AgentWorkflowWire.version`: `12 → 13`（新增 `initialTaskScope`、`template`、`awaitingStepCompletion`、`.remindStep` 操作及 `AgentWorkflowDefinitionSummary.scenarioID`）。
- `AgentWorkflowArchive.currentSchemaVersion`: `15 → 16`（首次加载 v15 账本时自动创建 `ledger.json.schema-15.backup`，所有新增持久化字段均为 Optional）。
- `Orbie` 协议接口保持完全向后兼容：所有新增请求参数均为可选，新增响应字段均为增量。

---

## 6. 验收清单

1. **拓扑与提示**：8 模板全部无同角色 `includesResult: true` 边；开发类首轮 `Review` 携带前置基线与修复输出；`Release --publish` 支持 Verifier 阻塞回流修复；默认步骤 prompt ≤80 词；场景化 `Review` 门禁互不相同；`Judge findings` 使用 `.explicit` 支持连续 2 轮 `Reject`/`Needs context` 争议停步交由用户裁决。
2. **停步提醒**：`.explicit` 停步触发通知、Pane 状态与 Orbie `attention`，回复或 `complete-step` 后自动清除；`remindStep` 可直接催办当前停步步骤。
3. **首轮作用域**：`firstRoundOnly` 在 Round 1 传文字与图片，Round 2+ 省略；旧配置维持原行为。
4. **Release 前置校验与开关**：支持纯 JSON 与单个 ```` ```json ```` 围栏；校验失败将 `Verify candidate` 标为 `.failed` 暂停，Continue 可清除 `loopExitRequest` 重跑；脏 tracked 文件被拒绝，未跟踪打包产物不误报；`--no-artifacts` 保留审批门但跳过本地清单校验。
5. **UI 与 Orbie**：`StartView` 显示 `taskHint`；切换模板保留角色绑定；Workflow Map 显示角色名与角色配色；`workflows template --output` 生成可直接 `validate` 的 JSON；`workflows run` 在多轮运行后同时返回首轮基线与终轮结果。
