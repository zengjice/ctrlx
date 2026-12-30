# CtrlX Relay v2 跨 Host 网络出口代理设计（对接 Surge）

- **状态**：设计已确认（待实现与验收）
- **日期**：2026-12-28
- **目标范围**：macOS Host A（提供网络出口）与 macOS Host B（算力机本地固定端口代理，对接 Surge / Clash 等）；**Relay 服务端（`CtrlxExternalServerLib`）零改动、无需重新部署**。

---

## 1. 基线记录（Baseline）

- **工作区**：`/Users/zengjice/Projects/coding/ctrlx/.worktrees/proxy`
- **分支与提交**：`proxy` @ `dc475e4d35712730786dba08d70bdb078eec5ade`（`dc475e4d Merge branch 'account'`）
- **工作树状态**：启动时工作树干净（`## proxy`），已有文件全部保留未改。
- **版本基线**（`Config/Shared-Base.xcconfig`）：`MARKETING_VERSION = 3.1.61`，`CURRENT_PROJECT_VERSION = 177`。
- **可复用底座现状**：
  - `CtrlxExternalServerLib/Routes/WebSocketController.swift`：`forwardTransportChunk`（第 326–375 行）对 `CXR2` 密文分块原样盲转发，不解包业务消息类型（旧封装路径则由 `RelayService.handleEncryptedFrame` 转发），**Relay 服务端零改动成立**。
  - `CtrlxNetworking/Models/RelayTransportFrame.swift`：`RelayTransportFrame.version = 2`（`CXR2`，16–64 KiB 分块，自适应窗口 `4×16 KiB` 至 `32×64 KiB = 2 MiB`，高窗口固定保留 4 枚交互信用）。
  - `CtrlxNetworking/Models/RelayPlaintextCodec.swift` & `WebSocketMessage.swift`：已内置 `CXP3` 原始二进制附件帧（`detachingBinaryAttachment()` / `attachingBinaryAttachment(_:)`），跳过 Base64 膨胀与 LZ4 压缩。
  - `CtrlxServerFeature/Services/HostTerminalConnection.swift`：Host 侧已建立的 `actor` 独立持有 WebSocket、加密与 `RelayPeerTransport`，已支持将高频/隔离消息在非 MainActor 路径直派而不堵塞 AppKit UI 或键盘队列。
  - `CtrlxCommon/Services/ViewerRelayClient.swift` & `RelayPeerTransport.swift`：Viewer 侧已支持 `peerHello` 能力协商、`CXP3` 附件收发与按 `transportOrderingKey` 保序调度。
  - `CtrlxServerFeature/Views/RemoteAccessSettingsView.swift` & `RemoteHostsSettingsView.swift`：已分别管理 Host 侧 `pairedViewers` 与 Viewer 侧 `pairedHosts`。

---

## 2. 已确认的关键设计决策（含设计评审修正）

1. **Host A 目标域名放行策略与上游显式信任**：默认启用 **LLM 预设白名单**（OpenAI / Codex、Google / Antigravity、Anthropic / Claude 及常用 HTTPS 204 测速域名），支持在 Host A 手动追加自定义域名，并提供高级开关 **「允许全部公网域名」**（默认关闭）。当 Host A 通过指定上游代理（如 Host A Surge）转发并希望放开全部域名时，需**显式确认信任该特定上游代理标识**（`scheme://host:port`），更换上游需重新确认，由受信上游负责最终内网拦截。**所有模式下均强制拒绝裸 IP、本地后缀、仅放行 `:443`、防死循环（拒自身 Relay 域名与自身本地出口监听端口）与直连防 SSRF（解析后拦截回环/私网/链路本地及 `198.18.0.0/15` Fake-IP）。**
2. **Host B 本地代理协议**：**同一固定端口同时支持 HTTP/1.1 `CONNECT` 与 SOCKS5（仅 `CMD=CONNECT` + `ATYP=0x03` 域名）**，通过首字节嗅探分流（`0x05` → SOCKS5，其余 → HTTP `CONNECT`）；两者均强制启用本地用户名/密码鉴权；仅在收到远端成功 `openAck` 后才向本地客户端返回成功响应。
3. **多远端 Host 端口映射**：**每个启用的远端 Host 绑定独立固定本地端口**（默认从 `17891` 起递增自动分配，支持手改并校验 `1024...65535` 唯一性），直接对应 Surge 多条独立代理节点并原生支持 `fallback` / `url-test` 策略组。
4. **配对与授权方向（含来源持久化、历史配对二次确认与公钥绑定）**：**沿用现有 Host → Paired Viewer 单向归属模型**——持久化配对来源（`standard` vs `reviewInvitation`），新普通配对在收到对端加密握手声明支持 Mac 出口客户端能力（`supportsEgressClient == true`）后可直接授权，**评审邀请（`reviewInvitation`）永不可授权**；历史旧配对（`pairingOrigin == nil`）默认 Fail-Closed，在当前已认证连接声明支持 Mac 出口客户端能力（`supportsEgressClient == true`）时，历史配对归属由出口机机主在 `Paired Viewers` 通过绑定当前 `(pairId, partnerPublicKey, partnerPublicKeyId, connectionEpoch)` 快照的二次显式确认弹窗显式确认并升级授权（断连、换代、换钥均使未完成确认失效；确认记录独立于 `egressAuthorization` 持久化，不伪造 `pairingOrigin`：撤权后同公钥可免重复弹窗重新启用，换钥或解绑时连同授权与能力一并自动失效）；`peerHello` 仅协商协议能力，握手完成后统一通过 `policyUpdate` 发布单一权威授权状态。

---

## 3. 明确不做（Exclusions / Non-Goals）

- **不改 Relay 服务端（`CtrlxExternalServerLib`）**：不新增 HTTP/WS 路由、不改计费/限速逻辑、不要求重新部署 Relay。
- **不做 Per-Agent 环境变量内置分流代理**：不修改 `CodexPluginCore` / `AntigravityPluginCore` / `ClaudeCodePluginCore` / `CtrlXVault` 启动参数（留待二期按需在共享底座上外挂）。
- **不做 TLS MITM、不触碰/搬运原厂 OAuth 订阅令牌或 API Key**：纯 L4 TCP 字节透传，端到端 TLS 保持在客户端与目标上游之间。
- **不做明文 HTTP（`:80` 非 `CONNECT`）代理**：明文 HTTP 请求返回 `405 Method Not Allowed`；生成的 Surge 节点默认带 `test-url=https://www.googleapis.com/generate_204`。
- **不做 UDP / QUIC 转发**：SOCKS5 拒绝 `UDP ASSOCIATE (0x03)` 与 `BIND (0x02)`；Google/OpenAI 的 `UDP 443` 由 Surge 规则 `REJECT-NO-DROP` 逼退回 TCP HTTPS。
- **不做局域网 P2P / Tailscale 直连发现**：本阶段严格走现有 E2EE Relay v2。
- **不向 iOS / iPadOS 或未来外部访客开放出口能力**：仅 macOS 对 macOS 显式授权的同所有者配对可用。
- **不做静默回退（No Silent Fallback）**：Host A 离线、断连或撤销授权时，Host B 代理严格 Fail-Closed（HTTP `503` / SOCKS5 `0x04`），交由 Surge 策略组决定是否切备用节点，绝不静默直连泄露。

---

## 4. 最小闭环架构设计

### 4.1 总体数据流

```text
Host B (算力机，运行 Surge):
  任意 CLI / 浏览器 / CtrlXVault
    ──▶ Surge 规则引擎 (utun / 系统代理, 放行 CtrlX Relay, 拒绝 LLM UDP:443)
    ──▶ LocalEgressProxy (actor, 127.0.0.1:<fixedPort>, 强制鉴权 + 防环熔断)
          ├─ 首字节 == 0x05 → SOCKS5 (RFC 1928/1929, 仅 CONNECT + ATYP=0x03)
          └─ 其余           → HTTP/1.1 CONNECT <host>:443
    ──▶ ViewerEgressMux (actor, 单流 256 KiB 信用窗口, 全局 ≤ 1 MiB / ≤ 256 流)
    ──▶ ViewerRelayClient → RelayPeerTransport (CXP3 原始附件, 优先级 2)
    ──▶ [现有 CtrlX Relay v2 · 零改动 · E2EE 盲转发]
    ──▶ HostTerminalConnection (Host A 非 MainActor 快路径直派)
    ──▶ HostEgressGateway (actor, 按 pairId 鉴权 + 域名策略 + 防 SSRF)
          ├─ 自动跟随 Host A 系统代理 (如 Host A Surge: CONNECT <host>:443)
          ├─ 指定上游代理 (http/socks5, 可选)
          └─ 直连 (DNS 解析后拦截全部私网/回环/保留 IP, 固定已校验 IP 拨号)
    ──▶ 目标上游 :443 (端到端 TLS 透传)
```

### 4.2 Wire 协议与能力协商（`CtrlxNetworking`）

1. **能力协商（`PeerHelloMessage` 仅协商能力，不携带授权态）**：
   - `supportsEgressGateway: Bool?`：Host A 声明支持出口网关协议。
   - `supportsEgressClient: Bool?`：仅 macOS Viewer 置 `true`（`#if os(macOS)`），iOS 保持 `nil`/`false`（仅作客户端能力提示，不能独立证明设备身份或归属）。
   - **严格门控（禁止降级旧封装）**：双端在发送或接受任何 `.egressTunnel` 消息前，必须确认 `relaySupportsTransport == true`（v2）、`peerSupportsTransport == true`、`peerSupportsBinaryAttachments == true`（`CXP3`）且对端支持对应出口能力；未满足时直接拒绝发送，绝不降级到旧 JSON 加密路径。
   - **单一授权真源**：握手完成后由 Host A 统一发送 `.egressTunnel(.policyUpdate(authorized: Bool))` 发布当前授权态；后续授权开关变更、换钥或撤权均经同一消息实时下发，消除两处来源竞态。

2. **消息类型（新增 `CtrlxNetworking/Models/EgressTunnel.swift`）**：
   - 在 `WebSocketMessage` 新增 `case egressTunnel(EgressTunnelMessage)`（纳入 `shouldEncrypt = true`）。
   - 负载操作：
     - `open(streamID: UInt32, host: String, port: UInt16, initialWindowBytes: Int)`（Viewer → Host）
     - `openAck(streamID: UInt32, accepted: Bool, initialWindowBytes: Int, rejectReason: EgressRejectReason?)`（Host → Viewer）
     - `data(streamID: UInt32, payload: Data)`（双向；通过 `detachingBinaryAttachment()` / `attachingBinaryAttachment(_:)` 走 `CXP3` 原始二进制附件，`compress: false`，0% Base64 膨胀）
     - `windowUpdate(streamID: UInt32, deltaBytes: Int)`（双向）
     - `close(streamID: UInt32, reason: EgressCloseReason)`（双向；含优雅 `eof` 与异常 `reset`）
     - `policyUpdate(authorized: Bool)`（Host → Viewer；Host A 在 UI 实时切换某 `pairId` 权限时立即同步，无需重连；关闭时同时在 Host A 立即 RST 该 `pairId` 所有活跃流）

3. **调度与排序（`RelayTrafficClass.swift`）**：
   - `RelayTrafficClass` 新增 `.egress`，`priority = 2`（与 `.state` 同级：严格让位于 `0: interactive` 与 `1: terminal/audio`，优先于 `3: preview/file/background`，且受 `RelayPeerTransport` 扩展窗口保留的 4 枚交互信用约束）。
   - `transportOrderingKey`：按流隔离为 `"egress:\(streamID)"`（控制帧 `policyUpdate` 用 `"egress:control"`），保证单条 TCP 流内严格 FIFO 且多条并发流互不队头阻塞。
   - `rawContentBytes`：返回 `.data` 负载字节数，纳入现有 `RelayTrafficMetrics` 观测。

### 4.3 流控、背压与断连边界

| 参数 | 设定值 | 工程目的 |
| --- | --- | --- |
| 单块读取上限 | `16 KiB`（自适应大窗口下至多 `32 KiB`） | 贴合 `CXR2` 分块大小，降低延迟抖动与内存占用 |
| 单流初始信用窗口 | `256 KiB`（受统一 1 MiB 配对预算封顶） | 窗口归零立即暂停该流 `NWConnection.receive()`，由内核 TCP 窗口反压对端 |
| 窗口回补合并阈值 | 累计写完 `≥ 64 KiB` 发送一次 `windowUpdate` | 避免小包回窗放大 Relay ACK 计数 |
| 单配对最大并发流 | `256` 条 | 支撑多并发编码 Agent（`agy` / Codex / Claude）与 Surge 连接池；超限直接拒新连接（HTTP `503` / SOCKS5 `0x01`） |
| 单配对统一字节与条数预算 | 总未确认发送字节 `≤ 1 MiB` 且在途消息数 `≤ 64` | 消除多流合计超配对预算与小包拥塞；空闲流不占预算，耗尽时暂停读取并按轮询恢复 |
| 入站与单流队列上限 | 配对入站 `2048` 条；单流写队列 `256` 条 | 吸收 256 流并发开关/回窗突发且限制单流写缓冲内存 |
| 建连与控制消息并发背压 | `.open` / `.openAck` 门控 `32` 路；跨流控制消息 `16` 路轮询并发刷写 | 将稳态主路径门控预算控制在 `112`（`64` `.data` + `32` `.open`/`.openAck` + `16` 路常规控制批），低于 `RelayPeerTransport` `224` 队列上限并为阈值直发 `windowUpdate`、重启过渡期后台关闭及非出口流量预留余量 |
| 握手超时与保活 | 客户端协议头 `10 s`；远端 `openAck` `15 s`；OS 级 TCP Keepalive（60s/15s×4） | 防止半开扫描与静默僵尸连接长期占槽，同时不误杀长思考静默 SSE/gRPC 流 |
| 断连 / 撤权 / `epoch` 变化 | 各端观察到事件后 `< 200 ms` 取消全部待拨号任务与活跃 `NWConnection` 并校验 `epoch` + 授权态 | 防止迟到拨号或排队数据继续生效；物理断网检测与 Surge 策略切换另行独立测量 |
| 收包循环防死锁 | Host/Viewer 收包循环仅做有界顺序投递，绝不等待出口拨号或转发 ACK；拨号与 TCP 写入在独立任务执行 | 保证出口拥塞绝不阻塞键盘输入与控制面 |

### 4.4 Host A 侧：`HostEgressGateway`（安全与 Surge 兼容）

1. **非 MainActor 快路径**：
   - `HostTerminalConnection.receive()` 解密得到 `.egressTunnel` 后直接转发给 `HostEgressGateway`（不进 `uiMessages` 也不切 MainActor），出站直接调用 `HostTerminalConnection.enqueueEncrypted`；`suspendTerminal()` / `close()` / 替换连接时立即通知 `HostEgressGateway.resetViewer(viewerID)`。
   - `ConnectedViewer` 保留兼容回退分支（用于未挂 `HostTerminalConnection` 的单元测试）。

2. **授权与目标校验（Host A 独立强校验，不信任 Host B）**：
   - 仅当 `pairId` 在 Host A 设置中显式授权、且该连接并非 `ReviewInvitation`、且对端 `peerHello.supportsEgressClient == true` 时放行。
   - 目标合法性检查（所有模式强制生效）：
     - 端口固定仅允许 `443`；
     - 拒绝空域名、非法主机名、单标签无点域名（如 `localhost` / `router`）、IPv4/IPv6 裸字面量、本地保留后缀（`.local` / `.localhost` / `.internal` / `.lan` / `.home.arpa`）、以及 Host A 当前配置的 Relay 域名。
   - 域名策略：
     - **默认白名单模式**：允许内置预设域名组（`chatgpt.com`、`*.openai.com`、`*.googleapis.com`、`accounts.google.com`、`oauth2.googleapis.com`、`*.anthropic.com`、`claude.ai`、`www.gstatic.com`）与用户在 Host A 配置的自定义追加域名列表（支持精确域名与 `*.suffix`）。
     - **高级开关「允许全部公网域名」**（默认关，附安全提示）：跳过白名单匹配，但上述裸 IP/本地后缀/端口/Relay 域名拦截与直连私网 IP 拦截仍然 100% 强制执行。

3. **Host A 出口拨号模式（兼容 Host A 自身运行 Surge）**：
   - **自动（默认）**：按目标 URL（`https://<host>:443`）调用 `CFNetworkCopySystemProxySettings()` + `CFNetworkCopyProxiesForURL(_:_:)` 解析代理策略（覆盖 HTTPS/HTTP/SOCKS 代理与例外列表，对不支持的 PAC/AutoConfig 明确失败关闭而非盲直连）：
     - 若解析为 HTTP/HTTPS 代理（如 Surge `127.0.0.1:6152`，且非本机 CtrlX 自身出口监听端口防递归）→ 连该代理发 `CONNECT <host>:443`；
     - 若解析为 SOCKS5 代理（如 `127.0.0.1:6153`，且非自身端口）→ 连该代理发 `ATYP=0x03` 域名连接；
     - 若解析为直连 → 在 Host A 解析 DNS，校验**全部**返回 IP 非回环（`127/8`, `::1`）、非 RFC1918（`10/8`, `172.16/12`, `192.168/16`）、非 CGNAT（`100.64/10`）、非链路本地（`169.254/16`, `fe80::/10`）、非 ULA（`fc00::/7`）、**非 Surge Fake-IP / Benchmarking 网段（`198.18.0.0/15`）**、非未指定/组播/保留网段及 IPv4-mapped IPv6 对应非公网地址，然后**固定连已校验 IP**（防 DNS Rebinding）。
   - **强制直连**：跳过系统代理，始终执行 DNS + 全量非公网/Fake-IP 拦截 + 固定 IP 直连。
   - **指定上游代理**：允许填写 Host A 本地代理地址（如 `http://127.0.0.1:6152` 或 `socks5://127.0.0.1:6153`，排除本机 CtrlX 出口监听端口）。
   - **显式上游信任**：当实际走上游代理且开启「允许全部公网域名」时，必须由用户显式信任该具体上游标识（`scheme://host:port`）；切换上游代理地址或代理结果变化时需重新确认信任。

### 4.5 Host B 侧：`LocalEgressProxy` + `ViewerEgressMux`

1. **每远端 Host 独立固定端口 + Keychain 口令**：
   - 每个在 Host B 启用本地代理的 `PairedHost` 对应一条配置：`enabled: Bool`、`port: UInt16`（默认从 `17891` 起自动分配未占用端口，允许修改 `1024...65535` 并在同机配置中去重校验）。
   - 用户名固定 `ctrlx`，密码为首次启用时经 `SecRandomCopyBytes` 生成的 128-bit URL-safe 随机口令，存入 `SecretsService` Keychain（`egress-proxy.<pairId>`，不落 `UserDefaults`），支持「重新生成口令」。
   - 监听严格绑定 `127.0.0.1:<port>`（绝不监听 `0.0.0.0`），端口冲突时清晰报错并展示在设置行，不静默换端口（防止 Surge 配置漂移）。

2. **同端口双协议解析（HTTP/1.1 `CONNECT` + SOCKS5）**：
   - 接受本地 TCP 连接后读取首字节（受 `10 s` 握手超时约束）：
     - **SOCKS5（首字节 `0x05`）**：
       - 仅协商 `0x02`（RFC 1929 用户名/密码鉴权），常量时间比对 `ctrlx:<token>`；不支持无认证 `0x00`；
       - 仅接受 `CMD = 0x01 (CONNECT)` 且 `ATYP = 0x03 (DOMAINNAME)`；拒绝 `IPv4 (0x01)`、`IPv6 (0x04)`、`BIND (0x02)`、`UDP ASSOCIATE (0x03)`（从根源阻断 Surge Fake-IP 误传）；
     - **HTTP/1.1（其余首字节）**：
       - 读取至多 `8 KiB` 请求头，仅接受 `CONNECT <host>:<port> HTTP/1.1`；其他方法（含明文 `GET http://...`）返回 `405 Method Not Allowed`；
       - 校验 `Proxy-Authorization: Basic ...`（常量时间比对），失败返回 `407 Proxy Authentication Required`。
   - **代码级防死循环（两协议共享）**：若目标主机命中当前 CtrlX 配置的 Relay 域名、回环地址或裸 IP，或端口非 `443`，本地直接硬拒绝（HTTP `403 Forbidden` / SOCKS5 `0x02`），彻底防止 Surge 配错规则把 Relay 绕进死循环。
   - **Fail-Closed**：若目标 `ViewerConnection` 未连接、Host A 未授权出口或能力未就绪，立即返回 HTTP `503 Service Unavailable` / SOCKS5 `0x04 Host unreachable`，不阻塞且不回退直连。

3. **Surge 配置一键复制（Host B 设置页）**：
   - 提供按钮一键复制对应节点行（支持 HTTP / SOCKS5 切换）：
     ```ini
     CtrlX-<Host> = http, 127.0.0.1, 17891, ctrlx, <token>, test-url=https://www.googleapis.com/generate_204
     CtrlX-<Host> = socks5, 127.0.0.1, 17891, ctrlx, <token>, test-url=https://www.googleapis.com/generate_204
     ```
   - 折叠面板附推荐防环与 QUIC 兜底规则示例（`PROCESS-NAME,CtrlX,DIRECT` + `UDP 443 REJECT-NO-DROP`）。

### 4.6 模块改动映射与 UI 落点

| 模块（`CtrlxPackage/Sources/`） | 改动位置 | 职责 |
| --- | --- | --- |
| **`CtrlxNetworking`** | 新增 `Models/EgressTunnel.swift`；修改 `WebSocketMessage.swift`、`RelayMessages.swift`（`PeerHelloMessage`）、`RelayTrafficClass.swift` | 协议模型、`CXP3` 附件拆装、优先级与按流排序键、能力位 |
| **`CtrlxCommon`** | 新增 `Services/EgressTunnelMux.swift`（共享双端流表/信用窗口状态机核心，可选或放 `CtrlxCommon` 复用测试）；修改 `ViewerRelayClient.swift`、`ViewerConnection.swift`、`UI/Symbols.swift` | Viewer 侧隧道收发桥接、断连清理、所需 SF Symbols |
| **`CtrlxServerFeature`** | 新增 `Services/Egress/`（`EgressDomainPolicy.swift`、`EgressSystemProxyResolver.swift`、`HostEgressGateway.swift`、`LocalEgressProxy.swift`、`LocalEgressProxyManager.swift`）；修改 `HostTerminalConnection.swift`、`ConnectedViewer.swift`、`ConnectedViewerManager.swift`、`AppCoordinator.swift`、`Models/Settings.swift`、`Views/RemoteAccessSettingsView.swift`、`Views/RemoteHostsSettingsView.swift`、`Views/SettingsSearch.swift` | Host A 网关与授权设置、Host B 固定端口代理管理与 Surge 复制 UI、全量 Swift Concurrency Actor 隔离（无 ViewModel、无 GCD） |
| **`CtrlxExternalServerLib`** | **无改动** | Relay 保持透明密文转发 |

---

## 5. 验收标准（Acceptance Criteria）

### 5.1 协议与单元测试（`./scripts/unit-tests.sh`）
1. **Wire 与向后兼容**：
   - `EgressTunnelMessage` 编解码与 `WebSocketMessage.detachingBinaryAttachment` / `attachingBinaryAttachment` 往返无损，`data` 经 `CXP3` 封装跳过 Base64 且 `compress == false`。
   - 旧对端未声明 `supportsEgressGateway` / `supportsBinaryAttachments` 时，Host B 不发送 `.egressTunnel` 且既有握手与会话完全不受影响。
   - `RelayTrafficClass.egress.priority == 2` 且不同 `streamID` 具有独立 `transportOrderingKey`。
2. **背压、并发与断连**：
   - 256 KiB 信用窗口耗尽时暂停读取，对端回补 `windowUpdate` 后恢复传输，无丢字节、无乱序（大流往返 SHA-256 校验通过）。
   - 超 `256` 并发流触发明确拒绝（HTTP `503` / SOCKS5 `0x01`）；全局 `1 MiB` 字节或 `64` 条消息预算耗尽时暂停读取背压并在回窗后按轮询恢复，不溢出 `RelayPeerTransport` 队列。
   - 模拟 WebSocket 断连 / `epoch` 变化 / `policyUpdate(authorized: false)` 时，双端在 `< 200 ms` 内关闭全部活跃流且无泄漏。
3. **同端口双协议与鉴权（Host B `LocalEgressProxy`）**：
   - 同一监听端口同时通过 **HTTP `CONNECT`** 与 **SOCKS5 (`ATYP=0x03`)** 端到端转发测试。
   - 缺少或错误口令返回 `407`（HTTP）/ 认证失败断开（SOCKS5）；明文 HTTP `GET` 返回 `405`；SOCKS5 `IPv4`/`IPv6`/`UDP ASSOCIATE` 返回规范错误码拒绝。
   - 目标为自身 Relay 域名、回环或非 `:443` 端口时返回 `403` / `0x02` 硬拒绝；Host A 离线/未授权时立即返回 `503` / `0x04`。
4. **安全与防 SSRF（Host A `HostEgressGateway`）**：
   - 未授权 `pairId`、`supportsEgressClient != true` 的对端、裸 IP、非 443 端口、`.local`/单标签域名全部拒绝。
   - 预设白名单、自定义追加域名、以及「允许全部公网域名」开关行为均符合规则；直连模式下私网/回环/CGNAT/链路本地/ULA/IPv4-mapped IPv6 地址解析结果全部被拦截。
   - 系统代理解析器正确处理 HTTP 系统代理、SOCKS5 系统代理、`ExceptionsList` 与显式上游配置。
5. **代码质量与边界检查**：
   - `bash scripts/check-ctrlx-brand-boundary.sh`、`bash scripts/check-ctrlx-technical-boundary.sh` 及变更文件 `swiftformat --lint` 通过；macOS 打包/编译检查通过（无 iOS 回归、Linux Relay 编译不受 macOS-only API 污染）。

### 5.2 真机与 Surge 端到端验收（实现完成后由用户在双 Mac 验证）
1. **双端共存**：Host B 开启 Surge 增强模式并配置 `CtrlX-HostA`（分别验证 `http` 与 `socks5` 节点行 + `test-url=https://www.googleapis.com/generate_204` + `PROCESS-NAME,CtrlX,DIRECT` + `UDP 443 REJECT-NO-DROP`）；Host A 正常运行 Surge。
2. **全链路连通**：Host B 通过 Surge 路由访问 Codex（含 SSE + WebSocket）与 Google/Antigravity 订阅服务及 `https://www.googleapis.com/generate_204` 均稳定通过 Host A 出口；Host B 非 LLM 流量（如 `git`/`npm`）不受影响。
3. **故障隔离**：关闭 Host A 出口授权开关或断开 Host A 网络后，Host B 代理立返错误并触发 Surge `fallback` 告警/切换，无死循环、无卡死终端输入。
4. **并发不卡终端**：在通过隧道传输较大 LLM 上下文/响应时，同一 `pairId` 上的远程终端敲击保持流畅无明显阻塞。
