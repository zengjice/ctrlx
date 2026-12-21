<div align="center">

<img src="docs/assets/ctrlx-icon.png" alt="CtrlX" width="88" />

# CtrlX

**把终端、浏览器和 iOS 模拟器装进同一个 AI Agent 工作台——Mac 全力跑，手机随时接手。**

原生 Swift · **基于 `tmux` 的跨 Agent 控制协议** · **跨 Agent 上下文交接** · 开放 `ctrlx` CLI · 端到端加密 · 开源（AGPL-3.0）

[快速安装 Mac](#第一步在-mac-上跑起来无需手机也能用) · [iPhone / iPad（美国 App Store）](https://apps.apple.com/us/app/ctrlx-ai-agent-workbench/id6841834552) · [66 秒演示](#66-秒看懂-ctrlx) · [跨 Agent 交接](#2-跨-agent-自由接力告别绑定单一模型上下文无缝交接) · [控制协议与 CLI](#6-基于-tmux-的跨-agent-控制协议与开放-ctrlx-cli) · [支持的 Agent](#支持的-agent-与能力一览) · [自托管 Relay](docs/self-hosting.md) · [English](README.md)

<sub>**系统要求**：Mac（Host）需 **Apple Silicon · macOS 26+ · tmux** ｜ 移动端（Viewer）需 **iOS / iPadOS 18+**。使用你已有的 CLI 账号或模型服务，单台 Mac 即可完整使用。</sub>

</div>

---

## 66 秒看懂 CtrlX

无论你习惯直接开终端、找全局助理，还是跑固定协作流，CtrlX 都提供顺手的入口，并统一汇入同一个可分屏、可跨端接管的工作台：

| 开工方式 | 适合场景 | 怎么开始 |
| --- | --- | --- |
| **新建 Room / Agent 终端** | 日常编码、改仓库、需要多标签与工具分屏 | 打开项目目录建 **Room**（或接管已有 `tmux`），启动 Codex / Claude Code / Antigravity 等真实终端 Agent，中途可随时跨 Agent 交接上下文 |
| **启动多 Agent Workflow** | 开发 + 评审 + 修复、需要明确分工与成本控制 | 从 **8 套内置工程场景模板**或自定义 **Workflow** 启动，按角色混搭不同 Agent、API Provider 与模型档位 |
| **进阶：唤起全局助理 Orbie** | 跨项目派活、飞书私聊遥控、定时分身与报告 | 在任意 Mac App 按快捷键、iOS 或**飞书私聊**接入同一段 **Orbie** 对话，委派项目 Agent、调度 Workflow 或配置定时 Orbiter |

下面这段 **66 秒演示**以 **Orbie 对话**开场，连贯展示 Agent 亲自操作内置浏览器与 iOS 模拟器，以及从手机接管验收并圈红标注回传的全过程：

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

- 演示基于样例项目 **Orbit Notes**（网页版与原生 iOS App 为两个独立实现），以 **Orbie 对话**作为入口串联展示 Agent 工具操作与跨设备反馈；日常使用中同样可以直接通过新建 Room、新建 Agent 标签或启动 Workflow 开始任务。
- iOS Viewer 画面为经授权的隔离模拟器实录（片中已标注）；推理与构建等待已剪去，部分快速网页交互以 `0.5×` 展示并注明倍率。
- 本版主片尚未包含 Orbie 自动委派或 Workflow 完整交接；更多成片、字幕与补拍计划见 [产品演示说明](docs/product-demo-scripts.md)。

</details>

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
<li><strong>发挥不同 Agent 的长处 + 8 套内置场景模板</strong>：将角色与执行步骤解耦，按环节组合不同 Agent——内置 <strong>8 套可复用工程场景模板</strong>（如 <strong>Codex</strong> 开发/修复 + <strong>Claude Code</strong> 只读评审），同一角色还可复用原对话连续完成「判断评审意见 → 针对性修复」。</li>
<li><strong>多 Provider 混搭 + 按步骤控模型，把成本降下来</strong>：不同角色可直接绑定或新建在<strong>官方订阅或高性价比第三方兼容 API Provider</strong>（凭据由本机 Keychain 进程级隔离注入）上的 Agent，且每个步骤独立配置 <code>Model / Effort</code>——关键架构、编码与评审用强模型高推理，常规检查、汇总或收尾切低成本 Provider 与轻量档位；多路汇合与模板转发还可交给零 Token 消耗的<strong>内容节点</strong>。</li>
<li><strong>可靠的协作流转与人工审批门禁</strong>：Host 核验原生回执与最终回复后再推进下游，支持受保护操作的<strong>人工审批/验收门禁</strong>、不确定后台步骤的<strong>已保存回复复核</strong>、分发/汇合/有界循环，以及<strong>按规则配置重试上限</strong>、<strong>登录过期自动恢复原对话并重试</strong>与 <strong>Host 重启断点续跑</strong>。</li>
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

当你习惯了多 Room、多 Agent 与 Workflow 并行后，**Orbie** 作为进阶全局入口，把跨项目的派活、查进度、控 Workflow 和看报告收口到一段随时唤起的对话里：

- **Orbie（Mac / iOS / 飞书私聊三端互通）**：在 Mac 任意 App 按快捷键、iOS 端或**接入飞书私聊机器人**共用同一段对话（飞书卡片实时展示执行阶段、耗时与委派结果）；支持搜索过往工作、巡检 Agent 对话、就地委派给项目 Agent 并自动执行只读评审、按次为 Workflow 选配或 Fork Agent 并把经核验的结果回传原对话；内联预览工作区 Markdown / Mermaid 与**沙盒彩色 HTML 报告**。
- **Orbiter（独立支线与用户确认的定时职责分身）**：除了临时开启独立对话或从空闲会话 Fork 支线外，还可将周期性职责经确认保存为轻量 **Orbiter**，支持**定时自动运行**并在 Mac / iOS 统一禁用、归档、恢复或删除（保留原终端与历史回执）；内置 **Vocabulary Orbiter** 专门整理语音个人词库。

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
# 1. 脚本、运维与工作区编排（自检、多 Host 诊断、内置插件维护与 iPhone 推送）
ctrlx doctor --json                                        # 诊断 CLI / App / API 与插件版本
ctrlx hosts list --json                                    # 查看本机与远程 Host 连接及快照状态
ctrlx agent-plugin update codex                            # 更新内置 Agent 技能与 Hook
ctrlx new-room --name api --path ~/work/api
ctrlx split-pane right --shell "codex"
ctrlx set-progress 80                                      # 同步进度条到 Mac 与 iOS 侧边栏
ctrlx notify --title "CI" --body "Tests passed" --push     # 推送至已配对的 iPhone 锁屏

# 2. Agent 在自身 Pane 内调用工作台能力（Host 按进程树自动鉴权，无需传密钥）
ctrlx browser action open --url http://localhost:3000      # 打开并操控归属自己的 Chromium 标签
ctrlx ios action open                                      # 拉起私有 iOS 模拟器执行点击/截图/录屏
ctrlx agent fork prepare --json                            # 预览 Fork / 跨 Agent 交接与 Worktree
ctrlx agent fork start --request-id <UUID> \
  --conversation <SESSION_ID> --target-agent claude-code   # 发起经核验的跨 Agent 交接
ctrlx context read --handoff <UUID>                        # 按需补读交接中被省略的历史
ctrlx workflow status --invocation <UUID> --json           # 查询当前经核验的 Workflow 步骤状态
```

<sub>深入了解：[完整 `ctrlx` CLI & JSON-RPC 参考](CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md) · [编写自定义 Sidecar Agent 插件](docs/plugins/sidecar-authoring.md) · [系统架构与身份核验契约](docs/architecture.md)</sub>

---

### 7. 为每天重度跑 Agent 打磨的顺手细节

除了核心闭环与开放控制面，CtrlX 把高频开发中真正省心的细节做成了开箱即用：

- **统一对话视图 & 可选 Agent Chat 双视图（实验性，默认关闭）**：Orbie、Orbiter 与实验性 Agent Chat 共用同一套结构化对话引擎——在外观设置开启后，Codex / Claude Code / Traex / Antigravity 标签可在 Chat 与持续挂载的 `tmux` 真终端间无损切换，支持 Host 增量历史索引、重开自动记住阅读位置、对话内联预览工作区 Markdown / Mermaid / HTML 文件、Codex 原生运行时发送与直接回答原生提问、Codex Skill 卡片及 iOS 底部防误触保护。
- **⌘F 原生快捷 Fork + Git Worktree + 多 Provider 隔离**：按 `⌘F` 极速原生 Fork（自动保留实时模型与推理强度），顺手新建独立 **Git Worktree** 隔离改动并切换兼容 API Provider（凭据仅存本机 Keychain，进程级隔离不落盘）。
- **上下文感知语音输入 + 个人词库**：对着麦克风口述需求（中英混说保留英文词项），纠错引擎会参考当前终端里的分支名、文件路径与你的**个人词库**，生成草稿核对后再发送。
- **Room 图文便签与日期提醒**：按项目保存文字与内联图片（Mac 支持 `⌘N` 新建、`⌘J` 开关与顶部拖移便签栏），跨 Mac / iPhone / iPad 实时增量同步；支持三态进度与 **Remind on** 提醒日期（到期卡片高亮，无打扰通知），粘贴到终端或 Workflow 保留图片。
- **多 Host 活跃度视图、跨设备置顶 & 稳健恢复**：支持按**活跃度优先**或**按 Host**组织多机 Room，Room 置顶跨设备同步、Recent 按真实用户交互排序不被后台刷屏打乱；Mac 支持直接把运行中的 Agent 标签拖进同 Host 另一个 Room（不断会话）与 `⌘⇧T` 快速开标签，配合统一额度 Dashboard、单设备独立重连与 `tmux 3.8` 重启/局部恢复。

<table>
<tr>
<td width="33%" align="center">
<strong>iPhone 真终端 · 浅深双色</strong><br />
<sub>App 与终端主题同步，底部语音与自定义按键</sub><br /><br />
<a href="docs/images/screenshot/app-store-3.1.17/iphone/07-light-dark.png"><img src="docs/images/screenshot/app-store-3.1.17/iphone/07-light-dark.png" alt="iPhone 端真实终端的浅色与深色对照，以及底部语音、快捷短语和自定义按键栏" width="100%" /></a>
</td>
<td width="33%" align="center">
<strong>Room 图文便签卡片墙</strong><br />
<sub>跨端实时同步、彩色卡片与三态进度管理</sub><br /><br />
<a href="docs/images/screenshot/app-store-3.1.17/iphone/03-room-notes.png"><img src="docs/images/screenshot/app-store-3.1.17/iphone/03-room-notes.png" alt="iPhone 端 Room Notes 彩色便签卡片的浅色与深色效果" width="100%" /></a>
</td>
<td width="33%" align="center">
<strong>便签图文详情与流转</strong><br />
<sub>内联截图与上下文，粘贴到终端保留图片</sub><br /><br />
<a href="docs/images/screenshot/app-store-3.1.17/iphone/04-note-details.png"><img src="docs/images/screenshot/app-store-3.1.17/iphone/04-note-details.png" alt="iPhone 端 Room Note 图文便签编辑详情的浅色与深色效果" width="100%" /></a>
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

> **不止这 7 个**：任何运行在 `tmux` 里的命令行工具都可以直接在 CtrlX Room 中作为普通终端工作区使用；你也可以基于 [Sidecar 插件规范](docs/plugins/sidecar-authoring.md) 接入自定义 Agent。其中 **Codex、Claude Code、Traex、Antigravity** 还支持在外观设置中按需开启实验性 **Agent Chat（终端 / 结构化对话双视图）**。Orbie 对话与各单项功能的具体版本要求请以上表对应指南为准。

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

### 第三步（进阶）：试用多 Agent Workflow 与全局助理 Orbie

- **一键试用开发 + 评审 Workflow**：在 Workflow 界面选择 **Quick start → Develop, review and repair…**，为 Developer、Reviewer 角色绑定已有或新建的 Agent（可按角色选择不同兼容 API Provider 与模型档位），填写任务并确认步骤即可运行（模板里的提交/合并步骤可按需编辑或删减）。[查看模板详情](docs/multi-agent-design.md#developer--reviewer先开发再评审判断修复)
- **进阶启用全局助理 Orbie**：从 Mac 工具栏打开 **Orbie** 面板，选择 **Set Up Orbie…** 或 **Enable Orbie**。然后到 **Settings → Keyboard Shortcuts → Orbie** 设置全局快捷键，即可在任意 Mac App 中唤起同一段对话统筹本机 Agent 与 Workflow。

---

## 10 秒看懂核心概念与架构

| 概念 | 一句话理解 |
| --- | --- |
| **Host** | 运行 Agent、终端、文件、Browser 和 iOS 模拟器的主力 Mac。 |
| **Viewer** | 远程接入 Host 的 iPhone、iPad 或另一台 Mac；一台 Viewer 可连多台 Host。 |
| **Room** | 一个项目的工作台容器，收纳该项目的终端、Agent、工具标签与便签，底层无缝映射 `tmux`。 |
| **Orbie / Orbiter** | **Orbie** 是跨 Mac、iOS 与飞书私聊的全局助理；**Orbiter** 是独立支线对话或经确认保存的定时职责分身。 |
| **Workflow** | 可复用的多 Agent 协作编排，约定角色分工、流转条件、循环与人工验收门禁。 |

**当前已支持**：所有 Agent、Orbie、Workflow 和工作台工具运行在你的 **Host Mac** 上；配对的 iPhone、iPad 和另一台 Mac **Viewer** 通过端到端加密的 **Relay** 接入，Host 无需开放任何入站端口。

**后续路线图（规划中）**：跨用户 **Room**（邀请同事运行在各自 Mac 上的 Agent 加入协作）以及 **Android Viewer**，在下图中以虚线标示。

![CtrlX 架构：Host Mac 上的 Orbie、Workflow 与 Room 工作台；经端到端加密 Relay 接入的 iPhone、iPad 与另一台 Mac Viewer；底部标示规划中的跨用户 Room 与 Android Viewer。](docs/assets/ctrlx-architecture-zh.svg)

---

## 完整功能地图

如果你想逐项核对 CtrlX 的全部能力，可按场景展开查看：

<details>
<summary><strong>1. 工作区与稳定性</strong> — Room、分屏、独立窗口、重启恢复与防休眠</summary>

| 功能 | 你能做什么 |
| --- | --- |
| 项目终端与 tmux 接管 | 在项目目录新建终端，或直接接管 Mac 上已有的 `tmux` 会话。 |
| 标签分组与分屏 | 将 Agent 与它打开的工具标签归成一组，分屏对照终端与运行结果；折叠标签组单击即回最近活跃标签。 |
| 独立原生窗口与跨 Room 拖移 | 在 Mac 上将单个标签或整个 Room 拖出为独立窗口，关闭后状态无损归并；也可直接将运行中的 Agent 标签拖进同 Host 另一个 Room，保持原会话不断线。 |
| 独立工具与临时授权 | 独立打开 Files、Browser 或 iOS 模拟器，再按需临时授权 Agent 操作。 |
| 统一对话视图 & 可选 Agent Chat（实验性） | Orbie、Orbiter 与实验性 Agent Chat 共用统一对话视图（外观设置按设备开启后，支持的 Codex / Claude Code / Traex / Antigravity 标签默认以 Chat 展示并可随时切回持续挂载的 `tmux` 终端）；支持增量历史索引、重开记住阅读位置、内联预览工作区 Markdown / Mermaid / HTML 文件、完整已核验回复、Codex 原生运行时发送/导航与直接回答原生提问、Skill 卡片、忙碌追发消息与 iOS 防误触/滑动切标签。 |
| 工作区恢复与连接稳定性 | 兼容 `tmux 3.8` 分屏、Fit 与停驻窗格重启恢复；Mac Viewer 复用近期远程终端并跳过无变化 Fit 刷新；重启后重建标签、分屏、独立窗口与草稿，局部恢复保留存活窗口；支持单设备独立重连、Relay 握手恢复，以及 Codex / Claude Code / Antigravity（含 CLI 1.6）保模 **Resume**。 |
| 多 Host 活跃度优先视图与跨设备置顶 | 在 Mac 与 iOS 间自由切换「活跃度优先（Active / Recent / 折叠 Host）」或「按 Host」布局，Room 置顶跨设备持久化（支持 `ctrlx set-pinned`），Recent 按跨设备真实用户操作排序不被终端刷屏打乱；全局关注按钮跨 Host 直达待处理标签。 |
| 保持 Mac 唤醒 | 阻止 Host 因空闲而睡眠，保障长程任务与远程连接不断线。 |
| 统一明暗主题与自定义快捷键 | 为 Mac App 与终端选择统一的浅色/深色预设；支持 `⌘⇧T` 新建 Room 标签、`⌘N` 新建便签、`⌘J` 开关便签栏、`⌘⇧N` 新建 Room，并可自由定制快捷键与检测冲突。 |

</details>

<details>
<summary><strong>2. 输入、反馈与便签</strong> — 上下文语音、标注、快捷短语、系统分享与 Room Notes</summary>

| 功能 | 你能做什么 |
| --- | --- |
| 上下文语音输入 + 个人词库 | 口述需求时结合个人词库及当前终端里的分支名、路径做纠错，中英混说保留英文词项（可选云端纠错需明确授权），并在麦克风音频异常中断时提示恢复方式；内置 Vocabulary Orbiter 管理词库。 |
| 截图标注回传 | 在文件预览（图片/PDF）、网页或模拟器上直接圈选画箭头，把标注图加入所选 Agent 的输入框。 |
| Room 图文便签与日期提醒 | 在 Mac、iPhone、iPad 间实时增量同步项目要点、内联图片（支持直接选图）与待办，采用统一编辑器且 Mac 便签栏支持拖移，支持进行中 / 待验收 / 已完成三态管理与 **Remind on** 提醒日期（到期/逾期卡片高亮，不发通知）；粘贴到终端或 Workflow 保留图片，并支持 CLI 读写。 |
| 提示词编辑器（`Ctrl-G`） | 在 Codex 或 Claude Code 中按 `Ctrl-G` 打开配置好的编辑器，舒服地撰写多行长需求再送回终端。 |
| 快捷指令与同步短语 | 从当前 Agent 菜单一键选取常用命令（如 `/diff`），或插入常用短语库（两端启用同步后自动共享）。 |
| iPhone 自定义按键栏 | 在移动端终端键盘上方摆放常用文本、`Tab`、`Ctrl-C` 等高频键位。 |
| iOS 系统分享 | 从相册或其他 App 分享照片/文件到 CtrlX，直接加入所选 Agent 草稿或上传到当前 Files 目录。 |
| 跨设备远程剪贴板 | 把 Host 文件里的文字或图片复制到当前设备，或把本机剪贴板图片直接粘贴进 Host 目录。 |

</details>

<details>
<summary><strong>3. Agent 操控、交接、额度与多服务商</strong> — 跨 Agent Handoff、Fork、Worktree、Yolo 与 Dashboard</summary>

| 功能 | 你能做什么 |
| --- | --- |
| 跨 Agent 上下文交接 & 同 Agent 上下文 Fork | 在统一 Fork 面板（或 `ctrlx agent fork` CLI）中于 Codex、Claude Code、Antigravity 间 3×3 自由交接上下文，也支持同类型 Agent 按需勾选 **Use Context Fork** 基于精选历史开启清爽新会话；保留源会话，支持新标签/目录/Worktree、切回交接链旧 Agent 仅发增量（Delta）、大体积原生记录导出、按目标模型容量保守估算预算裁剪、预览置顶、多跳防嵌套、`ctrlx context read` 受权补读与待投递横幅重试。 |
| 快速 Fork（`⌘F`）+ Git Worktree | 从空闲且支持的对话保留上下文与实时模型/推理强度开启原生分支，并可在 Fork 菜单直接创建 Git Worktree 隔离代码改动。 |
| 多 API Provider、认证与 Keychain 隔离 | 为 Codex、Claude Code、Traex 配置多套兼容 API 服务商，为 Antigravity 选择原生配置、Gemini API Key 或 ADC 认证；密钥仅存本机 Keychain，进程级隔离不落盘。 |
| 状态栏模型快切与默认 Yolo Mode | 把常用模型与推理强度固定在状态栏空闲时一键切换；可按 Agent 类型设置默认 Yolo Mode（默认关闭）并支持单标签独立开关，Codex 与 Antigravity 均通过经核验的原生 Hook 执行自动审批并在 Host 重启后保留策略。 |
| 官方账号切换与 CLI / 插件维护 | 在 Mac 设置中检查、安装或更新 Codex 与 Claude Code 的 CLI 本体及原生插件，维护 Traex 与 Antigravity 捆绑的 CtrlX 原生插件（Skills / Hooks），亦可通过 `ctrlx agent-plugin` 命令行管理；支持登出共享官方账号后手动重登。 |
| Dashboard 资源与额度监控 | 在 Mac 与 iOS 一览 Host 资源占用、OTLP 会话 Token/耗时，以及 Codex / Claude Code 账号额度（多机去重）与 Antigravity 订阅额度池。 |

</details>

<details>
<summary><strong>4. 多 Agent 编排与长程任务</strong> — Orbie、Orbiter、Workflow、自动重试与精准推送</summary>

| 功能 | 你能做什么 |
| --- | --- |
| 全局助理 Orbie 与飞书通道 | Mac 全局快捷键任意界面唤起，与 iOS 原生对话及可选**飞书私聊通道**（实时进度/耗时卡片）共享同一段对话；支持选用 Codex / Claude Code / Antigravity，用角色文件定制指令，搜索过往工作、翻查 Agent 对话、委派给项目 Agent 并自动执行只读评审、按次为 Workflow 选配/Fork Agent 并自动接收经核验的结果回传，且在登录失败时自动续接重试一次。[飞书接入说明](docs/orbie-feishu-channel-design.md) |
| 任务分身与定时 Orbiter | 既可为独立调研新建或从空闲会话 Fork 支线对话，也可经用户确认将周期性职责保存为轻量 **Orbiter** 并设置定时调度，在 Mac / iOS 统一禁用、归档、恢复或删除（保留原终端与历史回执）。 |
| Workflow 编排与 8 套场景模板 | 内置 **8 套可复用工程场景模板**；角色与步骤分离、同一 Agent 可复用多步；支持为不同角色绑定官方账号或高性价比兼容 API Provider，并按步骤独立配置 `Model / Effort` 与零模型消耗内容节点平衡效果与成本；支持分发、汇合与循环，配置、运行与历史共用统一流程图。 |
| 人工审批门禁、自动重试与断点续跑 | 关键步骤可设受保护操作的**人工审批/验收门禁**，不确定后台步骤可先复核已保存回复再决定继续；支持按 Agent 类型与单条规则配置重试上限、登录过期前核验原生错误并自动退出恢复原对话重试、Stop Hook 丢失时找回已接受结果、中断步骤横幅一键续跑、随时插话及 Host 重启断点续跑。 |
| 提问、审批与完成通知 | 仅在需要你决策或任务结束时推通知，点开 iPhone 锁屏通知直达对应 Agent 标签。 |

</details>

<details>
<summary><strong>5. 查看产物、内置工具与命令行 API</strong> — Files、Git、Browser、Simulator、IPA 安装与 CLI</summary>

| 功能 | 你能做什么 |
| --- | --- |
| Files 文件浏览器与富 Markdown 预览 | 跨端浏览、搜索、上传和下载 Host 文件；支持图片、PDF、快启可拖放的远程视频与富 Markdown 预览（含静态 HTML 表格、折叠区块、Mermaid 图与断线重连自动恢复图片）；终端（含 Antigravity）与聊天中的文件路径点击或内联即预览。 |
| Git Diff 与 Worktree 进度 | 在 Mac 的 Git 标签直观审阅改动差异，在 Worktree 列表查看各分支尚未合入本地主分支的提交数。 |
| Host Chromium 浏览器 | 跨端访问 Mac 上的 `localhost`、听网页音频、下载文件、管理书签与 DevTools；支持 Chrome Web Store / CRX / ZIP 扩展与原生 Chrome 窗口，自动处理离开页面确认框不阻塞 Agent。 |
| iOS 模拟器 & 控制权交接 | 跨端查看并操作 Mac 端私有模拟器，或让 Agent 录下复现步骤；人与 Agent 随时无缝交接控制权。 |
| Mac 一键真机安装 IPA | 在 Mac 上选择已为设备签名的本地 `.ipa`，直接安装到 USB 连接的 iPhone。 |
| 完整 `ctrlx` CLI & 跨 Agent 控制协议 | 自动安装 `~/.local/bin/ctrlx`，通过本机 Unix Socket JSON-RPC 与内核进程树鉴权控制 Room（含 `set-pinned` 跨端置顶）、分屏、终端采集、进度条、通知（含 `--push`）、Browser、iOS 模拟器、Room Notes（含提醒日期）、Workflow（场景模板/附件/状态/完成门禁）、Orbie、内置与 Sidecar 插件维护（`agent-plugin` / `plugin`）、CLI/App 自检（`version` / `doctor`）、多 Host 快照诊断（`hosts`）、自助 Fork/交接（`agent fork`）、消息回执（`agent receipt`）与跨 Agent 历史补读（`ctrlx context read`）。[CLI 完整参考](CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md) · [Sidecar 规范](docs/plugins/sidecar-authoring.md) |
| Relay 连接测速与缓存管理 | 在设置中直接测试 Relay 的延迟、抖动与上下行带宽；查看并清理下载与网络缓存。 |

</details>

---

## 安全、隐私与常见问题

<details open>
<summary><strong>中继服务器能看到我的代码、终端输出或文件吗？</strong></summary>

不能。配对设备在首次配对时通过 **Curve25519 (X25519)** 交换公钥并经 **HKDF** 派生会话密钥，设备间的工作区内容全部采用 **ChaCha20-Poly1305** 端到端加密后才经由 Relay 转发；Relay 仅处理转发、连接、配对、推送与流量元数据，无法解密你的工作区内容。两端均主动外连 Relay，Host 无需开放任何入站端口，你也随时可以自建 Relay。[架构与加密说明](docs/architecture.md) · [自托管指南](docs/self-hosting.md)

Agent 发送给模型服务的数据遵循你对该 CLI 的配置。可选的云端语音纠错默认关闭；仅在你明确开启并授权后，才将转写候选文本和当前终端的一小段上下文直接发送到你所选的服务商。[语音输入说明](docs/terminal-quick-actions.md#context-aware-voice-input)

</details>

<details>
<summary><strong>必须配对 iPhone / iPad 才能用吗？</strong></summary>

完全不需要。单台 Apple Silicon Mac 就能完整使用真终端、Agent 集成、Orbie、Workflow、内置 Browser、iOS 模拟器、Room Notes 和 Dashboard。配对手机、平板或另一台 Mac 是随时加装的跨设备延伸。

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
