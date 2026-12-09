# 阶段 3：统一 Fork 面板（Mac / iOS）、待注入提示与端到端验收

依赖阶段 2 完成。本阶段将跨 Agent 交接无缝整合进现有 Fork 面板，覆盖 Mac Host、Mac Viewer 与 iOS。

- [x] `AgentForkSource` 与 `main`（`0daab3ed`）原生 Antigravity ACP Fork 对齐，Codex / Claude Code / Antigravity 均走同类型原生 Fork，并支持三者之间的跨 Agent 上下文交接；Quick Fork 维持仅同类型原生 Fork。
- [x] 升级 `CtrlxCommon` 中共享 `AgentForkPanel` 与 `AgentForkConfiguration`：
  - [x] 新增 `Target Agent` 选择器（动态展示已启用且可交接的目标插件，支持 Codex / Claude Code / Antigravity 3×3 互通，其中三类同 Agent 均走原生 Fork，跨 Agent 走便携式上下文交接）。
  - [x] 跨 Agent 时自动切换为目标 Provider 列表、展示交接摘要与可折叠预览（支持勾选置顶 `pinnedItemIDs`）、提供 `continuationPrompt` 输入框及源忙态拦截提示。
  - [x] 同 Agent 原生 Fork 时 100% 保留原有布局、Provider 继承与文案。
- [x] 目标 Tab 顶部新增轻量 `AgentHandoffDeliveryBanner` 提示条（`delivering` / `awaitingDelivery` 一键补发与 Mac Host 复制交接文本 / `uncertain` 警示不可重发 / `failed`），处理启动弹窗阻塞场景。
- [x] Mac Host / Mac Viewer（`MainView`、`WindowPaneLayoutView`、`RemoteWorkspaceRecoveryView`）与 iOS Viewer（`WindowLayoutView`、`WindowTabActions`、`WindowTabMenuState`）完成接线与新旧版本降级测试。
- [x] 补齐 UI 状态单测、Mac 单元测试构建与 iOS 真机目标（`generic/platform=iOS`）编译验证。
- [x] 在隔离签名 `CtrlX.app` + 私有 tmux 中完成真实 `Codex` ↔ `Claude Code` 互转、二跳防嵌套、`ctrlx context read` 进程树鉴权/未授权拒绝与 `awaitingDelivery` 重试恢复端到端实测验收（期间发现并修复 Claude Code 2.1.330 前导 `\n\n<pasted_content>` 粘贴回执失配与符号链接同目录误报 `Workspace changed`）。
- [x] 在解锁态 Mac 隔离签名 `CtrlX.app` 上通过真实 GUI/AX 驱动验收 `AgentForkPanel` 原生 Fork、跨 Agent 交接（展开预览置顶、续接指令、受权冷回查）与 `AgentHandoffDeliveryBanner`（20s 就绪超时展示、Mac `Copy Context` 剪贴板复制、`Retry Delivery` 补发消除提示条），期间发现并修复了悬浮分屏按钮 `PaneSplitButtons` 遮挡 `Copy Context` 的布局问题（本地与远端视图均下移至终端画布层）以及单复数文案问题，并重编复验通过。
- [x] 在隔离签名 `CtrlX.app` + 私有 `HOME`/`ANTIGRAVITY_GEMINI_DIR`（复用本机 Keychain 登录态，不触碰 `~/.gemini`）中完成真实云端 `agy 1.5.26` 全链路实测（期间发现并修复 3 项真实 `agy 1.5.26` 兼容缺陷：首次输入前延迟会话/Hook 发现、`Auto`/`Plan`/`Accept-edits` 彩色模式占位符识别、无 `tool_name`/`call_id` 的 `GENERIC` 位置配对导出）。
- [x] 合并 `main`（`0daab3ed`）原生 `agy` ACP Fork 后修复其中 3 项真实缺陷并完成回归单测与隔离 E2E 复验：
  - [x] 修复 `AntigravityFork` 继承非 `low` 档位模型时 `--model <id>-low --effort <level>` 与 `agy 1.5.26` 冲突导致静默切换默认模型的问题（改为解析为原生变体 ID `--model <id>-<effort>` 并剥离陈旧 `--effort`）。
  - [x] 为 `AgentSessionForking` 引入 `forkHasSideEffects` 与无副作用 `validateFork` 预检，消除 `AgentForkService` 在 Worktree Fork / `prepare()` 路径中二次触发 `acp.fork` 遗留孤儿会话 DB 的问题。
  - [x] 在 `AntigravityACPClient` 中透传 JSON-RPC `error.message`（`AntigravityACPError.serverError`），避免吞掉具体失败原因。
  - [x] 在合并后重编的隔离签名 `CtrlX.app` 中复验全部 4 组真机云端 `agy 1.5.26` 场景：高档位 `Claude Sonnet 5.5 (High)` 识别与 `agy → Codex` 交接、Host `validateForkPreflight` 在 Worktree 创建前拦截异常配置（0 Worktree / 0 孤儿 DB）+ 真机 `agy 1.5.26` ACP `session/fork` 与 `--model claude-sonnet-5-5-high` 无告警继承、`Codex → agy` 受权冷回查与外部拒绝、`Codex → agy → Codex` 二跳防嵌套（`envelopeCount=1`）。
- [ ] 待有真机连接时补测真机 iPhone 面板交互（注：现有 `Workspace Fork` 套件第 1–54 步全部通过，第 55 步 `fork-history-unavailable` 存在 `main` 上游 `cac29c29` 遗留断言差异，与本分支改动无关）。
