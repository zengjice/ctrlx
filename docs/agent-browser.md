# Agent Browser

## Mac Browser keyboard shortcuts

Mac Host and Viewer Browser tabs support Command-R (reload), Command-L (focus
and select the address), Command-[ (back) and Command-] (forward). Chromium,
remote Host pages and retained local WebKit tabs use the same window/focused-split
routing. Only the active Browser in the key workbench handles these combinations;
hidden tabs, other windows and the other split do not receive them. Standard
editing and workbench tab shortcuts retain their existing routing.

Reload and history navigation use the same control checks as the toolbar: a Host
page controlled by a Viewer, or a Viewer without page control, cannot navigate
through a shortcut. Annotation and modal UI do not navigate the page. Outside
Browser content, Command-R retains its Refresh Sessions behavior.

## Human downloads

Clicks in the embedded Chromium page can save downloads to the source Host's
Downloads folder, including POST responses and Blob exports. Mac Host, Mac Viewer
and iOS show per-page progress and results in the Downloads button. On the Host,
completed files can be revealed in Finder; Viewers open them in the Host's Files
tab and use the existing file transfer actions. Files remain on the Host until
explicitly transferred.

The native runtime requires a one-use observed Host/Viewer input activation;
Agent input cannot authorize this path. It retains the original Agent-command
download grant and 6 MiB limit. Human downloads use private partial files,
collision-safe final names and macOS quarantine metadata. Closing the source tab
cancels active transfers. Each page retains up to 20 results in memory and allows
four simultaneous downloads; download history and interrupted transfers are not
restored after restarting CtrlX.

`BrowserDownloadsLocation` supplies the destination, including the existing
`--downloads-dir` isolated-test override. `RemoteBrowserTab.downloads` is optional
display-only data; older peers continue decoding browser descriptors.
`AgentBrowser/tests/human_downloads.py` exercises the native callbacks and real
AppKit input in an isolated signed acceptance app with the existing probe build
flag. It never uses the installed app or personal Downloads directory.

## Host bookmarks

The browser toolbar's **Bookmarks** button opens a Mac popover or an iOS sheet.
**Save Current Page** uses the Host page's actual title and HTTP(S) URL, including
its path, query and fragment; editing the address field does not change what is
saved. The filled bookmark icon marks a saved URL. Duplicate normalized URLs are
not added again. Entries show the title and domain, newest first. Select an entry
to navigate the current tab; delete with the Mac context menu or iOS swipe action.

One persistent list belongs to the Host and is shared across its sessions and
paired Mac/iOS Viewers. It is independent of panes, Agent ownership and Chromium
profiles. Each device refreshes on page navigation and whenever the list opens;
there is no background bookmark polling or cross-Host synchronization. Storage
uses the Host's `PreferencesService` key `browserBookmarks`, bounded to 256 entries
and 128 KiB encoded JSON. Read/decode failures are reported without replacing the
saved list.

Bookmark management needs no page control lease. Navigation still uses the
existing Host/Viewer control checks; read-only users see a Take Control hint and
can save/delete entries without navigating. The optional `supportsBrowserBookmarks`
capability gates `.bookmarks` requests and the Viewer entry point. Responses travel
separately from frame/input polling, so a bookmark reply cannot release page
control. Older Hosts hide the entry point; older Viewers ignore the capability.
No Chromium rebuild or Relay deployment is required.

Validation: 58 focused tests passed, including native Mac popover save/open and
read-only interaction, persistence, protocol compatibility and control leases.
Mac Debug and iOS Simulator builds passed. Physical-iPhone and paired-device UI
acceptance have not been run; no app was installed.

## Independent human pages and temporary Agent access

Human New Browser and terminal URL links create independent pages in the stable
Host session, without a pane dependency. Agent opens retain their existing owner
and source group. Human pages can be split, detached and returned like terminals.
Closing their former source terminal does not close them.
On Mac Host and Viewer, a terminal URL opens in the native window containing the
source terminal. The creation reply records this placement before the browser
catalog is projected, so detached-window links do not fall back to the main
window. Selection still requires the initiating view to remain current.

**Allow Agent to Use…** selects one verified live process in the same session.
Ownership remains human; `tabs` includes explicitly authorized pages. The native
boundary checks PID/start identity, grant revision and writer state for both
`ctrlx` requests and Vercel/CDP connections. A delegate cannot close a human page.
Human input pauses writing; releasing a Viewer lease does not resume it. Native
read/screenshot remains available while paused; the Vercel connection is closed
and must reconnect after control is returned. Explicit
**Return Control to Agent** revalidates the recipient. Revocation, process exit,
session move or Host restart invalidate outstanding results, old engine connections
and Agent recordings without closing the human page. A verified resume in the same
Host/pane/conversation can reconnect using fresh process credentials; explicit
revocation, human pause and the original authorization session still apply. Child human
pages require separate authorization. Existing shared-profile semantics remain.

An in-place CLI update can unlink the executable of a still-running Codex. The
CLI caller check and the shared Host browser/simulator process inspector then
accept the exact kernel-recorded names of supported Agents and Codex's known
`codex-code-mode-host` helper, only when path lookup reports `ENOENT`. They keep
checking UID, process start time, parent and kernel name before/after inspection;
an existing runtime can transition from its verified path to the same kernel
name. No command-line name or environment variable is used as executable evidence.
Other lookup errors and unknown names still fail. Version-number-only Claude
installer filenames continue to require their verifiable installation path.
Conversation ownership, human grants and pause/revocation checks still apply;
updating a CLI does not itself require exiting the running Codex conversation.

Validation: 65 focused tests and a Mac Debug build passed. A separately signed
Host exercised both product engines after unlinking its private Codex-named
fixture: existing-page reads, new-page opens, first use without a cached path,
cross-Agent refusal and retained browser credentials passed. The same run retained
the simulator caller identity without opening a device. These are native process
fixtures, not real-Codex or Simulator UI acceptance.

`supportsResourceAuthorization` is advertised only with a native runtime exposing
the grant API. It requires rebuilding the AgentBrowser native component against
the existing CEF SDK, not recompiling Chromium. For 3.0.114, the native component
and signed Mac app were rebuilt against the retained patched CEF runtime.
Isolated production-engine regressions and actual human UI authorization/revocation
passed with native identity fixtures, including denial of delegate close and of
both engines after revocation. These are not real-Codex tests; human-input
pause/return-control UI and paired Viewer combinations were not rerun.

## 浏览器后台录屏

Agent 可通过 `ctrlx browser record-start/record-status/record-stop` 对自己的
Host 浏览器标签录制静音 MP4。最长 10 分钟，默认 10 fps，视频直接保存到 Host
新文件；录制期间可以继续操作网页，Viewer 仍按原有控制权规则接管。
到时、关标签、Agent 退出或 Host 正常退出会停止并收尾。使用状态返回的
`completed` 确认文件可用，再通过文件浏览器查看或下载。参数、资源限制、
异常情况及与旧短录屏命令的区别见 [浏览器引擎](agent-browser-engines.md#managed-expansion-workflows)。

排查偶发录屏崩溃时，在实际录制的 Mac Host 上开启 **Settings → General →
Diagnostics → Debug Mode**（默认关闭，立即生效）。关键阶段及每 5 秒的进度、
Host 内存和窗口布局摘要写入 `~/Library/Logs/CtrlX/Browser/`，最多 3 × 2 MiB；
关闭开关停止采集、保留已有日志。复现后将整个目录和对应 macOS `.ips` 崩溃报告
一起提供。不会记录网页内容、URL、请求头或终端文本；详见
[诊断日志](services-reference.md#appkit-layout-diagnostics)。

## Viewer 显式剪贴板

Host 的 `supportsWorkspaceClipboard` 能力开启配对 Mac / iOS Viewer 的 Copy / Paste。
复制当前网页选中文字，或最后点击的图片，到 Viewer 本地剪贴板；粘贴发送本地文本或图片。
Mac 内容区支持 ⌘C / ⌘V，iOS 保留工具栏按钮及外接键盘快捷键。
复制、粘贴成功提示叠加在画面底部，不占用布局高度，也不拦截点击或触控；
连续操作不会因提示出现或清空而改变 Viewer 画布尺寸和页面显示比例。
操作使用现有页面控制 lease、surface ID、页面 generation 和加密 Relay；离开、接管变化或
注释模式会丢弃尚未完成的复制结果。不会轮询或同步 Host 全局剪贴板。

CEF 使用固定的页面脚本读取选区，并给当前焦点派发带 `DataTransfer` 的 paste 事件；
普通输入框 / contenteditable 使用编辑命令完成默认粘贴。图片事件是否接收由网页决定，
不伪装成可信系统事件。无法访问的跨域子框架、密码复制和不接受图片的控件明确报错。
文本和图片载荷最多 384 KiB，同时限制 JSON 编码后为 576 KiB（含 Base64 和斜杠转义）。
复制和粘贴的图片超过编码预算时重新编码或缩小；旧 Host 隐藏复制能力，保留既有纯文本输入方式。

Current embedded-browser contract, followed by dated acceptance history. The
Apple Development-signed runtime is distributed through the private Mac channel;
Formal archives now require Developer ID mode and verification of every embedded
component's team, secure timestamp, runtime flags and scoped entitlements. The
release workflow also requires App/DMG notarization, stapled tickets and Gatekeeper
acceptance; see [RELEASE.md](../RELEASE.md). Plain development archives remain
blocked. Historical statements such
as “not published” apply only to their recorded checkpoint, not today's channel.

**Open Browser** belongs to a terminal Window, not the global New menu. On Mac,
right-click its Window tab; on iOS use that Window's action menu. The selected
pane in that Window (otherwise its active pane) is captured before opening.
Plain shell panes work without an Agent. All new pages use the source Host's
Chromium/CEF runtime, including opens from Mac/iOS Viewers. Native child views
share CtrlX's session tab strip and split layout. The native Host runtime is
Apple Silicon only; no standalone browser or browser-wide TCP debugging port is
involved.

Terminal HTTP(S) links offer **Host Browser** or **This Device's Browser**.
The first creates a new Host page and shows it on the requesting client; the
second invokes the operating device's default browser, unchanged. Mac global and
per-domain preferences keep their stored values but “in app” now means Host.
The existing split-on-link preference is retained. iOS tap and long-press use
the same destination picker. Unsupported Host URLs fail without local fallback.

On Mac Local and Mac Viewer, **Command-click** opens a terminal web link directly
in the source Host's browser; **Option-click** opens it in this Mac's default
browser. These one-click overrides bypass the picker and saved domain/global
preferences without changing them. Command wins if both keys are held. The
modifier is captured on mouse-up before the double-click delay, so releasing the
key does not change the destination. Drag/multi-click selection and repository
file links keep their existing behavior; iOS touch handling is unchanged.
The Mac destination picker shows each shortcut below its matching button,
explicitly describing a terminal-link click rather than a dialog-button shortcut.

On iOS the picker is a SwiftUI sheet, not a popover anchored to the scrollable
terminal. It shows a bounded URL preview and separate Host / this-device actions
with destination explanations, plus Copy Link and Cancel. Medium and large
detents allow scrolling or expansion on short screens and with larger text.
Terminal keyboard/accessory input, Question auto-expansion and Window swipes stay
suspended through dismissal; cancelling or copying restores the existing keyboard
intent without reconnecting or replacing the terminal. Tap, long-press and native
link-open callbacks share this presentation; file references retain their own route.
Validation: 29 focused input/presentation tests passed, along with the unsigned
iOS Debug device-SDK build and device-SDK typechecking of the native link-routing
regression. The UIKit regression was not executed; keyboard, landscape and iPad
presentation still require physical-device acceptance. No app was installed.

Each human **Open Browser** or terminal-link **Host Browser** action creates a
new page, including repeated opens of the same URL. Mac Host, Mac Viewer and iOS
Viewer use this same Host behavior. Concurrent requests create separate pages;
opening never navigates an existing page or takes its Viewer control lease.
With independent-resource support, the new human page belongs to the stable
session UUID without a pane binding. Older Hosts retain their pane-bound route.
URLs with embedded usernames or passwords are rejected before page creation.
Agent and compatibility pane routes still validate fresh tmux membership;
independent pages instead validate the stable resource session.
Agent pages and popup children retain their own control grants and parent routes.
Cancelled/obsolete UI requests do not switch selection, including a switch from
the terminal to Git/Files within the same Mac window.

Opening Browser without a link loads `https://www.google.com/` as the default
homepage on Mac and iOS. The Host applies this default to independent resource
tabs too; a no-URL open keeps initial address focus, while an explicit link opens
its requested address without requesting initial address focus.
Address fields treat explicit HTTP(S) URLs and
host-like input (for example `example.com` or `localhost:3000`) as navigation,
and send other text to Google search.

The former New Browser engine preference is retired. Existing/restored WebKit
tabs stay device-local and usable, including their popups; they are not converted.
Chromium shares CtrlX's dedicated profile/logins, not WebKit's or system Chrome's.
Chromium pages remain transient across App restarts. The `vercel` / `ctrlx`
automation-backend selection is independent. If Chromium is unavailable, report
an error rather than substituting WebKit or the system browser.

On the Mac Host, the browser toolbar's **Browser Settings** menu opens Chromium's
general settings or password manager in a reusable Chrome-style native window.
Both use the same persistent CtrlX profile as embedded pages, so saved logins are
not copied into a second password store. It does not import or read the system
Chrome profile, and Google account password sync is not available. The entry is
Host-only: it is not exposed to Mac/iOS Viewers, the extension-control surface,
or Agent browser commands, and the native runtime accepts only the fixed
`general` and `passwords` sections.

The embedded Alloy tabs do not have Chrome's tab-level password bubble. Use
**Open Page as Chrome Window** for the complete save, update, and credential-pick
flow; that CtrlX-owned Chrome window shares the same profile and Host Keychain.
Without that step, embedded pages can still share the persistent website profile,
but Chrome's normal password-save prompt will not appear.

### Background Agent operation

Agent page creation, navigation, popups and page actions run without
selecting a workspace tab, raising the Host window or taking native keyboard
focus. Both engines send page input to the authorized browser directly; DOM
focus inside that page is independent of the user's current AppKit responder.
`action show --tab` is the explicit request to reveal a page. Human Open Browser,
tab selection and extension-window actions retain their UI presentation.
Agent popups also start in the background when a Viewer controls their parent;
their first later explicit `show` must not be discarded as an initial selection.

`tests/background_input.py` runs both public engines in an isolated signed app.
It checks actual page effects and preservation of another session's visible
page and native text input, same-session background tabs, visible-page input,
popup creation/closure, screenshots, navigation and explicit `show`.

### Passkey Bluetooth permission

Chromium's WebAuthn sign-in flow can initialize Bluetooth for nearby-device
passkeys in the main Host process. The Mac app declares
`NSBluetoothAlwaysUsageDescription` in `CtrlxServer/Info.plist`; the built app
must retain it. Without this description, macOS TCC terminates the entire Host
when that API is reached, rather than returning a recoverable page error.
Bluetooth authorization remains a macOS system prompt when needed; adding the
description does not grant permission or request it at app startup.

### External applications

Clicking an application-protocol link (for example Feishu authorization) opens
the registered application on the **Host Mac**, without a second confirmation.
The original webpage and its login state stay in place. Mac/iOS Viewers use the
same Host launch path; a page banner reports the application opened on the Host,
or explains that no handler is registered / the system could not open it. Native
application interaction still takes place on the Host, outside browser sharing.

CEF navigation and popup callbacks share a one-use human activation. It comes
only from AppKit page clicks / Enter / Space, or typed Viewer input with a valid
page control lease. It expires after five seconds and can follow iframe,
asynchronous, popup and HTTP redirect paths; a completed destination load,
another navigation, source closure or control change invalidates it. Agent CDP
commands cannot manufacture an activation and clear a prior human activation.
Load completion is armed only after the requested destination commits in
`OnLoadStart`, and is matched to that browser/frame. An earlier document's
completion cannot revoke a pending same-tab or popup redirect, even when the
browser, frame and URL are reused. A committed destination may launch during
loading; its completion still revokes the activation.
Normal web, browser-internal, script and file protocols never enter this OS
handoff path. This does not grant local-network permissions, change site security
policy, copy browser credentials or rewrite authentication callbacks.

The optional `RemoteBrowserTab.externalApplicationNotice` is display-only and
backward compatible; no new remote launch command or Relay change is required.
The Host keeps the full application URL locally and passes it intact to macOS.
Only the application name or error message is shared with Viewers.

Validation: `BrowserExternalApplicationTests` covers Host dispatch, exact URLs,
launch errors and stale Viewer leases; the existing remote protocol/control/session
suites remain passing. `tests/external_application.mm` checks activation expiry,
consumption and protocol filtering. `tests/external_applications.py` runs against
the isolated signed probe app and verifies AppKit clicks, iframe/async/popup/HTTP
redirect handoffs (including old-document completion during pending same-tab,
same-URL reload and popup redirects), committed destination load policy,
duplicate suppression, Agent refusal and Viewer input/revocation. The native
fixture asserts callback order before releasing delayed HTTP responses.
Its launch recorder substitutes the OS handoff, so it does not open personal apps
or establish real Feishu tenant authorization / physical-iPhone acceptance.

### Local service and network permissions

Alloy pages surface CEF's local-network / loopback-network permission requests
inside the requesting tab. The card names the requesting origin and whether it
needs apps/services on the Host Mac, LAN devices, or both. Mac Host and current
Mac/iOS Viewers can allow or deny; Viewers must hold that page's current control
lease. The optional `RemoteBrowserTab.networkPermission` advertises the pending
request and response capability. Older Viewers ignore it; use an updated Viewer
or the Host UI. No Relay change is required.

Only these network permissions use this card. Chrome-style windows retain their
native permission UI. CEF owns permission persistence and website origin policy;
CtrlX does not bypass CORS, certificates or macOS permissions. Navigation/closure
invalidates pending responses, and callbacks recheck the exact request and native
control token. Agent page commands cannot respond to these native permission cards.
Opening Feishu and accepting device authorization is separate from permitting the
webpage to contact its local service. This addresses that possible failure path;
company-specific Feishu authorization still needs verification on the affected Mac.

Host **Settings → General → Diagnostics → Debug Mode** enables permission request,
decision/dismissal, external-app handoff and navigation-error breadcrumbs. Relevant
console errors are reduced to categories (local network, CORS, connection,
certificate or network access), once per category per navigation. Logs retain
site origins and error codes, never URL paths/queries/fragments, console text,
Cookie/header values or authorization tokens. Collect `~/Library/Logs/CtrlX/Browser/`
after reproducing; turning Debug Mode off stops collection immediately.

`tests/network_permissions.py` exercises real public-to-loopback fetches with a
test-only address-space override in a signed isolated Debug app/private profile.
It covers allow/deny, obsolete requests, navigation, native control changes and
Debug Mode redaction. It does not contact Feishu or change the installed App.

Regression coverage: `PaneBrowserOpeningTests`, `AgentBrowserRoutingTests`,
`RemoteBrowserProtocolTests` and the connection capability test cover distinct opens,
plain panes, source revalidation, ownership/leases, cancellation, parking and
old-Host gating. `LayoutSnapshotMapperTests` protects WebKit restoration. Native
`tests/ownership.cc` rejects ungranted human pages and verifies explicit grants,
process identity, pause, revocation and generation changes. The new
Window-menu and URL-picker flows still require isolated Mac / real-iPhone UI
acceptance; older E2E scenarios that assume global New Browser and Viewer-local
WebKit do not validate the new contract.

Release preparation for 3.0.41 also passed brand/technical boundary checks,
10 publisher regressions, the website build and the unsigned iOS device-target
compile check (no simulator or device installation). The full Swift run completed
2,217 passing tests; the same two `StopFinalityEvaluations` tests as 3.0.40 failed
because Apple Intelligence reports `deviceNotEligible` on this Mac. This is not
an all-green full-suite result. Logs: `/tmp/ctrlx-3.0.41-unit-tests.log`,
`/tmp/ctrlx-3.0.41-ios-compile.log`, `/tmp/ctrlx-3.0.41-website-build.log`.

Future product features, capability expansion/testing and optional external-browser
access are tracked in the [Agent Browser TODO](agent-browser-todo.md), with per-item
implementation status. Verified public capabilities and remaining limits are in
the [capability audit](agent-browser-capability-audit.md).

## Browser extensions

The browser's **Extensions** button provides Chrome Web Store link/ID installation,
ZIP/CRX import, permission review, enable/disable, manual update and removal.
Extensions declaring an options page also show **Settings** before Enable/Disable
on Mac Host, Mac Viewer and iOS. Enable a disabled extension before opening its
settings. **Extension Advanced Management** opens Chromium's full extension manager.
**Browse Store** opens Chrome Web Store in a new embedded tab linked to the same
source pane. Store links in **Extension Advanced Management** use that route too;
they do not create a separate native store window. Mac Viewer and iOS select the
returned Host tab without changing the Host's selection. On an extension detail
page, **Install on Host** opens the existing permission preview with its ID filled
in (and the existing update flow when already installed). Download, signature
checks and installation remain on the source Host. The website's own “Add to
Chrome” button is not the supported installation entry point. Older Hosts omit
the new store-browsing capability; link/ID installation remains available.
Store handoff metadata accompanies a valid native-window frame, so older Viewers
can keep polling and reacquire control without reopening the panel. Physical Host
takeover rebinds the manager's store links to the local source and clears the
stale Swift lease on local navigation; queued Viewer callbacks retain their old
token and remain rejected. The manager retains its source independently of the
grant, so real Host input also restores local links after Viewer release or the
20-second native lease expires. Input in unrelated windows or injected by a
Viewer does not restore local routing.

2026-10-21 store-navigation validation passed 38 focused protocol/control/URL tests,
the signed `--options-mode tab` probe (actual manager store link, same-tab routing,
no native store popup, active/released/expired grants, and options regression),
and Mac Debug builds. The expiry regression waits for the production 20-second timeout.
The earlier iOS Simulator build remains applicable to the unchanged Viewer code.
Physical-device and cross-machine UI acceptance remain unverified.

Extensions are installed in the source **Host's CtrlX profile** and apply across
its sessions. They do not install into system Chrome or a Viewer's local profile.
The first version supports Manifest V3 and signed CRX3; ZIP packages are identified
as unsigned. Store downloads are signature-checked and loaded from Host-managed
directories, with manual **Update → Check Chrome Web Store** rather than Chrome's
automatic store updates. Native Chromium may require an additional confirmation.

On Mac Host, choose the standalone **Open Page as Chrome Window** button for
pages that need extension actions. Mac Viewer keeps the same separate
browser-toolbar entry; on iOS, open **Browser Extensions** and switch to the
**Window** view. It opens a separate CtrlX-owned Chrome-style window with its
native toolbar and extension popups. Existing embedded pages remain available,
but extensions relying on Chrome's active-tab/window APIs need the extension
window. Installations and extension settings persist across restarts; open pages
remain transient.

**Settings** resolves the extension's current `options_ui` / `options_page`
declaration on the Host. It opens a reusable native options window, using Chromium's
embedded options UI when `open_in_tab` is false. The Viewer switches to that native
window automatically, under the existing extension-control grant. Options addresses
and native window IDs are not accepted from the Viewer or exposed to Agent page
commands. Older Hosts omit options availability, so their Viewers retain the
advanced-management route. Settings are shared by Viewers of the same Host profile.

Mac Viewer and iOS use **Browser Extensions → Take Extension Control**. This is
separate from ordinary page control. The **Window** view carries the Host's full
native window and child popups, with pointer, scrolling, text/paste and supported
editing keys; **Fit Host Window** changes the shared Host window size. Host input
takes control back. Closing/backgrounding the panel, losing the connection or
closing the source releases its grant. Newer capabilities are required on both
ends; an old Host never causes installation on the Viewer as a fallback.

An install attempt consumes its permission preview. If the Host reports an error
or timeout, the Viewer returns to the list and can **Refresh** without releasing
control. Packages submitted to Chromium are retained because installation may
still complete; a busy runtime must finish before further management operations.
Failures before submission clean up the unused package.

Local acceptance covers Mac Host/Viewer and iOS Simulator, package/wire/control
tests, real ENV-Plugin 3.4.12 request-header effects and persistence, and Mac store
installation/manual replacement. ENV debugger API coexistence was checked;
native messaging helpers and all-extension compatibility were not. This is not
physical-device or cross-machine distribution acceptance. See the
[implementation and evidence record](browser-extensions-design.md) for exact
checks and retained runtime limitations. If store downloads fail only in CtrlX,
check process-specific proxy rules as well as domain connectivity: a local Surge
DIRECT rule for CtrlX caused the documented TLS failure despite successful curl
and differently named Foundation requests.

Cross-origin request-header modification has a confirmed limitation in the
pinned CEF: ENV-Plugin's `x-maas-env` injection enters the CORS preflight header
list and can make otherwise working sites fail. The prior ENV acceptance was
same-origin. Both embedded and Chrome-style windows are affected. A candidate
CEF source patch and strict cross-origin regression are recorded in
[Cross-origin header compatibility](browser-extensions-design.md#cross-origin-header-compatibility);
the patch has been compiled into a matching isolated runtime and passes both
`--cors` gates. `scripts/build-agent-browser.sh` can now link a matching
full-source SDK through `CTRLX_CEF_SDK_ROOT` or the ignored local macOS xcconfig,
and a local Release build passed deep/strict signing, framework UUID matching and
isolated startup. The locally installed macOS app was replaced on 2026-10-22 and
passed a Baidu home/search smoke test (`OpenAI` -> results); the distributed
build has not been published. ENV/Volcengine cross-origin site acceptance still
determines whether the original real-site failure is closed.

## Embedded routing

The shared `agent-browser` skill (packaged for Codex and Claude Code) defaults
webpage interaction, localhost UI checks and screenshots to `ctrlx browser` in
local CtrlX agent sessions. Explicit requests for another browser or its existing
tabs/login/extensions take precedence; native-app UI and ordinary search/API
lookups are outside this default. An unavailable/unsupported CtrlX operation is
reported without silently switching to Computer Use, another browser client or
standalone Playwright. Browser switching requires the user's choice. This is
skill guidance, not a tool-permission sandbox; no global agent settings change.

The entrypoint also covers a missing PATH wrapper: agents check the App's bundled
`Contents/MacOS/CtrlXCLI browser --help` and use its absolute path before declaring
the CLI unavailable. Browser is a subcommand of this executable; a missing system
`agent-browser` installation or a socket connection failure is not proof that the
bundled command is absent.

Codex and Claude Code inject this short entrypoint alongside `file-links` and
`agent-ios` through the existing `SessionStart` hook, after lifecycle forwarding
to the local Host succeeds. It covers startup, resume, clear, compact and fork;
the hook reads the bundled skill without opening pages or running browser commands.
The injected source path anchors relative links; the agent reads the full
workflow only when webpage interaction is needed. Each entrypoint is independent:
a missing, unreadable, malformed or oversized file is skipped without blocking
the other guidance or lifecycle event.

This guidance requires updating the cached plugin to Codex 1.1.17 / Claude Code 1.3.18
or later and triggering `SessionStart` with hooks enabled and trusted. Repository
edits alone do not update running agents. Isolated hook tests verify delivery and
bundle contents; they do not guarantee a model's tool choice.

The shared skill describes explicit creation versus targeted navigation. See
[owned-tab guidance](../plugin/ctrlx/skills/agent-browser/references/workflow.md#owned-tabs).
Every `open` creates a new owned page and returns its ID, even for the same URL.
`open --new` remains a compatibility alias. Use `tabs` to find an existing page
and `navigate --tab` to reuse it; other page operations also require a tab ID.
There is no primary/default-page registry. Native requests without `new`, or
with legacy `new: false`, also create new pages. The CLI sends `new: true` for
all opens so it requests the same behavior from older compatible native runtimes.
Creation runs on CEF's UI loop and retains existing capacity limits and background
presentation. An expired owner or different process cannot inherit another page's
control grant merely by occupying the same pane. Viewing or annotating an Agent
page does not change its ownership. Human `.create` and `.openPane` both create
new pages; page navigation still uses the explicit `.navigate` operation and lease.
The Host controls this behavior, so existing Viewers gain new-tab opens after the
Host update. Update/reinstall the bundled plugin guidance for running agents;
repository edits alone do not replace their cached skills.

`tests/tab_opening.py` covers both public engines in an isolated signed App:
new IDs for same-URL/repeated/legacy opens, old-page DOM preservation, targeted
navigation, owned-tab enumeration, foreign/closed-tab rejection and sibling
preservation after close. `tests/background_input.py` checks that these opens
and other Agent actions preserve the user's visible workspace and keyboard focus.
This is fixture acceptance, not real-Codex/Claude or paired Viewer UI acceptance.

Open CtrlX on the **same Mac** as the terminal agent. Start `codex` or `claude` normally;
there is no `ctrlx browser run` requirement. On `browser action open`, the CLI
identifies the real native agent process. The host resolves its fresh process ancestry
to a tmux pane/window/session, then inserts a Chromium tab in that workbench.
It does not infer the destination from the focused session, working directory,
or an inherited session-name environment variable. Missing/ambiguous sources
(including a pane linked into multiple sessions) fail without opening a window.
Routing reads pane metadata and shell PIDs in one live tmux query; it does not
reuse the UI refresh cache, which may still be loading or have deduplicated
linked sessions. The process tree is then matched against that live snapshot.
The query retains stopped panes in the complete structure snapshot consumed by
Simulator lifecycle routing. It reads tmux's dead flag and the shared effective
directory format; a stopped pane's empty PID (tmux 3.8) or stale PID (older tmux)
never participates in caller matching. Retained recovery placeholders therefore
do not block live Agent routing or look like deleted human-device sources.
Malformed live records still fail closed, and live linked-session ambiguity is
preserved. Actually deleting a pane retains the existing resource cleanup behavior.

Codex tool execution must remain under the source pane's process tree. CtrlX's
managed Codex launches add `--no-daemon`; a detached app-server daemon cannot be
routed through its terminal UI's pane. Updating CtrlX cannot change an existing
process tree. If an affected session is still running, let its work finish, then
resume it in the intended pane with `codex --no-daemon resume <session-id>`.
`ctrlx browser identity` run by that Agent reports the tool caller's PID without
opening a page; compare it with the pane's process ancestry when diagnosing this
error. Do not substitute an inherited `TMUX_PANE` or the currently focused pane.

Resource ownership records the Host, stable pane, plugin ID and verified native
conversation ID; execution still authenticates the current PID and start time.
Plugin/CLI versions, tab names and directories are not identity. The Host resolves
this evidence independently of Agent JSON, using the existing native identity
store and fresh process/pane checks. New runs can inherit only the matching exited
run's pages; live competitors, forks, new conversations and other panes cannot.
Old tokens, engine connections and pending operations are never revived or replayed.
An Agent open captures its initially verified conversation. After asynchronous
pane routing, the Host resolves that identity again before creating the page;
a changed or lost verified identity cancels the open. Registration uses only the
captured identity, never the current run cache. Another request observing a
conversation change also cancels pending opens from the old conversation.
Without verified conversation evidence, only the existing process-scoped authority
is available; resume cannot guess from a pane or label. Host restart persistence is
outside this path. The display location remains the **source session and split side**. Multiple agents in one session share its tab
strip, not control grants. Children capture their opener's owner, conversation and
location when requested; a later conversation switch in the same process cannot
assign an old page's children to the new conversation.
Switching tabs reparents the existing native view; it does not reload Chromium.
Transient Chromium tabs are excluded from WKWebView layout persistence. Browser
tabs are available to paired Mac/iOS Viewers through the typed remote surface below.

The host leaves CEF stopped until the first local or Viewer-created Chromium tab
or a native Codex or Claude Code browser operation. Browser-sharing capability is advertised before
startup; Viewer creation waits for the same on-demand initialization and reports
startup failures without silently falling back. On first registration the CLI asks the existing CtrlX API
socket to start the runtime, then discovers the native browser endpoint. The
requested state directory must match that host before it initializes Chromium;
an isolated CLI cannot start the production profile. `browser identity` remains
read-only. `tabs`/`open` prepare the matching local Host and compare its browser
epoch under the agent's context lock. After a runtime change, the still-live
agent obtains a fresh random grant; the old grant is never reused. An unchanged
epoch keeps the existing grant, including any authorization refusal.
Simulator-only and terminal-only sessions do not initialize Chromium. Once used,
the browser runtime stays alive until application shutdown.

The host initializes CEF before use, then enters `CefRunMessageLoop` from a
deferred AppKit RunLoop callback, never a Swift serial main-actor job. CEF's
native macOS loop continues to dispatch AppKit events and RunLoop sources and
holds Chromium's application keep-alive. The old external timer pump missed that
keep-alive: closing the last Chrome-style DevTools window could start global
renderer fast shutdown even though Alloy page tabs were still open.
Browser creation resumes on CEF's loop after async process discovery. Closing a
tab detaches only that native child, never CtrlX's parent NSWindow. Shutdown waits
for page/tools close callbacks, transports and the cookie store's asynchronous
flush completion, then calls `CefQuitMessageLoop`. Only after the loop returns
does it call `CefShutdown`. This uses CEF's
[FlushStore completion contract](https://cef-builds.spotifycdn.com/docs/125.0/classCefCookieManager.html),
not a fixed sleep or disabled cookie encryption.

Host workspace unregistration retires its UI representations, then parks the same
native views in a hidden NSWindow. Pages remain alive for Viewers and are
adopted again when the matching workspace opens. Existing Viewer-local pages
retain their old close-on-workspace-disposal behavior. Explicit tab close still
closes the native page; quitting CtrlX closes all pages. For local installation
acceptance, verify the running process's loaded executable and dylib paths/inodes
as well as bundle hashes; replacing the App on disk does not replace a library
already mapped by an older process.

The background parent is a dedicated `AgentBrowserParkingWindow`, excluded from
the Window menu. It refuses ordering onto the desktop and cannot become key or
main, including explicit front/back and unconditional-front requests. This keeps
the just-deselected page from appearing in a borderless window while preserving
its native parent, document and rendering size. `AgentBrowserParkingWindowTests`
covers presentation attempts and parking without starting Chromium.

## Viewer browser surface

Mac Viewer tabs marked **Host** and iOS **Tabs → Browsers on Host** show the same
Host Chromium pages, including manual, Agent and popup tabs. Open Browser on Host
creates a new independent human page on updated Hosts (pane-bound on older
Hosts). Existing Viewer-local tabs are
marked **Local** and are not migrated. WebKit remains device-local. Page DOM,
login state, local network access and localhost resolution all stay on the Host;
the Viewer does not load a second copy of the URL or receive browser credentials.

- `supportsBrowserSharing` and optional tab metadata extend session snapshots.
  Older Hosts reject the feature locally before any new command enum is sent.
  `supportsPaneBrowser` additionally gates `openPane(url:)`; absence means update
  the Host, never silently open a Viewer-local page. `RemoteBrowserTab.sourcePaneID`
  is display association, independent of optional `sourceAgent` and Agent authority.
  The legacy `create` operation remains decodable but also requires a source pane
  and uses the same Host registry.
  `BrowseBrowser` operations and frame replies use the existing paired E2EE
  command channel; the opaque Relay requires no browser-specific deployment.
- The native surface exposes only bounded capture/navigation/input operations,
  never a raw remote CDP/JavaScript gateway. There is at most one outstanding
  frame per visible surface, JPEG quality 82 and a 512 KiB encoded-image budget.
  Viewer canvas size, letterboxing and screen
  scale determine the requested longest side, in 128-pixel buckets up to 2560.
  Images never upscale beyond the source; oversized JPEGs resample the decoded
  image in bounded 75% steps down to 256 pixels, without lowering text quality.
  Four captures globally and four requests per Viewer bound work. Congested terminal output
  pauses new captures; this is interactive page sharing, not a video stream.
  Capture uses the existing render surface without CDP `clip`/scale, which would
  temporarily resize the live Host renderer on every frame. A CEF worker checks
  the image and CSS dimensions, with an 8 MiB private response limit and a
  64-megapixel image limit. Adaptive JPEGs already within both requested limits
  pass through without a second lossy encode. ImageIO resizes or recompresses
  larger captures and produces legacy previews. Concurrent requests for the
  same tab and requested size coalesce, with at most four waiting replies. A small
  phone Viewer cannot force a Mac Viewer to receive its smaller thumbnail.
  Frame CSS dimensions cover the full captured image, including scrollbars: the paired CDP physical/CSS
  viewport ratio and pinch scale convert source pixels before JPEG downscaling.
  Input coordinates remain independent of thumbnail pixels. Navigation/resize/
  close invalidates pending results, and shutdown waits for image workers.
  Viewers silently discard the specific page-changed capture response and wait
  for the next regular poll, preserving the last image and control lease. Stale
  select menus close locally without sending cancellation input to the changed
  page. Other capture errors remain visible until a valid frame arrives.
  The request size is an optional `BrowseBrowser.frameMaxDimension` field, not
  a new operation: old Hosts ignore it, and old Viewers still receive a frame
  capped at 1024 pixels. The adaptive budget remains below the existing encrypted
  Relay envelope limit; no Relay configuration or deployment changes are needed.
  Legacy requests retain JPEG quality 50 and the 180 KiB limit, and do not
  coalesce with higher-budget requests even when their dimensions match.
  Size changes update the next poll without restarting viewing or control.
- Selection is per Viewer. Agent-created tabs do not steal Viewer focus.
  On iOS, a newly reported child page of the currently controlled, visible page
  is selected automatically, including children of Agent-owned pages under human
  control. Existing tabs, initial/reconnect catalogs and children opened from
  read-only/background pages do not change selection. Native extension windows
  retain their separate presentation. This uses the existing parent ID metadata;
  no Host or Relay protocol update is required.
  Disappearing/background surfaces stop polling and release control; they do not
  close the Host page. Only explicit Close closes it.
- Agent pages start read-only. **Take Control** acquires one lease per page;
  another surface/Viewer cannot steal it. Manual pages attempt acquisition on
  first display. Before the first frame and control attempt, a returning surface
  waits for this connection's pending release of the same page, including releases
  from a destroyed tab view. Other pages and other Viewers remain independent.
  **Return to Agent / Release Control**, Host **Take Back**,
  disconnect or a 20-second lease expiry release it (expiry checked every 5 s).
  Acquisition refuses in-flight Agent work and legacy short recording; the
  independent Host background recording can continue during Viewer control. Both CLI backends,
  including existing Vercel gateway attachments, reject commands during handoff.
  The Host page blocks direct keyboard/pointer input until Take Back.
  Mac/iOS Viewer controls use an eye icon for read-only viewing and a theme-colored
  tapping hand while controlling. Tooltips and accessibility expose the current
  state and the take/release action. Extension management and remote Chrome windows
  use the same control indicator; Host **Take Back Control** shows an eye while
  that page is controlled by a Viewer.
  A failed native acquisition reports that the page is busy or unavailable,
  without assuming Agent ownership. Host Debug Mode records `viewer-control-rejected`
  with the page ID and the actual reason (active human/extension control, Agent
  operation/capture, missing page or unavailable runtime), without control tokens,
  URLs or page content, in the existing Browser diagnostics log.
- Hidden Chromium pages can defer mouse movement and wheel acknowledgements
  until a compositor update. The first valid Viewer pointer input enables
  Chromium focus emulation for that page and lease only. This lets the page
  render between captures without raising the Host window. The document can
  observe visibility and focus changes during control. Release, expiry or
  disconnect removes emulation. Read-only previews and extension management
  do not enable it. The five-second native request deadline still applies.
  Debug Mode records `viewer-request-timeout` with the tab ID and method name
  only. An input timeout never triggers a resend.
- Viewers scale the existing viewport by default. **Fit to This Device** is an
  explicit shared Host viewport change. Inputs carry the last displayed page /
  geometry generation and an exact surface/control identity. Stale inputs fail,
  never replay. A Host that advertises `supportsBrowserStalePointerCleanup` ends
  any unfinished pointer gesture left by a stale generation, so the Viewer drops
  the input but keeps the lease. Older Hosts return the same error without that
  cleanup, so the Viewer releases control instead. Input is ordered, bounded to
  32 queued items, with consecutive moves/wheel deltas coalesced. Losing the
  lease cancels the input task and clears the queue; retaking control never
  promotes old input to the new lease.
  Transport failure releases control.
- Mac uses native IME composition; iOS commits UITextView composition before
  sending text, with explicit Keyboard and Paste buttons. One finger scrolls;
  two fingers drag; long press holds a pointer for selection. Copy/Paste transfer
  bounded text/images with the current page lease (see Viewer clipboard above).
  The iOS keyboard's transparent native editor covers the visible canvas so input
  methods can query valid document/caret geometry, while touches pass through to
  the page. Focus changes are deferred until after SwiftUI view updates and use
  the latest keyboard/control intent. Frame polling does not repeatedly reclaim
  focus after native dismissal; switching off control or closing the surface
  cancels pending acquisition. Unchanged initialization callbacks do not reset the
  editor, and internal text resets cannot forward input recursively. Disabling or
  re-enabling input clears local composition/text, and callbacks received while
  disabled discard their text so a later lease cannot replay it.
  Remote clicks on standard single-select dropdowns in the main document
  (including open shadow roots) open a Viewer-rendered option list on Mac and iOS.
  Plain label text also opens the menu; links and other interactive label
  descendants keep their normal click behavior. The Host intercepts the click
  before opening a native popup and retains the exact select/option nodes in a
  temporary CDP object group. Accepting a menu discards page input queued while
  its opening click was in flight, so it cannot invalidate the displayed menu.
  The menu is one-use and bound to the
  current control lease and page generation; changed/replaced controls or
  options are rejected. Selection sets the native selected index and emits
  programmatic `input`/`change` events, matching the existing CLI select
  semantics; it does not claim trusted OS-popup events. Cancel preserves the
  value, and page/viewport changes or control release dismiss the list.
  Options are bounded to 512 entries and labels to 200 UTF-16 units. A Viewer
  opts in with the optional `selectMenus` request field; old Viewers retain
  their existing input path and old Hosts ignore the field. Only a returned
  menu capability enables the new `selectOption` operation. Inline listboxes
  and multiple-select controls retain their existing page input path.
  Other system/CEF popup UI and file chooser, video streaming and remote DevTools are
  not included. Page audio has its own bounded stream below.

On iOS, read-only page previews support local pinch zoom from fit to 4x and
one-finger panning while enlarged. Double-tap zooms to 3x or restores fit.
These gestures neither acquire control nor send page input or change the Host
viewport. Incoming frames and thumbnail-resolution changes retain the viewing
position; a new page identity, orientation/view-size change or control takeover
restores fit. Remote input gestures are enabled only with control; temporarily
disabling input to edit the address does not enable read-only zoom. Annotation
continues to use its own frozen screenshot surface.
Thumbnail-ratio tolerance is measured against the last actual layout so gradual
Host resizing cannot accumulate drift. With control, every ratio change relayouts
the image to keep display and input mapping aligned.

### Viewer page sound

Mac and iOS Viewers automatically receive sound when controlling a regular
embedded Chromium tab. The speaker button remembers this device's sound
preference (on by default); volume uses the system controls. Read-only pages
and Chrome-style extension windows do not subscribe. Switching tabs, releasing
control, backgrounding, disconnecting or losing the lease clears pending sound.
Only the most recently operated browser surface plays on a Viewer; returning
input to another controlled surface activates its audio again. Pointer hover
alone does not switch audio.

The Host captures the page's CEF audio mix, never system-wide audio. CEF loopback
suppresses the page's native output, so a bounded local PCM sink preserves Host
playback before and after remote control, including takeover midway through a
playing source. While Viewer audio owns the output, the Host sink is silent;
Viewer mute discards samples without suddenly playing them on the Host. Other
pages keep their own output. Audio-device changes restart the Host sink; Viewer
output changes or interruptions mute the stream with an inline resume message.

`supportsBrowserAudio` gates the new command and encrypted push message. Only
an exact page/Viewer/surface/control grant can configure a stream. A monotonic
configuration revision rejects delayed enable requests after a newer mute;
packets carry their stream UUID and sequence so retired or duplicate data cannot
play in a replacement surface. Old peers retain their existing behavior. Both
Host and Viewer need the new capability; the Relay forwards existing ciphertext.

Audio uses system AAC-LC encoding at 48 kHz stereo and 96 kbit/s. The Host polls
its private native PCM ring on a 40 ms cadence, independently of screenshot and
network sends. The native ring retains 24,576 frames (512 ms) so a brief Host UI
stall does not splice out audio. Each read drains up to 8192 frames (171 ms),
allowing subsequent polls to catch up; each wire batch still holds up to
8 packets/16 KiB. A single sender per stream keeps audio waiting for a socket
write within 24,576 frames (512 ms). With Relay transport v2, a completed socket
write lets the next audio batch proceed; the Relay ACK still holds one of the
four forwarding credits. Capture therefore does not depend on one round trip per
batch, and stalled ACKs still apply backpressure. It discards the oldest unsent
batches only when that budget is exceeded; ordinary terminal send-queue bursts
no longer discard audio at the connection boundary. Stopping a stream cancels
both capture and delivery and clears unsent batches.

The Viewer budgets pending decode and unrendered playback together at 49,152
frames (1024 ms), rather than dropping by message count. It starts playback after
24,576 frames (512 ms) accumulate, with the same 512 ms deadline so short sounds
also play. This absorbs grouped network delivery at the cost of a modest start
delay; it does not change pitch or playback speed.
An empty player resets its sample timeline and prebuffers again. Overflow resets
the decoder and playback epoch before buffering the newest batch. A sequence gap
resets only the AAC decoder when that batch reaches decode; earlier queued PCM
and pending batches remain playable instead of being discarded as well.
Retired decode results, playback callbacks and timers cannot affect a replacement
stream or player run. Each run owns a synchronized frame counter; `dataRendered`
callbacks decrement it before hopping to the UI actor. A busy UI actor therefore
does not retain completed buffers as backlog. Partially rendered buffers remain
charged at their full size until completion; device/Bluetooth latency does not
count. Only confirmed completion permits an underrun reset: the player's sample
clock also includes silent gaps and cannot establish that queued PCM is exhausted.
Playback uses the fixed sample rate without speed changes to catch up.
Host send drops and Viewer dropped-frame/underrun/resynchronization counts are
logged at stream teardown; native capture status also includes dropped frames.
These are local changes to Host and shared Mac/iOS playback; wire fields and
Relay routing are unchanged, including support for older peers.
Screenshots still use the existing polling path: this adds page sound, not a
synchronized high-frame-rate video transport or audio tracks to recordings.

`tests/browser_audio.py` exercises capture, playback takeover, mute, release,
bounded buffering, page isolation and closing a playing page in the signed
isolated probe App. Swift `BrowserAudio` tests cover AAC, wire/control identity
and playback lifecycle. Offline-engine regressions verify concentrated batches, the combined frame budget,
prebuffer deadlines, underrun recovery, sequence gaps and queue draining without
waiting for main-actor completion callbacks. A forced drain between the queue
check and the next buffer submission verifies that the remaining audio is retained.
A slow-send Host test checks bounded capture progress
and cancellation; the native ring regression checks 100 ms polling and recovery
after a 280 ms polling stall without loss. Continuous offline playback checks
200/400 ms delivery bursts with up to 80/160 ms additional jitter at 44.1, 48 and 96 kHz
device rates, checking silence gaps and waveform discontinuities as well as
stereo pitch. Codec tests also check duration.
Unlike Files video playback (original media, about three seconds of forward
buffering), Browser audio is recaptured and encoded live with a bounded
low-latency queue. Its continuity depends on timely capture and delivery, not
only available bandwidth. Longer stalls or transport outages can still exceed
the queue budget.
On a Mac with a working audio output device, set
`CTRLX_BROWSER_AUDIO_PLAYBACK_TEST=1` to include the native output test; it
decodes and schedules encoded silence. The default suite keeps this device
check disabled. These checks do not establish physical-iPhone listening or
video/audio synchronization acceptance.

Validation scope and outstanding physical-device acceptance are tracked in
[`v3.0.52/STAGE1_TODO.md`](v3.0.52/STAGE1_TODO.md). Native acceptance:
`tests/remote_browser.py <isolated-app> <engine> <codex-fixture>` after
`tests/prepare_upstream_probe.sh`; uses a per-test API socket/profile and fixture
processes, **not real Codex or an end-to-end iPhone UI test**.
The native test calibrates transient child-view resize detection against the old
clipped screenshot path, then checks continuous visible capture, shared concurrent
frames, background capture and remote input. It hides the native view, verifies
trusted movement and scrolling without any concurrent screenshots, and checks
that the page returns to hidden on release. It also forces both scrollbars and
clicks a target located from the JPEG through the Viewer coordinate mapping,
including browser zoom, pinch zoom and Fit. Image-only regression is available
without launching CEF: build the CMake `remote_browser_frame_tests` target and run
`.build-local/agent-browser/remote_browser_frame_tests` (invalid/oversized sources,
landscape/portrait/no-upscale JPEG output, full-image CSS dimensions and the
legacy 180 KiB and adaptive 512 KiB bounds).

## In-place screenshot annotation

Mac Host (Chromium/WebKit), Mac Viewer (Host Chromium and device-local WebKit),
and iOS (Host Chromium) offer **Annotate** in the tab's top toolbar.
The native page stays mounted: a frozen viewport image covers it, with a floating
rectangle, arrow, pen, undo/clear and recipient toolbar. There is no separate
editor page, DOM injection, full-page stitching, viewport resize or implicit
control takeover.
The page/Agent can continue running elsewhere; this device's annotation gestures
never become remote pointer input. Cancel returns to the live view.

Agent-created pages capture their source recipient and child pages inherit it.
Independent human pages have no implicit recipient: the inline recipient menu
requires a choice even when only one Agent is running. A stale source never
silently falls back to another Agent. Restored legacy WebKit pages also require
an explicit choice when there is no verified source.
The current recipient is captured before editing and explicitly reselectable.

**Add to Input** uses the existing bounded encrypted image/drop transport, with
an additive `expectedAgent` guard and `supportsAgentImageInput` capability. The
Host checks pane, conversation, plugin, session and window identity, and refuses
open approval/question/prompt-editor states. Old Hosts are blocked before sending.
The Host saves the image and bracketed-pastes its path without Return, preserving
the existing draft; success reveals the recipient terminal. Sending an image does
not grant browser automation access. The opaque Relay needs no update.
Annotation coordinates are normalized to the captured image; export flattens the
red marks into PNG (or a compressed image within the existing 512 KiB budget).
Screenshot/decode/send failures retain the editor or show an inline error.
On iOS, after the image is acknowledged, the annotation stays visible with
“Opening Agent” progress while only the destination window's terminal panes
bootstrap underneath it. The first usable native layout, not merely a stream
acknowledgement, releases the overlay. The same mounted terminal views are then
revealed without another subscription. Hidden panes cannot claim keyboard input
or expand questions. Leaving, backgrounding, disconnecting or a 15-second timeout
cancels preparation. An acknowledged image is not resent by **Open Agent** retry;
it only retries opening the captured recipient. This does not keep all session
terminals alive or change the Host/Relay protocol.

The same annotation surface, guarded delivery and `AnnotationTerminalHandoff`
also serve [file previews](file-browser.md#in-place-preview-annotation); native
file capture does not require or open a browser tab.

## Ownership and data

- One persistent, CtrlX-specific profile per Mac:
  `~/Library/Application Support/CtrlX/AgentBrowser/Default`.
- On first browser use, one native agent process gets a fresh random control identity;
  session/window/pane labels are display hints, not credentials.
- Start Codex/Claude Code normally in an existing terminal.
  `ctrlx browser action` walks its kernel process ancestry to the nearest native
  `codex` or `claude` executable. Claude's native installer also uses versioned
  binaries at `claude/versions/<major.minor.patch>`; Homebrew's `claude` is supported.
  See the [official installation layout](https://code.claude.com/docs/en/setup#auto-updates).
  Older Node.js-hosted Claude Code is not supported: no argv/title-based identity
  is inferred. Shells and `codex-code-mode-host` are not agent identities.
  Existing native instances attach on first use without restarting. A bounded
  ancestry walk fails closed if identity is unavailable; it never uses focus,
  tmux pane labels, or `CTRLX_BROWSER_CONTEXT` as credentials.
- Contexts live privately in `~/.ctrlx/agent-browser/runs/<pid>-<start-time>/`.
  Their random credentials and initial registration are protected by a file lock,
  so concurrent tools reuse one group. Nested/sibling agents, including mixed
  Codex/Claude Code ancestry, are separate;
  PID reuse cannot inherit a prior identity. Shared profile/login is unchanged.
  `ctrlx browser identity` diagnoses the owner without opening a browser or
  printing credentials. `browser run` remains only an optional exec convenience;
  CtrlX project launches need no browser wrapper around the user's agent command.
- The local socket checks its peer UID and requires the runtime secret, browser
  epoch, PID/start time and exact tab ownership for operations. There is no
  focused-tab fallback. Same-user processes are trusted; groups are routing
  isolation, not a security sandbox against malicious software under that UID.
- Login cookies/site storage are shared across groups. Account changes and
  logout therefore affect other groups. System Chrome's profile is never used.
- Human-created Chromium tabs carry an explicit workspace/session/viewer-host
  route and an empty control owner. They are exposed only after explicit temporary
  authorization; neither focus nor a shared profile grants control. WebKit tabs
  remain outside the protocol. The embedded UI does not transfer ownership. Child tabs inherit their
  parent's owner and exact display route (including human-only ownership).
- Page input actions reveal and focus their explicitly authorized native tab before
  dispatching real input. They never use the currently selected tab as a target.
- Agent exit revokes its authority but retains pages. Browser restart invalidates
  old grants and tab IDs. A subsequent `tabs`/`open` can register the same live
  Codex/Claude Code with new credentials after Host and process revalidation;
  the saved engine choice is retained. Only a confirmed epoch change permits
  re-registration, not a timeout or a same-runtime authorization refusal.
  Page-targeted operations never recover/replay automatically, and no action is
  retried after sending. Old pages are not restored; human pages are not adopted.

`AgentBrowserIdentityTests` covers both native callers, mixed nested ancestry,
unsupported executables, UID boundaries, exit/PID reuse and private context reuse.
`AgentBrowser/tests/cli.py <built-CLI>` exercises real kernel ancestry and engine
preferences under disposable Codex/Claude-named binaries (no real agent or browser).
`AgentBrowser/tests/reconnect.py <built-CLI>` uses the real CLI and disposable
native callers with mock Host/browser sockets to cover close/reopen, epoch
recovery, concurrent registration, failed recovery and no mutation replay.
`scripts/tests/test_agent_skills.py` checks both bundles receive identical resources.
These do not prove automatic skill choice or real-agent browser operation; those
still require a live acceptance run after updating the Host and agent plugins.

## Bounded page actions

The original engine remains explicitly selectable and retains this contract. The
default managed Vercel backend adds a scoped local WebSocket transport and accessibility
snapshots; see [dual engines](agent-browser-engines.md) for selection and limits.

The original engine provides 15 operations: tabs/open/read/click/type/fill/press/
scroll/wait/select/check/screenshot/navigate/show/close. The Vercel adapter adds
`snapshot` (16 stable `action` operations). The separate `browser command --tab ID -- …`
entry now exposes a bounded catalog of Vercel page capabilities including eval,
files, network events and same-origin frames; see [dual engines](agent-browser-engines.md).
Both entries reuse the exact-tab, live-runtime ownership check. Raw CDP and
browser-wide control remain private; runtime secrets, epoch and process identity
stay in the native bridge. The following details describe the original action contract.

- `fill --selector … --text …` replaces a normal text input or textarea;
  an empty value clears it. `type` still inserts. Neither submits implicitly.
- `press --key …` sends native CDP key-down/key-up to page focus, optionally
  focusing a unique `--selector` first. Supports navigation/editing keys and
  modifiers, including Shift+Tab and Meta+A; clipboard/browser shortcuts and
  arbitrary printable key strings are rejected.
- `read` accepts an optional root selector, text and control offsets/limits.
  Responses expose next offsets, ordinary form values, checked/disabled/readonly/
  focus state and native select options. The existing `controls` list also
  includes readable/named targets (`kind: region`) and scroll extents, so agents
  can discover selectors for result-text waits and nested scrolling without
  inventing them. Password/file/hidden values are omitted.
  Text/control pages cap at 20000/100, individual values at 2000 characters and
  option lists at 100; truncation is explicit. This is not a full DOM or AX dump.
- `scroll --delta-y … [--delta-x …]` scrolls the page or a specified container
  by CSS pixels (±10000); returns actual position, extents and whether it moved.
- `wait` polls every 100 ms without blocking the native UI. Default is page
  ready or selector visible; attached/hidden/enabled and text conditions are
  also supported. Deadline defaults to 5 seconds and caps at 10. It follows
  navigation of the same owned tab and rejects old-document results. Other
  actions retain navigation cancellation; no mutation is automatically retried.
  The first probe is immediate, including at the 100 ms minimum timeout, and a
  native deadline remains effective even if the renderer stops responding.
- `select` sets an exact enabled option value on a native single-select and
  emits synthetic input/change events (not trusted OS popup interaction).
- `check` sets native checkbox/radio state with a real CDP click, verifies the
  result and returns `changed: false` if already correct. It never blindly
  toggles; clearing a radio or ambiguous indeterminate state is rejected.

Actions serialize per tab. Other tabs can operate while a wait is pending;
closing a tab, exiting the owning agent or losing the renderer cancels the wait.
For the original engine, cross-origin frames, rich text editors, uploads/downloads and debugging remain
outside this increment. Use human interaction for unsupported widgets.

## Human developer tools

The wrench button at the right of an **Agent Browser** tab's address bar opens
CEF's native Developer Tools for that exact page. It is a separate tools window
inside the same CtrlX application, not another browser app or a WebKit tab.
Repeated clicks focus the existing tools window. Closing the tools preserves
the page; closing the page or quitting CtrlX also disposes its tools.
Navigation keeps the inspector attached to the same page tab.

This is an explicit local, human debugging entry point (DOM/CSS, Console,
Network), not an expansion of agent authority. DevTools use a dedicated CEF
client and are never added to the agent tab registry or restored as ordinary
tabs. Creation runs on CEF's native loop; shutdown waits for tools and pending
creation as well as page browsers. Human-created Chromium tabs use the same
inspector; WebKit's existing inspector behavior is unchanged.

There is no new HTTP/WebSocket debugging listener and no system-browser launch.
The upstream CLI `inspect`, `stream`, and `dashboard` commands remain unavailable;
managed-engine streaming remains disabled. Remote browser viewing/control and
operation-history UI are deferred, not implied by this local inspector.

Regression entry points: `AgentBrowserDevToolsTests` (injected native boundary),
`tests/devtools.py <isolated-signed-app> <pinned-engine> <identity-fixture>`, and
`tests/background_tabs.py <isolated-signed-app> <pinned-engine> <identity-fixture>`.
The background regression keeps two tabs in the **same workspace**, checks the
original document/unsaved DOM after closing the last inspector, then exercises
both public engines, repeated closes, other workspaces and normal host shutdown.
Its default background idle is 120 seconds (`--idle 0` for a quick run).
Both native tests require the acceptance-only `CTRLX_UPSTREAM_BROWSER_PROBE`
runtime and exercise the same native method as the button; they are not
toolbar-click or real-Codex tests. No automatic reload/replay recovery is used.

## Inline video codecs

The codec-enabled CEF 152.0.8 / Chromium 152.0.7977.134 SDK supports inline H.264
MP4 playback. It was rebuilt from CEF
`1ce985cb23056548b9cc51483bbef4faf68b1cd3` and Chromium
`066c60fad7c77efe3a81ad78c8109afba848b18d` with
`proprietary_codecs=true ffmpeg_branding="Chrome"` in its GN build configuration,
as described in [Google's CEF build instructions](https://support.google.com/webdesigner/answer/10043691?hl=en).
It retains the existing
[extension header-client patch](../CtrlxPackage/AgentBrowser/cef-patches/extension-header-client.patch).
These are Chromium build arguments, not CtrlX runtime switches or CMake flags
for the wrapper; rebuilding the wrapper against the existing SDK cannot add
missing decoders.

Select this SDK with `CTRLX_CEF_SDK_ROOT` in the environment or ignored
`Config/Local-macOS.xcconfig` before building the native runtime and Mac app.
`scripts/cef_sdk_policy.py` enforces a playback-verified fingerprint allowlist
(unsigned SHA-256 plus Mach-O UUID) across `scripts/build-agent-browser.sh`,
`scripts/embed-agent-browser.sh`, `scripts/release.sh` (including Developer ID
cache hits and resume paths) and `tests/prepare_upstream_probe.sh`. Both formal
releases and default local builds fail closed when `CTRLX_CEF_SDK_ROOT` is
unset or points to an unverified SDK (such as Spotify's minimal SDK or an older
codec-less build). For degraded local/community development without H.264/AAC,
set `CTRLX_CEF_ALLOW_MINIMAL_CODECS=1`; formal Developer ID releases reject that
override unconditionally.

The default Spotify binary SDK and previously retained SDK lack these codecs;
they return an empty `canPlayType`, false `MediaSource.isTypeSupported` and
`DEMUXER_ERROR_NO_SUPPORTED_STREAMS` for the H.264 samples. The accepted replacement
framework's SHA-256 before CtrlX signing is
`38e0805ed9c7890e76db1a21b3ca27df065a1eed5d4ed91c0ccc47ba7aac246f`;
its Mach-O UUID is `4C4C4444-5555-3144-A11A-CBA62EA5EFA9`. Signing changes the file
hash, so compare UUIDs when checking the embedded App. Replacing the SDK or
building an App does not update an already installed App.

## File open dialogs and cross-volume symlinks

`EmbeddedClient` and `ExtensionToolClient` implement `CefDialogHandler` with a
native-first policy: `FILE_DIALOG_SAVE`, `FILE_DIALOG_OPEN_FOLDER`, unrestricted
open dialogs, and single-filter open dialogs (such as `video/*`) return `false`
to retain Chromium's native `NSOpenPanel` (which handles ordinary files and
cross-volume symlinks natively once the H.264/AAC CEF SDK is bundled). Only
multi-filter open dialogs (`FILE_DIALOG_OPEN` / `FILE_DIALOG_OPEN_MULTIPLE` with
two or more restrictive `accept` filters, such as X.com's combined image/video
list where CEF 152's native panel defaults `allowedContentTypes` solely to
`filter[0]`) use a custom `NSOpenPanel` with a native **Format**
(`Supported Files` / `All Files`) toggle, `resolvesAliases = NO` (preserving
directory symlink navigation while keeping `.mp4` names/MIME on symlinks to
extensionless targets), and fast `lstat()`/`getxattr("com.apple.FinderInfo")`
delegate filtering. Remote Viewer suppression and per-panel-instance sheet
cancellation apply uniformly to both native and custom open panels.

Local Host users and Agents on a visible Host tab may open a file sheet for
manual Host confirmation; Remote Viewer input (including in-flight, post-release
5-second cooldown or unacknowledged Viewer events), hidden views, duplicate open
dialogs and shutdown suppress the sheet immediately. Releasing Remote Viewer
control (explicit release, disconnect, lease expiry, or Host take-back) always
extends the tab's cooldown to at least 5 seconds after release, matching
extension-surface revocation; neither Agent actions nor local Host clicks
shorten or clear an active 5-second Viewer cooldown (an idle timeout latch
converts to the bounded 5-second cooldown on subsequent renderer/local activity
so human-only tabs never deadlock). Acquiring Viewer control, closing the tab or
beginning App shutdown cancels any active file sheet cleanly. Agent `upload`
commands (`DOM.setFileInputFiles`) bypass `OnFileDialog` and remain unchanged.
`tests/file_dialog.py` verifies real `<input type="file">` clicks, cross-volume
symlinks, format switching, decoded MP4 playback, cancellation, hidden-tab
suppression and tab-close cleanup in an isolated signed Host.

An isolated signed arm64 Mac Host passed all four playback cases on 2026-11-09:
VP9/WebM, silent H.264 MP4, H.264 + AAC MP4, and fragmented H.264/AAC MP4 through
Media Source Extensions. Each decoded at least five frames at 160×96 and advanced
playback beyond 0.1 seconds without media errors. These checks use generated local
samples; they do not establish arbitrary website or DRM compatibility. The
AVFoundation-backed H.264 recording/export path is separate.
The same SDK also passed the isolated extension fixture's CORS checks in Alloy
and Chrome contexts, including header injection, redirects, normal preflights
and rejection of disallowed page origins/headers.

`CtrlxPackage/AgentBrowser/tests/media_playback.py <acceptance-app> <engine> <identity>`
uses the existing isolated signed acceptance fixture and mock Keychain. It needs
`websockets >= 15` and existing ffmpeg with VideoToolbox, AAC and VP9 encoders
(`--ffmpeg` overrides its path). It generates tiny samples locally, checks actual
inline playback time, dimensions and decoded frames, including H.264/AAC
fragmented MP4 through Media Source Extensions, and writes
`media-playback.json` in the printed private fixture directory. VP9 is a positive
control. H.264 failures remain test failures; rerun when changing the SDK.

## Build and checks

For the historical unmodified Vercel engine compatibility proof, see
[upstream probe](agent-browser-upstream-probe.md). The subsequent
[dual-engine integration](agent-browser-engines.md) uses CEF's native WebSocket
server, not that test's Python proxy or test-only raw-CDP hook.

`bash scripts/build-agent-browser.sh` builds and development-signs the native
runtime/framework and sandboxed helpers;
`scripts/package-local-macos.sh` builds it before packaging CtrlX. Ordinary Xcode
builds without the prebuilt runtime leave the feature unavailable. Archives
with the development runtime are deliberately blocked until runtime and
distribution validation are complete. Packaging does not install the app.
The build script uses the verified prebuilt SDK by default; a matching
full-source SDK can be selected with `CTRLX_CEF_SDK_ROOT` or the ignored
`Config/Local-macOS.xcconfig`. Overrides validate the pinned CEF version, commit
and required SDK layout before building.
Changing the selected SDK's framework, including its libraries and resources,
or either bundled notice invalidates the native build so CMake copies the
updated files. Developer ID builds verify the cached output before reusing it.
`tests/prepare_upstream_probe.sh` also accepts `CTRLX_CEF_SDK_ROOT` for its
isolated signed copy. `tests/resource_resume.py <app> <engine> <codex-fixture>`
checks process replacement, original-page preservation through both engines,
old-credential rejection, other-pane/Fork rejection, same-process conversation
changes and delayed children retaining their parent conversation. Its `engine_identity.cc` fixture holds a writable native rollout file;
it exercises production identity discovery, not a real Codex conversation.
`browser_opening_tests` is a standalone native CMake target: it executes the
production asynchronous routing/identity flow with delayed Host callbacks and
the real ownership store, while replacing CEF scheduling and page creation. It
covers changed/missing identities with and without a cache refresh, expiry,
process exit, unchanged identities and process-only compatibility.
The standalone acceptance recorded below is **historical** and does not prove
the new embedded UI. Embedded acceptance uses a separate signed CtrlX test copy,
an isolated tmux server, private profile and the repository's E2E API socket.
Run only one E2E host at a time. Never replace the production app for this test.

The repository-local `plugin/ctrlx/skills/agent-browser/SKILL.md` documents the
bounded CLI operations. It is not installed into a running Codex automatically.

Focused identity/launch tests (18) cover ancestry, nested/sibling instances,
PID reuse, concurrent first calls, private paths and unmodified launch commands.
CLI subprocess checks detach from any calling Codex to verify fail-closed
behavior and inherited-token refusal without accidentally opening a browser.
They also cover argument quoting and optional launcher shell functions.
Ownership unit tests
can run without a GUI:

```sh
swift test --package-path CtrlxPackage --filter 'AgentBrowserIdentityTests|SessionLaunchPreparationTests|SessionDirectoryResolverTests'
clang++ -std=c++20 CtrlxPackage/AgentBrowser/tests/ownership.cc -o /tmp/ctrlx-browser-ownership-test
/tmp/ctrlx-browser-ownership-test
clang++ -std=c++20 -fno-exceptions CtrlxPackage/AgentBrowser/tests/helper_paths.cc -o /tmp/ctrlx-helper-paths-test
/tmp/ctrlx-helper-paths-test
clang++ -std=c++20 -fobjc-arc -framework Foundation \
  CtrlxPackage/AgentBrowser/tests/page_keys.mm -o /tmp/ctrlx-browser-keys-test
/tmp/ctrlx-browser-keys-test
python3 CtrlxPackage/AgentBrowser/tests/cli.py CtrlxPackage/.build/debug/CtrlxCLI
clang++ CtrlxPackage/AgentBrowser/tests/identity.cc -o /tmp/ctrlx-browser-test-identity
python3 CtrlxPackage/AgentBrowser/tests/embedded.py \
  '<signed copy with bundle ID com.ctrlx.embedded-acceptance>/CtrlX.app' \
  /tmp/ctrlx-browser-test-identity --restart-check
```

The embedded harness checks two source sessions with opposing focus, native
view attachment, child routing, trusted input, bounded page actions, shared
storage and per-run ownership. `--restart-check` additionally verifies child/
parent closing, DOM preservation on reattachment, graceful quit/restart,
persistent and session cookie survival, old-grant rejection, and new crash
reports, then exits the test app. Without that flag it leaves the test host
alive for manual tab/split/close inspection. Quit only that test app afterwards.
Its shells use a private `ZDOTDIR` configuration without personal startup files
or shell history. First-use Keychain prompts are always user-operated;
`--interactive-setup` permits a supervised unbounded first load.
For isolated lifecycle tests, pair `--e2e-test` with
`--e2e-browser-mock-keychain` and an explicit `--ctrlx-state-root`. This maps
Chromium's [mock keychain test switch](https://github.com/GoogleChrome/chrome-launcher/blob/main/docs/chrome-flags-for-tools.md)
and selects `browser-mock-profile` beneath that root. The existing
`browser-profile` is preserved. This mode verifies page/storage/lifecycle
behavior with test credentials; real Keychain authorization and existing
login persistence require their own acceptance evidence.
If the initial authorization outlives a bounded test, `--resume <printed state
directory>` reuses the exact live host and fixture grants. It refuses to replay
a run once any page mutations have begun. Never print `fixture-grants.json`:
it contains private test credentials, not acceptance evidence.
The identity helper is a real process inside each test pane, **not real Codex**;
real-agent acceptance must be reported separately.

### Embedded verification status (2026-09-23)

- Complete Mac Release build and deep/strict signature verification passed.
- 56 focused Swift tests passed (identity, routing, layouts, launch, shutdown,
  existing WebKit/remote URL policies), plus native ownership/helper-path/key
  tests, CLI refusal/parsing tests, setup-wait tests and skill validation.
- After user-operated Keychain authorization, the isolated two-session native
  acceptance passed: opposing-focus routing, attached browser views, trusted
  Chinese input/clicks, the bounded page-action suite, cross-run refusal, child
  inheritance/closing, parent DOM preservation on reattachment, and closing a
  tab without closing the parent CtrlX window or the other session's page.
- The full graceful-restart check passed: localStorage, persistent cookies and
  session cookies survive; old epoch grants are rejected; both test launches
  exit normally with no new browser/Helper crash reports.
- This check caught two additional defects: using the UI refresh cache could
  miss a source pane during startup (and hide linked-session ambiguity), and
  immediate CEF teardown could lose pending cookie writes. Live, non-deduplicated
  routing and awaited cookie flushing fix these causes. Regression coverage is
  in `AgentBrowserRoutingTests` and `tests/embedded.py --restart-check`.
- Native acceptance evidence: `/tmp/ctrlx-embedded-final-acceptance.log` and the
  test state's `acceptance.json` (state directory printed in that log).
- Desktop UI inspection is unavailable in this environment. Visual layout,
  mouse/drag split-tab behavior and **real Codex embedded-host acceptance** are
  not claimed by the deterministic native-process fixture. The earlier real
  Codex standalone results below do not prove the new embedded UI.
- At that checkpoint, production CtrlX was not restarted or replaced. No
  commit, push or release was performed.

### Host startup regression (2026-09-27)

The first production install exposed a host-side rollout-reader defect that
the isolated browser fixture could not cover. `CodexRolloutPostureReader` used
`readToEnd()` on the entire transcript when the latest turn context was outside
its 256 KiB tail. A real multi-day transcript caused an approximately 3 GB read;
the embedded process trapped in Chromium while Foundation allocated that read.
The previous installed app was restored before changing the reader.

The reader now walks backward from a captured EOF, requesting at most 256 KiB
per read, retaining at most a 1 MiB record and scanning at most 8 MiB per lookup.
It preserves complete JSON/UTF-8 across chunk boundaries. An oversized record,
truncation/read failure or exhausted scan budget returns `user` (keep permission
notifications), not an older `auto_review` result or a snapshot fallback. This
can conservatively show a permission notification for an unusually large turn;
it does not change Codex's actual approval configuration.

Regression coverage includes sparse 3 GiB files without allocating/writing
3 GiB, oversized and multi-chunk records, byte/newline boundaries, and a plugin
integration test proving an inconclusive scan cannot suppress an approval form.
Run `swift test --package-path CtrlxPackage --filter CodexPluginCoreTests`.

Local validation after this fix: 192 Codex-core tests passed; the Mac Release
build and deep/strict signature verification passed. The fixed build replaced
`/Applications/CtrlX.app` with a recoverable backup, preserved both live tmux
sessions, and ran for over 13 minutes without a new CtrlX crash report. The
existing real Codex process (no wrapper/restart) successfully opened and read
`https://example.com` through the installed CLI; `tabs` confirmed its source
session/pane routing and `embedded: true`, then `visible: true` after `show`.
This is a real-agent smoke test, not a claim that every browser operation or
visual layout has been manually accepted. No commit, push or release.

## Historical standalone acceptance (before embedding)

The `integration.py` standalone launcher and `real_codex.py` below describe the
old companion architecture. They are retained as regression fixtures/evidence,
not as launch instructions for the embedded host. In particular a Codex spawned
outside a CtrlX tmux pane now fails routing instead of opening a separate app.

The integration test uses a new private temporary profile and local HTTP fixture.
Its `page_actions.py` fixture covers fill/clear/insert, Chinese/multiline/email
inputs, trusted keyboard events, Shift+Tab, select-all, form idempotence, input
redaction, pagination, scrolling, condition deadlines, navigation, concurrent-tab
availability, parameter bounds, and cross-group refusal for every new verb.
It tests cross-group refusal, trusted input, child inheritance, cookie/storage
persistence, process revocation and stale grants. **Five consecutive runs passed
on 2026-09-23 after the fixes below (ten browser launches).** The tests use real
CDP input (`isTrusted=true`), switch to the other instance's tab before each
input/click, and wait for the fixture's asynchronous update without replaying
mutations. Click/type now explicitly reveal and focus their authorized native
CEF tab; setting DOM focus alone did not ensure the hidden tab received input.

First-use authorization must not race the automated load deadline. In a captured
failure, macOS recorded browser PID 66572 exiting at 09:46:20, followed by the
user approving Always Allow at 09:48:08 and Security reporting
`errSecCSNoSuchCode` (-67065). The stored item ACL still lacked Agent Browser.
The stale prompt outlived the timed-out test process; repeated relaunches only
added more prompts. The user had correctly entered the password.

For supervised first-use setup, append `--interactive-setup` to the integration
command. This keeps the same process alive without an initial page-load deadline;
the user handles macOS authorization locally, and Ctrl+C cancels. Do not rebuild
or launch additional copies while waiting. All subsequent test assertions retain
bounded deadlines, including restart persistence. Routine runs retain the
30-second load deadline (`CTRLX_TEST_LOAD_TIMEOUT` can override it). The helper
does not read, modify or automatically approve Keychain permissions. Regression
checks: `python3 CtrlxPackage/AgentBrowser/tests/wait_policy.py`.

With the first-use process kept alive, user authorization was saved for the
current Agent Browser. Rebuilding with the same signing identity and the ten
subsequent test launches required no further intervention; both persistent and
session fixture cookies survived browser restart. System authorization must
remain user-operated: do not disable cookie encryption, export keychain
credentials or automatically approve access.

## Real Codex acceptance (2026-09-23)

**Historical wrapper-based acceptance, before automatic identity discovery:**
passed with two real `codex-cli 0.155.1` processes (`gpt-6-astra`), not mock
agent identities.** The opt-in harness starts `codex exec --ephemeral` through
the packaged `CtrlXCLI browser run`, copied the exact packaged skill into each
isolated test workspace, and records actual CLI calls plus independent fixture
events. It does not install a plugin into the user's active Codex configuration.

```sh
python3 CtrlxPackage/AgentBrowser/tests/real_codex.py \
  .build-local/DerivedData/macOS/Build/Products/Release/CtrlX.app --manual-ui
```

This test consumes Codex quota and uses the normal CtrlX Agent Browser profile,
with only a loopback page and a uniquely named, fake login cookie/storage entry.
No real account or system Chrome profile is accessed. `--manual-ui` keeps A alive
while the operator creates the printed Manual URL in a new native tab and assigns
it to A, then creates the printed `ui-done` marker. Omit it for automated checks.

The current harness uses **plain `codex exec`**, with no browser wrapper or
context environment variable. It checks that each CLI-discovered kernel PID is
the actual Codex PID, in addition to the page actions and isolation checks below.
The earlier results in this section describe the prior wrapper-based runs.

Verified:

- CLI lazily opens the companion from inside the complete signed Mac bundle.
- Both agents load the packaged skill, open/read their own pages, type Chinese,
  click and take PNG screenshots. Independent fixture events confirm exactly one
  submission per agent, with both input and click `isTrusted=true`.
- A opens a child tab into its own group. B sees only B's tab and cannot read A's
  exact tab ID while A is still running.
- B sees A's fake login without logging in again. Cookie/storage survival across
  browser restart also passes the deterministic integration test against the
  **nested, packaged** companion executable (two additional browser launches).
- Native UI assignment moves a Manual tab to A; A's final CLI listing includes
  it. B's exited instance disappears from the assignment choices.
- After both real Codex processes exit, their saved contexts are rejected and
  the native UI marks the groups Ended without closing their pages.
- A separate CtrlX run using the existing E2E isolation flags opens the companion
  from its toolbar. The original New Browser action and terminal remain present.
  The production CtrlX process and its tmux sessions were not restarted.

This acceptance caught and fixed a packaging-only startup crash: CEF's default
top-level bundle lookup selected the outer `CtrlX.app`, not the nested companion.
`main_bundle_path`, `framework_dir_path` and `browser_subprocess_path` now point
explicitly into the executable's own bundle. Standalone-only tests had missed it.
The first real run correctly failed; the rerun after the fix passed.

Local proof artifacts are under
`.build-local/agent-browser-acceptance/20260923-real-codex/`: `acceptance.json`,
independent `fixture-events.jsonl`, A/B Codex transcripts and page screenshots,
plus toolbar, manual-assignment and ended-instance UI captures. They are ignored
build evidence, not source files or authentication credentials.

Still outside this acceptance: real-site OAuth compatibility, iOS/remote browser
control (not in scope), tab-layout restoration, and distribution-grade hardened
runtime / notarization. The archive gate remains intentional. The local DMG is a
development artifact, **not** a published release. No Qcloud upload, production
installation, commit or push was performed.

### Expanded CLI acceptance (2026-09-23)

The next increment passed two real Codex instances using the rebuilt complete
Mac package and its updated 69-line skill. Both performed fill → Meta+A → type
→ click → text wait, idempotent checkbox setting, native select, nested scroll,
scoped/paginated read and screenshots. Independent fixture events confirmed
exactly one checkbox change and one submission per instance, trusted key/input/
click events, Beta selected and scroll position 120. Select events are explicitly
synthetic. Shared fake login, child ownership, cross-instance refusal and
post-exit revocation also passed. Actual transcripts verify successful invocation
of every new operation; this is not just an agent's self-reported result.

The first expanded real run exposed a usability gap: the old read response gave
the result paragraph's text but not its selector, so Codex correctly refused to
invent a selector for `wait`. Read now includes readable/named regions and scroll
metadata alongside controls. The rerun passed without supplying fixture selectors
in the prompt. Cold-start timeout errors now also distinguish startup from an
unsafe path and make clear that no page action was sent.

A final deadline regression reproduced the minimum-timeout bug before the fix:
delaying the first probe by 100 ms consumed the entire 100 ms timeout even on a
ready page. The first probe is now immediate. Tests also deliberately block the
fixture renderer for 1.5 seconds: a 300 ms wait still times out in under a second,
other tabs stay available, and late renderer responses cannot complete an expired
request. No page mutation is retried.

Deterministic CEF action/ownership regressions, bounded-key tests, CLI parsing/
identity tests, 3 setup-wait tests, 9 Swift launch tests, skill validation, complete
Release build and deep/strict signature verification passed. Evidence is in
`.build-local/agent-browser-acceptance/20260923-page-actions/` (including the
first-run failure log); `final/acceptance.json` records the second successful
two-Codex run against the final deadline-fixed signed package. The production
app remains untouched; no install,
commit, push, public release or real-site OAuth validation is implied.

### Post-install helper crash regression (2026-09-23)

User testing exposed a gap in the preceding acceptance: page operations and the
browser's own exit status passed while a late Helper crashed at shutdown. This
was reproduced against `/Applications/CtrlX.app`; it was not just an old dialog.
The crash was in CEF's framework-bundle path initialization. Ordinary child
processes inherit the explicit path switches, but auxiliary launches can omit
them and resolve the outer CtrlX bundle instead of the companion.

`Helper.cc` now supplies missing framework/main bundle switches from its own
canonical executable location before sandbox initialization and CEF execution.
Existing switches, argument boundaries and Chromium's sandbox are preserved.
The path unit test covers standalone/nested bundles, spaces, helper variants and
invalid layouts. Integration checks now watch for new browser/helper `.ips`
reports, including a five-second reporting window after each graceful shutdown;
redacted report paths are handled as well. Run these checks without other Agent
Browser instances generating crash reports concurrently. The pre-fix installed
binary fails this check; the corrected nested companion passes it.

### Automatic caller discovery acceptance (2026-09-23)

Passed against the development-signed complete Mac build `20260923-083441`:

- 18 Swift identity/launch tests; CLI parsing, detached/no-Codex refusal,
  inherited-context refusal; ownership/helper-path tests; skill validation.
- The current, already-running Codex was identified by the packaged CLI with
  `CTRLX_BROWSER_CONTEXT` removed, without restarting it or opening the browser.
- Two plain `codex exec --ephemeral` instances (no wrapper, no context env)
  passed the full `real_codex.py` fixture. Discovered PIDs exactly matched both
  real processes. Repeated page actions kept each runtime's own group; B could
  not read A's tab. Shared fake login, trusted input, child tabs, pagination,
  waits, controls and screenshots passed. After exit both grants were rejected.
- The first concurrent-context test exposed Foundation's mkdir/attribute timing
  window. Private directories now use atomic `mkdir(..., 0700)`; parallel first
  callers then consistently reused one identity and registration.
- Complete Release build and deep/strict signing verification passed. The first
  build encountered obsolete static Swift modules after dependencies became
  shared frameworks; moving those generated caches aside allowed a clean link.

Proof: `.build-local/agent-browser-acceptance/auto-discovery-k83ga_bm/`.
This increment does not install the app, refresh the user's installed skill,
commit, push or publish. Install the new app **and refresh the Agent Browser
skill** for ordinary use; the previously cached skill still requires the old
wrapper. No shell startup files or `codex` executable were modified.

### Stable source association

Browser sources resolve the persistent Host/pane identity to current placement.
Rebuilt raw pane numbers do not create a new page or attach it to an unrelated
terminal. The native owner key is AgentID + plugin + conversation, without the
tmux server generation; current run tokens, process checks, revoked grants and
human takeover remain independent. Simulator sources use the same persistent
pane rule. See [Agent identity](agent-identity.md).

## Conditional Viewer previews

Frame requests (including extension-manager frames) can carry `knownFrameID`. The
Host hashes the captured JPEG together with its dimensions and navigation/input
generation; matching requests receive an explicit unchanged marker plus current
metadata/control information. Older requests still receive JPEGs. The Viewer
requires the exact cached base and keeps normal geometry and lease checks. Idle
polls back off from 180 ms to at most 2 seconds. An actively loading browser
page keeps the 180 ms interval. Page input and its acknowledgement each wake
the Viewer and start a 240 ms interaction period. During that period captures
start at least 80 ms apart, including request time. An earlier capture returning
unchanged cannot put the Viewer back into idle polling. Scrolling and dragging
temporarily cap the requested long side at 1280 pixels. The next capture after
motion uses the latest display size, with no change to Host geometry or the
control lease. Existing scene/visibility cancellation still stops watching. This
reduces captures while idle and avoids retransmitting identical images; it does
not introduce a CEF paint subscription or skip the capture needed for comparison.
The 2-second idle ceiling retains frequent renewal of the existing 20-second lease.
See [shared transport](streaming-architecture.md#shared-relay-transport-version-2).
