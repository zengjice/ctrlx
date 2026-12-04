# 客户端与 Relay 通信盘点及优化方向

改造前主要业务共用每个配对的 WebSocket：终端采用订阅推送，文件采用分块 RPC，浏览器和模拟器采用整帧 JPEG 轮询，音频单独编码后仍经同一连接传输。深入复核确认，首要问题是**数据产生速度、账号限速与消费进度没有形成反馈闭环**：整条大消息等待带宽时会挡住同账号交互，而客户端只看得见本机发送队列。重复内容和双层 Base64 又增加了这些等待。第 11 节记录针对这些问题的实施与验证结果。

代码基线：`db29e39d`，CtrlX 3.1.11，2026-12-02；相较首轮的 `29219643` 只增加了无关文档提交，通信实现相同。本文包含源码盘点、容量估算，以及第二轮直接编译当前限速器的隔离实验。第 1–10 节保留改造前的源码盘点与隔离基线，不能作为改造后协议的描述。2026-12-02 按本盘点实施了通信优化，当前契约见 [Streaming](streaming-architecture.md#shared-relay-transport-version-2)，落地范围和本轮验收见第 11 节。未访问生产流量或实际投递 APNs。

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

这些是大块主体的容量计算，未计 JSON、往返、处理、排队和其他连接竞争；不是小消息的实际放大倍数。第 8 节给出带真实终端模型字段的编码样本。单个最终 wire frame 的上限是 1 MiB；不能把 1 MiB 原始文件作为一个消息直接发送。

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

Prometheus 当前主要有连接数、配对数、转发消息数、推送数和许可相关计数；客户端 TerminalTransportMetrics 已有队列和终端输入/显示计时。注意：Host、Viewer 的 `encryption` 计时目前通过 `defer` 在等待发送后才结束，包含了后续编码/发送等待，不能当作纯加密耗时。还缺少统一的业务分类字节、预览重复率、限速等待分布和用户操作往返统计。

Relay 无法自行统计加密后的业务类别，建议在端上增加固定类别统计：原始字节、业务 JSON 字节、最终 wire 字节、发送/返回队列等待、请求耗时、过期帧丢弃和重连后重同步字节。服务器记录账号总字节及等待/拒绝原因即可；不需要上传正文或以每个 pane UUID 建立高基数监控标签。

## 8 深入根因：限速、时效和反馈没有对齐

以下区分三种证据：**源码确定**表示直接可见的当前行为；**隔离实测**仅表示指定模型/限速器实验；**待测风险**需要真实客户端和网络场景验证。不能由源码直接判断线上流量占比、生产 CPU 瓶颈或丢帧频率。

### 8.1 同账号的大消息会挡住另一方向、另一配对的小消息

**源码确定。** `RelayAccountRateLimiter.wait` 先取得账号 FIFO 的唯一活动位置，再按整条消息的字节数等待；期间不会让同账号后来的小消息穿插。它约每 100 ms 检查一次等待进度，但这些检查并不构成调度切片，也不发送部分消息。`pace` 返回后，WebSocketController 才扣月额度并转发完整消息。

因此，换一条连接或让 Viewer 与 Host 分属上下行，都不能避开同账号的这个队列。2.5 Mbps 下，512 KiB 原始 JPEG 的双层编码主体约占 2.98 秒；这个预付等待发生在真正的出站传输之前。跨账号的限速等待相互独立，生产环境仍会共享数据库、执行器和公网出口。

**隔离实测。** 直接编译未修改的生产限速器，固定回调为 2,500,000 bit/s；大消息开始等待后，再提交同账号和另一账号各一条 512 字节消息：

| 大消息 wire 大小 | 大消息等待 | 同账号 512 B 等待 | 另一账号 512 B 等待 |
| ---: | ---: | ---: | ---: |
| 932,300 B，接近较大 JPEG 封装 | 3,188 ms | 3,191 ms | 2.71 ms |
| 233,200 B，接近现有文件块封装 | 799 ms | 801 ms | 2.72 ms |
| 29,200 B，小块对照 | 101 ms | 103 ms | 2.70 ms |

这是消息大小已知的限速器实验，512 B 是模拟交互消息，未发送真实键盘、图片或文件；没有包含 SQLite、WSS、代理和屏幕显示。调度及计时开销使结果略高于 `bytes × 8 / rate`，不能将一次运行的差额解释为生产损耗。

**设计含义：**只提高图片压缩率或换二进制协议不能消除整条消息阻塞。如果希望一次不可抢占的调度占用约 100 ms，2.5 Mbps 对应的 wire 预算约 31,250 B；按当前双层 Base64，原始二进制应控制在约 17 KiB 以下，16 KiB 可作为实验起点。多条已排队消息仍会叠加，必须同时控制在途总量与调度机会。给 WebSocket 消息增加底层 fragments 也不够：现有 Relay 在完整消息组装后才按业务消息准入。

### 8.2 本地发送完成不等于对端收到，积压可能移到 Relay

**源码确定。** Host 的 `pendingSendEnqueuedAt` 和 `pendingSendBytes` 在 `URLSessionWebSocketTask.send` 完成后减少；预览让路只检查这些本地指标。Relay 的同步接收回调继续接收帧、放入有界队列，另一个消费者串行等待 `pace`、扣量、转发。这条路径没有把 Relay 排队字节、已转发水位或接收端消费进度反馈给生产端。

```mermaid
flowchart LR
    P[Host 产生终端 状态 图像 音频]
    L[本地加密发送队列]
    R[Relay socket FIFO]
    A[账号 FIFO 整条消息等待]
    V[Viewer 解密与展示]
    P --> L --> R --> A --> V
    L -.->|仅反馈本地发送完成| P
    R -->|超过边界则断开| X[重连与重新同步]
    X --> P
```

普通 RPC 的响应能为该请求提供自然节流，但终端/音频等推送没有通用的端到端在途窗口。`RelayQuotaStatus` 目前也不向客户端返回账号速率配置；客户端无法仅凭额度状态知道运营者将上限设成了多少。

**待测风险。** Host→Relay 快、账号出站慢时，本机队列可能很短，Relay 却积压。现有每 socket 8 MiB 上限如果主要被一个账号消耗，按 2.5 Mbps 排空理论上至少需要约 26.8 秒，尚未算当前处理帧和其他配对。8 MiB 是内存保护边界，不是交互延迟目标；小消息可能先触及 1024 条边界。

持续超产会触发断线；重连后又有完整状态和终端启动快照，可能进一步增加负载。这是源码支持的反馈风险，本轮未复现生产重连循环。扩大队列只会让可积压延迟更长。心跳独立通道可以正确保持连接存活，但不能证明业务没有延迟。

**设计含义：**需要分别定义“交给本地传输”“Relay 已转发”“对端已接受/展示”。不能把其中任意一个当成另外两个。后续可协商发送水位/在途字节窗口或队列反馈；反馈自身必须有界，且应明确它解决的是 Relay 积压还是接收端消费慢。

### 8.3 不同数据需要不同的过载策略

**源码确定。** Host 的 `enqueueEncrypted` 将业务消息加入同一条 Task 链，Relay 再保持每 socket 顺序和账号准入顺序。现有保护主要是本地的：终端超过高水位转为权威快照，音频在 Host 捕获交付队列中丢过时包，预览根据本地发送队列让路。数据进入共享发送/Relay 队列后，业务侧难以再撤回或替换。

| 数据 | 应保留的语义 | 合理的过载处理 |
| --- | --- | --- |
| 终端 ANSI 增量 | 同一订阅的顺序、快照边界、lease | 节流；必要时用完整权威快照替换积压，不能任意丢字节 |
| 用户输入、权限/问答提交 | 身份、请求 ID、写操作顺序 | 有界排队并及时报告状态；不能静默丢弃或超时后盲重放 |
| 会话目录快照、独立读取结果 | 当前状态正确 | 合并尚未发送且可替代的旧快照；不得合并有独立事件语义的通知 |
| 浏览器/模拟器预览 | 最新画面与对应几何/generation | 少产生重复帧，只保留合适的新帧；完整 JPEG 内不能随意丢块 |
| 浏览器音频 | 连续播放、有限时延 | 丢过期音频并重新预缓冲；保留 sequence/stream/lease，不能把积压当成需要完整补播的文件 |
| 文件/附件 | offset、revision、完整字节、最终校验 | 小块、有界流水线；给交互让路，允许降低吞吐 |
| APNs | 同一设备通知/Badge 顺序 | 保留现有按设备保序与独立网络超时；仍共享账号带宽，不重复自动投递 |

音频 Host 缓冲约 512 ms、Viewer 约 1024 ms，而单张较大 JPEG 的限速等待可超过 3 秒。这两个时间尺度不一致，即使没有音频编解码错误，也存在卡顿或内容陈旧的结构性风险。当前 `RemoteBrowserAudio` 有 sequence 和流身份，但没有通用的采集时刻/有效期信息供共享传输队列判断陈旧度。

这里不能仅给 `commandResponse` 整类提高优先级：截图和文件下载恰好也使用该消息类型。Relay 看不到加密内层操作，调度分类应在加密前明确，并通过受约束的协议元数据传递必要信息。分类不会获得额外账号额度；高优先级也必须有字节和突发上限。同一终端/写操作保序不代表所有互不相关资源都必须互相阻塞。

### 8.4 未变化的业务内容仍在生成新的传输任务

**源码确定。** Browser/Simulator 预览按“响应完成 + 180 ms”轮询；成功响应带完整 JPEG。Browser 的并发捕获合并只减少同一时刻的捕获，完成后从表中移除，不是跨轮次的未变化缓存。页面静止并不会停止完整画面的网络回传。

两个边界需要纠正：

- 现有 View 已在非活动 scene、消失或特定覆盖状态时停止 watch，不能假定所有隐藏标签一直在轮询。剩余重点是**正在看的静态页面**、窗口遮挡等实际可见性，以及多个实际观看者。
- 当前 `generation` 用来拒绝导航/尺寸变化后的旧输入，并不是每次页面内容变化的版本。不能直接以 `generation` 不变判断“画面没变”。

最小改造可先比较捕获结果，协商返回“内容未变 + 当前元数据”，节省带宽；这一步仍要截图，不能宣称同时消除了截图 CPU 成本。后续再依据实际测量引入画面变化信号/自适应捕获。未变化响应必须更新需要更新的 tab、控制和几何状态；当前旧 Viewer 在缺少有效 frame 时会退出或报错，不能直接省略 JPEG 而不协商能力。静态页面也要保持 20 秒控制租约有效。

完整 `sessionState` 则把变化频率不同的内容放在同一快照：身份/能力/项目目录与额度/进度/状态一起发送。遥测已有 1 秒节流，进度已有 150 ms 合并，但每个 Viewer 仍单独调用快照生成。可先合并同一轮构建并替换尚未发送的旧快照，再决定是否需要字段级增量。不同 pairId 的身份、加密和授权不能合并成同一份密文。

聊天和工作流已有分页与可见时轮询，不能概括成“每次发送所有历史”。可优化的是同一页面反复读取未变化内容，采用 revision/条件读取；是否值得改订阅，需要先量化它们与图像、终端的流量占比。

### 8.5 双层编码之外，小消息的固定开销同样明显

**隔离实测。** 使用生产 `TerminalStreamMessage`、`EncryptedPayload` 的 Codable 实现和相同的外层字段/编码选项；固定 pane `%1`、一个 lease UUID、36 字符 sender key ID、ISO8601 时间。密文以等长占位数据计数，采用生产大小检查同样使用的 `plaintext + 28` 公式，不涉及真实密钥或终端内容。

| 原始终端字节 | 业务 JSON | 完整 encrypted JSON | wire / raw |
| ---: | ---: | ---: | ---: |
| 1 B | 235 B | 477 B | 477 倍 |
| 8 B | 243 B | 489 B | 61.1 倍 |
| 128 B | 403 B | 701 B | 5.48 倍 |
| 1 KiB | 1,599 B | 2,297 B | 2.24 倍 |
| 8 KiB | 11,155 B | 15,037 B | 1.84 倍 |
| 64 KiB | 87,615 B | 116,985 B | 1.79 倍 |

这些是指定字段长度的样本，不是所有终端帧的固定大小。实际输出包含 pane ID、时间、不同操作和可选字段，比例会变化。大块数据趋近 16/9，小块则由 ID、时间、字段名和外层封装主导。已有 16 ms 批处理不是未优化；下一步应测批次大小分布，区分高频小输出与需要即时回显的输入，不能为了压缩率给所有输入增加几百毫秒延迟。

二进制封装能够减少 Base64 和重复字段开销，文本在加密前压缩可能进一步节省终端/快照；但端到端加密仍要保留。Relay 的 WebSocket 压缩无法可靠压缩已经加密的内容，只可能部分消除外层 Base64 表示冗余，不能替代加密前的业务压缩。JPEG/AAC 默认不再做通用压缩。新协议必须保留能力协商、帧/解压上限以及新旧客户端和 Relay 的兼容路径。

### 8.6 文件吞吐、账本成本与公网容量需要分别判断

文件当前每收到一个 128 KiB 块并落盘后才请求下一块。仅计算单独传输，吞吐上界约为 `rawChunk / (wireChunk / accountRate + RPC往返 + Host读盘 + Viewer落盘)`。块越大，RTT 占比越低，但阻塞交互的时间越长；只减小块、不做有界流水线，会让高 RTT 下载更慢。流水线也必须限制总在途字节，不能把旧的大消息队列变成很多小消息的长队列。

账本每条消息有固定成本：`pace` 读取额度和速率，`admit` 再校验并更新 usage/revision；都经过单线程 `BEGIN IMMEDIATE` 事务，写入采用 WAL + FULL。许多小消息会增加事务和提交次数。**尚无生产数据库耗时证据**，不宜先取消持久扣量或把严格月额度变成最终一致；先测排队时间、事务 P95 和提交速率。其他账号在限速器中隔离，不代表数据库和物理网卡也完全隔离。

当前账号计量每次向另一端转发扣一次完整 envelope，与公网出流量方向基本对应；Base64 也是实际花出去的带宽，不能为了让账单数字变小只计原始内容。TCP/TLS/受控心跳、HTTP 与其他服务器业务产生的差额应单独核对。

**容量估算。** 如果公网出口确实为 5 Mbps，两个账号同时达到各自 2.5 Mbps，应用 payload 就已吃满理论出口，尚无协议开销余量。现有账号上限不是最低带宽承诺，也没有应用级总出口公平调度。30 天持续 5 Mbps 约为 1.62 TB 十进制流量，只有全部时间都能均匀使用才接近这个值；月流量额度合适不代表高峰交互体验合适。商业容量应以同时活跃场景和出口 P95 判断，而不是用账号数量直接除带宽。

### 8.7 RPC 超时没有同时撤回 Relay 中的旧请求

**源码确定。** ViewerRelayClient 在注册 pending command 的同时启动计时，发送在另一个 Task 中进行；因此默认超时包含发送、双向排队与 Host 执行。超时/调用方取消后移除的是本地等待者，没有通用协议取消已进入 Relay 的那条消息。超时后的响应可能仍占带宽，但客户端已经不再处理它。

预览 watch 捕获错误后会等待 180 ms 再请求，所以“客户端每次只等一个 frame RPC”并不能保证超时以后整个系统仍只有一个未完成请求。以多个同账号较大响应为例，仅三条约 932 KB 消息的预付等待理论上就接近 9 秒，已经超过预览 8 秒超时；真实发生频率与积压位置仍待端到端压测。

应区分连接故障、在带宽队列中等待、Host 执行超时和旧响应失效。只加长超时会把问题变成更久的等待；只加取消 RPC 又可能让取消排在原请求之后。读请求可用请求有效期/替代身份与有界在途避免积压，写操作必须保留“结果未知”的边界和专用幂等机制，不能统一重试。

### 8.8 需要先校准观测，再评估收益

Host `performEncryptedSend` 与 Viewer `sendEncrypted` 的 `encryptionStart` 到 `defer` 包含 `await send`，所以当前 encryption 数字与 WebSocket send 数字有重叠。它们不能直接相加，也不能据此归因“加密很慢”。这是源码确定的计时口径问题，不是本轮测得的密码学性能缺陷。

建议最小观测拆成：端上业务类别、raw/JSON/wire 字节与批次数；纯编码/加密、源端排队；Relay socket 等待、账号等候、带宽预付等待、数据库、转发写入；Viewer 接收/解码/显示进度。端到端操作耗时优先在同一设备用往返计时，跨设备时间戳没有时钟校准时不能直接相减。诊断数据按固定类别聚合，不记录业务正文或把 pane UUID 作为 Prometheus 标签。

本轮隔离实验命令为 `python3 scripts/local_build.py run -- python3 .build-local/diagnostics/relay-root-cause/run.py`。该诊断目录不纳入产品代码；结果在同目录 `results.txt`，本节保留了方法和数字。限速器直接使用生产文件，只有错误类型占位；终端模型直接编译，EncryptedPayload 提取了无外部依赖的 Codable 部分。未构建完整 Relay/App，未实测数据库、真实公网或完整 UI；延迟结果不应作为发布验收或生产 SLA。

## 9 优化顺序与验收

| 顺序 | 工作 | 收益判断与验收 |
| --- | --- | --- |
| 第一批 | 校准加密计时，补业务分类字节与各段等待/RTT | 对空闲、终端活跃、静态/动态网页、带音频、文件传输及多 Viewer 分别采样；得出实际 bytes/s、P50/P95 延迟和重复率 |
| 第一批 | 预览无变化不回传 JPEG，按可见性与活跃程度调节请求 | 静态页面应显著减少字节和截图次数；保持 generation/几何有效性；页面静止时仍需独立续控制租约，不能因少请求丢控制权 |
| 第一批 | 合并同一轮完整状态构建，替换未发送且可被替代的旧快照 | 减少无效重复构建与发送；保留通知事件及状态/输入依赖，先不引入通用增量状态机 |
| 第一批设计，需协议配合 | 为交互保留调度机会，限制大块数据与账号在途总量；提供积压反馈 | 只改端上优先级或只拆 TCP/WebSocket fragments 都不够。保留单个流内顺序；同时下载/预览时，输入与停止操作仍有可控 P95；所有类别继续计量限速，防止高优先级绕过账号预算 |
| 第二批 | 依据测量引入版本化状态增量与无变化响应 | 减少遥测或状态突发时重传目录；首次连接、漏版本和重连仍可回完整快照；保持旧 Viewer 兼容 |
| 第二批 | 为聊天、工作流和 Dashboard 合并读取、引入 revision/cursor 与订阅 | 无变化时减少重复页面；多个 UI 读取同一资源可复用；维持各 Host/角色独立授权 |
| 第二批 | 改造二进制封装，评估文本在加密前压缩 | 去掉一层 Base64，纯二进制主体理论节省约 25%；两层均去掉约 44%，都不含小消息开销。JPEG/AAC 不应默认再次通用压缩。必须协商新协议并限制解压大小 |
| 第二批 | 评估文件块大小与有界流水线 | 当前逐块请求使吞吐依赖 RTT；测试带宽利用率与输入延迟的共同改善，保留 revision、offset、hash 和取消，不以无限并发换吞吐 |
| 后续 | 评估一个 Host 连接多路复用多个配对、直连或独立媒体链路 | 会改变凭证、路由、E2EE 与断线影响范围；只在前面的观测证明连接或媒体架构成为瓶颈时推进 |

第一轮先落最小观测、协商的预览未变化响应和可替代状态合并；并行完成“有界在途 + 有界大块占用 + 账号内调度”的协议设计。压测至少覆盖同账号多个配对、上下行同时操作、终端输出突发、图片与音频并行、文件上传/下载，以及月额度耗尽、取消和新旧版本混用。

不能把上述工作缩成“延长超时”“增加队列”“所有消息都提高优先级”或“再开一个 WebSocket”。只换视频/WebRTC 也不自动解决终端、文件和账号内竞争。保留当前 E2EE、配对范围与每流顺序；是否升级媒体传输架构，由新指标说明必要性。

## 10 命令范围与源码入口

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
| [RelayInboundQueue](../CtrlxPackage/Sources/CtrlxExternalServerLib/Services/RelayInboundQueue.swift)、[ConnectionHub](../CtrlxPackage/Sources/CtrlxExternalServerLib/Services/ConnectionHub.swift) | 消息接收边界、串行消费与原始密文转发 |
| [RelayAccessService](../CtrlxPackage/Sources/CtrlxExternalServerLib/Services/RelayAccess/RelayAccessService.swift)、[账号限速](../CtrlxPackage/Sources/CtrlxExternalServerLib/Services/RelayAccess/RelayAccountRateLimiter.swift) | 台账、共享带宽与动态设置 |
| [APNs 队列](../CtrlxPackage/Sources/CtrlxExternalServerLib/Services/APNsSendQueue.swift)、[APNsService](../CtrlxPackage/Sources/CtrlxExternalServerLib/Services/APNsService.swift) | 每设备保序、扣量、限速和独立网络超时 |
| [TerminalTransportMetrics](../CtrlxPackage/Sources/CtrlxCommon/Services/TerminalTransportMetrics.swift)、[Relay metrics](../CtrlxPackage/Sources/CtrlxExternalServerLib/Services/MetricsService.swift) | 现有观测范围 |

以上是改造前盘点的校验边界。实施结果如下，不能把隔离吞吐或本机 RTT 当作公网 SLA。

## 11 本轮落地与验收

### 已实施的路径

| 根因 | 当前实现 | 保留的边界 |
| --- | --- | --- |
| 源端不知道 Relay 已转发多少 | 协商 v2 二进制密文；16 KiB 应用分块、每方向 4 块在途，Relay 写出后返回 ACK | ACK 不是执行或显示确认；E2EE、pairId 授权不变 |
| 终端快照逐块等待 ACK，连续切页阻塞后续 resize | 终端流与音频在 socket 写入后继续生产，ACK 仍占用并释放四个在途额度 | 快照元数据、内容、实时字节及就绪响应保持先后顺序；不撤销已开始的快照，不延长 RPC 超时 |
| 大包预付阻塞同账号交互 | 账号限速按最多 50 ms 让出轮次；源端按流保序，交互优先、每八轮保留最旧任务机会 | 所有业务共享原额度/速率；不是最低速率承诺，也不做服务器全局流控 |
| 多连接/隐藏队列累积 | 源端 256 项/4 MiB（低优先级 224 项/3 MiB）；账号 8 MiB/4,096 帧；接收重组和业务队列分别限额 | 旧端仍受账号预算保护，但无法获得 v2 源端调度收益 |
| 重复截图与固定频率 | Browser、扩展管理器、Simulator 条件帧；静态等待 180 ms → 最多 2 s，输入唤醒 | 仍需捕获来判断变化；已有可见性停止逻辑和 20 s 租约保留；不是 paint 事件订阅 |
| 状态重复构建/整份发送 | 同轮共享构建，每 Viewer 独立保留最新待发状态；v2 发送更小的字段/pane 版本补丁 | 缺少基线请求完整状态；重连重建基线；旧端完整快照 |
| 重复 Dashboard/聊天/工作流读取 | 同目标/身份/连接/超时的并发请求合并，内容 ID 条件响应，有限缓存、现有 cursor 分页 | Host 每次实际请求仍授权；取消只影响对应等待者；没有新增通用订阅服务 |
| 双层 Base64、文本重复 | 去掉外层 Base64；加密前可选 LZ4 文本压缩，解压有界 | 内层业务 JSON 仍有 Base64；JPEG/AAC/文件不追加通用压缩 |
| 文件等待一次完整 RTT 后才读下块 | 最多两块读取并行，按 offset 校验后顺序落盘 | 旧端短读撤回预读；保留 revision、大小、最终校验和取消清理；上传按 upload ID 保序 |
| 取消/超时遗留发送 | 撤回未开始的请求；可丢弃读取有 Host 本地相对有效期，未开始的过期响应不发送 | 已发出部分的消息必须收尾；写结果未知不自动重试；不跨设备比较时钟 |
| 重复注册混同于更换连接 | Relay 提供 socket 连接 ID；重复通知保留待完成读取、部分消息和能力状态，真实换连接才清理 | 同时核对设备公钥；旧 Relay 保留独立读取；连接 ID 不代替 E2EE |
| 计时混合、难归因 | 固定业务类别 raw/JSON/sealed/wire 聚合；纯编解码/加解密、源端队列、ACK、RPC RTT；Relay 队列/限速/账本/写出直方图 | 无业务正文和高基数身份标签；持久账本仍严格扣量，不以最终一致代替 |

升级顺序为 Relay → Host/Viewer。未完成三方能力协商时自动保留旧封装；条件响应以请求中的内容 ID 明确选择，不向旧 Viewer 隐式省略图片。回退旧 Relay 会回到旧路径，不改配对或密钥。

### 验收记录

首次交审时，99 项定向测试、Mac 与 iOS 设备 SDK 工作区构建、SwiftFormat 和边界检查通过。
回归包含真实本机 Vapor WebSocket 与共享 Host/Viewer E2EE 客户端，以及重复注册
期间的读取/分块传输、键盘流水线、旧端兼容、取消与额度边界，不使用用户的活动会话、
浏览器或生产凭证。完整日志索引与验证范围见
[实施记录](v3.1.0/relay-transport/IMPLEMENTATION_PLAN.md)。

Review round 1 修复了音频逐批等待 ACK 的积压：独立每 40 ms 产出、固定 100 ms
ACK 延迟的实际 Host 回归，75 批音频由丢失 37 批恢复为全部按序收到，仍保留四个
在途额度。修复后的 17 项定向测试及静态检查通过；本轮重新编译了 Mac Host 测试
产品，未重新构建 App 工作区，也未进行真实公网播放验收。

后续终端回归将同样的 socket 写入完成策略用于 `terminalStream`，修复历史快照逐条
等待 ACK、占住 Host 收件队列的问题。暂扣 ACK 的失败对照在修复前无法用满四个
在途额度；修复后恰好写入四条并等待，随后在 100 ms ACK 延迟下完成五次订阅切换
及 resize 响应，快照、实时字节和就绪响应保持顺序。旧协议参数化对照及 65 项
定向测试通过；没有改变 Relay 限速、RPC 超时或协议，真实公网切页体验仍待验收。

Host 主线程排队的后续修复已将有序终端源、订阅、输入、Fit 与已建立连接的收发/ACK
移至后台执行，本地绘制独立限界并通过私有快照恢复。Fit 先确认实际尺寸及运行时重置
边界，再安排界面刷新；迟到的界面尺寸会重新读回确认。182 项定向测试通过，独立
Host 主线程停顿 8 秒时，新订阅、输入回显、Fit 及后续间隔回显仍能完成，新旧传输
路径均覆盖。范围、后续平台编译证据及限制见
[运行时隔离记录](v3.1.14/terminal-runtime/IMPLEMENTATION_PLAN.md)。

固定 128 KiB 文件样本的旧封装为 233,437 B，v2 连同 ACK 为 175,668 B，减少约
24.7%。文件与音频并行时，一次本机交互 RTT 为 188.5 ms。这些是指定场景样本，
不能替代公网 P95、生产容量或真实设备验收。

### 条件性后续工作

文档中“一台 Host 只建一个连接”、直连/WebRTC、独立媒体路径仍需指标证明
必要性后再设计，不属于本次默认重构。聊天/工作流已通过条件读取与并发合并
减少重复内容，保留现有可见时轮询与 cursor；新增订阅推送、CEF paint 订阅和
账本批量持久化同样需要生产测量支持。未部署生产 Relay、安装客户端、进行
真实 APNs 投递或验证跨公网和实体 iPhone 的端到端表现。
