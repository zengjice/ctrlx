# iOS 分发许可证审查材料

状态：待维护者与有资质的审查方确认。用户于 2026-12-02 确认目前没有 AGPL／Apple 审查结论或版权方额外授权。本文件整理事实与待答问题，不授予许可，不是法律意见。`scripts/testflight.sh` 继续拒绝上传。

## 已知来源与拟分发方式

- CtrlX 是 Gallager 的独立衍生分发，基线 `919c7772928531d4d0bb266bdf275691d361901e`（2026-08-14），见 `ProductIdentity.swift` 与项目 README。
- 根目录 `LICENSE` 是 GNU AGPL v3 文本，保留原有声明。计划通过 Apple App Store / TestFlight 分发 iOS 二进制，首发中国大陆和美国，免费下载、无 App 内注册或购买。
- Mac 不通过 Mac App Store 分发，继续现有独立 Host / Viewer 路径。iOS 通过所选 Relay 连接 Mac；源码、构建说明和相应版本关联仍需要正确提供。
- 本地工程基于 `db29e39d` 的未提交工作树，不能把这个旧提交链接当成本轮全部修改的对应源码。正式候选须先有可取得的完整源码、准确版本链接与构建材料。
- 上传限制记录于 `docs/v3.0.0/ISSUES.md`、`RELEASE.md` 与 `scripts/testflight.sh`，本轮没有删除或绕过它们。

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

## 供维护者审阅的授权询问信草稿

本轮没有发送邮件、GitHub issue 或消息。发送前应由维护者确认收件方、权利范围与措辞。

> We maintain CtrlX, an independent derivative of Gallager based on commit 919c7772928531d4d0bb266bdf275691d361901e. We are preparing a free iOS App Store and TestFlight distribution, initially in mainland China and the United States, with no in-app registration or purchases. We retain the existing AGPL notices and intend to provide complete corresponding source and reproducible build information. Before distribution, we would like to confirm the rights and obligations for this channel and whether any additional permission is needed. Could you identify the relevant rights holders and indicate whether an appropriately scoped written distribution permission or exception can be considered? We can provide the exact candidate revision, changes, dependencies and applicable Apple terms for review. We are not treating silence or this request as permission.

## 关闭条件

维护者保存可核验的书面结论或完整授权范围，在本计划记录材料位置与适用版本，再审查上传入口的改动。材料可以私密保存，但不能以一个环境变量或“已确认”口头标志替代真实依据。法律结论未就绪期间，可继续本地准备和测试，不能宣称正式分发已获许可。

原始依据：[项目许可证](../../LICENSE)、[Apple Developer Agreements](https://developer.apple.com/support/terms/)、[GNU AGPL v3](https://www.gnu.org/licenses/agpl-3.0.html)。
