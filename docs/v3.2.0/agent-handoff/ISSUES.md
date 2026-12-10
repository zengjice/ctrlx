# 跨 Agent 交接已知边界与待跟踪事项

记录日期：2026-12-07。

1. **Antigravity (`agy`) 原生 SQLite 与 JSONL 同步边界**：`agy` 1.5.x 在 Stop hook 尚未完全收敛前可能尚未刷新最终 JSONL 行或仍标记 `CASCADE_RUN_STATUS_RUNNING`。Stage 1 导出器通过只读查询 `conversation_summaries.db`（`PRAGMA query_only=ON`）核验 `CASCADE_RUN_STATUS_IDLE` 且 `not_fully_idle == 0`，并在非空 JSONL 缺少尾换行时拒绝导出。
2. **Antigravity `truncated_fields` 大字段**：`transcript.jsonl` 遇到超大字段时会写入 `truncated_fields` 并将完整内容写入同目录 `transcript_full.jsonl`。Stage 1 默认从 `transcript.jsonl` 读取（单行上限 4 MiB），对于包含 `truncated_fields` 的用户/最终回复行，可按需从 `transcript_full.jsonl` 同行号补齐，或标注已截断并交给冷回查。
3. **受限沙箱内的 `ctrlx context read`**：严格沙箱模式下目标 Agent 访问 `$CTRLX_SOCKET` 可能触发常规审批或被拒；CtrlX 绝不将交接文件写入项目目录绕过沙箱，首轮 64 KiB 预算内的高优先级上下文保证在无冷回查时依然自洽可用。
4. **旧会话增量续接（2026-12-10 增补）**：已接入交接链中仍保留的原标签／原生会话，按已接收稳定条目和当前有效历史排除重复内容。关闭旧标签后的进程恢复、同 Pane 替换仍留待后续；回退／压缩使原边界无法核验时明确阻止续接。
5. **模型窗口数据缺口**：Codex 使用原生有效窗口及最新占用；Claude 使用当前分支的最新请求用量及当前进程显式窗口配置。AGY／未提供原生窗口的数据采用已标记的 128k 窗口及文本字节保守估算，不能视为模型窗口的精确测量。

6. **本轮验收边界（2026-12-10）**：146 项定向回归及 Mac／iOS 设备 SDK 编译通过，Mac 面板入口已通过辅助功能检查。系统下拉菜单完整点击、真实 Agent 交接及 iOS 真机跨端验收尚未计为通过；保留到隔离运行环境补齐。

7. **P1-13／P2-14（2026-12-10 Repair）**：新建 Claude 首次交接仅为已确认不存在的历史提供空上下文；旧会话、权限／歧义／损坏／越界路径仍报错。Codex 预算改按有效原生响应记录计量，不再遗漏未导出的 MCP／自定义工具内容；原生采样到达后替换估算，回退／压缩后重算并保留已知窗口。
