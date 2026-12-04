# Relay 通信优化实施记录

依据 [通信盘点](../../relay-communication-audit.md)，基线 `db29e39d`。本次覆盖共享客户端、Mac Host 和 Relay；不包含生产部署。文档中带测量前提的直连、WebRTC、连接拓扑替换仍按其前提评估，不默认改架构。

## 阶段与验收

- [x] 校准计时；增加固定业务类别字节、Relay 等待和转发指标。
- [x] Browser、Simulator（含浏览器扩展预览）条件帧响应、自适应轮询；保留旧端、几何和租约行为。
- [x] 合并会话状态构建与可替代的未发送快照；条件读取与版本恢复。
- [x] 协商二进制密文封装、加密前压缩、应用消息分块、有限在途和转发反馈。
- [x] 账号内公平调度与交互机会；旧端仍受额度/限速保护；取消及断线清理。
- [x] 文件有界流水线；聊天/工作流/Dashboard 无变化读取，避免重复传输。
- [x] 混合负载、旧端兼容、身份、取消、额度边界回归；受影响平台编译与文档更新。

## 硬约束

端到端加密不降级，所有数据仍计费和限速；业务分类不豁免额度。终端和写操作保序，不能把超时当作未执行。图片未变化只省传输，不宣称省掉捕获。不同配对仍独立授权和加密。新协议需 Relay 与两端均支持，旧端保持既有路径。

## 实施证据

首次实施完成定向回归、Mac 与 iOS 设备 SDK 编译及文档更新。以下记录对应首次交审源码；后续修复及其重新验证范围单独记录在下方，不将旧构建当作修复后的验收。

- `.build-local/relay-final-tests.log`：99 个定向测试定义通过（包含参数化子例），覆盖实际 Vapor 服务、真实 Host/Viewer E2EE、三方协商、旧端回退、账号多配对和双向计量、额度恢复、音频/文件/交互并行、版本补丁、条件读取、取消、队列/解压边界及 APNs 隔离队列。编译包含 Mac Host/shared client 和本机 Relay 产品。不是未过滤的全仓测试。
- 重复注册/在线通知期间，待完成的条件读取和分块文件响应继续完成；实际换连接仍重建状态。键盘写入按顺序利用四个在途额度，不逐批等待 ACK；原 KeystrokeDebouncer 测试也通过。
- 真实本机组合测试：文件与音频并行的一次交互 RTT 188.5 ms（单配对样本，不是 P95 或公网 SLA）。
- 固定 128 KiB 文件样本：业务 JSON 174,955 B；旧封装 233,437 B；v2 连同 ACK 175,668 B，减少约 24.7%。测试采用等长占位密文计数，真实 E2EE 另由客户端组合测试覆盖。
- `.build-local/relay-macos-build.log`、`.build-local/relay-ios-build.log`：首次交审源码的 `CtrlxServer` 与 `Ctrlx`（generic iOS device）Debug 工作区构建均成功。先按顺序构建了 Device Installer、Browser、Simulator 的 Mac 原生组件；复用现有 CEF SDK，没有重新编译 Chromium。两端 App 关闭签名，仅作编译验证，没有安装。
- 50 个本次涉及的 Swift 文件通过 SwiftFormat；`check-ctrlx-brand-boundary.sh`、`check-ctrlx-technical-boundary.sh`、`git diff --check` 和文档本地链接目标检查通过。首次交审源码 SHA-256 记录在 `.build-local/relay-validated-source-hashes.json`，用于区分该轮测试及平台构建的源码范围。
- 未访问生产 Relay、真实 APNs、用户终端/浏览器或 iPhone；没有安装、发布或修改账号额度。

### Review round 1：音频逐批等待 ACK 丢失

- P2 已修复：Host 仅对 `browserAudio` 复用 `waitForForwarding: false`，写入 socket 后可继续发送下一批；ACK 仍占用并释放原有四个在途额度。终端输出、文件响应、旧协议及取消/断线清理保持原路径。
- 新增 `BrowserAudioTransportTests`：实际 `BrowserAudioStream` → `ConnectedViewer` → 本机 WebSocket，使用真实 E2EE，独立每 40 ms 产出一批、共 75 批，Relay ACK 延迟固定为 100 ms。修复前仅收到 38 批、丢失 37 批；修复后 75 批全部按序收到、丢失为零，在途不超过四个。另一个参数化子例覆盖旧协议回退。
- `.build-local/relay-audio-repair-before.log` 记录失败对照；`.build-local/relay-audio-repair-tests.log` 的 17 项定向测试定义通过（含参数化子例），覆盖上述持续音频场景、捕获积压/停止、共享发送器 ACK 上限与取消、Host 连接恢复，以及实际 Host/Viewer 混合负载。该测试入口重新编译了修改后的 Mac Host 产品。
- 两个修复涉及的 Swift 文件通过 SwiftFormat；两项边界检查及差异检查通过。该轮源码 SHA-256 记录在 `.build-local/relay-audio-repair-source-hashes.json`。未重新构建 App 工作区；没有修改 iOS 或 CEF 实现，Mac/iOS Viewer 均使用修复后的 Host 音频路径。未进行真实公网音频播放验收。

### 后续修复：终端快照逐条等待 ACK

- [x] Host 的 `terminalStream` 复用音频的 `waitForForwarding: false`。串行生产者在 socket 写入后继续发送，已写消息仍持有 ACK 流控额度，最多四块在途。快照元数据、内容、后续实时字节和就绪响应保序；文件/命令响应、队列上限、旧协议、RPC 超时和账号限速保持原行为。Mac/iOS Viewer 均受益，不涉及 Relay 或客户端协议升级。
- [x] 新增 `TerminalStreamPipelineTests`，复用音频测试的真实 E2EE WebSocket 对端。实际 `TerminalStreamService.sendSnapshot` 经 `ConnectedViewer` 发送五份各 327,690 B 的合成历史及后续实时字节；入站依次排入 start/stop 和最后一次 resize，不操作用户 tmux 会话。先暂扣全部 ACK，要求恰好四条写出、第五条被背压阻止，再以 100 ms 延迟释放 ACK。验证全部内容、pane/lease、就绪响应及 resize 响应顺序，并覆盖旧协议回退。
- [x] `.build-local/relay-terminal-repair-before.log`：修改 Host 策略前，新协议未通过四块在途断言，旧协议对照无失败；`.build-local/relay-terminal-repair-tests.log`：修复后 65 个定向测试定义通过（含参数化子例），覆盖新回归、终端批处理/快照/租约/多 Viewer 保序、Fit 请求、共享发送器取消和流控、连接恢复、音频，以及实际 Host/Viewer 与 Relay 的组合测试。
- [x] 测试入口重新编译了修改后的 Mac Host 产品；四个涉及的 Swift 文件通过 SwiftFormat，品牌/技术边界及差异检查通过。源码校验记录在 `.build-local/relay-terminal-repair-source-hashes.json`。
- 未重建 App 工作区或安装客户端，未部署 Relay。此前的真实公网卡顿及偶发 resize 错误仍需新版运行验收；本次修复不保证消除主线程排队或其他网络延迟，也不取消已开始的历史快照。

主线程排队由后续的 [Host terminal runtime isolation](../../v3.1.14/terminal-runtime/IMPLEMENTATION_PLAN.md) 独立落地；上面的 ACK 修复与验收记录保留其原始范围。
