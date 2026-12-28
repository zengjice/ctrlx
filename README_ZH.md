<div align="center">

<img src="docs/assets/ctrlx-icon.png" alt="CtrlX" width="88" />

# CtrlX

**把终端、浏览器和 iOS 模拟器装进同一个 AI Agent 工作台——Mac 全力跑，手机随时接手。**

原生 Swift · **一台起步，多机/团队无界扩展** · 基于 `tmux` 的跨 Agent 控制协议 · **跨 Agent 交接** · 开放 `ctrlx` CLI · 端到端加密 · AGPL-3.0

[快速安装 Mac](#第一步在-mac-上跑起来无需手机也能用) · [iPhone / iPad（美国 App Store）](https://apps.apple.com/us/app/ctrlx-ai-agent-workbench/id6841834552) · [66 秒演示](#66-秒看懂-ctrlx) · [协作架构](#一台起步无界扩展协作架构) · [跨 Agent 交接](#2-跨-agent-自由接力告别绑定单一模型上下文无缝交接) · [控制协议与 CLI](#6-基于-tmux-的跨-agent-控制协议与开放-ctrlx-cli) · [支持的 Agent](#支持的-agent-与能力一览) · [English](README.md)

<sub>**系统要求**：Mac（Host）需 **Apple Silicon · macOS 26+ · tmux** ｜ 移动端（Viewer）需 **iOS / iPadOS 18+**。使用你已有的 CLI 账号或模型服务，单台 Mac 即可完整使用。</sub>

</div>

---

## 66 秒看懂 CtrlX

无论直接开项目终端、启动多 Agent Workflow，还是从 Mac、iOS 或飞书唤起全局助理 Orbie，都会汇入同一个可分屏、可跨端接管的工作台。先看这段 **66 秒演示**（以 Orbie 对话串联内置浏览器、iOS 模拟器与手机接管标注回传）：

<p align="center">
  <a href="docs/assets/demo/ctrlx-workbench-zh.mp4">
    <img src="docs/assets/demo/ctrlx-workbench-poster.png" alt="CtrlX 66 秒演示封面：Agent 操作 Orbit Notes 网页，终端与运行结果并排展示" width="100%" />
  </a>
  <br />
  <a href="docs/assets/demo/ctrlx-workbench-zh.mp4"><strong>▶ 观看 66 秒完整演示（中文 MP4）</strong></a> ·
  <a href="docs/assets/demo/ctrlx-workbench-en.mp4">Watch 66s Demo (EN MP4)</a>
</p>

<details>
<summary>关于演示素材与录制说明</summary>

- 演示基于样例项目 **Orbit Notes**（网页版与原生 iOS App 为两个独立实现）；iOS Viewer 为授权隔离模拟器实录，已剪去推理/构建等待，部分快速网页交互以 `0.5×` 展示并标注。
- 本版主片尚未包含 Orbie 自动委派或 Workflow 完整交接；更多成片、字幕与补拍计划见 [产品演示说明](docs/product-demo-scripts.md)。

</details>

---

## 一台起步，无界扩展：协作架构

**每台 Mac 既是 Host 也是 Viewer。** 你可以从单台 Mac 起步，也可以把多台个人 Mac 连成无界算力网，或为团队搭建集中治理的共享 Host 节点池——全程经 `X25519 + ChaCha20-Poly1305` 全出站端到端加密，不牺牲原生 Swift 的本地级效率：

<p align="center">
  <img src="docs/assets/ctrlx-topology-zh.svg" alt="CtrlX 双形态协作架构：上方展示个人多台 Mac（Mac Studio / MacBook Pro / Mac mini 及扩展节点）全互联对等网络与 iPhone/iPad Viewer；下方展示团队共享 Mac Studio Host 节点池集中治理与原生 Swift Viewer 横向扩容" width="100%" />
</p>

<table>
<tr>
<td width="50%" valign="top">
<strong>个人 · 多机互联无界扩展（Peer Mesh）</strong>
<ul>
<li><strong>多机全互联，随时切换</strong>：书房 Mac Studio、随身 MacBook Pro 与常开 Mac mini 互为 Host 与 Viewer，坐到哪台前都能直连全网任务，零 SSH 隧道。</li>
<li><strong>突破单机算力天花板</strong>：每并入一台闲置或主力 Mac，就叠加一层 Agent、构建、浏览器与模拟器并行算力，无单机上限。</li>
<li><strong>跨时空延展到手机/平板</strong>：配对 iPhone / iPad 随身接管，离席也能实时审批、圈红标注并调度全网任意 Host。</li>
</ul>
</td>
<td width="50%" valign="top">
<strong>团队 · 共享治理与横向扩容</strong>
<ul>
<li><strong>共享治理底座，一次配置全员复用</strong>：把 CLI 账号、API Provider、MCP、Skill、Workflow 与热代码库统一沉淀在共享 Mac Host 池（支持自建加密 Relay），告别凭证散落与环境漂移。</li>
<li><strong>主机与成员双向横向扩容</strong>：并发增长直接追加 Mac Host，团队扩编新成员秒级配对原生客户端接入。</li>
<li><strong>统一治理，保留本地级效率</strong>：成员通过原生 Swift Mac / iOS Viewer 直连，保留真实 PTY、快捷键、分屏与浏览器操控——告别卡顿网页 VDI。</li>
<li><strong>单 Host 权限与互信边界</strong>：配对按单台 Mac Host 授权（当前无按成员或按 Room 的 ACL），已配对成员会共享该 Host 全部 Room 的会话快照以及终端、文件、浏览器与模拟器操作权限；单台共享 Host 仅面向内部互信团队，不同项目或权限域请拆分到独立的 Mac Host 隔离。</li>
</ul>
</td>
</tr>
</table>

---

## 为什么是 CtrlX？

大多数 AI 编程工具要么把你锁在封闭聊天框里（丢掉原生 CLI 能力与交互体验），要么只给你一堆互不相通的黑框终端标签。当你同时跑着多个 Agent、想亲眼验收网页或原生 App、需要中途换模型接力，或者离开工位想用手机接着拍板时，工具割裂就会迅速失控。

CtrlX **不做封闭聊天套壳**，而是在真实 `tmux` 之上构建了一套**跨 Agent 控制协议与开放 CLI 工作台**，用七个核心能力把整条开发闭环串在一起：

### 1. 不止是黑框：让 Agent 亲自验收，你随时接管

Agent 不只输出一段“我改好了”的文字——它可以直接驱动 CtrlX 内置的 **Host Chromium 浏览器** 和 **私有 iOS 模拟器**，打开 `localhost`、点击页面、运行原生 App、截图或后台录屏来验证自己的改动。

- **终端与结果并排**：左屏保留真实终端答复与命令输出，右屏实时查看运行中的网页或 iOS App。
- **一键接管，圈红反馈直达原对话**：想亲自试一下？随时接管控制权。发现布局偏移或交互不对，直接在网页、模拟器或文件预览上**圈选、画箭头标注**，一键送进原 Agent 输入框，补一句说明就能继续改，测完再把控制权交还给 Agent。
- **真正好用的桌面级内置工具**：内置 Chromium 支持 **Chrome 扩展（商店 / CRX / ZIP）**、DevTools、书签、下载与网页音频；开发 iOS 时还支持在 Mac 上直接把已签名的本地 `.ipa` 安装到 USB 连接的 iPhone。

<table>
<tr>
<td width="50%">
<strong>Agent + 内置浏览器（Browser）</strong><br />
<sub>Agent 自动操作 <code>localhost</code> 网页并实时刷新，人类随时接管与标注。</sub><br /><br />
<img src="docs/assets/demo/02-agent-browser-zh.gif" alt="Agent 在 CtrlX 内置浏览器中操作 Orbit Notes 网页" width="100%" /><br />
<sub><a href="docs/assets/demo/02-agent-browser-zh.mp4">▶ 观看 16 秒高清 MP4</a> · <a href="docs/agent-browser.md">Browser 能力说明</a></sub>
</td>
<td width="50%">
<strong>Agent + 内置 iOS 模拟器（Simulator）</strong><br />
<sub>Agent 构建、启动并点击验证原生 iOS App，附截图与录屏证据。</sub><br /><br />
<img src="docs/assets/demo/03-agent-simulator-zh.gif" alt="Agent 在 CtrlX 内置 iOS 模拟器中点击验证 Orbit Notes 原生 App" width="100%" /><br />
<sub><a href="docs/assets/demo/03-agent-simulator-zh.mp4">▶ 观看 16 秒高清 MP4</a> · <a href="docs/agent-simulator-design.md">Simulator 要求与说明（需 Xcode）</a></sub>
</td>
</tr>
</table>

---

### 2. 跨 Agent 自由接力：告别绑定单一模型，上下文无缝交接

用 Claude Code 理清了复杂架构想换 Codex 落地编码？写到一半某家额度告急，或者想切回原来的 Agent 继续改？在 CtrlX 里，再也不用手动复制粘贴总结前情。

- **3×3 自由互通 + 同 Agent 上下文 Fork**：在 Mac / iOS 统一 **Fork 面板**（或 `ctrlx agent fork` CLI）中保留源会话存活，带着经核验的原生历史切到新标签、指定目录或独立 **Git Worktree**；同类型 Agent（Codex / Claude Code / Antigravity）也可按需勾选 **Use Context Fork** 开启精选上下文新会话。
- **切回旧 Agent，只补发增量（Delta）**：多轮切换后再切回交接链里原有的旧会话，保留原标签页与既有记忆，Host 只补发自上次交接以来的新增进展，不重复灌历史、不浪费 Token。
- **按目标模型容量保守估算预算 & 预览置顶**：不靠黑盒二次调模型总结——Host 从原生日志流式导出并按目标模型容量**保守估算裁剪**；交接前可展开预览、勾选置顶关键记录并补充续接指令。
- **多跳防嵌套 + 按需冷回查**：`Codex → Claude → agy → Codex` 多跳接力自动去重防套娃；被省略的更早记录存于 Host 私有快照，目标 Agent 可通过进程树鉴权的 `ctrlx context read` 按需补读，启动阻塞时顶部横幅一键重试或复制。

<p align="center">
  <img src="docs/assets/ctrlx-handoff-zh.svg" alt="CtrlX 跨 Agent 上下文交接流程：从源 Agent 导出原生历史，经 Fork 面板预览与保守预算引擎，无缝接力到新目标 Agent 或切回旧 Agent 仅发增量，并支持 ctrlx context read 按需冷回查" width="100%" />
</p>

---

### 3. 离开电脑不中断：从手机、平板或另一台 Mac 随时接手

所有 Agent 进程、项目文件、浏览器和模拟器都持续运行在你的 **Host Mac** 的 `tmux` 会话中。你可以放心地离开工位，用 **iPhone、iPad 或另一台 Mac** 加密连回同一个工作现场：

- **断连不中断，精准推锁屏**：手机切后台或断开网络，Mac 上的 Agent 照常推进。只有当它**需要审批、向你提问、或任务完成**时，才精准推送到 iPhone 锁屏，点开直达对应标签。
- **手机上不只是看终端**：在 iPhone 上直接查看并操控运行在 Mac 上的 **`localhost` 网页**与 **iOS 模拟器**，圈红标注发回原对话；还能通过 **iOS 系统分享**直接把相册图片或其他 App 文件发进 Agent 草稿或 Host 文件目录。
- **全真 PTY 交互 + 可选 Agent Chat**：默认提供完整滚动历史、快捷键栏与自定义按键（`Tab` / `Ctrl-C` / 常用短语），多端切换不互抢终端尺寸；也可按设备开启实验性 **Agent Chat**，在手机上用结构化对话视图交互并左右滑动切标签。

<p align="center">
  <img src="docs/assets/demo/04-cross-device-zh.gif" alt="iOS Viewer 接管运行在 Mac 上的 iOS 模拟器，验证界面并将截图标注发回原 Agent 输入框" width="92%" />
  <br />
  <sub>iOS Viewer 接管 Mac 端模拟器并将标注发回原 Agent（隔离模拟器实录） · <a href="docs/assets/demo/04-cross-device-zh.mp4">▶ 观看 16 秒高清 MP4</a> · <a href="#第二步可选连接-iphoneipad-或另一台-mac">如何配对设备</a></sub>
</p>

---

### 4. 多 Agent Workflow：发挥各自所长，在效果与成本间取得最优

与其靠单一 Agent “既当运动员又当裁判”，不如把可复用的研发流程固化成 **Workflow**（当前同一工作流的步骤在同一台 Host Mac 上运行），把**产出质量与 Token 成本**同时做到最优：

<table>
<tr>
<td width="60%" valign="middle">
<ul>
<li><strong>发挥各自长处 + 8 套场景模板</strong>：角色与步骤解耦，可从 <strong>8 套内置工程场景模板</strong>快速起步（如 <strong>Codex</strong> 开发/修复 + <strong>Claude Code</strong> 只读评审），同一角色复用原对话连续完成判断与修复。</li>
<li><strong>多 Provider 混搭 + 按步控模型，把成本降下来</strong>：不同角色可绑定官方订阅或高性价比第三方兼容 API Provider（Keychain 进程级隔离），每步独立设置 <code>Model / Effort</code>，多路汇合转发交给零 Token 的<strong>内容节点</strong>。</li>
<li><strong>可靠流转与人工审批门禁</strong>：Host 核验原生回执与最终回复后再推进，支持受保护操作的<strong>人工审批门禁</strong>、<strong>运行中直接切换被占用 Agent 的模型</strong>、分发/汇合/有界循环、<strong>按规则重试上限</strong>、登录过期自动恢复与 <strong>Host 重启断点续跑</strong>。</li>
</ul>
<p><a href="docs/multi-agent-design.md#developer--reviewer先开发再评审判断修复"><strong>查看「开发 → 评审 → 判断 → 修复」模板详解 →</strong></a> · <a href="docs/workflow-scenario-templates-design.md">8 套场景模板说明</a></p>
</td>
<td width="40%" align="center" valign="middle">
<a href="docs/images/screenshot/app-store-3.1.17/iphone/06-workflow.png"><img src="docs/images/screenshot/app-store-3.1.17/iphone/06-workflow.png" alt="Workflow 可视化流程图：展示开发、评审、判断修复以及循环与批准分支" width="260" /></a><br />
<sub><strong>Workflow 可视化流程图</strong><br />配置、运行与历史共用同一张图</sub>
</td>
</tr>
</table>

---

### 5. 进阶编排：全局助理 Orbie、飞书通道与定时 Orbiter

当你同时跑着多个 Room、Agent 与 Workflow 时，**Orbie** 作为进阶全局入口，把跨项目调度收口到一段随时唤起的对话里：

- **三端同一对话（Mac / iOS / 飞书私聊）**：在 Mac 任意 App 按快捷键、iOS 或**飞书私聊机器人**共用同一段对话（飞书卡片实时显示阶段、耗时与委派结果），内联预览工作区 Markdown / Mermaid 与**沙盒彩色 HTML 报告**。
- **主动调度而非纯聊天**：支持搜索过往工作、翻查 Agent 对话、就地委派项目 Agent 并自动执行只读评审，也可按次为 Workflow 选配/Fork Agent 并把经核验的结果直接回传原对话。
- **支线与定时 Orbiter**：临时调研可新建或从空闲会话 Fork 独立支线；周期性职责可经确认保存为**定时运行**的轻量 Orbiter，Mac / iOS 统一支持**立即运行（Run Now）**、启停、归档或删除；内置 **Vocabulary Orbiter** 整理语音词库。

<table>
<tr>
<td width="50%">
<strong>Orbie 对话与实时执行</strong><br />
<sub>Mac 快捷键、iOS 与飞书私聊共用同一对话，下达需求、委派跟踪并随时停止。</sub><br /><br />
<a href="docs/images/screenshot/themes-2026-12-04/macos/01-orbie-working-light.png"><img src="docs/images/screenshot/themes-2026-12-04/macos/01-orbie-working-light.png" alt="浅色主题下的 Orbie 对话与 Working 执行状态" width="100%" /></a><br />
<sub><a href="docs/assets/demo/01-orbie-zh.gif">查看 12 秒动图 GIF</a> · <a href="docs/assets/demo/01-orbie-zh.mp4">▶ 观看高清 MP4</a> · <a href="docs/orbie-feishu-channel-design.md">飞书通道接入说明</a> · <a href="docs/services-reference.md#panel-queries-and-navigation">Orbie 管理说明</a></sub>
</td>
<td width="50%">
<strong>Orbie 彩色交互式 HTML 结果</strong><br />
<sub>直接在对话中展开结构化 HTML 报告与工作区 Markdown / Mermaid 预览。</sub><br /><br />
<a href="docs/images/screenshot/themes-2026-12-04/macos/02-orbie-result-dark.png"><img src="docs/images/screenshot/themes-2026-12-04/macos/02-orbie-result-dark.png" alt="深色主题下的 Orbie 彩色 HTML 结果卡片" width="100%" /></a><br />
<sub>支持从对话直接打开工作区 HTML 报告与产物</sub>
</td>
</tr>
</table>

---

### 6. 基于 `tmux` 的跨 Agent 控制协议与开放 `ctrlx` CLI

大多数多 Agent 工具在「封闭聊天外壳」和「原始终端窗口」之间二选一：前者阉割了原生 CLI 体验，后者只能靠盲抓终端文字猜 Agent 在干嘛。CtrlX 在真实 `tmux` 之上建立了一套**结构化、可鉴权、可扩展的跨 Agent 控制平面**，并把全部能力通过开放的 `ctrlx` CLI 暴露给脚本与 Agent 本身：

- **真实 `tmux` 传输层 + 零锁定**：底层采用 `tmux` 控制模式（`%output` 与有序快照边界）承载全真 PTY，所有 Agent 原生运行、保留各自完整交互与账号配置；随时可脱离 UI 直接 `tmux attach`，断连或重启都不丢现场。
- **Unix Socket 接入 + 统一插件契约（Core / Sidecar）**：原生 Hook 与扩展桥经本机 Unix Socket 上报事件，由内置 Swift Core 与受监管的 stdio JSON-RPC Sidecar 映射为统一的跨 Agent 语义状态与远程回复投递（`deliverResponse`）——不靠正则猜屏幕，也不为新 Agent 改主界面。
- **进程树级身份核验（`AgentProcessBinding`）**：Host 基于内核 Socket 对端与进程树血缘绑定真实 Agent 实例与原生对话身份，驱动**自助 Fork / 交接、消息回执、Workflow 门禁与 Browser / 模拟器归属鉴权**；第三方 Agent 按 [Sidecar 插件规范](docs/plugins/sidecar-authoring.md) 即可平等接入。
- **开放化的 `ctrlx` CLI & 本机 JSON-RPC API**：首次启动自动安装 `~/.local/bin/ctrlx`，在受管 `tmux` 内自动注入 `$CTRLX_SOCKET`，全命令支持 `--json`——同时服务脚本编排、多 Host 自检与 Agent 开放工具调用：

```bash
# 1. 脚本与运维：自检、多 Host 状态、内置插件维护与 iPhone 锁屏推送
ctrlx doctor --json                                        # 诊断 CLI / App / API 与插件版本
ctrlx hosts list --json                                    # 查看本机与远程 Host 连接及快照
ctrlx agent-plugin update codex                            # 更新内置 Agent 技能与 Hook
ctrlx notify --title "CI" --body "Tests passed" --push     # 推送至已配对的 iPhone 锁屏

# 2. Agent 在自身 Pane 内调用工作台能力（Host 按进程树自动鉴权，无需传密钥）
ctrlx browser action open --url http://localhost:3000      # 打开并操控归属自己的 Chromium 标签
ctrlx ios action open                                      # 拉起私有 iOS 模拟器执行点击/录屏
ctrlx agent fork start --request-id <UUID> \
  --conversation <SESSION_ID> --target-agent claude-code   # 发起经核验的跨 Agent 交接
ctrlx context read --handoff <UUID>                        # 按需补读交接中被省略的历史
```

<sub>深入了解：[完整 `ctrlx` CLI & JSON-RPC 参考](CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md) · [编写自定义 Sidecar Agent 插件](docs/plugins/sidecar-authoring.md) · [系统架构与身份核验契约](docs/architecture.md)</sub>

---

### 7. 为每天重度跑 Agent 打磨的顺手细节

除了核心闭环与开放控制面，高频开发中的细节也开箱即用：

- **统一对话视图 & 可选 Agent Chat（实验性）**：Orbie、Orbiter 与实验性 Agent Chat 共用同一套结构化对话引擎；按设备开启后，Mac 端支持的标签默认保持 Terminal 并提供 Chat 切换，iOS 端默认以 Chat 展示（底层 `tmux` 保持挂载），支持增量历史索引、记住阅读位置、内联 Markdown / Mermaid / HTML 预览与 Codex 原生发送/提问。
- **⌘F 快捷 Fork + Git Worktree + 多 Provider 隔离**：按 `⌘F` 极速原生 Fork（保留实时模型与推理强度），顺手新建独立 **Git Worktree** 并切换兼容 API Provider（Keychain 进程级隔离）。
- **上下文语音输入 + Room 图文便签**：中英混说语音结合终端路径与个人词库纠错；Room 便签支持内联图片、三态进度与 **Remind on** 到期高亮，跨端增量同步并可带图粘贴进终端或 Workflow。
- **多 Host 活跃度视图、跨端置顶 & 稳健恢复**：支持按活跃度或 Host 分组与跨设备 Room 置顶，Mac 可直接拖拽运行中 Agent 跨 Room；内置多机去重额度 Dashboard、单设备重连与 `tmux 3.8` 无损重启恢复。

<table>
<tr>
<td width="50%" align="center">
<strong>iPhone 真终端 · 浅深双色</strong><br />
<sub>App 与终端主题同步，底部语音与自定义按键</sub><br /><br />
<a href="docs/images/screenshot/app-store-3.1.17/iphone/07-light-dark.png"><img src="docs/images/screenshot/app-store-3.1.17/iphone/07-light-dark.png" alt="iPhone 端真实终端的浅色与深色对照，以及底部语音、快捷短语和自定义按键栏" width="100%" /></a>
</td>
<td width="50%" align="center">
<strong>Room 图文便签卡片墙</strong><br />
<sub>跨端实时同步、彩色卡片、内联图片与三态进度</sub><br /><br />
<a href="docs/images/screenshot/app-store-3.1.17/iphone/03-room-notes.png"><img src="docs/images/screenshot/app-store-3.1.17/iphone/03-room-notes.png" alt="iPhone 端 Room Notes 彩色便签卡片的浅色与深色效果" width="100%" /></a>
</td>
</tr>
</table>

<details>
<summary>展开查看 Mac 静态高分辨率分栏截图与浅色 / 深色主题对照</summary>

Mac App 与终端可选用一致的浅色或深色主题；网页、HTML 报告和演示 App 保留自身的设计配色。点击任意图片可查看原尺寸（注：下方四张 Mac 静态分栏截图使用 Python 任务跟踪器与 Orbit Notes 两个独立演示项目展示界面布局）。

<table>
<tr>
<td width="50%">
<strong>浅色外观 · Agent + Browser</strong><br />
<a href="docs/images/screenshot/themes-2026-12-04/macos/03-agent-browser-light.png"><img src="docs/images/screenshot/themes-2026-12-04/macos/03-agent-browser-light.png" alt="Mac 浅色外观：Agent 终端与内置浏览器并排" width="100%" /></a>
</td>
<td width="50%">
<strong>深色外观 · Agent + Browser</strong><br />
<a href="docs/images/screenshot/themes-2026-12-04/macos/03-agent-browser-dark.png"><img src="docs/images/screenshot/themes-2026-12-04/macos/03-agent-browser-dark.png" alt="Mac 深色外观：Agent 终端与内置浏览器并排" width="100%" /></a>
</td>
</tr>
<tr>
<td width="50%">
<strong>浅色外观 · Agent + iOS 模拟器</strong><br />
<a href="docs/images/screenshot/themes-2026-12-04/macos/04-agent-simulator-light.png"><img src="docs/images/screenshot/themes-2026-12-04/macos/04-agent-simulator-light.png" alt="Mac 浅色外观：Agent 终端与 iOS 模拟器并排" width="100%" /></a>
</td>
<td width="50%">
<strong>深色外观 · Agent + iOS 模拟器</strong><br />
<a href="docs/images/screenshot/themes-2026-12-04/macos/04-agent-simulator-dark.png"><img src="docs/images/screenshot/themes-2026-12-04/macos/04-agent-simulator-dark.png" alt="Mac 深色外观：Agent 终端与 iOS 模拟器并排" width="100%" /></a>
</td>
</tr>
</table>

</details>

---

## 支持的 Agent 与能力一览

CtrlX 直接复用你 Mac 上现有的 CLI 账号与模型服务配置，目前已深度集成 **7 款主流 CLI Agent**。不同集成与 CLI 版本支持的操作范围如下：

| Agent | 集成架构 | 状态监控与通知 | Workflow / 追踪消息 | 模型与推理强度 | Fork / 交接与恢复 | 配置指南 |
| --- | --- | --- | --- | --- | --- | --- |
| **Codex** | 内置 Core | 原生 Hook · 提问/审批通知 | 文本 + 图片 | 状态栏快切 · 自定义 Provider | `⌘F` · Worktree · 跨/同 Agent 交接 · 自动恢复 | [配置说明](docs/plugins/codex.md) |
| **Claude Code** | 内置 Core | 原生 Hook · 提问/审批通知 | 文本 + 图片 | 状态栏快切 · 自定义 Provider | `⌘F` · Worktree · 跨/同 Agent 交接 · 自动恢复 | [配置说明](docs/plugins/claude-code.md) |
| **Traex** | 内置 Core | 原生 Hook · 提问通知 | 文本 + 图片 | 自定义 Provider · 原生 `/model` | 原生 Fork / Resume | [配置说明](docs/plugins/traex.md) |
| **OpenCode** | Core + Sidecar | 插件桥 · 审批/提问表单 · OTLP | 文本 | 原生模型与变体切换 | 同目录 Fork / Resume | [配置说明](plugins/opencode/README.md) |
| **pi** | Core + Sidecar | 扩展桥 · OTLP 遥测 | 文本 | 原生模型与思考强度 | 原生 Fork / Resume | [配置说明](plugins/pi/README.md) |
| **Antigravity (`agy`)** | Core + Sidecar | 原生 Hook · 提问/权限表单 · Token 遥测 | 文本 + 图片 | 独立 Model / Effort · 原生 / Gemini Key / ADC 认证 | `⌘F` · Worktree · 跨/同 Agent 交接 · Resume | [配置说明](plugins/antigravity/README.md) |
| **omp** | Sidecar | 扩展桥 · 审批/提问表单 · OTLP | 状态监控与交互 | 原生终端控制 | 原生终端管理 | [配置说明](plugins/omp/README.md) |
| **任意 `tmux` CLI** | 原生 `tmux` | 完整 PTY 流式渲染与跨端镜像 | 标准终端交互 | 原生终端控制 | Room、分屏与开放 Sidecar 协议 | [插件规范](docs/plugins/sidecar-authoring.md) |

> **说明**：**Codex、Claude Code、Traex、Antigravity** 均支持在外观设置中按需开启实验性 **Agent Chat（终端 / 结构化对话双视图）**；Orbie 对话与各单项功能的具体版本要求请以上表对应指南为准。

---

## 5 分钟开始使用

### 第一步：在 Mac 上跑起来（无需手机也能用）

在运行 **macOS 26 及以上版本的 Apple Silicon Mac** 上，安装 `tmux` 与 CtrlX（正式 Mac 安装包已通过 Developer ID 签名与 Apple 公证）：

```bash
brew install tmux
curl -fsSL https://ctrlx-1256844776.cos.ap-guangzhou.myqcloud.com/macos/mac.sh | bash
```

1. **接入你常用的 Agent**：确保对应的 CLI 已安装在 Mac 上并完成登录或服务配置，然后在 CtrlX 打开 **Settings → Agents** 完成插件集成。
2. **打开第一个项目 Room**：点击 **New Room → Start in Directory…** 选择项目目录，再通过 **+ → New Agent…** 启动 Agent（本机已有的 `tmux` 会话也会自动出现在侧边栏）。
3. **试一条最能感受 CtrlX 威力的首条指令**（打字或点麦克风口述，核对草稿后发送）：

   > 找到这个项目的本地启动方式，启动后在 CtrlX 的浏览器中打开，检查首页并留下一张截图给我。

   <sub>（如果不是网页项目，也可以先试试「帮我看看这个项目怎么在本地跑起来并跑一遍测试？」）</sub>

### 第二步（可选）：连接 iPhone、iPad 或另一台 Mac

运行 Agent 的 Mac 是 **Host**，连接它的设备是 **Viewer**（一台 Viewer 可同时连接多台 Host）：

1. **安装 Viewer**：iPhone / iPad 前往 [美国 App Store 下载 CtrlX](https://apps.apple.com/us/app/ctrlx-ai-agent-workbench/id6841834552)（需 **iOS / iPadOS 18+**；目前首发上架于美国地区）；另一台 Mac 直接运行上面的 Mac 安装命令。
2. **选择同一 Relay**：两端选择托管中继 `wss://ctrlx.zengjice.com:7001`，或都填入你的自建 Relay 地址。若目标 Relay 启用了访问密钥，请先在 Host 的 **Settings → Relay** 保存密钥。[Relay 访问密钥说明](docs/self-hosting.md#optional-account-authentication-and-traffic-quotas)
3. **输入配对码**：在 Host 上生成一次性配对码，在 Viewer 输入。配对完成后打开原 Room，即可接着工作。

> 开发者调试或已有适用于设备的签名 IPA 时，也可通过 Xcode 本地构建，或使用 Mac 菜单 **File → Install IPA on iPhone…** 安装。[本地构建与安装指南](RELEASE.md#local-overwrite-installation)

<details>
<summary><strong>自建个人或团队加密 Relay（可选，Docker Compose 一键启动）</strong></summary>

```bash
git clone https://github.com/zengjice/ctrlx
cd ctrlx
./sbin/auto-env.sh && ./sbin/start_server.sh
```

<sub>单个轻量 Swift Vapor 服务即可在自有域名上完成配对、在线状态与密文路由；详细配置、域名反代、访问密钥与 APNs 推送见 <a href="docs/self-hosting.md">自托管 Relay 指南</a>。</sub>

</details>

### 第三步（进阶）：试用多 Agent Workflow 与全局助理 Orbie

- **一键试用开发 + 评审 Workflow**：在 Workflow 界面选择 **Quick start → Develop, review and repair…**，为 Developer、Reviewer 角色绑定已有或新建的 Agent（可按角色选择不同兼容 API Provider 与模型档位），填写任务并确认步骤即可运行（模板里的提交/合并步骤可按需编辑或删减）。[查看模板详情](docs/multi-agent-design.md#developer--reviewer先开发再评审判断修复)
- **进阶启用全局助理 Orbie**：从 Mac 工具栏打开 **Orbie** 面板，选择 **Set Up Orbie…** 或 **Enable Orbie**。然后到 **Settings → Keyboard Shortcuts → Orbie** 设置全局快捷键，即可在任意 Mac App 中唤起同一段对话统筹本机 Agent 与 Workflow。

---

## 单台 Host 内部架构与演进路线

上方展示了多台 Mac 互联与团队共享节点池的外部拓扑；在**单台 Host Mac 内部**，Orbie、Workflow、基于 `tmux` 的跨 Agent 控制协议与内置工作台工具按如下分层协作，并经由全出站 E2EE Relay 向多端同步（底部虚线标示规划中的**跨用户联邦 Room** 与 **Android Viewer**）：

![CtrlX 单台 Host 内部架构：Host Mac 上的 Orbie、Workflow 与 Room 工作台；经端到端加密 Relay 接入的 iPhone、iPad 与另一台 Mac Viewer；底部标示规划中的跨用户 Room 与 Android Viewer。](docs/assets/ctrlx-architecture-zh.svg)

---

## 完整功能地图

按场景展开核对完整能力清单：

<details>
<summary><strong>1. 工作区、多 Host 与统一对话视图</strong> — Room、分屏拖移、Agent Chat、跨端置顶与恢复</summary>

| 功能 | 你能做什么 |
| --- | --- |
| 项目终端、分屏与跨 Room 拖移 | 在项目目录新建终端或接管已有 `tmux`；标签分组分屏对照结果；Mac 支持拖出独立原生窗口，或直接将运行中 Agent 拖进同 Host 另一个 Room 不断线。 |
| 统一对话视图 & 可选 Agent Chat（实验性） | Orbie、Orbiter 与实验性 Agent Chat 共用统一对话视图（按设备开启后，Mac 端 Codex / Claude Code / Traex / Antigravity 默认保持 Terminal 并可切至 Chat，iOS 端默认以 Chat 展示，底层均保留 `tmux`）；支持增量历史索引、重开记住阅读位置、内联预览 Markdown / Mermaid / HTML、Codex 原生发送/提问/导航、Skill 卡片、忙碌追发与 iOS 防误触/滑动切标签。 |
| 多 Host 活跃度视图与跨设备置顶 | 在「活跃度优先（Active / Recent / 折叠 Host）」与「按 Host」间切换，Room 置顶跨端同步（含 `ctrlx set-pinned`），Recent 按真实用户交互排序不被终端刷屏打乱；全局关注按钮跨 Host 直达待处理标签。 |
| 工作区恢复与连接稳定性 | 兼容 `tmux 3.8` 分屏/Fit 与停驻窗格重启恢复；Mac Viewer 复用近期远程终端并跳过无变化 Fit，远程输入与 Room Notes 低延迟优化；重启后无损重建布局与草稿（局部恢复保留存活窗口）；支持单设备独立重连、Relay 握手恢复与 Codex / Claude Code / Antigravity（含 CLI 1.6）保模 **Resume**。 |
| 防休眠、明暗主题与快捷键 | 保持 Host 唤醒不断线；统一浅/深主题预设；支持 `⌘⇧T` 新建标签、`⌘N` 新建便签、`⌘J` 开关便签栏、`⌘⇧N` 新建 Room 及自定义冲突检测。 |

</details>

<details>
<summary><strong>2. Agent 操控、交接、Provider 与额度</strong> — 跨/同 Agent 交接、Worktree、Yolo 与 Dashboard</summary>

| 功能 | 你能做什么 |
| --- | --- |
| 跨 Agent 交接 & 同 Agent 上下文 Fork | 在统一 Fork 面板（或 `ctrlx agent fork`）中于 Codex / Claude Code / Antigravity 间 3×3 交接，或同类型勾选 **Use Context Fork** 开启精选新会话；保留源会话，支持切回旧 Agent 仅发增量（Delta）、大体积原生日志导出、保守容量预算、预览置顶、多跳去重与 `ctrlx context read` 补读。 |
| 快速 Fork（`⌘F`）+ Git Worktree | 从空闲对话保留上下文与实时模型/推理强度原生 Fork，并直接在面板创建 Git Worktree 隔离改动。 |
| 多 API Provider、会话控制面与插件维护 | 为 Codex / Claude Code / Traex 配置多套兼容 Provider，为 Antigravity 选择原生 / Gemini Key / ADC 认证（Keychain 进程级隔离）；统一 Agent 会话控制面支持强身份核验的跨端重命名与模型切换（含 Workflow 占用中的 Agent）；Codex / Antigravity 通过原生 Hook 执行单标签 Yolo 自动审批；Mac 设置及 `ctrlx agent-plugin` 维护 CLI 与原生插件。 |
| Dashboard 资源与额度监控 | 跨 Mac / iOS 一览 Host 资源、OTLP 会话 Token/耗时，以及多机去重的 Codex / Claude Code 账号额度与 Antigravity 订阅额度池。 |

</details>

<details>
<summary><strong>3. Workflow、Orbie、飞书与定时 Orbiter</strong> — 8 套模板、审批门禁、委派调度与精准推送</summary>

| 功能 | 你能做什么 |
| --- | --- |
| Workflow 编排与 8 套场景模板 | 内置 **8 套可复用工程场景模板**与精简的分屏/创建运行界面；角色与步骤分离，支持不同角色混搭官方/第三方兼容 Provider、按步配置 `Model / Effort`（运行中亦可切换被占用 Agent 模型）与零 Token 内容节点，以及分发、汇合、循环和统一可视化流程图。 |
| 人工审批门禁、重试与断点续跑 | 受保护操作支持**人工审批/验收门禁**，不确定后台步骤可先复核已保存回复再继续；支持按规则配置重试上限、登录过期自动恢复原对话重试、Stop Hook 丢失找回已接受结果、中途插话及 Host 重启断点续跑。 |
| 全局助理 Orbie 与飞书私聊通道 | Mac 全局快捷键、iOS 与可选**飞书私聊通道**（实时阶段/耗时卡片）共享同一对话；支持角色文件指令、搜索过往工作、翻查 Agent 对话、就地委派项目 Agent 并自动只读评审、按次为 Workflow 选配/Fork Agent 并回传核验结果，认证失败自动续接重试。[飞书接入说明](docs/orbie-feishu-channel-design.md) |
| 任务分身与定时 Orbiter | 支持独立支线/Fork 调研，也可经确认将周期性职责保存为**定时运行**的轻量 Orbiter，Mac / iOS 统一支持**立即运行（Run Now）**、禁用（带 Disabled 徽章）、归档、恢复或删除（保留原终端与历史回执）。 |
| 精准推送通知 | 仅在需要审批、提问或任务完成时推通知，点开 iPhone 锁屏通知直达对应标签。 |

</details>

<details>
<summary><strong>4. 输入、便签、内置工具与 <code>ctrlx</code> CLI</strong> — 语音、标注、Files、Browser、Simulator 与协议</summary>

| 功能 | 你能做什么 |
| --- | --- |
| 上下文语音、标注与快捷输入 | 中英混说语音结合终端路径与个人词库纠错（支持异常麦克风检测与 Vocabulary Orbiter）；文件/网页/模拟器直接圈红标注发回原 Agent；支持 `Ctrl-G` 编辑器、快捷指令、同步短语、iPhone 自定义按键、iOS 系统分享与远程剪贴板。 |
| Room 图文便签与日期提醒 | 跨端增量同步文字与内联图片（统一编辑器、Mac 可拖移便签栏），支持三态进度与 **Remind on** 到期高亮（无通知打扰），粘贴到终端或 Workflow 保留图片，支持 CLI 读写。 |
| Files、Git、Browser 与 iOS 模拟器 | 跨端浏览/上传 Host 文件与富 Markdown / Mermaid / 快启远程视频预览（终端与聊天内联预览）；Git Diff 与 Worktree 未合入计数；Host Chromium 浏览器（Chrome 扩展/DevTools/音频/防弹窗阻塞）；私有 iOS 模拟器远程操控录屏与 Mac 一键安装本地 `.ipa` 至真机。 |
| 开放 `ctrlx` CLI & 跨 Agent 控制协议 | 自动安装 `~/.local/bin/ctrlx`，通过本机 Unix Socket JSON-RPC 与进程树鉴权控制 Room（含 `set-pinned`）、分屏、采集、进度条、`notify --push`、Browser、Simulator、Notes、Workflow、Orbie、`agent-plugin`/`plugin`、`version`/`doctor`、`hosts`、`agent fork`/`receipt` 与 `context read`；开放 Sidecar 接入自定义 Agent。[CLI 完整参考](CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md) · [Sidecar 规范](docs/plugins/sidecar-authoring.md) |
| Relay 测速与缓存管理 | 设置内直接测 Relay 延迟、抖动与上下行带宽；查看并清理下载与网络缓存。 |

</details>

---

## 安全、隐私与常见问题

<details open>
<summary><strong>中继服务器能看到我的代码、终端输出或文件吗？</strong></summary>

不能。配对设备在首次配对时通过 **Curve25519 (X25519)** 交换公钥并经 **HKDF** 派生会话密钥，设备间的工作区内容全部采用 **ChaCha20-Poly1305** 端到端加密后才经由 Relay 转发；Relay 仅处理转发、连接、配对、推送与流量元数据，无法解密你的工作区内容。两端均主动外连 Relay，Host 无需开放任何入站端口，你也随时可以自建 Relay。[架构与加密说明](docs/architecture.md) · [自托管指南](docs/self-hosting.md)

Agent 发送给模型服务的数据遵循你对该 CLI 的配置。可选的云端语音纠错默认关闭；仅在你明确开启并授权后，才将转写候选文本和当前终端的一小段上下文直接发送到你所选的服务商。[语音输入说明](docs/terminal-quick-actions.md#context-aware-voice-input)

</details>

<details>
<summary><strong>Agent 和模型实际运行在哪里？需要什么账号或费用？</strong></summary>

Agent CLI、项目代码、浏览器和模拟器全部运行在你的 Host Mac 本机，使用你已有的 CLI 账号或自定义模型服务（相关模型费用按对应服务商计费）。CtrlX 客户端和自建 Relay 全部开源免费，自建 Relay 默认开放模式无需任何 CtrlX 账号或订阅；托管 Relay 的访问密钥与流量额度按服务配置执行。[Relay 配置说明](docs/self-hosting.md#optional-account-authentication-and-traffic-quotas)

</details>

<details>
<summary><strong>Mac 合盖或睡眠后，手机还能连上吗？</strong></summary>

远程使用期间，Host Mac 需要保持**唤醒、联网并运行 CtrlX**。你可以在设置中开启 **Keep this Mac awake（保持唤醒）** 防止空闲睡眠，但它不保证合盖后依然在线。手机锁屏或断开网络不会中断 Mac 上正在运行的 Agent。

</details>

<details>
<summary><strong>中国大陆等暂未上架地区如何安装？自建 Relay 支持手机推送吗？</strong></summary>

iOS / iPadOS 端目前首发上架于**美国 App Store**，中国大陆等其他地区暂未上架。如果你所在地区暂未上架，或希望自行调试，可以直接使用本仓库开源代码通过 Xcode 本地签名构建，或使用 Mac 端 **File → Install IPA on iPhone…** 安装已签名的 IPA。[本地构建与安装](RELEASE.md#local-overwrite-installation)

托管 Relay 已支持推送；如果你部署自建 Relay 并需要向 iPhone 发送系统推送通知，按文档配置 APNs 即可。[APNs 配置指南](docs/self-hosting.md#apns)

</details>

---

## 文档、开源许可证与项目来源

- **深入使用**：[技术文档索引](docs/README.md) · [输入与快捷操作](docs/terminal-quick-actions.md) · [文件与预览](docs/file-browser.md) · [Browser](docs/agent-browser.md) · [iOS 模拟器](docs/agent-simulator-design.md) · [Workflow](docs/multi-agent-design.md) · [CLI API 完整参考](CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md)
- **部署与开发**：[自托管 Relay](docs/self-hosting.md) · [构建说明](AGENTS.md) · [本地安装与发布](RELEASE.md) · [贡献指南](CONTRIBUTING.md) · [版本变更记录](MODIFICATIONS.md)

CtrlX 的 Mac App、iOS App 与 Relay 服务器均以 **[GNU AGPL-3.0](LICENSE)** 开源发布。已发布二进制文件与托管中继服务均标识对应源码 commit，中继服务通过 `/version` 和 `/source` 提供版本与源码信息。

CtrlX 是基于 [Gallager](https://github.com/gpambrozio/Gallager) 的独立发行版，基线为 2026-08-14 的 commit `919c7772928531d4d0bb266bdf275691d361901e`。本项目独立维护，与 Gallager 项目不存在隶属或官方背书关系。另见 [NOTICE.md](NOTICE.md)、[MODIFICATIONS.md](MODIFICATIONS.md) 与 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)。
