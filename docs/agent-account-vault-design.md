# CtrlX 多账号隔离与凭据保险库（CtrlXVault）架构方案

- **状态**：设计草案（v1.3，已对齐 `v3.1.51` / `c3120c32`、全量 CLI 分级授权 `64429f0e`、控制面/身份加固与交互体验闭环）
- **日期**：2026-12-23
- **适用范围**：CtrlX macOS Host（`com.gravtice.ctrlx.macos`）、`CtrlXCLI`、内置 `CtrlXVault.app`（`com.gravtice.ctrlx.vault`）
- **支持插件**：`CodexPluginCore`（仅 `distribution == .codex`，显式排除共用的 `traex`）、`ClaudeCodePluginCore`（`claude-code`）、`AntigravityPluginCore`（`antigravity` / `agy`）

> **核心目标**：在不重复造轮子的前提下，基于 `CtrlX` 现有插件、控制面与 Provider 契约，补齐两块关键能力：
> 1. **托管式多官方订阅号隔离切换**（并入现有 `AgentProviderOption` 统一 ID 模型，零改跨端 Wire 协议；不反代、不搬运原厂令牌、不打断已运行会话）；
> 2. **自定义 API Provider 升级为“档位 3”硬隔离**（API Key 与唯一上游 HTTPS 域名焊死在 `Data Protection Keychain` 中，由独立极小 helper `CtrlXVault.app` 经 Touch ID 解锁并托管随会话生灭的 `127.0.0.1` 占位符替换代理，**Agent 进程、tmux 环境与 `CtrlX` 主进程均接触不到明文 API Key**）。

---

## 1. 现状盘点：复用什么，补什么

`CtrlX` 当前代码库已具备约 65%–70% 的基础契约，本方案**严格复用现有接缝，不新增平行体系、不恢复旧 `CodingAgent` 枚举、不破坏现有控制面与跨端协议**：

| 维度 | `CtrlX` 现有能力（直接复用） | 当前缺口 / 安全隐患（本方案解决） |
| --- | --- | --- |
| **多目录与额度** | `CodexSettings.additionalConfigFolders`、`ClaudeCodeSettings.additionalConfigFolders`；`AgentAccountReporting`、`CodexAccountClient`（`codex app-server --stdio`）、`CodexAccountParser`（已支持 `windowDurationMins` 动态窗口、`credits`、`limitReached`）、`CodexAccountReporter`、`ClaudeAccountClient`、`ClaudeAccountReporter`、`HostDashboardService`、`DashboardView` | 仅有被动扫描目录，缺少一键创建/登录/命名的托管订阅账号生命周期、新目录自动安装 CtrlX Plugin Hook，以及启动时选定具体订阅账号；未校验 Codex `SUN_LEN` 104 字节上限；`CodexAccountClient.read` 当前超时 20s、缺少 `checkResume` 已有的 `workspaceRouting` 重试、未 `unset` 宿主 `OPENAI_API_KEY`/`OPENAI_BASE_URL`/`CODEX_API_KEY`；`CodexAccountReporter` 在 `keyring` 无 `auth.json` 时存在 `nil == nil` 漏检；`ClaudeCodePluginCore.startWatcher()` 尚未监控附加目录 |
| **Provider、控制面与启动** | `AgentProviderSelecting`、`AgentProviderForking`、`CodexProviderProfile`、`ClaudeProviderProfile`、`LaunchCommand.unsetEnvironment`、`CodexNativeChatLaunch`（`native_chat.py` 控制面，已默认 `--no-daemon` 与 `--dangerously-bypass-hook-trust`）、`CodexProviderModelCatalog`、`CodexProviderConfigurationClient`、`AppCoordinator+ModelShortcutDefaults`、`WorkspaceAgentProcessClient`、`AgentsSettingsView` | 启动器与 UI 尚未统一暴露“托管订阅账号选择”与“按量 API 保护状态”；`CodexPluginCore` 切回内置 `openai` 时缺少 `unsetEnvironment` 清洗；外部 Provider 允许 `http://` 而未强制 `https://`；`AppCoordinator.agentProviderModels` 直接调用 `commandForLaunch` 做 CLI 校验与模型发现（若直接包成 `CtrlXVault` 会破坏设置页 Model Shortcuts）；`Exit and Resume` 依赖终端快速空闲退出 |
| **密钥存储与注入** | `SecretsService`（`@DependencyClient`）、`KeyManager`、`AgentProviderKeychainAccount` | **关键缺口（当前为档位 1）**：macOS 使用传统 `login.keychain-db`（无 `kSecUseDataProtectionKeychain` 与 `.userPresence`）；`CodexPluginCore.swift` 与 `ClaudeCodePluginCore.swift` 直接把明文 `apiKey` 塞进子进程/tmux 环境变量；`AgentProviderEditorSheet` 会 `loadSecret` 回显明文并提供明文显示按钮；`base_url` 存在可被同用户篡改的 `settings.json` 中（存在 Confused Deputy 风险） |
| **CLI 与外部终端** | `CtrlXCLI`（`~/.local/bin/ctrlx`，已在 `64429f0e` 补齐四级权限模型 `CLICallerAuthorizer`、`--host <pairID>` 跨 Host 转发、`ctrlx dashboard`、`ctrlx agent inspect/model/restart/recover`、`new-room/new-window/start-project --provider`，以及 `ctrlx ios run` 离线直启）、`CtrlxServer` tmux 控制面、`RoomLaunchPreparation`、`TmuxService` | 缺少离线原地启动与本地凭据管理入口（`ctrlx account` / `ctrlx vault` / `ctrlx agent run`）；需对齐新 CLI 的 `--json` 统一包络、`--host` 显式拒绝、四级权限安全边界，以及将当前会话 `provider_id`/`account_alias` 透出给 `agent.inspect` 与 `APIPaneInfo` |

### 明确不做与边界声明（Non-Goals）
- **继续隔离 `Traex`**：`CodexPluginCore` 同时承载 `codex` 与 `traex`，严格按 `distribution == .codex` 门控，`traex` 维持现有行为不受误伤。`AntigravityPluginCore` 已在扩展阶段接入同一套托管多订阅账号（`google:gN`、`--gemini_dir` + `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`，附带二进制隔离实证门禁）、Tier-3 `CtrlXVault`（`GOOGLE_GEMINI_BASE_URL` + `x-goog-api-key` + 可选 `customModelsConfig`、保留 `adc` 与旧 `gemini` Key 迁移）以及同根原生 Fork / 三档模型策略（跨根拒绝并引导 `--context`）。
- **与产品路线图解耦**：本能力独立于 `docs/product-roadmap-v3.2-v4.2.md` 中 v3.2 的“单轮验收复验闭环”推进，同时自然为 v4.0 的“同机多成员/多账号凭据轻隔离”打底座。
- **不碰 Skills、MCP、Commands、Rules、主题同步**（除新增托管目录时按现有机制安装 CtrlX Plugin Hook 外，不侵入用户其他配置）。
- **不做自动切号、不做 OAuth 本地反代/协议转换、不做常驻 HTTP 网关、不搬运/覆写官方 `auth.json` 或原厂 Keychain 槽位、不重启共享 daemon**。
- **不做跨账号自动迁移对话历史**（跨账号/跨模型接力复用 `CtrlX` 现有的跨 Agent 上下文交接能力）。
- **不新增读取/转发官方订阅令牌的行为**（官方订阅由原厂 CLI 自行认证与直连；现有 `ClaudeAccountClient` 的只读 `/api/oauth/usage` 探测保持独立决策，不纳入 `CtrlXVault`）。
- **不引入独立 XPC 常驻守护进程**、不新增企业级组织策略、不新增消费图表或云同步。
- **不把 macOS 专属依赖泄漏进 Linux Relay 构建图**（所有新 target 在 `Package.swift` 中严格 `#if os(macOS)` / `.when(platforms: [.macOS])` 门控）。

---

## 2. 总体架构与最小信任域

核心决策：**产品收进 `CtrlX`，安全信任域隔离在极小、完全静态链接的内嵌 `CtrlXVault.app` 中。**

`CtrlX.app` 主进程体积大，内含 CEF Chromium、多种插件与音频/照片/AppleEvents 权限，不应直接持有高敏感 API Key 的 `keychain-access-groups`。将其拆到 `CtrlX.app/Contents/Helpers/CtrlXVault.app`（仅数百 KB、无 CEF、无 UI/扩展依赖、**不从主 App `Contents/Frameworks/` 加载动态库**、独立 Bundle ID `com.gravtice.ctrlx.vault`、独立签名与 `embedded.provisionprofile`、Hardened Runtime）。

```mermaid
flowchart LR
    User["终端 / CtrlX Room / CtrlXCLI"] -->|"订阅模式: 直接 exec (Codex 走 native_chat.py)"| CLI_Sub["codex / claude (原厂直连)"]
    CLI_Sub -->|"CODEX_HOME / CLAUDE_CONFIG_DIR"| OrigCred["原厂隔离目录与原厂 Keychain 槽位"]

    User -->|"API 模式: 不含任何明文 Key"| Vault["CtrlXVault.app (最外层 · 独立签名 + Hardened Runtime)"]
    Vault -->|"Touch ID / 密码 (.userPresence)"| DPK["macOS Data Protection Keychain\n{secret, allowedBaseUrl, authHeader, pluginID}"]
    Vault -->|"spawn + 透传 TTY & CTRLX_AGENT_PROVIDER_ID\n仅传 256-bit 假占位符 + 127.0.0.1:port"| Wrapper["Codex: native_chat.py -> (app-server + exec codex)\nClaude: 直接 claude"]
    Wrapper -->|"HTTP/SSE/WS (假占位符)"| Vault
    Vault -->|"仅替换 Header 占位符\n路径防穿越 + 禁跨域 3xx"| Upstream["唯一锁死的 allowedBaseUrl (HTTPS)"]
```

### 为什么这套链路天然适配 `CtrlX` 最新 `tmux` 与控制面架构？
1. **`CtrlX` 主进程、`tmux` 与恢复快照全程零明文**：`AgentProviderSelecting.commandForLaunch`、`commandForFork` 与 `commandForResume` 对 Vault 托管的自定义 API Provider 不再调用 `secrets.loadSecret`，也不再写入明文 `apiKey`，而是输出：
   ```text
   <resolved-CtrlXVault-path> proxy \
     --plugin <pluginID> --provider <providerID> --expect-url <displayBaseUrl> \
     --unset <ENV1,ENV2,...> -- <target-cmd> <args...>
   ```
   - **路径绝不硬编码 `/Applications/CtrlX.app`**（兼容本地开发包、`~/Applications` 与隔离 E2E App）：Host 通过 `Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault")` 解析；`CtrlXCLI` 通过自身真实可执行路径解析 `../Helpers/CtrlXVault.app/Contents/MacOS/CtrlXVault`。
   - `RoomLaunchPreparation` 生成的 `@ctrlx-launch` payload、`tmux show-environment`、恢复快照、日志、iOS Viewer 与 `CtrlX` 主进程均接触不到真 Key。
2. **严格遵守「`CtrlXVault` 在外、`native_chat.py` 在内」嵌套顺序（保留最新控制面）**：
   - Codex 原生控制面依赖 `native_chat.py launch` 拉起私有 `codex app-server --listen unix://...` 并 `os.execv` 替换为 `codex --remote unix://...`（保留 PID/runtimeID 供 `CodexNativeChatBinding`、`renameSessionNative`、`readNativeModels`、`selectModelNative` 与独立 Chat 使用）。
   - 因此 `CtrlXVault` 必须位于最外层：`CtrlXVault` → `/usr/bin/python3 -I native_chat.py launch <codex> ...`（外部终端无 `CTRLX_CODEX_CHAT_LAUNCHER` 时直接 `CtrlXVault` → `<codex>`）。
   - `CtrlXVault` **不得把 `-c` 参数粗暴追加到 `-- <cmd> <args...>` 末尾**（会插到 `native_chat.py` 或 `--` 之后破坏解析），而是在 `LaunchCommand.args` 中使用显式占位令牌 `__CTRLX_VAULT_BASE_URL__`（例如 `-c model_providers.<id>.base_url="__CTRLX_VAULT_BASE_URL__"`），由 `CtrlXVault` 在 `spawn` 前精准替换为实际监听地址 `http://127.0.0.1:<port>`。`native_chat.py` 的 `server_options` 会自动把 `-c` 同步传给私有 `app-server` 和 TUI。
   - `TmuxService.detectAgentPanes` 递归遍历 pane 子进程树匹配 `process_names`（`codex` / `claude`），`CtrlXVault` 作为父进程不会影响 Agent 检测；同时透传 `CTRLX_AGENT_PROVIDER_ID`，保证 `WorkspaceAgentProcessClient` 通过 `KERN_PROCARGS2` 读取运行中子进程的 `providerID`、`CODEX_HOME` / `CLAUDE_CONFIG_DIR` 与存活代理环境。
3. **随 pane 生灭 + 百毫秒级退出（适配 `Exit and Resume`）**：
   - `CtrlXVault` 监听 `127.0.0.1:0`（系统随机端口），`spawn` 子进程并转发 `SIGINT`/`SIGTERM`/`SIGHUP`/`SIGWINCH` 与 TTY 前台控制权。
   - **关键生命周期要求**：`TmuxService.waitForRestartTerminal` 在执行 `Exit and Resume` 时向 Agent 子进程发 `SIGTERM`，随后轮询 `ps -t <tty>` 等待终端完全空闲（10s 超时）。子进程退出后，`CtrlXVault` 必须**立即 cancel 所有活跃上游/下游连接与 keep-alive socket、清零密钥内存并在 < 200ms 内退出**，绝不阻塞终端回收。
4. **内外终端共用同一条执行链**：无论从 `CtrlX` GUI 新建 Tab、Fork、Resume、Workflow/Orbie 启动，还是在 Ghostty/iTerm2 跑 `ctrlx agent run`，底层都走同一套 `CtrlXVault` 与 `AccountRegistry` 逻辑。

---

## 3. 模块划分与目录布局

### 3.1 `CtrlxPackage` 模块（遵守 `AGENTS.md`）
- **`CtrlxVaultProtocol`（macOS-only library，零重依赖）**：纯 `Sendable` / `Codable` 值类型、统一订阅账号 Provider ID 编解码（如 `openai:c1` / `anthropic:k1`）与错误模型（`ManagedAccountProfile`、`VaultProviderBinding`、`VaultCapabilityStatus`、`VaultLaunchSpec`），供 `CtrlxPluginProtocol`、`CodexPluginCore`、`ClaudeCodePluginCore`、`CtrlxCLI` 与 `CtrlxServerFeature` 共享。
- **`CtrlxVaultCore`（macOS-only library，仅依赖 Foundation / Security / LocalAuthentication / Network）**：
  - `AccountRegistry`：读写托管订阅账号索引（`~/.ctrlx/vault/accounts.json`，`0600`），分配不可变短 ID，校验 `SUN_LEN` 与路径规范化。
  - `VaultKeychainClient`（`@DependencyClient`）：封装 `kSecUseDataProtectionKeychain` + `.userPresence` 读写删改与签名能力探测，提供 `liveValue` / `inMemory()` 供 `./scripts/unit-tests.sh` 离线测试。
  - `EphemeralSecretProxy`（Swift `actor`，纯 Swift Concurrency，**不使用 GCD**）：基于纯 **`Network.framework`**（`NWListener` + TLS `NWConnection` + 轻量 HTTP/1.1 请求头解析）实现短命 `127.0.0.1` 占位符替换反代，**不混用 `URLSession`**，确保 SSE 零缓冲分块转发、WebSocket `Connection: Upgrade` 原始双向透传、路径防穿越、不跟随 3xx 跨域重定向与子进程退出时立即断连。
  - `VaultProcessSupervisor`：负责环境变量清洗（`--unset`）、占位令牌 `__CTRLX_VAULT_BASE_URL__` 替换、`spawn` 子进程、TTY 前台进程组与信号转发、快速回收与退出清零。
- **`CtrlXVault`（Xcode macOS App Target → `CtrlX.app/Contents/Helpers/CtrlXVault.app`）**：
  - 极薄入口壳（`main.swift`），继承 `Config/Shared-macOS.xcconfig`（当前 `MACOSX_DEPLOYMENT_TARGET = 26.0`；`CtrlxPackage` 维持 `.macOS(.v15)`）。
  - **独立静态链接**：避免像 `CtrlxCLI` 共享 `CtrlxEmoji`（`project.pbxproj`）那样把共享 SPM 模块编成位于主 App `Contents/Frameworks/` 的动态框架；`CtrlXVault.app` 不应依赖主 App 的 `Frameworks/` 目录，守住最小信任域。
  - 打包 `Info.plist`（`LSUIElement = true` / `LSBackgroundOnly` 兼容性在 Phase 0 实测确定）、`embedded.provisionprofile` 与独立 entitlements。
- **`CtrlxCLI` 保持轻依赖**：只引入轻量的 `CtrlxVaultProtocol` / `CtrlxVaultCore`（不反向依赖 `CodexPluginCore` / `ClaudeCodePluginCore`），确保离线命令快速启动且不膨胀 CLI 二进制。
- **不引入 ViewModel**：在 `CtrlxServerFeature` 接入 GUI 时沿用 SwiftUI MV 模式（`@Observable`、`@State`、`@Environment`、`.task`）与 `CtrlxCommon/UI/Symbols.swift`。

### 3.2 本地文件与存储布局

```text
<CtrlX.app>/
  Contents/
    MacOS/CtrlX                        # 现有主 App（不持有 Vault Keychain 权限）
    MacOS/CtrlXCLI                     # 现有 CLI（按相对真实路径解析 ../Helpers/CtrlXVault.app，严禁用 symlink）
    Helpers/
      CtrlXVault.app/                  # 新增极小独立安全 Bundle（独立静态链接，Team 2DD2PWDD7Y）
        Contents/
          Info.plist
          embedded.provisionprofile    # macOS Provisioning Profile（含 keychain-access-groups）
          MacOS/CtrlXVault

~/.ctrlx/
  vault/
    accounts.json                      # 0600，托管订阅账号唯一真相源（别名、短 ID、固定路径、默认账号、项目绑定；零明文密钥）
    cache.json                         # 0600，可选：CLI 侧额度快照缓存（Host 侧继续复用 HostDashboardService 缓存）
  a/                                   # 必须短路径！避免触发 Codex SUN_LEN (104 字节) 上限
    c1/, c2/, ...                      # Codex 托管账号固定 CODEX_HOME（不可变短 ID）
    c-api/                             # Codex 新建按量 API 会话专用干净目录（不含任何 auth.json）
    k1/, k2/, ...                      # Claude Code 托管账号固定 CLAUDE_CONFIG_DIR
```

> **短路径硬约束（2026-12-16 实测）**：`codex-cli 0.177.4` daemon 控制 socket 固定为 `$CODEX_HOME/app-server-control/app-server-control.sock`（后缀 43 字节），macOS `AF_UNIX` 上限为 104 字节。`/Users/<user>/.ctrlx/a/c1` 约 25 字节，预留充足余量；`AccountRegistry` 创建前强制校验 `(path.utf8.count + 43) < 100`。重命名账号仅改 `accounts.json` 中的 `alias`，永不改目录路径，防止 Claude SHA-256 Keychain 槽位哈希漂移。

---

## 4. 关键子系统设计

### 4.1 托管多官方订阅号（统一 ID KISS 方案）

#### 1. 统一并入 `AgentProviderSelecting` / `AgentProviderOption`
不另起与 `providerID` 平行的 `accountID` 维度，直接复用现有全链路唯一的 `providerID: String?` 契约：
- **统一编码规则**：
  - `codex`：内置默认 `openai`（`~/.codex`），托管订阅账号编码为 **`openai:<shortID>`**（例如 `openai:c1`、`openai:c2`，展示名为 `OpenAI · <alias>`）；
  - `claude-code`：内置默认 `anthropic`（`~/.claude`），托管订阅账号编码为 **`anthropic:<shortID>`**（例如 `anthropic:k1`、`anthropic:k2`，展示名为 `Anthropic · <alias>`）；
  - 自定义 API Provider 继续使用无冒号短 ID（现有 `CodexSettings.isValidProviderID` / `ClaudeCodeSettings.isValidProviderID` 正则 `^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$` 天然不含 `:`，同时显式禁止 `openai:` / `anthropic:` / `account:` 保留前缀，零命名冲突）。
- **零改协议收益**：
  - Mac UI、iOS Viewer（`AgentLaunchProviderPicker`）、`RoomLaunchRequest`、Workflow、Orbie/Orbiters、Fork（`AgentProviderForking`）、Handoff、`CTRLX_AGENT_PROVIDER_ID`，以及 `64429f0e` 新增的 **`ctrlx new-room/new-window/start-project --provider`**（含 `--host <pairID>` 跨 Host 远程启动）与旧客户端兼容**无需新增 Wire 字段**，天然支持按具体订阅账号启动与切换；
  - **`commandForLogoutAndResume` 与 `commandForExitAndResume` 统一识别订阅前缀（关键避坑）**：现有 `CodexPluginCore`（`commandForLogoutAndResume` / `commandForExitAndResume`）与 `ClaudeCodePluginCore`（`commandForLogoutAndResume`）仅把 `providerID == nil || providerID == builtInProviderID` 视为官方订阅，其余一律当成自定义 API Provider 拒绝登出或跳过就绪探测。接入统一 ID 后必须统一改为 `isOfficialSubscriptionProviderID(_:)`（匹配 `nil`、`openai`、`openai:*` / `anthropic`、`anthropic:*`），确保托管订阅号支持 `Log Out and Log In`（含 `ctrlx agent restart --logout`）与 `Exit and Resume` 就绪探测；
  - 同属官方订阅体系的账号（`openai` 与 `openai:*`；`anthropic` 与 `anthropic:*`）共享内置 `openai` / `anthropic` 的 `modelShortcutDefaults`，避免多个订阅号重复配置模型快捷方式；
  - UI 下拉菜单按分组呈现「官方订阅账号」与「自定义 API（CtrlXVault · Touch ID）」，防止误选按量 API。

#### 2. 单一真相源、自动装 Hook 与 Watcher 联动
- **数据结构（`~/.ctrlx/vault/accounts.json`，`0600`）**：
  - 按 `pluginID`（`codex` / `claude-code`）记录 `accounts: [ManagedAccountProfile]`（`id`、`alias`、`path`、`createdAt`、`lastVerifiedAt`、`accountHint`），`defaultAccountID: [String: String]`，`projectBindings: [String: [String: String]]`（按最长目录前缀匹配）。
  - **兼容既有默认目录**：`default` 虚拟槽位直接指向 `~/.codex` / `~/.claude`，不强制用户迁移现有主力号。
- **杜绝双真相源（不复制到 `additionalConfigFolders`）**：
  - `accounts.json` 为托管订阅账号唯一真相源；`settings.json` 中的 `additionalConfigFolders` 仅保留给用户手动添加的外部/历史目录。
  - `CodexPluginCore.codexHomeRoots()` 与 `ClaudeCodePluginCore` 根目录列表在运行时计算只读并集：`[defaultRoot] ∪ managedAccountRoots ∪ additionalConfigFolders`（规范化去重），同时服务于：项目扫描（`Scanner`）、文件监控（`Watcher`）、Dashboard 额度（`AccountReporter`）、Guardian `approvals_reviewer` 归因（`codexHomeRoot(forTranscriptPath:)`）、以及 Fork/Resume 历史查找。
  - Host 监听 `accounts.json` 变更，CLI 增删托管账号后自动刷新 Provider 列表、Watcher 与 Dashboard。
  - **补齐 Claude Watcher**：将 `ClaudeCodePluginCore.startWatcher()` 扩展为监控所有活跃根目录下的 `projects/`，而非仅监控 `~/.claude/projects`。
- **生命周期与自动装 Hook**：
  - **新增**：生成不可变短 ID（如 `c1` / `k1`）→ `mkdir -m 0700`（校验 `SUN_LEN`）→ 以隔离环境变量唤起原厂登录（`CODEX_HOME=<path> codex login` / `CLAUDE_CONFIG_DIR=<path> claude auth login`）→ **重复账号防呆检查**（读取登录后的 `email` / `accountId` / `orgId`，若发现本机默认目录或其他托管目录已登录同一官方账号，立即提示重复并允许中止/清理，避免同一账号在本机裂成两份目录与历史；同时明确严禁手工跨目录或跨机拷贝 `auth.json`）→ 写入 `accounts.json` → **自动联动安装 CtrlX Plugin Hook**（复用 `AgentPluginMaintenance.install(configRoot:)`，CLI 离线场景同样可执行同款安装逻辑或标明待安装状态），确保切换到新账号启动后状态栏、权限审批、提问与 Stop 事件完整可用。
  - **多端同号与本机隔离说明**：本机不用 CtrlX 时默认使用 `~/.codex` / `~/.claude`，与 `~/.ctrlx/a/*` 互不覆盖；同目录多开窗口由原厂 CLI 自行处理并发刷新；另一台 Mac 各自独立走原厂 `login` 时拥有独立 OAuth session 不会互相顶掉，共享同一额度池并由 `DashboardOverview` 按 `DashboardAccountIdentity` 自动跨 Host 合并去重。
  - **移除**：仅从 `accounts.json` 移除索引与默认引用，**绝不静默删原厂目录与历史会话**（显式 `--purge-dir` 二次确认才删）。
  - **启动解析顺序**：显式指定账号/Provider > 当前目录/Room 的 `projectBindings` > 该 `pluginID` 全局默认 > 原厂默认目录（`~/.codex` / `~/.claude`）。
  - **环境变量强制清洗**：
    - `claude-code`：复用现有 `providerEnvironmentKeys`（`ANTHROPIC_BASE_URL`、`ANTHROPIC_API_KEY`、`ANTHROPIC_AUTH_TOKEN`、`ANTHROPIC_MODEL`、`CLAUDE_CODE_MAX_CONTEXT_TOKENS`），切默认目录时额外 `unset CLAUDE_CONFIG_DIR`；切托管目录时设 `CLAUDE_CONFIG_DIR=<path>`。
    - `codex`：**补齐现有 `CodexPluginCore` 缺口**——切回官方订阅（`openai` 及 `openai:<id>`）时统一 `unset`：`OPENAI_API_KEY`、`OPENAI_BASE_URL`、`CODEX_API_KEY`（2026-12-16 实测宿主 shell 环境变量会静默覆盖空隔离目录的登录态）；切托管目录时设 `CODEX_HOME=<path>`，切默认目录时 `unset CODEX_HOME`。

#### 3. 额度查询复用与代码缺口修正
- **Codex**：继续复用 `CodexAccountClient`（`codex app-server --stdio`）、`CodexAccountParser` 与 `DashboardView`（动态窗口标题、`credits` 与 `limitReached` 均已实现），针对当前源码补齐 4 处真实缺口：
  1. `CodexAccountClient.swift` 单次超时从 **20s 提升至 25–30s**（2026-12-16 实测冷启动等待 `workspaceRoutingReady` 总计约 13s）；
  2. 为 `CodexAccountClient.read` **补齐 `checkResume` 已有的 `CodexAccountError.workspaceRouting` 一次重试**；
  3. `CodexAccountClient` 启动 `app-server` 构造环境时 **显式移除宿主 `OPENAI_API_KEY`、`OPENAI_BASE_URL`、`CODEX_API_KEY`**，避免宿主 API Key 污染订阅目录额度查询；
  4. `CodexAccountReporter` 在 `keyring` 模式无 `auth.json` 时，结合 `account/read` 返回的 `email`/`type` 与 `rateLimits/read` 返回的 `accountId` 做身份核对，避免 `nil == nil` 漏检；按需补充解析 `rateLimitResetCredits`；CLI 解析 `codex login status` 时读取 **`stderr`**（实测 `Logged in using ChatGPT` 输出在 `stderr`）；
  5. **别名透传 `configurationLabel`**：`CodexAccountReporter` 与 `ClaudeAccountReporter` 将托管目录的 `configurationLabel` 优先映射为 `AccountRegistry` 中的用户 `alias`（默认目录保持 `Default`），避免 Dashboard 与顶部余量弹窗显示晦涩的短 ID 目录名（`c1` / `k1`）。
- **Claude Code**：沿用现有 `ClaudeAccountReporter` 与 `claude auth status`（结构化 JSON），同样透传 `alias` 至 `configurationLabel`；不新增凭据抓取逻辑，保持闲置快照标注如实。

---

### 4.2 档位 3 凭据硬隔离与短命代理（`CtrlXVault.app`）

#### Keychain 存储格式
- `kSecClass`: `kSecClassGenericPassword`
- `kSecUseDataProtectionKeychain`: `true`
- `kSecAttrAccessGroup`: `$(AppIdentifierPrefix)com.gravtice.ctrlx.vault`（Team `2DD2PWDD7Y`；签名脚本展开为 `<team>.com.gravtice.ctrlx.vault`）
- `kSecAttrService`: `"com.gravtice.ctrlx.vault.provider"`
- `kSecAttrAccount`: `AgentProviderKeychainAccount.account(pluginID: pluginID, providerID: providerID)`（复用现有命名约定）
- `kSecAttrAccessControl`: `SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .userPresence, nil)`
- `kSecValueData`（JSON UTF-8）：
  ```json
  {
    "version": 1,
    "pluginID": "codex",
    "providerID": "openrouter",
    "allowedBaseUrl": "https://openrouter.ai/api/v1",
    "authHeader": "authorization_bearer",
    "secret": "sk-or-..."
  }
  ```

#### 四道硬防线
1. **防同机进程读 Keychain 与内存注入**：`Data Protection Keychain` 由 `securityd` 按代码签名 + entitlement 强隔离，`/usr/bin/security`、Python、Bash、`CtrlX` 主进程及未签名副本均无法读取；Release 构建启用 Hardened Runtime 且**关闭** `com.apple.security.cs.allow-dyld-environment-variables` 与 `get-task-allow`，阻止 `DYLD_INSERT_LIBRARIES` 与 `lldb`/`task_for_pid` 附着；`CtrlXVault.app` 独立静态链接，不加载主 App `Frameworks/`。
2. **防 `settings.json` 篡改劫持上游（Key-Origin Binding）**：`secret` 与唯一合法 HTTPS `allowedBaseUrl` 焊死在 Keychain 内部。启动 `CtrlXVault proxy` 时校验 `expect-url`（规范化后的 scheme/host/port/basePath）与 Keychain 内 `allowedBaseUrl` 完全一致，**任何不一致立即报错退出**。外部 Provider 强制 `https://` 且拒绝 URL 内嵌凭据；**本地 loopback 模型服务例外**：`http://127.0.0.1` / `http://localhost`（如 Ollama / LM Studio）允许保留本地直连模式不强制进 Vault。
3. **防后台伪造 PTY 偷偷拉起或改绑密钥**：
   - `SecAccessControl` `.userPresence` 要求 macOS `coreauthd` 真人验证（Touch ID / Apple Watch / 本机密码），弹窗文案明确展示 `pluginID`、`providerID` 与 `allowedBaseUrl`；新增/覆盖/删除及每次新开 API 会话均需验证（**无 `--yes` 绕过**；覆盖前显式走 `LAContext.evaluatePolicy(.deviceOwnerAuthentication)`）。
   - 解锁一次后，真 Key 仅驻留在本次短命代理内存中（使用可变字节缓冲并在退出时 `memset_s` 清零），**整场会话的数百次请求无需重复按指纹**。
   - **永不提供** `key get` / `export` / 明文打印接口；**`AgentProviderEditorSheet` 同步改造为只写不读**：打开 Vault 托管 Provider 编辑页时不再 `loadSecret` 回显明文，也移除明文眼睛切换按钮（仅未迁移旧条目显示迁移提示）。
4. **防 `env` 泄露、蹭代理、路径穿越与跨域重定向**：
   - 每次会话通过 `SecRandomCopyBytes` 生成 256-bit 假占位符 `ctrlx-tok-<64hex>`。
   - 代理绑定 `127.0.0.1:0`（不监听 `0.0.0.0`），仅当请求头（`Authorization: Bearer <token>` 或 `x-api-key: <token>`）**常量时间精确匹配**该占位符时才替换为真 Key；不匹配一律返回 `401 Unauthorized`。
   - **路径前缀防穿越**：将客户端请求路径拼接到 `allowedBaseUrl` 的路径前缀前，先做严格解码/规范化检查，拒绝包含 `..`、`%2e%2e` 或反向跳出前缀的请求，防止逃逸租户/网关子路径。
   - 代理**只修改目标认证 Header 与 `Host`/路径前缀**，不修改请求 Body，不记录请求/响应正文与 Header，**不自动跟随任何 HTTP 3xx 重定向**（直接透传或拦截跨域 `Location`）。
   - 流式与升级透传：纯 `Network.framework` 实现 SSE（`text/event-stream`）零缓冲分块转发；检测到 `Connection: Upgrade` / `Upgrade: websocket` 时切为原始 TCP/TLS 双向透传（不记录帧内容）。

#### 全启动路径、Fork/Resume 与模型发现适配（关键工程契约）
- **覆盖全部启动入口（含 `overridingArguments` 重载）**：
  - `CodexPluginCore` 与 `ClaudeCodePluginCore` 的 **`commandForLaunch(projectPath:providerID:overridingArguments:)`**（`c3120c32` 新增重载，兼容 CLI 自定义启动参数）、`commandForLaunch(projectPath:providerID:)`、`commandForFork`、`commandForResume`、`commandForExitAndResume`、`commandForLogoutAndResume` 及 `RoomLaunchPreparation.agentLaunch(exactEnvironment: true)` 统一经 `providerConfiguration(...)` 生成 Vault 启动包装；
  - `CodexNativeChatLaunch.executable(_:)` 同步支持先剥离外层 `CtrlXVault proxy ... --` 再解析内层 `native_chat.py` / `codex` 可执行路径。
- **Codex CLI 启动细节（新建 vs Fork/Resume 区分目录！）**：
  - 复用 `CodexPluginCore.swift` 现有的 `-c model_providers.<id>.*` 注入与默认 `--no-daemon`、`--dangerously-bypass-hook-trust`，将 `base_url` 参数写为占位令牌 `-c model_providers.<id>.base_url="__CTRLX_VAULT_BASE_URL__"`（由 `CtrlXVault` 替换为 `http://127.0.0.1:<port>`），外层包 `CtrlXVault`，内层保留 `native_chat.py` 控制面；
  - **目录规则**：**新建**按量 API 会话将 `CODEX_HOME` 设为不含 `auth.json` 的 `~/.ctrlx/a/c-api`；**同账号 Fork / Resume** 或从官方订阅 Fork 切到自定义 API Provider 时保留源会话的 `configurationRoot`（`CODEX_HOME`）；**跨官方订阅号原生 Fork**（源与目标 `CODEX_HOME` 不同，含 `Default ↔ cN`、`c1 ↔ c2`、`c-api → Default/cN`）则在目标 `CODEX_HOME` 下经 `codex app-server`（`capabilities: {"experimentalApi": true}`）调用 `thread/fork(path: <源 rollout>, cwd, modelProvider: "openai", model?, config?)` 在目标目录生成全新 UUID 分叉会话，源目录全程只读、目标目录不残留源 `sessionID`，随后以 `codex resume <newID>` 启动；旧版 Codex 不支持 `thread/fork.path` 时清晰报错提示升级或改用 Context Fork（`--context`）。
  - **Claude Code 跨官方订阅号原生 Fork**：源与目标 `CLAUDE_CONFIG_DIR` 不同时，按 Claude 路径编码规则（含符号规范化与 >200 字符哈希后缀）原子克隆源 `.jsonl`（重写顶层 `sessionId` 为新 UUID、兼容源会话实时追加未换行尾行、同步克隆可选 `<sourceSessionID>/` 伴随目录并在失败时完整回滚），随后在目标 `CLAUDE_CONFIG_DIR`（Default 目标照旧 `unset CLAUDE_CONFIG_DIR`）下以 `claude --resume <newID>` 启动。
  - **Fork 模型与推理强度策略及失败保护**：原生 Fork 支持三档模型策略（`inherit_source` 优先实时模型、其次可确认启动模型；`target_default` 目标账号默认；`custom` 自定义模型与推理强度），经 `SessionStateMessage.supportsAgentForkModelCustomization` 做新旧 Host 能力门控；默认继承策略下若无法确定源模型或目标拒绝模型/推理强度，报错引导用户切换目标默认或自定义后重试；若目标新会话已完整创建但后续打开 tmux 窗口失败，保留目标完整会话并向用户汇报目标账号、新会话 ID 及恢复命令，且锁定 `requestID` 不重复复制。
  - `CodexProviderConfigurationClient.synchronize` **绝不**将临时 `127.0.0.1` 端口写入任何 `config.toml`；
  - 向子进程注入 `profile.environmentKey=<placeholder>` 与 `CTRLX_AGENT_PROVIDER_ID=<providerID>`。
- **Claude Code 启动细节**：
  - `CtrlXVault` 向子进程注入 `ANTHROPIC_BASE_URL=http://127.0.0.1:<port>`、`profile.environmentKey=<placeholder>`（`ANTHROPIC_API_KEY` 或 `ANTHROPIC_AUTH_TOKEN`）与 `CTRLX_AGENT_PROVIDER_ID=<providerID>`，其余模型参数与 `--settings` 继续复用 `ClaudeCodePluginCore` 现有 `ClaudeProviderLaunch`。
- **模型目录发现与设置页 Model Shortcuts 解耦**：
  - `AppCoordinator.agentProviderModels`（设置页「Model Shortcuts…」）不再把 `commandForLaunch` 返回的 `CtrlXVault` 拿去跑 `cli.inspect` 或触发 Touch ID；对自定义 Provider 直接依据配置中的 `modelIDs`（及独立 CLI 版本检查）生成选项，仅对官方订阅/默认配置走原生 CLI 元数据探测；
  - 运行中会话的状态栏模型刷新继续走 `WorkspaceAgentProcessClient.modelContext`：从存活的 Agent 子进程 `KERN_PROCARGS2` 读取当前会话已就绪的 `127.0.0.1:<port>` 与假占位符，无需二次 Touch ID 且零明文泄露。

#### 诚实的剩余安全边界
- **官方订阅不走代理**：为严守“不反代/不碰官方订阅令牌”底线，官方订阅仍由原厂 CLI 直连持有。
- **已授权会话内的合法上游消耗**：会话存活期间，Agent 可经代理向唯一合法上游持续发请求（需配合服务商预算上限与及时关闭 pane 兜底）。
- **同用户无沙箱环境**：无 OS 沙箱时恶意命令仍可能改写 `.zshrc` 劫持未来命令，建议同时开启 CLI 自带沙箱。

---

### 4.3 `CtrlXCLI` 统一命令面（内外终端通用，离线可执行）

在 `CtrlxCLI/Commands/` 下新增 `AccountCommands.swift` 与 `VaultCommands.swift`，并在 `AgentCommand` 下新增 `AgentRunCommand`（保持 `ctrlx agent run`）：

```sh
# 托管官方订阅账号（纯本地离线可用，无需 CtrlX Host 运行）
ctrlx account add <codex|claude-code|antigravity> <alias>
ctrlx account ls [--refresh]                  # 默认先读缓存；--refresh 触发异步拉取（Codex 超时 30s）
ctrlx account use <codex|claude-code|antigravity> <alias> [--here]
ctrlx account rm <codex|claude-code|antigravity> <alias> [--purge-dir]

# 档位 3 自定义 Provider（按相对真实路径转发给 CtrlXVault 执行，无 --yes 绕过）
ctrlx vault set --plugin <codex|claude-code|antigravity> --provider <id> --url <https://...> --auth <bearer|api-key|auth-token|x-goog-api-key>
ctrlx vault ls                                # 仅列非敏感元数据与 Vault 绑定状态
ctrlx vault rm --plugin <codex|claude-code|antigravity> --provider <id>
ctrlx vault migrate                           # 将旧 SecretsService (login Keychain) 中的 Provider Key（含 Antigravity 旧单 gemini Key）交互迁移到 CtrlXVault

# 原地启动（Ghostty / iTerm2 / tmux / CtrlX pane 通用；纯本地命令，不要求运行中 Agent 身份）
ctrlx agent run <codex|claude-code|antigravity> [-a <alias>] [--provider <id>] [-- <extra-args...>]
```

- **与 `64429f0e` 全量 CLI 体系的 4 项对齐契约**：
  1. **语义与权限分层对齐（兼容 `CLICallerAuthorizer`）**：现有 `ctrlx agent current/receipt/fork`（Tier 1）、`inspect/model list/form list`（Tier 0）、`model set/restart/recover/mark-handled`（Tier 3A）与 `yolo on/trust-hooks/form respond`（Tier 3B）走 Host Unix Socket；新增的 `ctrlx account`、`ctrlx vault` 与 `ctrlx agent run` 与 `ctrlx ios run` 一样属于**纯本地离线可执行命令**（不连 Host Socket、不调用 `validateAgentScope`）。其中 `ctrlx vault` 与按量 API 启动由 macOS `coreauthd` Touch ID（`.userPresence`）提供硬件级等同 Tier 3B 的真人门禁，tmux pane 内受控 Agent 无法静默越权读写/解锁；`ctrlx account rm --purge-dir` 强制要求交互式 TTY 二次确认，拒绝非 TTY 静默删目录。
  2. **严格本机限制（拒绝 `--host`）**：`ctrlx account`、`ctrlx vault` 与 `ctrlx agent run` 在入口显式调用 `rejectRemoteHost` 拒绝 `--host <pairID>`（同时兼容 `CtrlxCLI.normalizeLeadingGlobalOptions` 对前置 `--host`/`--json` 与 `--` 透传分隔符的规范化）。远程 Host 侧按托管账号/Provider 创建会话或查余量，直接复用已有的 `ctrlx --host <pairID> new-room/new-window/start-project --provider <id>` 与 `ctrlx --host <pairID> dashboard`。
  3. **统一 `--json` 包络与退出码**：`ctrlx account ls --json`、`ctrlx vault ls --json` 及本地错误路径统一复用 `CtrlxCLI.swift` 的 `printResponse` / `emitCLIError` 标准 `{"id","ok",...}` JSON 包络（`ctrlx agent run ... -- --json` 位于 `--` 透传后不被误判）；托管账号列表在离线时可读本地索引与缓存，在 Host 运行时与 `ctrlx dashboard`（`host.dashboard`）保持字段语义一致。
  4. **可观测性补齐（零凭据泄露）**：在向后兼容扩展 `APIPaneInfo` 与 `agent.inspect`（Tier 0）时，可选透出当前窗格非敏感的 `provider_id` 与 `account_alias`（严禁包含密钥、Token 或原始凭据路径）；在 `CtrlX` pane 内执行 `ctrlx agent run codex` 且检测到 `CTRLX_CODEX_CHAT_LAUNCHER` 时，按「外层 `CtrlXVault` → 里层 `native_chat.py`」顺序启动以保留原生控制面。
- 习惯更短命令的用户可自行在 `.zshrc` 配别名（如 `alias cx='ctrlx agent run codex'`），工具**绝不静默修改 shell 启动脚本**。

### 4.4 用户体验与交互设计（新建、管理、选号与余量闭环）

为避免多账号与凭据保险库停留在“极客命令行工具”，GUI 与 CLI 共享以下 5 项交互闭环：

1. **GUI 一键添加订阅账号向导（免手敲命令）**：
   - 在 `Settings → Agents → Accounts` 点击「+ 添加订阅账号」并输入别名（如 `公司 Pro`）；
   - CtrlX 自动弹出轻量内置终端 Sheet，在隔离环境变量下执行原厂 `codex login` / `claude auth login`（唤起系统浏览器完成授权）；
   - 监听到登录成功后自动执行**重复账号防呆检测**、自动安装 CtrlX Plugin Hook、立即拉取邮箱与首份余量快照并关闭向导，失败时保留终端输出便于排查。
2. **新建/切换选号菜单实时带余量**：
   - `AgentLaunchProviderPicker`（Mac/iOS 新建 Room/Tab、Fork、Workflow）直接读取 `DashboardStore` 已有缓存，在官方订阅账号选项旁展示剩余额度与最近重置倒计时（例如 `OpenAI · 公司 Pro — 剩 84% (7d)`、`OpenAI · 个人号 — 剩 5% · 1h后重置`）；
   - 已达限额账号标橙并展示重置时间，帮用户一眼选出余量最足的账号；自定义 API Provider 分组显示 `Vault · Touch ID` 标记，降低误选按量计费的概率。
3. **运行中 Tab 状态栏轻量账号徽章**：
   - 在 `AgentModelStatusBar` 模型控件旁增加紧凑的账号/Provider 徽章（订阅号显示 `alias` 如 `公司 Pro`，按量 API 显示锁图标 + Provider 名如 `OpenRouter`），悬停显示对应配置目录或锁定的上游 HTTPS 域名；
   - 解决多 Tab 并行时“忘掉当前在用哪个号 / 是否在烧按量余额”的心智负担。
4. **顶部余量弹窗与 Dashboard 快捷闭环**：
   - 复用现有 Mac 顶部 `DashboardQuotaPopover` 与跨端 `DashboardView`，统一展示「别名 + 邮箱 + 各窗口余量进度条 + 重置倒计时 + 跨 Host 共享合并状态」；
   - 在顶部余量弹窗的账号项上支持快捷操作：**「设为默认」**、**「用此账号新开会话」**与**「刷新余量」**（缓存优先、后台异步更新）。
5. **自定义 API Provider 一步保存与常见预设模板**：
   - `AgentProviderEditorSheet` 内置常见厂商预设模板（`OpenRouter`、`OpenAI API`、`Anthropic API`、`DeepSeek`、`本地 Ollama` 等），选中后自动填充推荐 `base_url` 与认证头类型，用户仅需粘贴 API Key 与选择模型；
   - 点击「保存」时由 GUI 直接调用 `CtrlXVault set` 经一次 Touch ID 一步落盘到 `Data Protection Keychain`（无需切去命令行）；编辑页对已托管密钥**只写不读**，不再回显明文；每次启动按量 API 会话触发的一次 Touch ID 同时充当“防误烧按量余额”的显式确认。

---

## 5. 签名、打包、自编译兼容与迁移

### 5.1 签名、Profile 与构建脚本改造
- **`CtrlXVault.entitlements`**（模板文件，实际传给 `codesign` 前必须展开 `$(AppIdentifierPrefix)`）：
  ```xml
  <?xml version="1.0" encoding="UTF-8"?>
  <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
  <plist version="1.0">
  <dict>
      <key>com.apple.application-identifier</key>
      <string>$(AppIdentifierPrefix)com.gravtice.ctrlx.vault</string>
      <key>keychain-access-groups</key>
      <array>
          <string>$(AppIdentifierPrefix)com.gravtice.ctrlx.vault</string>
      </array>
      <key>com.apple.security.network.client</key>
      <true/>
  </dict>
  </plist>
  ```
- **三处构建/签名脚本必须同步更新（避坑清单）**：
  1. **`scripts/macos_signing.py`**：当前 `signing_plan`（约 L67–L72）与 `process`（约 L108–L111）会把未登记的嵌套 `.app` entitlements 覆写为空字典 `{}`，且 `codesign --entitlements` **不会展开 Xcode 宏 `$(AppIdentifierPrefix)`**。升级时需显式识别 `CtrlXVault.app`、将 `$(AppIdentifierPrefix)` 替换为具体 `<team>.` 前缀、验证 `embedded.provisionprofile` 的证书/Team/BundleID 与 entitlements 严格匹配（借鉴 `scripts/ios_signing.py`，绝不复制 profile 通配符权限）、强制 `--options runtime` 并校验 `TeamIdentifier=2DD2PWDD7Y`。
  2. **`scripts/package-local-macos.sh`**：当前脚本使用 `CODE_SIGN_STYLE=Manual` 且不传 profile。当配置了 `CTRLX_VAULT_DEV_PROVISIONING_PROFILE`（位于被忽略的 `Config/Local-macOS.xcconfig`）时，嵌入该 macOS Development Profile 并为 `CtrlXVault.app` 签名；未配置时降级跳过 profile 嵌入而不阻塞编译。
  3. **`scripts/release.sh`**：在 `export-options.plist` 的 `provisioningProfiles` 中为 `com.gravtice.ctrlx.vault` 传入 macOS Developer ID Profile 名称/UUID，配合 `macos_signing.py` 与 `notarytool` 全量验签公证。
- **禁止 symlink 调用**：`CtrlXCLI` 与 `TmuxService` 必须通过真实 bundle 路径（或 1 行 `exec` 包装脚本）启动 `CtrlXVault`，避免 symlink 破坏 `amfid` 的 Bundle 身份校验。
- **个人签名不入 Git**：沿用 `AGENTS.md`，Team ID 与 Profile 路径仅放被忽略的 `Config/Local-macOS.xcconfig` / 发布 `.env`，不硬编码进 `project.pbxproj`。
- **测试隔离红线**：单元测试使用 `VaultKeychainClient.inMemory()` 及内存直测 `EphemeralSecretProxy` actor，**Release 构建绝不编入任何绕过 Keychain / Touch ID 的测试后门开关**。

### 5.2 社区开源自编译降级（AGPL-3.0 友好）
- 社区开发者 `git clone` 无官方 macOS `.provisionprofile` 时，**不得阻塞 `CtrlX` 编译**：
  - 构建脚本通过 `CTRLX_VAULT_PROVISIONING_PROFILE`（存在才嵌入并启用 `keychain-access-groups`）条件开关编译；
  - 未签名/无 Profile 构建时，`CtrlXVault` 返回 `VaultCapabilityStatus.unavailable(reason: .missingProvisioningProfile)`，禁用档位 3 Keychain 存取并给出清晰提示；
  - **托管多官方订阅目录隔离、本地 HTTP 模型直连与 `CtrlX` 全部既有功能仍 100% 正常可用**。

### 5.3 现有用户平滑迁移与远程 Viewer 边界
- **旧 Provider 密钥迁移**：现有存在 `SecretsService`（`login.keychain-db`）里的 `agent-provider.<pluginID>.<providerID>` 密钥保持可读，不静默删除；在 `AgentsSettingsView` 与 `ctrlx vault migrate` 中提供显式迁移入口（逐条展示 `base_url`、触发 Touch ID 写入 `CtrlXVault`、确认后可选删除旧条目）。未迁移前在 UI 明确标注「旧版环境变量注入（Agent 可见）」。
- **iOS/iPadOS 远程 Viewer、跨 Host CLI（`--host`）与无人 Workflow**：因 `.userPresence` 需要目标 Mac 端真人确认，若通过 iOS Viewer、另一台 Mac 的 `ctrlx --host <pairID> new-room/agent restart` 或无人 Workflow 发起新的档位 3 API 会话时目标 Mac 锁屏或无人在场，捕获 `errSecInteractionNotAllowed`（`-25308`）并立即返回结构化错误（如 `vault_touch_id_required`：「需在目标 Mac 端确认 Touch ID 解锁本次按量 API 会话」），**绝不阻塞键盘接收循环、绝不干等到 60s RPC 超时、绝不后台重试**。官方订阅会话（含 `openai:*` / `anthropic:*`）不受影响。

---

## 6. 渐进式实施路线与验证计划

严格在 `CtrlX` 独立 worktree（如 `.worktrees/account`）中推进，遵循“先最小安全与控制面预验 → 再 CLI 闭环 → 最后挂 UI”：

| 阶段 | 范围 | 核心改动位置 | 验收标准（DoD） |
| --- | --- | --- | --- |
| **Phase 0：15–30 分钟签名、tmux 弹窗与嵌套预验** | ① 验证 `CtrlXVault.app` 的 `Data Protection Keychain` + `.userPresence`（对比 `LSUIElement` / `LSBackgroundOnly`），**重点在 `tmux` pane（`tmux` server 子进程上下文）内实测 Touch ID 弹窗在 Aqua namespace 下可稳定弹出**；② 实测 `CtrlXVault -> native_chat.py -> codex` 嵌套启动下控制面（改名/切模型）与 SSE/WebSocket 透传、以及 `SIGTERM` 后 `< 200ms` 退出 | 临时验证靶标（不污染主工程） | `/usr/bin/security` 与外部脚本无法读出条目；`tmux` pane 内 Touch ID 正常弹出；子进程 `env` 仅见假占位符与 `CTRLX_AGENT_PROVIDER_ID`；mock 上游收到真 Key 且 SSE/WS 正常；收到 `SIGTERM` 后代理 `< 200ms` 退出不占 TTY |
| **Phase 1：`CtrlxVaultCore` + `CtrlXVault.app` + CLI + 插件底座** | 新增 `CtrlxVaultProtocol` / `CtrlxVaultCore` / 静态链接 `CtrlXVault.app`；实现离线 `account` / `vault` / `agent run`（对齐 `rejectRemoteHost`、`--json` 统一包络与非 TTY 防误删）与本机重复账号防呆检测；补齐 `CodexPluginCore` / `ClaudeCodePluginCore` 含 `overridingArguments` 重载在内的官方订阅 `unsetEnvironment`、`isOfficialSubscriptionProviderID`（支持托管号 `LogoutAndResume` / `ExitAndResume`）、`SUN_LEN` 校验、托管目录自动装 Hook、Claude 附加目录 Watcher、`CodexAccountClient`（超时 30s / `workspaceRouting` 重试 / 宿主 API Key 清洗）、`CodexAccountReporter` `keyring` 身份核对与 `alias -> configurationLabel` 透传；同步更新 `macos_signing.py`、`package-local-macos.sh`、`release.sh` | `CtrlxPackage/Package.swift`、`Sources/CtrlxVault*`、`Sources/CtrlxCLI`、`CodexPluginCore`、`ClaudeCodePluginCore`、`scripts/macos_signing.py`、`scripts/package-local-macos.sh`、`scripts/release.sh`、`Ctrlx.xcodeproj` | `./scripts/unit-tests.sh` 覆盖 `AccountRegistry`、重复账号检测、统一 ID 编解码、`isOfficialSubscriptionProviderID`、`SUN_LEN`、URL 校验、路径穿越拦截、篡改 `expect-url` 拦截、假占位符 `401`、跨域 `3xx` 拦截、CLI `--host` 拒绝与 `--json` 错误包络；`CtrlXVault` Release 签名（宏展开 + profile 核验）与 Hardened Runtime 验签通过；外部终端与 `CtrlX` pane 原地实测 1 周 |
| **Phase 2：接入 `CtrlX` GUI、全路径启动、体验闭环与迁移** | 托管订阅号以统一 ID 接入 `AgentProviderSelecting`（覆盖新建、Fork、Resume、Exit-and-Resume、Logout-and-Resume、Workflow、Orbie、iOS Picker、`ctrlx new-room/new-window/start-project --provider` 与 `--host` 远程转发）；`APIPaneInfo` 与 `agent.inspect` 增量透出非敏感 `provider_id`/`account_alias`；解耦 `AppCoordinator.agentProviderModels`（Model Shortcuts 不弹 Touch ID）；`AgentsSettingsView` 接入 GUI 一键登录向导、托管账号管理、常见 Provider 预设模板、一步 `CtrlXVault set` 只写不读编辑页与旧 Key 一键迁移；选号菜单带余量副标题、终端状态栏显示账号徽章、顶部 `DashboardQuotaPopover` 支持设为默认/快捷新开；按需补 `rateLimitResetCredits` 展示 | `CtrlxServerFeature/Views/AgentsSettingsView.swift`、`AgentModelStatusBar.swift`、`DashboardQuotaToolbar.swift`、`AgentLaunchProviderPicker.swift`、`AppCoordinator+ModelShortcutDefaults.swift`、`AgentControlCLIService.swift`、`RoomLaunchPreparation.swift`、`CodexPluginCore`、`ClaudeCodePluginCore` | 确认 `tmux show-environment` 与恢复快照零明文 Key；GUI 一键登录新账号后无需手敲命令即可收到 Hook 与余量；`ctrlx dashboard` 与选号菜单正确显示托管账号别名与缓存余量、状态栏与 `ctrlx agent inspect` 正确显示账号标识；托管订阅号 `ctrlx agent restart --logout` 与从官方订阅 Fork 切自定义 Provider 均正常；`Exit and Resume` 10s 内无超时；设置页 Model Shortcuts 正常；Mac 锁屏下 iOS / `--host` 远程触发 API 会话即时返回结构化错误且不阻塞输入；无 Profile 社区构建可正常编译运行 |
| **Phase 3：文档与 CLI 技能收口** | 实测完成后将本文索引挂入 `docs/README.md`，同步更新 `docs/ctrlx-cli-api.md`、`CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md`、`docs/plugins/codex.md` 与 `plugin/ctrlx/skills/ctrlx-cli/`（含技能版本递增与 Codex 同步） | `docs/`、`CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md`、`plugin/ctrlx/skills/ctrlx-cli/` | 所有示例命令与实测版本一致；`python3 scripts/check-agent-skill-versions.py`、`bash scripts/sync-codex-skills.sh` 与 `scripts/tests/test_agent_skills.py` 全部通过 |
