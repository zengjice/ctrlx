# iOS 商店与审核资料

状态：App Store Connect 已创建 iOS 条目 `6841834552`，版本 3.1.11，状态为 Prepare for Submission。中英文商店文案、隐私标签、免费定价和中国大陆／美国可用地区已保存为准备资料；隐私标签未 Publish，未上传构建或提交审核。真机验收放在最后。Mac 商店版已取消，iOS App 的 Apple Silicon Mac／Vision Pro 分发也已关闭。

## 商店字段

`metadata/en-US/` 与 `metadata/zh-Hans/` 使用可直接导入的文本字段格式，包含名称、简介、关键词、描述、宣传语及三个 URL。描述明确需要单独运行的 Mac Host、AI 提供方由用户配置、可选文本纠错的数据流和 Relay 元数据，未承诺免费提供 AI 额度或永久免费托管 Relay。

- 免费下载，不提供 App 内注册、购买或订阅。已有 Relay 访问密钥用于认证，不是 App 内注册。
- 支持地址使用已存在的公开 GitHub Issues；隐私地址为正式部署的政策页。
- 用户选定的展示名为 `CtrlX-Control Agents Workspace`（30 字符，去掉连接符两侧空格以满足 Apple 长度限制），主分类 Developer Tools，均已保存。用户授权采用 Developer 后台现有主体和审核联系方式；私密信息只进入后台及忽略的本地文件。年龄问卷已保存；iOS 系统加密实现已核实，内容权利和适用地区材料仍待确认。
- 文案语言不代表 App 全界面已完成对应语言本地化；当前多数控件为英文，政策正文提供中英文。

## 可复制的英文 Review Notes

The iOS app is a Viewer for a separately installed CtrlX Mac Host. The Host owns the terminal, tmux sessions, agent processes, native agent histories, and browser execution. The iOS client renders terminal output, file previews and Host browser output, and sends user-directed input and workflow commands. Orbie chat and workflow controls are native client interfaces; rich replies may include isolated HTML/JavaScript previews on the client. This is not a claim that every feature is only a pixel stream.

There is no in-app account registration, in-app purchase or subscription. A self-hosted Relay can run in open mode. A restricted Relay requires an operator-issued access key. The selected agent/model provider is configured on the Host and may require the user's provider account. The app does not include provider credentials or AI credits.

Paired workspace payloads are end-to-end encrypted. The Relay can process pairing, account, push-delivery and traffic metadata. Microphone, speech, photos and notification permissions are optional. Provider text correction is disabled until explicitly enabled in Settings; it sends transcript candidates and recent terminal context directly to the selected provider. Live dictation requires on-device recognition support; existing-file transcription on older systems may use Apple's speech service after system permission.

The dedicated HomeServer Host (version 3.1.11) and current Relay are provisioned with a sample workspace. The Host must remain awake and reachable throughout review. Repeatable reviewer pairing and provider access are still being prepared; no active pairing code or reviewer credentials are provided in this draft. It must not be submitted as a working review environment yet.

Privacy policy: https://ctrlx.zengjice.com:7001/docs/privacy

Support: https://github.com/zengjice/ctrlx/issues

## 审核环境与复现步骤

用户明确授权直接使用 HomeServer 现有 Host，不另建 macOS 用户，并允许关闭其原有会话／窗口。本轮已通过 Host CLI 关闭旧会话，保留 `ctrlx-review` 普通终端和 `CtrlX-App-Review` Codex 会话，各一窗；两者均使用含 `welcome.txt` 和测试图片的样例目录。终端输入／读取冒烟通过，Relay origin 已核对为现有服务。没有更改或部署 Relay，也没有改动 Keychain 或配对验证。

直接复用不等于文件隔离：该 Host 的文件浏览能力仍可访问其当前用户可读文件。对审核员开放前，应由维护者确认该用户内容适合公开给审核员；当前没有对外发送配对凭证。不得为审核绕过配对、修改验证逻辑或植入不受控的远程访问入口。

正式提交前完成以下实际配置，并把访问凭证仅放在维护者环境与 App Store Connect 的私密字段中：

1. 一台能够持续在线的专用 Mac Host，以及所用 Relay 的地址、TLS、访问模式和推送环境。
2. Host / iOS 的同源构建身份、测试工作区和可用的 Agent/provider。仅使用测试账户及可控额度。
3. 符合实际有效期的可重复配对方式。若当前短期配对码需要人工在场，先解决审核访问流程；不要把过期码写成永久凭证。
4. Review Contact 已按用户授权从 Developer 后台填写；访问说明仍须补齐实际可用的步骤。公开隐私联系邮箱不随审核联系人变化。

现有 Host 与 Relay 的配对码有效期均为 300 秒，不能提前写进 Review Notes 当作长期凭证。当前没有延长生产配对码寿命、增加后门或在包内放置私钥；用户已授权并实现专用审核邀请：访问密钥认证的 Relay 提供一次性 30 天兑换令牌，正常 E2EE 配对、过期及撤销检查不绕过；待部署到生产 Relay 并更新审核 Host 后才生成实际凭证。兑换后的配对需显式解除，不能把兑换期限说成访问自动到期。HomeServer 已启动 Codex 0.167.0 样例会话，处理旧模型退休提示后选择 GPT-6.2-Sol；真实执行了只读取 `welcome.txt` 并返回一句英文摘要的任务，约 6 秒完成。测试没有修改样例文件；这只证明当前 Host 的模型通路可用，不替代新版邀请或 iOS 真机验收。

环境就绪后的操作顺序：

1. 首次启动，在 Settings → About CtrlX → Privacy Policy 查看离线正文并打开在线政策。
2. 按已验证的配对步骤连接测试 Host，打开测试终端；只在样例工作区发送 `pwd`、`ls` 和读取 `welcome.txt`。
3. 查看测试 Agent 的回复、问题标记及工作流的初始任务、结果与完成状态。测试任务使用样例文件，不操作其他会话。
4. 预览样例文本，分享一张专用测试图片，验证取消分享和通知权限拒绝后的路径。
5. 先保持提供方文本纠错关闭，再验证显式启用与撤回；真实提供方请求只能使用测试凭证和无私人文本。
6. 查看专用 Host 浏览器测试页，验证输入、返回、关闭与断线提示。

本轮已创建远程样例内容并验证终端通路，未声称上述真机流程、持续在线条件、审核员配对已经通过；模型通路只完成了上述只读样例。

## 最后执行的真机与截图验收

使用同一最终构建，记录 iPhone / iPad 型号、系统、安装包 SHA-256 和 Host/Relay 版本。使用项目安装脚本；不安装未签名 archive。

- 未配对、离线、首次进入政策；中文和英文正文以及在线跳转。
- 麦克风 / Speech / 相册 / 通知分别拒绝及撤回；已有文本和草稿保留。
- 语音纠错默认关闭，启用后正常使用，等待 Keychain 时撤回不发送云端请求。
- 分享扩展、通知解密、前后台切换、断线与重连。
- 终端输入与选择滚动、Host 浏览器键盘、工作流问题和完成状态。
- IPv6/NAT64、VoiceOver、大字与对比度；失败按实际入口修复后复验。

截图候选依次为：会话列表、终端与 Agent、Orbie 对话、彩色工作流图与初始任务、Host 文件预览。每张只展示样例数据，隐去设备标识与密钥。当前没有本次候选构建的真机截图，不能拿历史 E2E 截图冒充。

## 审核分类与地区材料

以下为需要审查的事实和问题，不是法律或 Apple 审核许可结论。

### 远程客户端分类

CtrlX 支持跨互联网 Relay、专用软件视图及原生控制面板。[指南 4.2.7](https://developer.apple.com/app-store/review/guidelines/) 对其覆盖的特定软件镜像客户端列出用户所有 Host、LAN 和执行位置等限制，因此不能仅写“远程客户端”就推断当前范围获豁免。需向 Apple 说明终端、文件、浏览器、Orbie、工作流和本地富文本预览各自在哪里执行，并确认适用分类。未经确认，不通过隐藏入口、改变描述或伪装审核流程规避判断。

供维护者发送的咨询草稿（本轮没有发送）：

> CtrlX is a developer workspace client for a user's Mac, supporting terminal I/O, Host files and browser pages, agent chat, workflow controls, and isolated rich-content previews. It connects through an encrypted Relay over the internet. Could you clarify the applicable review classification, including whether guideline 4.2.7 and its LAN/execution restrictions apply to this combination of features? We can supply an execution-location diagram and an isolated review Host. We will describe the actual feature set rather than claiming a generic desktop mirror.

### 中国大陆

用户确认目前没有 App ICP、AI 备案／使用授权等材料。[Apple 的地区合规资料](https://developer.apple.com/help/app-store-connect/reference/app-information/app-and-compliance-information) 包含适用的 ICP、AI 服务备案与第三方使用授权，以及特定功能的安全评估信息。CtrlX 的用户自配 AI、内容生成及设备间加密工作区需按实际业务确认适用范围，不能自动勾选“不适用”，也不能把域名备案当作 App 备案。

待补：适用主体与 App ICP 信息；AI 服务／算法信息及第三方授权；安全评估适用性和材料。中国大陆继续保留在目标地区中，但尚未具备提交条件；未擅自改成只上美国。

### 出口合规与年龄问卷

源码使用 Curve25519、HKDF-SHA256、ChaChaPoly，以及系统 TLS；详见 `CtrlxEncryption`。iOS 的 swift-crypto 4.5.1 在 `CRYPTO_IN_SWIFTPM` 且没有 `CRYPTO_IN_SWIFTPM_FORCE_BUILD_API` 时导出系统 CryptoKit，BoringSSL／XKCP 依赖只在其它平台启用。本轮检查了实际 iPhoneOS 编译参数、链接输入及 archive 主 App 和两项扩展：它们链接系统 CryptoKit，未发现 BoringSSL／XKCP 符号。不能把 Linux Relay 的加密实现混同于 iOS 安装包。

据此，当前 iOS 构建符合 [Apple 文档中“加密仅限操作系统提供”的无需上传文档情形](https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption/)，保留 `ITSAppUsesNonExemptEncryption = NO`。App Store Connect 的文档上传向导只提供自有／非系统加密选项，已取消该流程，未上传材料或虚构 ECCN、CCATS、Apple 合规代码。此结论限定为当前候选构建的 Apple 文档上传要求，不是政府分类裁定或其它地区授权；如果引入其它加密库或修改构建条件，必须重新核验。

年龄问卷已保存并回读：无限制 Host 网页访问为 Yes；按 App 自带内容，无内置成人、暴力、医疗或博彩主题，无公共社区或用户间聊天。Apple 实际计算为 16+（173 个地区），韩国 15+；版本 26 之前系统显示全球 17+ 并有地区例外。未添加分级覆盖。外部网页和用户自配 AI 可以提供其它内容，不能将这些答案描述为内容过滤或儿童安全承诺；分级也不等于审核通过。
