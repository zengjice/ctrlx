# CtrlX iOS App Store 修复实施方案

目标：补齐隐私与分发要求，形成可提交审核的 iOS 候选包。Mac 商店版已按用户决定取消，Mac 继续独立分发 Host / Viewer；两端共用的隐私政策及语音授权改进继续保留。

状态：**iOS 本地 Store 签名与 IPA 导出已验证，尚未满足正式上传及审核条件；Mac 商店版按用户决定取消。** 制定于 2026-12-02，首轮检查依据 `b9504bb9893a8ec8acd527005c46a427704ebd20`，实现从 `db29e39d` 开始，已提交为 `5447b093`，复审修复已提交为 `f9128acb`。Room 命名、通信优化和折叠标签组进度也已合入主分支；独立 Mac 3.1.12 (128) 与 Relay 3.1.12 已发布，审核 HomeServer 已更新。iOS 商店条目仍为 3.1.11 草稿，历史候选包须按最终源码重建。实际结果及未完成门槛见第 6–8 节。

**2026-12-03 后续决定与进展：** 维护者要求推进 App Store 审查，不等待 Gustavo；本次先提交美国，大陆待材料齐备后开放，TestFlight 不在本次范围内。后台版本已保存为 3.1.13，当前源码 `78a7ec40` 的 3.1.13 (129) Store 归档与签名导出已通过。HomeServer 3.1.13、两个样例会话与 AC 防休眠已重新确认。已授权隔离模拟器截图；真实设备当前不可用，真机验收仍放最后。尚未上传或提交审核，不把维护者的推进决定记为法律审查通过。以下首轮记录保留为历史，最新状态见 [Review Notes](app-store/REVIEW_NOTES.md) 与 [许可证材料](app-store/LICENSE_REVIEW.md)。

首轮使用 `app-store-compliance` 提交 `d48a5e16b556d0f8b6cc41bca851fb9d1579c978`，规则包 v2.5.6。原始扫描为 6 Critical、6 High、6 Medium；实验代码、Relay 管理接口和压缩库关键词产生了多项误报。以下工作按源码核验结果安排，不以扫描器等级直接决定改动。

## 1. 先确认的边界

| 决策 | 当前依据 / 待确认内容 | 负责角色与完成条件 | 阻塞范围 |
|---|---|---|---|
| D1：许可证分发依据 | 用户确认暂无审查结论或额外授权；[上传脚本](../scripts/testflight.sh) 保持阻止。已准备[审查材料](app-store/LICENSE_REVIEW.md)。 | 维护者与法律审查方记录适用源码范围、结论和必要的权利人许可。敏感材料留在维护者环境，仓库记录可核验结论。 | 阻塞上传与发布；不阻塞本地代码修复。不能用删除脚本提示替代解决此项。 |
| D2：Mac 商店版 | 用户已明确取消 Mac 商店版。 | Mac 继续独立分发 Host / Viewer，M1、M2 取消。 | Mac 商店适配不再是本计划的工作项或 iOS 发行门槛。 |
| D3：应用身份与已有数据 | 现有用户已有配对、Keychain、偏好、文件缓存与工作区数据。 | iOS 保持现有身份并核验正式 Store 签名。Mac 商店独立 Bundle ID、共存及迁移工作随商店版取消。 | 三份 Store profile 与本地签名已验证，数据升级和真机验收待执行。 |
| D4：上架地区、账户和收费 | 用户确认中国大陆和美国、免费下载、无 App 内注册。当前无 App 内购买或订阅。 | 中英文文案和年龄问卷已保存；iOS 系统加密实现已核实；中国大陆备案／AI 材料暂无，审核分类尚需确认。 | 正式地区申报与审核仍有外部前置条件，不虚构注册或支付功能。 |

Mac 商店可行性探针的结果仅作为历史调查证据保留，不再据此安排商店沙箱适配或 Host 功能裁剪。

## 2. 修复工作包

### I1：补齐 iOS 隐私清单

实施前基线没有 `PrivacyInfo.xcprivacy`，下列调用已按用途核验并补充声明：

| API 范围 | 实现入口 | 实施要求 |
|---|---|---|
| UserDefaults | [PreferencesService](../CtrlxPackage/Sources/CtrlxCommon/Services/PreferencesService.swift) | 按实际偏好和 App Group 使用方式选择 approved reasons。 |
| 磁盘容量、文件时间 | [FileBrowserDownloadClient](../CtrlxPackage/Sources/CtrlxCommon/Services/FileBrowserDownloadClient.swift) | 分别核对容量检查、缓存清理及写入时间的用途和 API 类别。 |
| 系统启动时间 | [TerminalBarSwipeGesture](../CtrlxPackage/Sources/CtrlxFeature/Views/TerminalBarSwipeGesture.swift) | 核对手势计时用途，不直接复制其他 App 的 reason code。 |

实施步骤：

1. 按 iOS 主 App、Share 扩展、Notification Service 扩展及所用 SDK，列出实际 API、数据用途和归属 bundle；以最终候选构建依赖为准。
2. 给实际使用这些 API 的 bundle 添加并打包清单，明确 `NSPrivacyAccessedAPITypes` 及理由；同时据数据盘点填写收集、关联和 tracking 信息。不要把 Relay / AI 普通业务端点误填成 tracking domain，也不要未经核验统一填写“不收集”。
3. 检查 [Package.swift](../CtrlxPackage/Package.swift) 和 [Xcode 工程](../Ctrlx.xcodeproj/project.pbxproj) 的资源归属，防止文件存在但未进入安装包。第三方 SDK 的声明不能代替 App 自有代码声明。

**完成条件：** iOS 设备目标构建通过；检查主 App、扩展和 SDK 资源中的实际清单；Xcode 隐私报告与 API 用途表一致；清单结构验证通过。上传处理结果在发布阶段另行核验，不将本地构建通过记作 App Store Connect 通过。

理由声明的平台范围及要求以 [Apple required-reason API 文档](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api) 为准；资源打包按 [隐私清单文档](https://developer.apple.com/documentation/bundleresources/privacy-manifest-files) 检查。不要仅因 Mac 使用 UserDefaults 就套用同一项 iOS 阻断结论，Mac 的数据收集和 SDK 声明仍需检查。

### P1：两端隐私政策入口与真实数据流

入口修改放在 [iOS AboutSettingsView](../CtrlxPackage/Sources/CtrlxFeature/Views/AboutSettingsView.swift) 和 [Mac AboutView](../CtrlxPackage/Sources/CtrlxServerFeature/Views/AboutView.swift)。政策 URL 由维护者提供可公开访问的正式地址，复用 [ProductIdentity](../CtrlxPackage/Sources/CtrlxCommon/Constants/ProductIdentity.swift) 管理两端共同链接，不填占位地址。

政策起草前，逐项记录终端 / 聊天内容、附件、转写文本与终端上下文、API key、配对标识、推送 token、Relay 流量记录、诊断和 WebView 存储的发送方、接收方、用途、保留及删除方式。区分本机存储、用户自有 Host、Relay 与第三方 AI；E2EE 不能自动推出“没有任何数据收集”。最终据同一份数据表填写 [App Store 隐私标签](https://developer.apple.com/app-store/app-privacy-details/)。

[VoiceCorrectionSettingsSection](../CtrlxPackage/Sources/CtrlxCommon/UI/VoiceCorrectionSettingsSection.swift) 已有数据发送说明。先验证首次配置、实际发送、切换提供商和撤回路径；若存在发送前未取得明确许可的路径，再复用现有设置与调用入口补齐授权。拒绝或撤回后应停止相关云端请求并保留可用的本地输入。覆盖 [VoiceCorrectionProviderClient](../CtrlxPackage/Sources/CtrlxCommon/Services/VoiceCorrectionProviderClient.swift) 以及 Orbie / Agent 的不同数据链路，不因未找到某种弹框就认定必须增加统一 modal。

**完成条件：** 未配对时也能从设置访问正式政策；首发语言文案与实际行为一致；权限拒绝及授权撤回可验证；隐私政策、清单和商店隐私标签相互一致。政策入口及第三方 AI 许可分别参照 5.1.1(i)、5.1.2(i)。[Apple 审核指南](https://developer.apple.com/app-store/review/guidelines/)

### M1 / M2：Mac 商店适配（已取消）

用户已取消 Mac 商店版。沙箱完整路径验证、商店构建隔离、商店独立 Bundle ID 和迁移工作不再实施；先前的关键路径探针仅保留调查证据。Mac 继续使用现有独立分发、签名与自更新流程，提供 Host / Viewer。

### R1：iOS 商店签名、资料和审核环境

复用现有构建管理与锁机制建立明确的商店 archive / export / validation 路径，本地准备可先进行，上传仍须先完成 D1。保留 [package-local-ios.sh](../scripts/package-local-ios.sh) 的 Development / Ad Hoc 用途，不把本地设备包当作商店包；[export-options-ios.plist](../scripts/export-options-ios.plist) 已有导出模板，但不是已验证的完整上传流程。凭证继续由维护者环境提供。

按 D3 校验 iOS App ID、嵌套扩展、App Group、Keychain 与 APNs 配置。上传脚本恢复必须同时记录许可证结论和构建检查，不用无条件成功替换现有门禁。同步更新 [RELEASE.md](../RELEASE.md) 和原有许可证待办。

准备与候选包一致的截图、简介、支持 URL、隐私 URL、年龄问卷和出口合规信息。按实际销售地区检查地区要求；账户删除及支付流程依据 D4 实施，不机械采用扫描器建议。可创建账户时参照 [Apple 账户删除要求](https://developer.apple.com/help/app-review/guideline-reference/5-1-1-account-deletion)。

为审核准备专用测试 Host、Relay、可重复配对步骤及示例会话，说明本机 / 远端执行位置和 AI 服务依赖。使用无私人任务的测试环境，审核期间保持可访问；Review Notes 覆盖首次启动至主要功能，不能依赖开发者临时接管。最终上传、提交和公开发布分别记录结果；方案制定本身不触发这些操作。

## 3. 执行顺序与验收矩阵

以下为实施批次；A、B 和 iOS 本地 archive 准备已落实。C、D 随 Mac 商店版取消，已完成的探针保留为历史证据；iOS 正式发行验收仍有前置条件。

| 批次 | 工作 | 前置条件 | 必须留下的证据 |
|---|---|---|---|
| A | I1 隐私清单；P1 数据盘点与政策草案 | 可先开始；正式政策发布需确认内容及地址 | API / bundle 对照、清单、数据表；iOS 设备目标编译与包内检查。 |
| B | P1 两端入口与授权路径修复 | 数据盘点及正式政策就绪 | 两端 UI 检查；实际需要修复的云端路径有拒绝、撤回和正常使用回归。 |
| C | M1 沙箱原型 | 已取消 | 已有隔离探针仅作为历史证据。 |
| D | M2 Mac 商店构建隔离 | 已取消 | 不再安排实施或商店验收。 |
| E | R1 iOS 商店构建与资料 | D3、D4 完成；iOS 修复完成 | 签名 / archive / export 检查、真实 listing 检查、专用审核环境；上传仍受 D1 限制。 |
| F | 候选版本验收及审核交接 | D1、E 完成 | 下表全部适用项通过，例外有依据；保留实际审核及发布结果。 |

本计划只形成 iOS 商店候选版本；许可证、隐私和审核环境前置项仍需满足。

| 验证面 | 方法与完成标准 |
|---|---|
| 代码与资源 | 按变更范围运行定向单测、SwiftFormat、品牌 / 技术边界检查及 `git diff --check`。新增测试覆盖真实风险：未授权云端请求、iOS 商店包资源遗漏；不为纯链接位置增加机械测试。 |
| iOS | 使用 workspace 的 `Ctrlx` 设备目标；检查 App 与两项扩展。iPhone / iPad 验证配对、终端输入、附件、权限拒绝、推送与后台恢复；IPv6/NAT64、VoiceOver、大字及离线错误另留实测记录。设备编译不能代替运行。 |
| Mac 独立版 | 对共用隐私政策及语音授权改动做回归；Mac 商店包、沙箱及商店迁移验收已取消。 |
| 数据与身份 | 以隔离测试数据验证旧版升级或并存、Keychain / App Group 访问和权限撤回；确认实际签名与配置，而非仅查看源码。 |
| 商店资料 | 截图、隐私标签、年龄分级和 Review Notes 对应同一候选构建；确认审核员可完整进入核心流程。 |

构建与安装遵循 [CONTRIBUTING.md](../CONTRIBUTING.md)、[AGENTS.md](../AGENTS.md) 和 [RELEASE.md](../RELEASE.md)。同一缓存下串行运行构建 / 测试；不额外增加 iOS Simulator 构建。需要模拟器或真实安装时按对应任务授权和隔离规则执行。

## 4. app-store-compliance 的接入方式

先作为项目外的检查工具使用，不安装全局 hooks。固定工具提交并记录版本；其许可为 `LicenseRef-OpenRoots-ORA-2.3`，复制或再分发前核验适用条款。准备 Node 与受信任的 `@babel/parser`，通过 `BABEL_PARSER_DIR` 指向工具支持的位置，补齐首轮 JS/TS 扫描缺口。

在 CtrlX 根目录使用以下命令检查已提交候选源码；实际清单和商店 metadata 就绪后再运行相应命令：

```bash
export TMPDIR="$(/usr/bin/getconf DARWIN_USER_TEMP_DIR)"
COMPLIANCE_ROOT=/Users/zengjice/Projects/coding/app-store-compliance
mkdir -p .build-local/app-store-audit
AUDIT_SOURCE="$(mktemp -d "$PWD/.build-local/app-store-audit/source.XXXXXX")"
git archive HEAD | tar -x -C "$AUDIT_SOURCE"

bash "$COMPLIANCE_ROOT/agent-os/hooks/app-store-compliance-guard.sh" "$AUDIT_SOURCE"
python3 "$COMPLIANCE_ROOT/scripts/monitor.py" --project "$AUDIT_SOURCE" --json

# 以下两个变量必须指向实际候选清单和已拉取的商店资料。
python3 "$COMPLIANCE_ROOT/scripts/validate-privacy-manifest.py" "$APP_PRIVACY_MANIFEST"
python3 "$COMPLIANCE_ROOT/scripts/metadata-audit.py" "$STORE_METADATA_DIR" --check-urls
python3 "$COMPLIANCE_ROOT/scripts/release-audit.py" "$AUDIT_SOURCE" --metadata "$STORE_METADATA_DIR"
```

执行时保存各命令的输出、退出码、源码提交和工具提交。`git archive HEAD` 不包含未提交编辑；构建和扫描须对应同一候选源码。隐私 validator 不核验理由代码是否适用，guard 也不覆盖 Mac 的全部限制。公告监控若回退到模拟数据，则不能作为实时政策证据。

误报按“规则 ID、文件、原因、证据、适用提交”记录，例如实验定位 API、Mermaid `stripe`、CLI 示例 URL；更新工具或相关文件时复核。不删除产品代码来迎合误报，不用 `APP_STORE_GUARD_OK=1` 把阻断改成通过。真实问题关闭与人工条件满足后，才形成项目的提交结论；扫描全绿本身不代表审核通过。

首次采用手动检查即可。后续若接 CI，复用相同命令、版本锁定和分诊记录，不另建一套合规框架。工具的 readiness 模板只填写实际验证过的结果，`todo` 和有依据的 `n/a` 不伪装成 `pass`。

## 5. 提交前完成清单

- [ ] D1 的许可证结论已记录，发布脚本的门禁变化已审查。
- [ ] iOS 的功能范围、应用身份与商店分发方式已确认。
- [ ] I1、P1 完成，隐私声明与实际运行数据流一致。
- Mac 商店版已取消，M1、M2 及其验收不适用。
- [ ] R1 的签名、扩展、APNs、商店资料和专用审核环境通过检查。
- [ ] 候选构建、定向测试和设备验收有可追溯记录；未完成项明确列出，不计作通过。
- [ ] 完成必要上传校验后，再记录 Apple 审核结论和实际发布状态。

本地准备不等于上架完成。`scripts/testflight.sh` 的许可证门禁保持不变。首轮没有正式签名，后续已完成本地 Store 签名与导出（见第 7 节）；没有上传、安装替换或提交 Apple 审核。

## 6. 本次实施记录（2026-12-02）

### 已确认的交付范围

- 用户最终决定取消 Mac 商店版，继续 iOS 上架准备。此前关于 Mac 商店版独立 Bundle ID 共存的安排随之取消；独立分发的 Host / Viewer 继续保留。
- 正式政策使用 [https://ctrlx.zengjice.com:7001/docs/privacy](https://ctrlx.zengjice.com:7001/docs/privacy)。公开联系邮箱按用户要求与 App Store Connect 审核邮箱一致，以[共用政策文案](../CtrlxPackage/Sources/CtrlxCommon/Resources/PrivacyPolicy.json)为准。
- 用户授权现有网站增加政策页并部署，随后确认采用独立静态发布：只增加两个精确政策路由，发布自包含 HTML，并热加载 Nginx。没有发布 Relay / Mac 二进制。

### API 与 bundle 对照

| Bundle / API | 实际用途与声明 | 实现依据 |
|---|---|---|
| iOS 主 App：UserDefaults | `CA92.1` 本 App 偏好；`1C8F.1` App Group 内 Host 名称等共享数据 | `PreferencesService.swift`、`PairedHostNameStore.swift` |
| iOS 主 App：FileTimestamp | `C617.1` App / App Group 缓存文件时间，判断下载副本有效性及清理 | `FileBrowserDownloadClient.swift`、`ShareInboxStore.swift` |
| iOS 主 App：DiskSpace | `E174.1` 下载写入前检查空间，提供容量错误及清理入口 | `FileBrowserDownloadClient.swift` |
| iOS 主 App：SystemBootTime | `35F9.1` 手势事件的时间间隔，不上传启动时间 | `TerminalBarSwipeGesture.swift` |
| Share 扩展：FileTimestamp | `C617.1` 清理 App Group 中过期的本地分享暂存文件 | `ShareInboxStore.swift` |
| Notification 扩展：UserDefaults | `1C8F.1` 从 App Group 读取 Host 名称用于通知显示 | `NotificationService.swift`、`PairedHostNameStore.swift` |

三份 `PrivacyInfo.xcprivacy` 均声明不做 tracking；没有将 Relay 或 Ark 业务端点列为 tracking domain。主 App 的收集声明按以下数据流填写，两个扩展自身不增加对外收集。第三方包自带清单仍需随最终 archive 检查，不把 App 清单当成 SDK 的替代。

### 数据盘点与隐私标签填写依据

| 数据 | 接收方、用途 | 保留 / 删除与声明 |
|---|---|---|
| 账户标识、设备 / 配对 ID、设备名、Host 用户名、公钥、推送 token | Relay 用于认证、配对、路由与 APNs；基础设施可接收网络地址和运行日志 | 配对移除会清理配对及对应凭证；账户记录由运营者处理。UserID / DeviceID，关联账户，用于 AppFunctionality。 |
| 月度流量、时间、限额与调整记录 | Relay 用于配额和服务管理，不是广告分析 | 当前没有账户 / 月度记录自动删除期，联系对应运营者。OtherUsageData，关联账户，用于 AppFunctionality。 |
| 终端 / Agent 消息、附件和图片 | 用户选定 Host；Host Agent 可发送给用户配置的模型提供方。Relay 只转发配对设备间 E2EE 载荷 | 原生会话与工作区可能在 Host 保留，外部提供方按其条款处理。保守声明 OtherUserContent / PhotosorVideos 与账户关联、AppFunctionality；不以 E2EE 推断所有链路均不收集。 |
| 语音转写文本、候选与最近终端上下文 | 开启文本纠错后直接发送给火山引擎 Ark；`store:false` 不等于对方承诺零保留 | 默认关闭；显式开启、撤回、移除 Keychain API key 均受控。已有请求不能撤回；OtherUserContent。模型测试仅显式发送内置样本。 |
| 麦克风音频、选定音视频文件 | 实时听写要求本机识别；旧系统的文件转写在系统授权后可能交给 Apple，SpeechAnalyzer 路径用本机模型 | 不把麦克风音频发给文本纠错提供方；AudioData 按关联数据申报、AppFunctionality；不附 Relay 账户标识并不能证明音频已匿名化。两端 Speech 用途文案已修正。 |
| API key、配对私钥 | 本机 Keychain；API key 仅用于向用户选择的提供方认证 | 不发送到维护者 Relay；移除 key / 配对可撤销本机凭证。Keychain 可能在卸载后保留。 |
| 分享暂存、下载缓存、草稿和便签 | 对应设备 / Host / App Group；用户选择后才发送文件 | 本机清理或关闭相应 Agent 标签；关闭标签不删除项目或 Agent 自有历史。 |
| 浏览器 Cookie、网站内容 | Host 浏览器及用户访问的网站 | 按网站和 Host 的存储控制处理，不能承诺替第三方删除。 |
| 诊断 | 本机诊断与私密 OSLog；导出由用户发起 | 没有新增自动发送转写给维护者的路径。诊断材料需用户检查后分享。 |

上表为当前源码的标签依据，正式 App Store Connect 问卷仍需结合首发服务范围填写并由维护者确认；没有从账户管理 API 推断 App 提供注册或购买流程。政策 JSON 是原生客户端与网页共用的唯一文案，包含旧版本纠错行为说明，避免新开关上线前产生错误承诺。

### 实现与本地证据

- 两端未配对时均可从设置 About 打开本地政策正文，也可打开正式网页。`PrivacyPolicy.json` 随 `CtrlxCommon` 打包，网站直接读取同一文件。
- 语音设置新增按 provider 保存的明确开关，旧 API key / 模型配置不会自动授予文本共享；切换提供方或移除 API key 会撤回。异步取 Keychain 后再次检查许可，撤回时保留本地转写。
- `scripts/check-app-privacy.py` 校验安装包内主 App、两个扩展清单及共享政策与源码一致；本地 iOS 打包在签名前强制执行，回归覆盖缺失和过期资源。
- 实际 archive 另查出 swift-crypto 4.5.1 的资源清单含空 `NSPrivacyAccessedAPITypes`（主 App 和两个扩展各一份）。按 [Apple TN3181](https://developer.apple.com/documentation/technotes/tn3181-debugging-invalid-privacy-manifest) 在签名前移除这一空键，其余不跟踪 / 不收集声明保持原义。`--prepare` 仅接受已核验的 swift-crypto 声明形状，声明变化会报错要求复核，不修改依赖 checkout 或加密实现。包内验证拒绝其它残留的空 API 数组，回归覆盖三份资源、重复准备和声明变化。
- `bash scripts/prepare-app-store-ios.sh` 生成本地、未签名的 Release device archive，并校验资源、记录源码版本及未提交状态。它不导出、上传或安装，也不绕过 D1。
- 沙箱探针使用 `scripts/probe-app-store-sandbox.py` 与独立签名 fixture：非沙箱对照能读自己的外部文件、执行系统工具、启动并清理私有 tmux；沙箱能执行系统工具，但不能读未授权文件，不能执行当前外部 Homebrew tmux。结果仅证明当前路径受限，不能作为完整 Host / Viewer 不可行或已通过的结论。有效报告：`.build-local/upstream-browser-proof.app-store-sandbox-v2/report.json`。
- 政策独立发布工具留在仓库外维护者环境。首次公开读取失败已自动回滚；修正精确路由后成功。公网正文 SHA-256 为 `a975662d7915cf7ca936fbb153e7e81bfb7c1adc8f47e63c8e849843e7bcf9d7`；尾斜杠路由 308 到正式 URL。Relay `/health` 正常、安装脚本哈希不变、容器启动时间及重启次数不变。记录：`.build-local/app-store-preparation/published-policy.json`、`public-readback.json`。

### 尚未完成的发行门槛

1. D1 AGPL / Apple 分发依据仍未关闭，上传保持阻止。
2. 三份 Store profile 已在用户登录的 Developer 后台创建、下载并安装，使用共同的 Distribution identity。本地 Store IPA 签名、production APNs、实际 profile 和权限均验证通过。尚未执行 Apple 上传处理及服务端验证，Store IPA 不能作为 Development / Ad Hoc 包安装。
3. 首发已确认中国大陆和美国、免费下载、无 App 内注册；中英文文案和支持 URL 已准备。已采用用户选定展示名并去掉连接符两侧空格，保存为 `CtrlX-Control Agents Workspace`。后续已完成年龄问卷和 iOS 系统加密核验（见第 7 节）；地区材料和当前构建截图仍未完成。
4. 用户指定 HomeServer 的现有 Host 与当前 Relay，Host 版本 3.1.11；已核对可连接。用户授权直接使用现有 Host；旧会话已关闭并建立样例会话。可重复配对及审核凭证仍需完成。Review Notes 应解释 iOS 是远端 Viewer，代码 / CLI 在用户选定 Mac 执行；列明测试 Host、配对步骤、示例 Agent、可用模型、可选权限拒绝路径，以及 AI 文本纠错的开关和数据接收方。凭证放 App Store Connect，不能写入公开仓库。
5. 未做真机配对 / 推送 / 后台、IPv6/NAT64、VoiceOver 和大字验收；原生政策页首次打开及权限面板仍需设备检查。Mac 商店版、全链路沙箱及商店包工作已取消，不列为 iOS 发行门槛。

### 外部扫描结果的分诊

本次工具仍固定 `d48a5e16b556d0f8b6cc41bca851fb9d1579c978` / v2.5.6。扫描目录通过 `git archive HEAD` 加本次未提交代码覆盖生成，包含新资源和脚本，不含 `Local.xcconfig`、Keychain 或其它忽略文件；同时排除了另一项任务正在修改的两份文档。路径与逐文件 SHA-256 在 `.build-local/app-store-audit/snapshot.json`。受信任的 Babel parser 指向扫描目录外既有的 website 依赖，JS / TS 覆盖不再缺失。

Guard 退出码 2：5 Critical、4 High、6 Medium，**没有记为通过，也没有设置 override**。`guard.log` 保留完整结果。主要命中核验如下：

| 规则 | 源码证据与处理 |
|---|---|
| APPLE-2.1-STAGING-BACKEND / APPLE-5.1.1-MISSING-USAGE-DESCRIPTION | 分别命中 `experiments/cef-browser-probe/env-restart.js`、`experiments/agent-simulator-probe/EnvironmentFixture.m`；二者不是 App / Package 编译资源，不是发行包的后端或定位能力。无需为探针给产品增加定位权限。 |
| APPLE-5.1.1-NO-ACCOUNT-DELETION | 命中 Relay `RelayAccessService.createAccount` 管理能力，不是 iOS 内创建账户。D4 若新增 App 内注册，再实现相应账户删除；现有运营账户的删除渠道已在政策说明。 |
| APPLE-3.1.1-EXTERNAL-PAYMENT | 命中 Mermaid 的 `le.stripe`、`hasStripe` 图形填充，不是 Stripe 支付 SDK。没有据此引入 IAP。 |
| WEB-COOKIE-CONSENT / WEB-LOCAL-STORAGE / WEB-SESSION-STORAGE | 命中 OrbieChat vendor 中删除 Cookie（1970 年过期）和 `localStorage.clear()` / `sessionStorage.clear()` 的清理工具，及语法高亮关键字；这些命中不证明设置广告 Cookie 或存储敏感 token。正式隐私 / 安全验收仍检查实际页面。 |
| BOTH-PLACEHOLDER | `PluginCommands.swift` 的 `example.com/plugin.json` 是明确 CLI 安装示例，不是生产端点。 |
| BOTH-SUBSCRIPTION-HARD-CANCEL | `SidecarTransport.WriteCompletion` 管理一次 I/O write 的锁与 deadline，不是收费订阅取消。 |
| APPLE-2.5.5-IPV4-ONLY-NETWORKING | 命中 `CtrlxE2ELib` 测试编排器；不能因此证明产品网络失败，也不替代尚未执行的真机 IPv6/NAT64 验收。 |
| APPLE-2.3.6-SOCIAL-MEDIA-DECLARATION | 命中本地 / Host 文件视频播放器的 AVPlayer 设置，不足以认定社交媒体；正式年龄问卷待填写。 |
| APPLE-5.1.2-AI-NO-CONSENT-MODAL | 命中开发工具 `.claude/settings.json`。实际个人文本纠错已补充发送前明确开关及撤回测试；Agent 任务是用户主动向选定 Host / provider 发送，尚需设备 UI 验收，不机械增加统一 modal。 |
| APPLE-ACCESSIBILITY-DYNAMICTYPE / COLORCONTRAST | Mac tab 样式与终端主题是具体展示场景；不据关键词进行全局重写。iOS 大字、对比度和 VoiceOver 的真实验收仍未完成。 |
| APPLE-2.3-AGE-RATING-2026 | 无实际 App Store listing，保留正式年龄问卷作为发行门槛。 |

Monitor 成功取回公告并生成 42 条模板结果，本次没有 `mock.invalid` 回退。其自动风险描述和跨地区截止日期未逐项法律核验，不当作适用于 CtrlX 的合规结论，也不自动采纳它建议的购买 / 注册功能。正式 metadata 尚不存在，因此没有虚构输入运行 metadata-audit / release-audit。

### 首轮验证记录

| 检查 | 结果与边界 |
|---|---|
| Swift 定向回归 | 105 项、18 个套件通过，覆盖语音许可保存、Keychain 等待期间撤回、正常发送及已有语音输入路径。没有向真实模型提供方发送测试内容。日志：`.build-local/app-store-privacy-tests-final.log`。 |
| 打包脚本回归 | `python3 -m unittest discover -s scripts/tests -p test_app_privacy.py -v`，6 项通过；两份 shell 脚本语法检查通过。 |
| iOS Release device archive | `bash scripts/prepare-app-store-ios.sh` 完整成功，包括签名前准备、资源校验及记录。产物：`.build-local/DerivedData/iOS-AppStore/Archives/CtrlX-20261202-055220.xcarchive`；版本 3.1.11、未签名。`Products` 仅含 `Applications`。日志：`.build-local/app-store-archive-final.log`。 |
| 实际包清单 | 主 App、两扩展、三份 swift-crypto 资源共 6 份清单均通过固定版本外部结构 validator；App / 扩展与源码声明一致，政策 JSON 与源码一致。记录：`.build-local/app-store-preparation/archive-inspection.json`。尚未运行 Organizer 隐私报告和 Apple 上传处理。 |
| 网页 | Astro 15 页构建成功；公网 SHA-256 一致，浏览器确认中英文各 9 节、联系邮箱及语言跳转；1000 px 与 390 px 宽度无横向溢出。页面无脚本和外部资源。这是 Chromium 页面检查，不是 iPhone App / Safari 真机验收。截图保存在 `.build-local/app-store-preparation/`。 |
| 格式与边界 | 12 份受影响 Swift 文件 SwiftFormat lint 通过；品牌、技术边界与 `git diff --check` 通过。单测已编译 Mac 共享 /设置相关源码，但本轮没有单独打包或安装 Mac App。 |
| 合规扫描 | 最终脚本版本的 guard 仍是 5 Critical / 4 High / 6 Medium、退出码 2，按上表分诊；不得报告扫描全绿或正式上架通过。 |

首轮本地实施时没有提交 Git commit 或推送；后续用户明确授权提交整个工作区，实施和复审修复现已分别提交为 `5447b093`、`f9128acb`。首轮未提交代码的核验，不自动覆盖后续修改或新的依赖版本。


## 7. 后续发行准备（2026-12-02）

用户确认：首发中国大陆和美国；免费下载、无 App 内注册；没有许可证审查结论或大陆备案／AI 授权材料；真机验收放到最后。审核资源选用 HomeServer 上的现有 Host 与当前 Relay。

### 已完成

- 新增 `scripts/ios_store.py`：归档前后核对 iOS 源码与配置指纹；记录实际 App 内容 SHA-256 及内嵌源码版本。缺少记录、源码过期或 App 被改写时拒绝导出。个人签名配置只进入指纹，不写出其内容。
- Store 预检严格区分 Development、Ad Hoc、Enterprise 和 App Store Connect profile；要求主 App 和两项扩展共用本机证书、共享组，使用 production APNs、关闭调试并带 Store beta 权限。现有本地设备打包仍仅接受 Development / Ad Hoc。
- 用户授权并登录 Apple Developer 后，已创建、下载和安装主 App / 通知扩展 / 分享扩展的三份 Store profile。旧 Development / Ad Hoc profile 保持原样。
- 实际执行本地导出成功：先复制归档，再签名及 `xcodebuild -exportArchive`；最终核对三个 bundle 的签名、具体 profile、权限、版本及共享政策。导出选项固定本地 `destination=export`，不允许自动改版本或改成上传。原始 archive 保留。
- 审核邀请改动前已验证归档 `.build-local/DerivedData/iOS-AppStore/Archives/CtrlX-20261202-071654.xcarchive`；对应 IPA 位于 `.build-local/DerivedData/iOS-AppStore/Exports/CtrlX-20261202-Store-Final/package/CtrlX.ipa`，SHA-256 `6f017ddaadb5df1dc90b8af857e6f8b8404501be0fd50f740d3ff9a05d3826f9`。加入邀请后须重新归档，不能把此包当作新功能的验证。本地签名和资源通过不等于 Apple 上传／审核通过。
- 第一轮复审修复前最后验证的归档 `.build-local/DerivedData/iOS-AppStore/Archives/CtrlX-20261202-100739.xcarchive` 已完成本地 Store 签名导出；IPA 位于 `.build-local/DerivedData/iOS-AppStore/Exports/CtrlX-20261202-ReviewInvitation-Final/package/CtrlX.ipa`，SHA-256 `d3926dc1292413903bffeea871a57119a36088327b4e64123158b394665bede4`，源码指纹 `ee23d4020993d2a0bd69dc77d99b5adf8d5be36db0c1c4269473ee7d23774f84`。该包的 `uploaded=false`、`distributionReady=false`；复审修复已使源码指纹变化，审查通过后须按最终源码重建，现有包仅保留为历史验证证据。
- 首先移除未经核验的固定加密豁免声明，随后实际检查 iPhoneOS 的 swift-crypto 编译条件、链接输入及三个 bundle 的符号，确认使用系统 CryptoKit，而非 Linux 使用的 BoringSSL。按 Apple 的 OS-only 文档规则保留 `ITSAppUsesNonExemptEncryption = NO`；技术依据见 Review Notes，没有上传加密文档或添加虚构分类／合规代码。该判断不替代地区材料和政府许可。
- [中英文商店字段](app-store/metadata/)、[Review Notes、截图与真机步骤](app-store/REVIEW_NOTES.md)、[许可证审查与询问信草稿](app-store/LICENSE_REVIEW.md) 已准备。没有向他人发送咨询或授权请求。
- 已创建 iOS App Store Connect 条目 `6841834552`（`com.gravtice.ctrlx`，SKU `ctrlx-ios`），展示名 `CtrlX-Control Agents Workspace`，版本 3.1.11，Prepare for Submission。保存中英文介绍、Developer Tools 主分类、免费定价、中国大陆／美国可用地区和手动发布；关闭 iOS App 的 Apple Silicon Mac／Vision Pro 分发。
- 年龄问卷已按实际能力保存并回读：无限制 Host 网页访问为 Yes；无内置成人、暴力、医疗或博彩主题，无公共社区和用户间聊天。Apple 计算为 16+（173 个地区），韩国 15+；版本 26 之前系统显示全球 17+ 并有地区例外。没有人为降低或提高分级；这不代表已获审核批准。
- 按用户授权直接复用 HomeServer 现有 Host 3.1.11 和当前 Relay，旧会话已关闭，保留普通终端与 Codex 示例各一会话，使用专用文本／图片。终端输入读取通过；当前 Relay 已启用访问密钥认证；Host 的 AC 防睡眠配置已确认。未另建系统用户，现有文件访问范围仍须在向审核员开放前检查。

### 本轮验证与证据

| 项目 | 结果 |
|---|---|
| 签名／归档／打包回归 | 47 项通过；涵盖 Store 与其他 profile 的区分、三个 bundle 的共享权限、陈旧归档与篡改拒绝、本地导出流程以及旧本地打包行为。日志 `.build-local/app-store-preparation/store-targeted-tests.log`。 |
| 实际原生归档与导出 | Release device archive、内嵌源码版本与 App 指纹、6 份包内清单、Store IPA 导出及权限检查通过。日志 `store-archive.log`、`store-export.log` 与 `store-validation.json`，均在 `.build-local/app-store-preparation/`。 |
| 文案 | 两个 locale 的名称／简介／关键词／描述／宣传语长度及实际 URL 检查通过；这是本地草稿审查，不是已生效商店资料。日志 `metadata-audit.log`。 |
| 扩展检查范围 | 较宽的 28 项脚本测试中有 3 项旧 UI 提取夹具编译失败。用未修改 HEAD 单独回放同样三项均失败，确认不是本轮引入；没有修改这些不相关夹具，也没有把广范围检查记为全绿。日志 `store-script-tests.log`、`baseline-ui-tests.log`。 |
| 上传门禁 | `scripts/testflight.sh` 与 HEAD 完全一致，执行仍返回 1；没有上传 IPA、symbols 或提交审核。 |

### 仍需完成

1. 商店草稿已创建。版权和审核联系方式已按用户授权从 Developer 后台保存并回读；6 类隐私数据均按 App Functionality、关联身份、不跟踪保存为草稿，未 Publish。年龄问卷和 iOS 系统加密核验完成；内容权利和适用地区材料仍待确认。
2. 许可证书面结论／额外授权；中国大陆的适用备案、AI 服务授权与安全评估材料；远程客户端分类咨询。分别见 Review Notes 和许可证审查材料，不能由代码替代。
3. 审核 Host 已按用户指定直接复用，防睡眠条件、样例终端和真实 Codex 只读任务通过；尚需验证可重复配对。用户已授权增加专用审核邀请（见第 8 节）。Relay 沿用现有服务，邀请代码的生产部署尚未执行。
4. 最后进行真机安装、端到端功能、通知、后台、IPv6/NAT64、无障碍和当前构建截图，再据结果修复。尚未上传或进入正式审核。

## 8. 专用审核邀请（本地验证完成，尚未部署）

用户确认增加专用审核邀请，以解决现有 300 秒配对码无法提前提供给审核员的问题。当前选用的 Relay 已启用访问密钥认证，复用其 SQLite 配对账本，不改变普通配对码的期限，也不新增审核后门。

- Host 在 Remote Access 中创建一次性邀请，使用 256 位随机令牌，兑换期限为 30 天；Relay 返回实际到期时间。创建入口要求账户认证，旧 Relay 不支持时明确失败。
- 邀请只绑定注册时的 Host、E2EE 公钥和 Relay。Relay 持久化令牌哈希，兑换与消费在同一账本事务中完成，保持普通配对的认证及端到端加密流程。
- Host 保存不含邀请令牌的待配对记录，重启后继续确认兑换结果；撤销使用原有作用域凭证。令牌仅在创建时显示，可复制到 App Store Connect 私密字段，不进入仓库或安装包。
- iOS／Mac Viewer 可在配对页粘贴邀请，普通六字符配对体验保留。邀请只供一次兑换；兑换后产生正常配对，访问持续到 Host 从设备列表解除配对，兑换期限不冒充配对自动到期时间。
- 本轮先实现、测试并准备可审查的部署产物；生产 Relay 发布继续使用仓库外维护者入口，不重建发布命令。设备验收仍放在实现与其它本地准备之后。

验收覆盖：普通配对回归、认证和范围检查、邀请到期／撤销／重放、并发兑换、Relay／Host 重启后的恢复、两端输入验证与实际构建。未验证项不能记为通过。

### 邀请实现与验证进展

- 创建／撤销 endpoint、持久化单次兑换、Host 设备／公钥／Relay 范围检查及恢复、两端邀请输入已实现。52 项 Swift 定向测试通过，包含真实私有 Socket 和重启、到期、并发兑换及撤销回放。
- Mac Host 与 iOS Release 可安装包已构建、签名及资源校验通过；iOS 使用 production APNs，profile 包含现有测试手机，Mac 签名 Team 与 HomeServer 一致。没有安装替换。
- Linux 解析另发现原有 OpenCode 目标无条件引用 Apple-only SwiftTerm，已改用现有条件依赖 helper。修改前后 Apple `dump-package` 完全相同，Linux lock 重新生成后没有版本变化。Linux amd64 镜像已构建通过，镜像 ID `sha256:795532f75a96ef7393eb510f70f815cabf6aa09956a05fdddda33650f6130ca5`。
- 私有回环 Linux 容器的实际 HTTP 测试通过：访问密钥认证、30 天兑换期限、重启后兑换、单次消费、公钥保留、撤销后凭证失效及普通六字符配对回归。容器已清理，没有修改生产服务。首次构建因 Docker RPC EOF 中断，首次冒烟脚本未容忍容器就绪前的短暂连接关闭；修正测试启动等待后重跑通过，保留失败日志，没有把失败记为通过。
- 本地 iOS 打包首次因旧 App wrapper 中的共享资源 Bundle 未更新而失败。失败的未签名产物保留为诊断；重新构建 App wrapper 后政策资源、签名与权限均通过，没有手工塞入资源来绕过校验。
- 第一轮复审 #1：iOS 和 Mac Viewer 在发送审核邀请前复用 `requireSecureTransport`，拒绝远程明文传输；保留 WSS、loopback 与普通六位码的既有行为。两端实际请求前置代码的 14 组隔离场景通过，分别换回修复前的入口时均能检出回归。
- 第一轮复审 #2：Store 导出在创建输出目录或复制前，用文件系统身份拒绝归档自身及内部目录，包含本机大小写别名。正常同级导出和只读预检保持通过。
- 第一轮修复验证时，26 项 Swift 定向测试、48 项打包脚本测试，以及上述传输场景通过；iOS 设备 Release 构建、Ad Hoc 签名、资源与权限检查通过。该轮未做真机点击验收，尚未提交修复或发布。后续复审已通过，修复已提交；合并后的 466 项定向测试、追加 47 项标签组回归、7 项脚本测试和 iOS 设备 SDK 编译也通过。生产发布与真机验收分别记录，不能由本地合并推断完成。
- 发布检查补充：用户明确同意忽略本机不可用的真实 Apple Intelligence 评测，单独记为未验证。串行常规回归覆盖 5,853 项测试，发现旧协议、预取顺序、UI 收尾、依赖注入和原生插件拆分后的陈旧测试预期；这些夹具已修正，并通过 117 项针对性复测。过时的单体插件重装测试由现有双组件迁移、版本保持、失败重试和错误状态测试承接，没有修改产品实现或扩大跳过范围。正式发布前保留最终复跑和签名检查。
- 后续串行复跑中，上述用例通过；另发现 shell 退出写历史与删除临时目录竞态，以及成功保存后继续复用已 dismiss 编辑器的测试问题。夹具已禁用退出写历史，编辑测试改为每次保存后重新打开已存配置；13 组原生生命周期和 8 组初始任务策略场景复测通过。未扩大跳过范围。

### 3.1.12 发布结果（2026-12-02）

- 发布源码 `83547a286f3ceb61c01cb1acde1e241322d67ef4` 已推送到 `main` 和 `v3.1.12`。最终串行常规回归 5,849 项通过；仅按用户明确决定排除真实 Apple Intelligence 评测，该项仍为未验证。
- Mac 3.1.12 (128) 的 34 个嵌套组件通过 Developer ID 校验，App 与 DMG 均获 Apple 公证 `Accepted`，票据和 Gatekeeper 检查通过。DMG SHA-256 为 `de60a58b5fe1e0b5fd7cf770b90084dfef5a592afac4deaa608b6664b1dd0e64`。
- Linux amd64 Relay 镜像已通过私有回环 HTTP 审核邀请回归并部署到现有生产拓扑。两处公网入口的健康、版本与精确源码检查通过；计量模式、认证要求、APNs、端口和挂载保持不变。生产账本在线备份及 `quick_check` 通过，原账户、凭证与配对记录保留。
- Mac 安装包已完成 COS 匿名完整下载 SHA-256 和 Range 校验，安装脚本与签名已成对发布。两次网络超时均保留失败记录；确认旧入口完整且无遗留发布锁后，通过发布机已有代理重试成功，没有替换包或跳过校验。发布报告在 `dist/qcloud-release/3.1.12/publish-report-1796219043121947000.json`。
- 审核 HomeServer 已用正式安装入口升级至 3.1.12 (128)，签名、票据、Gatekeeper 和 CLI 启动检查通过；原两个 Room 的窗口与窗格 ID 均保留。本机运行中的 CtrlX 未替换，未安装 iPhone。
- 以上不是 iOS 商店发布：许可证和大陆地区材料门槛仍保留；商店草稿版本、最终源码的 iOS Store 归档／导出、实际审核邀请交付和真机验收仍需完成。未上传 TestFlight、提交审核或公开发布 iOS。

## 9. App Store 实际推进（2026-12-03）

本节是当前状态，前述未部署、未上传等记录保留为当时的验证历史。维护者明确要求推进 App Store 审查，不等待 Gustavo 回信；首发改为仅美国，中国大陆材料后补。没有将此决定记为额外授权或法律审查通过，也没有修改 TestFlight 上传脚本。

- App Store Connect 的 3.1.13 条目、美国可用地区、免费定价、手动发布、内容权利信息和 6 类已发布隐私标签已保存并回读。Apple Silicon Mac／Vision Pro 分发保持关闭。
- 在主工作区以外的 `app-store-review` 隔离工作区固定候选。真实模拟器首次安装暴露未配对页面缺少 `IOSShareInbox` 环境导致崩溃，提交 `ec0b31a7` 修复；`bcd9ef27` 增加配对页右上角 Privacy 入口。iPhone 与 iPad 原生首次启动、政策打开及关闭后保留配对输入均验证通过，SwiftFormat、边界和 diff 检查通过。
- 最终源码 `bcd9ef271a15df87675b351a74a53285073b7503` 已发布到公共 `app-store-review` 分支并验证可访问。主工作区的其它并行开发未纳入候选，两个修复也已镜像回主工作区，尚未合并该分支。
- 3.1.13 (129) 的 device Release archive、Store 签名导出及资源／权限校验完成。本地 IPA SHA-256：`119e81014392af4ada7d5086e85018cb3b23b88fa04fc6662161523a1494bcb1`。产物与记录位于 `.worktrees/app-store-review/.build-local/DerivedData/iOS-AppStore/Exports/CtrlX-20261203-bcd9ef27/`。
- 首次上传因 Xcode 的开发者账号授权失效中止。维护者重新登录后，11:48 CST 重试明确返回 `Upload succeeded`、`Uploaded package is processing`。构建已上传至 App Store Connect，尚未提交 App Review，也没有开启 TestFlight 测试或自动发布。
- 当前生产 Relay／HomeServer 的邀请已在隔离 iPhone 上完成一次真实兑换，读取了两个样例 Room 和 Codex 回复。测试令牌已消费，不用于正式审核。Apple 当前必需的截图尺寸为 iPhone 中屏 1206×2622 和 iPad 13 英寸 2064×2752；对应隔离设备已就绪，最终截图等待新的正常配对凭证。CtrlX 工具不支持 iPad，改用项目已有的隔离 UIKit 测试 runner；未修改 App 数据或绕过配对。
- Apple 已完成处理，129 号构建已保存到版本；iPhone 与 iPad 已分别通过正常邀请配对。另有未兑换邀请和接入说明已保存至私密审核字段。后续提交结果如下。

### 正式提交结果（2026-12-03 18:34 CST）

- 3.1.13 (129) 已点击 Submit for Review，App Store Connect 回读为 **Waiting for Review**。Submission ID 为 `3f56250a-3f42-4dad-bfb8-061d107dd618`。仅面向美国，保持手动发布；未公开上架，也没有开启 TestFlight 测试。
- iPhone 和 iPad 各上传两张当前候选的真实截图，展示 Agent 代码／测试结果及 Orbie 对话／HTML 预览。素材与 SHA-256 保存在忽略目录 `.build-local/app-store-preparation/screenshots-3.1.13/final/`。
- 提交前校验发现简体中文资料缺少隐私政策 URL，已补齐与英文相同的正式地址，随后通过提交校验。公网政策返回 HTTP 200。
- 未兑换的 30 天审核邀请及 Relay 地址、普通配对步骤已回读核对；仅存放于私密审核字段及忽略的本地文件。审核 HomeServer 保持在线，现有 Codex 与 Orbie 样例会话可用。
- 维护者确认昨晚已进行真机验证，本轮不重复整套验收，不将未提供的逐项结果或构建身份记为通过。新增首次启动修复及隐私入口已有隔离模拟器验证；真机不再作为本次提交阻塞。
- 截图时发现 Host 3.1.13 新建 Orbie 空 conversationID 导致首次发送被拒绝；通过普通终端建立原生会话后，Orbie 连续对话及 HTML 预览通过。缺陷未随当前候选修复，保留单独跟进。
- 截图用 iPhone／iPad 模拟器与 UIKit runner 已停止，保留正常配对数据；未关闭审核 Host 或撤销 Apple 邀请。
