# 跨 Agent 上下文交接实施计划（合并进 Fork 面板）

状态：阶段 1～3 代码实现、单元测试与 Mac/iOS 编译验证均已完成，仅余隔离签名 App + 私有 tmux 实机端到端验收（2026-12-07；代码基线 `4ea35299`；工作树 `.worktrees/agent-handoff`）。阶段检查见本目录 `STAGE1_TODO.md`～`STAGE3_TODO.md`，问题与风险见 [ISSUES.md](ISSUES.md)。参考基线：`pingdotgg/t3code` commit `8b306d5d`。

目标：在现有 **Fork** 面板中无缝支持跨类型 Agent 交接，使同一任务可以在 **Codex、Claude Code、Antigravity (`agy`)** 之间 3×3 自由切换（保留源会话活体，新建标签页 / Worktree / 目标目录），由控制面导出经验证的原生历史、确定性按预算裁剪、投递首轮交接消息，并支持通过受鉴权的 `ctrlx context read` 按需补读被省略历史。

---

## 当前增补（2026-12-10）

- [x] 按目标原生模型窗口和最新上下文占用动态核算预算；未知数据明确采用保守估算。
- [x] 统一 Fork 面板增加交接链中的旧会话选择，保留原标签和配置，只投递增量。
- [x] 写入队列内再次校验历史／预算，并重新检查原生输入就绪状态；不确定写入不自动重发。
- [x] 146 项定向回归通过；Mac 原生面板的旧版本／旧会话入口辅助功能检查通过，Mac 与 iOS 设备目标编译通过。
- [ ] 系统下拉菜单完整点击链、真实 Agent 交接及 iOS 真机跨端验收仍待补齐；单元夹具未能可靠驱动系统菜单，未将其计为通过。
- [x] P1-13：仅允许新建 Claude 首次交接缺少历史文件；旧会话和不可验证历史继续拒绝。
- [x] P2-14：Codex 原生上下文计量独立于便携历史过滤，包含 MCP／自定义工具结果；回退和压缩重建估算。
- [x] 本轮 Repair：104 项定向回归与补充历史边界用例通过，Mac／iOS 设备编译及格式、边界检查通过；未做真实 Agent／真机完整端到端验收。
- 范围：复用仍保留且身份可核验的旧标签；关闭旧标签后自动重建／恢复原生进程、同 pane 替换不在本次实现内。旧会话历史回退或压缩导致边界不可证明时，明确阻止增量续接。
- 当前实现契约见 `docs/services-reference.md` 的 Cross-Agent context handoff and incremental continuation。

## 1. 核心决策与范围

### 1.1 Phase 1 范围（本次交付）

- **UI 入口合并进现有 Fork 面板**（[AgentForkPanel.swift](../../../CtrlxPackage/Sources/CtrlxCommon/Views/AgentForkPanel.swift)）：不新增顶层独立菜单项。面板增加 `Target Agent` 选择器，Mac Host、Mac Viewer 与 iOS 共用同一交互与协议。
- **承载方式仅做新开目标（不关闭源 Agent）**：支持当前目录、其他目录与新建 Git Worktree，复用 [AgentForkService.swift](../../../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentForkService.swift) 的校验与 Worktree 安全确认。**原地替换当前标签页留到 Phase 2**；2026-12-10 增补支持切回仍保留的旧标签／会话并仅补 Delta。
- **Phase 1 覆盖三方 3×3 互通**：`codex`、`claude-code`、`antigravity`（`agy 1.5.x`）。
  - `codex → codex`、`claude-code → claude-code`：保持现有原生 CLI Fork（`codex fork` / `claude --resume --fork-session`），不自动发 prompt。
  - 任意异构方向（如 `codex ↔ claude-code`、`codex ↔ antigravity`、`claude-code ↔ antigravity`）：走便携式上下文交接（Portable Context Handoff）。
  - `antigravity → antigravity`：因 `agy 1.5.x` 无自动化原生 CLI Fork，走同一便携式上下文交接并在面板明确标注为“Context Handoff（非原生 `/fork`）”。
  - Quick Fork 快捷键保持仅限支持原生 Fork 的同类型 Agent，不跨类型切换、不自动发消息。
- **不新增平行聊天数据库、不调 LLM 摘要**：历史事实来自源 Agent 经验证的原生会话文件 + Host 私有交接快照链；采用 T3 Code 风格的确定性优先级裁剪与预算控制。

### 1.2 从 T3 Code 借鉴与针对 CtrlX 的适配

| 机制 | T3 Code (`8b306d5d`) | CtrlX 方案 |
| :--- | :--- | :--- |
| 历史事实源 | 控制面 SQLite `projection_turn_items` | 源插件按需流式导出经验证的原生会话文件 + 已保存的父交接快照链 |
| 历史裁剪 | 确定性优先级装填、不截断用户新消息、命令输出尾 2,000 字 | 纯函数 `AgentHandoffBuilder`（64,000 UTF-8 字节硬顶并与目标 `maximumInputBytes` 取小值） |
| 注入方式 | Codex 走 App Server `thread/inject_items`；其余内联前置 | 统一复用 `workflowComposer` 就绪检测 + `AgentInputWriter` + `AgentMessageService`（首轮可靠投递 + 原生回执），启动弹窗超时时降级为“待发送 Banner”；预留原生注入协议位 |
| 被省略历史补读 | per-thread MCP `t3_thread_read` | 新增 `ctrlx context read --handoff <id>`，走 `$CTRLX_SOCKET` Local API + `PluginIngressPeer` 内核进程树鉴权 |
| 多跳去重 | `alreadyDeliveredItemIds` | 仅当某条用户输入同时匹配已保存交接正文 SHA-256 与原生接收回执时，替换为父快照条目并按稳定来源键去重，避免文本套娃 |
| 切回旧 Agent | 恢复原 `ProviderThread` + `delta_since_target_last_seen` | 已支持仍保留的旧标签 + Delta；关闭后的进程恢复留待后续 |

---

## 2. 模块边界与新增组件

严格遵循仓库包边界（实现放 `CtrlxPackage`，不恢复共享 Agent 枚举，无 ViewModel）：

| 模块 | 新增 / 修改内容 |
| :--- | :--- |
| `CtrlxPluginProtocol` | `AgentContextHandoff.swift`（`AgentHandoffItem`、`AgentHandoffFileEvidence`、`AgentHandoffExport`、`AgentContextExporting`、`AgentHandoffExportError`）、`AgentHandoffJSONLReader.swift`（安全流式读取 + 文件稳定性校验 + SHA-256 + 残缺尾行拒绝）、`AgentHandoffBuilder.swift`（多跳链合并、尾截断、控制字符清理与 `/command` 内联反引号转义、优先级预算装填与渲染） |
| `CtrlxCommon` | `AgentForkHistoryClient` 增加返回唯一文件路径的 `locate(...)`；Stage 3 升级 `AgentForkPanel` 与 `AgentForkConfiguration` |
| `ClaudeCodePluginCore` | `ClaudeContextExporter.swift` + `ClaudeCodePluginCore: AgentContextExporting`（有效 `parentUuid` 链、排除 sidechain/meta/thinking/图片、识别 `compact_boundary`/`isCompactSummary`、配对 `Bash`/`Edit`/`Write`/`ExitPlanMode`） |
| `CodexPluginCore` | `CodexContextExporter.swift` + `CodexPluginCore: AgentContextExporting`（校验 `session_meta.id`、解析 `response_item` user/assistant、配对 `shell`/`exec_command` 与 `apply_patch`、支持 `context_compacted`、排除 developer 指令与加密 reasoning） |
| `AntigravityPluginCore` | `AntigravityContextExporter.swift` + `AntigravityPluginCore: AgentContextExporting`（校验 `conversations/<id>.db` + `conversation_summaries.db` 空闲态 + `brain/<id>/.system_generated/logs/transcript.jsonl`、提取 `USER_EXPLICIT`/`PLANNER_RESPONSE`/`tool_calls`、排除 `USER_IMPLICIT` 子代理与 `SYSTEM_SDK`） |
| `CtrlxNetworking` | Stage 2：`PeerHello`/`SessionState` 增加 `supportsAgentHandoff` 能力门控；扩展 `AgentForkPreparation`（`handoffTargets`、`handoffSummary`）与 `ForkAgentSession`（`targetPluginID`、`continuationPrompt`、`pinnedItemIDs`）及 `RetryAgentHandoffDelivery` |
| `CtrlxServerFeature` | Stage 2：`AgentHandoffStore`（私有目录 `0o700`、持久快照与操作 journal）、`AgentHandoffService`（幂等编排、目标启动就绪等待、对接 `AgentMessageService`/`AgentInputWriter`、弹窗超时降级 `awaitingDelivery`）、Local API `handoff.read` 处理器（内核进程树鉴权） |
| `CtrlxCLI` | Stage 2：`ctrlx context read --handoff <id> [--item <id>] [--after <seq>] [--offset <n>] [--max-chars <n>] --json` |
| `CtrlxFeature` / `CtrlxServerFeature/Views` | Stage 3：Mac Host / Mac Viewer / iOS 统一 Fork 面板接线、Antigravity 源解锁、待投递 Banner（一键注入 / 复制） |

---

## 3. 关键架构与安全守卫

1. **身份与空闲证明**：交接前必须复用 `captureAgentCommandIdentity` 验证持久 pane、进程实例、原生会话 ID 与工作目录；Codex 核验 open rollout writer，Antigravity 核验 `conversation_summaries.db` 为 `CASCADE_RUN_STATUS_IDLE` 且 `not_fully_idle == 0`。源 Agent 忙、有未处理 Question/Approval 或活跃 Workflow 占用时拒绝交接。
2. **文件安全与隔离**：原生日志采用流式有界读取（单行上限 4 MiB，跳过超长行并计入 `omittedAtSource`），读前后比对 `(device, inode, size, mtime)` 防并发撕裂，非空文件缺少末尾 `\n` 直接 fail closed。交接快照仅保存在 App 私有目录（`0o700`），绝不写入用户项目目录或 `.git`。
3. **不越权继承**：目标 Agent 使用自己的启动配置与 Provider 选项，绝不复制源 Agent 的凭据、环境变量、Yolo Mode 或 Browser/Simulator 控制租约。
4. **提交唯一性与防误触发**：首轮消息经 `AgentInputWriter` + `AgentMessageService` 投递；历史正文中的独立 `/command` 用反引号内联包裹（`` `/cmd` ``，避开被 `AgentInputWriter` 拒绝的 Unicode `Cf` 格式符），ANSI 与非法控制字符剥离；写入结果不确定（`uncertain`）时绝不自动重发。
5. **版本兼容**：`supportsAgentHandoff` 门控所有新字段与入口，旧 Host/旧 Viewer 保持原 Fork 语义不变。

---

## 4. 分阶段实施路线

- **Stage 1（本阶段）**：[STAGE1_TODO.md](STAGE1_TODO.md) — `CtrlxPluginProtocol` 交接契约、安全流式 JSONL 读取器、`AgentHandoffBuilder` 确定性裁剪与防套娃引擎，以及 Codex / Claude Code / Antigravity 三端原生导出器与全面单元测试。
- **Stage 2**：[STAGE2_TODO.md](STAGE2_TODO.md) — `CtrlxNetworking` 扩展、Host `AgentHandoffStore` & `AgentHandoffService`（新 Tab / Worktree 跨 Agent 启动、就绪投递与弹窗降级状态机）、`ctrlx context read` CLI / Local API 及鉴权单测。
- **Stage 3**：[STAGE3_TODO.md](STAGE3_TODO.md) — Mac Host / Mac Viewer / iOS 统一 `AgentForkPanel` 升级、待投递 Banner、版本兼容测试及隔离签名环境端到端验收。
- **Phase 2（后续版本）**：原地替换同 Pane 交接、同 `AgentID` 交接链（`AgentHandoffChain`）、关闭旧标签后通过 `AgentSessionResuming` 重建原会话（活体旧标签的 Delta 续接已实现）、扩展 Pi / OpenCode / Sidecar 导出能力。
