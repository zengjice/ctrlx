# CtrlX Session → Room 命名迁移方案

**已确认的实施范围。** 只覆盖当前已经实现的功能，将产品中的 CtrlX Session 等价改称 Room，同时迁移对应的代码命名、CLI 入口和文档。对象身份、功能行为、数据结构与通信格式沿用现状。

本方案依据工作树 `bd17e13e` 梳理。

## 1. 为什么只需命名迁移

当前 Session 已经承载终端、Agent 和资源标签、分组、分栏、元数据、跨设备访问与工作区恢复。现有实现也已覆盖 Room 所需的基础容器职责：

- Mac 的 `LocalRoom` 和 Viewer 的 `RemoteRoom` 都会合并终端与 `ResourceRoom`，可以列出仅有独立资源的容器。
- `HostResourceRoomStore` 已在最后一个终端消失后保留仍有独立资源的条目。
- 恢复与资源引用已经使用持久 UUID，Host、配对和运行时路由也有现成的身份边界。

因此，当前功能下 Room 与原来的 CtrlX Session 一一对应。改称 Room 不要求建立新实体、增加一份 Room 目录、扩展协议能力或调整生命周期。跨用户、跨 Host 协作仍是单独的后续功能，不能把改名视作这些功能已经实现。

代码中的身份机制并非处处相同：视图分组和部分偏好仍按名称索引，恢复及资源引用使用 UUID。本次保留各自语义，不顺带统一为 UUID，也不迁移这些索引。

## 2. 改名范围

| 范围 | 处理方式 |
|---|---|
| Mac Host、Mac Viewer 和 iOS 界面 | 将指代工作空间容器的 Session 改成 Room，包括列表、创建、切换、重命名、关闭、设置、快捷键说明、提示和无障碍文案。操作结果保持一致。 |
| 产品层 Swift 命名 | 对应的类型、文件、属性和调用点使用 Room，例如 `SessionListView` → `RoomListView`、`SessionTabLayout` → `RoomTabLayout`。承载产品容器的本地和 Viewer 模型分别改名，保留原有字段类型、分组方式及本地/远端职责。 |
| CLI | 沿用当前扁平命令结构，提供 `list-rooms`、`new-room`、`select-room`、`current-room`、`close-room`、`room-state` 和 `--room`。旧命令与 `--session` 作为兼容别名，调用同一实现；目标解析仍按现有规则，不借改名新增 ID 契约。 |
| 当前文档、技能和测试 | 更新用户操作说明及产品层术语。历史记录保留原貌；愿景文档明确区分已有 Room 容器与尚未实现的协作能力。测试随源码改名，原有行为断言继续成立。 |

先按含义识别引用，再改名。tmux 的真实 session、Agent 原生对话、`URLSession`、SSH 会话等继续使用 Session。协议或旧数据中的兼容名称也允许保留。验收目标是产品抽象统一，而不是让源码里完全没有 `session` 字符串。

## 3. 兼容方式：沿用已有格式

这里的“迁移”主要是代码命名与入口兼容，不需要重写用户的数据。

- **持久化。** 继续使用原存储路径、偏好 key、快照结构和 tmux option，包括 `sessionTabLayouts`、`@ctrlx-recovery-session`。已有 UUID、名称索引、布局、草稿和自定义快捷键原位读取。Swift 属性改名涉及序列化时，用 `CodingKeys` 映射回旧键；持久化枚举的原始值也保留。
- **网络协议。** 保留现有消息类型值、JSON 字段和命令编码。Swift 类型改名不自动更改线上格式；需要保留编码名的枚举可保留边界处的旧 case。继续使用原 Host/Viewer 协议，不新增 Room 目录或能力协商。
- **CLI 与本地 API。** 新 CLI 名称继续调用现有 `session.*` RPC，保留机器可读 JSON 字段。这样新命令可访问旧 Host，旧脚本可访问新 Host。底层 API 保留旧拼写作为兼容契约，用户帮助与示例优先展示 Room 入口。
- **存量对象。** 不重新创建 tmux session、不分配新 Room UUID，也不搬动用户标签。分离窗口、共享布局、私有布局、文件夹模板、Workflow 和通知路由继续使用原实现。

只在确有外部调用者的入口保留别名。内部源码一次性更新引用，避免长期维护两套 Session/Room 实现。序列化及别名兼容需要实际验证后才能报告通过。

## 4. 实施和验证

1. **盘点引用。** 将相关 Session 引用分为产品命名、底层技术概念和外部兼容字段，列清改名边界。
2. **等价重命名。** 更新 Mac/iOS 产品界面及对应 Swift 类型和调用点，保留业务逻辑、身份、排序和生命周期。
3. **兼容入口与文档。** 增加 Room CLI 名称及旧名称别名，固定持久化和通信编码，更新当前文档与随 App 分发的技能。
4. **验证。** 运行受影响的单测、格式和仓库边界检查，编译 Mac 与 iOS 设备目标。重点检查旧快照读取与编码结果一致、旧 CLI/JSON 契约、新旧 Host/Viewer 编解码，以及创建、改名、关闭、分栏、分离窗口和恢复的既有行为。记录实际执行的界面验证，不把编译通过当作交互通过。

实施遵循 [仓库工作流](../CONTRIBUTING.md)。

## 5. 代码依据

| 入口 | 当前职责 |
|---|---|
| [Mac 容器模型](../CtrlxPackage/Sources/CtrlxServerFeature/Models/LocalRoom.swift)、[Viewer 容器模型](../CtrlxPackage/Sources/CtrlxCommon/Models/RemoteRoom.swift) | 按会话归集终端窗口，合并独立资源条目。 |
| [资源模型](../CtrlxPackage/Sources/CtrlxNetworking/Models/ResourceTabs.swift)、[Host 资源生命周期](../CtrlxPackage/Sources/CtrlxServerFeature/Services/HostResourceRoomStore.swift) | 持久 UUID 与仅资源容器的保留。 |
| [工作区身份](../CtrlxPackage/Sources/CtrlxNetworking/Models/WorkspaceIdentity.swift) | Host、配对、恢复身份与运行时边界。 |
| [标签布局存储](../CtrlxPackage/Sources/CtrlxServerFeature/Services/HostRoomTabLayouts.swift)、[恢复元数据](../CtrlxPackage/Sources/CtrlxServerFeature/Services/WorkspaceRecovery/WorkspaceTmuxClient.swift) | 需保留的偏好 key 与 tmux option。 |
| [CLI 命令](../CtrlxPackage/Sources/CtrlxCLI/Commands/RoomCommands.swift)、[消息编码](../CtrlxPackage/Sources/CtrlxNetworking/Models/WebSocketMessage.swift) | 兼容命令入口和现有线上编码。 |
