# 客户端与 Relay 通信盘点及优化方向

当前主要业务共用每个配对的 WebSocket：终端采用订阅推送，文件采用分块 RPC，浏览器和模拟器采用整帧 JPEG 轮询，音频单独编码后仍经同一连接传输。优化应先量化各类消息的字节和排队时间，再减少重复画面与快照，并处理大消息对交互的阻塞。

代码基线：`29219643`，CtrlX 3.1.11，2026-12-02。本次是源码盘点与容量估算，不代表线上流量占比或新的端到端性能测试；没有修改通信实现。

## 1 连接关系与边界

Mac 同时可以是本地 Host 和其他 Mac 的 Viewer；iOS 是 Viewer。每个 `pairId` 在 Relay 上对应一个 Host WebSocket 和一个 Viewer WebSocket。一个 Host 配对多个 Viewer 时，Host 会分别建立连接、建立端到端加密会话并发送数据。

```mermaid
flowchart LR
    H[Mac Host 本地终端 文件 Chromium 模拟器]
    R[Relay 认证 配对 路由 月额度 账号限速]
    M[Mac Viewer]
    I[iOS Viewer]
    A[Apple APNs]
    W[网站与模型服务]
    H <-->|每个配对一条 WSS| R
    R <-->|每个配对一条 WSS| M
    R <-->|每个配对一条 WSS| I
    R -->|HTTPS 加密通知体与通用占位文案| A
    A -->|系统通知 扩展在设备上解密| I
    H -.->|网页请求和 Agent 模型请求| W
```

日常远程操作没有绕过 Relay 的局域网直连、WebRTC 或独立媒体连接。Mac 操作自己的本地终端、Files、Browser、Simulator 时，业务在本机完成；Viewer 操作这些资源时才经 Relay。

浏览器访问网站、Agent CLI 请求模型、Host 下载更新和扩展，以及本地 CLI、插件 Unix socket、tmux、USB IPA 安装，不属于 Relay 转发流量。Viewer 先从 Host 下载 IPA 时，该文件下载属于 Relay 文件传输。

连接规模随配对增加。例如三台 Mac 互相作为 Viewer 是六个有向配对，iPhone 再配对三台 Host，共九个配对；双方全部在线时对应十八个 Relay WebSocket。此例是拓扑计算，不是当前服务器在线连接数。

## 2 HTTP 与 WebSocket 入口

生产接入使用 HTTPS/WSS。账号、配对角色凭证通过 Authorization Bearer 传递；持久凭证存放在客户端 Keychain。配对公钥与设备信息由 Relay 保存，业务正文另外端到端加密。

| 入口 | 调用方与用途 | 触发方式 |
| --- | --- | --- |
| `POST /api/pairing/register` | Host 注册六位配对码，取得 Host 配对凭证 | 人工发起配对 |
| `GET /api/pairing/:pairId/status` | Host 等待配对完成、取得对端信息 | 配对期间每轮约 2 秒等待，码有效期 5 分钟 |
| `POST /api/pairing/complete` | Mac/iOS Viewer 完成配对，取得 Viewer 凭证 | 人工输入配对码 |
| `DELETE /api/pairing/:pairId` | Host 或 Viewer 解除配对 | 用户操作 |
| `GET /api/access/status` | 账号密钥验证、月用量查询、受限后的恢复检查 | 设置页约 30 秒一轮；受限连接约 30 秒重查；也有前台进入与手动重查 |
| `POST /api/license/activate` | 可选许可证模式激活 | 用户操作，取决于部署模式 |
| `DELETE /api/license/activation` | 可选许可证模式释放激活 | 用户操作 |
| `GET /api/license/status` | 可选许可证模式状态 | 许可相关检查；与 metered 账号额度是两种机制 |
| `GET /api/ws` 升级 | Host/Viewer 主通信；查询参数含 pairId、角色、设备 ID、客户端版本 | 每个配对独立连接 |
| `GET /health`、`/ready`、`/version`、`/source` | 健康、版本和源码诊断 | 按诊断或运维需求调用 |
| `GET /metrics` | Prometheus 运维抓取，使用独立 METRICS_TOKEN | 按抓取配置，不是业务数据路径 |

共十三个普通 HTTP 路由和一个 WebSocket 升级入口。Metered 与许可证计费模式不能同时启用；默认 open 模式没有账号流量限速。`relay-admin` 修改额度与速率是服务器本地 SQLite 管理操作，不是公开管理 HTTP API。

## 3 主连接承载的业务

| 类别 | 方向与消息 | 触发、粒度与现有机制 |
| --- | --- | --- |
| 注册、在线状态、版本与能力 | 双向注册；Relay 发对端上线/下线；加密 peerHello | 连接、重连或能力变化时；Host 和 Viewer 的在线状态与 Relay 连接状态分开处理 |
| 会话目录和状态 | Host→Viewer `sessionState`；Viewer 请求刷新 | 包括 pane 状态、资源目录、布局、项目、额度概览、worktree 与能力字段；不少变更发送完整快照，遥测路径已做约 1 秒节流 |
| Agent 状态与交互 | Host→Viewer `agentSessionStatus`、插件展示、桌面通知；Viewer→Host 结构化回答 | 事件触发；问答、权限和输入绑定携带请求/Agent 身份校验 |
| 终端输出 | Host→已订阅 Viewer `terminalStream` | 首次快照、增量 ANSI、尺寸、标题、OSC 剪贴板等；实时 8 KiB/16 ms 批处理，启动快照分成至多 64 KiB 原始数据块 |
| 键盘、鼠标和终端操作 | Viewer→Host `command`，Host→Viewer `commandResponse` | 输入、粘贴、Fit、切 pane、创建/关闭标签、Fork/Resume 等；输入有顺序和身份保护 |
| Files 与媒体文件 | 双向 `browseFiles` RPC | 目录每页 200 项；读、下载、上传以 128 KiB 为数据块；revision、offset 和上传 SHA-256 校验；视频范围读取仍走同一路径，并有 8 MiB 本地块缓存 |
| Browser 页面及扩展画面 | Viewer 请求 `.frame`，Host 返回 JPEG 与描述信息 | 请求完成后等待 180 ms 再请求；不是固定帧率推送；最大尺寸 2560、JPEG 上限 512 KiB；并发的相同捕获可合并，但每个响应仍带完整 JPEG |
| Browser 操作 | Viewer→Host 浏览器 RPC | 导航、键盘、指针、滚动、Fit、复制粘贴、书签、扩展管理/上传；控制 lease 通常为 20 秒，合法帧查询和操作会续期 |
| Simulator 画面与控制 | 预览 RPC 与独立控制 RPC | 同样为响应完成后等待 180 ms 的 JPEG 轮询，最大 2560、512 KiB；控制含触摸、文本/按键和剪贴板，带画面几何与租约校验 |
| Browser 音频 | Host→Viewer `browserAudio` | AAC-LC 48 kHz 双声道，编码目标 96 kbps；Host 约每 40 ms 读音频，每消息至多 8 个包/16 KiB；绑定控制租约和 stream/sequence |
| 快捷短语 | 双向 `quickPhraseSync` | 握手协商及编辑同步；不靠终端输出文本传输 |
| Orbie 与 Orbiter 聊天 | `manageOrbieChat` 请求与响应 | Mac/iOS 远程聊天可见时约每轮等待 3 秒再刷新；分页快照/向前翻页、发送、回执、停止、模型和附件操作；不是独立 token 推送连接 |
| 工作流 | `manageAgentWorkflows` 请求与响应 | 列表每轮约 5 秒、运行详情/控制状态约 3 秒；编辑器还有约 2 秒的相关读取；配置、运行、调用记录、附件均经 RPC |
| Agent 额度及主机 Dashboard | `readDashboard` RPC | 常规监控每轮约 30 秒；初始额度等待期可 5 秒；打开 Dashboard 时约 5 秒刷新。它查询 Host 的 Agent/资源状态，与 HTTP Relay 月流量查询不同 |
| Host 更新、资源授权与目录操作 | 普通 command RPC | 查看/安装 Host 更新、独立资源授权、目录和 worktree 操作等；实际外部下载在 Host 进行 |
| iOS 系统通知 | Host→Relay `encryptedPush`→APNs→iPhone | 警报与 Badge 均有独立推送路径，Viewer WebSocket 在线时仍可能发送；内容在设备扩展解密 |

大多数 RPC 采用 command ID 关联响应。通用默认超时 15 秒；Files 典型为 10 秒，Browser/Simulator 预览为 8 秒；工作流 30 秒、Orbie 60 秒，模拟器创建等特定操作另有更长超时。

## 4 编码与带宽放大

敏感消息经过以下路径：业务对象 JSON 编码 → ChaChaPoly 加密 → 密文 Base64 → 外层 encrypted JSON → WebSocket 二进制帧。接收端反向解码。当前发送的是二进制 WebSocket 帧，其载荷内容仍是 JSON。

终端字节、JPEG、文件块和 AAC 包在业务 JSON 中已经 Base64 编码，再经过密文的 Base64。大块二进制数据的理论尺寸约为 `原始字节 × 16/9`，另外增加元数据、加密 nonce/tag 共 28 字节、外层 JSON 及 TCP/TLS 开销。普通文本 JSON 主要承担外层约 4/3 的放大。当前通用业务路径没有加密前的文本压缩。

| 数据示例 | 原始数据 | 双层 Base64 理论量级 | 独占 2.5 Mbps 的理想传输时间 |
| --- | ---: | ---: | ---: |
| 一个实时终端块 | 8 KiB | 约 14.2 KiB | 约 47 ms |
| 一个启动快照块 | 64 KiB | 约 113.8 KiB | 约 373 ms |
| 一个文件数据块 | 128 KiB | 约 227.6 KiB | 约 746 ms |
| 一张较大 JPEG | 512 KiB | 约 910.2 KiB | 约 2.98 秒 |

这些是容量计算，未计 JSON、往返、处理、排队和其他连接竞争。单个最终 wire frame 的上限是 1 MiB；不能把 1 MiB 原始文件作为一个消息直接发送。

以一张假设为 100 KiB 的 JPEG 为例，双层编码后约 178 KiB，理想独占 2.5 Mbps 也只能支持约 1.7 帧/秒；实际还要加上 RPC 往返、截图、解码和 180 ms 等待。音频的 96 kbps 编码目标在双层 Base64 后约为 171 kbps，再加消息元数据。实际画面大小与音频码率需要采样。

Mac/iOS 预览的本地 `frame != oldFrame` 检查能减少重复显示赋值，不能省去已经收到的网络 JPEG。当前没有以“与上一帧内容相同”为条件省略 JPEG 的 wire 响应，也没有变化区域传输或视频流编码。

## 5 顺序 排队和过载

| 层级 | 已有行为 | 优化需要保留的边界 |
| --- | --- | --- |
| Host 加密发送 | 每个 Viewer 一条顺序发送链，终端、状态、音频及 RPC 响应共用 | 避免跨流的大数据拖住交互，同时保持每个终端和写操作自身的顺序 |
| Host 命令执行 | 文件/管理请求和 Browser/Simulator 请求分别进入有界异步队列，默认各至多 4 个任务 | 已经不会让文件 I/O 直接占住键盘接收循环；网络发送侧仍共享连接 |
| 预览降载 | Host 检查发送队列；深度达到 3 或最老等待达到 100 ms 时暂停预览捕获 | 已有粗粒度让路机制，不宜重复添加不相容的队列 |
| 终端积压 | 缓存超过约 512 KiB 后转为权威快照重同步 | 不能随意丢弃 ANSI 增量；替换必须保留快照边界和订阅 lease |
| Relay 接收 | 每 socket FIFO，至多 1024 个待处理事件、8 MiB 待处理数据；验证前 1 MiB | 溢出会关闭连接，不能静默丢终端字节 |
| Relay 限速 | 每账号所有配对、双向转发与 APNs body 共享默认 2.5 Mbps；整条消息在 FIFO 等待 | 可修改且在等待中约每秒重读；当前不按业务区分优先级；open 模式不启用 |
| Relay 心跳 | Metered 模式的 JSON ping 有独立有界通道 | 只解决心跳被限速等待挡住，业务控制和输入仍需评估排队 |
| 音频 | Host 捕获交付约 512 ms 容量；Viewer 播放约 1024 ms 容量、约 512 ms 预缓冲 | 过时音频可丢弃；音频已经进入共享发送/Relay 队列后的陈旧等待另需测量 |
| APNs | 按实际设备 token 保序；全局 256 条/1 MiB 包括活跃发送与带宽等待 | 限速等待不计入 15 秒 HTTP 发送超时；其他设备可独立推进，同一设备跨 Host Badge 保序 |

Relay 只看得到加密封装、长度和配对身份，看不到内部是键盘、文件还是截图。因此按业务优先级调度需要客户端参与协议与调度设计，不能只在 Relay 里识别内层消息。

一个 1 MiB wire 消息独占默认速率约需 3.36 秒；五个此类消息约 16.8 秒。这个时间量级可能消耗 8/10/15 秒 RPC 的大部分甚至全部预算。需要压测请求本地等待、Host 执行、Relay 限速与回程分别占多少，而不是统一加长所有超时。

## 6 连接生命周期与重放边界

1. 配对通过 HTTP 交换设备公钥与角色凭证；每次 WebSocket 建连再次校验配对、角色、设备及账号状态。
2. 注册后 Relay 通知对端在线并提供公钥；双方建立 E2EE，交换加密 peerHello 进行版本与能力协商。
3. Viewer 接收会话快照，并针对当前显示的终端发起订阅；文件、预览、聊天和工作流按各自请求工作。
4. 客户端心跳通常等待 20 秒后发 ping，再等至多 10 秒；收到任何帧可证明连接活跃。Viewer 对周期有抖动。Relay 另有约 30 秒原生 WebSocket ping。
5. 普通断线按 1、2、4 秒等指数退避，最大等待 60 秒；旧 socket 不能覆盖或清理新连接。前台进入/唤醒也会触发重连与状态恢复。
6. iOS 后台不等于永久在线；页面任务、系统挂起、通知操作的临时后台连接与 APNs 是不同生命周期。前台恢复会重连并读取新状态，文件上传在进入后台时取消。
7. 断线、Host 身份变化、租约变化会使旧输入/文件/预览等任务失效。业务没有统一持久离线队列或所有命令的自动重放语义；超时不等于 Host 一定未执行。Orbie 的请求 ID/回执、上传 offset/hash 是各自的专用恢复机制。

保留 E2EE、每 Host 身份范围、版本能力协商、输入绑定、画面 generation/几何校验，以及“未知写入结果不盲重试”。恢复策略不能统一简化成重发所有待处理消息。

## 7 用量计费与观测

计量按已准入的完整加密 wire envelope 计算：每次有对端的转发计一次，两个方向都计；多个 Viewer 的发送分别计。APNs 计编码后的通知 body。月度台账在转发前提交，随后断线可能留下已扣量但未送达的消息。配对、额度查询、受控心跳/注册不计业务月流量，但有请求次数限制。

账本采用 SQLite WAL、FULL 同步和单线程数据库队列；每条数据的带宽准入与扣量会访问账本。这是值得测量的每消息固定成本，但当前没有数据库性能瓶颈的实测证据，不能直接改为异步批量扣量而削弱额度约束。

Prometheus 当前主要有连接数、配对数、转发消息数、推送数和许可相关计数；客户端 TerminalTransportMetrics 已有队列、加密、发送和终端输入/显示计时。还缺少统一的业务分类字节、预览重复率、限速等待分布和用户操作往返统计。

Relay 无法自行统计加密后的业务类别，建议在端上增加固定类别统计：原始字节、业务 JSON 字节、最终 wire 字节、发送/返回队列等待、请求耗时、过期帧丢弃和重连后重同步字节。服务器记录账号总字节及等待/拒绝原因即可；不需要上传正文或以每个 pane UUID 建立高基数监控标签。

## 8 优化顺序与验收

| 顺序 | 工作 | 收益判断与验收 |
| --- | --- | --- |
| 第一批 | 先补业务分类字节与排队/RTT 指标 | 对空闲、终端活跃、静态/动态网页、带音频、文件传输及多 Viewer 分别采样；得出实际 bytes/s、P50/P95 延迟和重复率 |
| 第一批 | 预览无变化不回传 JPEG，按可见性与活跃程度调节请求 | 静态页面应显著减少字节和截图次数；保持 generation/几何有效性；页面静止时仍需独立续控制租约，不能因少请求丢控制权 |
| 第一批 | 为交互保留调度机会，限制大块数据占用时间 | 保留单个流内顺序；同时下载/预览时，输入与停止操作仍有可控 P95；所有类别继续计量限速，防止高优先级绕过账号预算 |
| 第二批 | 合并完整会话快照触发，引入版本化增量与无变化响应 | 减少遥测或状态突发时重传目录；首次连接、漏版本和重连仍可回完整快照；保持旧 Viewer 兼容 |
| 第二批 | 为聊天、工作流和 Dashboard 合并读取、引入 revision/cursor 与订阅 | 无变化时减少重复页面；多个 UI 读取同一资源可复用；维持各 Host/角色独立授权 |
| 第二批 | 改造二进制封装，评估文本在加密前压缩 | 去掉一层 Base64，纯二进制主体理论节省约 25%；两层均去掉约 44%，都不含小消息开销。JPEG/AAC 不应默认再次通用压缩。必须协商新协议并限制解压大小 |
| 第二批 | 评估文件块大小与有界流水线 | 当前逐块请求使吞吐依赖 RTT；测试带宽利用率与输入延迟的共同改善，保留 revision、offset、hash 和取消，不以无限并发换吞吐 |
| 后续 | 评估一个 Host 连接多路复用多个配对、直连或独立媒体链路 | 会改变凭证、路由、E2EE 与断线影响范围；只在前面的观测证明连接或媒体架构成为瓶颈时推进 |

第一轮建议采用“观测 + 预览重复传输治理 + 交互排队治理”。这些直接对应带宽与体验；是否进一步使用视频编码、二进制协议或连接复用，再由实测决定。

## 9 命令范围与源码入口

当前 `WebSocketMessage` 有 29 个顶层 case，包含 11 类应端到端加密的消息；`CommandType` 有 53 类命令。子操作继续在各自模型内展开。

| 命令分组 | 当前 CommandType case |
| --- | --- |
| 输入与粘贴 | sendKeystroke、pasteTerminalText、expandCodexQuestions、cancelOperation、sendRawInput、sendDroppedFiles |
| 终端流 | startTerminalStream、stopTerminalStream |
| 布局与选择 | resizeTmuxPane、setSharedTerminalLayout、editSessionTabLayout、moveTmuxWindows、splitTmuxPane、selectTmuxPane、selectTmuxWindow |
| 会话、目录和标签 | createTmuxSession、listSessionDirectories、createSessionDirectory、prepareSessionWorktree、markHandled、renameTmuxSession、setSessionDescription、setSessionColor、setSessionEmoji、setSessionState、setWindowName、createTmuxWindow、checkRunningProcesses、killTmuxWindow、killTmuxSession、closeTerminalTab |
| Agent 管理 | trustAgentHooks、agentModelControls、setAgentModelShortcuts、setYoloMode、prepareAgentFork、forkAgentSession、restartAgentSession、recoverWorkspacePane |
| 资源 | browseFiles、browseBrowser、browseSimulator、controlSimulator、resourceTab、openPaneSimulator、closeSimulator |
| Prompt 编辑 | submitEditorContent、cancelEditorSession |
| Dashboard | readDashboard |
| Host 更新 | checkCtrlXAppUpdate、installCtrlXAppUpdate |
| 工作流和聊天 | manageAgentWorkflows、manageOrbieChat |

| 源码入口 | 对应内容 |
| --- | --- |
| [协议模型](../CtrlxPackage/Sources/CtrlxNetworking/Models/WebSocketMessage.swift)、[命令](../CtrlxPackage/Sources/CtrlxNetworking/Models/CommandModels.swift)、[大小限制](../CtrlxPackage/Sources/CtrlxNetworking/Models/RelayPayloadLimits.swift) | 顶层协议、加密范围和最终 wire 上限 |
| [ViewerRelayClient](../CtrlxPackage/Sources/CtrlxCommon/Services/ViewerRelayClient.swift)、[ConnectedViewer](../CtrlxPackage/Sources/CtrlxServerFeature/Services/ConnectedViewer.swift) | 连接、发送链、RPC、心跳和重连 |
| [ConnectedViewerManager](../CtrlxPackage/Sources/CtrlxServerFeature/Services/ConnectedViewerManager.swift)、[AppCoordinator](../CtrlxPackage/Sources/CtrlxServerFeature/Coordinators/AppCoordinator.swift) | 多 Viewer 分发、快照与事件触发 |
| [TerminalStreamService](../CtrlxPackage/Sources/CtrlxServerFeature/Services/TerminalStreamService.swift) | 订阅、批处理、启动快照与过载重同步 |
| [RemoteBrowserSession](../CtrlxPackage/Sources/CtrlxCommon/Models/RemoteBrowserSession.swift)、[RemoteSimulatorSession](../CtrlxPackage/Sources/CtrlxCommon/Models/RemoteSimulatorSession.swift) | 预览轮询、控制与续租 |
| [浏览器捕获](../CtrlxPackage/AgentBrowser/RemoteBrowser.inc)、[音频](../CtrlxPackage/Sources/CtrlxServerFeature/Services/AgentBrowserAudio.swift) | 整帧截图与音频采集交付 |
| [Files 模型](../CtrlxPackage/Sources/CtrlxNetworking/Models/FileBrowser.swift)、[文件传输](../CtrlxPackage/Sources/CtrlxCommon/Models/FileBrowserTransfer.swift) | 分块、上限与下载校验 |
| [OrbieChat](../CtrlxPackage/Sources/CtrlxNetworking/Models/OrbieChat.swift)、[工作流](../CtrlxPackage/Sources/CtrlxNetworking/Models/AgentWorkflowCommands.swift)、[DashboardStore](../CtrlxPackage/Sources/CtrlxCommon/Models/DashboardStore.swift) | 业务 RPC、分页与状态轮询 |
| [Relay 路由](../CtrlxPackage/Sources/CtrlxExternalServerLib/Routes/routes.swift)、[WebSocketController](../CtrlxPackage/Sources/CtrlxExternalServerLib/Routes/WebSocketController.swift) | HTTP、接入、心跳通道与转发准入 |
| [RelayAccessService](../CtrlxPackage/Sources/CtrlxExternalServerLib/Services/RelayAccess/RelayAccessService.swift)、[账号限速](../CtrlxPackage/Sources/CtrlxExternalServerLib/Services/RelayAccess/RelayAccountRateLimiter.swift) | 台账、共享带宽与动态设置 |
| [APNs 队列](../CtrlxPackage/Sources/CtrlxExternalServerLib/Services/APNsSendQueue.swift)、[APNsService](../CtrlxPackage/Sources/CtrlxExternalServerLib/Services/APNsService.swift) | 每设备保序、扣量、限速和独立网络超时 |
| [TerminalTransportMetrics](../CtrlxPackage/Sources/CtrlxCommon/Services/TerminalTransportMetrics.swift)、[Relay metrics](../CtrlxPackage/Sources/CtrlxExternalServerLib/Services/MetricsService.swift) | 现有观测范围 |

本次校验范围为源码、命令覆盖、文档链接和估算公式；没有运行新的网络性能测试、抓取生产通信或实际投递 APNs。优化项尚未实施。
