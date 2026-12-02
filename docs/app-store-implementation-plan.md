# CtrlX Mac / iOS App Store 修复实施方案

目标：补齐隐私与分发要求，形成可提交审核的 iOS 候选包，以及按确认功能范围构建的 Mac App Store 候选包。iOS 通用修复可以先做；Mac 先验证沙箱与 Host 能力的可行性，再确定商店版范围。

状态：**待实施方案，尚未完成上架修复。** 制定于 2026-12-02，依据 CtrlX `b9504bb9893a8ec8acd527005c46a427704ebd20` 的首轮检查。目标发行版本未定，本文件作为跨版本准备计划，不变更当前版本号；确定发行版本后，再将执行记录纳入对应版本目录。

首轮使用 `app-store-compliance` 提交 `d48a5e16b556d0f8b6cc41bca851fb9d1579c978`，规则包 v2.5.6。原始扫描为 6 Critical、6 High、6 Medium；实验代码、Relay 管理接口和压缩库关键词产生了多项误报。以下工作按源码核验结果安排，不以扫描器等级直接决定改动。

## 1. 先确认的边界

| 决策 | 当前依据 / 待确认内容 | 负责角色与完成条件 | 阻塞范围 |
|---|---|---|---|
| D1：许可证分发依据 | [现有上传脚本](../scripts/testflight.sh) 明确阻止 TestFlight / App Store 上传；[原有问题记录](v3.0.0/ISSUES.md) 的 AGPL / Apple 条款审查仍未完成。 | 维护者与法律审查方记录适用源码范围、结论和必要的权利人许可。敏感材料留在维护者环境，仓库记录可核验结论。 | 阻塞上传与发布；不阻塞本地代码修复。不能用删除脚本提示替代解决此项。 |
| D2：Mac 商店版功能范围 | 当前 Release 未启用沙箱；本地 Host 包含 tmux、外部 Agent CLI、插件安装、浏览器及模拟器能力。 | 产品负责人根据 M1 验证结果选择：保留经验证可行的 Host 能力，或商店版仅提供 Viewer、完整 Host 独立分发。明确功能清单及最低系统要求。 | 阻塞 Mac 正式功能裁剪和商店包定型。此文未替用户选定 Viewer-only。 |
| D3：应用身份与已有数据 | 现有用户已有配对、Keychain、偏好、文件缓存与工作区数据。 | 维护者确定商店版与独立版是否共存、Bundle ID / App Group / Keychain 策略及数据导入方式；用隔离安装验证。 | 阻塞最终签名配置和迁移实现，不阻塞原型。 |
| D4：上架地区、账户和收费 | Relay 管理端创建账户不等于 App 内注册；是否提供购买、订阅、外链及哪些 AI 提供商，需要按首发产品确认。 | 产品负责人记录首发地区、收费与注册流程，分别判断 IAP、账户删除、年龄分级和地区要求的适用性。 | 阻塞商店资料与相应条件功能；不能为了扫描通过凭空增加支付或注册系统。 |

Mac App Store 要求启用 [App Sandbox](https://developer.apple.com/documentation/security/app-sandbox)。独立自更新、代码安装和私有 API 分别涉及审核指南 2.4.5、2.5.1；商店包需处理这些实际执行路径。[Apple 审核指南](https://developer.apple.com/app-store/review/guidelines/)

## 2. 修复工作包

### I1：补齐 iOS 隐私清单

当前提交没有 `PrivacyInfo.xcprivacy`，已有下列需要检查声明的调用：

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

### M1：Mac 沙箱可行性验证

先做隔离的商店构建原型，验证选定范围的完整路径：配对、终端显示与输入、重连、文件上传下载、浏览器 / 模拟器远端展示、Orbie / Workflow 以及退出清理。使用用户选择文件和必要的持久授权处理沙箱文件访问，验证授权失效、拒绝和重启后的行为。

若要求保留本地 Host，则增加 tmux 启停与恢复、Agent CLI 执行和更新、插件安装、CEF helper、后台生命周期、IPA 安装及模拟器的逐项可行性记录。每项给出公开 API、沙箱权限、代码来源和最终包内容依据；不能把 helper 移到包外、动态下载或临时关掉沙箱当作适配完成。

**完成条件：** 用隔离签名 App 证明拟保留功能可运行，形成“保留 / 替换 / 不进入商店包”的清单，并完成 D2。技术原型通过不等于审核许可；远程客户端分类、外部依赖等未明确项写入审核咨询或 Review Notes，不自行假定豁免。

### M2：建立 Mac 商店构建边界

D2 确认后，在现有 workspace / 配置中增加明确的商店构建入口，集中表达渠道差异；只在包依赖与启动边界确有需要处拆分 target，避免散落大量运行时开关。

| 改动 | 现有入口 | 验收重点 |
|---|---|---|
| 沙箱与权限 | [Xcode 工程](../Ctrlx.xcodeproj/project.pbxproj)、[Mac entitlements](../Config/CtrlxServer.entitlements) | 商店构建及嵌套 helper 的最终签名权限与用途一致；Hardened Runtime 不能替代沙箱。 |
| App 自更新 | [CtrlXAppUpdateService](../CtrlxPackage/Sources/CtrlxServerFeature/Distribution/CtrlXAppUpdateService.swift)、Mac About | 商店版移除自更新入口、调度和安装执行路径，由商店更新；独立版原有安装验证仍通过。 |
| 模拟器私有 API | [Device.m](../CtrlxPackage/Sources/CtrlxSimulatorBridge/Device.m)、[embed-agent-simulator.sh](../scripts/embed-agent-simulator.sh)、Package.swift | 当前调用 CoreSimulator 和 AccessibilityPlatformTranslation 私有框架的代码及 helper 不进入商店包；相关本机入口同步移除或替换。 |
| 外部代码安装 | [PluginInstaller](../CtrlxPackage/Sources/CtrlxServerFeature/Distribution/PluginInstaller.swift)、[CLIInstaller](../CtrlxPackage/Sources/CtrlxServerFeature/Services/CLIInstaller.swift) | 按 D2 处理所有可达安装入口；只隐藏按钮不能证明执行路径已去除。 |
| 身份与数据 | D3 确认的 Bundle ID、Keychain、App Group 和沙箱容器 | 采用已验证的迁移或共存方案；配对密钥、偏好、未保存内容与授权文件不会被误覆盖。 |

使用 Viewer-only 方案时，还应确认本机 Host 服务不会启动，商店包不误携带不需要的本机 helper；复用已有 wire capability 判断远端功能可用性，保持与独立分发 Host 的兼容。浏览器、模拟器的远端使用范围以 D2 和审核结论为准。

**完成条件：** 检查最终 App 及所有嵌套代码，包含签名、依赖、资源和动态加载路径。当前私有框架通过 `dlopen` 使用，仅检查链接表不够。商店版隔离 UI 验收通过，独立版 Host / Viewer 与现有自更新测试通过。

### R1：商店签名、资料和审核环境

复用现有构建管理与锁机制建立明确的商店 archive / export / validation 路径，本地准备可先进行，上传仍须先完成 D1。保留 [package-local-ios.sh](../scripts/package-local-ios.sh) 的 Development / Ad Hoc 用途，不把本地设备包当作商店包；[export-options-ios.plist](../scripts/export-options-ios.plist) 已有导出模板，但不是已验证的完整上传流程。凭证继续由维护者环境提供。

按 D3 校验两端 App ID、嵌套扩展、App Group、Keychain 与 APNs 配置。上传脚本恢复必须同时记录许可证结论和构建检查，不用无条件成功替换现有门禁。同步更新 [RELEASE.md](../RELEASE.md) 和原有许可证待办。

准备与候选包一致的截图、简介、支持 URL、隐私 URL、年龄问卷和出口合规信息。按实际销售地区检查地区要求；账户删除及支付流程依据 D4 实施，不机械采用扫描器建议。可创建账户时参照 [Apple 账户删除要求](https://developer.apple.com/help/app-review/guideline-reference/5-1-1-account-deletion)。

为审核准备专用测试 Host、Relay、可重复配对步骤及示例会话，说明本机 / 远端执行位置和 AI 服务依赖。使用无私人任务的测试环境，审核期间保持可访问；Review Notes 覆盖首次启动至主要功能，不能依赖开发者临时接管。最终上传、提交和公开发布分别记录结果；方案制定本身不触发这些操作。

## 3. 执行顺序与验收矩阵

建议按以下批次实现，完成一项后记录提交、命令、产物和验收结果；所有修复目前均为待实施。

| 批次 | 工作 | 前置条件 | 必须留下的证据 |
|---|---|---|---|
| A | I1 隐私清单；P1 数据盘点与政策草案 | 可先开始；正式政策发布需确认内容及地址 | API / bundle 对照、清单、数据表；iOS 设备目标编译与包内检查。 |
| B | P1 两端入口与授权路径修复 | 数据盘点及正式政策就绪 | 两端 UI 检查；实际需要修复的云端路径有拒绝、撤回和正常使用回归。 |
| C | M1 沙箱原型及 D2 / D3 决策 | 可与 A、B 并行；D1 / D4 同步推进 | 功能可行性表、隔离运行证据、身份和迁移决定。 |
| D | M2 商店构建隔离 | C 完成 | 最终包中禁止路径已排除；商店功能通过；独立版回归通过。 |
| E | R1 商店构建与资料 | D3、D4 完成；对应平台修复完成 | 签名 / archive / export 检查、真实 listing 检查、专用审核环境；上传仍受 D1 限制。 |
| F | 候选版本验收及审核交接 | D1、E 完成 | 下表全部适用项通过，例外有依据；保留实际审核及发布结果。 |

两端可以分别形成候选版本；iOS 的提交无需等待 Mac 商店版实现完成，但共用许可证、隐私和审核环境前置项仍需满足。

| 验证面 | 方法与完成标准 |
|---|---|
| 代码与资源 | 按变更范围运行定向单测、SwiftFormat、品牌 / 技术边界检查及 `git diff --check`。新增测试覆盖真实风险：未授权云端请求、商店包资源遗漏、商店版误启用安装器；不为纯链接位置增加机械测试。 |
| iOS | 使用 workspace 的 `Ctrlx` 设备目标；检查 App 与两项扩展。iPhone / iPad 验证配对、终端输入、附件、权限拒绝、推送与后台恢复；IPv6/NAT64、VoiceOver、大字及离线错误另留实测记录。设备编译不能代替运行。 |
| Mac | 按 D2 的能力清单，用隔离签名候选包验证沙箱文件授权、重启、窗口分离 / 分栏、配对与退出；独立版保留路径做对照回归。尚未实现的迁移不标为可回滚。 |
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
- [ ] 每个平台的功能范围、应用身份与商店分发方式已确认。
- [ ] I1、P1 完成，隐私声明与实际运行数据流一致。
- [ ] 提交 Mac 时，候选包完成 M1、M2，沙箱、私有 API、自更新与安装路径均有包级验证。
- [ ] R1 的签名、扩展、APNs、商店资料和专用审核环境通过检查。
- [ ] 候选构建、定向测试和设备验收有可追溯记录；未完成项明确列出，不计作通过。
- [ ] 完成必要上传校验后，再记录 Apple 审核结论和实际发布状态。

本次仅完成方案编写、源码入口与官方规则核对。首轮检查证据留在当前工作区 `outputs/app-store-audit-2026-12-02/`；该目录尚未提交，实施前应保留证据或对新候选重新扫描。没有新增产品修复、构建、设备验证或商店提交结果。
