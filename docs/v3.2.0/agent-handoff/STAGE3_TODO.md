# 阶段 3：统一 Fork 面板（Mac / iOS）、待注入提示与端到端验收

依赖阶段 2 完成。本阶段将跨 Agent 交接无缝整合进现有 Fork 面板，覆盖 Mac Host、Mac Viewer 与 iOS。

- [x] `AgentForkSource` 在 Host 支持 `supportsAgentHandoff` 时解锁 `antigravity` 作为 Fork 源，旧 Host 保持原提示；Quick Fork 维持仅同类型原生 Fork。
- [x] 升级 `CtrlxCommon` 中共享 `AgentForkPanel` 与 `AgentForkConfiguration`：
  - [x] 新增 `Target Agent` 选择器（动态展示已启用且可交接的目标插件，支持 Codex / Claude Code / Antigravity 3×3 互通，其中 `agy → agy` 明确标明便携式上下文交接）。
  - [x] 跨 Agent 时自动切换为目标 Provider 列表、展示交接摘要与可折叠预览（支持勾选置顶 `pinnedItemIDs`）、提供 `continuationPrompt` 输入框及源忙态拦截提示。
  - [x] 同 Agent 原生 Fork 时 100% 保留原有布局、Provider 继承与文案。
- [x] 目标 Tab 顶部新增轻量 `AgentHandoffDeliveryBanner` 提示条（`delivering` / `awaitingDelivery` 一键补发与 Mac Host 复制交接文本 / `uncertain` 警示不可重发 / `failed`），处理启动弹窗阻塞场景。
- [x] Mac Host / Mac Viewer（`MainView`、`WindowPaneLayoutView`、`RemoteWorkspaceRecoveryView`）与 iOS Viewer（`WindowLayoutView`、`WindowTabActions`、`WindowTabMenuState`）完成接线与新旧版本降级测试。
- [x] 补齐 UI 状态单测、Mac 单元测试构建与 iOS 真机目标（`generic/platform=iOS`）编译验证。
- [x] 在隔离签名 `CtrlX.app` + 私有 tmux 中完成真实 `Codex` ↔ `Claude Code` 互转、二跳防嵌套、`ctrlx context read` 进程树鉴权/未授权拒绝与 `awaitingDelivery` 重试恢复端到端实测验收（期间发现并修复 Claude Code 2.1.330 前导 `\n\n<pasted_content>` 粘贴回执失配与符号链接同目录误报 `Workspace changed`）。
- [x] 在解锁态 Mac 隔离签名 `CtrlX.app` 上通过真实 GUI/AX 驱动验收 `AgentForkPanel` 原生 Fork、跨 Agent 交接（展开预览置顶、续接指令、受权冷回查）与 `AgentHandoffDeliveryBanner`（20s 就绪超时展示、Mac `Copy Context` 剪贴板复制、`Retry Delivery` 补发消除提示条），期间发现并修复了悬浮分屏按钮 `PaneSplitButtons` 遮挡 `Copy Context` 的布局问题（本地与远端视图均下移至终端画布层）以及单复数文案问题，并重编复验通过。
- [x] 在隔离签名 `CtrlX.app` + 私有 `HOME`/`ANTIGRAVITY_GEMINI_DIR`（复用本机 Keychain 登录态，不触碰 `~/.gemini`）中完成真实云端 `agy 1.5.26` 全链路实测（`agy → Codex`、`agy → agy` 便携交接、`Codex → agy` 受权冷回查与外部拒绝、`Codex → agy → Codex` 二跳防嵌套）；期间发现并修复 3 项真实 `agy 1.5.26` 兼容缺陷（首次输入前延迟会话/Hook 发现、`Auto`/`Plan`/`Accept-edits` 彩色模式占位符识别、以及无 `tool_name`/`call_id` 的 `GENERIC` 位置配对导出）。
- [ ] 待有真机连接时补测真机 iPhone 面板交互（注：现有 `Workspace Fork` 套件第 1–54 步全部通过，第 55 步 `fork-history-unavailable` 存在 `main` 上游 `cac29c29` 遗留断言差异，与本分支改动无关）。
