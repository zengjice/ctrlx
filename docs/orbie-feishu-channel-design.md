# 用飞书 Channel SDK 接入 CtrlX Orbie

实现方案 · 基于 CtrlX `4e6b4689` 开发 · 本次工作流已接入首版，验证范围见第 8 节

**在 Mac Host 上运行飞书官方 `@larksuite/channel`，把已绑定用户的私聊交给现有 Orbie 主会话。** 飞书负责收发，CtrlX 负责会话选择、提示词、执行、委派和结果确认。Mac、iOS、飞书可以接着同一段对话工作。

最快的验证路径是用已有飞书自建应用、开发机上的 Node.js 和一个已经就绪的 Orbie，先跑通一条私聊和一次文本回复。首版再加入扫码配置、状态卡片和断线恢复。无需部署公网回调服务，也无需改动 Relay、iOS 或各 Agent 插件。

## 1. 用户能做什么

例如，用户在飞书私聊机器人，发送「找出昨天修复笔记状态的会话，委派原 Agent 补一条回归测试」。

1. Mac 上的 Orbie 聊天中出现同一条请求，原来没发出的面板草稿仍保留。
2. 飞书在原消息下回复一张卡片，先显示「CtrlX 已接收」，确认运行后显示「Orbie 处理中」。
3. Orbie 找到原会话并发出委派。卡片显示 Orbie 的回复和「已委派 1 项，仍有 1 项进行中」。子任务需要确认时，提示用户回到 CtrlX 处理。
4. 子任务结束后更新原卡片中的委派结果。用户可以在 Mac 或 iOS 打开同一条请求查看完整记录，或在 Orbie 空闲后从飞书继续提问。

| 需求 | 首版行为 |
| --- | --- |
| 使用条件 | 一台 Mac、一个专用飞书应用、一位绑定用户、一个 Orbie 主会话。Mac 需要在线并运行 CtrlX |
| 连续对话 | 发送普通文本。上下文与 Mac、iOS 共享，引用消息不会创建分支或切换 Agent |
| 查看进度和结果 | 一条请求对应一张卡片，展示阶段、耗时、最终答复和委派状态。卡片不可用时改用纯文本 |
| 查询状态 | 引用机器人卡片或原请求发送 `/status`。不带引用时只查本次绑定最近一条飞书请求 |
| 停止等待 | 引用具体请求或卡片发送 `/stop`，仅结束 CtrlX 对这条请求的等待。底层 Agent 和已委派的任务可能继续运行 |
| 需要人工参与 | 提示回到 CtrlX 回答或审批。首版不把聊天文字、表情或按钮当作终端按键或批准操作 |

首版不开放群聊、多用户、文件传输、逐 token 输出、远程终端、会话重置或直接选择 Orbiter。若需要新建任务、查找旧工作或继续其他 Agent 的工作，用户直接用自然语言告诉 Orbie，沿用[已有委派机制](orbie-work-context-and-delegation.md)。

## 2. 连接点为什么选在 Orbie 聊天层

飞书入口要与 [iOS Orbie 聊天](v3.1.0/orbie/IOS_CHAT.md) 具有相同的发送语义。三层现有行为决定了接入点。

| 现有实现 | 需要保留的行为 |
| --- | --- |
| [OrbieStore](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbieStore.swift) | 在 Orbie 专用工作目录维护 `AGENTS.md`、`CLAUDE.md` 等角色指令。复用已创建的会话，避免在飞书端复制一份角色模板或每轮重复拼接 |
| [OrbieService.send](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbieService.swift) 与 [AgentMessage](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentMessageStore.swift) | 核对实例和输入占用，去重后保存消息，保留面板草稿。Host 构造提示词并附加 `[CtrlX message: <UUID>]`。飞书只提交正文，省略 Mac 从特定项目唤起 Orbie 时才有的来源信息 |
| [OrbieQueryService](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbieQueryService.swift) 与 [OrbieDelegationMonitor](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbieDelegationMonitor.swift) | 继续由真实 Orbie 进程使用受认证的查询、委派能力，按父请求关联结果。飞书进程没有代替 Orbie 操作其他 Agent 的权限 |

因此选择直接引入[官方 Channel SDK](https://github.com/larksuite/channel-sdk-node/blob/main/README.zh.md)。[Botmux Remote Runner](https://github.com/deepcoldy/botmux/blob/master/docs/remote-runner.md) 适合在需要复用它的多平台路由时评估。当前仅需飞书，接入 Runner 还要把它的启动、恢复和取消语义映射到已有的 Orbie 会话。首版省去这层适配，也不启动另一份 Codex、Claude 或其他 CLI，不向 tmux 直接写入文本。

## 3. 运行架构

```mermaid
flowchart TB
    F["绑定用户的飞书私聊"] <-->|"长连接接收 · API 回传"| N
    N["Mac 上的 Node.js 子进程 · @larksuite/channel"]
    subgraph Host["CtrlX Mac Host"]
        B["飞书接入服务"]
        C["现有 Orbie 聊天入口"]
        O["Orbie 主会话"]
        S["消息存储与委派报告"]
        B -->|"校验并提交"| C --> O --> S
        S -->|"按原请求 ID 读取"| B
    end
    N <-->|"私有管道"| B
    V["Mac / iOS 聊天"] <--> C
```

**Mac Host** 在设置中提供「Orbie → 飞书」，默认关闭。新增一个接入服务管理绑定、请求映射、结果订阅和子进程生命周期。复用 [ManageOrbieChat](../CtrlxPackage/Sources/CtrlxNetworking/Models/OrbieChat.swift) 与 [AppCoordinator.handleOrbieChat](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+OrbieChat.swift) 的主会话路径。Host 自己构造操作，固定 `OrbieChatWire.mainConversation`（`orbie`）。仅在 Host 内部读取快照和回执。

**Node.js 子进程** 用 TypeScript 封装 SDK。通过 `createLarkChannel` 建立 WebSocket 长连接，用 `on('message')` 接收消息，用 `send`、`updateCard` 回传。它只接收这条请求允许展示的结果，不读取 CtrlX 数据库、终端或完整会话。它不注册为 Agent 插件，也不需要配对成 Viewer。

**进程通信** 采用 Host 创建的私有管道，每行一个带协议版本和关联 ID 的 JSON 对象。首版不新开 HTTP、Unix socket 或通用 CLI。下表是拟新增的内部协议，SDK 字段以[官方类型定义](https://github.com/larksuite/channel-sdk-node/blob/main/src/types.ts)为准。

| 方向 | 消息 | 必要信息 |
| --- | --- | --- |
| Host → 子进程 | `register` / `connect` / `disconnect` | 扫码或连接参数、绑定代次、允许的用户。凭据仅经私有管道传入 |
| 子进程 → Host | `qr` / `registered` / `connection` | 临时授权 URL 与有效期、注册返回的应用凭据、连接状态或脱敏错误 |
| 子进程 → Host | `inbound` | 绑定代次、`messageId`、`chatId`、`chatType`、`senderId`、`senderType`、`createTime`、正文类型、正文、是否附带资源、可选 `replyToMessageId` |
| Host → 子进程 | `deliver` | 绑定代次、原私聊与原消息 ID、可选卡片 ID、更新序号、允许展示的状态及文本 |
| 子进程 → Host | `deliveryResult` | 对应的更新序号、飞书返回的消息 ID 或明确失败、结果未知 |

Host 以自己启动的连接确定应用身份。拒绝旧连接、超长帧、未知版本和越权操作。标准输出只承载协议，SDK 日志经脱敏后走标准错误。子进程不得传入任意 `ManageOrbieChat`、命令、路径或目标 Agent。

## 4. 首次连接与权限

**应用授权和个人绑定分两步完成。** 扫码取得的是应用凭据，能给机器人发消息的人仍可能有多个。启用前应告知用户，绑定账号可以通过 Orbie 操作本机工作区，答复可能包含已有项目和会话信息。飞书会接收这些内容，该链路不享有 CtrlX 配对设备之间的端到端加密。

### 4.1 配置专用应用

1. 在 Mac 确认已启用并创建 Orbie。开发验证可手动填写飞书自建应用的 App ID、App Secret。首版使用 SDK 的 [`registerApp`](https://github.com/larksuite/channel-sdk-node/blob/main/README.zh.md) 展示 `onQRCodeReady` 返回的授权地址和有效期，完成后接收 `client_id`、`client_secret`。过期、取消或管理员禁止注册时给出重新扫码或使用已有应用的入口。
2. 启用机器人能力，限制可用范围，检查租户审批及发布状态。选择[长连接订阅事件](https://open.feishu.cn/document/ukTMukTMukTM/uYDNxYjL2QTM24iN0EjN/event-subscription-configure-)，只订阅 [`im.message.receive_v1`](https://open.feishu.cn/document/server-docs/im-v1/message/events/receive)。一个应用只让这一台 Host 消费，避免与其他机器人服务争用消息。
3. 先验证读取机器人单聊 `im:message.p2p_msg:readonly` 和以应用身份发送 `im:message:send_as_bot`。按[回复消息](https://open.feishu.cn/document/server-docs/im-v1/message/reply)和[更新卡片](https://open.feishu.cn/document/server-docs/im-v1/message-card/patch)接口分别实测，确有需要再申请 `im:message:update`。不申请群历史、通讯录或文件读取权限。
4. App Secret 保存到 Mac 钥匙串。注册及连接过程中禁止记录二维码、授权码、凭据、原始事件或对话正文，禁止经命令行参数、环境变量或仓库配置传递密钥。设置页分别显示连接状态、绑定状态和 Orbie 是否可用，不能仅凭 WebSocket 已连通就宣告接入成功。

### 4.2 绑定唯一的私聊

- 用户在 Mac 主动点「绑定」，Host 生成短期、随机、一次性配对码。用户向机器人私聊发送 `/pair <配对码>`，在 Mac 核对候选账号并确认。配对期间只处理这一条控制命令，限制尝试次数。未知用户发来的第一句话不会获得权限，配对码不会进 Orbie 历史。
- Host 保存 `hostID + appID + ownerOpenID + chatID`、绑定开始时间和随机绑定代次。绑定后以 `policy.dmMode = 'allowlist'` 和 `dmAllowlist = [ownerOpenID]` 建立连接。SDK 支持多种发送者 ID，首版只接受能确认是该应用下 `open_id` 的发送者，缺失时拒绝。
- 子进程和 Host 都要求 `chatType == 'p2p'`、`senderType == 'user'`，校验绑定用户、私聊和当前连接。屏蔽群聊、机器人回声、系统消息和身份不明的事件。无权用户不获得任何会话状态。每次回传再次校验绑定，只发往记录中的原私聊。
- 关闭入口立即停止接收、断开连接并取消待推送内容，保留 Orbie 自身的工作。解绑再删除本机凭据和绑定数据。换人、换应用或重绑时更换代次，旧请求、旧卡片和离线积压事件不得转交新用户。已经送到飞书的内容不会随解绑自动删除。

## 5. 从一条飞书消息到一个 Orbie 请求

### 5.1 入站与提交

1. **先校验来源，再识别指令。** 按 [SDK 入站配置](https://github.com/larksuite/channel-sdk-node/blob/main/src/types.ts) 保留串行处理，设置 `safety.chatQueue.mergeWhileBusy = false` 和 `safety.batch.text.maxMessages = 1`，避免合并不同请求。只接收有效时间窗内非空、无附带资源的纯文本，按 `OrbieChatWire.maximumInputBytes` 限制为 32,000 个 UTF-8 字节。超限时提示缩短，不能拆成多个任务。配对、查询和停止命令由接入服务处理，普通消息只提交本次用户输入，引用关系不展开成指令。
2. **先查重，再判断是否忙。** Host 用 `(hostID, appID, chatID, messageId)` 区分请求。重复投递只查已有结果，正文摘要或发送者不一致则拒绝。同样的文字搭配不同消息 ID 是两次独立请求。对 `/stop` 等控制消息也要去重。
3. **由 Host 固定目标。** 读取主会话 `.snapshot`，检查启用、创建、实例和可发送状态。忙碌、终端有未发输入、等待审批、恢复中或上一次提交未确认时，记录本次拒绝并明确回复「未发送」及原因。首版不排队，不清空草稿，不自动创建或切换会话。
4. **持久化后提交。** 先保存飞书消息与新生成的 CtrlX UUID、当前绑定和目标会话的对应关系。保存失败则不发送。Host 构造下方现有请求并交给 `handleOrbieChat`。由 `OrbieService.send` 最终复核当前实例、目录和输入占用，防止快照后 Mac 或 iOS 同时发送，或 Orbie 被重建。
5. **确认接收后异步跟踪。** 核对返回的 `acceptedMessageID` 和 `acceptedMessageFailed`。飞书事件处理不等待 Agent 的整个回合，后续 `/status` 仍可处理。若发送中断或响应丢失，按相同 UUID 查询 `.receipt` 并核对消息，不能用新 UUID 重发。

```swift
// Host 内部构造示意。hostID、creationID 和 instance 均取自已验证的主会话快照。
let request = ManageOrbieChat(
    .send(conversationID: OrbieChatWire.mainConversation, id: ctrlxMessageID, text: text),
    expectedHostID: hostID,
    expectedCreationID: creationID,
    expectedInstance: instance
)
```

### 5.2 按原请求找回复

`.receipt` 只能证明 Host 查到了这条记录及其失败标志。主会话默认每页只有 3 条消息，期间 Mac、iOS 可能插入其他请求。读取「最后一条回答」会串到别的任务。

- 订阅 [AgentMessageStore.changes()](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentMessageStore.swift)，启动、重连、状态变化和手动查询时按待跟踪 UUID 重新读取。通知可合并，只用来触发刷新。另观察实例的 `awaitingHuman` 变化，只有能关联到本次请求才提示。
- 在 Host 核验当前主会话仍包含该 UUID，调用 `page(ids, endingAt: id, limit: 1)` 取得带 `delegationReports` 的消息，核对返回 ID。复用 [AgentMessagePresentation](../CtrlxPackage/Sources/CtrlxServerFeature/Models/AgentMessagePresentation.swift) 的回答展示逻辑。只取当前请求允许回传的字段，不下发整页快照。
- 仅跟踪 Host 已明确关联的重试或汇总。重试复用 `verifiedRetry(of:)` 验证双向关联、会话和原文。汇总核对 `delegationSummaryID` 与 `summaryOf`，同时核验会话归属。保留原卡片，不在飞书侧自行发起重试或要求总结。
- `/status` 和 `/stop` 用 `replyToMessageId` 反查本次绑定的原消息或卡片。指定了无效引用就拒绝，绝不回退到最新任务。`/stop` 还要复核目标 Host、创建记录、实例及消息仍在等待，才调用 `.stop`，并重读实际状态。遵循 [stopWaiting](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentInteraction/AgentMessageService.swift) 语义，已完成的请求不能改写成已停止。

### 5.3 卡片展示与更新

| 来自 CtrlX 的证据 | 飞书展示 | 后续动作 |
| --- | --- | --- |
| 已有对应记录，状态为 `pending`、`writing` 或 `awaitingAcceptance` | CtrlX 已接收，等待 Agent 确认 | 继续观察，不宣称已经执行 |
| `running` | Orbie 处理中 | 只展示阶段和耗时，不转发终端内容或工具参数 |
| 本次请求或其委派等待人工操作 | 需要你在 CtrlX 中回答或审批 | 等待 Host 确认恢复，禁止自动批准 |
| `uncertain` 或发送后无法核实回执 | 结果未确认，请在 CtrlX 查看 | 保留关联并重新核对，不能当成失败后自动重发 |
| `succeeded` 且有可展示答复 | Orbie 已回复，附正文 | 若仍有委派，单独列出进行中、已结束和需关注的数量 |
| `failed`、认证失败或缺少可验证的答复 | 分别提示失败、需登录或未取得答复 | 仅显示安全的原因及操作建议。Host 已开始恢复时展示恢复进度 |
| `cancelled` | 已停止等待，Agent 可能仍在运行 | 停止本次推送，不声称终端任务已经中止 |

按[委派报告](../CtrlxPackage/Sources/CtrlxServerFeature/Services/OrbieDelegation.swift)中的 `finished`、`attention`、`waitingOn` 区分结束和需要处理。父请求先完成时继续跟踪子任务，存在已关联的汇总时等待汇总，只有全部结果都已确认才能显示全部完成。未产生汇总时只报告已确认的委派状态，完整子任务记录留在 CtrlX。

首次用 `channel.send(chatId, { card }, { replyTo: messageId })` 回复原消息，把返回的飞书消息 ID 保存为 `cardID`。之后用 `channel.updateCard(cardID, card)` 串行更新同一张卡片，合并密集变化，忽略过期序号。最终答复不受普通进度节流影响。采用固定模板和纯文本字段，禁止将模型输出作为卡片 JSON、操作按钮或可执行链接。过长的答复展示有明确截断标记的预览，引导回 CtrlX 看全文。

新登记的 Orbie 请求保存明确的计时起点，包含等待原生确认、人工处理、自动恢复、委派与汇总的时间。进行中显示「已用时」，Host 首次确认本次等待结束时保存时间并显示「等待耗时」。这是本次请求的等待时间，结束后不会因卡片发送退避、重启或 `/status` 查询而继续增加。旧映射没有计时起点时保留原展示，无论投递是否结束、是否限流或是否收到回执，均不补造耗时，也不定时刷新时间。时间信息放在正文首行之后，长回复截断时仍可见。

普通进度更新共用每 3 秒一次的限制，仅耗时变化时每 15 秒更新一次。系统时间回拨使进度基准位于未来时，允许一次更新，并以当前时间重新建立普通节流基准，不等待系统时间追平。更新正在发送时合并后续变化，下次刷新读取最新状态。最终答复跳过普通进度间隔，仍遵守服务端 `Retry-After` 及结果未知时的防重发规则。时间更新只修改已有卡片，纯文本降级模式不定时补发进度。`/status` 和 `/stop` 的显式回复使用原请求的时间记录，不受普通进度间隔影响。

## 6. 重复投递、断线与恢复

接入服务在 Mac 本地独立保存少量映射元数据，不更改 Orbie 消息格式。由单个 Swift actor 串行完成登记和状态更新。网络等待期间也要能识别已登记且正在提交的请求。

| 记录 | 内容与用途 |
| --- | --- |
| 来源 | 绑定代次、来源应用、私聊、发送者、飞书消息 ID、创建时间、正文摘要。用于去重和检查引用归属 |
| CtrlX 请求 | 生成的 UUID、Host、创建记录与会话标识、提交状态。用于重启后按原 ID 核对 |
| 飞书投递 | 卡片 ID、最后确认的更新序号、投递状态。用于重新渲染当前结果，独立于 Agent 执行状态 |

接入服务不另存正文和答复，需要展示时读取既有 Orbie 历史。可继续跟踪的未结束请求保留映射，已结束、拒绝、主动取消推送及无法安全补发的未知投递记录从接收起保留 7 天。未知创建结果停止自动轮询，在窗口内保留显式查询与去重能力，过期只删除渠道映射。首次接收的事件只允许最近 5 分钟且不得早于本次绑定或重新启用时间，避免清理映射后又执行陈旧指令。

| 故障 | 处理方式 |
| --- | --- |
| 同一事件并发到达、SDK 重连重放 | 原子登记，第一次使用稳定 UUID。重复事件只查记录，已拒绝的请求也不会在空闲后自动执行 |
| 保存映射后崩溃，或已提交但没收到响应 | 重启后先核对主会话归属、`.receipt` 和原消息。匹配则继续观察。无法确认是否写入时提示人工核对，禁止自动重投 |
| Orbie 被重建、绑定被撤销、消息被移除 | 停止关联和外发，不能把旧请求迁移到新会话或改查另一条消息 |
| 卡片明确发送失败或无更新权限 | 切换到纯文本模式，在同一私聊发送一次最终答复。创建消息的结果未知时不自动补发，包括从已有卡片降级的文本，允许用 `/status` 查询 |
| 更新限流、网络超时 | 对已知卡片 ID 退避并刷新最新状态。失败只影响飞书投递，绝不触发第二次 Agent 执行 |
| Mac 睡眠、CtrlX 退出、子进程异常 | 离线期间不承诺收到新指令。恢复后重新检查绑定和已登记请求，刷新当前结果，不批量播放历史进度 |

SDK 在子进程内处理长连接重连。Host 在子进程退出或管道发送失败后按退避策略重启，避免同一应用同时启动多份连接。收到当前连接代次的 SDK 连接确认后才开始自动读取和投递，断线及 SDK 重连期间暂停。管道确认未写入任何字节的失败保留重试资格，部分写入及无法确认的创建结果继续阻止自动重发。连续失败时暂停并在设置中给出原因。用户关闭功能后不自动重启。关闭前已经发出的网络请求可能仍会送达。

## 7. 实施顺序与验收

| 交付点 | 最小改动 | 通过条件 |
| --- | --- | --- |
| 私聊验证 | 使用专用测试应用、预先核实的本人 ID 和私聊 ID、开发机 Node.js。实现收发文本、私有管道、Host 提交、去重和按 ID 读取答复 | 一条私聊在现有 Orbie 面板只出现一次。能通过 Orbie 找到已有工作并完成一次明确委派，飞书收到原请求的结果 |
| 首版体验 | Mac 设置、扫码与绑定、钥匙串、状态卡片、`/status`、`/stop`、重启恢复和解绑 | 新用户无需命令行配置。连接、断开、换绑和以下异常场景均有明确反馈 |
| 发行准备 | 根据 [SDK 包声明](https://github.com/larksuite/channel-sdk-node/blob/main/package.json) 选择受支持的 Node.js LTS，锁定 SDK 与依赖，随 Mac App 打包并签名运行时和脚本 | 在没有安装 Node.js 的干净 Mac 上验证启动、升级、签名和公证。运行时无需下载代码，关闭后原有 Orbie 工作流不受影响 |

优先扩展现有 [OrbieChatHostTests](../CtrlxPackage/Tests/CtrlxServerFeatureTests/OrbieChatHostTests.swift) 和 [OrbieDelegationTests](../CtrlxPackage/Tests/CtrlxServerFeatureTests/OrbieDelegationTests.swift) 的场景。接入服务使用模拟飞书收发端与隔离的 Host 存储，SDK 适配层再单独验证事件归一化和卡片调用。

| 必测场景 | 判定标准 |
| --- | --- |
| 主会话与提示词 | 原生会话未更换，用户正文不含额外渠道指令。Host 添加一次真实消息标记，角色文件及 Mac 面板草稿保留，委派能关联到该请求 |
| 绑定与权限 | 群聊、机器人、非本人、缺失身份、过期配对码、旧代次、伪造引用均不能读写会话。解绑时仍在执行的任务不会推送给新用户 |
| 并发与输入边界 | 两条快速消息没有被合并。与 Mac 同时发送、存在终端草稿、重建会话及超出 32,000 字节时，未获准的输入不会写入终端 |
| 恢复与去重 | 同一事件重复到达、提交后丢回执、Host 重启、卡片更新失败，原生提交次数均不超过一次。未确认结果不会展示为成功 |
| 防止串答 | 提交后插入超过一页的其他端消息，卡片仍只显示本次回复。父请求先结束、子任务失败或需要审批时状态正确 |
| 控制命令 | 无引用的 `/stop`、引用别人的消息或引用已结束请求均不影响当前工作。合法停止只结束对应等待，`/status` 不会返回其他端历史 |
| 真实环境 | 用隔离签名的 Mac App、专用飞书测试应用和测试 Orbie，验证扫码、私聊、卡片更新、长答复、睡眠唤醒与解绑。检查日志不含凭据或消息正文 |

首版上线以真实环境验收为准。若租户不允许扫码创建应用，保留已有应用接入方式。若需要群聊或多人协作，先设计独立的会话与工作区权限边界，避免把个人 Orbie 历史暴露给其他成员。

## 8. 首版实现与使用

Mac 设置新增「Orbie · Feishu」，可以扫码注册或填写已有应用凭据。连接后向机器人私聊发送设置页的一次性配对命令，再在 Mac 确认账号。完成绑定后，普通文本进入当前 Orbie 主会话，卡片跟踪原请求与已关联的委派。权限、忙碌或身份校验不通过时不会向 Agent 写入。

Mac 需要预先启用并创建 Orbie。飞书应用需要开放单聊收发与相应卡片权限，遵守租户的应用审批及可见范围设置。Mac 退出或离线时不保证接收新任务。断线恢复后会核对绑定并刷新已登记请求，入站消息仍受五分钟时效与绑定检查约束。

运行时构建使用 `bash scripts/build-feishu-channel.sh`，产物包含锁定的 SDK 0.7.1、Node.js 24.24.0、完整许可文本和源码指纹。Mac 本地打包与发行脚本会调用该构建，Xcode 的独立嵌入阶段核对产物，随后按当前 App 签名身份签名 Node.js。运行时以 `--jitless` 禁用 JIT，不要求用户安装 Node.js 或授予 Node JIT 签名权限。构建校验与嵌入重签后均按 Host 的真实参数离线启动 `channel.cjs`，发送 EOF 并等待正常退出；失败时阻止嵌入产物替换。省略 `--jitless` 的 Node 启动不代表 Host 通道的启动行为。直接从 Xcode 开发时也应先执行该脚本。未构建时设置页会报告运行时缺失。

请求映射保存在 Host 状态目录的 `orbie/feishu.json`，应用凭据使用现有 `SecretsService` 存入钥匙串。默认关闭接入，关闭时停止接收和推送，解绑清除本机绑定与凭据。长连接由 SDK 重连，子进程意外退出时最多尝试恢复三次，失败后可在设置中手动重连。

对应实现位于 [Host 协调器](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator+Feishu.swift)、[接入服务](../CtrlxPackage/Sources/CtrlxServerFeature/Services/Feishu/FeishuService.swift)、[设置页](../CtrlxPackage/Sources/CtrlxServerFeature/Views/FeishuSettingsView.swift) 和 [SDK 适配层](../integrations/feishu-channel/src/channel.ts)。执行结果未确认时不会自动重投，首次卡片投递结果未知时可在飞书使用 `/status` 查询。明确的卡片格式或权限错误会切换到纯文本，在任务结束时发送答复。

实现验证使用隔离存储、现有 Orbie 交接服务与模拟飞书发送端，覆盖权限、重复事件、原始提示词、草稿保护、跨页回复、停止等待、解绑、回执未知和持久化失败。SDK 侧另验证卡片纯文本、更新顺序与投递异常。真实租户扫码、实际飞书收发、睡眠唤醒和公证分发仍需使用专用测试应用验收，尚无本次真实端到端通过的证据。

本次已执行的验证包含以下结果。

| 检查 | 结果 |
| --- | --- |
| `./scripts/unit-tests.sh -- --filter 'FeishuTests\|OrbieChatHostTests\|OrbieDelegationTests\|SettingsSearchTests' --no-parallel` | 4 个测试组、28 项测试通过，其中新增飞书测试 5 项 |
| `npm test --prefix integrations/feishu-channel` | SDK 适配层 5 项测试通过 |
| `python3 -B scripts/tests/test_feishu_runtime.py` | 构建完整性、源码指纹、缺失产物和 Xcode 阶段标识检查共 4 项通过 |
| Mac Debug workspace 构建 | 关闭 App 签名的编译验证通过，实际执行飞书嵌入阶段 |
| 嵌入的运行时 | Node.js 签名、全部运行时文件哈希及禁用 JIT 的离线启动验证通过 |
| 静态检查 | SwiftFormat、品牌边界、技术边界、Git 差异空白和文档引用检查通过 |

上述编译检查不代表已完成 App 签名、公证、安装或真实飞书端到端验收。

重连互斥保护完成后，另行重跑 `FeishuTests`，5 项测试全部通过。

## 9. 第 1 轮审查修复

父项、已验证重试和汇总的核验集中在 [FeishuMessageSnapshot](../CtrlxPackage/Sources/CtrlxServerFeature/Services/Feishu/FeishuMessageSnapshot.swift)，通过同一个消息存储 actor 同步读取，避免跨读取窗口提前结束跟踪。

| 原编号 | 修复内容 | 回归覆盖 |
| --- | --- | --- |
| P1-1 | 在消息存储的同一次读取中核验委派与汇总，等待预留和写入。汇总已被明确标记为无法确认时给出失败提示 | 子任务结束但尚未预留汇总、已预留但未写入、汇总完成、汇总未能创建 |
| P1-2 | 用已验证重试消息的委派、汇总 ID 和父项关系读取结果，保留原飞书来源映射 | 重试后子任务仍运行、重试汇总完成、伪造重试关联被拒绝 |
| P1-3 | 同时识别 SDK 错误码和原始 HTTP 拒绝，仅明确拒绝才降级发送文本 | 锁定 SDK 的真实更新路径分别抛出 400、403，最终文本只发送一次 |
| P2-4 | 区分恢复进行中和缺少有效重试的已结束状态，覆盖父项及汇总 | restarting、resending 仍等待，failed、interrupted、completed 缺少有效重试时报告未确认 |
| P2-5 | 已绑定后的 `/pair` 仍由接入服务作为控制命令消费 | 带参数、无参数及含空白的配对命令不写入 Agent，普通文本正常提交 |
| P2-6 | 子进程报告本次实际执行的创建或更新操作。未知的创建结果持久化阻止自动补发 | 已处于文本模式、本次刚降级文本、保留旧卡片 ID、刷新与重启后的去重 |
| P2-7 | 持久化重试时间和失败次数，轮询及变化通知共用退避检查 | 限流与已知卡片更新的未知回执，在期限前不重试，重连保留期限，期限后恢复更新 |
| P2-8 | 主动关闭时持久化取消旧请求的自动推送，保留查询与去重记录，异常断线不取消 | 关闭期间完成、重新启用及重启不补发旧结果，显式查询和新任务正常工作 |

限流识别覆盖 HTTP 429，以及官方列出的通用限流码 99991400 和消息流控码 230020。优先使用服务端 `Retry-After`，并使用有上限的指数退避。业务码判断以[通用错误码](https://open.feishu.cn/document/server-docs/api-call-guide/generic-error-code)和[消息常见问题](https://open.feishu.cn/document/uAjLw4CM/ukTMukTMukTM/reference/im-v1/guide/faq)为依据，避免将这些拒绝误判为权限或格式错误后立刻重发。

修复验证采用隔离消息存储、实际 Orbie 聊天读取逻辑与模拟飞书收发端。仍未使用真实飞书租户进行收发验收。

本轮修复后的定向 Swift 回归为 4 个测试组、32 项测试全部通过。SDK 适配层 10 项测试、运行时构建工具 4 项测试均通过。

本轮修复后的 Mac Debug workspace 编译通过，App 签名关闭，仅作为编译验证。

## 10. 第 2 轮审查修复

| 原编号 | 修复内容 | 回归覆盖 |
| --- | --- | --- |
| P1-9 | 原生认证失败持久化时同步登记恢复资格检查，主会话也等待完成回调。飞书在资格检查、恢复及已验证重试之间继续跟踪原卡片 | 原生失败与已验证回复中的认证失败；暂停资格检查后恢复成功、不符合资格、重启失败；正常回复仍及时结束 |
| P1-10 | 投递前只将可能创建消息的操作标为结果未知。已有卡片的非最终进度更新以及文本模式的非最终空操作允许在重启后继续 | 进度更新丢失整个回执事件，离线完成后更新原卡片；最终投递和降级文本的未知结果仍阻止重发 |
| P2-7 | 在 SDK 的公开消息 API 边界统一识别限流，向 SDK 抛出明确的 `rate_limited`，保留原始响应供 Host 读取退避期限 | 实际 SDK 卡片和文本发送，230020、99991400 的异常及业务拒绝响应均不立即转为 create；正常回复及真实引用失效回退保留 |
| P2-11 | 20,000 字节预览预算包含截断提示，按完整字符取前缀。适配层也拒绝超限输入，确保一次文本投递不被 SDK 拆段 | ASCII、中文、emoji、组合字符与短文本边界；实际 SDK 长预览只调用一次文本发送 |
| P2-12 | 无法安全补发的未知结果停止自动历史读取。启动及定时刷新清理超过七天的结束、取消或未知投递映射，近期记录仍可显式查询 | 连续六次刷新无历史读取或投递；无需新入站消息即可在启动或轮询时过期；保留原生历史及仍在跟踪的正常请求 |

上述处理只改变飞书推送与映射保留，不会重新提交原生请求或终止 Agent。无法确认的创建结果在七天查询窗口内使用 `/status`，过期后在 CtrlX 查看原生历史。

本轮定向 Swift 回归覆盖 `FeishuTests`、`FeishuDelegationTests`、`AgentMessageAutoResumeTests`、`OrbieChatHostTests` 和 `OrbieDelegationTests`，5 个测试组、53 项测试全部通过。SDK 适配层 14 项测试、运行时构建工具 4 项测试、TypeScript 构建、SwiftFormat、品牌边界、技术边界及 Git 差异检查通过。测试使用实际 SDK 发送逻辑与模拟底层 API，不连接真实飞书租户。

本轮 Mac Debug workspace 编译及飞书资源嵌入通过，App 签名关闭。嵌入产物与本次运行时源码记录一致，文件哈希、Node 签名以及禁用 JIT 的离线 EOF 启动检查通过。未安装或启动 App，真实租户收发与发行验收仍待执行。

## 11. 第 3 轮审查修复

P1-10 的剩余路径来自连接命令写入与 SDK 连接确认之间的窗口，以及子进程退出后仍在运行的刷新任务。Host 新增独立的连接就绪判断，在当前 SDK 连接确认后启动跟踪并刷新最新结果。退出、断开或 SDK 重连时暂停读取和投递，旧连接代次的事件不能恢复推送。

发送接口区分首字节写入前失败与发送结果未知。前者清除本次未执行投递的未知标记并等待重连，后者保留原有防重复发送保护。持久化期间发生断线或更换连接也会在实际写入前重新检查，确认未发送的旧尝试不会阻断后续投递。异常退出和发送失败共用既有退避重启，避免为同一次断线重复安排重启。

回归用例覆盖以下路径。

- 子进程退出及 SDK 重连期间完成任务，重连确认前不读取历史或尝试投递，恢复后原卡片只更新一次最终答复。
- 任务在重连成功后完成，原卡片正常更新。
- Host 重启时任务已完成，首次 SDK 连接失败，第二次成功后仍更新原卡片。
- 确定未写入与结果未知分别跨 Host 重启验证，只有前者允许补发。
- 实际管道服务没有运行子进程时报告确定未写入，原有进度回执恢复、未知文本去重、退避、主动关闭和委派测试继续保留。

本轮最终定向 Swift 回归为 5 个测试组、57 项测试通过，包含本轮新增的断线恢复用例。SDK 14 项测试、TypeScript 构建、运行时工具 4 项测试、运行时完整性核验及品牌和技术边界检查通过。测试使用隔离存储、实际 Orbie 读取与原生事件验证逻辑、可控的子进程事件流和模拟发送端，未连接真实飞书租户。

本轮 Mac Debug workspace 编译及飞书资源嵌入通过，App 签名关闭，仅作编译验证。SwiftFormat、Git 差异空白及文档本地链接检查通过。真实租户收发、签名安装及发行验收仍待执行。

## 12. 首版功能细节补齐

卡片新增「已用时」及结束后的「等待耗时」，秒、分、小时自动换算。时间放在阶段标题之后，长回复预览仍保留时间。自动恢复、委派与汇总复用原飞书请求的起点，不随重试重新计时。

本地映射新增可选的计时起点、进度更新时间和首次确认结束时间，兼容旧映射。结束时间先于投递持久化，飞书限流退避、回执未知、重启及手动查询均不会延长已经确认的耗时。缺少计时起点的旧请求不补造时间记录。

普通进度每 3 秒最多投递一次，仅时间变化的更新间隔为 15 秒；变化合并后读取最新状态。最终答复跳过这两种普通间隔，继续遵守服务端退避及未知创建结果的去重。纯文本模式不发送定时进度，显式 `/status`、`/stop` 则返回对应原请求的时间信息。

本轮定向 Swift 测试为 6 个测试组、64 项通过，覆盖时间边界、时钟倒退时非负显示、旧记录解码、普通进度合并、时间更新间隔、最终答复优先、限流后结束时间固定、重启及查询一致性、长回复截断和原有恢复/委派路径。SDK 14 项测试、运行时工具 4 项测试、TypeScript 构建、运行时完整性、SwiftFormat、品牌与技术边界以及 Git 差异检查通过。真实飞书租户收发和发行环境验收仍待执行。

本轮 Mac Debug workspace 编译及飞书资源嵌入通过，App 签名关闭，仅作编译验证。未安装或启动 App。

## 13. 功能细节第 1 轮审查修复

| 原编号 | 修复内容 | 回归覆盖 |
| --- | --- | --- |
| P2-1 | 新登记的 Orbie 请求持久化明确的计时起点，只有这些请求记录结束时间并显示耗时。旧映射不根据投递的 `terminal`、进度更新时间或限流状态推断计时资格 | 旧请求在第 6 秒完成，回执丢失或被限流，升级后次日查询/重试仍保留旧展示；旧活动请求经过新版本进度写入后完成，仍不补造耗时；新请求的固定耗时与跨重启查询保留 |
| P2-2 | 普通进度基准位于当前时间之后时，允许一次更新并重新记录基准，恢复后继续执行原有 3 秒/15 秒节流 | 回拨 10 分钟后审批提醒与仅耗时更新立即恢复；进程内及重启后的未来基准均覆盖；正常节流、最终答复优先、服务端退避和防重发保留 |

本轮定向 Swift 回归为 6 个测试组、68 项通过。SDK 14 项测试、运行时工具 4 项测试、TypeScript 构建、运行时完整性核验、SwiftFormat、品牌与技术边界及 Git 差异检查通过。使用隔离存储、实际 Orbie 读取逻辑及模拟发送端，未连接真实飞书租户。

本轮 Mac Debug workspace 编译及飞书资源嵌入通过，App 签名关闭，仅作编译验证。未安装或启动 App。
