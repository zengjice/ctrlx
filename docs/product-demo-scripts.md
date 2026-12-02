# CtrlX 产品演示脚本：用 CtrlX 开发 CtrlX

状态：拍摄脚本，尚未录制。依据 2026-12-01 的产品能力与 README 编写。

交付建议：**一支 90 秒主视频，加 8 支可独立观看的特性 GIF**。主片讲清一次工作如何完成；GIF 各自回答一个具体问题。中英文版使用同一份实录素材，分别配字幕。

## 1. 主线与拍摄现场

主片主题：**用 CtrlX，修好 CtrlX 自己的一个体验问题。**

案例选「iPhone 的 Model／Effort 选择器，当前选项颜色太淡」。它来自真实开发经历，修复记录为 `b4a656a0`（`fix: improve iOS terminal input controls`）。问题一眼能看懂，结果能亲手验证，也能自然串起语音、编排、模拟器、手机接手和标注反馈。

这是**历史问题复现**，不是声称当前版本仍有该问题。拍摄前在独立演示工作区准备旧选中样式与修复后的真实构建；可只恢复相关样式来复现，不要求运行整套旧版本。保留复现补丁及构建来源，不靠后期改色制造前后对比。

### 固定角色

| 画面标识 | 承担的工作 | 录制前准备 |
| --- | --- | --- |
| Mac · 开发工作区 | 稳定版 CtrlX Host，运行开发、评审和模拟器 | 独立演示目录，两个真实 Agent 标签：`开发 · Codex`、`评审 · Claude Code`。两者查看同一工作目录，评审阶段只读。 |
| iPhone · 远程操作 | 稳定版 CtrlX Viewer，连接上述 Host | 真机配对完成，语音权限和所用纠错服务已配置。 |
| Simulator · 待验收的 CtrlX | 实际待开发的 iOS App | 私有模拟器安装演示构建，接入演示 Host；有一个可展示 Model／Effort 的 Agent 标签。 |
| Orbie／Orbiters | 独立 GIF 中展示全局入口与任务分身 | 提前建立与本案例相关的讨论和关联，只放真实、可查询的演示任务。 |

主片中的「手机查看模拟器」有两层 CtrlX：外层是真机上的 Viewer，内层是被开发的 App。第一次出现时保留上面两个标识，之后聚焦被操作区域，避免观众误以为刚更新了手机上的 App。

### 主片使用的流程

建立一个简单的两步 Workflow：

1. **开发与人工验收 · Codex**：实现、验证、提供模拟器构建；等用户验收确认后，才明确完成步骤。
2. **评审 · Claude Code**：读取实际改动，检查选中态、忙碌限制与验证结果，再给出结论。

在画面里拍到这两个步骤及其依赖。不要直接套用包含 Commit／Merge 收尾的完整模板：本片交付是可验收的改动。录制前自行配置两步流程，或从模板裁剪并核对终止条件。

本片最重要的 Workflow 镜头是：**Codex 停下来等人验收，Reviewer 仍然等待；人确认、Codex 明确完成后，Reviewer 才开始。**

## 2. 主视频：90 秒

建议标题：**用 CtrlX，开发 CtrlX。**

英文标题：**Building CtrlX with CtrlX.**

采用真实桌面与真机录屏。全片不依赖旁白；保留实际口述需求的声音，其余用短字幕和点击声即可。每个镜头只强调一个操作或结果。

| 时间 | 画面与操作 | 中文字幕／英文字幕 | 必须拍到的内容 |
| --- | --- | --- | --- |
| 00–04 | 从 Model 面板直接开场，鼠标或触点停在难辨认的选中项。角落标「历史问题复现」。 | 用 CtrlX，改好 CtrlX。／Building CtrlX with CtrlX. | 观众能看出选中项过淡，不先放 Logo 动画或终端刷屏。 |
| 04–15 | iPhone 打开 `开发 · Codex`，点麦克风说下方需求；停止后看一眼文字，再点 Send。 | 说需求，带上项目上下文。／Dictate with project context. | 同屏出现 CtrlX、Model、Effort 等上下文和真实转写；停止录音后文字尚未发送。 |
| 15–25 | 切 Mac，Codex 已给出方案。打开预先配置的 Workflow，检查开发、评审两个角色与先后关系，填入确认任务后 Start。 | 分工和交接，由你确认。／You define the roles and handoff. | 真实配置界面、用户点击 Start、同一个 Codex 标签继续原讨论。方案等待可跳切。 |
| 25–33 | Codex 修改选中样式，显示有意义的一小段 diff 和实际验证摘要；打开待验收的模拟器。 | 实现、检查，交出可操作的结果。／Build, check, and try the result. | 修改和构建来自真实执行；构建等待用「等待已省略」过渡，不滚动整段日志。 |
| 33–40 | Workflow 的开发步骤仍等待 Agent 明确完成；Reviewer 尚未开始。旁边保留 Codex 的验收说明。 | 等我验收，再交给评审。／Review waits for my acceptance. | 实际等待状态与尚未执行的评审步骤，证明一次回复结束不等于立即交接。 |
| 40–50 | 切真机 Viewer，进入开发标签关联的 Simulator，接管并点 Model、Effort；必要时用 Mac 小画面同步展示同一模拟器响应。 | 在手机上，操作 Mac 的模拟器。／Use your Mac’s simulator from iPhone. | 同一个设备与页面，不用远端录像冒充可操作画面。 |
| 50–62 | 对需要进一步调整的地方进入 Annotate，圈选并 Add to Input，回到原 Codex 草稿，补充要求，再 Send。 | 指给原来的 Agent 看。／Show the original agent what to change. | 标注图进入正确标签、原有草稿保留、由人按 Send。使用真实验收意见。 |
| 62–70 | Codex 完成调整，更新同一模拟器中的演示 App。手机再次检查选中态。 | 同一段讨论，继续改。／Keep working in the same conversation. | 更新后真实界面与反馈相符；等待剪辑后仍能辨认同一任务。 |
| 70–77 | 用户发「验收通过，完成这一步」。Codex 明确完成后，工作流推进到 Claude Code。 | 验收确认，按约定交接。／Accepted. Hand over as agreed. | 从开发到评审的真实状态转换，不靠动画连线模拟产品行为。 |
| 77–85 | Claude Code 检查 diff 与验证记录，显示真实评审结论；展开对应步骤结果。 | 结果可查，过程可接着做。／Inspect the result of every step. | 选中态与忙碌限制的检查结论。出现问题就记录真实返修，不预写「全部通过」。 |
| 85–90 | 同尺寸的旧／新选中态并排，停留后结束。屏幕下方只留 CtrlX 和安装入口提示。 | 说清楚，接着做，亲手验。／Describe it. Keep going. Verify it. | 可辨识的视觉改善；片尾 2 秒静止，适合作为封面候选。 |

### 可直接使用的输入

**04–15 秒，口述给 Codex：**

> 把 CtrlX 的 Model 和 Effort 选中态做清楚，忙碌时也能看清当前选项。先给方案。

**15–25 秒，Workflow 初始任务：**

> 按刚才确认的方案实现。保持 Agent 忙碌时禁止切换的逻辑，让当前选中项仍然清晰。完成相关检查，在私有 iOS 模拟器提供可验收版本。先等我确认体验，再完成当前步骤。本次交付为演示工作区的代码改动和验收结果。

**Review 步骤预设：**

> 评审本次 Model／Effort 选中态修改，重点检查浅色和深色、忙碌状态、不可用选项、模型切换行为。核对实际改动与验证证据，报告问题及未验证项。不要修改代码。按本步骤配置报告完成。

**50–62 秒的反馈候选，以实际效果决定是否使用：**

> 这里的勾选再醒目一点，其余间距保持现在这样。

**70–77 秒：**

> 验收通过，完成当前步骤，交给 Claude Code 评审。

若首版已经满足需求，可将 50–70 秒改成「圈选验收位置 → 发送通过说明 → 检查另一种主题」，缩短成约 75 秒。不要为符合脚本刻意留下缺陷。若评审确有问题，用真实的修复和复评镜头替换部分等待段，保留完整原始素材。

## 3. 特性 GIF 清单

首批优先录 G01–G06。G07 单独安排重启环境；G08 作为日常体验补充。README 首屏只放主视频封面，正文精选 4–6 支，避免所有 GIF 同时播放。

| 编号 | 时长 | 观众看到的价值 | 建议位置 |
| --- | --- | --- | --- |
| G01 | 15 秒 | 说出来的需求，带着当前项目上下文进入草稿 | 上下文语音输入 |
| G02 | 12 秒 | 临时问题 Fork 出去，原来的工作继续 | 快速 Fork |
| G03 | 16 秒 | 先确认完成，再让下一位 Agent 接手 | 可靠 Workflow |
| G04 | 15 秒 | 手机亲手操作模拟器，标注回到原 Agent | 跨设备、跨操作区协作 |
| G05 | 14 秒 | 在同一个工作台检查网页和产物 | Browser、Files |
| G06 | 16 秒 | 从别的 App 唤起 Orbie，把支线分给 Orbiter | Bots |
| G07 | 16 秒 | 重启后找回工作现场，按需继续 | 工作区恢复 |
| G08 | 12 秒 | 常用检查和要求，少打几句话 | 快捷指令、快捷短语 |

### G01：语音先写成草稿

字幕：**把需求说出来，项目背景带上。**／**Dictate with your project in context.**

- **0–2 秒**：iPhone 的 `开发 · Codex` 已显示关于 Model／Effort 的讨论，点麦克风。
- **2–9 秒**：口述「让 Model 和 Effort 的选中项更清楚，忙碌时也要看得见」。屏幕边缘用一行编辑字幕展示口述内容，让无声 GIF 也看得懂。
- **9–12 秒**：再次点麦克风，展示真实草稿中的英文术语；选中或指向相关词即可，不伪造自动纠错对比。
- **12–15 秒**：停留一秒后 Send，保留 Agent 收到原文的画面。

录制条件：使用真机的实际语音路径。如果原始识别已经正确，就展示正确转写；只有实际发生纠错时，才展示前后差异。既有 Mac 私有词库不自动同步到 iPhone，不把 Mac 词库效果剪成 iOS 能力。

### G02：临时 bug，直接 Fork

字幕：**带着已有讨论，开一个支线。**／**Fork a side task with the context so far.**

- **0–2 秒**：Mac 的 Codex 停在已核实、空闲的轮次边界，屏幕上还留着 Model 改动的讨论。
- **2–5 秒**：按 ⌘F，展示原对话和新标签并排；如实际出现 Provider 选择步骤，保留这一操作。
- **5–9 秒**：新标签输入「顺便排查 Files 的上一级目录图标为什么像上传，先给改法」。新 Agent 承接 CtrlX 的背景开始分析。
- **9–12 秒**：焦点回原标签，继续检查 Model；右侧保留支线。结尾停在两个任务互不混淆的画面。

这个片段只让支线分析，不让两个 Agent 同时修改同一目录。另需并行改代码时，打开 **Fork** 并勾选 **In New Worktree**。新 worktree 从 HEAD 创建，源目录未提交的改动留在原目录。Fork 只复制当时已有的对话。

### G03：等待的是明确完成

字幕：**先验收，再交接。**／**Accept the work, then hand it over.**

- **0–4 秒**：Workflow 显示开发与评审两个步骤。Codex 已回复验收说明，开发仍等待明确完成，Reviewer 仍等待上游。
- **4–7 秒**：在原 Codex 标签发「验收通过，完成当前步骤」。
- **7–12 秒**：保留真实完成确认和工作流状态推进，切到 Claude Code，显示它收到评审任务。
- **12–16 秒**：打开步骤详情，展示本次输入或结果；最后停在角色与状态同屏的构图。

录制条件：开发步骤配置为 `When the Agent completes the step`。不把终端停止输出或口头写「完成」当成交接依据。GIF 的重点是实际规则与状态，不需要展示内部命令 UUID。

### G04：人在手机上，验收在 Mac 上

字幕：**手机操作，反馈回原对话。**／**Test on iPhone. Reply to the same agent.**

- **0–3 秒**：真机 Viewer 进入开发标签关联的 Simulator，页面角落标「运行在 Mac 上」。
- **3–6 秒**：显式接管，点 Effort，看到内层演示 App 真正切换面板。
- **6–10 秒**：进入标注，圈选选中项，再点 Add to Input。
- **10–15 秒**：回到 `开发 · Codex`，看到标注附件，补「这里再醒目一点」并 Send。

结尾停在收到图片的正确 Agent，不停在标注工具本身。标注进入草稿，手动发送与交还模拟器控制权是不同操作；后续需要 Agent 继续操作设备时，按实际界面交还控制权。

### G05：网页、文件和终端在一个工作台

字幕：**运行结果，也在手边。**／**Keep the result beside the conversation.**

旁线使用仓库已有的 **CtrlX 官网**，不是额外造一个示例产品。录制前让 Agent 打开官网的本地预览，实际录下从首页到 Download 的浏览过程并保存产物。

- **0–3 秒**：Mac 左侧 Codex 回复带截图／录屏文件入口，右侧 Browser 显示 `localhost` 上的 CtrlX 官网。
- **3–7 秒**：接管网页，点击页内 Download 导航，真实滚动到下载区域；不触发下载安装。
- **7–11 秒**：点 Agent 回复中的录屏文件链接，在 Files 里播放刚才生成的实际视频。
- **11–14 秒**：切回终端，保留 Browser、Files 标签与源码项目的归属。停在「对话 + 产物」分栏。

官网本地入口以启动输出为准，默认配置见 [website/README.md](../website/README.md)。不要把本机 Safari／Chrome 的页面剪成 CtrlX Browser，也不要用测试样片冒充本次产物。

### G06：从 Orbie 分出一个 Orbiter

字幕：**随时找 Orbie，支线交给 Orbiter。**／**Summon Orbie. Give a side task to an Orbiter.**

- **0–3 秒**：正在另一个 Mac App 阅读本次验收说明，按已配置的全局快捷键，打开 Orbie。
- **3–7 秒**：Orbie 中已有本次 Model 修改与验收讨论。展示「按这些讨论，另做一份验收清单」的意图；等待当前回答结束。
- **7–12 秒**：在 **New Orbiter** 表单选择从 Orbie Fork，名称填「选中态验收清单」，确认实际目录并创建。
- **12–16 秒**：在新 Orbiter 发送「整理浅色、深色和忙碌状态的验收清单」，随后切回仍保留主线的 Orbie。

Fork 由用户在来源空闲时操作；不拍成 Orbie 一边回答一边自动 Fork 自己。任务目录、Agent 类型和 Provider 使用实际表单。若要另录预置词库专家，应单独展示明确提供词语、预置任务处理及真实应用结果，不声称自动采集所有对话或定时整理。

### G07：重启后，工作现场回来

字幕：**重启之后，接着做。**／**Pick up your workspace after a restart.**

- **0–4 秒**：展示两个 Agent 标签、一个分栏和 CtrlX 编辑器中未发送的「下一步检查深色模式」。光标短暂停在草稿处。
- **4–7 秒**：拍摄专用演示 Host 的真实重启入口，转场写「重启后 · 等待已省略」。
- **7–12 秒**：CtrlX 打开，标签与布局恢复。使用已验证支持的 CLI 版本，拍到真实恢复的原对话；如果需要 Resume，就保留点击过程。
- **12–16 秒**：重新打开原编辑器草稿，停在仍未发送的文字上。若拍 Workflow 续跑，单独补录用户点击 Continue。

录制条件：启用对应恢复设置；使用允许重启的演示 Host，安排在所有其他素材之后。普通退出／重开 App 只能配「重开 CtrlX」字幕，不能替代系统重启证明。只展示实际恢复的项目，不承诺原样恢复视频播放、模拟器内存或正在执行的工具调用。

### G08：常用检查和要求，一点就执行

字幕：**少打几句话，多推进一步。**／**Less retyping. More progress.**

- **0–4 秒**：在空闲 Codex 标签打开 Commands，选 `/diff`，展示本次选中态差异。
- **4–7 秒**：回到空输入框，打开 Quick Phrases；列表中只保留少量与演示有关的常用要求。
- **7–10 秒**：点「按 KISS 原则修复 Accepted 项，补充必要的回归验证」，拍到实际提交。
- **10–12 秒**：停在 Agent 收到要求的画面，结尾不展示无关日志。

与 G01／G04 区分：这里使用的普通快捷指令和快捷短语会提交，不拍成待确认草稿。先有真实 Accepted 项再使用这句话；若本次没有发现项，改用「检查这次改动的验证结果，列出仍需人工确认的部分」。

## 4. 画面、剪辑与交付

- **先录主线，再补特写。** 按一次真实开发顺序保存原始素材；主片复用 G01、G03、G04 的片段。Fork、官网、Orbie 另录，重启最后录。
- **保留可读性。** 主片 16:9、1080p、30 fps；终端只保留与任务有关的数行，放大到手机横屏也能读。手机镜头用原比例，避免缩成桌面角落的小窗；同步证明结束后即可切近景。
- **让等待有交代。** 构建、推理、登录与设备重启可以剪掉等待，转场标「等待已省略」；不把 90 秒包装成任务实际耗时，不编造 Agent 回复、状态或测试结果。字幕中的能力结论必须有对应实录。
- **每张 GIF 一个结果。** 从可理解的初始状态开始，结尾保留 1–2 秒；硬切循环，不倒放成产品的撤销行为。语音 GIF 用字幕补充口述，无声也能理解。
- **单语导出。** 中英文分别导出，每版同屏只放一种字幕。主片保留独立字幕文件；界面中的实际英文标签无需全部翻译。
- **用演示数据拍摄。** 演示用户名、项目目录和通知干净可公开；录制前移走账号邮箱、配对码、访问密钥及无关任务。正式发片前逐帧检查这些区域。

建议交付命名，录制完成前不往 README 放空链接：

| 产物 | 位置与规格 |
| --- | --- |
| 主视频 | `docs/assets/demo/ctrlx-builds-ctrlx-zh.mp4`、`ctrlx-builds-ctrlx-en.mp4`；90 秒目标，按实际素材允许缩短。 |
| 主视频封面 | `docs/assets/demo/ctrlx-builds-ctrlx-poster.png`；取自实录的工作区与验收画面，标题「用 CtrlX，开发 CtrlX」。 |
| GIF | `01-context-voice` 至 `08-quick-actions`，放在 `docs/assets/demo/`；宽约 960 px、10–15 fps、目标每支不超过 6 MiB。必要时缩短片段，保证关键文字可读。 |
| 可复用母版 | 同名高质量 MP4 及字幕；官网可用视频播放，GitHub 用 GIF 或封面链接。 |
| 原始录制与来源 | 保存在忽略的 `.build-local/product-demo/`，记录 Host／Viewer／CLI 版本、源码 commit、复现补丁、录制日期及所用构建；不提交整段私人屏幕录制。 |

Mac 工作台与 iPhone 真机分别录屏。CtrlX 的 Browser／Simulator 录屏用于其中的页面或设备内容，不能代替整个工作台录制；模拟器内置录屏每段最长 60 秒，应按镜头取片段。实际操作时沿用仓库的隔离 App、私有设备和来源权限规则。

## 5. 发布前核对依据

| 脚本内容 | 当前参考 |
| --- | --- |
| 选中态与真实历史案例 | [iOS model controls](terminal-quick-actions.md#ios-model-controls)，历史提交 `b4a656a0` |
| 语音草稿、快捷指令与短语 | [Quick actions](terminal-quick-actions.md)，尤其是 [语音输入](terminal-quick-actions.md#context-aware-voice-input) |
| Fork 与 worktree 边界 | [Fork a native Agent conversation](services-reference.md#fork-a-native-agent-conversation-macios) |
| 明确完成与人工验收 | [多轮讨论与步骤完成](multi-agent-design.md#多轮讨论与步骤完成) |
| Orbie 的 UI Fork 与新建 | [Panel, queries and navigation](services-reference.md#panel-queries-and-navigation) |
| Simulator 接管、标注与录屏 | [Agent iOS design](agent-simulator-design.md) |
| Browser、Files 及产物打开 | [Browser](agent-browser.md)、[Files](file-browser.md) |
| 系统重启与 App 重开的区别 | [Workspace recovery](workspace-recovery-design.md) |

脚本不展示规划中的跨用户 Room、跨 Host Workflow、Android Viewer、自动 Dreaming。若录制版本的入口或能力变化，先修改对应分镜，再拍摄。
