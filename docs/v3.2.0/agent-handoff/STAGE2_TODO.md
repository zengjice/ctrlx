# 阶段 2：Host 交接编排、持久化与 `ctrlx context read` 补读

依赖阶段 1 完成。本阶段打通跨平台 Wire 模型、Host 侧交接状态机与受鉴权冷回查 CLI。

- [x] `CtrlxNetworking`：`SessionState` 新增 `supportsAgentHandoff` 能力门控与 `PaneState.handoff` 状态；扩展 `AgentForkPreparation`、`ForkAgentSession` 并新增 `RetryAgentHandoffDelivery`（向后兼容旧解码）。
- [x] `CtrlxServerFeature`：新增 `AgentHandoffStore`（App 私有目录 `0o700` / 文件 `0o600`，持久化 `AgentContextSnapshot` 与 `AgentHandoffRecord` journal、按 `requestID` 幂等、TTL 清理且保护被链引用的活跃快照）。
- [x] `CtrlxServerFeature`：新增 `AgentHandoffService` 并与 `AgentForkService` 对接：
  - [x] 复用 `captureAgentCommandIdentity` + 空闲/Workflow/Question/Editor/未完成消息门禁校验。
  - [x] 调用源 Core `AgentContextExporting` + `AgentHandoffBuilder` 生成交接包并先落盘。
  - [x] 启动目标 Agent 新 Tab / Worktree / 目录（Codex / Claude Code / Antigravity），等待 `workflowComposer` 就绪并绑定目标进程授权。
  - [x] 经由 `AgentInputWriter` + `AgentMessageService` 投递首轮交接文本并验证原生回执（含 Codex 首次提交建联）。
  - [x] 目标启动卡在 Trust/登录弹窗超时时落盘 `awaitingDelivery`，支持 `RetryAgentHandoffDelivery` 手动补发；`uncertain` 态绝不自动重发。
- [x] `CtrlxServerFeature` + `CtrlxCLI`：实现 Local API `handoff.read` 与 `ctrlx context read --handoff <id> [--item <id>] [--after <seq>] [--offset <n>] [--limit <n>] [--max-chars <n>] --json`，复用 `PluginIngressPeer` 进程树鉴权，拒绝 `--pane`/`--room` 覆盖，硬上限 64 KiB。
- [x] 补充 Wire 编解码兼容、Host 编排、并发/崩溃恢复与 CLI 鉴权单元测试。
