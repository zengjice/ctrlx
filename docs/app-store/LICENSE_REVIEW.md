# iOS 分发许可证审查材料

状态：2026-12-03，维护者明确要求推进 App Store 审查，不等待 Gustavo 回复；本次首发改为美国，中国大陆后续补齐材料再开放。不把联系某一位上游作者设置为提审准备的前置条件，也不将该推进决定记为已取得额外授权或法律审查通过。本文件保留已知许可证事实与待核实事项，TestFlight 不在本次范围内。

## 已知来源与拟分发方式

- CtrlX 是 Gallager 的独立衍生分发，基线 `919c7772928531d4d0bb266bdf275691d361901e`（2026-08-14），见 `ProductIdentity.swift` 与项目 README。
- 本地为浅克隆。GitHub 公共 API 从[本地浅边界的上游提交](https://github.com/gpambrozio/Gallager/commit/c7916df76208a47e829f78d0873d8abda18c4a7b)向前枚举出 754 个提交，作者字段包含多种身份和自动化账户。提交记录有助于追溯代码来源，不能据此认定各代码段的版权归属或授权范围。
- 根目录 `LICENSE` 是 GNU AGPL v3 文本，保留原有声明。本次推进 Apple App Store 的美国首发，免费下载、无 App 内注册或购买；中国大陆及 TestFlight 不随本次开放。
- Mac 不通过 Mac App Store 分发，继续现有独立 Host / Viewer 路径。iOS 通过所选 Relay 连接 Mac；源码、构建说明和相应版本关联仍需要正确提供。
- 当前可供审查的发布源码为 [`v3.1.13`](https://github.com/zengjice/ctrlx/tree/v3.1.13)（`d592d9bd47995c59a5a3987cd32df89a27378fde`）。正式上架时以实际 Store 构建为准，提供与该构建对应的源码和构建材料。
- 原有上传限制记录于 `docs/v3.0.0/ISSUES.md`、`RELEASE.md` 与 `scripts/testflight.sh`。这些历史记录不能被表述为 Apple 要求必须取得 Gustavo 的个人授权；当前 App Store 推进决定见本文开头。未修改 TestFlight 脚本；本次按维护者明确指令使用 Apple 的 App Store Connect 上传入口。

## 当前候选与下一步

- 本轮 Store 候选为 3.1.13 (129)，在隔离工作区固定源码。模拟器首次安装发现未配对页面缺少 `IOSShareInbox` 环境导致崩溃，已在 `ec0b31a7` 修复；`bcd9ef271a15df87675b351a74a53285073b7503` 再补齐未配对页面的隐私说明入口，iPhone／iPad 原生打开和关闭验证通过。最终提交的归档、签名导出已完成，先前导出的包不再作为提交候选。本地最终 IPA 的 SHA-256 为 `119e81014392af4ada7d5086e85018cb3b23b88fa04fc6662161523a1494bcb1`。
- 对应源码已推送到公开 `app-store-review` 分支，固定提交入口为 [bcd9ef27](https://github.com/zengjice/ctrlx/tree/bcd9ef271a15df87675b351a74a53285073b7503)。原有 `v3.1.13` 标签不是这次 Store 候选的对应源码，不用它替代最终提交。
- 首次上传因 Xcode 账号权限失效而中止，维护者重新登录后，2026-12-03 11:48 CST 的重试返回 `Upload succeeded` 和 `Uploaded package is processing`。构建已交给 Apple 处理，尚未提交 App Review；没有开启 TestFlight 测试。
- 保留 AGPL 与上游署名，核对源码入口及实际包含的依赖通知。App Store 对开源代码的要求仍需按实际合同和许可证履行，Apple 接受构建或通过审核不等于版权方授予例外。
- 不向 Gustavo 发信或等待回信。优先完成后台资料、美国地区配置、审核访问、截图、候选包与真机验收，分别记录 Apple 实际返回的上传和审查结果。

## 提交给审查方的附件清单

1. 实际候选提交、完整对应源码、构建脚本与包锁文件、iOS App 与两项扩展的签名／archive 检查记录。
2. Gallager 基线、相关贡献历史、版权声明和额外授权（如后续取得）。不能假定只联系一位维护者就覆盖所有权利。
3. 当前 Apple Developer Program License Agreement、适用的免费 App 分发条款、用户许可和 TestFlight 条款的具体版本；实际签署材料留在维护者环境。
4. `THIRD_PARTY_LICENSES.md`、两端 Licenses 页面、App 真正包含的第三方代码／资源及其具体版本与完整通知。
5. 计划如何提供对应源码、构建与安装信息，商店分发机制和用户权利如何满足适用许可证；用户账号、签名和加密信息不进入公开附件。

上述材料中，本轮已准备本地 archive 记录、锁文件与代码来源入口；正式提交、签署条款及权利人许可仍未取得。

## 需书面回答的问题

- 现有作品及其依赖的授权范围是什么？在拟采用的 Apple 分发条款下，是否可以按当前许可证履行全部义务？
- 商店／TestFlight 的签名、复制、使用范围、DRM、附加条款和安装方式，对对应源码及用户权利有什么具体影响？请结合实际合同与许可证文本判断。
- 若需要额外授权或例外，哪些权利人需要同意，覆盖哪些文件、版本、贡献与分发渠道？后续修改是否仍在范围内？
- 许可证通知、来源链接和第三方完整文本应如何随实际二进制提供？目前只有仓库链接的项目是否需要随包增加文本？
- 中国大陆和美国首发是否需要额外地区处理？出口合规、AI／ICP 材料另行处理，不等同于开源分发授权。

## 结论记录

本文件不宣称 AGPL／Apple 条款兼容性已获法律确认，也不宣称获得版权方例外。后续如取得具体结论或授权，记录材料位置、覆盖版本与实际范围。当前没有对外发送授权询问；此前的 Gustavo 询问信草稿已从执行步骤中移除。

原始依据：[项目许可证](../../LICENSE)、[Apple Developer Agreements](https://developer.apple.com/support/terms/)、[GNU AGPL v3](https://www.gnu.org/licenses/agpl-3.0.html)。
