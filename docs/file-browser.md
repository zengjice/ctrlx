# Host-backed Files tabs

## Mac Host file access

The first foreground Sessions window, after tmux and launch-at-login setup,
offers a Full Disk Access guide. It opens a separate, non-modal window that does
not block application quit or remote updates. Closing it skips further automatic
prompts, including after relaunch; Settings → General → Host File Access always
offers the guide again. Background launch defers the introduction until CtrlX is
active, and isolated E2E apps suppress it.

The guide opens System Settings → Privacy & Security → Full Disk Access and can
reveal the running CtrlX app in Finder so the user can add the correct copy.
macOS requires the user to enable access; CtrlX does not grant it or automatically
restart. The stored flag records only that the guide was presented, not that
permission was granted. There is no supported public Full Disk Access status API;
CtrlX does not probe private TCC databases or display an inferred authorization
status. Existing file error handling and macOS folder consent remain effective
until the user grants access.
See Apple's [permission guidance](https://developer.apple.com/forums/thread/114452)
and [Privacy & Security settings](https://support.apple.com/guide/mac-help/mchl211c911f/mac).

## Independent human resource tabs

Capable Hosts publish `independentResources` separately from the legacy pane
catalog. Human **New Files**, **New Browser** and **New iOS Simulator** each create
a new tab belonging to a stable Host/session UUID, without a source pane. Agent
resources retain their pane/process ownership. Human tabs participate in the
top-level order; Agent resources retain their source groups. Mac split, detach,
return and whole-session windows also accept resource-only workspaces.

On Mac Host and Viewer, the directory/preview divider has an 8-point drag area.
The directory starts at 280 points; its chosen width is local to the view and
survives file selection and preview refreshes. Window resizing clamps both
columns to the available space without replacing the chosen width. The divider
also supports accessibility increment/decrement actions.

File references resolve against the captured source terminal on the Host, then
reuse the most recently selected human Files tab in this client window/session.
They never rebind that tab to the source terminal. Explicit New and artifact
preview **Open in New Files Tab** create another tab; Mac Command-click on a
terminal file reference opens it in Files instead of the artifact preview, and
Option-click requests a new Files tab directly. The click's modifiers are retained
through deferred activation, so releasing the key does not change the destination.
On iOS, long-press a file
reference and choose **Open in New Files Tab**. URL links create a new human
Browser page. Files offers **Send Path to Agent…**, with an explicit live
same-session recipient and no Return key.

Closing the last terminal keeps a session with independent resources. New
Agent/Terminal recreates tmux under the same stable session UUID; a reused name
cannot inherit resources. Explicit Close Session confirms and closes both
terminals and resources. The final resource removes an otherwise empty session.
Recovery schema 2 retains independent Files identities and migrates version 1;
Browser/Simulator runtime restoration and authorization are not persisted.
On iOS, ordinary session entry clears the cached Files selection and uses the
session's valid terminal selection. Explicit workspace recovery keeps its saved
selection. Only a complete Host snapshot confirming a resource-only session may
select the first resource automatically; a temporarily empty terminal list is
not sufficient. Later catalog updates preserve the user's current choice.
Confirmed resource-only selection takes precedence over stale terminal recovery
markers left by closing the last terminal.
Older Viewers see only the legacy pane catalog; older Host entry points retain
their former pane behavior. The pane rules below describe that compatibility path.

## iOS system sharing into CtrlX

CtrlX appears in the iOS share sheet for up to five photos/files per share.
The Share Extension streams temporary provider representations into the private
App Group inbox and publishes only complete batches. It does not connect to a
Host or send terminal input. The source app's originals remain unchanged.
Photos are limited to 20 MiB each; ordinary files and the whole batch are capped
at 1 GiB. Folders and symbolic links are rejected.

After saving, open CtrlX. Shared photos appear as **Add Shared Photos to This
Agent** above the selected Agent's input controls, reusing image preparation,
preview and the guarded encrypted attachment command. They do not press Return.
Ordinary files appear as **Upload Shared Files Here** in the selected Files tab,
using its current Host directory and existing chunked upload/cancellation flow.
There is no Agent-versus-Files picker. The Sessions screen reminds the user when
items are waiting; switching Hosts or panes does not retarget an accepted photo
request. Only individually confirmed transfers remove inbox copies. Failed or
cancelled items remain available for retry; Discard removes only local copies.

The extension does not launch the containing app: Apple exposes URL opening for
Today/iMessage extensions, not Share Extensions. See
[the extension-context API](https://developer.apple.com/documentation/foundation/nsextensioncontext/open(_:completionhandler:)).
The extension uses the existing App Group and a separate `.share` bundle ID;
local device packaging requires the matching profile described in [Release](../RELEASE.md#gravtice-identity-transition).

## Mac 本机 IPA 安装

Mac Host 和 Mac Viewer 均可从菜单「File → Install IPA on iPhone…」选择当前 Mac 的
本地 IPA，并安装到当前 Mac 通过 USB 连接的设备。Mac 本机文件浏览器的 `.ipa` 右键菜单
也有「Install on iPhone…」。Viewer 的安装器不使用远端 Host 路径或设备；这里不涉及
Relay 或远端设备控制协议。

CtrlX 注册为 `.ipa` 文件的可选打开应用。每次运行首次显示 Sessions、完成 tmux 和登录启动
引导后，检查当前默认应用；已是 CtrlX 或关闭提醒时静默结束。提示提供 Set as Default、
Not Now 和 Don't Ask Again；Not Now 仅跳过本次运行，Settings → General → IPA Files
可以查看当前默认应用、手动设置及恢复提醒。提醒使用独立的非模态窗口，保留原有按钮，
可继续操作主窗口，也不阻止应用退出或远程升级；关闭后本次运行不再显示。
后台启动或锁屏时保留待展示提醒，等应用回到前台再显示；窗口不自动恢复，也不添加新建窗口命令。
设置前说明 macOS 可能再次确认；等待时可以 Close 关闭 CtrlX 提示，不撤销已发出的系统请求，
结果可稍后在设置页查看。系统取消只显示普通说明，真正失败才显示错误并允许重试。
完成后重新读取关联，只有确认为 CtrlX 才显示成功；启动提示保留成功信息，点击 Done 关闭，
设置页同步显示结果。仅关联 `com.apple.itunes.ipa`，不改变 ZIP 或其他文件类型。

Finder 双击、Open With，以及 Files 的 Download and Open 均遵循系统关联。
收到本机 IPA 打开事件后（包括冷启动）显示安装器并选中该文件；不同文件使用各自窗口，
不会覆盖正在安装的文件，同一文件复用已有窗口。这里只准备安装，仍需用户选择本机
USB 设备并点击 Install。Files 的下载流程不增加 IPA 分支，Viewer 不会转到远端 Host 安装。
文件打开事件统一由应用代理接收，再按 URL 显式打开安装器；应用的 Scene 集合统一禁用
SwiftUI 的外部事件自动开窗，避免顺次回退到 Workspace、空安装器或其他窗口。
正常启动展示、窗口恢复及菜单或工作区操作中的显式开窗继续使用各自原有规则。
E2E 模式禁止真实关联写入，不自动显示默认应用提示。

安装窗口展示包名称、Bundle ID、版本、大小、USB 设备、持续输出和结果。
安装成功或失败后会弹出结果提示；成功时包含 App 和设备名称，失败时显示错误原因。
确认提示后保留窗口内结果和日志；Stop Waiting 继续显示取消等待的说明，不弹安装成功提示。
安装成功后 Install 按钮置灰，关闭并重新打开安装页后恢复；失败或停止等待后可以重试。
范围为不超过 2 GiB、含一个主 iPhone App、签名资源和 embedded.mobileprovision 的 IPA；设备负责最终
校验签名与描述文件。设备需解锁、信任本机，并按分发类型满足 Developer Mode / 开发者
信任要求。CtrlX 不登录 Apple ID 或重新签名。

读取元数据仅提取有界的主 App Info.plist，识别 Simulator 包、多个主 App 和缺失签名资源。
安装时创建私有副本并重新检查元数据和 SHA-256，随后重新查验选中的 USB UDID，并通过
`idevicepair validate` 检查配对。配对不可用时尝试一次 `pair`；用户需在手机上完成解锁和
信任确认，失败则在传输前停止；不执行 `unpair` 或自动重试安装。安装
进程必须同时返回成功和设备的 `Install: Complete` 确认；不以退出码 0 单独判断成功。
每台 Mac 同时运行一个安装任务。关闭窗口、正常退出应用或 Stop Waiting 会取消等待并回收本次子进程，
设备可能继续完成安装，因此不自动重试或声称回滚。临时副本在任务收尾后清理。
设备枚举、信息读取、配对校验和配对进程也支持取消并保留输出上限；校验返回后和启动
配对前再次检查取消状态，避免停止等待后继续请求手机信任。

原生组件由 `bash scripts/build-device-installer.sh` 从固定版本、SHA-256 校验的源码构建，
Mac 打包脚本先构建组件，Xcode 的 Embed Device Installer 阶段复制四项工具、依赖库和
许可证。用户运行时不需要 Xcode、Homebrew 或 Apple Configurator。首次直接 Mac
workspace 构建前也需执行该脚本；源码构建另需 CMake 和 pkg-config。所有构建继续遵循
本工作区的操作锁。

2026-10-27 本机验证：取消修复后的 21 项安装/进程专项测试和 arm64 Mac Debug workspace
构建通过。假设备命令覆盖四个准备阶段的取消，核对父子进程退出、无后续命令和输出上限。
首次集成的 14 项构建锁测试通过；安装组件移至独立目录后，在仅系统 PATH、无有效 developer directory
的环境下通过四项工具的加载、签名和 USB 枚举检查。实体 iPhone（iOS 27.2）已识别，
菜单、窗口、设备选择、文件选择和包信息展示已验证。取消修复前的实机验收中，首次安装在传输前因 `Invalid HostID`
停止；手机解锁后配对验证直接通过，未执行重新配对。通过安装窗口将签名的 CtrlX
3.0.109 IPA 安装到该手机，收到 `InstallComplete (100%)` 和 `Install: Complete`，
窗口显示安装成功；设备应用记录确认安装包已替换，随后启动成功。本轮取消修复未重复
实机安装或原生 UI E2E。另一台无 Xcode 的 Mac 尚未进行实机验收。

## Viewer 剪贴板

Mac / iOS Viewer 的 Copy Path、Copy Text、Copy Image 写入当前 Viewer 的系统剪贴板。
图片预览支持复制；Mac 聚焦图片后可用 ⌘C。Paste Image（Mac 也支持粘贴命令）把
剪贴板图片上传到点击时捕获的 Host / 目录，使用已有分块上传、校验和及原子发布。
切换来源或目录会取消未完成上传；不覆盖同名文件。它不解释剪贴板里的路径为本地文件，
也不提供跨机器文件夹剪切。文本预览仍为只读。

iOS Files 的图片内容预览支持本地双指缩放（适配至 4 倍）、放大后的单指移动，
双击可放大至 3 倍或恢复适配。文本预览支持双指调整阅读字号
（默认字号的 1–3 倍）；Markdown 使用 WebKit 原生页面缩放和文本选择。字号状态
仅属于当前预览，换文件或旋转 / 改变视图尺寸后恢复默认。PDF / Office 沿用原生预览手势，目录列表、
工具栏和文件内容不受缩放影响。预览截图捕获当前可见的缩放 / 字号结果。

共享图片限制为原始 384 KiB、JSON 编码后 576 KiB（含 Base64 和斜杠转义）；同时满足
两项限制的 PNG/JPEG 保留原字节和像素尺寸，Mac 在 TIFF 之前读取原始 JPEG。
超限图片重新编码，必要时等比缩小并保留透明度。
普通文件导入继续使用原有文件上传能力，不受剪贴板图片限制影响。

Mac Host, Mac Viewer and iOS share `WorkspaceFileBrowserView`.
Mac Files exposes **New Folder…**, **Upload Files…** (local **Import Files…**) and
**Paste Image** as independent toolbar icons with tooltips and accessibility labels.
The More menu retains source-directory navigation and hidden-file visibility;
**Copy Directory Path** is removed from that Mac menu. iOS keeps its menu actions.
Right-click a terminal window tab on Mac Host/Viewer and choose **Open Files**.
On iOS, the current terminal has a compact icon row below its title:
**New Agent…**, **New Terminal**, **Open Files**, **Open Browser on Host**,
**Open iOS Simulator**, **Fork** and **Fit Terminal to Screen**. The title opens
the **Tabs** list; terminal rows contain only the name and selection mark and
retain long-press reordering. The icon row scrolls horizontally when its actions
do not fit the available width. Switch to a terminal before using its actions.
The top-right **More** menu combines terminal copy/session controls and per-pane
**Touch Mode** with rename, close and the open/Fork actions, including **Open
Another Files Tab**. Fit retains its existing Host-wide resize behavior; moving
the control does not change the resize command.
On an independent-resource Host, the simulator shortcut creates a new human
device in the session. With an older Host it uses the existing pane picker/default
under `supportsPaneSimulator`; Hosts without creation support can still expose
existing devices. The Viewer shows opening progress and can stop waiting without closing
the shared Host device.
New Terminal / Agent are available directly in the iOS icon row and remain at
the bottom of the Tabs list. Mac `+` and iOS Tabs also offer New Files, Browser
and Simulator when the Host advertises independent resources.
Each session can keep multiple independent Files tabs alongside terminals and
web browsers. On Mac, these are ordinary reorderable, closable, splittable tabs.
Mac Host and Viewer also support dragging Files, Browser and Simulator tabs out
into independent windows, or using **Open in Separate Window**. The same
Host/session tabs can merge or move back. Closing the native window returns its
tabs; closing a resource tab closes that resource. Moving a tab preserves its
state and source pane binding, without moving the source terminal.
Detached Agent/Terminal, Files, Browser and Simulator tabs also expose a **−**
(**Return to Main Window**) button. It returns only that tab and selects it in
the main window; the last returned tab closes the empty detached window.
Mac tab titles use the system body size for better readability.
On updated Hosts, **Open Files** always creates an independent tab; terminal
file links reuse the most recently selected independent Files in this window.
New Files and Browser tabs opened from terminal links stay in the source native
window, including detached windows, on both Mac Host and Viewer. Creation replies
establish that placement before catalog synchronization; a late reply does not
select its tab if the user has already switched away. This placement does not
bind an independent resource back to the source pane.
Older Hosts retain pane-default reuse and **Open Another Files Tab**. Tab identity and source routing belong to the Host;
directory, preview, ordering, split placement and selection belong to each client.
On iOS, a Files tab fills the session content area. The title opens a native
medium/large tab-list sheet without a nested navigation stack. List selections are
applied after dismissing the sheet; toolbar actions run directly for the current
window, resolving its stable ID again before opening a sheet or alert.
On iOS, Files, Host Browser and iOS Simulator tabs expose **Close Tab** directly
in the shortcut row, with no top-right **More** menu. Pane-bound resources and
resources opened from a terminal show a return button. Opening a path in a reused
Files tab updates its return destination to the latest source pane on this iPhone.
Closing uses the current resource's stable tab ID. The source action is unavailable if
that terminal is gone; Close stays in the row. The tab list keeps its per-resource close menus, including
Simulator. Host-backed close actions require a connection; simulator closing also
requires the Host's `supportsSimulatorClosing` capability. An older Host shows
that close action disabled. Closing a shared resource removes it on the Host and
all Viewers; it does not close its source terminal. Simulator closure shuts down
the device after recording cleanup. Terminal/Agent close menus and confirmations
use **Close Tab** on both platforms; the final terminal tab still asks to close
the entire session.
On iOS, these three resource tabs also start their shortcut row with **Go to
Agent Tab** or **Go to Terminal Tab**, based on the bound pane's current Agent
state. The existing Agent/Terminal icon carries a small return-arrow badge.
It focuses the exact bound pane and keeps the resource tab open. The source is
resolved again when tapped. **Close Tab** sits at the other end of the row and
uses the existing connection, capability and in-progress checks. Agent and
Terminal tabs retain their top-right **More** menu.
Files rows expose only their own selection/close actions, not terminal operations.

### Mac Git tab

Open the session's Git tab with **+ → Open Git**. It supports the close button
and **⌘W**, including in the right split. Closing returns to the remaining
content without closing tmux windows or changing the repository. Reopening
reuses the session's Git view state, including an unsent commit message.
New sessions do not open Git automatically, including when inheriting a saved
folder layout. Workspace recovery preserves explicitly open tabs; a closed Git
tab stays closed. Closing a file that came from Git returns there only while
that Git tab is still open.

### Resource-kind tab groups and unified Room layout

Files, Browser and Simulator tabs are automatically grouped by resource kind in
canonical order (`Files → Browser → Simulator`), with at most one automatic
capsule per kind (per split side on Mac). Even a single resource tab folds into
its kind capsule. Terminals and session Git stay top-level ahead of automatic
resource groups by default. Each resource still preserves its `sourcePaneID`
(for source badges, return-to-source, screenshot annotations and Agent control)
and optional `sourceRoomID` (for Room attribution).

- **Ordinary Folder**: aggregates only that Host and physical session's
  resources and persists shared ordering/groups in `RoomTabLayout` (advertising
  `supportsResourceKindGroups: true` and keying automatic groups as
  `resource:files`, `resource:browser`, `resource:simulator`).
- **Unified Room (Mac & iOS)**: aggregates all member Agents' resources across
  all connected allowed Hosts (`sourcePaneID != nil` attributed by durable
  `(hostID, paneID)` membership) plus manual resources opened from that Room
  (`sourceRoomID == room.id`). Manual resources opened from a Folder
  (`sourceRoomID == nil`) stay visible only in that Folder and never leak into
  unified Rooms; manual resources opened from a Room stay visible in that Room
  and its physical Folder without leaking into sibling Rooms sharing the Folder.
  Unified Room tab order and cross-Host manual groups sync via
  `WorkspaceRoom.tabLayout` (Relay SQLite `rooms.tab_layout_json` and
  self-hosted `HostWorkspaceRoomStore`, gated by
  `WorkspaceRoomsSnapshot.supportsTabLayout`).

Clicking or tapping an automatic or manual group capsule body directly selects
its current or last-selected member; clicking or tapping the chevron opens the
member list (with Host and source-terminal/Agent badges). Dragging a whole group
moves the group as one unit while preserving membership. Dropping a single tab
onto an automatic resource group header merges **only with the currently
displayed member**, leaving remaining members in the automatic resource group;
dropping onto a manual group header joins the full manual group. Ungrouping or
dragging a resource out of a manual group returns it to its automatic resource
group.

Previous/next from a top-level tab visits top-level terminals and manual groups.
Within an automatic resource group it cycles visible siblings; at either
boundary it returns to the tab's live `sourcePaneID` when present. On iOS,
horizontal swipes over the top tab title switch siblings inside the active
resource group; tapping the title opens Tabs. Browser/Simulator content
gestures, terminal swipe navigation and the bottom bar's vertical gestures
retain their existing behavior.

During partial catalog delivery, reordering replaces only the current group's
visible members in the saved order; missing IDs and other groups keep their slots.

## Directories and lifetime

- Independent Files uses an explicitly supplied directory or the session directory.
  The older pane-bound creation path captures a pane in the action's window: prefer the
  focused pane only if it belongs to that window, then its active/first pane.
  Focus in another window can never redirect the initial directory. iOS captures
  the stable window ID and resolves the target again before the action; a
  closed target fails rather than falling back to the currently selected window.
  The Host resolves the agent's
  project directory, then a fresh `pane_current_path`, then its home directory.
  The Viewer never interprets a remote path against its own disk.
- Once opened, its directory does not follow later `cd` operations. **Source Pane
  Directory** explicitly resolves it again. Up, Home and the path field navigate
  independently in each tab.
- The compatibility pane-bound path in `HostFileTabService` allocates UUIDs and
  coalesces normal opens by source pane
  and human group, not by directory, window or requesting Viewer. It validates
  fresh pane membership before lookup/creation; reuse remains possible at the
  30-tab session limit. Source moves/renames update descriptors without changing
  UUIDs. Closing a shared tab or removing its source pane removes it on all clients.
  Opens capture the source's persistent pane and tmux incarnation before any path
  lookup or queued UI work. Capable Viewers send that identity in
  `CommandMessage.expectedWorkspacePane` under `supportsWorkspaceInputIdentity`;
  the Host checks it against fresh metadata before reusing or allocating a tab.
  A newer published route snapshot invalidates an older pending source query.
  Late replies are checked again before client adoption, including after catalog
  refresh. Reused numeric pane IDs cannot inherit old tabs; a live pane move keeps
  its Files UUID. Peers without the identity capability retain legacy behavior.
  Source-directory and repository-link reads retain the same source binding.
  The Host checks the actual tmux incarnation/persistent pane in the directory
  query and again after filesystem work, so a stale published pane cache cannot
  admit a replaced terminal's result. Viewers check before sending and after the
  reply. Explicit absolute-path navigation/previews and Home without a source
  pane remain independent of terminal lifetime.
  With workspace recovery enabled, the Host restores catalog UUIDs only after
  mapping their saved persistent session/window/pane identities to live routes.
  The client restores its directory, expanded folders and selected file separately;
  an unavailable file keeps its selection and reports the read error. Without
  recovery the Host starts a fresh catalog. Persisted raw tmux IDs alone never
  resurrect tabs. Implementation and acceptance status are tracked in
  [workspace recovery](v3.0.76/IMPLEMENTATION_PLAN.md).
- `SessionStateMessage.supportsPaneFiles` / `fileTabs` advertise the catalog.
  `BrowseFiles.tabs` opens/closes through the same service as local Mac actions,
  off the terminal keyboard receive loop. Old Hosts reject these actions before
  transmission; no new Relay message type/deployment is needed. Pre-existing
  device-private tabs are preserved as legacy tabs, not guessed into Host ownership
  by directory. Shared tab IDs are not independently restored from private layouts.
  A Host catalog arriving before first entry does not suppress private restoration:
  saved private tabs merge with the existing Host models without replacing their
  navigation or selection. Persistence excludes Host-owned Files identities.
- iOS retains each live Files workspace at the app level, keyed by Host and
  session, rather than recreating it with the session detail page. Returning to
  the session list and re-entering keeps the same tab objects;
  entry still starts at the Host's active terminal window. Full Host snapshots
  reconcile the Host catalog, including while the session page is closed.
  Host/transport disconnect and connection replacement keep identity/navigation,
  while releasing hidden preview buffers. Only a fresh Host catalog or unpairing
  removes those identities. Mac shares a presentation registry across its main and
  detached workbenches, so one Host ID cannot create duplicate local tabs.
  Session-state publication and recovery identity/ownership remapping run in the
  same MainActor turn before SwiftUI reconciles the Files catalog. Do not queue
  that callback into a separate task: new runtime numbers can otherwise route
  through an old native-window owner during Host reconstruction.
  Reusing Files from another workbench moves the live tab and triggers the same
  selection/split repair and empty-workbench cleanup as a cross-window tab drag.
- On Mac, closing the selected left Files tab returns to its live source window
  and requests automatic terminal Fit. Host catalog and close-reply ordering do
  not duplicate this completion. A background/unselected tab, failed close,
  transfer to another workbench or passive removal from another client never
  steals focus or requests Fit. Remaining right-side content, including local
  Git, keeps a valid selection.
- Refresh is explicit. There is no background directory polling. Each live Files
  tab owns its current native preview independently of the workbench view.
  Switching tabs detaches the preview and pauses video/preview transfers; returning
  validates Host metadata and reuses the preview container/data and video player
  when its revision is unchanged. SwiftUI may recreate internal controls; reading
  positions are reapplied when those controls mount.
  Across the app, at most two hidden previews are retained in least-recently-used
  order; visible previews are not evicted. NSCache pressure eviction can release
  hidden previews sooner. A reclaimed preview retains only one current-file
  checkpoint (text/Markdown scroll offset, PDF page/point, video time and mute).
  Those checkpoints are in memory, not added to layout/recovery history. Other
  system-preview state, such as Quick Look's internal navigation, is not restored.
  Closing a tab releases its preview/player; selecting another file, refresh or a
  changed file revision resets the checkpoint. Source/connection changes discard
  old native callbacks and players before reuse. Local previews may also reuse
  the Host's bounded, revision-checked file-data cache.

`HostFileTabServiceTests`, `IOSFileBrowserWorkspaceStoreTests` and
`DetachedTerminalWindowsTests` cover concurrent reuse, extras, re-entry/reconnect,
Host isolation, route migration, close propagation and split-selection repair.
Protocol/connection tests cover absent capabilities and encrypted catalog/command
transport. Actual multi-device tab switching still requires paired-client acceptance.

## Supported operations

### Explicit terminal file links

Image (`png`, `jpg`, `jpeg`, `gif`, `heic`, `webp`, `tiff`, `bmp`, `svg`),
Mermaid (`mmd`, `mermaid`) and Markdown (`md`, `markdown`) references open a
client-local preview on Mac Host, Mac Viewer and iOS. No Files catalog entry is created and terminal selection,
layout and viewport are preserved. macOS uses an independent, movable,
resizable window that can be placed on another Space while the workbench remains
interactive; it also supports pinch zoom and Escape. iOS uses a sheet with
pinch/double-tap zoom, full-screen viewing and swipe-to-dismiss.
The toolbar’s Refresh button reloads the file from the Host. After reconnecting
to a Host without stable pane identities, open the terminal link again.
The More menu provides Fit, Copy Image, Share Image and Open in Files. Mermaid
also offers Diagram/Source and Copy Source. Images show a bounded static preview
(first frame for animated formats, at most 4096 pixels on the longest side).
SVG previews require UTF-8 source up to 512 KiB. The viewer renders the sanitized
SVG in an isolated image and uses the same static PNG for preview, copy, and
share. The PNG preserves transparency. For SVGs with a view box and no fixed
size, the longest edge is 4096 pixels. The SVG source remains available through
Files.

Mermaid 12.2.0 is bundled and rendered in a nonpersistent system WKWebView on
the viewing device, following that device's appearance. It does not require the
Host's CEF runtime or an online renderer. The isolated document blocks network
access and navigation, uses strict Mermaid rendering, limits source to 64 KiB
and 500 edges, and times out unsuccessful rendering. Invalid diagrams retain
their source view. The pinned upstream bundle, hash and license are under
`CtrlxCommon/Resources/ArtifactPreview`; upstream dependency notices are retained.

Markdown uses bundled Marked and DOMPurify in the same isolated viewer. It supports
headings, lists, tables, task lists, code blocks, inline Mermaid and workspace
images. UTF-8 source is limited to 512 KiB. Preview/Source, Copy Source, Share Markdown
and Open in Files are available; sharing exports the original Markdown, not a
self-contained archive. Common static HTML is sanitized and rendered, including
image tables, aligned paragraphs, inline formatting and collapsible `details` /
`summary` sections. Image widths and table column widths are preserved; HTML
images use the same validated Host loader and shared image budget as Markdown
images. Scripts, event handlers, custom styles, embedded frames, forms and media
players are not rendered. Fenced or inline HTML code remains literal source.
Up to 16 Mermaid blocks use the same per-diagram limits; a failed block retains
its source. Up to 24 unique image
references load after document rendering. Each image uses captured Host/pane context,
bounded revision-checked reads and a static thumbnail of at most 1600 pixels;
UTF-8 SVG up to 512 KiB is sanitized and displayed as an isolated image. Missing or
unsupported images show an inline error without hiding the document.
Up to four images load and decode concurrently, in document order as slots become
available; a slow image does not hold up the others. Duplicate references share
one load. Closing or reloading the preview cancels the batch and discards late results.
Remote previews share the Viewer's four-request Host I/O budget with Files and
other queued Host operations. Excess requests wait locally; keyboard input does
not use these slots. Only an explicit Host queue-full rejection retries, with
backoff within the original request deadline; ordinary file errors remain errors.
When the same Host and its workspace catalog are ready after reconnecting,
Markdown previews retry only images whose reads failed due to a connection loss
or transport timeout. Successful images and the rendered document stay
in place, preserving scrolling and selection. Retries share the four-image budget
with the initial batch and revalidate the original Host, pane and workspace;
legacy pane bindings still require reopening the link after reconnecting. Missing
files, invalid images and other ordinary errors require a manual refresh. Closing,
refreshing or replacing the preview cancels pending retries and discards late results.

Document-relative image and file paths are resolved against the Markdown file's
workspace location, including `../` only within that workspace. The Host still
validates symlinks, pane identity and workspace boundaries. Absolute paths, web/data
image URLs and Viewer-local files are not loaded. Relative file links follow the
existing repository-link routing; heading links scroll inside the preview, and
explicit HTTP(S) link clicks use the platform URL handler. No embedded document
content can initiate network access. Markdown supports pinch zoom and text selection;
the custom image/diagram double-tap zoom is disabled for Markdown.

Preview reads reuse the existing bounded, revision-checked file pipeline and
revalidate the repository context after transfer. Host/pane context is captured
at the click; late or invalid reads cannot publish a different source's image.
The file-link skill asks agents to save complete Mermaid source or Markdown with
fenced diagrams and repository-relative images, then reference it explicitly.
Terminal-only code blocks and arbitrary web image URLs are not
auto-detected. Existing file commands suffice; the Relay protocol is unchanged.

Mac Host, Mac Viewer and iOS recognize the literal marker
`<repo:outputs/report.pdf>`, emitted as inline code to preserve both delimiters.
This is a lightweight application convention, **not a registered URI standard**.
There is no private CtrlX URI, CLI generation step or link registry.
Ordinary paths, slash commands, local Markdown targets and `file://`/OSC 8
file targets are not inferred or opened. Web links retain their own handling.
For compatibility with Agent Markdown rendering, complete `(repo:relative/path)`
references and explicit OSC 8 `repo:relative/path` targets use the same path
validation and source-pane routing. Ordinary unstyled `repo:relative/path` text
remains plain text. This does not register a system URL scheme.

Antigravity CLI 1.5.30 renders an angle-bracket marker without backticks as a
Markdown autolink. In the terminal this can be an underlined target following
`[1]:` below a table or an inline target beside a label. Neither has visible
brackets or an OSC 8 payload. CtrlX accepts a complete, separately underlined
`repo:` target in these positions. Only the target cells are clickable. OSC 8
retains precedence and live input remains excluded. Soft wraps and agy's
hard wraps (three cells of right margin, two of indent) can span rows.
Truncated table footnotes ending in an ellipsis are unavailable. Widen the
terminal to display the full link or use the original reply in Chat.

Paths are relative to the **current source Agent's workspace root**. Inside Git,
this is the worktree root: a nested launch directory resolves to its worktree,
not the primary checkout. Outside Git, it is the Agent's detected project
directory, not a later shell command's cwd, its parent or the Host home directory.
The same `repo:` marker works in both cases; Git initialization is unnecessary.
`<repo:.>` opens the root. A directory marker such as `<repo:outputs/final_films/>`
accepts one trailing `/`, removed after percent decoding and before validation;
the Host receives the same canonical path as `<repo:outputs/final_films>`.
Leading `./`, absolute paths, `..`, and empty components (including repeated
trailing or interior slashes) remain invalid. Use `<repo:.>`, not `<repo:./>`, for the root.
Spaces and reserved punctuation use UTF-8 percent encoding; literal percent signs
must be `%25`. Chinese may remain literal or be encoded. Decoding happens once:
a filename containing literal `%27` must not become an apostrophe on the Host.
Literal `=` in path components such as `level_one=gui_generation` is accepted;
percent-encoded `%3D` resolves to the same filename character.
Complete markers survive soft/hard visual wraps, including a wrap inside the
prefix or percent escape. In Codex's borderless tables, separated horizontal
rules define column bounds: wrapped marker fragments are joined only within
the same column, and underlines/hit targets cover only those fragments. Table
separators, blank cells/rows and text crossing a column boundary stop a partial
marker; columns are not inferred from ordinary whitespace-aligned prose. The
divider and complete marker must be within the bounded scan window below.
Missing boundaries, whitespace, malformed escapes,
control characters and paths exceeding 4096 UTF-8 bytes are rejected. No filename
or continuation is guessed.

A click captures the Host, pane and its agent context (plugin ID, conversation ID
when available, and detected project directory). `BrowseFiles.repositoryInfo`
runs off the keyboard receive loop. The Host checks that context before and after
resolution, runs `git rev-parse --show-toplevel`, checks existence and canonical
symlink containment, and returns the existing file-info response. Git discovery
uses `LC_ALL=C`. Exit 128 with the absent-repository discovery diagnostic also
occurs with unreadable Git metadata, so it is not enough to select the Agent
project directory. Before that fallback, the Host checks `.git` with `lstat` in
the canonical project directory and each ancestor. Any marker (including a
worktree pointer file or dangling symlink), or any lookup error other than
`ENOENT`, prevents fallback. Git permission/configuration errors, bare repositories
and timeouts fail rather than silently changing the root.
Missing context, missing files and links outside the workspace fail clearly.
An exception for externally stored build artifacts permits a final file symlink
such as `dist/App.dmg` or `dist/App.zip`: its canonical parent must remain inside
the workspace, its target must be a regular file, and its type must not support
inline document/image preview. It opens through the workspace symlink in Files,
preserving the artifact name and existing open/download actions. External directory
symlinks and previewable documents/images remain subject to canonical containment;
this does not expand Markdown embedded-image reads. There is no shell-cwd fallback
or alternate-directory search. Remote clients gate
the operation on `supportsRepositoryFileLinks`; an older Host is not sent an
undecodable request. No Relay implementation/deployment change is needed.
Resolution errors include the requested relative path and captured Agent workspace.
Host filesystem errors include the actual absolute path as well as the system
reason, so remote errors retain the path instead of only reporting “No such file
or directory”. Cancellation remains cancellation and does not become an error alert.

The marker intentionally carries no absolute path or repository identity.
It is not an access grant or proof of provenance. After reusing a pane/session for
another workspace, old output is interpreted in the **current** Agent workspace;
historical links are not guaranteed to identify the old directory. This is the
chosen KISS boundary, rather than a per-output provenance registry.

Click/tap an underlined marker to open Files in the same session. A directory
opens directly; a file selects its existing inline preview. Video still waits
for Play. On older Hosts, links and **Open Files** use the same pane's human default tab.
Under that compatibility path, two panes in one window remain separate even when they reference the same path;
moving the same pane to another window preserves its tab. Clicking Agent output
is a human action, not creation of an Agent Files group (there is no Agent Files
API). Explicit extras and legacy tabs never become defaults by directory matching.
Closing the default allows a new one on the next open. Returning to the session
list or reconnecting retains the Host ID. Reuse navigates only the requesting
client, preserving the other clients' views and the existing Mac split placement.
Changing windows, leaving the view or changing the source agent during resolution
prevents late navigation, including switching to Git in the same Mac window.
The Viewer never resolves a remote path against its own filesystem.

On Mac Host and Viewer, dragging from a recognized file or web link selects
terminal text even when the Agent enables mouse reporting. Double/triple clicks
select words/rows; only a single click without dragging opens the link. The whole
gesture remains local even after leaving the link, supports the existing copy
and auto-copy behavior, and does not send partial mouse gestures to the Agent.

Decorations, hover and activation share one bounded visible-row snapshot,
refreshed on buffer edits, cursor/mouse-mode changes, scrolling, resize and
payload updates. iOS supplies actual native visible rows during inertial scrolling.
The live input/composer, selection, drag and modifier gestures retain their existing
protection. The scanner performs no filesystem I/O or network work.

### Agent output convention and migration

The output convention has one canonical source:
`plugin/ctrlx/skills/file-links/SKILL.md`, packaged for Claude Code and mirrored
into Codex by `scripts/sync-codex-skills.sh`. The skill remains explicitly usable,
but routine file references do not depend on the model selecting it implicitly.
The Claude Code, Codex and Traex `SessionStart` hooks read that bundled skill, strip its
frontmatter, and return its body as `hookSpecificOutput.additionalContext`.
These plugins include the [default iOS Simulator entry point](agent-simulator-design.md#agent-工具选择入口)
in the same context block.
The existing registrations cover startup, resume, clear, compact and fork, following
the [Codex](https://learn.chatgpt.com/docs/hooks#sessionstart) and
[Claude Code](https://code.claude.com/docs/en/hooks#sessionstart) hook contracts.
Other events only forward lifecycle data: there is no per-turn reminder, Stop
blocking, repository instruction-file edit, extra CLI call or path inference.

Since 0.1.2 the Antigravity native plugin generates `rules/AGENTS.md` from that same skill
body during installation. It resolves the shared skills through the Host's
`session-skills-root` pointer beside the ingress socket, as the startup hooks do;
`marketplaceSource` for a sidecar still points to that sidecar's own resources.
Its native loader includes the rule whenever the
plugin is enabled, independently of on-demand skill selection. Version 0.2.4
includes raw Markdown examples showing the two literal backticks around each
marker and asks for one deliverable per line outside tables. Update the native
plugin from the updated Host. Restart `agy` if it has cached the previous rule.
This leaves global and workspace instruction files and per-turn hooks unchanged.
The shared guidance covers local-file output from other skills, including
`file://` links and absolute-path image embeds. For an image or QR code generated
outside the workspace, copy the specific preview file into the workspace's output
directory and reference the copy; an external image symlink does not qualify.
Keep the original file, expiry and any fallback web link.

On the `SessionStart` hook path, context is emitted only inside tmux after the
existing ingress socket send succeeds.
An unavailable ingress omits all context. A missing, unreadable, invalid UTF-8,
malformed or oversized skill omits only that skill's context without failing the
hook; each skill read is bounded to 5000 bytes plus an overflow check. Lifecycle
forwarding is unchanged. The convention
applies to user-facing references, not paths in commands, code or configuration.
Prior read/write/existence evidence can be reused rather than rechecking each link.

Current bundle versions are recorded in `plugin/codex/ctrlx/.codex-plugin/plugin.json`
and `plugin/traex/ctrlx/.codex-plugin/plugin.json`, and
`plugin/ctrlx/.claude-plugin/plugin.json`.
Changes to bundled skills or hook-delivered guidance must bump these plugin versions
so cached installations become eligible for an update. Antigravity's installed
rule updates with its native plugin version in `plugins/antigravity/plugin.json`.
Update the Host and each Mac/iOS Viewer, update the installed agent plugin,
then start a new agent session with plugin hooks enabled/trusted. Updating only
the App does not refresh a cached agent plugin. Both TUIs should receive an
inline-code literal marker, never a Markdown link target that the renderer can
hide or shorten. The shared skill explicitly rejects bare `repo:` references,
duplicate parenthesized links and Markdown link targets, and asks the Agent to
check both delimiters before sending. Non-Git directory support requires the
updated Host and plugin guidance; Viewers that already understand `repo:` use the existing request without
a new wire capability. Existing cached plugins and session instructions are not
rewritten by editing the repository's skill source.

`python3 scripts/tests/test_agent_skills.py` exercises the real hook scripts with
isolated ingress sockets and the built-plugin skill mirroring step. It checks
all five SessionStart sources, unchanged ingress frames, canonical body delivery,
silent non-start events and failure paths. These are wiring tests, not proof of
real-model adherence. For that acceptance, ask each CLI to report an edited file,
generated output and folder **without naming the skill**, repeat after resume and
compaction, and include Git and non-Git directories, Chinese/spaced names and
source line references. Commands, web URLs, deleted files and external paths
must remain unmarked.

Tests cover marker recognition, every soft/hard wrap boundary, inertial viewport
snapshots, single decoding, source-context changes and actual Git worktree/symlink
resolution. `RepositoryFileLinkTests` also exercises a non-Git nested directory,
symlink containment, Markdown/Mermaid/image reads and Git failure propagation.
Real Git permission fixtures cover unreadable `.git` and `.git/HEAD` with
different same-named files in the repository root and nested launch directory.
Device tap/render acceptance still requires a real iPhone; macOS unit
tests do not run the iOS-only viewport test.

### Creating folders and adding files

On Mac Host and Viewer, the directory toolbar provides independent **New Folder…**
and **Import Files…** (local Host) / **Upload Files…** (Viewer) icons. On iOS,
these actions remain in the directory toolbar's **⋯** menu. New Folder accepts
one literal child name through a native alert and reuses `CreateRoomDirectory`.
It refreshes the list without navigating into the new folder or starting a session.
The native file picker accepts multiple ordinary files. Import is a copy, never
a move. Remote upload always writes to the Host, never a matching Viewer path.
The destination is captured from the Files tab when the action begins; navigation
or changing terminal focus cannot redirect an in-progress operation.

Files transfer sequentially, at most 1 GiB each, with filename/byte progress and
Cancel above the directory/preview. Successful files refresh the listing; there
is no automatic preview or insertion into terminal input. Existing names (also
directories or symlinks) are never replaced. Failed files are reported in the
completion summary and remaining selections continue. Each Files tab owns its
file/image upload task, progress and summary. Switching tabs, moving workbenches
or rebuilding the Files view keeps uploading to the captured directory; returning
shows the same progress without starting a second upload. Navigating to another
directory cannot redirect an in-progress upload. Cancel, closing the tab,
disconnecting or backgrounding iOS cancels unfinished work; already completed
files remain. Cancellation keeps the upload slot occupied until reader/Host
cleanup finishes. Folder uploads, drag-and-drop, OS background transfers and
resuming interrupted uploads are not supported.

`FileBrowserUploadReader` uses the system file-picker access grant to prepare an
`NSFileCoordinator.forUploading` snapshot off the UI actor. It waits for coordinated
saves before taking that snapshot, opens its descriptor inside the accessor, then
releases the original file and access grant. Later saves cannot change the upload
or be blocked by a slow transfer. Reads remain bounded to 128 KiB; directories,
symlinks and files over 1 GiB are rejected. Cancellation stops pending coordination;
closing the descriptor releases the unlinked snapshot. `HostFileUploads` belongs
to one Viewer connection (a separate local instance serves Host imports), allows
four active uploads, and verifies ordered
offsets, declared length and an incremental SHA-256 digest. It opens the destination
directory once, creates a private sibling temporary file, then publishes through
an exclusive atomic rename. Destination replacement/movement fails validation.
Failure/cancel/disconnect removes partial files; abandoned uploads expire after
60 seconds of inactivity, checked every 30 seconds. A process crash can leave
hidden `.ctrlx-upload-*.tmp` files; these are not treated as completed uploads.

Folder creation keeps the existing `supportsDirectoryCreation` capability;
uploads require new optional `supportsFileUploads`. Unsupported actions are
disabled with an upgrade hint, and commands are also gated before transmission.
Host and Viewer need the updated upload implementation; the existing opaque
Relay needs no deployment. Upload chunks and folder creation use the bounded
file-operation queue, outside the keyboard receive loop.

Directory listing, hidden files, recursive filename/text search, UTF-8 text and
Markdown, image and PDF previews, copy path/text. The local Mac Host also previews
video/audio using AVKit and the validated local file URL, without loading media
into memory or applying remote preview limits. Mac supports tree expansion;
iOS opens folders as full-area lists. Files Markdown previews use the same bundled
Marked/DOMPurify renderer as path-link previews, including sanitized static HTML,
image tables, alignment, `details`/`summary` and fenced Mermaid diagrams. Markdown
text remains selectable, with WebKit pinch zoom on iOS. Embedded images never
fetch network resources or read Viewer-local `file://` URLs.

Host `.info` responses optionally include `canonicalPath` and, for Markdown,
`markdownImageRoot`. The image boundary is the canonical Git root, or the document
folder when it is proven to be outside Git. Root inspection failures leave the text
readable but deny automatic image reads. Each image is resolved relative to the
canonical document, checked against that boundary before reading, and revalidated
against its Host revision and canonical path afterward. Old Hosts omit the fields:
HTML/text still renders, while embedded images show an update/refresh hint.
The shared renderer retains its 24-image and 16-diagram limits, bounded transfers,
sanitization and four-request concurrency. The retained Files preview pauses
unfinished image reads when hidden and resumes them when visible; reconnecting
rebuilds the preview against the new Files connection epoch. Legacy local Mac
file tabs use the same renderer and Host metadata path.
Markdown file links resolve relative to the current document's directory on its
source Host. Clicking one previews the target in the same Files tab; folder links
open that directory. Missing targets show an error without replacing the current
preview, and navigating away cancels pending link navigation. Web links retain
their usual URL handling. Same-document heading links scroll within the preview without reloading it.
Markdown preview text can be selected and copied with WebKit's native selection
interaction (drag and Copy/Command-C on Mac, long press and Copy on iOS).
On Mac Host and Viewer, vertical scrolling over a Markdown code block scrolls the
document; horizontal scrolling remains within the code block. This routing applies
only inside the visible file preview and leaves text selection unchanged.

On Mac Host, Mac Viewer and iOS, select a Markdown file and choose **Edit Markdown**.
On Mac, the editor opens in a movable, resizable window. Closing it with unsaved
changes offers **Save**, **Discard Changes**, and **Keep Editing**. **Save** writes
the existing file on the Host and refreshes its preview in the Files tabs that
opened the editor. Saving supports writable regular
UTF-8 `.md` and `.markdown` files up to 512 KiB and preserves their byte-order
mark. The draft survives preview refreshes. If the file changes while the
editor is open, the Host rejects the save and the editor keeps the draft.

Word (`doc`, `docx`), Excel (`xls`, `xlsx`) and PowerPoint (`ppt`, `pptx`)
use read-only system Quick Look inside the Files preview area: `QLPreviewView`
on Mac and `QLPreviewController` on iOS, not an external app or modal sheet.
The local Host uses a validated file URL. Viewer/iOS selection automatically
downloads a cache copy through the existing encrypted download command, capped
at 32 MiB before creating the cache. Loading shows progress and Cancel; changing
file, refreshing, leaving the tab or disconnecting cancels that task and removes
partial copies. Refresh Preview retries a cancelled/failed preview. Existing
text/image/PDF/media limits and rendering remain unchanged. Quick Look support
and fidelity depend on the OS; encrypted, damaged or complex documents may not
render. Office editing, macros, formula recalculation and slide animations are
not supported. The external-open action remains available as a fallback.

**Open in Default App** hands a local Host file to macOS. **Download and Open**
on Mac Viewer or iOS downloads a copy only after a click. Mac opens the copy in
the default app; iOS uses Quick Look and offers **Share / Open in…** for other
apps or Save to Files. System codec/app support still determines whether a file
can be opened. Copies are not edited back onto the Host.
Explicit downloads belong to the live Files tab: switching tabs or workbenches
keeps the transfer running and restores its progress on return, even if the native
preview cache was evicted. Mac opens or reveals the completed copy as requested;
iOS presents the downloaded copy when the Files view is visible again. Cancel,
closing the tab, selecting another file, refreshing or changing the source/
connection cancels the request and removes unfinished copies. Automatic Office
preview transfers still pause/cancel when leaving their preview.

### In-place preview annotation

Mac Host, Mac Viewer and iOS expose **Annotate** in the selected
file's preview header. Images, text/Markdown, PDF, Office and a ready video frame
reuse the browser's rectangle/arrow/pen, undo, clear and **Add to Input** overlay;
there is no separate editor. Entering annotation freezes the visible preview and
disables file navigation until Cancel or successful delivery. Original files are
never edited. Only an explicit Add to Input inserts an image; it never presses
Return or replaces the Agent's existing draft.

The mounted native preview supplies the capture: text and PDF preserve the
visible scroll/zoom position, and Office captures the current Quick Look content,
not a thumbnail or a newly rendered first page. It uses application-view capture,
not whole-screen recording, a conversion service or private Quick Look APIs.
System Office rendering limitations still apply. Video pauses and reads one frame
from the existing player, preserving mute state and remaining paused afterwards;
it does not download a second asset or resume automatically. Capture tolerates the
player clock settling after pause, but a seek, playback restart or item replacement
during asynchronous rendering discards the pending frame. Audio-only previews
cannot be annotated. A missing/unready capture fails visibly without opening a
different file or app.

Quick Look's assigned preview item is not a render-completion signal. Both
clients reject transparent or uniformly blank Office screenshots on every
capture, before adding the filename footer, and keep the preview available for
retry. This is a blank-frame safeguard, not a guarantee that every part of a
document has finished rendering; genuinely blank pages also need visible
content before they can be annotated. There is no fixed readiness delay or
cached ready flag to carry across file changes.

The screenshot footer carries the basename and, when available, PDF page or video
time, never the Host's absolute home/cache path. Capture is bounded to 2560 pixels
per image dimension before the footer; the existing image preparer enforces the
512 KiB transport limit. No periodic screenshot task is added.

The Files tab's source pane supplies the default Agent. If it has no recognized
image-capable Agent (including a restored tab with no source pane), the user must
choose a recipient from the same session; there is no silent fallback. Capture
fixes that recipient, and sending revalidates the pane, conversation and window
identity through the existing guarded image-input route. File changes/refresh
cancel pending capture, and closing/backgrounding/disconnecting cancels pending
work. Delivery failures retain the annotations. Once delivery is acknowledged,
retrying **Open Agent** only retries navigation, never inserts a duplicate image.
iOS keeps Files visible while the destination terminal is prepared, using the
same `AnnotationTerminalHandoff` as browser annotations.

Remote insertion requires the existing `supportsAgentImageInput` capability.
Updated clients can use an already-capable Host; no new wire command, Relay
deployment or original-file upload is required. Native Mac Office capture is
checked with isolated Word/Excel/PowerPoint fixtures; UIKit/Quick Look interaction
and the complete tap-to-Agent flow still require real-device acceptance.

### Remote video playback

Mac Viewer and iOS offer **Play Video** for MP4/MOV in the inline preview area.
Selection alone sends no video reads. Playback uses AVKit and a custom
AVFoundation resource loader, requesting byte ranges through the existing
encrypted download command. It does not expose a public file URL, start an HTTP
server, create a complete disk copy or use Chromium. The local Mac Host keeps
its validated file-URL player unchanged. Other formats retain Download and Open;
actual codec support is determined by the OS. There is no transcoding or live
streaming, and the existing 1 GiB export limit is preserved.

Each preview has an 8 MiB LRU chunk cache and a bounded loading-request queue.
During sequential playback the reader overlaps the current 128 KiB block with
one more block inside the requested range. It validates both replies against
the same file revision and delivers bytes in request order for each range.
The loader prioritizes bounded requests of up to 128 KiB
and rotates between long ranges. An interleaved probe can use the second slot
without discarding the other range's pending block. A seek can discard an
obsolete prefetch without waiting for it.

The player requests a three-second forward buffer. When the loaded range reaches
that target during playback, the loader stops starting sequential reads and
keeps outstanding results for reuse. Small probes can still run because a seek
may need bytes outside the reported buffer. AVFoundation manages its own decoder
and buffer memory. Pausing or leaving the foreground cancels active reads and prefetch.
Leaving the active scene during metadata preparation cancels that attempt;
late replies cannot create a player, even after returning to the foreground.
A ready player is retained but never automatically resumed on foregrounding.
The same pause policy applies when switching Files tabs. Returning reuses the
ready player while cached. After hidden-preview eviction, reopening that same
video restores its saved time in a paused player; press Play to continue.
On iOS, each opened video starts muted, with a persistent **Enable Sound / Mute**
speaker button below the player. The choice survives pause/foregrounding within
that preview, including tab switches and hidden-preview eviction. Closing the tab
or selecting another video starts muted again.
Enabling sound during playback uses the media-playback audio session, so the
Silent Mode switch does not prevent sound. Media volume and the selected output
route (including headphones) remain system-controlled. Preparing or starting a
muted video does not explicitly activate audio. Once enabled, audio is released
on pause, backgrounding or closing; muting does not restart the player. Native
controls reactivate audio on audible resume and keep the speaker button in sync.
Audio ownership uses one stable lease per player across all iOS scenes; only
releasing the last lease deactivates the shared session. Pausing or closing one
iPad window therefore leaves another window's audible playback active.
Voice-input cleanup only releases its own recording session and cannot deactivate
a video that has since taken over. Mac Host/Viewer playback defaults are unchanged.
Unbuffered seeks while paused are serviced on explicit resume. Closing, changing file,
refreshing or disconnecting cancels reads and drops the memory cache. There is
no persistent video cache. Low bandwidth/high latency can still cause buffering.
Blocks yield between replies; they do not change terminal receive scheduling.

Streaming needs the existing file-download capability, so download-capable
older Hosts work without a new command/handshake field or Relay deployment.
New viewers fail immediately with the existing upgrade hint on a legacy Host.

On Mac, **Open in Finder** appears beside **Open in Default App** and selects
the validated local Host file. Remote previews offer **Download and Show in Finder**,
which downloads to the current Viewer Mac and selects that copy, without opening
the file in another app. Both actions use the existing cancellable transfer flow.

Downloads show byte progress and can be cancelled. Selecting another file,
leaving the tab or disconnecting cancels pending work. Partial copies are removed;
successful copies stay in the app's `Caches/CtrlX/FileBrowserDownloads` directory
so external apps can continue reading. A shared off-main-actor service runs expiry
maintenance on app startup/foreground (at most once an hour per process) and
before a new download. Only owned UUID copy directories older than 24 hours are
removed, including old partial copies left by a crash. Unknown directories,
symlinks and Host originals are not cleanup targets. Failures are logged and
retried at a later maintenance opportunity.

The disk cache is capped at 2 GiB. Active downloads reserve their complete expected
size; low-space checks also reserve their unwritten bytes and leave 256 MiB free.
Append and finish validate the reserved size. When no expired, unused copies can
make room, a new download fails visibly rather than evicting recent or active files.
Each native preview/transfer retains an independent lease on its completed copy;
closing one preview cannot release another preview's lease. The 24-hour external-app
grace period restarts at download completion and when the final preview lease ends.
An external app cannot retain the temporary URL indefinitely; save a personal copy
when longer availability is needed. Streaming video still uses only the bounded
in-memory chunk cache and AVFoundation's own buffers, not this disk cache. Playback
position is not persisted or synchronized by CtrlX.

Mac Settings → Cache shows this directory, written file size and reclaimable
expired bytes. Clean Expired Copies uses the same owner and retention checks as
automatic maintenance, while preserving current downloads and preview leases.

`FileBrowserCacheTests` covers controlled-clock expiry, restart without downloads,
crash leftovers, active downloads/preview leases, concurrent quota reservations,
low space and cleanup boundaries. OS media buffers and physical-device playback
remain runtime acceptance checks, not assertions about the download cache size.

## Transport and bounds

Explicit remote downloads negotiate chunk size (`fileDownloadChunkBytes`, up to
512 KiB; older Hosts fall back to 128 KiB) and Host file-queue concurrency
(`fileRequestConcurrencyLimit`, expanded to 6 slots with 2 reserved for
interactive browsing/Notes/Chat so up to 4 background download requests run
concurrently; older Hosts stay at 4 slots / 1 reserved). `FileBrowserTransfer`
adapts its per-chunk size and pipeline depth dynamically from the connection's
negotiated Relay transport window and observed link rate: `<= 2.5 Mbps` and
legacy Relay connections use `2 × 128 KiB` (completing safely inside the 30 s
per-chunk download timeout even at 0.5 Mbps), while high-rate links start at
`2 × 512 KiB` and ramp to `4 × 512 KiB` (2 MiB) once measured throughput
confirms margin. Each validated chunk replenishes the network window before
handing off to a 1-deep ordered async disk write, and download progress shows
real-time throughput (`MB/s`). A legacy Host's short read cancels and joins
speculation before resuming at the returned offset. Cancellation/failure joins
pending reads and writes before discarding the partial local copy. Existing
path, revision, offset, size and final validation remain in place. Upload
commands retain their per-upload order; negotiated `CXP3` framing carries
download chunks and upload appends without inner Base64 expansion, and Relay v2
fragments both directions into bounded 16–64 KiB transport chunks while keeping
Files directory/info metadata scheduled ahead of bulk file chunks and below
keyboard/terminal/audio traffic.
See [shared Relay transport](streaming-architecture.md#shared-relay-transport-version-2).


`BrowseFiles` uses the existing encrypted command/response connection. The Host
advertises optional `supportsFileBrowsing`; missing/false capability fails before
sending a command, with an upgrade message. The opaque Relay needs no deployment.
The Host and the Viewer app must both contain this feature. Explicit downloads
have their own optional `supportsFileDownloads` capability; an older Host can
still browse/preview while a new Viewer immediately prompts an upgrade for
downloads, without sending the unknown command variant. Markdown saves use
the same queue and require `supportsMarkdownEditing`. Older Hosts still support
Markdown preview.
Office inline previews need the same download capability. They detect the file
extension on the client, so a download-capable older Host that labels Office as
text does not need a protocol update. No Office-specific wire enum is added.

`FileBrowserSource` hides local/remote transport. The dependency-injected
`FileBrowserClient` runs filesystem work on the independent `HostFileBrowser`
actor. Each connection allows up to 6 pending file operations on current Hosts
(4 on older Hosts), dispatched outside its sequential receive loop so a slow
file request does not block keys; Viewer queues treat `.download` as background
so interactive browsing, Notes and Chat retain reserved slots. Disconnect
cancels pending work and prevents old-connection replies.

- Directory pages: at most 200 entries / 128 KiB; directories above 50,000 entries
  require opening a subfolder directly. Listings use `getattrlistbulk` types and
  flags from the parent filesystem without reading child-directory metadata, so
  a stalled child NFS mount does not block its parent (including Home). Directory
  rows carry navigation hints (zero size/empty revision); entering a directory
  validates its actual metadata.
  Files, symbolic links and unknown entry types retain metadata checks. Hidden
  listings include dot-prefixed names and entries marked with macOS `UF_HIDDEN`;
  otherwise both are skipped before sorting and pagination.
  Continuation pages reuse the latest sorted directory snapshot (at most 10,000
  entries), after checking its path, hidden setting and directory revision.
  Offset zero always enumerates again, so reopening/Refresh picks up changed
  child metadata and hidden flags. Larger directories retain uncached paging.
  Previewing a listed file always reads its current metadata independently.
- Reads: regular files only; text up to 512 KiB, images/PDFs up to 8 MiB. Remote
  previews keep the 128 KiB wire chunks. Local previews use one in-process request
  and one open descriptor, retaining cancellation and descriptor/path revision
  checks. The Host keeps only the two latest local preview byte buffers (at most
  16 MiB total, no disk cache); every reuse checks current readability and file
  revision. The UI also rechecks the final revision before displaying data, so
  stale, replaced or deleted files cannot revive a cached preview. Media and
  Office still use their validated local URLs. Directory page revisions are
  checked before appending.

  Reproduce the local I/O comparison with
  `CTRLX_FILES_PERFORMANCE=1 ./scripts/unit-tests.sh -- --filter HostFilesPerformanceTests`.
  A 2026-10-16 isolated Debug comparison against `640d36e` measured 1201-entry
  full directory pagination at 132.7 → 24.7 ms (median of five); first 8 MiB
  preview loading at 10.1 → 4.6 ms, and four subsequent hide/reopen loads at
  6.80 → 0.32 ms (median). Each old preview made 64 chunk requests; the local
  path makes none. The fixture uses warm filesystem caches and synthetic bytes;
  these are file-loading timings, not image decoding, visible frame latency or
  browser/simulator FPS measurements. Native browser and simulator rendering
  paths are unchanged by this optimization.
- Explicit downloads: regular files up to 1 GiB, using negotiated 128–512 KiB
  encrypted chunks (via `CXP3` binary framing when both peers support it) with a
  30 s per-chunk timeout, revision checks, and ordered off-MainActor writes.
  This does not relax the inline-preview (128 KiB chunks) or search bounds. Even
  empty files require a validated Host read, rejecting FIFOs/devices without
  blocking.
- Automatic Office previews use that download path with a stricter 32 MiB
  client-side limit; local Host Office previews use the file directly.
- Search: at most 20,000 entries, 200 matches, approximately 16 MiB read and a
  two-second scan budget, checked between files. Partial results are labelled.
  Search does not recurse into symlinks; explicit navigation into one is allowed.
- Image decoding runs off the UI actor and thumbnails to at most 2048 pixels.
- Each tab rejects stale replies after a newer navigation/preview request.

## Validation

Focused coverage: `HostFileBrowserTests`, `FileBrowserLayoutTests`,
`HostFileUploadTests`, `FileBrowserUploadTests`,
`FileBrowserTabTests`, `FileBrowserTransferTests`, `FileBrowserProtocolTests`, `IOSFileBrowserWorkspaceTests`,
`LayoutSnapshotMapperTests`, and `TerminalPasteTransportTests`.
`IOSFileBrowserWorkspaceStoreTests` covers repeated session-page re-entry,
Host/session isolation, window reordering, source removal/movement and invalidation
after disconnect or connection replacement. These are model tests; real iPhone
navigation acceptance is separate.
`TerminalFileLinkTests` covers explicit URI encoding, all hard/soft wrap boundaries,
truncation and ordinary-path rejection, Chinese OSC 8 hit cells, web precedence,
input protection, Host-only resolution, unavailable files and cancellation.
`FileLinkCommandTests` and `FileLinkAPITests` cover CLI worktree resolution,
Host-only existence checks, file/directory targets, missing files and capabilities.
`TerminalFileLinkSnapshotTests` checks decoration/activation agreement across a
long wrapped link, reuse on unchanged content, in-place edits, cursor/mouse mode,
resize, alternate buffers, scrollback trimming and external payload invalidation.
Workspace tests cover cross-directory/per-pane reuse within one window, separate
windows at the same directory, manual-tab isolation, close/reopen, tab limits,
Host isolation, split placement and restoration without stale window ownership.
Tests include fresh source-pane cwd resolution,
directory pagination/dot-prefixed and system-hidden files and folders, search
visibility consistency, deferred mount-point metadata, unknown types,
symlink loops, special/oversized/changing files,
upload snapshots waiting for coordinated saves, cancellation during that wait,
and snapshot stability across subsequent saves,
multi-chunk search, stale replies, private layout restoration after directory
changes, terminal selection replacing Files without disturbing split tabs,
legacy capability gating, and encrypted transport while a file response is delayed.
The opt-in `CTRLX_VERIFY_FILE_BROWSER_HOME=1` enables the read-only
`HostFileBrowserTests.liveHomeProbe` against the actual Host Home directory.
Additional coverage checks native local-media URLs without transfer, explicit
binary downloads, download frame round-trips, cancellation/failed-copy cleanup,
disk-cache expiration, and new-command rejection on a legacy Host.
Office regressions cover six case-insensitive extensions, binary copies from
Hosts classifying them as text, the automatic-preview size boundary, local
file URLs, download capability gating and preservation of other preview paths.
Video coverage includes random ranges/EOF/overflow, LRU and the default 8 MiB
bound, corrupt/stale replies, cancellation, capability gating, real MP4/MOV
first-frame decoding before a complete download, forward/backward seeks,
single-flight reads, native playback pause/resume/teardown, and delayed metadata
across backgrounding, foregrounding, cancellation and a fresh preparation.
Audio coverage uses an H.264/AAC fixture to extract its audio track through the
streaming loader, and injected audio-session calls verify explicit/native resume,
pause/background/close, default-muted playback, sound toggling without restart,
native mute changes, activation failure and idempotent cleanup. Audible output
in Silent Mode and output routing still require an iPhone acceptance check.
Shared-lease tests cover duplicate acquisition/release, failed acquisition and
two players when one pauses, backgrounds or closes. Native resume tests check
current playback and lease ownership rather than accumulated callback counts,
since AVPlayer can transiently pause during a rapid background/resume.

Manual acceptance on installed apps: open two panes in different directories;
create a Files tab from each on Mac Host, Mac Viewer and iOS; preview text,
Markdown, image and PDF; switch tabs during loading; disconnect/reconnect; return
to a terminal and type while a search is running. Verify Mac tab reorder/split/
close and that the iOS tab list stays in the session page.
Click links to two different directories in one terminal window and verify a
single Files tab changes its directory/preview. Repeat from another pane in the
same window, then from a different window pointing at the same directory. Move
the first Files tab to the Mac right split, rename/reorder its source window,
and repeat the links; keep manually opened Files tabs unchanged. Close the
link-created tab and click again to verify a fresh tab is created.
On iOS, also return to the session list and re-enter three times, clicking a link
from the same window each time: its Files tab UUID/count must remain unchanged.
Keep a manual Files tab and another window's link-created tab open to verify
they are not reused. Removing the source window must leave its Files contents
available without transferring ownership to another window.
Also preview a local MP4 larger than 8 MiB, open it in the default app, then
download/open it on Mac Viewer and iOS. Verify Quick Look/share, cancel mid-copy,
change the source file mid-copy, and test against a Host without download support.
Also operate on a nonselected window while focus remains in another one. Check
its directory/Fork source, rename/close target after a window reorder, and close
an unselected Files row without changing the current tab. Cancelling the iOS tab
list must not switch tabs, start a request or open a second sheet.
Office acceptance: open Word/Excel/PowerPoint documents in all three Files
surfaces without a sheet or external app; inspect multiple pages/sheets/slides.
Cancel a slow transfer, switch files, refresh, and disconnect; confirm partial
copies are removed and later previews still work. A remote document above
32 MiB must offer the existing Download and Open path rather than auto-transfer.
Video acceptance: use Play Video on Mac Viewer/iOS, seek forward/backward,
pause/resume and leave the tab. Check unsupported codecs, a movie above 1 GiB,
Host disconnect/reconnect and simultaneous terminal input. Compare first-frame,
seek latency and terminal-input latency on LAN, WireGuard and the hosted Relay;
automated local-delay tests cannot establish real-network playback quality.
On iPhone, repeat with Silent Mode enabled and a nonzero media volume: confirm
initial playback is silent, Enable Sound produces speaker/headphone audio, and
Mute silences it without a seek/restart. Check pause/foreground behavior, a fresh
preview resetting to muted, and video/voice-input switching.
On iPad, enable sound in two app windows, then pause/background/close one:
the other must retain sound until it too pauses or closes.
