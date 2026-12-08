# 阶段 1：核心契约、裁剪引擎与三端原生历史导出

基线：`4ea35299`。本阶段仅在协议层与三个内置插件 Core 中落地纯逻辑与只读导出能力，不修改 Host 运行时、Wire 命令或 UI。

- [x] 在 `CtrlxPluginProtocol` 新增交接核心模型与 `AgentContextExporting` 协议，保持现有 `PluginCore` / Sidecar 线协议不变。
- [x] 实现安全流式 `AgentHandoffJSONLReader`：有界分块读取、单行大小上限、读前后 `stat` 一致性校验、流式 SHA-256、残缺尾行 fail-closed 拒绝。
- [x] 实现纯函数 `AgentHandoffBuilder`：
  - [x] 命令输出尾部 2,000 字符截断、ANSI/控制字符清理、历史正文 `/command` 内联反引号转义（`` `/cmd` ``，兼容 `AgentInputWriter` 控制字符校验）。
  - [x] 确定性优先级装填（最新用户 → 最新助手 → 首条用户 → 最新摘要/计划 → 最新活动 → 倒序对话 → 倒序活动），永不静默截断用户 `continuationPrompt` 与固定条目。
  - [x] 多跳防套娃链合并：仅在摘要与回执同时匹配时替换为父快照，按稳定来源键去重。
  - [x] 生成覆盖头、省略条目 ID 列表（最多 20 条）与 `ctrlx context read` 冷回查指引，严格校验最终 UTF-8 字节数不超过预算。
- [x] 扩展 `AgentForkHistoryClient` 支持返回唯一历史文件路径（保留原有 `root` 行为兼容）。
- [x] 实现 `ClaudeCodePluginCore` 导出器（`ClaudeContextExporter`）：`parentUuid` 有效链、排除 sidechain/meta/thinking/图片、原生 compact 边界、`Bash`/`Edit`/`Write`/`ExitPlanMode` 提取。
- [x] 实现 `CodexPluginCore` 导出器（`CodexContextExporter`）：`session_meta` 校验、`response_item` 文本与图片包装剥离、`shell`/`exec_command`/`apply_patch` 提取、原生 `compacted` 边界、排除 developer 指令与加密 reasoning。
- [x] 实现 `AntigravityPluginCore` 导出器（`AntigravityContextExporter`）：校验 `conversations/<id>.db` 与 `conversation_summaries.db` 空闲态、解析 `transcript.jsonl`（`USER_EXPLICIT`/`PLANNER_RESPONSE`/`tool_calls`）、排除 `USER_IMPLICIT` 与 `SYSTEM_SDK`。
- [x] 为 `AgentHandoffBuilder`、`AgentHandoffJSONLReader` 及三端导出器补充脱敏真实格式 fixtures 单元测试，通过 `./scripts/unit-tests.sh` 与 `swiftformat` 检查。

本阶段核心协议、裁剪引擎与三端只读导出器单测全部通过；尚未接入 Host 编排、CLI 补读或 UI（见 [STAGE2_TODO.md](STAGE2_TODO.md) 与 [STAGE3_TODO.md](STAGE3_TODO.md)）。
