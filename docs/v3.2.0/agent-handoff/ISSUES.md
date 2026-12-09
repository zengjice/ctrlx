# 跨 Agent 交接已知边界与待跟踪事项

记录日期：2026-12-07。

1. **Antigravity (`agy`) 原生 SQLite 与 JSONL 同步边界**：`agy` 1.5.x 在 Stop hook 尚未完全收敛前可能尚未刷新最终 JSONL 行或仍标记 `CASCADE_RUN_STATUS_RUNNING`。Stage 1 导出器通过只读查询 `conversation_summaries.db`（`PRAGMA query_only=ON`）核验 `CASCADE_RUN_STATUS_IDLE` 且 `not_fully_idle == 0`，并在非空 JSONL 缺少尾换行时拒绝导出。
2. **Antigravity `truncated_fields` 大字段**：`transcript.jsonl` 遇到超大字段时会写入 `truncated_fields` 并将完整内容写入同目录 `transcript_full.jsonl`。Stage 1 默认从 `transcript.jsonl` 读取（单行上限 4 MiB），对于包含 `truncated_fields` 的用户/最终回复行，可按需从 `transcript_full.jsonl` 同行号补齐，或标注已截断并交给冷回查。
3. **受限沙箱内的 `ctrlx context read`**：严格沙箱模式下目标 Agent 访问 `$CTRLX_SOCKET` 可能触发常规审批或被拒；CtrlX 绝不将交接文件写入项目目录绕过沙箱，首轮 64 KiB 预算内的高优先级上下文保证在无冷回查时依然自洽可用。
4. **原地替换与增量 Delta**：Phase 1 聚焦新开标签页/Worktree 零破坏交接；原地同 Pane 替换与切回旧会话走 `AgentSessionResuming` + Delta 留待 Phase 2 实施。
