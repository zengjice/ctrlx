# Services Reference

Current component entry points and selected behavioral contracts. Paths below are
relative to `CtrlxPackage/Sources/` unless stated otherwise. Read the
[architecture](architecture.md) first and the [topic index](README.md) for scope.
Plugin/Viewer entry points were reconciled with `fa9c977` on 2026-10-11;
dated acceptance paragraphs retain their original test scope, not a fresh run.

## macOS Services

### AppKit layout diagnostics

Mac **Settings → General → Diagnostics → Debug Mode** also controls ongoing
browser-recording diagnostics. It defaults off per device, restores on launch,
and changes take effect immediately, including recordings already in progress.
The switch does not start Chromium. While enabled, recording start/prepare/first
frame/stop/finalize/completion and renderer termination are logged. Active
recordings (including finalization) add one progress sample every five seconds.
Samples contain phase age, frame/byte/error/skip counts, page visibility, Host
process resident/footprint bytes, build/OS identity and cached window/tab-layout
counts and selections. This samples Host memory, not the sum of Chromium helper
processes; a main-thread stall also stalls sampling.

`BrowserDiagnosticStore` writes each small JSONL entry synchronously, without a
background flush queue, to `~/Library/Logs/CtrlX/Browser/`. Three rotating files
are limited to 2 MiB each (directory 0700, files 0600). Turning Debug Mode off
stops collection, retains evidence and does not affect recording. A write failure
stops collection until toggled again and reports one error in the system log.
E2E uses only `<state-root>/browser-diagnostics/` and requires an explicit root.
No full URLs, headers, credentials, output paths, page/terminal text or window
titles are collected. Browser network-permission and navigation diagnostics may
include the site origin (scheme/host/port only), permission decisions and error
codes; console messages are reduced to categories. See [network permissions](agent-browser.md#local-service-and-network-permissions).
Periodic samples never request layout or walk the view tree.

For an intermittent recording crash, enable this switch on the **recording
Host**, reproduce, then collect the entire `Browser/` directory together with
the matching macOS `.ips` crash report and approximate crash time. These are
pre-crash breadcrumbs, not a crash fix or a substitute for the crash stack.
`BrowserDiagnosticsTests` covers setting persistence/live toggling, failure
handling, rotation, private permissions, isolation and content-free snapshots.
The isolated signed Debug-app test `AgentBrowser/tests/recording_diagnostics.py`
uses the live settings binding, checks background capture and bounded sample
cadence, verifies capture continues after diagnostics are disabled, and confirms
logs remain readable after abruptly killing only its disposable Host. Run it
through the managed artifact wrapper with a `prepare_upstream_probe.sh` fixture,
passing `<fixture>/CtrlX.app <fixture>/agent-browser <fixture>/codex`.

`AppKitDiagnostics` synchronously records the first toolbar/window-layout
exception reported through the native `CXBrowserApplication` per launch. The
bridge always forwards the exception to AppKit afterward, including when
diagnostics fail; this is evidence collection, not recovery or a layout fix.
It runs independently of the optional debug UI setting.

Reports live in `~/Library/Logs/CtrlX/AppKit/` (directory 0700, JSON files 0600),
retaining at most five reports. E2E launches require `--ctrlx-state-root` and
write only to its `appkit-diagnostics/` child. Snapshots include build/OS identity,
stack frames, window role, sanitized connection state, stable toolbar item IDs,
cached geometry and constraints. Native view addresses can be matched to AppKit's
`NSToolbarItemViewer` loop warning. Collection never requests layout, fitting or
intrinsic sizes, and excludes exception reasons/userInfo, window titles, labels,
terminal content, drafts and URLs.

`AppKitDiagnosticsTests` covers capture, context updates, no relayout/content
collection, synchronous failure handling, retention and E2E storage isolation.
The isolated signed-app probe `CtrlxPackage/AgentBrowser/tests/appkit_diagnostics.py`
verifies capture before AppKit terminates and superclass forwarding when the
diagnostics delegate throws. It injects a synthetic exception, not the original
intermittent constraint loop. Prepare an app with `prepare_upstream_probe.sh`,
then run it through `scripts/clean-build.py use-artifact --path <fixture> --
python3 CtrlxPackage/AgentBrowser/tests/appkit_diagnostics.py <fixture>/CtrlX.app`.

### FileBrowserClient / HostFileBrowser

Dependency-injected Host filesystem operations for Mac Host, Mac Viewer and iOS
Files tabs. Previews/search are bounded reads; explicit folder creation and
non-overwriting imports/uploads are supported. `HostFileBrowser` is an I/O actor
in `CtrlxServerFeature/Services/FileBrowserClient.swift`; `HostFileUploads` owns
upload state. Per-connection `FileBrowserCommandQueue` keeps file requests
outside the keyboard receive loop.
See [Host-backed Files tabs](file-browser.md) for capabilities, bounds and tests.

### AppCoordinator (`CtrlxServerFeature/Coordinators/AppCoordinator.swift`)

`@Observable @MainActor` central coordinator for all services.

**Responsibilities:**
- Creates and owns all services
- Wires callbacks between services (plugin events, pane changes, commands)
- Two-phase init: sync (core services) + async (`setupAllServices()` for E2EE, connections)
- Auto-connects to paired devices on startup
- Observes system wake for reconnection

### TmuxService (`CtrlxServerFeature/Services/TmuxService.swift`)

`@Observable @MainActor` UI/discovery facade over tmux CLI interactions. Capture,
terminal input and committed Fit I/O are nonisolated; immutable dependency capture
and a locked command-configuration snapshot permit background callers. UI refresh
and session metadata remain on MainActor.

**Methods:**
- `refreshPanes()` - discovers all panes across sessions
- `validatePane()` - checks if pane target exists
- `detectAgentPanesIfAvailable()` - reliable process snapshot for lifecycle checks;
  nil means unavailable, not an agent exit. `LivePluginHost` preserves that
  distinction through `PluginHost.agentPanesIfAvailable()` for Codex's exit
  monitor. A failed probe must not clear identity or trigger automatic pane close.
- `capturePane()` - captures scrollback with ANSI sequences
- `capturePaneWithScrollbackForStreaming()` - captures with cursor positioning for streaming init
- `getPaneDimensions()` / `getPaneId()` - dimension tracking
- `sendKeys()` / `sendInterrupt()` - send input to panes
- `createSession()` - creates new tmux session with dimensions
- `probeVisualConflict()` - detects whether the user's rc files clobber the `$VISUAL` CtrlX sets (see [Editor Override](#editor-override-ctrl-g) below)
- `injectVisualOverrideIntoExistingShellPanes()` / `clearInjectedOverrideTracking()` - manage the opt-in `export VISUAL` injection

**Config:** `tmuxPath` (default: `/opt/homebrew/bin/tmux`), optional `socketPath`, `overrideVisualInShellPanes` (mirrors `AppSettings.editorOverrideMode`)

Selection-only lookups use `containsSession(named:)` against panes and resource-only
sessions rather than constructing the full grouped session list. Main-window
diagnostic context reads the current tab state once per view evaluation. Complete
`windows`/`sessions` grouping is cached until pane metadata changes; resource-session
changes invalidate session grouping. Cached reads still observe the source collections.
`session(named:)` uses the cached list or groups only the requested session, including
resource-only sessions. Debug Mode counts actual grouping work, described in
[Host scheduling diagnostics](streaming-architecture.md#host-scheduling-diagnostics).

Mac sidebar sorting computes each session's keys once per sort. Local and remote
rows receive comparable display snapshots; status, progress and menu values share
one aggregation. Unchanged rows skip display updates while theme and configured
field changes remain observed by SwiftUI.

Mac and iOS use a Host-owned order and group membership for each session's
terminal, Files, Browser, and Simulator tabs. Drag onto a tab or group to combine
them, or drop at the leading edge of a tab to reorder. Click or tap a group to
show its tabs vertically. Drops on expanded members reorder within that group.
Drag a group header to move the group as a unit, including automatic source-pane
groups. In the iOS Tabs panel, tapping the entire group row (name, empty space,
count, or chevron) expands or collapses it; long-pressing the row starts a group
drag, just like dragging a single tab. Manual groups expose **Ungroup Tabs** in a
separate tap-only **⋯** menu, without a competing long-press context menu.
Mac uses a vertical insertion line and iOS uses a horizontal line at the
destination; dropping a group does not merge it or change its members' ownership.
Group drags stay within the current Mac tab strip. Single tabs keep their existing
grouping and detached-window gestures. Shared group ordering requires an updated
Host; groups made entirely of private tabs keep their ordering on that client.
The first shared group move checks the revision of its initial visible order.
Manual group moves also validate the group's identity and exact current members.
Automatic groups validate the Host's current source-pane members, excluding private
tabs and manually grouped resources. Initialization preserves live tmux window order
and the visible rows of untouched manual and source groups, including hidden members;
source-group targets resolve to their first member in the complete session,
including members in other windows.
The initial baseline includes source groups wholly owned by other workbenches, in
their original pane order. Hidden top-level rows retain their positions relative
to stable, unmoved neighbors; a partially visible manual group cannot seed a row
position from its later members. Both edges of a visible gap use the first shared
row after that gap within the same section, skipping private Files. Section-end
drops retain anchors outside that section.
Both fresh and saved legacy layouts locate hidden top-level tabs before the
source-group suffix, using displayed row order rather than resource catalog positions.
Only an unseeded catalog fills visible member slots from the sender's initial order,
preserving Browser/Files order without shifting unrelated rows. Saved Host top-level
positions and member order remain authoritative even when client-local groups split
the shared row. Visible source groups retain their pre-drag order, including when a
source terminal has been detached. Mac initial-order metadata excludes client-local
group members so their fragments cannot reposition an untouched shared group.
Private anchors and split boundaries are resolved in the complete session order;
moving an iOS private group preserves the relative order of shared rows.
Mac group anchors include tabs in other native windows. A split manual group moves
its full shared membership without changing ownership; client-local groups stay local.
Delayed group confirmations respect later explicit sorting; a passive Host broadcast
does not cancel a private anchor. Unseeded Host snapshots include the live catalog
without saving it. Automatic group moves include members in other splits or native
windows; local group moves do not submit terminal or browser ordering callbacks.
iOS and Mac map restored groups through the complete projected row order, comparing
relative row order rather than numeric slots. Insertion anchors must stay on the
same side of unchanged rows. Explicit visible drop boundaries take priority over
unrelated hidden rows.
iOS uses the same first-group initialization as the Host, preserving untouched rows while
the moved group's terminals stay together. Its preview uses the current session's
window order rather than saved private-tab positions. Terminal edits read tmux's current order
and reject a commit if it changed after planning.
The first shared edit merges the initiating device's visible order into the full
session. Terminal order follows the current tmux window indices. A Mac workbench
reorder keeps the index slots of its visible terminals and their placement
relative to resource tabs. The Host confirms the change before publishing.
Editing only resources leaves tmux indices intact.
The Host stores edits by persistent session and tab IDs and removes them when
the session is explicitly closed. Viewers ignore older revisions. Mac keeps
client-local tab placement and split changes on the initiating device and moves
a tab between workbenches after a shared edit succeeds.
iOS keeps private Files positions on the device when the Host changes the shared
order, including within source-pane groups. A local drop can move private rows
around shared tabs and collapsed groups while preserving shared order. The Tabs
panel and horizontal navigation use the same mixed order.

**Modified arrows:** Mac Host and Viewer share `InteractiveTerminalView`. The
SwiftTerm fork encodes Shift+arrows as legacy `ESC [ 1 ; modifier A/B/C/D`
without requiring Kitty negotiation. `TmuxKey.from(bytes:)` preserves these
modified sequences as `.text`, rather than collapsing them to plain arrows.
They use the existing wire format and literal tmux paths (`send-keys -H` in
control mode, `send-keys -l --` in the process fallback), bypassing tmux root
key bindings. Update the Mac where the keyboard input originates; an older
host can already receive these literal bytes, and no Relay update is needed.
Composition is determined by SwiftTerm's actual marked text (`hasMarkedText()`),
not a separate keyboard-protocol flag: arrows remain IME-owned while choosing
candidates, but committing or clearing the marked text restores terminal routing.
Regression coverage: `MacTerminalInputTests`, `TmuxKeyCsiParsingTests`, and
`LocalKeystrokeInputTests` (including post-IME-commit arrows and isolated real-PTY
checks). The fork's `MacModifiedArrowTests` also covers composition cancellation,
empty marked text, bracketed paste, and starting a new composition in both protocols.

**Codex question auto-expansion (Mac Host, Mac Viewer and iOS):**
`CodexQuestionPrompt` recognizes the live `Queued follow-up inputs / ? N questions /
shift + ← to answer` footer immediately above Codex's known empty composer. It
also accepts the compact `shift+← to answer` hint observed in Codex 0.158.0,
the no-plus `shift← to answer` hint observed in 0.160.0, and
the optional question age (`? 1 question · 14s`, including h/m/s duration parts).
The current recognizer accepts `shift` (case-insensitive) or `⇧`, followed by
`←` or `Left`, with or without `+` and whitespace. Examples:
`⇧← to answer`, `Shift + Left to answer`, and `⇧ + ← to answer`.
Only the complete nearby footer is joined across wrapped rows; modifier/arrow
order is not arbitrary, and other keys or additional modifiers are rejected.
The known `⚠ weekly limit: N% left · /status` and
`⚠ weekly limit: only N% left` warnings may follow the answer hint before the
composer, including word wrapping within the same eight preceding live rows.
The optional `· resets at TIME` segment before `· /status` accepts Codex's
24-hour (`14:43`) and 12-hour (`2:43 PM`) clocks, with an optional `on 4 Nov`
date. Reset-time and date changes do not change question identity.
Codex's `only <1% left` (or `<1% left`) is also accepted as a specific
presentation of a positive balance below 1%; arbitrary comparisons and fractional
percentages remain unsupported. Only a complete weekly-limit suffix is accepted;
unknown warnings, incomplete
suffixes and intervening output still fail closed. Warning changes are
presentation-only and cannot re-arm a dismissed question.
Braille animation is ignored only around known footer/empty-composer structure,
not inside a user's draft. Source: `CtrlxCommon/Models/CodexQuestionPrompt.swift`.
Mac/iOS native readers resolve terminal-owned graphemes, convert unwritten NUL cells
to spaces and skip the trailing cells of wide glyphs. This preserves word gaps
and actual draft text without changing the terminal buffer; tmux's textual Host
recheck still uses the same strict parser. The native reader lives in
`CtrlxCommon/Utilities/CodexQuestionPrompt+Terminal.swift`.
Age is presentation-only: ticks neither restart the 350 ms stability check nor
re-arm a dismissed queue. Other shortcuts, arbitrary suffixes, incomplete hints
and drafts still fail closed. Mac/iOS-side
recognition and the Host's screen recheck use the same `CtrlxCommon` parser. The
native wrapper checks a stable screen after 350 ms; only the key window's focused,
visible terminal at the live bottom is eligible (no editor overlay, text selection,
mouse drag or marked IME text). Typing postpones the check. It neither changes
focus nor sends Enter/answers, and does not change the agent's working state.
Mac and iOS inspect completed terminal frames: synchronized output in progress
preserves an existing stability deadline. If that deadline expires mid-frame,
the native frame-completion event resumes the check, revalidating the live prompt
and input eligibility before sending. Parsing an output chunk also defers checks
until the whole chunk and any viewport restoration finish. Continuous status
redraws therefore cannot keep restarting the wait. Cancellation or a new question
identity discards a check waiting for frame completion.

Local panes call `TmuxService.expandCodexQuestions`; viewers enqueue the additive
`ExpandCodexQuestions(expectedCount:expectedQuestionID:)` intent behind existing keyboard input.
The intent requires an explicit `codexQuestionsHandled` acknowledgement. The Host
reports true after tmux accepts the opener, when another viewer already handled
that count, or after accepting a reduced/empty queue baseline; it reports false
when a guard defers the attempt. This confirms Host handling, not TUI rendering.
The Host checks the foreground command, cursor, copy mode and actual screen before
sending `S-Left`. When tmux reports a shell wrapper instead of `codex`, the Host
reuses the agent-process scanner with a fresh snapshot to verify Codex in that pane, then rechecks
the live screen before claiming the opener. Non-shell commands and missing/failed
process snapshots fail closed. Duplicate counts do not repeat the process scan.
The Host commits a growing count only after sending the opener successfully;
clients commit their count only after a positive acknowledgement. Host-wide
queue-count deduplication within each question identity prevents duplicate automatic
opens from multiple viewers, tab remounts and Escape/redraws. The Codex question hook
supplies a session-qualified `tool_use_id` through `NotificationSpec.questionID`.
The Host publishes it as optional `PaneState.codexQuestionID`; this field advertises
identity-check support for that pane. A new identity resets both Host and native
client deduplication, so two consecutive single-question calls do not require a
visible empty queue between them. Repeated snapshots of the same identity do not
reset it. Intents carry the observed identity; the Host rejects stale identities,
including changes during an awaited screen check or key send, and clients ignore
acknowledgements from an older identity. Notifications still leave agent lifecycle
and response forms unchanged. Queue reductions
do not auto-open; a verified empty normal composer resets the baseline. Closed
panes discard their state. Pane refreshes preserve question IDs received or changed
while awaiting tmux, together with their handled counts; the next refresh reconciles
them even if the pane list is unchanged. There is no polling timer or history/rollout scan.

This is intentionally a conservative TUI convenience, not an App Server question
API: unknown/localized layouts and custom empty placeholders stay manual. Without
question hooks or when paired with an older Host that omits the identity, the
count-only fallback still needs an observed queue reduction for equal-count
replacements. A missed/failed
attempt can retry on a later native output/focus/eligibility event, without a
polling loop. A successful attempt remains deduplicated after Escape/redraw.
Existing Shift+Left remains usable. For remote auto-expansion, update the
**Host Mac and viewing client (Mac/iOS)**. The Viewer requires the optional
`supportsCodexQuestionAcknowledgement` capability before sending an intent;
older Hosts remain manual, without a raw-key fallback or response wait.
The elapsed/no-plus footer compatibility fixes also require
an updated **Host Mac and viewing client (Mac/iOS)**: supporting the wire command
alone is not enough, because the Host independently parses the footer. For example,
Host 3.0.40 rejects both the compact shortcut and elapsed suffix. Relay deployment
is unnecessary; the new response and capability fields are optional and travel
inside the existing encrypted payload. The `CodexQuestions` OSLog category records
Host refusal/send results, client eligibility (focus, selection, scrollback and
composer recognition), deduplication and acknowledgement results without
question/draft content or hook IDs. Native eligibility diagnostics are emitted only
when their reason changes. Recognition failures distinguish an invalid cursor row,
a cursor away from the input start, an unknown/nonempty composer and an unknown
footer. iOS also records cursor coordinates and grid dimensions, never row text.

On iOS, `TerminalCodexQuestionExpansion` runs outside SwiftUI observable state.
The selected pane's native wrapper reads at most nine live rows, after parsing
terminal output, and checks again after 350 ms. Unrelated output does not extend
the deadline; a changed or unrecognized footer in a completed frame does. It
requires the input proxy's focus,
an active scene, a ready stream, both native viewports at the bottom, no copy/menu,
IME, cursor-navigation operation, drag or mouse-scroll momentum, and no blocking
response form/quick-action overlay. Typing, stream reset, resize, focus loss and
view teardown cancel pending checks. It never moves focus or scrolls the viewport
to force eligibility. Counts enter the same `KeystrokeDebouncer` FIFO as text and
mouse input, with a two-second acknowledgement timeout. Pending acknowledgements
suppress duplicate enqueues; queue cancellation reports failure to the scheduler.
Host-wide dedup also covers an iPhone and Mac viewing the same pane.
Tests: `CodexQuestionPromptElapsedTests`, `CodexQuestionPromptUsageWarningTests`, `CodexQuestionTerminalTests`, `CodexQuestionExpansionTests`,
`CodexQuestionShellWrapperTests`, `TerminalCodexQuestionExpansionTests` and
`KeystrokeDebouncerTests`; wire compatibility is covered by
`CodexQuestionAcknowledgementTests` and the isolated encrypted relay fixture in
`TerminalPasteTransportTests`. Opening and answering the elapsed
footer passed manual acceptance on iPhone Air with the updated Host (2026-09-30).
The complete UIKit focus/scroll/menu matrix still needs on-device acceptance;
the scheduler and Host guards run in unit tests.
The 2026-10-19 blank-cell change passed 75 focused tests and an iOS Simulator
build, including real SwiftTerm buffer fixtures with Unicode drafts. The recurring
3.0.81 (14) iPhone failure was traced to local recognition, but its actual parser
inputs were not captured before the device became unavailable. This change has
not yet passed physical-device acceptance for that reproduction.

### Editor Override (Ctrl-G)

CtrlX points `$VISUAL` at the bundled `ctrlx edit` CLI (via tmux `-e` on every session) so Ctrl-G in Claude Code / Codex opens the in-app prompt editor. Spawned panes run a login shell that sources the user's rc files **after** the session env is applied, so a user with `export VISUAL=<their editor>` in `~/.zshrc`/`~/.bashrc` clobbers CtrlX's value and Ctrl-G opens *their* editor instead. The override is **consent-based** (issue #591) — CtrlX's env is a default, never a silent override.

Key files: `EditorOverride.swift` (pure helpers + `EditorOverrideMode`/`VisualProbeResult`), `TmuxService` (probe + injection), `AppCoordinator` (coordination), `EditorOverrideDialog.swift` (the dialog), `EditorsSettingsView.swift` (`PromptEditorOverrideSection`).

**1. Conflict probe.** At startup (only when `CtrlxCLI` is bundled, and in either `ask` or `overrideInCtrlxSessions` mode), `TmuxService.probeVisualConflict()` creates a detached probe session named `__ctrlx_probe` with `-e VISUAL=__ctrlx_probe__` and the normal `default-command` wrapper (real pty / env / startup), types `printf 'CTRLX_PROBE=%s\n' "$VISUAL"`, and polls `capture-pane` (~10s) for the marker. Sentinel intact → no conflict; a different value or empty → conflict (the user's value is remembered for the dialog copy). No CLI / unknown shell (nushell) / timeout → treated as no-conflict. The probe session is filtered out of every user-facing list by its name prefix (so injection never touches it — the probe stays honest even while override is active). Re-run on demand from Settings ("Re-check now").

**2. Dialog.** Deferred from launch to the **first session creation** (when "Ctrl-G" has context). Shows the conflicting value and three choices:
- **Fix it in your shell config (recommended)** — keeps the setting at *Ask*; shows a copyable guarded line `[ -n "$CTRLX_SOCKET" ] || export VISUAL='<their value>'` (CtrlX exports `CTRLX_SOCKET` before rc files run, so the rc can detect a CtrlX pane). The next launch's probe verifies; if fixed, the dialog never returns.
- **Override in CtrlX sessions** — enables keystroke injection (below).
- **Keep my editor, stop asking** — never override, never ask.
- Dismissing ("Decide later") leaves it at *Ask* — re-prompts on a later conflict probe.

**3. Injection (override mode).** Instead of tampering with shell startup, CtrlX types the export into shell panes:
- **New panes:** `refreshPanes()` injects a leading-space `export VISUAL='<ctrlx> edit'` (POSIX) / `set -gx VISUAL …` (fish) into each new known-shell pane. The bytes buffer until the first prompt, so they run *after* all rc files. The leading space keeps it out of history under `HISTCONTROL=ignorespace` / `HIST_IGNORE_SPACE`.
- **Existing panes** are injected when the setting is turned on.
- **App-launched agents** chain the export onto the agent command line in `createSession` (a direct-command pane never ran rc files, so the new-pane injector skips it).
- Per-pane dedup keeps it to one line per shell pane.

**4. Startup reconciliation.** A user who opted into the override only needs it while their rc actually clobbers `$VISUAL`. If they later remove their `export VISUAL` and CtrlX's `-e VISUAL` wins on its own, the per-pane injection becomes pure redundancy. So on launch in `overrideInCtrlxSessions` mode, `AppCoordinator` re-probes and, if the probe **positively** reports `.intact`, falls back to `.ask` (stops injecting) via `EditorOverride.shouldDropRedundantOverride(mode:probe:)`. A `.skipped` / not-yet-run probe is *not* treated as proof the conflict is gone, so the override is left in place. The same reconciliation runs on Settings → "Re-check now". If the conflict later returns, `.ask` re-prompts.

**Settings:** `AppSettings.editorOverrideMode` (`ask` / `overrideInCtrlxSessions` / `useMyEditor`). The pre-rename persisted override value is migrated on load without changing the user's choice. `AppCoordinator.setEditorOverrideMode(_:)` is the single mutation point — it persists the choice and mirrors it onto `TmuxService.overrideVisualInShellPanes`.

**Limitations:** the injected line is visible in scrollback; a nested shell (`exec zsh`) re-sources rc with no re-injection; changing the setting doesn't affect already-running agents; the override also affects `git commit`/`crontab` in those panes; typing within the first ~second of a pane opening (or an rc ending in `exec`) can interleave with / swallow the injected line. All are accepted trade-offs for users who explicitly opted in.

`baseEnvironmentVars` (injected via tmux `-e`, so they reach both app-launched and manually-typed `claude`) sets the Claude rendering/update flags **and** the OTEL export vars that point Claude Code at the Mac-local `OTLPReceiver` (`CLAUDE_CODE_ENABLE_TELEMETRY=1`, `OTEL_*` → `http://127.0.0.1:<OTLPReceiver.advertisedPort>`; issue #597). No content gates are enabled. The endpoint port is `OTLPReceiver.advertisedPort` — the port the receiver **actually bound** (its preferred port, or a fallback candidate when that was taken), published before any pane can be created, so the bind and the advertisement can't drift. When the receiver failed to bind every candidate, the OTEL block is skipped entirely (no dead endpoints). The property is computed per creation, not cached, so it always reads the settled bind.

### Prompt editor request lifetime

`EditorSessionManager` creates a new UUID for each live `ctrlx edit` request.
Mac Viewer submit/cancel commands include that UUID as optional
`expectedSessionID`; the Host checks it against the currently active editor
before writing or cancelling, without suspending between validation and the
operation. A replaced or completed request returns failure. Old commands without
the field remain decodable and keep their legacy active-pane targeting.

The Viewer also retains the terminal binding from the displayed editor, so a
known Host/tmux incarnation change rejects a delayed outgoing action. Only a
successful Host response clears the submitted text, and later edits survive that
response. Restored workspace drafts are text only and never recreate editor
requests or submit callbacks.

The local API captures the original pane identity before reading its temporary
file. Publication and submit require that same physical pane. Discovery retires
an editor whose pane disappears or changes before broadcasting replacement
metadata, returns an error to the waiting CLI, and retains its text against the
original persistent UUID. It never assigns that draft to a recycled pane number.
A live pane moved to another window/session keeps its editor.

The Host registers the editor completion continuation before publishing its
state, allowing a fast Viewer response while the broadcast awaits transport.
File-write failure leaves the request, continuation and edits available for
retry; it must not be reported as successful submission.

### Moving an Agent Tab between Rooms

The optional `agentTabMoves` catalog in authoritative session state enables
**Move to Room…** on Mac and iOS. On Mac, dropping a single Agent Tab on
a sidebar Room uses the same move action. A drop below the last row opens
the new Room prompt on the source Host. The Viewer sends one identity-bound
`moveAgentTab` request to the original Host and follows the confirmed route.
The Host verifies the source and destination in the tmux command queue, moves
the window with `move-window -d`, refreshes linked resources and Room grants,
and checkpoints the new placement under the recovery lock. Independent tabs
and Room notes retain the original Room ID. See the [move design](agent-tab-room-move-design.md)
for exclusions, concurrency and acceptance coverage.

### Closing terminals across workspace reconstruction

Mac and iOS close actions retain the target identity from before the running-
process query and confirmation dialog. On capable Hosts, process queries and
close commands carry that original identity. A session check follows the physical
session, independently of its current children; a window check follows the physical
window. Replacement targets produce an error and require a fresh user action.
Older Hosts keep the existing optional-field compatibility path.

Ordinary tmux discovery assigns missing session/window/pane UUIDs independently
of recovery snapshots. Turning recovery off or failing to read a journal does
not leave new live terminals without an identity. Discovery and recovery capture
only fill empty metadata on the originally observed tmux server, then reread its
actual values; concurrent captures cannot overwrite each other's UUIDs. Identity
assignment runs in batches of at most 16 guarded commands so large workspaces
stay below tmux's command-message limit. A failed batch leaves existing UUIDs
intact; the next discovery/capture fills only still-missing identities. Local
close actions wait for this metadata rather than creating an unbound confirmation.

`TmuxService` validates the expected identity before entering the recovery close
transaction, then tmux checks the captured server/object identity in the same
command queue as `kill-*`. The close and journal update remain serialized, so a
checkpoint cannot recreate an explicitly deleted item. This does not authorize
replay of other queued operations; outstanding recovery acceptance is tracked in
[Stage 4](v3.0.76/STAGE4_TODO.md).

Window-name editors similarly retain the window binding from when editing
began. Discovery can update the tab underneath an open editor without retargeting
its Save action. Mac local, Mac Viewer and iOS use the physical window ID;
capable Viewer commands carry the original identity, and tmux checks the server
and window UUID in the same queue as `rename-window`. A replaced pane inside the
same window does not invalidate a window rename. Rejection is shown to the user;
older Hosts retain the optional-identity path.

Saving an Agent tab title also asks the Host to rename the conversation in the
window's active pane. The Host supports the native rename controls for Codex,
Claude Code, Antigravity CLI, OpenCode, Pi and Traex on supported CLI versions.
If the cached pane cannot identify a conversation, it first refreshes tmux
metadata and restores process-verified identities. It then verifies the
conversation and checks for an idle, empty composer before sending input.
This Host path is shared by the main window, detached windows and Viewers.
If the session cannot be renamed, the tab title is saved and
current Viewers show the reason.

Session-name editors capture the original session action on Mac and iOS, including
the Viewer's binding before any queued task. The Host checks the actual tmux server
and session UUID in the same queue as `rename-session`, after checking name
availability. Replacing a child window or pane does not retire a session editor.
Private layout migration requires matching persistent identities when available;
recycled pane numbers alone cannot establish that a reconstructed session was
renamed. Identity-free snapshots retain the existing legacy rename detection.

Session descriptions, colors, emoji and manual state changes use the same
session binding. Description/emoji editors retain their original callbacks;
the iOS More sheet keeps them through dismissal and the subsequent editor.
Persistent metadata checks the server/session before listing window overrides,
clearing each override and writing the session option. The Host acknowledges
only after persistence succeeds, and cached rows update only if they still
belong to that session. Manual state remains transient and checks the current
session identity before changing its cached panes. Failures reach the client
instead of being reported as successful saves.

New-window requests retain the originating session binding from the Mac/iOS
button or Agent dialog through launch preparation and the tmux mutation. Pending
selection must still refer to that session when the reply/snapshot arrives.
iOS retains this binding until the created tab's delayed automatic Fit is consumed.
`new-session` and `new-window` return their physical server incarnation and pane
ID in the creation command itself; later naming and startup input are conditional
on that original server/pane. Discovery may assign persistent UUIDs afterward.
This also avoids assuming that the first window and pane indexes are zero.
New-session replies additionally carry the captured server incarnation and Host
state-root identity in optional `createdPaneScope`. Local selection checks the
created server; Mac/iOS Viewers wait for a matching live catalog before adopting
the pane number. iOS carries the resolved session binding into delayed Fit.
Older Hosts retain the previous numeric-ID behavior; a capable Host with missing
creation identity does not silently fall back to it.

Local CLI mutations resolve their target once and retain its workspace identity
through subsequent awaits. Layout application keeps the original session and
each created pane through metadata, options, splits, delayed input and focus;
it checks the session before and after each host-shell hook. It stops after a
target change without replaying remaining commands on reconstructed objects.
Already-running user hooks are ordinary shell processes, not cancellable
transactions. Bootstrap windows use their actual creation result and indexes.

Window reorder and shared-layout requests also carry the original session
binding. Reorder checks it while listing windows, applying each swap and rolling
back a partial failure; a replacement session is never the rollback destination.
UI continuations recheck identity before migrating selection/tab state. Shared
layout debounce resolves the final layout after SwiftUI settles while retaining
the originating session. The Host validates tmux identity and any newer cached
identity before accepting the canonical layout. Existing window-set validation
and optional-field compatibility remain in force.

The discovery callback synchronizes `MirrorWindowManager` before publishing its
snapshot. It cannot rely on a later UI observer or the periodic caller to do so:
a broadcast sent first would retain an old identity indefinitely during otherwise
quiet polling. This synchronization performs no additional tmux query and keeps
Viewer snapshot construction read-only.

### TmuxControlClient (`CtrlxServerFeature/Services/TmuxControlClient.swift`)

Actor managing a `tmux -C attach -f ignore-size` control connection for commands, event notifications, snapshots, and live pane output.

**Features:**
- Connects with `-f ignore-size`, so the invisible client cannot affect geometry but `%output` remains available
- Sends commands and receives responses via `%begin/%end` blocks (FIFO command queue)
- Decodes tmux's byte-level octal escaping in `%output` and sanitizes the result before delivery
- Invokes an optional response-boundary callback before parsing later notifications
- Parses event notifications: `%layout-change`, `%session-changed`, `%exit`
- Tracks per-pane cached dimensions for change detection
- Uses AsyncStream + single consumer for strict ordering of control mode messages

**Callbacks:**
- `onDimensionChange(paneId, width, height)` - pane resized (from `%layout-change`)
- `onPaneExited(paneId)` - pane closed
- `onSessionChanged(sessionId, name)` - session switched
- `onExit(reason)` - control mode connection closed
- `onOutput(paneId, data)` - decoded live bytes for enabled panes

### TmuxControlClientManager (`CtrlxServerFeature/Services/TmuxControlClientManager.swift`)

`@TerminalIOActor` managing `TmuxControlClient` instances per session. Output, dimensions and snapshot boundaries use this executor; pane-discovery callbacks project asynchronously to MainActor.

**Methods:**
- `getClient(for:)` - returns existing or creates new client for session
- `registerPaneDimensions()` / `unregisterPane()` - register/unregister pane for dimension tracking
- `sendCommand(_:sessionName:)` - send tmux command through the control client
- `setPaneOutputEnabled()` - enable/disable live output for a pane with subscribers
- `setOnDimensionChange()` - forward dimension changes to PaneStreamManager
- `setOnPanesChanged()` - callback when panes exit (for cleanup)
- `extractSessionName(from:)` - parses session from pane target

Multiple panes in the same session share one control connection. Snapshots and live output therefore have one observable order.

### PipePaneReader (`CtrlxServerFeature/Services/PipePaneReader.swift`)

`actor` managing a scan-only FIFO copy from tmux `pipe-pane` for a single pane. One reader lives for the pane's full lifetime and never feeds terminal content.

**Features:**
- Creates a private per-reader FIFO (`$TMPDIR/ctrlx-pipe-<id>-<reader-uuid>.fifo`); cleanup only removes that reader's own file
- Starts `pipe-pane -O "cat > fifo"` via control mode command
- Reads raw PTY bytes only to parse OSC 9/777/9;4/0/2/52 side effects
- AsyncStream + single consumer task for strict FIFO ordering
- Forwards notifications, titles, clipboard updates, and progress through `PipePaneReaderDelegate`; all ordinary terminal bytes are discarded

**Lifecycle:**
- `setDelegate(_:)` - attach the delegate that receives OSC side effects
- `startPipePane(controlClientManager:sessionName:)` - create FIFO, send pipe-pane command, and start scanning
- `stopPipePane()` - clean up FIFO, close file handle (called when the pane disappears)

### PaneStreamManager (`CtrlxServerFeature/Services/PaneStreamManager.swift`)

`@Observable @TerminalIOActor` owning one scan-only `PipePaneReader` per known pane and multiplexing control-mode terminal output to subscribers. Local AppKit subscribers use `subscribeLocal` / `activateLocalSubscription` and bounded delivery with local-only snapshot recovery. The shared stream never awaits their drawing.

**Per-pane lifecycle:**
- New pane discovered → `startReader` creates a `PipePaneReader`, attaches the manager as delegate, calls `startPipePane()` (scan-only mode)
- Pane disappears → `tearDownReader` calls `stopPipePane`, unregisters dimensions, drops the entry
- Pane refresh (every ten seconds) → check live tmux `pane_pipe` and reader health; restart a failed scanner without replacing terminal subscriptions or Viewer leases. This also recovers when macOS omits the FIFO EOF callback.

**Data Flow:**
```
tmux ──control mode──→ TmuxControlClient ──%output──→ PaneStreamManager ──→ subscribers

tmux ──pipe-pane──→ FIFO ──→ PipePaneReader ──OSC side effects──→ PaneStreamManager
```

**Subscribe flow (first subscriber on a pane):**
1. Register a private subscriber bootstrap gate and enable `%output`
2. Refresh dimensions and capture through the same control connection
3. At the visible capture's `%end`, discard pre-boundary overlap already present in the snapshot
4. Publish `snapshot + post-boundary bytes`, then switch the subscriber to live routing

**Unsubscribe flow (last subscriber leaves):**
- Disable `%output` for the pane. The scan-only FIFO stays attached so OSC side effects keep flowing.

**Methods:**
- `startMonitoring(panes:)` - create readers for all initial panes (called once on startup)
- `updateMonitoring(panes:)` - tear down readers for dead panes, start readers for new panes (called on periodic refresh and on `%session-changed`)
- `subscribe(paneId:target:onData:onDimensionChange:onTitleChange:onNotification:onClipboard:)` - subscribe with runtime callbacks
- `subscribeLocal(...)` / `activateLocalSubscription(_:)` - apply local bootstrap before activating bounded MainActor delivery
- `unsubscribe(_:)` - remove subscription (disables pane output if last)
- `currentContent(for:)` - capture current terminal content without subscribing (for multi-device initial state)
- `updateDimensions(paneId:width:height:)` - propagate authoritative dimension changes
- `refreshDimensions(paneId:)` - verify delayed UI/discovery geometry on the ordered control connection
- `reportTitleChange(paneId:title:fromSubscription:)` - forward a title detected by a subscriber's SwiftTerm to other subscribers
- `mouseModeSequences(for:)` - DEC private mode escape sequences for the pane's current mouse tracking mode
- `disconnectAll()` - shutdown cleanup

**Internal state:** A single `readers: [String: ReaderContext]` dictionary keyed by paneId. Each context holds the reader, target, sessionName, dimensions, subscriber UUIDs, and the latest known title.

### MirrorWindowManager (`CtrlxServerFeature/Managers/MirrorWindowManager.swift`)

`@Observable @MainActor` managing NSWindow lifecycle.

- Tracks sessions and windows by pane target
- Applies plugin-owned session state, lifecycle actions and attention updates
- Respects user-closed state (won't reopen until session ends)
- Periodic session validation cleans up stale sessions
- `updatePaneStates(from:)` syncs pane state from tmux, removing stale entries
- Agent status received before tmux metadata remains provisional. It is retained
  locally for reconciliation, but omitted from Viewer snapshots and session/window
  grouping until a nonempty tmux session name is known; an unknown pane must not
  create a blank session row.
- Persists the Claude `session.id` as `PaneState.claudeSessionID` (the OTEL join key, issue #597) and exposes `applyTelemetry` / `applyPermissionMode` to stamp the joined pane; cleared on session end
- `refreshGitBranches()` (run on the validation tick) detects each pane's git
  branch with a single cheap `git rev-parse --abbrev-ref HEAD`. The Git tab's
  changed-file badge (issue #573) is separate — read live from the per-session
  GitWorkbench store's `summary`, kept fresh by the store's own repository
  watcher — so it isn't computed here

### TerminalContainerView (`CtrlxServerFeature/Views/TerminalContainerView.swift`)

`NSViewRepresentable` bridging native SwiftTerm views to SwiftUI.

- Wraps SwiftTerm's `TerminalView`
- Uses **FlippedClipView** for top alignment
- Fixed dimensions in character cells
- CoreText font metrics for cell size
- Theme support (DefaultDark/Light, SolarizedDark/Light)

### Plugin ingress and event dispatch

- `CtrlxServerFeature/Plugins/IngressSocketServer.swift`: app-owned Unix-domain
  socket receiving length-prefixed JSON `IngressFrame` values.
- `CtrlxServerFeature/Plugins/PluginRegistry.swift`: manifests and enabled
  `PluginCore` actors. Built-in cores live in `ClaudeCodePluginCore/` and
  `CodexPluginCore/`; external cores use `Plugins/Sidecar/SidecarPluginCore.swift`.
- `CtrlxServerFeature/Plugins/PluginEventDispatcher.swift`: translates a core's
  `PluginEvent` into app state, notifications, auto-approval and app actions.
- `CtrlxServerFeature/Plugins/LivePluginHost.swift`: callback adapter for
  projects, input, process discovery and plugin logs.
- `CtrlxServerFeature/Plugins/AgentResponseSubmissionGuard.swift`: validates
  current request identity before delivering responses.
- `CtrlxServerFeature/Plugins/PluginResponseContext.swift`: retains the original
  physical pane, plugin, process incarnation, conversation and form request through response delivery.
  Native core calls inherit the context; sidecars retain it through their ordered
  response notifications. Each text/key batch revalidates it at launch, and tmux checks the
  actual server/pane identity in the same queue as the write. Live pane moves
  remain valid; reconstructed terminals and retracted requests do not.

Current-state plugin events retain the kernel socket peer and are checked against
`AgentEventContext` before state, notification and automatic-response sinks.
Synthetic exits carry Host-only origin evidence. Long-term product association
uses [AgentID](agent-identity.md), not these runtime checks.

Structured Viewer responses use the existing workspace-input capability to carry
an optional expected pane identity. Old Hosts retain their compatibility path.
iOS notification actions wait for the first usable pane snapshot as well as the
encrypted connection before submitting. Submission still acknowledges transport,
not native Agent consumption; persisted drafts are not cleared on that basis.

`AppCoordinator.setupPluginRuntime()` wires these services. Shared state uses
`AgentSession.pluginID` / `AgentState`; agent-specific payload parsing and
keystroke delivery stay inside the owning core. The legacy HTTP hook service is
removed. Do not send hooks to `/api/hooks` or introduce a second ingress path.
The OTLP HTTP receiver below is a separate telemetry channel.

See [sidecar authoring](plugins/sidecar-authoring.md) for manifest and wire casing,
supervision and distribution, plus [architecture](architecture.md) for the
end-to-end flow.

### OTLPReceiver (`CtrlxServerFeature/Telemetry/OTLPReceiver.swift`)

`actor` — a Mac-local OpenTelemetry receiver that **augments** the hook channel with quantitative, content-free data from a coding agent's OTEL export — Claude Code (issue #597) and Codex (issue #602). One-way push only; nothing is ever sent back into the agent. The receiver/decoder/accumulator are agent-blind; each log record is classified by its event-name namespace (`claude_code.` vs `codex.`) and parsed with that agent's vocabulary into the same `SessionTelemetry`.

- Loopback-only `NWListener` bound **explicitly to the IPv4 loopback address** (`requiredLocalEndpoint = 127.0.0.1:<port>` + `requiredInterfaceType = .loopback`, so no Local Network Privacy prompt and unreachable off-host). The explicit IPv4 bind matters: a port-only bind creates a dual-stack IPv6 wildcard socket that silently *coexists* with another process's IPv4-specific listener on the same port — the kernel then routes all IPv4 traffic (exporters dial `127.0.0.1`) to the other process and the meter starves with no error anywhere (observed live: a Docker OTLP collector holding `127.0.0.1:4318` swallowed every export). The IPv4-specific bind turns that into an `EADDRINUSE` the receiver reacts to. Accepts `POST /v1/metrics` and `POST /v1/logs` as OTLP/JSON; responds `200 {}`. No protobuf/gRPC dependency. The hand-rolled HTTP parser frames bodies by **both** `Content-Length` *and* `Transfer-Encoding: chunked` — Claude Code's real exporter (observed on 2.1.198) sends every export chunked with no `Content-Length` at all, so a length-only parser acks `200` while dropping every record (and then misreads the chunk bytes as the next request's headers).
- **Port** — the receiver probes candidates in order (`OTLPReceiver.portCandidates`): the preferred port (`preferredPort` = `defaultPort` `24318` in production, or an `--otlp-port <port>` launch override), then up to four fallbacks at +100 strides. `defaultPort` is deliberately **not** the OTLP-standard `4318` — that's the first port any local collector binds. The port that wins is published as `OTLPReceiver.advertisedPort`, the one value every advertisement reads (env injection, `PluginEnv.otlpReceiverEndpoint`, the E2E `GET /otlp-port` query on the `TestAccessibilityServer`); `nil` when every candidate was taken, in which case consumers skip OTEL config. E2E passes a per-instance preferred port (`MacOSDriver.defaultOTLPPort + instance`, base `14318`, spacing 1 — the +100 fallback stride can never land on a sibling's preferred port) and the orchestrator re-reads the actually-bound port after launch to repoint `${otlpEndpoint}`. The OTEL channel's counterpart to the per-instance accessibility port / ingress socket / tmux socket.
- Decoding lives in `OTLPModels.swift` (tolerant: int64 may arrive as a JSON string or number). Accumulation lives in `OTLPTelemetryAccumulator.swift` (pure value logic, unit-tested), keyed by the session join id (Claude `session.id` / Codex `conversation.id`):
  - **Claude** `claude_code.api_request` log events → summed tokens (by type), summed `cost_usd`, latest `duration_ms`/`model`, and a capped ring of the last ~20 turns.
  - **Claude** `claude_code.commit.count` / `pull_request.count` counters → milestone deltas between exports **and** the cumulative count carried onto the snapshot (issue #598, for the recap).
  - **Claude** `claude_code.active_time.total` counter → cumulative active seconds; `claude_code.lines_of_code.count` (`type=added/removed`) → per-type line counts; `claude_code.tool_result` log events → a per-event tool count (issue #598).
  - **Claude** `claude_code.permission_mode_changed` events → the pane's current permission mode + trigger.
  - **Codex** `codex.sse_event` (`event.kind = response.completed`) → tokens + `model`. OpenAI's `cached_token_count` is nested *inside* `input_token_count` (unlike Claude's disjoint buckets), so it's mapped to the cache-read field and excluded from the headline. **`input_token_count`/`cached_token_count` are cumulative** — `response.completed` fires once per model call (several per turn with tool use), each re-reporting the whole growing context — so the accumulator adds only the positive **delta** per session (output is per-call and summed as-is); summing raw per-event input would multiply-count the same context (~1.5× over on a 3-tool turn, confirmed live on Codex 0.140). Codex emits no cost.
  - **Codex** `codex.turn_ttft` → the turn's time-to-first-token `duration_ms` (`SessionTelemetry.recordTurnLatency`, which back-fills the just-completed token turn's sparkline point; the headline is authoritative, the back-fill best-effort). Tokens and latency arrive on *separate* events. Both `codex.sse_event` and `codex.turn_ttft` carry `conversation.id`; `codex.api_request` does **not** (it's the `/models` capability check, and turn calls run over websocket), so it can't be joined. Codex metrics also omit `conversation.id` (openai/codex#15905), so the `codex.turn.*` metrics can't be joined to a pane and are ignored.
- The permission-mode chip is seeded from the **hook channel** for both agents. For Claude it has a second source — OTEL `permission_mode_changed` (which only fires on a *change*) — so `UserPromptSubmit`/`PreToolUse`/`PostToolUse`/`Stop` also carry `permission_mode`, which the translator puts on the `PluginEvent` and `MirrorWindowManager.applyState` stamps onto the pane (a `nil` never clobbers a known mode). Codex reports a Claude-compatible `permission_mode` on the same events (`CodexTranslator` passes it through); it has no OTEL mode-change signal, so the hook channel is its sole source.
- Mac and iOS permission-mode chips show only the mode's icon, retaining its tint and the filled red warning for bypass. The mode name remains available to accessibility and Mac hover help. This shared presentation covers session lists, terminal status bars and session details for both Codex and Claude Code.
- **Injection differs by agent.** Claude reads `OTEL_*` env vars, injected via `TmuxService.baseEnvironmentVars` (`CLAUDE_CODE_ENABLE_TELEMETRY=1`, `OTEL_*`). Codex does *not* read `OTEL_*` — OTEL is configured only through its `config.toml` schema, and `otel` is denylisted from project-local config — so app-launched Codex panes instead get `-c otel.…` runtime overrides (`CodexOtelConfig.launchOverrides`, gated on the per-agent `export_telemetry` setting), which point `otel.exporter` at `http://127.0.0.1:<port>/v1/logs` (`protocol = "json"`), set `otel.metrics_exporter = "none"`, and leave `log_user_prompt = false`. The runtime-override layer is exempt from the `otel` denylist, and nothing is written to the user's global `~/.codex/config.toml` (so a launch can't corrupt the user's own config). No content gates are enabled for either agent, so no prompt/tool/body content leaves the process.
- `AppCoordinator` wires the receiver's callbacks: telemetry → `MirrorWindowManager.applyTelemetry` (joined to a pane by `claudeSessionID`, then a throttled ~1/sec viewer push); milestones → one notification each via the existing `handlePluginNotification` path; mode changes → `MirrorWindowManager.applyPermissionMode`. The accumulated state is evicted on session end. See `MirrorWindowManager` and `PaneState.telemetry` / `.permissionMode`.

**Manual Codex in New Terminal:** `TerminalAgentShellIntegration` adds a shell-local
function to newly created zsh panes only, using the same core-generated OTEL
arguments as UI launches. User aliases/functions and explicit OTEL overrides win;
no global dotfiles/config changes or input injection into existing panes. The
registry supplies the enabled core's current arguments, independently of Auto-run.
Settings take effect in new terminals. Unsupported shells and explicit custom
split commands retain their original startup behavior. See
[Codex manual-launch boundaries](plugins/codex.md#manual-launch-in-a-ctrlx-terminal).

### Retrospective telemetry consumers (issue #598)

Two **aggregate** consumers built on the same OTEL stream, surfacing data that outlives a live session.

- **End-of-session recap** — `SessionRecap` (`CtrlxNetworking`) is a snapshot of the session's accumulated telemetry (tokens, cost, commits, active time, tools, lines). `AppCoordinator` stamps it onto `PaneState.recap` when a turn finishes (`doneWorking`) — cleared when a new turn starts (`working`) or the session ends — and pushes a one-shot recap notification on `sessionEnd` (`finalizeEndedSession`, reusing `NotificationSpec` → `handlePluginNotification`). The recap card renders in iOS `SessionInfoView`; the Mac surfaces it via the desktop-notification push. Shared formatting (`recapDetailLine`) lives in `CtrlxCommon`.
- **iOS reply-after-stop summary persistence (issue #707)** — the agent's last-message summary shown in the iOS reply box (`StopResponseView`) rides the transient `AgentState.doneWorking(summary:)`, which viewing the session flips to `.idle` (`markHandled`), so navigating away and back used to lose it. `RoomStore.lastTurnSummaryByPane` caches it per pane with the **same lifecycle as `PaneState.recap`** (set on `doneWorking`, cleared on `working`/session-end) so it survives the handled-flip and re-entry; `SessionDetailService.replyForm` falls back to that cache, then to `recap.summary` for a fresh reconnect where the cache is empty. Telemetry-independent, so it works even when no recap was stamped. (The expanded summary also scrolls within a capped height so a long message isn't cropped.)
- **Cost/usage overview** — `UsageAggregationStore` (`CtrlxServerFeature/Telemetry/UsageAggregationStore.swift`) is an `actor` persisting per-`(project, day)` totals as JSON under `~/.ctrlx/state/usage-aggregates.json` (so they survive session end **and** app restart). It folds each telemetry snapshot into the bucket as a *delta* against a persisted per-session baseline — cumulative OTEL counters are attributed to the day they occur, with no double-counting across a restart. `overview(asOf:)` builds the wire `UsageOverview` (today totals, a top-N per-project ranking, a per-day trend). It rides the existing `SessionStateMessage` as an optional field (`usageOverview`, `decodeIfPresent`-friendly like `agentProjects`), is shown atop the iOS session list and Mac sidebar as a collapsed one-line "Today" cell (`UsageOverviewView` in `CtrlxCommon` — a disclosure chevron expands it in place to the Projects/Recent-days details, transient state, always starts collapsed), and powers the Mac menu-bar "today" total.

### Dashboard

`HostDashboardService` owns demand-driven resource and account caches. Local Mac
windows call `AppCoordinator.dashboardSnapshot()`; paired Viewers use encrypted
`ReadDashboard` commands only after `supportsDashboard == true`. These commands
use the bounded file-request queue so resource sampling does not block keyboard
input, and do not rebroadcast `SessionStateMessage`.

- `DashboardResourceSampler` shares a 5-second CPU/memory sample and a 60-second
  disk refresh. Disk I/O runs independently, with at most one refresh in flight;
  snapshots return the previous disk observation while it runs, so an unresponsive
  volume cannot hold CPU/memory, account responses or file-request slots. Failed
  refreshes are also throttled. CPU is a whole-machine 0–100% delta; the first
  sample after a long idle period establishes a new baseline. Disk identities deduplicate work paths
  on the same volume. Failures are reported per resource.
- Plugins may implement `AgentAccountReporting`. Codex uses read-only app-server
  account/rate-limit RPCs. Its stdin pipe suppresses SIGPIPE so a child closing
  input produces a catchable write error rather than terminating the Host.
  Child exit is observed asynchronously, with the same 20-second deadline covering
  RPCs and exit cleanup; no synchronous `waitUntilExit()` runs on the actor executor.
  Claude Code uses the standard claude.ai profile/usage
  endpoints only when its local credential is readable; API-key login and custom
  credential endpoints are unsupported. Credentials never enter the wire model,
  and existing statusline configuration is untouched. Queries are shared across
  Viewers, limited to once per minute per plugin, and never start a model turn.
  Each plugin has its own in-flight query, so a stalled source cannot stop other
  providers refreshing. A source still running after a minute is marked failed
  while retaining its previous quota and observation time; it keeps one in-flight
  call rather than accumulating retries. Stopping or removing a source cancels
  its task and discards late results. Codex timeouts explicitly identify the failure.
- `DashboardStore` is shared by the Dashboard and quota monitor in each client,
  and retains a small local snapshot cache. Mac monitors every 30 seconds while
  running; iOS monitors only while foregrounded and immediately restarts its read
  when a paired Host becomes connected and advertises Dashboard support. A restarted
  monitor waits for an older in-flight refresh to drain, then resolves the latest
  endpoints instead of dropping its first read or retaining old connection state.
  At monitor startup, an empty account list, waiting accounts or available quota samples at least a minute
  old are re-read every 5 seconds for at most one minute; ready, failed or unsupported
  results return to the 30-second cadence. These reads reuse the Host cache.
  An open Dashboard refreshes
  resources every 5 seconds. Host account queries remain limited to once per minute. `DashboardOverview` deduplicates Host state UUIDs and verified
  provider/account/workspace/pool identities, preserving source observation times.
  Shared quotas are never summed. Today’s observed usage uses each Host’s date;
  legacy usage without reliable date context remains visible in Host details.
- `DashboardView` is shared by the reusable Mac window and iOS Sessions status
  sheet. Selecting a Host only changes the Dashboard; opening a session is an
  explicit navigation action.
- The Mac titlebar quota strip groups configurations without a verified account
  identity into one entry per plugin. Its popover lists each Host configuration
  and observation separately; it never merges their quota pools. This includes
  Antigravity usage reports, which do not supply a stable account identity.
  Verified accounts retain their individual entries and existing identity-based
  deduplication. Unsupported quota sources remain Dashboard-only.
- iOS Sessions has separate toolbar buttons for Dashboard and Needs Attention.
  The Dashboard button shows the current Host connection status and low quota.
  The bell counts pending panes with the same rule as the app badge, including
  manually waiting terminals. With one confirmed target on a connected Host,
  the bell opens that pane directly. Otherwise it opens a sheet with waiting
  items above completed items. Window indexes distinguish duplicate tab names
  within a session. Split panes are numbered from one in window order. Both
  routes use the existing notification target resolution. Browsing the sheet
  leaves read state untouched.

- The Mac status menu puts waiting panes first (including their Host), followed by
  per-account quota summaries and a Dashboard action. Other sessions remain under
  All Sessions. A summary names the limiting quota window and keeps Host sources;
  stale observations are labelled and never light the low-quota indicator.
- `DashboardQuotaAlertTracker` shares the same account grouping on Mac and iOS.
  It alerts when a window crosses to 10% remaining, once per observed quota cycle;
  first observations, new accounts and already-low reset cycles are silent.
  Unverified identities and failed, offline, expired, older-than-five-minute or conflicting readings cannot
  trigger alerts. Sample ages are normalized from the Host clock; quota reset deadlines retain
  the provider’s absolute timestamp, matching the Dashboard.
  One local notification combines windows crossing together for an account.
  The Dashboard's Low quota alerts switch is local to each client; notifications
  respect existing OS authorization, and taps open the Dashboard. No new Relay
  push or iOS background sampling is introduced.

See [Dashboard design and validation](dashboard-design.md) for scope, data-source
conditions, merge rules, and current acceptance evidence.

### ConnectedViewerManager (`CtrlxServerFeature/Services/ConnectedViewerManager.swift`)

`@Observable @MainActor` managing connections to all paired Viewer devices.

**Features:**
- Wraps multiple `ConnectedViewer` instances (one per paired Viewer)
- Broadcasts shared state, while terminal payloads are routed to pane subscribers
- Combined state for UI display (`combinedState`)
- Auto-reconnect on system wake

**Broadcasting Methods:**
- `sendAgentSessionStatusToAll()` - forward plugin session state
- `sendTerminalStream(_:to:)` - forward terminal data to an explicit Viewer-ID set
- `pushSessionStateToAll()` - sync session state

**Callbacks (set by AppCoordinator):**
- `onCommand` - handle commands from a paired Mac or iOS Viewer
- `onSessionStateRequest` - provide current session state
- `onPartnerKeyReceived` - persist E2EE partner keys

### ConnectedViewer (`CtrlxServerFeature/Services/ConnectedViewer.swift`)

`@Observable @MainActor` Host-side connection facade for a paired Mac or iOS Viewer.
Configured production sockets use `HostTerminalConnection` for background receive,
send, E2EE/ACK scheduling, ping/pong and ordered terminal commands. The facade
retains handshake/version validation, reconnect initiation and UI commands.
`HostTerminalConnections` admits per-Viewer terminal sends on `TerminalIOActor`.
See [runtime boundaries](streaming-architecture.md#4-remote-streaming-mac--server).

**States:** `disconnected` → `connecting` → `connected` | `reconnecting(attempt)` | `error`

- Manages WebSocket lifecycle with relay server
- E2EE encryption per device
- Auto-reconnects with exponential backoff
- Routes encrypted agent state, commands/responses, terminal streams and session snapshots

Host and Viewer sockets use `RelayHandshakeRecovery` independently of ping/pong.
An unconfirmed registration or peer handshake refreshes registration and resends
Hello after 5 and 10 seconds. At 15 seconds, an unconfirmed registration or a
peer observed online without a compatible Hello retires only that socket and
uses the existing reconnection backoff. Stored pairing keys alone do not imply
that the peer is online. When there is no peer presence, bounded registration
refreshes stop and a later connection notification starts a new handshake.
Repeated registration replies do not extend a pending deadline. A blocked retry
send cannot block that deadline. Recovery completes only after both registration
confirmation and a compatible Hello. On Viewers, Host departure stops
peer-handshake recovery but does not abandon an unconfirmed registration. Socket
cleanup clears peer readiness before reconnecting; cleanup and terminal
access/version errors cancel recovery. Socket identity and generation checks
reject callbacks from retired connections.

Remote Access → Paired Viewers → the device menu → Reconnect replaces just the
selected Viewer's connection. Remote Hosts on Mac exposes the equivalent Host
menu action. On iOS, long-press a row in Settings → Hosts & Connection → Paired
Hosts to reconnect it. Pairing records and Agent/tmux tasks are retained.
Pull-to-refresh on the iOS Room list requests fresh state from online Hosts,
refreshes presence or resumes backoff for offline connections, and connects
paired Hosts missing from the connection manager. Each Host refresh runs
independently so a stalled recovery does not delay another Host. Automatic recovery continues
to respect version/access restrictions, and online Hosts keep their sockets.

### PairingManager (`CtrlxServerFeature/Services/PairingManager.swift`)

`@Observable @MainActor` managing device pairing.

**States:** `idle` → `generatingCode` → `waitingForPairing(code, expiresAt)` | `error`

- Generates 6-char alphanumeric codes (excludes I and O)
- Registers with external server (includes E2EE public key)
- Polls for pairing completion
- Supports multiple paired devices
- `onDevicePaired` callback triggers connection to newly paired device
- Partner public keys received via WebSocket after pairing

Review invitations use a separate authenticated Relay endpoint and a 256-bit
random, single-use token with a 30-day redemption deadline. The normal five-minute
code flow stays independent. `PairingManager` persists only pending metadata and
resumes status checks after restart, checking the Relay credential scope, Host
device ID and key ID again before adding a Viewer. Revocation cancels in-flight
checks; a late status cannot recreate the removed pairing. The invitation token
is shown only at creation. Both Viewer pairing pages accept a pasted token.
The Relay's account ledger serializes redemption and keeps only a token hash.
Completed pairings retain the normal explicit-unpair lifecycle.

### TerminalStreamService (`CtrlxServerFeature/Services/TerminalStreamService.swift`)

`@TerminalIOActor` streaming terminal data to subscribed Viewer devices through the background connection registry.

**Batching:** 16ms fixed cadence, 8KB max batch size

**Multi-Device Support:**
- Idempotent Viewer-ID ownership set per pane
- `startStreaming()` reuses an existing stream and stages a private bootstrap for the requester
- A joining Viewer's snapshot boundary is itself queued with terminal data, so unprocessed pre-boundary bytes cannot re-enter its private buffer
- Bootstrap success waits for initial state and all pre-barrier bytes to enter the encrypted send chain
- `stopStreaming()` removes one owner; the stream stops when no owners remain
- `stopStreaming(force: true)` bypasses ownership for system-level cleanup
- `stopAllStreams()` / `stopStreamsForClosedPanes()` always use `force: true`

**Message Types:** `initialState`, `dataChunk`, `dimensionChange`, `streamEnd`

### TmuxCommandExecutor (`CtrlxServerFeature/Services/TmuxCommandExecutor.swift`)

Actor executing commands from paired Mac/iOS Viewers.

- Receives terminal `CommandMessage` from `HostTerminalConnection`; other commands retain the coordinator/facade path
- Dispatches to `TmuxService` (sendKeys, sendInterrupt, etc.)
- Returns `CommandResponseMessage` (success/failure); background Fit commits tmux geometry and runtime resync boundaries before success, then schedules UI refresh separately

### Plugin installation and settings

Mac **Agent Setup** installs the Codex / Claude Code CLI itself. This is separate
from installing the CtrlX integration inside either agent. `AgentCLIInstallations`
checks once after Host startup without blocking workspace restoration. A single
setup window is offered only when the main workbench becomes active and a CLI is
missing; closing it defers this launch, and its startup reminder toggle persists.
Settings → Agents → Agent Setup always provides a manual entry point.

Detection honors configured commands, the login-shell PATH, and known native
locations, and runs a bounded `--version` probe. Working npm/Homebrew installs
count as installed. Broken commands and invalid custom paths are shown as errors,
not invitations to overwrite an installation. Installation requires clicking
**Install Selected**, runs sequentially in one app-owned job, and uses the
[official Codex standalone installer](https://learn.chatgpt.com/docs/codex/cli)
or [Claude Code native installer](https://code.claude.com/docs/en/setup).
Codex runs with `CODEX_NON_INTERACTIVE=1`; CtrlX neither installs npm nor invokes
package-manager removal. Installers download their own native architecture and
manage their own package verification and updates.

Recognized Homebrew and official native installations also offer **Update** and
**Repair Launch**. These are explicit actions, never startup side effects. Homebrew
updates its existing cask (including Claude Code's `claude-code` versus
`claude-code@latest`) with automatic cleanup disabled and forces a fresh Homebrew
API metadata check. Native Codex reuses the official installer with its original
installation directory and `CODEX_HOME`; native Claude Code uses `claude update`,
preserving its configured release channel. Startup and manual checks compare each managed installation against its matching
release source (Homebrew cask metadata for Homebrew installs, the effective
`autoUpdatesChannel` on `downloads.claude.ai` for native Claude Code—checking
local macOS managed preferences `com.anthropic.claudecode` and
`/Library/Application Support/ClaudeCode/managed-settings.json` /
`managed-settings.d/*.json` ahead of personal `CLAUDE_CONFIG_DIR` or
`~/.claude/settings.json`, without fetching remote server-managed settings—and
the default official release metadata for native Codex, native Antigravity, and
unmanaged installs). The check is also repeated
on the existing 24-hour plugin-update maintenance loop instead of adding a second
timer. A newer version produces a workbench banner. On each agent's Settings page,
**Status** contains peer **CtrlX Plugin** and **CLI** groups; CLI installed/latest
versions, update checks and Agent Setup sit beside the plugin installation controls.
Plugin, CLI, and CtrlX app version banners use the
same reusable reminder implementation, but keep independent dismissal state and
persistence. Dismissal is keyed by target and offered version; the app channel
also includes the build number. Settings → Agents controls how long a dismissed
notice stays hidden (1 hour, 6 hours, 1 day, 3 days or 7 days; default 1 day).
Expiry restores the banner without another update check, while a newer version
or build is surfaced immediately. Dismissing a banner does not install or run
anything. Opening Settings → General does not perform a network check; the app
update channel is checked at startup, on the existing 24-hour maintenance loop,
or when the user presses **Check Again**. The Host authenticates the installer
script with the bundled Sparkle Ed25519 public key before parsing or executing
it; an absent or invalid `mac.sh.sig` is rejected.
Custom wrappers, npm layouts, and direct immutable version paths remain usable
but must be updated using their original installer. Updating or repairing preserves
working commands, so shell aliases/functions survive. If a previously broken
default command becomes runnable only through a known fallback outside PATH,
the successful operation also applies the normal guarded path repair and refreshes
plugin settings immediately; no additional **Check Again** is needed.

Installation and updates verify the resulting official Developer ID signatures
before clearing download quarantine, then probe the CLI version. Repair Launch
performs the same signature/quarantine checks without downloading an update and
is available even when the version probe fails. Codex validates its main binary,
code-mode host, and bundled ripgrep against OpenAI's team and executable IDs;
Claude Code validates its binary against Anthropic's team and ID. All signatures
must pass before any attribute is removed. Only those verified files and Codex's
known package directories are touched, never arbitrary package contents or other
versions. A changed launcher, escaped helper symlink, incomplete package, or
failed signature stops the operation. This does not disable Gatekeeper globally,
change signing, or automate Keychain, privacy, or administrator permission prompts.

`AgentCLIProcess` streams bounded logs from private temporary files, supplies no
interactive stdin, and stops its owned process group on cancellation or timeout.
Closing the setup window continues the job; quitting CtrlX cancels all active
jobs. Logs are kept in memory for this launch and can be copied. Cancellation is
not rollback: the remaining installation is rechecked. Batch **Install Selected**
runs missing agents sequentially, while per-agent CLI **Update** and **Repair
Launch** operations run in parallel across agents. For managed Homebrew or
native installations, **Update** can be triggered directly from the CLI update
banner (unmanaged installs link to **Review in Settings…** instead), while
**Repair Launch** is triggered from **Agent Setup**. `AgentMaintenanceCoordinator`
serializes CLI changes against plugin maintenance for the same agent and
serializes Homebrew updates sharing the same prefix, while independent agents
proceed concurrently. Each successful install verifies the
native launcher and writes its absolute path to the plugin settings, preserving
other fields and refusing to replace a command changed during installation.
Existing launchers found only in known fallback locations outside the cached GUI
PATH are adopted in the same way. Commands already resolved through PATH remain
unchanged, preserving shell aliases and functions when launching sessions. New
sessions and plugin checks work without restarting CtrlX. **Open**
starts a normal local agent session for first-run sign-in. CLI installation does
not silently install its CtrlX plugin, log into accounts, or modify remote Hosts.

`PluginCore.install(configRoot:)`, `uninstall` and `installStatus` are the
shared contract in `CtrlxPluginProtocol/PluginCore.swift`. Built-in cores own
their CLI-driven plugin installation implementations: `ClaudeCodeCLIInstaller.swift` and
`CodexCLIInstaller.swift` in their respective core modules. Config roots are
scoped by the plugin, not hard-coded into shared settings UI.

The built-in cores also expose the local-only `AgentPluginMaintenance`
capability. It reads the **Agent-side** manifest shipped in this app
(`plugin/codex/ctrlx/.codex-plugin/plugin.json` or
`plugin/ctrlx/.claude-plugin/plugin.json`), not the sidecar manifest version.
After startup, `AgentPluginInstallations` checks enabled local agents and their
configured roots asynchronously (deduplicated by canonical physical config
directory). Known older installed versions produce a dismissible banner that
supports clicking **Update** directly in the background (with **Settings…** and
post-update retry/dismissal states) when a bundled version is available and the
agent is usable, or **Review in Settings…** otherwise. Independent plugins and distinct config roots of native-installer agents update
in parallel while `AgentMaintenanceCoordinator` serializes updates targeting the
same canonical config directory and coordinates with same-agent CLI updates.
Because Antigravity shares a single-threaded sidecar, its config roots serialize
plugin updates and status checks per plugin rather than sharing overlapping RPC
timeouts. The check runs once per launch; unknown versions
and query failures are not classified as up to date. No remote Host or Agent
process is changed by checking.

Shared skill changes must bump both Agent-side plugin manifest versions so
existing installations can discover the update. Rebuilding the app includes the
new resources for both agents, but same-version edits alone do not trigger an
update notice or replace the agents' installed caches.

Settings shows each configuration folder's installed and bundled versions,
Check, Install/Reinstall, and Uninstall. Operations are serialized per folder
across settings views. Reinstall validates the marketplace source first and
verifies the installed version afterward. Codex marketplace queries check the
exit status before decoding stdout, preserving the CLI's exit code and stderr.
Successful queries with invalid JSON or an unsupported schema report the failing
command and expected format; replacement does not proceed without source verification.
Codex 0.162.1 `plugin add` refreshes
even a same-version cache; an `already installed` response is not treated as a
reinstall. Claude Code refreshes the verified local marketplace and installs or
updates only missing or older user-scoped `ctrlx@ctrlx` and `ctrlx-hooks@ctrlx`
components. It upgrades legacy skills first and preserves an unchanged or newer
Hook plugin. Both component versions are read back before success; a partial
migration can be retried without removing the successfully updated component.
Other plugins, authentication and running Agent sessions are not removed or
restarted. After a successful Codex install/reinstall, settings explains that
new CtrlX-managed launches bypass trust checks for all enabled hooks and that
existing sessions can resolve `hook approval required` through `/hooks` without
exiting. Uninstall and other agents retain the reminder to restart the
corresponding Agent sessions, not the CtrlX app. The notice tracks the last
successful operation and clears when another operation starts, so a failed
reinstall cannot leave stale success guidance. See [Codex launch behavior](plugins/codex.md#hook-trust-on-launch).
Older CLIs that reject these commands fail
visibly rather than falling back to editing agent configuration files.

`PluginRegistry` owns enabled cores; `PluginRegistryStore.swift` persists
registry entries, and `CtrlxPaths` defines the state layout. Per-agent settings
are decoded by `ClaudeCodeSettings`, `CodexSettings`, or the sidecar's settings
contract. The old `PluginService` / `CodexPluginInstaller` are not live services.
**Agents → Behaviour → Enable Yolo Mode by default** is a Host-local preference
for each plugin, off unless enabled. It initializes CtrlX's existing per-pane
Yolo flag when an Agent is first detected, including manual launches, restored
processes and launches from remote Viewers. Changing the default does not alter
running Agents; their manual overrides survive hook updates, native
conversation switches and Host restarts while the exact process instance is
still alive. Recovery is keyed by workspace pane, plugin, PID and process birth. Exiting or replacing the Agent clears its flag; the next
Agent takes its own type's current default. The setting does not change native
CLI permission flags. Plugin-declared auto-approvable permissions and agy's
verified native `PreToolUse` decisions use it. AGY's inconclusive native `auto`
review can additionally use an allow-once fallback after corroborating the
pending native record's cause, call identity, command and decision history.
Explicit native policies and unknown evidence remain manual. Approval delivery
rechecks YOLO at the input boundary; a refused delivery retains its form and
notification. Native permission discovery follows the tool's lifetime, including
late menus and completion with a lost hook. See `plugins/antigravity/README.md`.
The Codex bridge uses the
native `PermissionRequest` decision response with kernel identity and current
Yolo revalidation. Version 1.1.1 waits for a slow decision on the original
connection within the shared retry deadline. Lost native request
associations restore a Terminal-only notice. See `plugins/codex.md` for retry,
manual fallthrough and completion correlation. Native explicit Ask/Deny rules
still apply. Questions and plan approvals retain their existing response flow. Mac/iOS
Viewers display the actual Host flag through the existing pane state protocol.
Settings saves and plugin enable/disable operations share a per-plugin FIFO in
the registry, covering file writes, live Core applies and Viewer publication.
Startup and bundle installers build the environment inside that queue, after any
preceding save has committed or rolled back. CLI installation adopts its command
path by reading the latest committed settings inside the same queue and checking
the expected previous command; Provider edits and unknown fields are preserved.
A rejected apply restores the previous file (or removes
a rejected first save) and returns its error to the form without publishing the
candidate. App-side readers keep the last committed settings while apply is
pending. A file-write failure never reaches the Core; other plugins can still
save while one plugin is waiting for native configuration synchronization.

External bundle installation/update lives in
`CtrlxServerFeature/Distribution/`. Installing a CtrlX sidecar bundle and
installing its event bridge into an agent are distinct operations. See
[sidecar authoring](plugins/sidecar-authoring.md) and the plugin's own README.

### Start an agent window in an existing session (Mac and iOS)

Mac session tab strips (local and Viewer) also expose **+ → New Agent…**.
**⌘T** creates a plain shell below the focused terminal pane in the same tab.
The new bottom pane initially occupies one sixth of the available height, leaving
the original pane five sixths (rounded to terminal rows, excluding the divider).
It inherits the source pane's current directory and takes keyboard focus. The
shortcut targets the active workbench scene, including detached windows and the
focused side of a workbench split. It is available while a terminal is selected;
Mac Viewers also require the Host's `supportsPaneSplitSizing` capability.
**+** or **⌘⇧T** opens the compact tab picker with **New Agent…** selected. The
shortcut follows the active workbench's Room, including remote and detached
workspaces, and is configurable under Settings → Keyboard Shortcuts. Use the arrow
keys to change its selection, Return to open it, or Escape to dismiss.
The picker also retains New Terminal, resource tabs and the local Open Git action.
iOS exposes **New Agent…** and **New Terminal** (formerly "New Window") directly
in the terminal action row and in the title's window-switcher menu. Both use
`CtrlxCommon.NewAgentTabPanel`. Mac presents a single-column popover with a
fixed list height that shows two complete Agent cards. Additional Agent types
and expanded directory browsers scroll within that list. iOS presents an
adaptive-width sheet without a nested navigation container. The iOS path
inherits its selected pane's cwd, not a stale Host focus.
Each enabled Host agent has its own card, editable directory and Start button;
there is no agent picker or separate hard-coded list. Codex is placed first
when available. The directory starts from the last focused terminal in this
Host/session (falling back to the selected window's active pane, then `~/`).
**Choose Directory…** reuses the directory browser below. Merely opening the
panel does no directory I/O. Cards capture their Host/session when opened;
editing a path never expands it using the Viewer's home.

Creation forms (New Agent, Start in Directory/worktree, workflow Agent creation
and new Orbiters) put the Host's configured default Provider first and select it
initially. It appears once under its own name, without a second `Default: …`
entry. The other Providers retain their order, and explicit selections remain
unchanged. If no valid default is advertised, Codex and Claude Code retain their
official-login preference and a separate **Current CLI configuration** choice.
Selected defaults are sent using their actual Provider ID, including when metadata
arrives after the form opens. This does not change the Host's saved settings.
Fork keeps its separate current-CLI choice and source/target Provider semantics.

Starting a card creates a **window/tab in the existing tmux session**, not a
new session or split pane. `TmuxWindowCreation` shares Host-side
`SessionLaunchPreparation` and the same tmux startup-command helper as session
creation, retaining telemetry arguments, plugin environment and the opted-in
editor override. Disabled Auto-run/unavailable agents/invalid directories fail
before creation; errors are shown rather than silently falling back to a shell.
Pending creation disables all cards. A delayed state push does not repeat the
launch or switch away from a different session the user navigated to.

The additive `CreateTmuxWindow.pluginID` is sent only after the Host advertises
`SessionStateMessage.supportsAgentWindowLaunch == true`, rechecked on Start.
Older Hosts get an upgrade message, not an agent request they would ignore.
Old requests without `pluginID` keep ordinary Terminal behavior. Both Host and
the Viewer (Mac/iOS) need this update; the opaque Relay needs no changes.
iOS follows the returned pane as state arrives, without a fixed sleep or retrying
creation. Manually changing windows or leaving the screen cancels that pending
selection. Ordinary Terminal requests still omit `pluginID`, and the Host creates
them through `TmuxService`, including its manual Codex shell integration and
Claude telemetry environment. No agent command/config is constructed by iOS.

### Exit and Resume an Agent (Mac/iOS)

Mac terminal-tab context menus and the iOS **More** (ellipsis) menu offer **Exit and
Resume** for Codex and Claude Code. One action interrupts the current Agent and
reopens its exact native conversation in the same tmux pane. Multiple Agent panes
require a source choice. The tab, pane UUID and directory are retained; no new
conversation, Fork or continuation prompt is created.

The Host reuses each plugin's existing Resume descriptor and command, preserving
its configuration root, Provider identity and supported startup options. Native
history, executable and configuration are checked before exit. Unverified IDs or
unsupported startup options fail before signalling. Arbitrary shell environment
from the active process and unsent drafts are not captured. Codex resumes with
`--no-daemon`.

Before Exit and Resume, the Host reads the verified process's live model and
reasoning effort through the existing model controls. Codex and Claude Code
encode that selection into their Resume options, so a session-only `/model`
change survives the restart. If the CLI cannot expose its live selection,
supported startup options remain the fallback. Codex Provider defaults fill only
missing model/effort options; they do not overwrite the recorded selection.
The process and conversation are revalidated before exit. This shared Host path
also serves Mac/iOS Viewer requests and automatic authentication recovery.

For plain Exit and Resume with native Codex and its default or built-in Provider,
the Host checks `account/read` in the project's directory and the recorded Codex
home before stopping the source process. An interactive login shell prepares the
exported environment from the target tmux session in a temporary PTY. The account
check and the resumed CLI use that environment with the same scoped overrides.
The Host retries a workspace-routing failure once within the account lookup
deadline. If the check fails, the source process keeps running. Local-model
launches and CLI profiles that app-server cannot load use the ordinary Resume
preparation.

When the Host verifies a different active Codex conversation in the same
process, it refreshes the tab's conversation identity and asks the user to
reopen the menu. An unavailable or ambiguous native writer has a separate
verification error. Both outcomes stop the request before exit.

Before Resume, a fresh interactive login shell rereads the Host user's startup
files. Zsh uses its normal startup sequence (including `.zshrc` and `ZDOTDIR`);
Bash honors the first readable `.bash_profile`, `.bash_login` or `.profile`,
including that profile's decision to source `.bashrc` and any later overrides.
Resume adds no extra startup-file reads; Bash reads `.bashrc` only if its startup
configuration sources it. Updated exports and PATH therefore reach the resumed
Agent without restarting CtrlX. Explicit Provider settings,
configuration roots and an enabled VISUAL override are applied after shell
configuration. No user dotfiles are modified.

Mac Host and Viewer tab menus and the iOS **More** menu also offer **Log Out and
Log In** for Codex and Claude Code. This uses the same verified Exit and Resume
flow. The action is red and asks for confirmation before stopping the Agent or
signing out; Cancel leaves it running. After the old process exits, run
`codex logout` or `claude auth logout`, then reopen the exact
conversation in that pane. The user completes the CLI's login flow manually;
CtrlX does not run a login command or provide credentials. Logout and Resume use
the same executable and scoped configuration environment. Logout failure prints
an error and returns to the shell without resuming. This signs out the CLI's
shared account for that configuration, not a private per-tab account. Explicit
custom API Providers are rejected before exit with a "Do not log out" message;
their keys belong in Provider settings and the running Agent is kept.

The Host rechecks the conversation inside the pane's input queue and sends
SIGTERM once to the verified process incarnation. An already-dead initial pane
is rejected before changing its exit setting, preserving both local values and
inheritance. After signalling, the Host allows up to ten seconds
for that process and its tools to exit. A live shell must be the only process
on the original tty in two consecutive matching samples, 100 ms apart. This
allows a launch wrapper to switch to the login shell and run startup commands.
An empty dead pane can be reused directly. tmux 3.8 clears `pane_pid` on
death; this is accepted only with `pane_dead=1`, the same workspace identity
and tty, the original Agent runtime gone, and no tty occupants. Live panes
still require a valid, unchanged root PID. The final tmux guard matches the
current PID representation and dead flag before respawn.

Manual restarts take an input claim when queued. Automatic recovery keeps
its original claim. Edits arriving before SIGTERM invalidate that claim and
can still reach the original Agent. Once SIGTERM succeeds, the Host rejects
edits for that pane and cancels pending Resume attempts. This also protects
against the tty buffering text for a shell while the Agent is still exiting.
On interruption the Host keeps this protection until the signalled process
exits or the original deadline expires. Rejected input is never replayed.
The Host checks Viewer input before it enters the serial command queue.
The Mac terminal does the same for keys, quick phrases and pastes before
batching. Each write retains the batch's Host receipt time, so even a delayed
Return cannot cross a completed exit. CLI text, its optional Return and
single keys retain the request time through target lookup. Viewer drops
and image pastes retain the frame receipt time through pane lookup and
file staging without blocking the keyboard queue. A rejected edit leaves the stream
connected. Passive scroll and focus reports do not revoke Resume and can be
dropped during a restart to keep the input queue moving.

If tmux explicitly rejects the process check before installing the payload,
the Host repeats these checks within the same deadline. A different workspace,
pane process or tty, human input, or an uncertain launch result stops retries.
Provider payloads stay on tmux stdin and the scoped launch option. The Host
checks that the original pane-local `remain-on-exit` value (including inheritance)
was restored. Failure cleanup restores the setting on the original live
wrapper or if no signal was sent. If the signalled Agent itself was the pane
root, the temporary retention stays on after failure so even a late exit
leaves the pane available for manual recovery. Failed CLI startup returns
to a shell.

An explicit restart suppresses automatic pane closing for the signalled process's
SessionEnd, including an end delivered after a timeout or failed Resume startup.
Session cleanup still runs. Suppression is consumed by that end or discarded when
the pane closes. An empty kernel lookup for a cached PID preserves the session's
last verified runtime; a confirmed successor replaces it, so its ordinary exit
keeps the user's close-on-exit setting.

Viewer actions require `supportsAgentRestart` from their own Host. Requests keep
a UUID across transport retries; completed retries cannot terminate the successor
process, and independent concurrent requests for one pane are rejected. The
optional `AgentSession.processRuntimeID` snapshot field binds each new request to
the displayed process incarnation. A delayed request for a previous process is
rejected even when its successor resumed the same conversation. Slow
restart work stays outside the keyboard receive loop. The operation does not
change Viewer selection or send workflow tasks/approval responses.
The logout action additionally requires `supportsAgentLogout`; an older Host
must not silently treat it as a plain restart. Legacy requests omit
`logoutBeforeResume` and continue to restart without logging out. Retrying the
same UUID with a different logout choice is rejected.

Regression entry points: `AgentRestartTests`, `AgentRestartAvailabilityTests`,
`AgentRestartServiceTests`, `AgentRestartShellTests`, `TmuxAgentRestartTests`,
`AgentRestartTransitionTests`, `AgentRestartTerminalTests`, `AgentWorkflowInputGateTests`,
`WorkspaceStreamLifetimeTests/inputDuringAgentExit`, and
`python3 scripts/verify-workspace-agent-resume.py --exit-and-resume --output <new-directory>`.
The native CLI probe uses synthetic local replies, private configuration roots
and a private tmux socket. Codex 0.167.0 and Claude Code 2.1.319 passed idle,
interrupted and pending-approval cases with the same history and pane, no approval
execution and no new model request on Resume. This is local evidence for these
versions, not an automatic-resume compatibility claim for other CLI versions.
`CTRLX_RESTART_TMUX=/absolute/path/to/tmux` selects an isolated tmux binary for
`TmuxAgentRestartTests`, `AgentRestartTransitionTests` and
`AgentRoleResumeNativeTests`, allowing the same lifecycle and input guards to
be checked against both retained and cleared dead-pane PIDs.

### Fork a native Agent conversation (Mac/iOS)

On Mac, **⌘F** performs **Fork in Place** without a form. It uses the focused
eligible Agent pane (then the active pane). The source tab and connection are
resolved when the shortcut is invoked, including after switching tabs or Hosts.
It keeps the source directory and Provider and preserves the verified executable,
configuration root and supported startup options. It uses the current model and
reasoning effort when the Host can read them and the native CLI can apply them
at startup. The new tab is named
`<source-tab>-yyyyMMdd-HHmmss-SSS` in the Mac's local time. The existing workbench
split displays the source on the left and the new Fork on the right at 1:1, with
keyboard focus in the Fork. This also applies in a detached native window: the
Fork joins that window without replacing the source selected on the left.
Mac Viewers require `supportsAgentForkInheritance`;
older Hosts keep the explicit Fork menu available. Unsupported source startup
options fail before creation rather than silently switching configuration.

On Mac, **Fork** in the workbench toolbar or terminal context menu opens the
shared form. On iOS, use **Fork** in the terminal's **More** list. The form starts
in the source pane's directory. Expand **Choose Other Directory** to browse or
enter an existing Host directory using `/…` or `~/…`, then confirm it with
**Use This Directory**. **In New Worktree** selects the source repository's
worktree mode and clears the alternate directory. Confirming a directory clears
the worktree choice. Enter a branch name to preview the new worktree under the
repository's primary checkout. The branch name also names the new window.
Window names for existing directories may contain spaces or Unicode.
For a supported same-type target (Codex, Claude Code or Antigravity), **Use Context
Fork** sits to the right of **Target Agent**: a native checkbox on Mac and switch
on iOS. It starts off each time the panel opens. Enabling it creates a fresh
conversation through the existing context delivery flow and exposes the context
preview, pinned items and continuation instruction. Turning it off restores native
Fork. Changing the source or target resets it to off. Older Hosts do not advertise
`supportsSameAgentContextFork`; Viewers hide the control and reject such requests.
Multiple Agent panes require a source choice, defaulting to native focus or the active pane.
Detection without a native conversation UUID is not enough to enable Fork.
Unavailable Fork actions show whether the Host is offline/outdated, the native
conversation ID is unverified, or the working directory is missing.

The Host stores verified native conversation identities in
`<stateRoot>/agent-session-identities.json`, binding each UUID to its pane,
session, stable window, plugin, and kernel process identity (PID + start time).
After an app restart, process reconciliation restores only that UUID when exactly
one outermost matching Agent process is still alive. Outermost processes are
selected across all enabled plugins before attributing a pane to a plugin.
Nested helpers such as a Codex TUI's `codex app-server` or its `agy --help` /
`agy usage` probes do not count as independent sessions; their startup or exit
does not invalidate the main process identity. If a process exits between the
process snapshot and kernel identity reads, workflow inspection uses its existing
bounded retry instead of immediately pausing the run permanently. No unverified
process receives input, and a persistent failure still requires operator recovery.
A reused PID/pane,
mismatched window or Agent, and multiple independent matching processes fail
closed. A cached helper PID cannot substitute for the main process. Restoration
does not replay old working, approval, telemetry, or notification state; recovered
identities are rechecked during reconciliation and Fork preparation. Legacy correlation files
without process identity are not trusted for restoration. When a Codex pane has
no valid cached identity (notably a newly forked, idle TUI), the Host inspects only
its unique main process's writable rollout file via native file-descriptor APIs.
The bounded first `session_meta` record must identify a CLI conversation and match
the filename UUID. Only current CLI identity discovery excludes validated
`source.subagent` rollouts, because busy Codex processes can keep both their main
and child writers open. Known native variants and their required fields must
validate; optional fields may be absent. Incomplete, unknown or mismatched
metadata still blocks an ambiguous lookup; multiple main CLI writers remain
unverified. Hook Trust's idle check retains the stricter process-wide unique-writer
requirement, so a completed main turn cannot hide an active child writer.
The same writer and process start identity must still be live after reading.
Parent IDs in `codex fork` arguments, read-only history files and
ambiguous writers are never used. Successful recovery uses the same cache, so
subsequent reconciliations need no further file-descriptor inspection. A native
event arriving during recovery always takes precedence. Writes are serialized per pane and
do not block live status/notification delivery.

Antigravity automation supports stable `agy` 1.5.x and 1.6.x. Managed 1.6
launches, Resume and Fork explicitly use `--no-server` and invocation-only
`agentViewOnStart: false`, preserving a single-conversation UI and standalone
process ownership regardless of native startup settings. These 1.6 options are
removed when restoring onto 1.5.x. Server, Agent View and remote-agent invocations
do not grant standalone recovery authority. Resume verifies the current executable
version before stopping the old process; unsupported versions report the detected
version and leave that process intact. See the Antigravity plugin's README for
native compatibility validation.
For Resume and both Fork variants, source authority requires `--no-server` and an
explicit `agentViewOnStart: false` in the final native settings override. Its
conversation lock proves ownership, not the source UI mode. Unproven sources
and old saved descriptors without this evidence are refused before exit or Fork
side effects. Only a 1.5 version bound to the running process can use legacy
startup options. The Host first compares the mapped vnode with disk identity
around its version query. After an executable replacement, the fallback verifies
the original startup log still held open for writing by the same PID/incarnation
in its effective Gemini root, with matching vnode, creation time and owner-only
POSIX/ACL write permissions. A unique startup header and exactly one complete
version record are required. Any matching but incomplete, duplicate or mixed-startup
log vetoes fallback, even alongside a valid 1.5 log; clearly unrelated logs are
ignored. Conflicting versions, unverified sources and disk downgrades cannot grant
legacy authority. Target CLI compatibility is checked separately. AGY subcommands are checked
after `--` without changing the default delimiter handling of other plugins.

Workspace checkpoints cache only successfully verified resume descriptors for
the same source and process incarnation. A failed native-history lookup remains
visible in the saved pane and is retried on later checkpoints, because the
history file may be written after the Agent's initial lifecycle notification.

Mac and iOS share `AgentForkPanel`, including worktree review, dirty-file
acknowledgement, target-directory browsing and retrying the same request UUID.
The directory browser starts from the selected Agent's directory. The iPhone
sends the captured source to its specific
Host, which resolves `~`, constructs the Agent command and performs any Git
operations. Creation is serialized with New Terminal and New Agent. The returned
pane is selected when state arrives if the user is still on the original window.

`AgentForkService` rechecks the captured pane/window/session/Agent UUID/cwd and
workspace incarnation through preparation, checkout and cached retries. Sources
without the optional workspace identity still decode; the Host captures its
current identity before asynchronous work. A requested target directory is
resolved and validated on the Host before the Agent command or tmux window is
created. Actual creation guards both source pane and parent session in the tmux
command queue. Mac/iOS retain the original
Viewer binding and reject replaced sessions before adopting the returned pane
or issuing delayed Fit. It launches in a new window of the same tmux session using
`codex fork <UUID> -C <cwd>` or `claude --resume <UUID> --fork-session`, preserving
the source's config root and existing telemetry shell integration. Configuration
overrides are applied to the Agent invocation after login startup files, scoped
to that invocation and never passed to the parent shell through tmux `-e`; the
default Claude root explicitly unsets `CLAUDE_CONFIG_DIR`. After the Agent exits,
ordinary launches retain the shell's normal configuration root.
Codex custom Provider definitions (ID, name, endpoint, environment-key name and
Responses/auth flags) are additionally synchronized to native `config.toml` through
Codex's configuration API, so a later bare `codex resume` can resolve the saved ID.
Credentials and launch model/default selections remain invocation-scoped. A manual
resume must provide the environment key and use the original configuration root.
Fork explicitly starts the same Host login shell used to validate its command,
independently of Codex telemetry or the tmux session's custom shell defaults.
POSIX-style login shells (including zsh and bash) are supported; unsupported
shells fail before creating the new pane rather than restoring from a wrong root.
Ordinary Terminal windows keep their existing tmux startup behavior.
Fork is an explicit action, independent of Auto-run. It does not send `/fork`,
use the last session, send a continuation prompt, or copy source telemetry/approval
state.
Menu-based Fork defaults to the verified source Provider. With that Provider,
menu-based and Quick Fork share the same source model, reasoning effort and
model-shortcut inheritance. Verified live selections override recorded startup
options when supported by the native CLI. If the Host cannot read a live
selection, the inherited launch uses the recorded startup options. OpenCode
1.18's interactive CLI accepts a model at startup and resolves the variant
natively. Hosts that omit source settings still support legacy menu Fork.
Selecting a different Provider uses its launch settings and shortcut defaults.
The explicit **Current CLI configuration** choice follows the source
configuration root and the native CLI's launch settings. Claude custom Providers
pass their model and optional effort explicitly; otherwise the Host reads the
fresh-launch model selector through a bounded, metadata-only `initialize`/`get_settings`
exchange in the destination directory and sets `ANTHROPIC_MODEL`. An explicit
`--model` supplied by a shell alias or function retains higher priority. The probe uses the
same Host login shell, loads its startup files before applying Provider overrides,
and retains selectors such as `opusplan` rather than freezing `applied.model`.
Claude's merged `settings.env` takes precedence over the shell model variable,
then `settings.model`. With no model configured, the Host uses the CLI's resolved
`applied.model`; `ANTHROPIC_MODEL=default` would send a literal model name, not
select the native default. A missing resolved model fails before launch. This
prevents native resume from preferring the source transcript's model over current settings.
The probe disables hooks and MCP, sends no prompt and saves no conversation;
unsupported or failed responses stop Fork before creating a terminal. Unspecified
effort follows the native CLI settings. Workspace recovery still resumes the
original conversation and saved tab configuration.
All UI-facing Fork callbacks retain explicit `@MainActor` function types,
including the shared Mac/iOS panel and Host refresh/launch callbacks. Network
callers and suspended I/O must hop back before accessing pane/UI state.

Custom Providers for Codex, Claude Code and Traex accept a default model plus
additional model IDs (one per line in Mac Settings → Agents → Providers).
The existing `model` field remains the launch default; the optional `models` list
is additive and deduplicated, so older single-model profiles remain readable.
Models share the Provider's endpoint, Keychain credential, reasoning default and,
for Claude, optional context-window declaration. Model IDs must be nonempty,
contain no whitespace/control characters, and stay under 200 UTF-8 bytes; the
combined list is limited to 100 models.

Codex/Traex generate one catalog containing every configured model for native
`/model` and status-bar discovery. Traex credentials use `agent-provider.traex.*`,
separate from Codex, and its unnamed/default choice keeps native configuration
instead of adding an OpenAI login choice. Traex's inline model switching remains
unsupported; use its native `/model` picker. New Agent and Fork use the Provider's
default model. Recovery regenerates the Provider's model choices from current
settings without persisting credentials or copying another Agent's home.

Claude uses native [`modelPicker`](https://code.claude.com/docs/en/settings-reference#modelpicker)
via process-local `--settings`, including the same lineup in the metadata-only
SDK handshake. Only the generated model-picker-only shape is accepted for
model discovery and stripped from recovery snapshots; unrelated inline settings
remain unsupported. Recovery reconstructs that lineup from the saved Provider ID
and retains captured effort options. These overrides never edit the user's
native CLI configuration. Existing processes pick up new launch settings when
reopened; saving a Provider does not restart live Agents.

Worktrees start from the source workspace's HEAD, with branch `<name>` at
the primary repository's `.worktrees/<name>` and the same window name. An existing
branch or directory is rejected with a prompt to choose another name; the panel
keeps the draft, and editing the name creates a new request UUID rather than
replaying a failed request. Names are single safe Git branch/path components;
no prefix or automatic suffix is added. Linked source worktrees and source
subdirectories are supported. A local `info/exclude` rule is added when needed,
then Git's effective ignore status is verified before checkout. If `.gitignore`
negation overrides the rule, Fork fails with an actionable message rather than
editing tracked ignore rules or creating a worktree that `git add .` can stage.
Dirty/untracked files require acknowledgement and are never copied; ignored
files are not copied either. Tab close never removes a worktree. Partial checkout
or Agent-launch errors report retained paths/panes rather than deleting them.

Viewer commands require `supportsAgentFork == true`. Arbitrary target directories
also require `supportsAgentForkDirectory == true`; without it the Viewer keeps
the source directory because an older Host would ignore the new request field.
The Viewer checks the directory capability again immediately before sending
Fork, so a Host reconnect or downgrade while the panel is open cannot bypass it.
Preparation is read-only; the Host creates Git/tmux state. Both Fork preparation
and creation use the existing bounded background request queue, so CLI model
probes and filesystem work do not block the same Viewer's keyboard receive loop.
A request UUID
deduplicates concurrent/repeated delivery (including partial failures; last 128
completed requests per Host process). The Host and Viewer (Mac/iOS) need the
feature; the opaque Relay needs no update.

### Cross-Agent context handoff and incremental continuation

The shared Mac/iOS **Fork** panel offers Codex, Claude Code and Antigravity in
**Target Agent**. New-conversation handoffs preserve the source tab and deliver
verified, attributed history followed by the continuation instruction. Existing
same-Agent native Fork and Quick Fork remain unchanged.

An Antigravity native Fork can copy the original steps into its database while
starting a new public transcript at the next step. For Context Fork and handoff,
the Host follows verified native parent references (up to 16 ancestors) within
the same Gemini root. Each ancestor contributes only the public log entries it
owns through the inclusive fork point. The Host checks the conversation and
trajectory IDs, copied native steps and public log coverage. Committed native
errors may be absent from the log. Missing or ambiguous ancestry, changed
history or an active ancestor blocks the handoff with an explanation before
creating a target. Wait for the original conversation to settle or restore its
local history, then reopen Fork.

The joined history keeps the original item and conversation IDs. Normal
explicit-turn filtering, full-log recovery, deduplication and context selection
apply across the whole branch. A line cursor still refers to the current
conversation's transcript. A Fork with no new turns can receive incremental
continuation from its verified inherited history; missing or changed native
frontiers still block delivery. Tool-result states are checked against native
steps, including recovered and cross-Fork results; a failed tool cannot become
successful because its public output contains a zero exit code. Live Chat and
native Fork use their existing paths.

A newly launched Claude target can report SessionStart before creating its first
transcript. Only a confirmed missing-history result may be treated as empty for
that first handoff; native pane/process/conversation identity is still verified
before and after the read. Existing-conversation continuation remains strict.
Unreadable, ambiguous, malformed or escaping history never becomes empty.

For a source carrying a verified accepted handoff, **Conversation** additionally
lists previous conversations from that chain (up to 16 distinct ancestors).
Selecting one continues its existing tab and native conversation. It does not
create a tab/worktree, change its directory, switch its model/Provider, or close
the source. Only unseen source items are sent; explicit pins may resend known
items. The source preview describes the exported history; final delta selection
and budget are checked against the selected live target before delivery.
Older Hosts omit the return-target list and retain their original Fork UI.

Return targets must still have their original persistent pane and verified
native conversation, be idle, and have no conflicting message, question or
Workflow. The original exported frontier must remain on the active native
branch. Its native identity, content and execution state are saved before portable
history is merged; losing an ancestor cannot move that boundary backwards.
Both frontier and overlapping-item checks require the execution state to match,
so a completed tool result rewound to an incomplete call blocks continuation.
Older snapshots without a saved
frontier must prove one owned by the target itself; inherited-only history
requires a fresh handoff. Closed tabs, changed conversations, rewinds and compactions that make
this frontier unverifiable are refused; they never silently become a fresh
conversation. Use a new-conversation handoff for those cases. Accepted native
receipts and stable source item keys track delivered history across returns;
renaming a display item ID during chain merging preserves its native identity.
The full exported snapshot remains available to authenticated cold reads even
when only a delta was delivered. Old records without a delivered-item ledger
can only exclude history proven by the verified native baseline and live export.

Native JSONL size alone does not disable handoff: the Host scans in 128 KiB
chunks, discards oversized rows under the existing per-record rules, and budgets
the decoded retained history separately from images, thinking and other ignored
payloads. Exports above 256 MiB show an informational preview warning and use the
same context selection and authenticated snapshot reads as smaller exports.
Retained text/metadata and structural records have independent safety bounds
(256 MiB of counted UTF-8 data and 262,144 retained records per working set),
checked during scanning and at completion, including AGY full-log recovery.
If these decoded-state bounds are exhausted, compact the source conversation;
raising the outgoing prompt budget does not bypass the memory guard. File
ownership, conversation/branch identity, idle checks, full-file SHA-256, trailing
record completeness and pre/post-read stability checks remain mandatory.
Remote Mac/iOS preparation and execution use a 180-second command deadline so
large-history scans are not cut off by the ordinary short command timeout.

`AgentHandoffBudget` caps the complete message at the lower of 64,000 UTF-8 bytes,
the plugin input limit, and the target's available context allowance. It reserves
at least 16,000 tokens or one quarter of the window for instructions/tools/work,
bounded to half of a small window. Remaining room is conservatively budgeted at
one UTF-8 byte per token, including headers, pins, the continuation instruction
and receipt reservation. Oversized fixed content is refused, never shortened.

Codex model discovery retains the native effective context window; verified
rollout `last_token_usage` supplies current occupancy. Every unsampled native
`response_item` is conservatively charged by its UTF-8 record size, including
MCP/custom tool calls and results omitted from portable history. Without a valid
usage sample, active native records supply an explicitly estimated occupancy.
Rollback and compaction rebuild that estimate while retaining the known window;
a model change invalidates the window too. Claude exports
only the latest active-branch request usage, including input-cache reads and
creation, and honors the actual process's `CLAUDE_CODE_MAX_CONTEXT_TOKENS`.
Content added after a native usage sample is conservatively charged by UTF-8
bytes and marked estimated; synthetic API errors cannot reset occupancy to zero.
Session-wide billing telemetry is never treated as occupancy. Missing windows
use an explicitly estimated 128,000-token fallback; other missing occupancy uses
the verified exported text size. AGY currently uses this conservative fallback
where its native format does not expose window/occupancy metadata.

The Host recomputes the payload and persists its actual budget before submitting.
It revalidates history, model and budget inside `AgentInputWriter`'s human-input
queue, then rechecks native readiness before writing. A changed target or exhausted
window remains unsent and retryable. Ambiguous post-write delivery remains
uncertain and is never automatically replayed. Durable records retain the budget,
known item keys and receipt digest; source snapshots and credentials stay private
to the Host.

### Start a session in an arbitrary directory

Mac (local and Viewer) and iOS expose **New Session → Start in Directory…**.
The shared form starts at `~/` **on the target Host**. Click a folder to enter
it, use Home/Up to navigate, or type/paste an absolute path or `~/…` to complete
the final component. Existing directory paths list their children. Hidden
folders are optional (typing a dot-prefixed component also reveals matches).
Click **Start in This Directory** to launch the selected agent; browsing and
pressing Return in the path field never create sessions. Project history is
only a shortcut list, not an allowlist; a directory need not already appear
there. No directories are
created automatically. Do not add shell quotes around paths with spaces.

Enable **Create a new branch and worktree** to start a fresh Agent session in
a new checkout. The form shares Fork's name validation, branch/path/HEAD preview
and dirty-file acknowledgement. The name is used for the new session, its first
window, the branch and the primary repository's `.worktrees/<name>` directory.
The source may be a subdirectory or linked worktree; checkout starts at that
source's HEAD and retains its relative working directory. Uncommitted, untracked
and ignored files are not copied. Existing branches/directories are rejected;
HEAD changes require a refreshed preview. Agent availability is checked before
checkout, then its launch command is resolved again in the new directory. Closing
the session leaves the worktree in place; partial failures report retained paths.

`PrepareSessionWorktree` performs read-only Host inspection; the optional
`CreateTmuxSession.worktree` carries the reviewed HEAD, name and acknowledgement.
Both commands require `supportsSessionWorktrees`, including a transport-level
gate so an older Host cannot silently ignore the worktree option. Preview and
checkout run outside the keyboard receive loop. Changing the Host/path or
refreshing invalidates the preview and acknowledgement. This starts a new
conversation and works with any launchable plugin; no existing Agent conversation
or native Fork support is required. Mac local, Mac Viewer and iOS share this flow;
remote use requires updated Host and Viewer apps, with no Relay change.

On iOS, New Session uses a large system sheet for both project history and directory
browsing, rather than starting at half height. Project search is present only in
project-history mode; directory mode keeps its own path field without the unrelated
search toolbar. Back returns to the project list with the search text preserved.
Cancel and the system swipe-to-dismiss remain available; directory lookup and
Agent launch behavior are unchanged.

The Mac local, Mac Viewer and iOS directory browsers offer **New Folder** beside Home/Up. It is
enabled only for an exact, successfully listed directory on a Host advertising
`supportsDirectoryCreation`; older Hosts show an update hint and receive no
creation command. The name prompt displays the chosen parent. Creation is an
acknowledged `CreateRoomDirectory` filesystem operation on the Host actor,
not terminal input: it accepts one literal child name, creates no intermediate
parents, and fails for existing files/directories/symlinks or insufficient
permissions. Success enters the new directory without launching a session.
Path navigation and Agent launch are disabled while creation is pending;
late replies cannot redirect a different Host/path or a reopened form. Both
the Viewer and Host Mac need the update for remote use; the encrypted Relay remains unchanged.

`AgentLaunchDefaults` makes Codex the initial choice on iOS, Mac local and Mac
Viewer, and in Mac Agents settings. An explicit selection is preserved; when
Codex is unavailable on that Host, the picker falls back to its first available
agent (or has no selection if empty). Existing project identities are unchanged.
New `CreateTmuxSession` requests and `project.start` also default to Codex;
`ctrlx start-project --agent <plugin-id>` overrides it. Legacy wire payloads
without an agent identity retain their historical Claude decoding behavior.

`SessionLaunchRequest` and `DirectorySessionForm` are shared in `CtrlxCommon`.
Remote choices use presentations cached **per Host**, so connecting to Home
cannot overwrite Office's available-agent list. `SessionLaunchPreparation` is
the common Host-side path for local/remote creation: `RoomDirectoryClient`
expands `~`, validates directory access on an actor, and calls the selected
plugin's existing `commandForLaunch` before any tmux mutation. Command, arguments
and environment are preserved, including Codex's runtime OTEL overrides when
Export Telemetry is enabled and the receiver is available. This directory-launch
flow does not change global Codex config; manual commands are handled separately
by the shell-local integration described above.

Explicit directory requests set `CreateTmuxSession.requireAgentLaunch = true`.
Unavailable plugins or disabled Auto-run produce an error instead of a
successful bare-shell session. Existing Projects retain optional auto-run;
New Terminal remains a shell in the Host's home. Missing wire flags decode as
`false` for older viewers. Update both the launching client and the Host for
the new flow/strict validation; the opaque Relay requires no update.

iOS New Terminal uses `session` as its default session name. On upgrade, a
one-time settings migration replaces the old saved default `claude` with
`session`, preserving other saved names and leaving existing tmux sessions
untouched. After migration, all explicit name changes are preserved, including
`claude`. This naming fix requires only an iOS update.

Directory browsing uses `ListSessionDirectories` / the optional
`CommandResponseMessage.directoryListing` over the existing encrypted command
channel, not a shell command or a recursive filesystem scan. Both local and
remote requests use `RoomDirectoryClient.list` on the Host's filesystem
actor; only direct child directories and directory symlinks are returned, no
file content. Replies are capped at 200 entries / 128 KiB of encoded entries;
truncated results ask the user to refine the path. Permission and missing-path
errors stay visible, with Refresh to retry and manual entry still available.

The Host enumerates direct POSIX directory entries, not Foundation URL-property
prefetch. Known directory entries (including mount points) need no child metadata
request: an unresponsive NFS mount inside Home cannot block the whole list just
to determine its type. Hidden-name filtering and partial-path matching run before
any fallback lookup; only symlinks and unknown entry types require `fstatat` to
preserve directory-only results. Opening a mount or following a directory link
still requires the underlying filesystem to respond; this is not a general I/O
timeout. The selected directory is validated as before, user-visible alias paths
are preserved, and cancellation/error/response-size limits remain unchanged.
An optional read-only real-Home probe can be run with
`CTRLX_VERIFY_HOME_DIRECTORY=1 ./scripts/unit-tests.sh -- --filter SessionDirectoryBrowsingTests`.
On the affected Mac, the real resolver returned 14 Home directory entries in
13.5 ms without restarting OrbStack. Directory/launch/capability regressions and
the Mac Release app build passed; the popover was not tested in an installed app.

`SessionStateMessage.supportsDirectoryBrowsing` is an optional per-Host
capability, forwarded by `withPairId` and cleared on disconnect/downgrade.
Older Hosts receive no new lookup command and retain manual entry. iOS and Mac
Viewer bind each source to the selected Host connection. The SwiftUI browser
uses `.task(id:)`, 250 ms input debounce, cancellation checks and unique request
ownership, so a late reply (including A → B → A) cannot overwrite current
results. No navigation container is added. Update Host and viewer apps for
browsing; no Relay deployment, SwiftTerm change, or agent-launch change is needed.

Regression coverage: `SessionLaunchRequestTests`, `SessionLaunchAgentTests`,
`DirectorySessionCommandTests`, `SessionLaunchPreparationTests`,
`RoomDirectoryResolverTests`, `SessionDirectoryBrowsingTests`,
`RoomDirectoryListingTests`, `RoomDirectoryBrowseStateTests`,
`SessionDirectoryCapabilityTests`, `RoomWorktreeStateTests`,
`SessionWorktreePreparationTests`, `AgentForkWorktreeTests`,
`TerminalPasteTransportTests`, and the existing Codex OTEL/launch tests.

### Agent project discovery and command resolution

`ClaudeCodePluginCore/ClaudeCodeScanner.swift` scans Claude's config/project
roots, including additional configured roots. `CodexPluginCore/CodexScanner.swift`
reads bounded date-partitioned rollout headers under the selected Codex home and
groups existing project directories by cwd. Both emit `AgentProject` tagged by
`pluginID`; their owning core controls scheduling and refresh.

Cores push projects through `PluginHost.setProjects`; `AppCoordinator` merges
per-plugin lists. Sidecar project discovery uses the same contract. There is no
Host-owned pair of legacy `ClaudeProjectScanner` / `CodexProjectScanner` services.

New Session labels this list **Recent Directories** on Mac and iOS and explains
that entries come from agent history on the selected Host. Rows keep their path
and agent badge and show the recorded last-used time when available. Identity
remains `(pluginID, path)`: the same directory used by two agents has two launch
choices. Choosing a row starts a new session there; it does not resume an old
conversation. Discovery, sorting and per-plugin auto-run settings are unchanged.

Launch commands come from the owning core's `commandForLaunch` and per-plugin
settings, with Host login-shell path validation. Ordinary shell launch, explicit
Agent launch and Fork have different preconditions; see the launch/Fork sections
above. Do not restore `AppSettings.commandPath(for: CodingAgent)` or infer an
agent from a window's display name.

### TerminalLauncher (`CtrlxServerFeature/Services/TerminalLauncher.swift`)

`@MainActor` utility for launching tmux sessions in external terminals.

- Supports Terminal.app, iTerm2, Warp, Kitty, Alacritty, custom
- Attaches to existing tmux sessions
- Used from iOS "open in terminal" commands

### DockIconService (`CtrlxServerFeature/Managers/DockIconManager.swift`)

`@DependencyClient` wrapping a main-actor `LiveDockIconManager`, managing
dock icon visibility and the dock tile badge.

- App runs as accessory (no dock icon) when no windows visible
- Switches to regular mode when windows open
- Ignores menu bar and popover windows
- Owns the badge (`setBadgeCount`): `NSDockTile.badgeLabel`'s setter dedups
  unchanged values in-process while the Dock discards tile state on
  `.accessory` transitions, so the manager clears the label before every set
  and re-applies it on policy updates (issue #217)

`MenuBarStatusLabel` observes local/remote attention and Dashboard quotas inside
the always-mounted menu-bar label. It updates the Dock badge on initial mount
and count changes, including when no Sessions window is open. The app Scene
passes store references without reading their live collections, so these updates
do not invalidate the entire scene tree. Attention totals still use the shared
aggregation rules and remain scoped by Host.

**Mac completion/read handling:** `VisiblePaneAttentionModifier` is attached to
each rendered terminal tile in `WindowPaneLayoutView` and
`RemoteWindowPaneLayoutView`, including both split sides and fallback layouts.
It observes that pane's agent state (not the global pending count), checks on
mount and app activation, and only acknowledges while mounted and the app is
active. Hidden file/browser tabs do not acknowledge terminal tasks. Remote
readers also require a connected host/relay and scope pane IDs by host.
`VisiblePaneAttention` rechecks the live store and only clears `doneWorking` to
`idle`; permission/question/plan forms and manual Set State overrides remain
untouched. A real local clear pushes the existing session snapshot/badge update;
a remote clear updates `RoomStore` and sends the existing `MarkHandled`
command to its host. Dock totals and task markers continue to derive from these
same stores. Regression coverage: `VisiblePaneAttentionTests`.

**iOS completion/read handling:** `WindowLayoutView` uses one guarded entry point
for navigation, pane changes, agent-state updates, foregrounding, reconnecting and
returning from resource tabs. A callback synchronously checks that the page is
visible, the terminal tab is displayed and the scene is active before acknowledging
a completion. Files/Browser/Simulator tabs, the session list and inactive scenes keep
the completion unread. `SessionDetailService` accepts only `doneWorking`, retaining
permission/question/plan forms and its original pane-identity validation. Once a
read is accepted, its synchronization can finish after the view disappears.
Read state remains shared: a valid read on the Host or another Viewer still
propagates to iOS.

Queued `MarkHandled` and Yolo toggles retain the pane identity observed by the
caller. Capable Viewers reject a retired binding before transport, and the Host
checks the supplied identity before clearing attention or enabling auto-approval.
iOS detail services retain their original binding through teardown; an old service
cannot clear a replacement pane's local attention state. Live moves of the same
physical pane remain valid, and older peers keep the optional-identity path.

### SleepPreventionService (`CtrlxServerFeature/Managers/SleepPreventionManager.swift`)

`@DependencyClient` wrapping an IOKit system idle sleep assertion. The
**Keep this Mac awake** switch under **Settings → General → Behavior** is
enabled by default and applies while CtrlX is running, even without Agent
sessions. An earlier choice to turn off sleep prevention is preserved.
Changes apply immediately and CtrlX releases the assertion on quit. The
display may turn off, and macOS still handles lid closure, manual sleep and
low battery. [Apple IOKit documentation](https://developer.apple.com/documentation/iokit/kiopmassertiontypepreventuseridlesystemsleep)

### LoginItemService (`CtrlxServerFeature/Services/LoginItemService.swift`)

`@DependencyClient` wrapping launch-at-login management.

- Uses `SMAppService.mainApp` for registration
- Appears in System Settings > General > Login Items

### GitWorkbenchProviderClient (`CtrlxServerFeature/Services/GitWorkbenchProviderClient.swift`)

`@Dependency` factory that vends a `GitWorkbenchProvider` for the Git tab (the
[GitWorkbench](https://github.com/gpambrozio/GitWorkbench) component embedded to
the right of the file explorer).

- `provider(repositoryURL:)` returns a provider rooted at a repo directory (the
  same folder the file explorer uses for the session)
- `liveValue` → `CLIGitProvider` (system `git` CLI, from `GitWorkbenchGitKit`)
- `mock` / `previewValue` / `testValue` → `MockGitProvider` (stable fixtures,
  zero latency); the E2E entry point installs `.mock` under `--e2e-test`
- `MainView` retains one `GitWorkbenchStore` per session (`gitWorkbenchStores`),
  rebuilt when the working directory changes, so the git UI state survives
  tab/session switches like `FileBrowserState`

**Changes-tab file actions** (`GitBrowserView`): right-clicking a changed file
shows the *same* native context menu as the file explorer, and double-clicking
opens it in its default app.

- The store's `WorkbenchConfiguration.repositoryURL` is set to the working-tree
  root so GitWorkbench's `onChangesRightClick` / `onChangesDoubleClick` hooks
  hand back **absolute** file URLs.
- The right-click menu is built by the shared `fileContextMenuItems(…)`
  (extracted from `FileContextMenu`, also used by the file tree / search list /
  tab strips) and shown via `presentStableContextMenu(items:with:for:)`, which
  goes through AppKit's `NSMenu.popUpContextMenu(_:with:for:)`. GitWorkbench
  reports the click from `rightMouseDown`; the AppKit contextual-menu path keeps
  the menu open across the press/release and exposes it to accessibility,
  whereas a bare `NSMenu.popUp` would be dismissed by the trailing mouse-up.
- `MainView.gitPane` supplies the "Open in New Tab" / "Show in File Explorer"
  handlers (the reveal logic is the shared `revealInFileExplorer`) so the menu
  reaches full parity with the file explorer.

### CtrlXAppUpdateService (`CtrlxServerFeature/Distribution/CtrlXAppUpdateService.swift`)

`@Observable @MainActor` Host-owned desktop app update status and installer,
exposed to the Mac app, Viewer, and iOS clients.

- Checks at Host startup, on the existing 24-hour maintenance loop, and when the
  user presses **Check Again**; automatic checks are disabled under
  `--e2e-test`, and opening Settings does not start a network request.
- The App menu reports checking, preparing, installing, up-to-date, and failure
  states instead of silently reverting. A user-initiated check always presents
  its result, and starting an update first confirms that CtrlX will quit and
  relaunch automatically.
- Fetches the fixed HTTPS `mac.sh` installer and its detached `mac.sh.sig`, then
  verifies the script with the bundled Sparkle Ed25519 public key
  (`SUPublicEDKey`) before parsing it.
- Re-fetches and re-verifies the installer immediately before launching it.
  Sparkle supplies the signing key and release signing tools; there is no
  in-process Sparkle updater.
- Installation preflight checks for Host modal windows, attached sheets, and
  non-default main RunLoop modes (such as an open `NSMenu` tracking session in
  `NSEventTrackingRunLoopMode` or `NSModalPanelRunLoopMode`), including another
  check after installer verification. A blocking dialog or active menu is
  reported to local and remote clients with its title (or parent window title
  when available), before starting the installer. Close it on the Host and use
  **Check Again** to restore installation availability.
- Gives the detached installer a private, shell-local `TMPDIR` and follows the DMG file's
  actual growth against the HTTPS `Content-Length` so the foreground update
  window and About settings show determinate download progress. If either
  size cannot be determined, they fall back to an indeterminate indicator.
  That variable is not exported: installer child processes, including the
  relaunched App, use the normal system temporary directory. A separate launcher
  waits for the signed installer and removes its empty outer directory even
  after the old App exits. The installer's own EXIT cleanup and exit status
  remain intact; nonempty directories are preserved, including on cancellation.
- Before identity migration, CEF or SwiftUI startup, the Mac entry point repairs
  inherited `TMPDIR` values containing a `ctrlx-app-update-<UUID>` component using
  `confstr(_CS_DARWIN_USER_TEMP_DIR)`. Intentional temporary directories, including
  E2E overrides, are preserved. New tmux panes inherit the repaired App setting;
  already running shells and Agents retain their original process environments.
  An absent or empty `TMPDIR` is also initialized to the system location so new
  panes override a reused tmux server's stale temporary environment.
- Viewers with the separate `supportsCtrlXAppUpdateCheck` capability can ask the
  Host to refresh the feed on demand, then request the exact resulting
  version/build. Both check and install requests use the bounded file-request
  queue so verification cannot hold the keyboard receive loop. A failed attempt
  publishes its error and retains retry eligibility when installation preflight
  still passes; retries fetch and verify the installer again.
- The installer preserves Relay settings for existing installations and reinstalls
  with saved preferences. Only a first installation without Relay preferences
  initializes the distribution's default connection.
- The installer waits up to 45 seconds for the old process to exit after its Quit
  request returns, covering the app's 30-second cleanup deadline. A timeout keeps
  the running app intact. Quit command results remain in the installer log;
  the app's unified-log `shutdown` category records request receipt, stage
  start/completion and elapsed time, plus cleanup completion or deadline-based
  termination. These lifecycle records do not require `LOG_LEVEL=info`.
- Both installers send the standard Quit AppleEvent with an optional `cxdl`
  parameter containing an epoch-seconds deadline ten seconds after sending.
  Before starting cleanup, both AppKit and native-loop termination paths reject
  expired or malformed tagged requests and requests whose sending process has
  exited. Acceptance is checked once; already-started cleanup still completes
  under its existing deadline. Interactive Quit and untagged legacy requests
  retain their normal behavior. This prevents a failed installer from quitting
  the Host later when a queued event is finally processed. The signed installer
  template and Host must both be updated for this protection.
- If the installer exits while CtrlX is still running, the error includes its
  explicit failure reason and the log path. AppleScript cancellation (`-128`)
  points users to open Host dialogs, and AppleEvent timeout (`-1712`) points
  users to open Host menus or dialogs. The reader examines at most the last
  64 KiB of the log and limits the displayed reason to 1,024 characters; missing
  or unrecognized logs keep the generic failure message and log path. Retry
  availability is rechecked against the Host's current installation preflight.

### PluginUpdateManager (`CtrlxServerFeature/Distribution/PluginUpdateManager.swift`)

`@Observable @MainActor` orchestrating auto-update for URL-installed sidecar
plugins.
Init-injected `Callbacks` struct wired by `AppCoordinator` at plugin boot;
exposed as `coordinator.pluginUpdateManager`.

- Triggers: first launch after an app-version change, >24h staleness at launch,
  and a daily loop while running (all disabled under `--e2e-test`); per-plugin
  `autoUpdate` toggle and manual `checkNow` (throwing `PluginUpdateChecker.checkOne`
  so manual failures surface inline; automatic checks stay best-effort silent).
- Applies through `PluginInstaller.install`, then hot-restarts the sidecar only
  when the plugin has no active sessions and re-runs the `install` RPC wherever
  `install_status` reports installed; busy plugins get `needsBridgeRefresh`
  persisted on their registry entry, swept at the next launch.
- All check/apply work is serialized on one run chain (`applyUpdateSerialized`
  is the CLI's out-of-band entry point); source-changed updates are never
  auto-installed. Observable `restartNotices`/`inlineStatus`/`lastCheckDate`
  drive the Agents settings banner and Updates section.
- `finishReinstall(id)` is the out-of-band reinstall hook: any install that
  replaces an already-installed plugin outside the manager's own apply flow
  (the source-changed Review… trust sheet, CLI `ctrlx plugin install`, the
  Add Plugin sheet, zip installs) triggers the same post-install steps via
  `AppCoordinator.installPluginFromURL`/`installPluginFromZip` — hot-restart
  if idle + bridge refresh, else the deferred flag. The manager's own install
  callback opts out (`postInstall: false`) to avoid double-applying.
- Notice wording: `needsAppRestart == false` means the sidecar was hot-swapped
  while nothing was running, so banner/inline/notification show a plain
  "updated to X" with no restart advice; only the busy/deferred path says
  "restart CtrlX and your <agent> sessions".

### LayoutStore (`CtrlxServerFeature/Services/LayoutPersistence/LayoutStore.swift`)

`@DependencyClient` that persists per-folder workbench layouts (open file/browser
tabs, split arrangement, sidebar width) so a session restores its workbench
across app restarts and a new session on a known folder inherits the folder's
last-known layout. See `docs/folder-layout-persistence-plan.md`.

- One record per folder, keyed by `(host, folder)` (`SavedFolderRecord`);
  `record(for:)` returns the folder's layout for both cold-launch restore and
  new-session seeding. Keyed by folder — not tmux session name — so a recycled
  session name picks up the folder's current layout, not a dead session's stale
  one. Two sessions on a folder share the record (most-recent write wins).
- `save` / `remove` / `prune`; `liveValue` writes a single JSON file under the
  CtrlX state root (`~/.ctrlx/state/Layouts/`, or `--ctrlx-state-root`
  under E2E), `inMemory()` for previews/tests.
- `MainView` drives it: `seedLayoutIfNeeded()` restores once-while-empty on
  session selection/launch; a 2s `.task` auto-saves changed layouts via
  `persistChangedLayouts()`. `LayoutSnapshotMapper` translates the live
  `RoomFileTabsState` ⇄ the `SavedFolderLayout` snapshot.

### Worktree merge status

The Mac Host's existing five-second pane validation also reads Git worktree
metadata. `WorktreeStatusReader` groups live terminal and visible local Git-tab
directories by their canonical common Git directory, enumerates all existing
worktrees (including those without sessions), and compares their captured HEADs
with each repository's unique **local** `main` or `master` branch. Exactly one
must exist: both present is ambiguous even when their tips match; neither present
is unavailable. Remote-tracking refs and similarly prefixed names are not bases.
Counts use commit ancestry (`rev-list --count <base>..HEAD`),
not upstream tracking, dirty files, or squash/cherry-pick patch equivalence.
Successful counts are cached by repository/base commit/HEAD; a change to the base refreshes
all affected comparisons. There is no fetch, merge or filesystem mutation.
Detached HEAD, missing/ambiguous/unborn bases and read/comparison errors are unavailable
states, never a zero count. Prunable/missing and bare worktree entries are omitted.
Discovery covers repositories referenced by live panes or visible local Git tabs;
this is not a disk scan or a persistent catalog of repositories whose sessions
and Git tabs have all closed.

`PaneState.gitWorktreePath` joins a pane to the Host's canonical worktree path.
For absorbed submodules and `--separate-git-dir` repositories, Git may list the
primary worktree by its metadata directory. The Host matches an observed checkout
whose own Git directory equals the common directory, or lets Git resolve a
submodule's `core.worktree`. A separate Git directory without that reverse pointer
cannot locate an unobserved primary checkout; only that entry becomes unavailable,
and linked worktrees retain their branches and counts. The common Git directory
remains the repository key.
`SessionStateMessage.worktreeRepositories` carries one optional repository list
per snapshot, including each repository's optional `baseBranch`. Older Host
snapshots omit the base name and their successful counts refer to main.
Counts against master use an additive `pendingBaseCommitCount` wire field;
the original `pendingCommitCount` key remains main-only. Older Viewers therefore
show master comparisons as unavailable instead of labeling them as main.
A changed count or base triggers a Viewer push even when the terminal's
branch name did not change. These fields are additive; old snapshots omit them,
old Viewers ignore them, and no new command or Relay change is required.
`RoomStore` scopes this metadata by Host pair ID and clears it on downgrade
or disconnect. Viewers never inspect those paths on their own filesystem.

Mac local/Viewer sidebars and the iOS session list show a compact status button
at the trailing edge of each session: an orange branch for pending commits, a
secondary checkmark when all selected worktrees are in their own local base,
or a dash when comparison is unavailable. Sessions without Git metadata omit
the button. Mac hovering shows the status/count without increasing row height;
iOS keeps a 44-point tap target within the session row. These buttons are
independent of configured sidebar fields and notification state.
A session's terminal panes select worktrees by their current directory, including
ordinary repositories' primary checkouts. Non-Git paths contribute no status;
sessions with only those paths omit the icon. Several panes in one worktree count
it once. Different worktrees and repositories compare independently. Any pending
worktree takes icon priority, with a tooltip note if other comparisons are
unavailable; without pending commits, any unavailable comparison takes priority
over the merged checkmark. The detail list names each repository's base.
Session status buttons list only worktrees referenced by terminal panes across
that session's tabs, with each worktree shown once. The Host section's Worktrees
entry shows the complete repository list and remains available when everything
is merged. The local Mac Git page's Worktrees entry shows its complete associated
repository. Mac uses a popover and iOS a sheet; their contents follow
incoming snapshots. A missing comparison shows its reason instead of claiming
that the branch is merged. “No commits pending merge” is not a clean-worktree or
safe-to-delete assertion.

## Shared Viewer services (Mac and iOS)

### ViewerConnectionManager / ViewerConnection (`CtrlxCommon/Services/`)

`@Observable @MainActor` connection manager and per-Host connection. These are
shared by Mac Viewer and iOS, not an iOS-only `RelayClient`.

- Own connections by `pairId`, dispatch commands to the selected Host.
- Handle encrypted session/agent state, terminal streams and command responses.
- Negotiate peer compatibility and invalidate pending work on connection changes.
- Expose separate Host-presence and Relay-transport interruption callbacks.

### RoomStore (`CtrlxCommon/Services/RoomStore.swift`)

`@Observable @MainActor` state received from multiple Hosts.

- Pane identity is `PaneKey(pairId, paneId)`, never a bare tmux pane ID.
- Tracks per-Host projects, launch choices, capabilities and shared terminal layouts.
- Applies session snapshots and agent-state updates; disconnect handling clears
  Host-specific live state/capabilities.
- Keeps last-turn summaries through the handled-state transition.
- Foreground Orbie/Orbiter chat readers acknowledge the current conversation's
  latest verified reply through the same `MarkHandled` path as Agent tabs.
  Session rows, attention lists and badge counts read that shared state. Chat
  reads carry the expected native conversation, pane/process identity and task
  activity time; a changed target is not acknowledged. History pages, offline
  snapshots and background readers do not consume the latest completion.
- Caches grouped windows/sessions per Host until pane or resource data is assigned.
  Cached getters retain observation; targeted session lookups never cross Host IDs.

The platform UI owns selection and viewport state; this shared store does not
make every Viewer layout or tab selection global.

## Utilities

### ProcessRunner (`CtrlxCommon/Services/ProcessRunner.swift`)

`@DependencyClient` for asynchronous external processes; macOS provides the live
implementation, and tests can inject process results without launching commands.

- Async execution, stdout/stderr collection
- Thread-safe `OutputCollector` with NSLock
- Returns `ProcessResult` (exit code, stdout, stderr)

## Models

### AgentSession / AgentState / PluginPresentation

Current wire types are in `CtrlxNetworking/Models/AgentSession.swift`,
`AgentState.swift` and `Plugin/PluginPresentation.swift`.

- `AgentSession` identifies the pane and owning `pluginID`, with one
  `AgentState` for lifecycle and open response forms.
- `isWorking` / `needsAttention` are derived state, not parallel state machines.
- `PluginPresentation` supplies agent display metadata; `AgentProject` carries
  discovered project identity.
- Native conversation IDs used for telemetry/Fork are distinct from a tmux pane ID.

The former `CodingAgent` enum is removed. Add agents through plugin contracts
and manifests rather than adding shared enum cases.

### PaneInfo (`CtrlxServerFeature/Models/PaneInfo.swift`)

```swift
id, target, sessionName, windowIndex, paneIndex
command, currentPath, width, height, isActive
```

### AppSettings (`CtrlxServerFeature/Models/Settings.swift`)

`@Observable @MainActor` with UserDefaults:

- **Terminal:** fontName, fontSize, scrollbackLines, theme
- **Behavior:** openPanesWindowOnLaunch, showStatusBar, autoConnectToServer, preventIdleSleep
- **Tmux:** tmuxPath, tmuxSocket
- **Remote Access:** externalServerURL, deviceId, pairedViewers, pairedHosts
- **Coding agents:** owned by plugin settings/registry, not per-agent fields in AppSettings
- **Prompt editor (Ctrl-G):** editorOverrideMode (`ask` / `overrideInCtrlxSessions` / `useMyEditor`) — see [Editor Override](#editor-override-ctrl-g)

Mac Settings keeps font, size, terminal colors and selection highlighting in
**Appearance**, file-opening preferences in **Files & Editors**, and web-link
placement in **Browser**. **Relay** owns the shared server URL, launch connection
and reconnection preferences, this Mac's access key/authorization and account traffic,
and paired Hosts' traffic and retry actions. **Remote Access** and **Remote Hosts**
keep their connection status and pairing controls, with links to **Relay**.
**About** owns application updates and update-reminder intervals. **General →
Advanced** contains tmux configuration and diagnostics. Display-name changes do
not change existing settings keys or Agent identifiers.

**Workflow → Automatic Retry** configures the rules used by workflows executed
on this Host Mac. Connection errors, timeouts, temporary server failures, rate
limiting, the Antigravity network-issue message, and Antigravity's `Entity not
found` (`NOT_FOUND (code 404): Requested entity was not found.`) rule are
enabled by default. Antigravity's `FAILED_PRECONDITION (code 400): User location
is not supported for the API use.` rule is disabled by default. Every rule also
has an Agent-type scope: **All types (default)** includes current and future
plugins, or users can select individual types. The Antigravity message rules use
this same scope, not a hard-coded Agent restriction. Empty type selections match
no Agents.
Selections persist as per-rule overrides; missing preferences retain the defaults.
Each rule also has an independent retry count, defaulting to three, with an
explicit Unlimited option. Limits persist on the Host and apply per step, round
and matching rule. Existing failed invocations remain the history used for the
counter. Specific Antigravity errors use their dedicated rule; overlapping
generic errors use the first enabled, applicable rule in Settings order.
Settings changes affect existing runs when their next retry is evaluated.
The scheduler reads the current selection again before resuming a failed step,
including after asynchronous preflight. Disabling rules does not disable manual
Continue. Existing safeguards still require a verified failed native turn, a
ready Agent and valid authorization. Delays repeat 10, 30 and 60 seconds for
each rule's successive retries. Parallel failures keep independent counters;
their joint retry waits for the largest applicable delay and requires every
failed branch to remain eligible. The status shows the attempt and limit, or
an infinity symbol for Unlimited; mixed parallel budgets show a step count.
Unlimited retries still stop on manual Pause/End or authorization expiry.
Manual pauses, uncertain submissions, authentication/permission
failures, invalid requests, context-window/length overflows and exhausted quotas
remain excluded from these transient-error retries (including `HTTP/1.1` / `HTTP/2`,
`(code 4xx)` and `http_status_code` / `status_code` / `error_code` 4xx markers).
The `Entity not found` 404 exception matches only the full normalized
`NOT_FOUND (code 404): Requested entity was not found.` message (allowing a
leading warning symbol, agreed Antigravity/HTTP 404 prefixes, line wraps, an
optional trailing period, and an optional `Error ID`); it rejects any other 4xx
code (including 408, 429, or location 400), generic 404s, different error
identifiers, extended copy, and JSON payloads, and never falls back to another
rule when disabled or unmatched.
The Antigravity network rule covers both its friendly warning and the raw
`generating and executing: request failed: Post "https://…": EOF` Stop error,
including `unexpected EOF`. The connection rule covers other such HTTP request
errors as well as the specific mid-stream disconnections
`stream disconnected before completion: response.failed event received` and
`stream closed before response.completed` (including when prefixed with
`stream disconnected before completion:`). A bare EOF, bare
`stream disconnected before completion`, or bare `response.failed event received`
is insufficient. Once a retry is due, the Host can skip a
verified Antigravity rating menu with a single literal `0` and no Return. It
checks the same process, conversation and unchanged terminal twice before the
write, then requires a fresh empty composer before resuming. Human input after
failure invalidates the automatic input claim. Each branch retains its claim
and verified process, conversation and tmux pane through delivery, even when
another branch resumes automatically. Replacing the target requires manual
Continue. Exit and Resume binds the verified replacement process after it
restores the original conversation. Run summaries expose the Host's
earliest retry time or the reason for waiting alongside the original error.

A pending-work Stop remains evidence for its original process and native turn.
If a complete process scan confirms that this writer has exited or changed
process/conversation, the Host pauses the run with an unverified-result reason.
It retains the original receipt and never assigns a later user turn's error to
that task. Temporary inspection failures and moving the same live pane do not
invalidate its writer. A verified empty, idle Agent also starts the normal
60-second final-result grace period despite an earlier pending-work hint;
expiry pauses for manual verification without success, failure or resend.
Antigravity's native-state observer can restore Idle after a lost final Stop,
requiring a fully idle summary, the same latest explicit input and stable
process/revision checks. A missing JSONL error row additionally requires the
corresponding committed native ERROR step. This reconciles readiness only;
failure settlement and automatic retry retain their existing evidence checks.

For an uncertain task with a saved pending-work Stop, updated Host/Viewer run
details advertise **Review saved background reply**. Continue from the Agent
panel or run details first reads the current Host state and opens that review
directly when needed, ahead of authorization renewal. If the task becomes
uncertain during the resume request, the client rechecks and opens the review
instead of presenting only the resume error. Ordinary errors remain visible.
The Host must confirm the original process instance has exited and authenticate
a replacement in the same Agent tab and conversation. It verifies the original submission and saved Stop
text against the original native turn; a later user turn or error cannot supply
the result. Multi-reply steps use their selected reply's input and submission
boundary, rather than assuming the initial delivery is still the selected turn.
Explicit-completion steps still require their saved completion
request. Missing evidence produces a specific error without resending or treating
the task as failed. The review screen focuses on the saved reply and confirmation;
users can switch to the Agent tab separately if they need its terminal.

Review is read-only and paginated, bound to the run revision and reply SHA-256.
An operator may explicitly adopt that reply after reviewing it, despite
the unverified background completion. Confirmation rechecks the process,
conversation, receipt, transcript revision and displayed reply before atomically
recording the result. The result retains an operator-confirmation timestamp;
it does not fabricate a native final Stop. The original invocation and input
remain unchanged, the run stays paused with automatic retry suppressed, and a
separate Continue is required to schedule downstream work. This operator action
is unavailable to Agent sockets. Additive capability IDs in run responses gate
the new commands; older Hosts omit the review controls and older Viewers ignore
the additional metadata.

Known native login-expiry messages have the separate bounded **Exit and Resume**
recovery described below; enabling a retry rule does not broaden that matcher.

tmux fields use a local draft. **Save for Next Launch** validates the executable
and socket syntax, then writes only the next-launch preferences; the running
`AppSettings` values and control clients retain their original configuration.
The page shows a restart reminder. Saving the running configuration cancels a
pending change. Agent command paths have their own **Apply** action and validation;
other Agent toggles cannot save an unapplied path. Command drafts survive switching
pages and Agents within the Settings window. Escape reverts a command/tmux draft;
closing the Settings window discards all unapplied drafts. Provider deletion and Viewer unpairing require
confirmation before any settings, credentials or pairing records are changed.
Unchanged native text-field commits preserve validation and saved feedback;
only actual edits clear it.

Mac Settings uses a native sidebar and supports toolbar search by setting name or keyword. Choosing a result
opens the relevant page and scrolls to its group, expanding matching Advanced
controls when needed. The layout has a 760-point minimum width and the Settings
scene defaults to 860 × 680, retaining the system Settings window behavior. Editor and
sidebar lists size to their content or available height. **Agents** puts CLI/plugin
status, setup actions and Providers before Advanced log, telemetry and extra-folder
options. **Appearance** includes a read-only terminal sample that immediately follows
the selected font, size and terminal palette; the sidebar preview remains available.

Mac **Settings → Appearance → Terminal Colors** includes **Codex Light**. Its
white terminal (`#FFFFFF` / `#0D0D0D`), near-white sidebar/tab bar (`#FCFCFC`),
gray secondary text (`#626262`) and blue accent (`#0169CC`) share the existing
theme setting across local, remote and detached workspaces. Sidebar selection
uses neutral gray when selected-session highlighting is enabled.
Mac tabs in light themes use a solid accent underline for selection; Codex Light
also uses a neutral gray selected-tab background (`#EDEDED`). The shared tab
decoration covers terminal, Files, Git, browser and simulator tabs in local,
remote and detached workspaces, including both sides of a split.

The palette is based on the bundled Codex Light theme in ChatGPT for Mac
26.820.60940 (7119). ANSI red/green/yellow/blue/magenta follow its syntax colors;
cyan is adapted for white backgrounds. Bright chromatic ANSI slots retain dark,
readable colors, while white slots keep their conventional background/reverse
video meaning. SwiftTerm rendering, rich-text copy and new-shell OSC 10/11
declarations use the same palette. Agent-emitted RGB colors are preserved except
for the display-only Codex theme adaptation described below. Switching
CtrlX themes does not rewrite Agent configuration (for example, Codex's `/theme`).

iOS **Settings → Terminal → Terminal Theme** uses the same palettes, including
Codex Light. The choice is stored on that device, independently of app appearance
and the Host's theme, and defaults to Default Dark. Changing it updates existing
terminal text, ANSI colors, cursor, canvas and scroll-view backgrounds without
reconnecting or clearing the terminal.

Both Mac (local, remote and detached) and iOS use the shared
`CodexTerminalColorAdaptation` for Codex tabs. A display-only SwiftTerm mapping
lightens dark explicit backgrounds on light themes and dims bright explicit
backgrounds on dark themes. Low-contrast foreground colors move toward black or
white respectively while preserving hue; readable colors remain unchanged.
This covers Codex composer,
history and diff blocks whose colors were chosen from the Host's startup palette.
Reverse-video cells preserve their resolved foreground/background pair, including
default inverted colors, so adapting only one side cannot destroy ANSI/RGB
emphasis. Underlines follow the same inverse-video policy.
Raw bytes, buffer attributes, Agent configuration and other Viewers are unchanged.
Changing themes or receiving Codex metadata updates already painted content.
Leaving Codex restores the original explicit colors; other terminal/Agent tabs
preserve their explicit colors.

### Mac cache management

Mac **Settings → Cache** shows downloaded file copies and the system network
response cache on the current Mac, including when the app is acting as a Viewer.
It displays the combined disk usage of these two categories, their limits, and
separate network memory usage. File copies expose their actual directory with
Copy Path and Show in Finder actions; macOS owns the network cache location.
Search accepts cache/storage keywords and their Chinese equivalents.

`FileBrowserDownloadClient.cacheInfo` and `cleanCache` run through the same
`FileBrowserDownloads` actor that owns downloads and preview leases. Usage counts
written file bytes rather than unwritten quota reservations. Manual cleanup
removes only expired, unused copies under its validated cache root, bypassing the
automatic maintenance interval. Active downloads, preview leases, the 24-hour
external-app grace period, unknown directories and symlinks retain the existing
protection rules. Reading a missing cache does not create it.

`NetworkCacheClient` reads disk/memory usage and capacities from `URLCache` and
clears responses using its native API, off the UI actor. The settings page uses
the shared app cache; tests inject an isolated cache. This manages response
caching rather than Chromium profiles or persistent browser website data.

### PairedViewer / PairedHost

`PairedViewer` in `CtrlxServerFeature/Models/Settings.swift` describes a peer
viewing this Host. `PairedHost` in `CtrlxNetworking/Models/PairedHost.swift`
describes a Host this client views. Keep role, pair identity and key metadata
distinct; both peers may be Macs.

## Push Notifications

Agent alerts use the same presentation on Mac Host, Mac Viewer and iOS: the
title is `session · tab`, the native subtitle carries the event status (`Session
Idle` becomes `Finished`), and the body carries the event details without a
repeated project prefix. Main and detached windows share this path. The Host
formats the context before local delivery, encrypted live messages and APNs;
Mac live receivers preserve the subtitle and can add context for older Hosts
when pane metadata is available. Missing metadata preserves the original copy.
Locally generated CLI notifications and terminal OSC copy keep their existing semantics.

On Mac, opening an Agent notification selects its terminal and prepares its native
first responder before activating the owning window. An already focused terminal
in the other split must not retain keyboard focus when the window comes forward.
Local Host and Mac Viewer use the same Host-scoped focus request.

The Workflow editor's **Notify when individual Agents finish** switch is off by
default, including for existing workflows. The Host sends a single **Workflow
completed** alert after recording successful completion. Turn completion alerts
for workflow-owned input are quiet by default, including tool-only turns with
no reply text. Quiet turn completions also publish idle rather than an unread
Agent completion, so they do not add bells, attention rows or app-icon counts.
Independent Agent turns retain their ordinary behavior. The preference is copied into each new run
when it starts. Completion means the entire run, including any steps after
loop approval. Automatic blocking pauses (receipt timeout, failure, round limit,
expired authorization) create one **Workflow needs attention** alert per new
blocking issue. A new error in a still-running task also alerts while the run is
already paused; repeated checks of the same issue stay quiet. Manual Pause and
End are silent; End is not successful completion.
After writing a task, the Host waits up to five minutes for its authenticated
submission receipt. Codex may compact its context before emitting that receipt;
terminal input being written alone does not confirm acceptance. Missing receipts
still pause the run without resending. A late receipt/result does not resume a
paused run; the operator uses Continue after verification.

While an Agent is writing output, the Host can reuse the original submission's
position to check the session header, turn and exact input again without
rereading unrelated history. A position alone never confirms a submission.
The reply reader must use the same file and a current proof. A rewrite,
truncation or replacement invalidates stale evidence. Checks for a later
submission and for a final reply still cover the relevant transcript tail.

Both Workflow alerts and actionable questions/approvals can display in foreground
iOS. Question attention uses a question mark on session/tab rows, the iOS attention
entry and Mac menu rows. Tool questions have their own pending IDs alongside
Agent state: an async question can need an answer while its Agent is working.
Codex hook questions also retain an optional structured form under that pending
ID. Agent Chat on Mac and iOS renders its questions, options and free-text field.
The native plugin drives the response through a Host-serialized terminal channel;
every write validates the original process, pane, conversation, request and live
question surface. Missing content on older Hosts keeps the Terminal entry.
Native question calls and complete correlated reply envelopes have a readable
Chat history projection; history alone cannot authorize a response. Within an
async call containing several questions, partial replies retain its pending ID
until every question is answered.
Synchronous tool success and correlated async replies clear only the matching
question. Codex cancellation is confirmed from the kernel-verified active
rollout's `function_call_output`, on lifecycle updates and the existing
ten-second reconciliation tick. It does not depend on a `PostToolUseFailure`
subscription: [Codex 0.162.1 returns cancellation as a tool error](https://github.com/openai/codex/blob/rust-v0.162.1/codex-rs/core/src/tools/handlers/request_user_input.rs#L80-L87),
which is [saved as native output](https://github.com/openai/codex/blob/rust-v0.162.1/codex-rs/core/src/tools/parallel.rs#L288-L311).
The same reader recognizes the call's [native abort output](https://github.com/openai/codex/blob/rust-v0.162.1/codex-rs/core/src/tools/parallel.rs#L314-L329)
(`aborted by user after …s`) when the user interrupts the turn from the question UI.
A key press that only leaves the notes editor does not produce this evidence
and does not dismiss the question.
An unanswered Codex/Traex question also expires when its owning native turn
completes, fails or aborts. The same verified reader associates the question's
call ID with its preceding turn context and byte position; only a complete end
record after that call clears it. This works when the question hook precedes the
native call write and when a reader starts after the turn has ended. Earlier
completions with a reused turn ID and other turns' completions leave it pending.
An async tool's `accepted` acknowledgment does not mean the question was answered.
Changing the native conversation clears its old questions; viewing a pane or a
working update does not dismiss unanswered asynchronous questions.
Neither question marks nor Agent bells claim that a Workflow has completed.

Viewing a finished Orbie/Orbiter reply in chat clears its Agent completion as
viewing the Agent terminal does. A mounted Chat history with zero width or height
does not acknowledge replies; restoring its viewport rechecks the current completion.
Chat reads match the verified reply and current
Agent state by native turn ID and transcript path, in addition to Host/pane,
process and native conversation identity. Activity timestamps remain sorting
metadata; consecutive completions within one second cannot acknowledge each
other. High-frequency status pushes and full snapshots carry the same completion
identity. Missing completion evidence leaves the reply unread.

Remote chat reads require the Host to advertise `supportsConditionalMarkHandled`.
Missing/false capability prevents both optimistic local clearing and command
transmission; disconnects and older Host snapshots reset the capability. Queued
conditional commands retain the Host connection epoch and recheck support before
transmission. Ordinary Agent-terminal `MarkHandled()` remains available to older
Hosts. The Host broadcasts the updated state and badge decrease to paired
Viewers. Open approvals and unanswered questions remain pending.

Workflow questions carry the workflow and step names and open the asking Agent.
Agent permission/plan approvals save an actionable workflow alert instead of
sending a second Agent alert without pausing the run: other branches keep
running, and the step advances automatically once the approval is handled and
completion is verified. Handling an Agent approval does not clear a manual or
fault pause; explicit workflow Approval nodes still pause the run until
decided. Workflow-owned failures likewise use the run's blocking alert.
Repeated checks of one approval request do not create new alerts. Mac and iOS
group/replace delivered alerts by Host/run,
while preserving Agent destinations and current-request checks for questions
and approvals. Distinct runs and paired Hosts keep separate groups.

The Host atomically saves the latest notification intent with each run transition
(schema 12); migration does not notify for historical completions. Notification
copy leads with the event and subject: `Turn ended · <Tab>`, `Turn failed`,
`Turn interrupted`, `Needs your answer`, or `Needs approval`. Ordinary Agent
subtitles identify Host, Room and harness; Workflow human-attention subtitles
identify Host, step and executing Agent. Structured approvals show the actual
operation and questions show the first question (numbered for multi-question
forms). The Mac Viewer preserves the Host-baked copy instead of applying its
own pane context a second time.

Workflow completion is explicitly `Workflow completed · <Name>`, with Host and
round count below it. Its body captures a bounded initial-task preview and the
latest successfully archived answer at the transition. Attachments-only tasks
show their attachment count; absent results are omitted. Faults use `Workflow
paused · <Name>` and keep the reason in the body. All previews are deterministic,
with whitespace and leading Markdown markers normalized and UTF-8 limits; no
model generates a new summary. Optional snapshot fields keep old ledger notifications readable.
Local Mac, Mac Viewer and encrypted iOS APNs use the same content.

While an Agent belongs to a nonterminal Workflow, intermediate summaries,
commit/PR milestones and session recaps do not send system alerts. This is
independent of the existing opt-in per-Agent completion setting. Questions and
approvals retain their delivery and current-request validation, and the run's
completion or blocking alert remains authoritative. Standalone Agent progress
notifications retain their ordinary delivery path.
Before sending a structured Agent or Workflow push, the Host measures the
encrypted custom payload with both Base64 layers and JSON escaping, reserving
256 bytes for the Relay's placeholder alert and aggregated badge. Oversized pushes
shorten secondary context before the actual question or error; only title,
subtitle and body may change. Approval actions and Host/run/event identities
remain intact.
Short notifications and Mac desktop copy retain their original text.
Submission results are recorded separately from run revisions. The Host retries unsuccessful
destinations with bounded backoff, including after reconnect and restart. Mac
Viewer live alerts and iOS APNs submissions are tracked independently; an offline
Viewer does not make a live send successful just because the Host has a Relay
connection. Already submitted destinations are skipped. macOS uses a stable event ID for the local
notification request. A crash between an external send and its bookkeeping can
still repeat an alert; this is not an exactly-once delivery guarantee. The run's
**Notifications** section distinguishes pending/errors from submitted. A submitted
Relay socket frame is not an APNs receipt or proof the user saw a banner. Existing
Relay/APNs limitations below still apply; device permission and Focus also matter.

New alerts carry the encrypted Host/run/event identity through both Viewer
transports. Tapping opens that exact run on the authenticated paired Host;
ordinary Agent navigation is cancelled on iOS. Older alerts without this target
retain their generic behavior. Terminal toolbars keep the active or most recent
run, show Running/Verifying/Paused/Completed/Ended independently of Agent bells,
and open the run on click. iOS session rows show the name, step, round and status
of active workflows, deduplicated per run. Completed and Ended runs do not add
session-list rows; their records remain in Workflow history and the terminal
toolbar, and successful completion still sends the normal workflow alert.
This metadata travels in ordinary pane snapshots rather than polling each list
row. A blocking run contributes one attention entry when no asking/approval
Agent already represents it; that entry opens the run. An unread Agent completion
does not substitute for a workflow fault: the fault takes display priority without
discarding the underlying unread state or creating duplicate pane keys.
Manual pauses stay quiet.
An unviewed completion is highlighted until its run
has been viewed on that device or a newer run takes its place. Ordinary alerts
without a stable Agent destination still show the session list and navigation
message.

Codex and Claude Code `SessionStart` hooks initialize idle session state without
emitting an alert, including startup, resume, clear and compact. The Host still
processes session identity and initialization; no startup notification is sent
locally, to Mac Viewers, or through APNs.

Codex `PreToolUse` events for `request_user_input` and `request_user_input_async`
produce a question notification on the Host, independently of terminal visibility
or focus. The plugin deduplicates by `(session_id, tool_use_id)` and leaves Agent
state and response forms unchanged: an asynchronous question does not stop the
Agent. The Host separately tracks its pending question for presentation. This
uses the existing wildcard hook bridge, not terminal polling or
question auto-expansion. The hook fields and both tools were checked against
[Codex 0.162.1](https://github.com/openai/codex/blob/rust-v0.162.1/codex-rs/core/src/hook_runtime.rs).

During a workflow, the Host also uses these existing question events and Claude
Code's `awaitingReplies` to allow human input for the asking Agent's current
invocation. The workflow and other branches continue; a later `working` state
does not close this permission. Verified task completion revokes the permission
before the next automatic handoff. Questions retain their Agent notification
delivery path, with workflow context when the current invocation is verified.
Agent permission and plan approvals alert through the workflow without pausing
the run, while explicit workflow Approval nodes still pause the run.

Antigravity bridge 0.1.4 subscribes to native `ask_question` PreToolUse/PostToolUse
hooks. Question notifications and pending IDs use the same Mac/iOS attention path,
qualified by conversation, turn and tool call. Answering or cancelling the native
tool resolves that ID; a subsequent model invocation or verified final Stop
explicitly clears the Host's current-session question IDs, even after a Sidecar
restart loses its own pending IDs and PostToolUse. The Host retains each question's
source sequence and clears only known questions earlier than that lifecycle event
at the actual mutation, preserving a newer question when an old Stop arrives late.
Pending-work Stops leave them open. Notifications open
the native terminal for answers, without a fabricated response form. The updated
Host and reinstalled native plugin are required; restart agy to load its hooks.

iOS system alerts use APNs exclusively, independent of Viewer WebSocket presence.
The Relay queues encrypted alert and badge pushes separately from WebSocket
forwarding, with one ordered sender per APNs device token so slow delivery or
account bandwidth admission cannot block other devices or reorder a device's
badge updates across paired Hosts. The global bounds of 256 entries and 1 MiB
include active sends and bandwidth waiters; overflow rejects the new push with
an error log. Bandwidth waiting is cancellable and outside the 15-second APNs
network timeout. On network timeout, the active request is cancelled and joined
before the next push for that device starts; the failure is logged without
retrying. Shutdown cancels and joins all senders and discards pending pushes.
Delivery requires the queued destination token to remain registered to the pair.
Badge-only updates use the APNs `alert` push type with only `aps.badge`: no
banner, sound, `content-available` or Notification Service Extension. iOS applies
the badge without waking the app. Foreground iOS reconciles the app icon using
the Dashboard toolbar's pending-attention calculation after receiving full
snapshots from all paired Hosts in that foreground period. Missing or disconnected
Hosts do not become zero counts; returning to the app no longer clears the badge
unconditionally. This badge delivery change requires both the Relay and iOS update.
The Notification Service Extension decrypts alerts and scopes
replacement to `(pairId, Host/run)` for workflow-owned alerts, otherwise
`(pairId, AgentID)`. Foreground remote alerts are shown for workflow completion,
workflow attention, `agent.question`, `agent.approval`, or a valid structured
action context from older Hosts;
ordinary remote activity remains in the session UI. Local
follow-up questions, reply failures and on-device alerts retain their presentation.
Codex tool-hook questions offer tap-to-open rather than fabricated answer buttons;
actual structured forms retain their existing answer actions.

Background Agent Monitoring, its iOS 26 continued-processing tasks, the short
WebSocket lease, input-derived turn tracking and snapshot-generated notifications
have been removed. Ordinary foreground connections, their liveness watchdog and
return-to-foreground recovery remain. Notification-action replies retain their
own short background task and current-request validation. The DEBUG action E2E
harness may capture live-message context but never displays it as an iOS alert.

Update both iOS and Relay for this delivery policy: an older Relay still suppresses
APNs while the Viewer is connected. No background-monitor compatibility mode or
local-notification fallback is provided when APNs is unavailable.

Initial implementation verification on 2026-11-27 used the uncommitted notification
changes based on
`f0cdcdc2`; the changed Swift sources/tests have SHA-256 `453e869864f97cb12596b47109f0e5b982be4a47c0604640f5575e731cb9964a`
(path plus contents, sorted by workspace-relative path). The bounded workflow,
notification and status regression passed; four opt-in native checks were skipped.
The final targeted workflow notification/control, question lifecycle and presentation
run passed 70 tests. macOS `CtrlxServer` and iOS-device `Ctrlx` Debug workspace
builds passed with `CODE_SIGNING_ALLOWED=NO`; the iOS build included the notification
extension. SwiftFormat, both repository boundary checks and `git diff --check`
passed. No app was installed, and physical-device APNs arrival, sound/banner
presentation and a full cross-platform E2E run were not verified.

First review repair verification on 2026-11-27 passed 87 targeted tests, including
fault priority over unread completion, question/approval deduplication, native
Codex cancellation without a failure hook, partial-line completion, large
subsequent output and conversation replacement. macOS and iOS-device Debug
workspace builds, SwiftFormat, both repository boundary checks and
`git diff --check` passed. The changed Swift sources/tests have SHA-256
`5335cc5dcc7bb6e5403926cf937e8a376598e4490d95b3edc8d114b1db61f345`
(sorted workspace-relative paths and contents, each followed by a NUL byte).
Cancellation evidence used native-record replay through a real writable rollout
descriptor; an interactive Codex cancellation and physical-device notification
presentation were not exercised.

Second review repair verification passed the same 87 targeted tests with the
question-outcome replay expanded to cancellation plus two native abort durations.
It checks partial writes, repeated scans, preservation of unrelated questions,
ordinary answer text and zero pending count after the last question clears while
idle. The two abort cases failed before the matcher change. The Host reader was
compiled by the package tests; SwiftFormat, both boundary checks and
`git diff --check` passed. The changed Swift sources/tests have SHA-256
`8d097a8f164c0225891566b33df1a5bab37480ad81ad8b42ae21032e73a9e700`
(the same sorted path/content encoding). No interactive key presses or
physical-device notifications were exercised.

Authenticated notification support is saved with each paired Viewer's public key,
so Host restarts preserve offline navigation targets and answer buttons. A new key,
unpairing or an authenticated Hello without support revokes that capability.

On iOS, notification taps resolve the stable `AgentID` within the authenticated
pairing's fresh Host catalog. The optional `orbieChatTargets` association maps
Orbie and Orbiter identities to their current chat conversations. These taps open
the corresponding Host's chat; ordinary Agents carry the current pane through
the session route. The Host publishes role associations from its saved role
records, never from terminal titles. Older Hosts without these optional fields
keep terminal navigation. Missing, ambiguous and cross-Host identities cannot
select a chat. A saved role association can still open its chat history after its
terminal closes; ordinary Agents still require a live pane.
Navigation waits up to 15 seconds for connection and a fresh directory, with a
cancel action. Missing identity, connection failure, directory sync timeout and
an absent target have separate messages and diagnostic reason codes. Raw pane IDs
are never used to guess a missing destination. The owning tab and exact split pane
are selected before saved/default selection. The pane request is consumed once, outside the recoverable terminal
view, so later tab changes and workspace recovery do not replay it. Explicit tab
selection or starting a Terminal, Agent or Fork creation cancels a pending
request, including when its target has disappeared. Creation keeps its existing
reply/snapshot ordering; a late snapshot cannot override the user's choice. Each tap has
a new destination identity, allowing the same notification to reselect its pane
after manual navigation. New notifications cancel an older cold-start wait and
replace the single destination rather than stacking session pages.

On Mac, notification taps resolve the stable `AgentID` against current pane metadata
and this Mac's window ownership. Local Orbie/Orbiter notifications select the
chat in the quick conversation panel, including when another conversation was
previously selected. Mac Viewer notifications use the originating Host's catalog
and open a separate remote chat window, with the shared chat endpoint, rich
renderer, draft store and Host-backed artifact previews. A tap does not send a
message or replace a draft; the remote window's Open Agent Tab action remains an
explicit terminal navigation. For ordinary Agents, a detached terminal selects its tab and restores
and activates its owning native window; a terminal in the main window uses the
Sessions window. Moving a tab or closing its detached window before opening an
older notification therefore follows the current owner. Activation retries target
only that native window, do not reselect/refit the tab, and are cancelled by a newer
notification navigation. The notification payload does not store window ownership.
In the Sessions window, one observer applies the selected session's shared terminal
layout before consuming the notification's pane selection, also waiting for any
in-flight private-layout read. Navigation reuses the
ordinary terminal selection/focus path, including right-side tabs and clearing a
previous Files/Browser selection on the left. This request is consumed once;
manual session/tab selection, starting a new terminal/Agent/Fork, or a newer
notification cancels it. A vanished target is discarded without blocking manual
navigation. Subsequent Host layout updates remain authoritative.

See [push notifications](push-notifications-plan.md) for design/history and
actionable replies, and [self-hosting](self-hosting.md) for current configuration.
Current entry points:

- `CtrlxExternalServerLib/Services/APNsService.swift`: APNs delivery.
- `CtrlxExternalServerLib/Services/PairingService.swift`: pair persistence,
  including registered push tokens.
- `CtrlxFeature/Services/PushNotificationService.swift`: iOS registration.
- Repository `CtrlxNotificationExtension/NotificationService.swift`: decrypts
  notification content and attaches supported actions.
- `CtrlxFeature/Services/NotificationActionService.swift`: submits iOS notification responses.

Paired iOS devices register with APNs on launch independently of automatic Host
connection. `ContentView` observes token callbacks and seeds newly initialized
connection managers. Each Relay client retains the latest token while offline
and sends it after Viewer registration is acknowledged, including reconnection.
The Notifications section in iOS Settings displays notification permission, token availability
and the most recent APNs registration failure, without exposing the device token.

APNs bundle/topic, signing entitlements and environment must match the installed
build. Do not copy a maintainer's keys into Git. Stale permission/question replies
must fail the Host's current-request check, not inject input into a newer form.
The current iOS topic is `com.gravtice.ctrlx`; its App/notification extension share
`group.com.gravtice.ctrlx` and a team-prefixed `com.gravtice.ctrlx.shared` Keychain
group. See [identity transition](../RELEASE.md#gravtice-identity-transition) for
Ad Hoc provisioning and migration from the previous IDs. Mac startup copies and
verifies the old Keychain service and imports the old preference domain before
initializing app services; source data is retained and conflicts stop startup.

## E2EE Encryption

See [E2EE design](e2ee-encryption-plan.md) for primitives and historical implementation planning; current wire cases are in `CtrlxNetworking/Models/WebSocketMessage.swift`.

**Primitives:**
- Key Exchange: X25519 ECDH
- Symmetric: ChaChaPoly (ChaCha20-Poly1305 AEAD)
- Storage: Keychain with shared access group

**Key files:**
- `CtrlxEncryption/E2EEService.swift`
- `CtrlxEncryption/KeyManager.swift`
- `CtrlxNotificationExtension/NotificationService.swift`

Application state, commands/responses, terminal content and plugin messages travel
inside the peer-encrypted envelope. Registration/presence/heartbeat and routing
metadata remain Relay-visible. Push content is encrypted separately; the Relay
can route it without decrypting it. Consult the current wire enum when adding a
message rather than treating a historical list of cases as exhaustive.

## Orbie and Orbiters on the local Mac

Orbie and Orbiter executions reuse the standard tmux Agent lifecycle. The
Host stores each confirmed [Orbiter Bot](orbiter-bot-design.md) under a stable
`bot/<uuid>` identity, independent of its current Agent, pane or engine.
Only confirmation in the local editor or on a paired Viewer can save a Bot.
The Host checks revisions and deduplicates creation by draft ID, source
delivery or built-in preset. The chat snapshot advertises `botVersion`.
Viewer drafts retain the Bot revision with the send attempt. The Host checks
that revision before a new write and records it on the message. Automatic
login recovery checks the original revision before restarting and resending.
Changed or missing Bot revisions require a new user request. An already
accepted message ID still returns its original receipt on a Viewer retry.
Older role records remain accessible through management history.

Bot directories advertise `lifecycleVersion = 1`, `managementVersion = 1` and an
optional archived list; conversation entries carry an optional `OrbiterBot.State`
so local and remote switchers display a `Disabled` indicator without breaking
older clients. Older clients see no unsupported lifecycle or management actions.
The shared editor can disable, archive, restore or delete a Bot after checking
the saved revision and that its current work is settled and idle. Disabled Bots
stay in the picker (marked disabled and non-startable), archived Bots appear only
in management, and deleted Bots keep a durable identity tombstone for old receipts.
These actions pause schedules without closing terminals or removing files. A stale
settings save cannot reactivate an inactive or deleted Bot. Vocabulary batch
retries resolve the original Bot from the durable index and require it to remain
active, even when it no longer appears in the picker.

Saving a Bot persists its duties, selected references, private preferences
and optional schedule. First use launches the execution tab. The durable
`@ctrlx-creation-id` token reconciles lost launch replies. A confirmed closed
tab can be replaced on the next request. Sends still validate the actual
Agent and native instance. Prior receipts retain their original ownership.
Only a verified reply ending with a standalone `[CtrlX result: changed]` line
(or single-line trailing code fence, tolerating case, inner whitespace, Markdown
wrappers and trailing punctuation while rejecting empty-body or prose-prefixed
lines) advances the bounded baseline; matched trailing `changed`/`unchanged`/
`failed` markers are stripped from displayed answers. `orbiterSettings` returns
the saved `baseline` and `baselineMessageID` for inspection, and
`clearBotBaseline(id, revision, expectedBaselineMessageID)` clears the baseline
after checking revision, baseline identity and idle/settled state (including
live instance readiness/occupancy), advancing the revision and preserving a
message high-water mark so earlier replies never resurrect the cleared baseline
while saved chat messages remain intact. Saved baselines normalize CRLF/CR line
endings and strip disallowed control characters before persistence and prompt
injection. `runBotNow(id, revision, messageID)` executes an active,
non-vocabulary Bot once using the scheduled check prompt and idempotent
`messageID` handling, enforcing revision, device and Host draft/attachment,
approval and idle guards without modifying `nextRun` and without
quiet-suppressing the manual run's outcome. The Host checks daily or weekly plans in its own time zone. Drafts,
unsettled runs and pending work defer execution. Before attempting delivery
the Host saves the next due date, collapsing missed checks into one.
If startup reveals an approval, a busy terminal or a new chat or terminal
draft before message reservation, the check stays due. A failed launch can
send a single alert using the Host and Bot IDs even when no pane exists.
On restart, a pending check with no saved receipt produces one unconfirmed
delivery alert and keeps the next due date. Existing receipts continue
through verification and login recovery with their original role and schedule.
Changes-only notifications suppress a verified unchanged result on scheduled
runs. Failed checks retain the previous baseline.

Orbie and its associated Orbiters share one tmux session. The Host adopts the
existing Orbie session by persistent pane/session identity and marks it with
`@ctrlx-orbie-host-id`; its display name may change. A same-named ordinary
session is not ownership evidence. Destination lookup uses the persistent session
ID and a session-qualified pane target, including when Orbie's window is linked
into another project. The creation/Resume session anchor takes precedence over
the live binding's display route. The UI's deduplicated pane route never establishes ownership.
Lost creation replies retain each session route for the token's physical pane.
A unique matching Host ownership marker can resolve linked routes; without that
evidence, multiple routes remain pending instead of selecting the first one.
Distinct physical panes carrying the same token remain an error even when one
session has the expected marker.
New Agent, Fork and closed-tab Resume create
windows in this session, retaining their creation tokens, launch configuration,
working directories and separate native conversations. Session inspection,
creation and verification are serialized across role launches and associations;
an inspection cannot outlive another operation and create a second owned session
from a stale result. Associating an existing Agent before creating the main
Orbie also establishes the shared session, without starting another Agent.
Startup consolidation includes confirmed Bot tabs and leaves legacy history
in place. No live roles means no empty session is created. Placement waits for an
in-flight pane refresh and reads a successful, complete set of session routes;
failed/inconclusive reads preserve the grouping retry notice instead of treating
cached empty panes as absence. Bootstrap terminals use
a private creation token and are cleaned on success, cancellation and failure,
including a lost bootstrap verification reply. Cleanup rechecks that token and
the tmux server incarnation, leaving pre-existing terminals alone.

Workspace snapshots retain the optional, typed Orbie Host UUID on each session;
older snapshots without it still decode. Recovery restores this one ownership
option alongside the persistent session identity, including on an existing
complete session after an interrupted restore. A different live owner is kept
and reported as a recovery conflict; queued metadata writes recheck the server,
session UUID and ownership. All ownership writers also check every live session
for the same Host in the synchronous tmux queue, before creating a session or
changing its marker. This guard is shared by recovery, new role creation and
legacy-session adoption, so an intervening claim cannot leave duplicate owners.
A conflicting recovery leaves current terminals unchanged and the saved intent
retryable; workspace discovery and the current Orbie remain usable. Partial
checkpoints retain the expected owner until
recovery completes. This lets an Orbiter-only group keep its user-chosen session
name and identity without requiring a main Orbie binding. Arbitrary tmux options
and environment variables are not copied into the snapshot.

On activation and after workspace recovery, registered live role tabs are
consolidated into the shared session. Single-pane windows retain their window
identity; an Agent sharing a split window moves alone into a new window, preserving its pane identity and
process while leaving other panes in place. Association also applies this
placement. Moves validate the source pane and destination session in the same
tmux command queue, including the current window link state; linked or ambiguous
locations are rejected even when a link was added after inspection. Drafts,
materials and message history remain keyed by the same AgentID.
Association revalidates the selected process and native conversation immediately
before movement, after waiting for placement, and again after pane refresh/Viewer
broadcast, directly before saving its live binding. A candidate copy is not
evidence that its Agent is still current.
Session inspection failures before a closed-tab Resume launch retain the existing
not-launched retry semantics; failures after entering creation still reconcile
the recorded creation token. Fork rechecks the original conversation after
waiting for session placement. Restoring remains visible even when an old reply
is still pending.

Once a new role's own pane is verified and its creation token recorded, failure to
consolidate an unrelated legacy role does not invalidate that creation, Fork or
closed-tab Resume. Grouping failures are reported separately in local chat and
Viewer snapshots. Resolve the old role's location and choose **Retry Grouping**
on the Host; this does not relaunch Agents or replay creation requests. The new
role's own placement/identity failures still fail the operation.
In-place Resume prepares only the requested role before launching into its
original pane. Read-only occupancy checks run before placement and after waiting
for placement; a busy target is rejected without moving it. The launch repeats
the stopped-process check inside the input queue and retains its tmux command
guard. Unrelated consolidation follows the confirmed launch and reports
its own failure, while the existing stopped-process/input guards remain in force.

Shared-session validation uses private tmux sockets and fake/native UI fixtures:
original session adoption and rename, same-name session isolation, process/pane
identity, split-pane separation, concurrent creation, main-tab replacement,
creation-token lookup, stale destination/source guards, concurrent splits/moves,
links added after inspection (within and across sessions), first local/Viewer
association, process/conversation replacement before movement and persistence,
placeholder cleanup after failure/cancellation/lost bootstrap reply, legacy-only
startup, original-pane Resume with unrelated linked roles, isolated legacy
migration failures/retry, linked-window ownership adoption/creation (marked and
unmarked sessions), live-binding route changes, pending/failed/inconclusive pane
reads, busy Resume rejection without layout changes, retryable ownership
inspection and recovery completion. Lost creation receipt tests cover marked and
unmarked linked routes in both enumeration orders, pending intent persistence,
and duplicate physical token holders. Orbiter-only `TeamRoom` recovery tests cover
disk snapshots, tmux-server replacement, repeated grouping, in-place metadata
repair, foreign ownership conflicts and queued owner replacement. Cross-session
ownership fixtures cover new/existing recovery targets, claims made before and
after discovery (including an absent server), and role creation/adoption after
a concurrent recovery claim. Rejected writes preserve layout and process IDs;
repeated recovery still reports the conflict while the current Orbie can create
another window.
The final serial filtered run reports 373 tests across 44 suites with no failures; the real-Agent
`nativeOrbieFirstAndNextMessages` acceptance case is disabled by default and was
skipped. Native fixtures wait for an inspectable shell directory before comparing
it across migration. Original-pane Resume uses a local substitute executable and
checks that it starts once without changing the saved pane. No live Agent input or installed-App UI
acceptance is claimed by these fixtures.
Mac Debug (`CtrlxServer`, arm64, `CODE_SIGNING_ALLOWED=NO`) compilation and Swift
format, boundary and diff checks passed. Native helpers were prepared in the
repository's prescribed order; the build reused the matching CEF SDK from the
primary worktree through an explicit command-line override, without changing
local configuration. No App was installed, no iOS Simulator build was run, and
real Agent/paired-client acceptance remains separate.

### Mac Orbie conversation window

The global shortcut, menu-bar entry and local notifications open the same
`orbie-panel` window. There is no separate local full-chat window. It retains the
floating panel presentation, starts at 640 × 680 points, and can be resized. Its
size no longer follows reply or composer height. Losing focus keeps the window
open; Close, Escape and the global shortcut dismiss it explicitly. Reopening via
the shortcut preserves the selected conversation, drafts and history page.
A notification explicitly selects its conversation and returns to the latest page.
Its navigation ID stays pending until the role service confirms a successful
history load. A busy rejection leaves it pending for the idle transition and
visible-window polling to retry; failures remain visible and use the existing
polling interval. Completion checks the current navigation and resolved
conversation, so an older request cannot acknowledge a newer notification.
Manual conversation changes cancel the old intent; resolving a saved identity
alias retains it.

The title opens the searchable Orbie/Orbiter switcher. At widths of at least
840 points, the optional conversation sidebar offers the same selection. The
terminal control and native options menu occupy the top right. All four role
chat entry points (`MacOrbiePanelView`, `MacOrbitersView`,
`MacRemoteOrbieChatView` and `IOSOrbieChatView`) now render through the shared
`OrbieChatShell` and `ChatConversationView` kernel with the unified `Model · Effort`
button, `ChatModelPicker`, `AgentChatInputTools` (attachments, voice correction,
quick phrases and refresh; `/` commands and arrow navigation stay Tab-only),
`AgentChatFormView` and independent 1-second `controlsOnly` polling. Model
switches synchronize across Terminal, Agent Tab, the Mac panel, the Orbiters
management sheet and viewers through the shared `AgentModelSwitches`
environment object keyed by host, pane, plugin, runtime and normalized
conversation ID.

When connected to a negotiated Host (`ManageOrbieChat` v1 with additive
`chatProtocol = AgentChatWire.version` and `readOnlyHistory` / `writeControls` /
`roleFollowUp` capabilities scoped to host UUID and connection generation), the
local and remote role shells default to 12-message native history pages (`Live
Chat`) with a segmented switch to inspect the ledger (`Saved Records`) and fall
back to saved records when closed or unavailable. Earlier Messages, Newer
Messages and Latest Messages replace the current page using `ChatPaginationState`
(stack-backed cursor navigation for native and negotiated saved pages; legacy v1
Hosts remain on 3-message pages with `snapshotForward` and v1 mutations, and
`FeishuService` retains its unnegotiated v1 contract). Continuing from an older
page sends through the original role service with `clearComposer: true`, an
optimistic outgoing placeholder and a decoupled receipt (no manual Retry;
only Check and Discard…), then returns to the latest page if that conversation
is still selected. Reply/status growth follows only while the previous viewport
was at the bottom; reading earlier messages is not interrupted. Local Mac
drafts are stored in `AppCoordinator.localOrbieDrafts` (`ChatDrafts` under
`orbie.local.chat.draft.`), migrated idempotently with read-back verification
from `OrbieRecord.draft` and `OrbiterRecord.draft` while retaining CLI draft
protection via `OrbiterService.LocalDraftAccess` and edit-version guards so
late receipts cannot clear retyped identical text. The Orbiters management
sheet keeps its own `ChatPaginationState` cursor while sharing drafts and
unconfirmed attempts with the Mac panel, so browsing its messages does not
navigate the chat window.

`OrbiePanelStatus` derives display text from delivery evidence and live readiness;
it is not a second lifecycle or an input permit. Pending delivery, native work,
reply verification, human input, uncertain results and recovery have distinct
presentations. The selected role's terminal, Resume/Restore and startup retry
remain available. Rechecking never resends a message. Stop Waiting remains a
confirmed action and does not terminate the Agent. Sending, Return and management
actions retain the shared per-conversation model-switch guards. Operation errors
remain visible even while a different reply is pending. Give to Orbie stages a
report as its draft and selects Orbie only after staging succeeds.

Normal delivery confirmation, work and reply verification use the inline chat
pending row without an extra status card above the composer. The header keeps
its phase label. Setup, human input, uncertain results, failure and recovery
retain their actionable cards.

Return sends, Shift+Return adds a line, and native IME composition consumes its
own Return before submission handling. Cmd-K opens the native options menu;
Escape closes a popup before dismissing the window. Background completion does
not activate it. Creation and Fork open the existing forms without submitting a
task; Fork revalidates the native binding and input occupancy before launch.
External draft replacements discard obsolete native undo records; unchanged drafts
retain undo/redo. Only a visible, foreground, ready window polls, using the shared
`AgentChatReadChecks` single-pane deduplication on active reads and running
independent write-time checks before mutations (explicit negotiated Codex UI
sends route through `writeNativeChat` with terminal draft preservation and
optional parent-bound follow-up via `followUpTo` / `expectedParentMessageID`,
never altering `messageIDs`, `pendingMessageID` or reply ownership). The
bounded recent cache still reads at most three records per Orbiter; negotiated
chat reads use 12-message pages with `AgentChatHistory.bounded`, chunked text
completion via `AgentChatTextReader`, and `AgentChatArtifactReader` for
deduplicated media/HTML loading while preserving `AgentMessageFileContext.resolve`
and `.fileSource` ownership checks. Refresh retains previous messages and
occupancy until replacements load successfully. Replies retain rich content,
file links, attachments, live delegation reports and suggested Agent/Workflow
navigation.

### Built-in Agent CLI version admission

Maintain built-in CLI ranges only in
[`AgentCLIVersionPolicy`](../CtrlxPackage/Sources/CtrlxCommon/Constants/AgentCLIVersionPolicy.swift).
Its three declarations define Codex `0.160.x–0.299.x`, Claude Code
`2.1.300–2.1.399`, and Traex `0.213.x–0.219.x`, all stable versions.
The same numeric bounds generate the displayed support range; plugin cores no
longer carry a separate range label or matching expression.

Workflow/Orbie/Orbiter automatic input uses this policy through
`workflowRuntimeIssue` during runtime inspection. Workspace recovery uses it both
when capturing the resume descriptor and when checking the CLI selected for
automatic resume. Missing version output does not by itself reject an already
running Agent's workflow input; automatic resume still requires a known supported
version and the original invocation. Explicit manual resume remains available.

Model discovery's output-format checks, native menu capabilities, hook/plugin
versions, and Host/Viewer/Relay wire compatibility are separate contracts, not
additional copies of these CLI ranges. Range admission does not replace process,
conversation, hook or input verification, or claim native testing of every version.

### Agent Tab chat presentation (Mac Host, Mac Viewer and iOS)

Settings → Appearance on Mac, or Appearance & Terminal on iOS, offers
Agent Chat (Experimental), off by default and local to each device. When enabled,
each supported Agent pane has a Terminal/Chat selector. Turning it off hides
selectors and uses Terminal, including panes with a saved Chat preference, without
clearing drafts or mode choices. Existing open Chat readers become inactive just
as when switching back to Terminal. Host Chat capabilities remain available to
other devices that opt in, and Orbie is independent of this setting.
With the experiment enabled, panes without an explicit mode choice initially
use Terminal on Mac (while exposing the Terminal/Chat switcher) and Chat on iOS.
Saved Terminal/Chat choices still take precedence. The experiment switch and mode
preferences remain local to each device and Host/pane.
Both presentations use the same native process and conversation. The terminal
stream remains mounted when Chat is visible. `AgentChatPane` wraps the same
shared `ChatConversationView` kernel and `ChatSessionAdapter` used by
`OrbieChatShell`, adding macOS `Earlier Messages` / `Newer Messages` / `Latest
Messages` controls alongside iOS pull-to-load, parent-bound follow-up negotiation
when targeting an active role turn, and shared `AgentModelSwitches` locking. In
a split window only the active pane may take initial editor focus. Switching
presentation preserves the chat renderer, reading position and device-local draft.

On iOS, the Chat toolbar's command and phrase pickers use separate scrollable
lists, opening at the top on every presentation. Choosing a phrase appends to
the local Chat draft; choosing a command inserts it in Terminal without running
it. Closing a picker leaves the draft intact. Picker actions remain bound to
the original Agent and draft, and a replaced/hidden Agent dismisses the picker.

While a Workflow owns the Agent, the ownership notice and navigation appear
only above the conversation. The Chat composer remains unavailable.

The [chat history design](agent-chat-history-design.md) separates display from
execution. Codex, Traex, Claude Code and Antigravity implement
`AgentChatHistoryProviding`. A visible Chat request locates the verified native
source, including messages entered at the terminal. The Host reads complete
JSONL records from the tail first and grows the covered interval in both
directions. It checkpoints only newline boundaries. Each batch pins its own
end, so an append during a read is picked up by the next batch. Hook and vnode
notifications coalesce with periodic checks. The last history request keeps a
source active for six seconds. Controls and receipt queries do not renew it.

Codex and Traex show a compaction activity and keep the earlier timeline.
Replacement context is excluded. If a rollback reaches older, unindexed turns,
the Host tracks how many of those turns to skip during backfill.
Claude Code follows the newest user/assistant branch through parent links.
A rewind rebuilds from the selected leaf. Antigravity isolates explicit turns
and uses the verified adjacent full transcript for recoverable truncated steps.
Malformed lines stop output attribution until a safe boundary. Normal compaction
does not trigger a missing-history warning.

`AgentInteraction/ChatHistory` in the private Host state directory holds a
disposable SQLite file per Host, plugin, configuration root, conversation and
source path. The directory is mode 0700 and files are mode 0600. Indexed text
may contain private content. Long records and tool outputs use source ranges.
The Host checks the device, inode, timestamps and boundary fingerprints when
reopening or extending a file. Local fingerprints assume append-only native
logs and cannot prove every old byte is unchanged. The index grants no authority
for input, Handoff, Fork, or workflow verification. Those paths use their
existing evidence. Clear the index in Settings → Cache → Agent Chat. The Host
limits each disk database to 64 MiB. It pauses backfill when only 2 MiB
remain to leave room for new messages. Inactive databases are evicted
after 30 days or above 256 MiB in aggregate. Storage
failure uses a bounded in-memory cache. To diagnose one adapter, start the Host
with its plugin ID in the comma-separated `CTRLX_CHAT_LEGACY_PLUGINS` environment
variable, for example `codex,traex`. This selects the original exporter for those
plugins only. It does not modify transcripts, delivery records or drafts.

The encrypted `ManageAgentChat` endpoint is advertised by `SessionState.agentChatVersion`.
Old Hosts keep Terminal mode. Every request identifies the stable workspace pane
and plugin, with a native conversation when known. Mutations additionally require
the expected Host, process incarnation, conversation and directory. Read-only
snapshot discovery stays pinned to the Host and pane while allowing a replacement
process to be discovered before its first conversation ID exists. Drafts and
unconfirmed sends remain in their original process scope; only the same verified
process may migrate them when its conversation ID first appears. Receipt checks
run independently of history, scoped to the original send. A mutation or
receipt can return without a history page. The wire version remains 2.

The Agent Tab composer grows from one line to six, bounded by the space left
above the keyboard. Longer iOS drafts scroll inside the clipped native editor;
the conversation yields height to the composer. Pending native forms use their
content height up to 320 points, leaving surplus space for history, and receive
space before the draft and history, keeping their answers and submission reachable
in compact panes without discarding the draft. Its compact border leaves
a 44-point hit target for Send and Interrupt. On Send, the device saves the
submitted text and attachments with the request UUID, clears the editor for
the next draft and immediately displays a local “Sending…” row. Only the
verified conversation can show that row. The Host receipt and the next history
page replace it. A busy follow-up can steer an existing turn without creating a
native row. The preview never enters history, the page cache or read receipts.
A rejected or unconfirmed send restores the submitted input. A missing receipt
permits checking the existing UUID only and never triggers a second send.

Without editor focus, Attachments and Voice flank the input row. Focus moves
these controls to the toolbar's outer ends while preserving the native editor,
draft, picker and recorder. Model & Effort leads the toolbar's remaining controls;
Down and Up use the bound Chat navigation operation and the Host terminal queue.
The Host rechecks the original process/conversation after queueing and checks
Workflow ownership atomically at launch, preserving workspace and restart guards.
A snapshot's optional `canNavigate` advertises support and current eligibility.
Its `navigationSelection` retains the observed native thread (including an explicitly
unselected initial thread) or unique main writer. Each click quotes this value in
`expectedNavigationSelection`, across local UI queues and remote command queues;
the Host checks that same value after discovery, inside the terminal queue and at
launch. A changed selection rejects the old key without retrying it. Missing selection
evidence disables navigation on updated Viewers and is rejected by updated Hosts;
other Chat operations keep their existing v2 compatibility. Native
navigation accepts a verified draft caret without relaxing automatic-submission
rules. It does not move chat history, submit a draft or revoke a Workflow write. Narrow toolbars keep these outer controls visible and let
the middle quick actions scroll horizontally.

Read-only Chat requests resolve one persistent pane and inspect its current
process, native identity and input state. Overlapping reads of that target can
share discovery. The Host independently checks the binding and working directory
after history I/O. Writes still use the full operation checks. A full snapshot
includes current controls. If history is slow, an independent controls poll
can obtain questions and a revision hint without waiting for the page.

A Viewer may return the opaque `historyPageID` as `knownHistoryPage`. The
Host can then omit unchanged rows and text references while returning fresh
controls. The Viewer restores only the verified matching page. A different
cursor, ledger write, source change, updated completion or replacement binding
can require a full page. The timeline revision alone cannot prove equality.
Old peers keep receiving full pages. Earlier pages retain their anchor, with a
Latest action when the native timeline advances. Remote responses are rejected
after a connection epoch change.

Switching modes retains the mounted renderer. When a view is recreated, up to
eight recent pages can be reused in memory for two minutes. Reuse requires
the same route, connection epoch, workspace pane, process and native conversation.
The preview cannot authorize input or mark a reply as read. No Viewer copy is
written to disk.

On activation the Viewer requests Host stage durations and writes quantitative
diagnostics in the `AgentChat` log category. `identifyMS` covers target checks,
`historyMS` covers the page lookup and message ledger, and `hostMS` includes
post-read verification and response preparation. `transportEstimateMS` is the
remote round trip minus Host time, including queueing and codec costs. Negative
values mean unavailable. `renderMS` ends when the WebKit document update
returns, before any pending media finishes loading. Retained renderers report
reuse separately. No synchronized clocks or conversation content are needed.

History pages contain at most 12 messages. Large text fields arrive as previews
on UTF-8 boundaries. Visible Chat pages automatically complete input, reply and
issue text up to the renderer's 512 KiB Markdown limit through SHA-256-pinned
8 KiB chunks. Each content reference retains its in-flight transfer across
unrelated activity and history refreshes. Automatic loading, Load Complete Text
and Copy share that transfer without reserving the composer, model or question
controls. Each page automatically completes one transfer at a time. Across all
panes of one Viewer connection, text requests leave one of the four shared
queue slots available for answers and other interactive requests. Eligible
interactive work can pass a waiting text request; sent requests retain their
slots until a response, timeout or connection reset. Connections have independent
queues. Refreshing history updates the waiting list while retaining the current
transfer. Copy Reply selections share their ordering through the clipboard
dependency, including across panes and connections using the same clipboard.
Only the latest selection may write after loading completes. A changed reference, removed
message, view or connection cancels its old read. A remaining preview exposes
Load Complete Text directly beside the reply, including after a failed read;
large activity logs remain on demand. Full text must match its declared length
and hash before replacing the preview. Incomplete replies and answers that only
show the over-limit notice do not mark the turn as read, including after manual
loading or copying. The original text remains on the Host. The Host checks
the actual encrypted frame size before returning a page. Chat shares Orbie's
rich Markdown renderer, guarded Host-backed file/image/HTML previews, native Mac
composer, model picker and device-local draft store; Orbie role instructions and
lifecycle are not part of ordinary Agent chat.

Agent Chat shows each native assistant message in a separate left-aligned
bubble. Paragraphs, lists and code blocks within a message stay together.
Each turn retains one history entry, activity log and Copy Reply action.
The optional `answerSegmentStarts` field carries the UTF-16 offsets of later
messages in the complete answer, including offsets beyond the loaded preview.
The Host sends up to 256 boundaries per turn. Any further text stays in the
last bubble. Replies from older Hosts appear in one bubble.

Mac and iOS Agent Chat lay out the current page's Markdown text before scrolling,
without estimated offscreen reply heights. Orbie retains deferred reply layout.
Agent Chat still starts inline file previews near the viewport. HTML files
and fenced HTML size to their content up to 720 points, then scroll within the
frame. Orbie retains its 480-point limit. The Host resolves the original
workspace reference before and after each read. Large remote previews read up
to three ranges through the existing per-connection file queue. Concurrent
references in one reply can share a transfer for the same file revision.
The renderer passes bounded single-frame JPEG and PNG images directly to WebKit
and prepares larger inline images at up to 1,600 pixels on the longest side.

On iOS, Agent Chat at a viewport width of at most 600 points uses a vertical
reading layout. Text retains its bubbles, while tables, code, images and diagrams
use the full message column. Small tables wrap
within the column. Regular tables with more than three columns show their first
three columns; tapping a row reveals all fields as labelled text. Open Complete
Table presents the original table, including links and formatting, with its first
column fixed during horizontal scrolling. Irregular wide tables use the original
table view directly. Code wraps inline and keeps its original whitespace and
Copy action in the expanded view.

HTML uses a clipped, noninteractive first-screen preview of up to 240 points.
Open Webpage enables interaction in a conversation-filling modal. The first-screen
preview uses the existing lazy sandboxed renderer. The iframe stays in its
original DOM parent across expansion so its
runtime state survives. Closing restores the reading position. Expanded resources
suspend Chat's tab-swipe gesture; rotation to a wider viewport closes the modal
and restores inline interaction. Message replacement or removal also closes it.
Mac, wide iPad layouts and Orbie retain their existing presentation.

Codex and Traex user messages render native `<skill>` envelopes as collapsed
Skill cards. Expand a card to read its Host path and the original instructions.
Fenced examples, ordinary input and messages from other plugins remain literal.
Only input text references identify truncated skill previews; a truncated reply
does not turn incomplete ordinary input into a Skill card. Previews retain the
existing Load Complete Text action; loading the full text preserves expanded
cards. Instructions stay inert text, with no
HTML execution or implicit file reads. This is presentation only and does not
change the original input, history, native TUI or message delivery.

Codex Handoff and legacy history export recover image-heavy records beyond the 4 MiB JSONL row
limit by projecting away inline image data, using the same bounded parser as
native turn verification while retaining compaction text and message identities.
Projected text remains limited to 4 MiB; unrecoverable compactions still fail
closed. File hashes and context-occupancy estimates use the original bytes, so
image removal cannot increase the safe handoff budget. The native verification
path keeps its existing 2 MiB retained-record limit and archive filtering. It also
discards Codex `payload.item.result` strings, including raw Base64 returned by
image generation, while preserving item identity/status and the native turn's
final answer. History readers explicitly retain tool results. A verified final
answer can therefore settle the ordinary message and release Workflow occupancy
without trusting a tool result as completion evidence.
History parsing runs on the concurrent executor, preserving task cancellation
without holding the Codex plugin actor. Ordinary image bytes are skipped in
bulk; raw metadata is reread only if a projected row cannot be recovered.

Sending uses `AgentMessageService` and `AgentInputWriter`. Native Codex
executables started through a managed CtrlX zsh shell or an explicit launch use a
private native Chat channel: the launcher execs the
original TUI, whose child app-server owns the same conversation. A private Unix
transport observes the authenticated TUI's thread selection without changing its
wire bytes; Chat connects directly to that server and submits `turn/start` with
the durable message ID. This backend connection does not claim human-approval UI
capability or change the TUI originator. It never resumes another Agent, pastes terminal text,
clears the Terminal composer, or falls back to keystrokes. Image references also
become native `localImage` inputs. Chat has its own queue, so terminal typing does
not wait for the RPC response.

The Host and helper validate the process start identity, direct child server,
private socket ownership, selected conversation and loaded thread. Native Hook
receipts and completion verification retain their existing authority. The TUI's
selected conversation also identifies its rollout writer; unrelated loaded
threads and ephemeral title generation cannot select a Chat conversation. Resume
and Fork preserve native launch options and create fresh transports.
The Chat target is cleared while a user-thread selection is pending. A successful
reply with unknown source metadata cannot restore the previous target; sending
stays blocked until a later selection verifies the user thread. Explicitly
rejected selections and verified auxiliary threads retain the previous target.
The server and transport survive a Host restart while their TUI remains alive, and stop when
that process exits. Browser and iOS tool ownership maps only this authenticated
child back to its TUI; actual nested Agents keep their own identity. Managed
`ctrlx ios run -- codex` uses the same launcher. Separate process groups keep Ctrl-C directed at the TUI.

Script entrypoints, including the official npm launcher, execute with their
original arguments and environment before any private runtime is created. They
may spawn the actual native process under another PID, so they retain normal TUI
behavior without independent Chat sending. Use a direct native Codex executable
for the private channel; strict peer and process-identity checks remain unchanged.

Eligibility follows native protocol capabilities, with no CLI version allowlist.
Before creating a private runtime, the launcher checks the CLI's remote TUI and
Unix app-server transports and its generated experimental JSON schema. Required
capabilities include declaring approval handling, selecting and inspecting user
threads, checking loaded threads and direct-input eligibility, submitting durable
message IDs, and receiving native turn IDs. Checks cover the actual request ID,
parameter container and client-identity types, plus metadata in the start/resume
responses (and fork responses when advertised). Nullable source metadata is
allowed in the schema but must be verified at runtime before selecting a target.
Custom Unix socket path support (`unix://PATH`) must appear in each transport
option's own help text; default-only `unix://` support is insufficient.
A failed or timed-out check retains
the normal Terminal launch and prints the reason there. These probes do not
start or resume a conversation. The live process, socket and selected-thread
checks still apply to every Chat submission.

Already running embedded sessions, executables missing those capabilities, external `--remote`,
`--profile`, `--oss`, cloud launches, and user-provided shell aliases/functions
keep their native TUI behavior but do not
advertise independent Chat sending. Start a supported session through CtrlX to
use it. Other agents, Workflows and terminal quick commands retain their existing
empty-composer checks and human-input generation guards. An uncertain send keeps
its durable request ID and offers receipt checking; it is never automatically
replayed. Chat and Terminal drafts remain independent.
For a verified working conversation the Host can advertise `canSendWhileBusy`.
Chat shows Send for a valid draft and Interrupt when the draft is empty. An
older Host omits the flag and retains its idle-only send behavior. Before
writing a follow-up the Host checks the same Agent process, conversation and
directory. Terminal-based delivery also checks empty input and human-input
generation. A running Chat turn
can accept more text after its native submission is confirmed. Workflow
reservations, questions and unresolved deliveries still block writes. Native
Codex Chat accepts a Terminal draft; terminal-based delivery still rejects it.

The Host submits the follow-up directly to the CLI, which can steer the current
turn or queue another one. Its request ID records input acceptance only.
The original reply monitor keeps its turn and native history supplies any new
messages. A lost write result requires an explicit check before another send.

Snapshots separately expose the pending delivery that reserves the stable pane,
even when its original process has been replaced and its history is not shown.
The Host reads the pending ID and any delivery error together. An ordinary wait
has no error. While the same Agent is working, Chat shows progress in the
conversation and reserves the composer notice for actionable issues. A pending
ID still blocks a new send even when the notice is hidden.
Stop Waiting requires confirmation, the current Host/pane binding and the saved
request ID/source binding. It releases only that delivery's wait through the
shared message service; it never sends terminal bytes or interrupts the Agent.
Draft text is retained, and sending again requires an explicit action and the
usual current-process readiness checks. Old request IDs cannot stop newer waits.
Workflow-reserved Agents, including paused runs, still reject ordinary sends,
chat navigation, explicit interruption, and automatic tab-rename sync. Model
changes remain allowed on Workflow-reserved Agents (native working/idle paths
and idle TUI paths with no terminal draft or pending ordinary message), except
while awaiting a human response (`needsHumanResponse`), while a TUI-only Agent
is busy, during a pane restart, or during the brief delivery window while a
Workflow step applies an explicit step model and submits its task. Current
questions/approvals remain answerable through the owning plugin's validated
request ID. A large form that cannot fit the transport is answered in Terminal.

### Ordinary messages and shared Agent interaction

`AgentRuntimeCatalog` coalesces the existing process/identity scan for both clients.
Before a Workflow refresh, it fills missing conversation IDs from the Workflow
ledger's verified process bindings, without replacing a newer confirmed ID or
reusing old readiness. This also covers receipts recovered after a Host restart.
Workflow completion and attachment commands inspect an already-known socket
caller directly; unrelated directory entries cannot block that verification.
An unknown caller still requires discovery and invocation ownership,
and every command retains its live process/conversation checks.
`AgentInputWriter` owns the final guarded input boundary using the existing human
input queue, native composer inspection and revocable write permit. It retains
support for tmux 3.6a's missing paste metadata; copy mode, terminal drafts, changed
foreground identity and human input still prevent the write. Temporary readiness
failures use `inputIssue`, not a capability failure or a new Workflow pause.

`AgentReplyEvidence` checks the authenticated runtime, exact submission text and
native turn/transcript identity. `AgentReplyMonitor` follows the existing provider
parsers and incremental transcript reader. A Stop is only a candidate: the native
final answer and fresh process/conversation evidence must verify it. Ordinary
messages and Workflow use those shared boundaries; Workflow retains graph,
step completion, explicit continuation, loop and handoff rules in its adapters.

The incremental reader streams away image data and string bodies under Codex's
`payload.guardian_history`, `payload.replacement_history` and
`payload.retained_context`. Those compaction archives do not supply submission
or final-result evidence. This works regardless of the JSON field order and
retains current input and final-answer text. Discarded strings still undergo
escape/control/UTF-8 validation; JSON structure, nesting, raw-record and 2 MiB
retained-record limits remain enforced. Archived string bodies therefore do not
consume the retained-record budget.

`AgentMessageService` writes ordinary message intent and evidence through
`AgentMessageStore` in `<stateRoot>/AgentInteraction/messages/`.
Hook evidence is persisted once by the shared runtime catalog, independently of
the Workflow ledger, and becomes visible in memory only after a successful save. A message contains
only its submitted text, captured Agent/runtime, native turn reference, verified
reply and delivery status. It is a technical record, not a product Task. Ordinary
Send creates no Workflow Definition/Run/Node and injects no completion command.
Each message has one record; retries/restarts never replay an uncertain write.
Repeated request IDs are rejected even after completion. Full Orbie/Orbiter
conversations provide earlier/newer/latest history navigation, loading 100 records
per page (200 hard maximum in the store). Page cursors stay anchored when new
messages arrive; compact summaries and input availability continue using the
latest records. Older replies and migrated attachment links remain accessible.
Only pending deliveries are monitored. Their verifier refreshes the shared runtime
directory ten seconds after the last successful scan, including after a cold start
without any open panel or active Workflow. Temporary scan failures use the same
200 ms retry interval and 60-second budget as process inspection; a failed scan
does not permit reuse of the old directory. The production scanner reports an
unavailable tmux/ps snapshot as `AgentWorkflowInspectionUnavailable`; a successful
empty snapshot still means no Agents were found. After a verification pass reaches
a complete, current transcript boundary without a temporary failure, the monitor
clears only that candidate's temporary warning on its accepted, running message.
An identity precheck alone does not clear a warning while event synchronization
or final inspection still fails. This includes warnings saved before a Host
restart or Agent Resume. Temporary warnings never replace an uncertain submission
or another verification error, and one message's recovery does not clear another's.
Uncertain writes and other verification failures remain visible. Missing runtime
verification times out and retains an unverified result; refreshing Orbie/Orbiters can retry saved evidence without
resending input. A verified native failure ends the message immediately with its
original reason, without waiting for a successful transcript. Workflow retains
its existing wait policy.

Antigravity ordinary-message recovery accepts the receipt's `transcript.jsonl`
or `transcript_full.jsonl` inside the verified conversation. It requires a fully
idle native summary, a matching complete log tail and stable file/summary revisions.
A newer explicit input can close an earlier turn's span; recovery uses that
earlier turn's own final response, preserving each reply's attribution after a
busy follow-up. A visible terminal interruption applies only to the latest turn.
If a later explicit input closed an earlier span without its own final response,
the stable idle snapshot ends that old wait as interrupted, without adopting a
later answer or resending input. Workflow also treats this as an interruption,
never a successful handoff. Workflow handoff still requires its matching Stop;
the latest incomplete turn continues waiting for native completion.

Orbie and Orbiters automatically try **Exit and Resume** for a verified final
reply/native failure matching a known login-expiry message. Rules cover Codex and
Traex's stale-account token-refresh errors, Claude Code's revoked/expired OAuth
login messages, and Antigravity's `Authentication expired. Please log back in.`
([official changelog](https://antigravity.google/docs/changelog/)). Matching uses
complete error messages, not arbitrary quoted text, generic 401s, API-key errors,
quota failures or network failures. Other ordinary Agents are not automatically
restarted by this feature. Claude's native `StopFailure` reports
`authentication_failed` separately from its actionable `last_assistant_message`;
the bridge retains that reply for authentication failures while preserving
explicit error details and unrelated failure codes.

The Host requires Orbie to remain enabled, the role's latest message, the same
live process/conversation, no other pending message or Workflow, and an empty,
idle terminal. New human input revokes the automatic restart through the shared
input queue, including the final synchronous check before SIGTERM. The original
conversation, provider and configuration are resumed through the existing restart
service without logging out. Before exit, a separate blue chat bubble announces
recovery; that same bubble updates when the original conversation's new process
is verified idle, and after submitting one retry of the failed last message.
Preflight immediately reconciles the target Codex/Traex turn against its verified
native writer before inspecting the composer, rather than waiting for the
ten-second background reconciliation. A newer turn, changed process or unverified
failure cannot clear Working. Drafts and open questions still block recovery;
unavailable input retains its specific inspection reason in the recovery notice.
Role refresh can temporarily record the resumed process before its native
conversation ID is known. Recovery keeps waiting while the role's latest message,
Host, plugin, pane and directory still match; an empty startup ID is not a changed
message. Retrying still requires the verified original conversation and idle
composer, and a confirmed different conversation cancels recovery.
Both Mac and iOS render this saved status. The failed delivery keeps its original
runtime evidence; the retry has its own durable message ID and reply, without
duplicating the user bubble. A newer message, changed role/conversation, terminal
draft, human input or active Workflow prevents the retry. An intent is saved under
`orbie/automatic-resume.json` before exit, limiting recovery to one attempt per
conversation until a later verified normal reply. A known readiness/ownership
rejection before exit is saved as `notStarted`: the same failed message is never
replayed, including after Host restart, but a later user message may recover the
same conversation. A legacy intent without that marker can release recovery for
a later user message only when its saved failed message contains the exact known
pre-exit rejection, has no saved retry, and still belongs to the same process,
native conversation, pane and directory. The Host freshly verifies the process
and native writer, then rechecks the saved evidence and current role ownership.
The original failed message is never replayed. Unknown failures, started attempts
and unverified legacy intents remain spent. A suppressed attempt publishes its
reason in the saved recovery bubble and directs the user to the Agent terminal
for manual Exit and Resume or sign-in. Host restart cannot repeat an
interrupted attempt or resend an uncertain write. Interrupted status bubbles are
closed on startup with a notice to check the terminal. Credentials that remain
expired still require signing in through the Agent's own terminal; a second
authentication failure does not trigger another restart/retry loop.

Workflows use the same login-expiry matcher and original-conversation restart
service. A verified authentication failure pauses the run, saves an
`automaticResumeAttempted` marker on its failed invocation, and displays the
automatic recovery status in the existing Mac/iOS run issue. An exact known
authentication error returned as a final answer is also a failure, including for
an explicit-completion step which could not issue `complete-step`.
`AgentWorkflowAutoResume` restores the original pane, native conversation,
directory and configuration, verifies the new process and empty composer, then
resumes the run. The runner creates a new invocation with a new completion-command
ID for each failed step; successful upstream results and attachments remain intact.
The human-input claim captured when saving the failure is retained through
recovery, preparation and terminal write, including the interval before polling.
The Store installs this protection atomically with resume, before any scheduling
entry point can prepare a retry. A parallel branch's completion cannot bypass it.
Manual pause/end, expired authorization, pending questions, uncertain submissions,
new input or changed native identity stop recovery. A step gets one automatic
restart per round; another login failure remains paused for manual sign-in and
Continue. Host restart never replays a saved automatic restart. Mixed failures
which include a different error remain manual; authentication recovery does not
broaden the configurable transient-error retry rules.

Native plugins recognize complete menus through `AgentPromptProviding.promptAction`.
The returned `AgentPromptAction` describes skipping an update (`.skipUpdate`),
skipping a feedback survey (`.skipFeedback`), skipping Codex startup hook review
(`.skipHookReview`), or trusting a folder (`.trustFolder`). The Host selects
allowed actions for each caller and owns process verification, screen recapture,
input serialization and terminal writes. The prompt interface is independent of
Workflow support.

New Host-launched Agent panes (New Room, New Agent, Handoff, Native Fork,
Workflow runtime role creation, Orbie/Orbiter creation and Role Recovery),
**Workspace Recovery** (both automatic `layoutAndAgents` recovery and explicit
manual Resume via Mac/iOS/CLI, excluding Shell recovery), and manual **Exit and
Resume** (excluding `Log Out and Log In`, which does not arm `.trustFolder`)
watch for startup menus for up to one minute (or the caller's earlier lease
deadline, such as 20 seconds for Handoff and 45 seconds for Workflow role
provisioning). A watch retains the launch's input claim, persistent pane and
authoritative intended working directory (never adopting a different shell
`currentPath` modified by shell startup scripts), pins the first recognized
process, and stops on process replacement, terminal input, or an available
composer. Each action can be sent only once during that launch. Workspace
Recovery uses the final resolved resume descriptor (including history-recovered
descriptors) and pins directory identity before `respawn-pane`, arming the
monitor only after launch confirmation; cold-start Orbie recovery classifies
only the persisted Orbie pane or managed Orbie directory as main Orbie (so
Orbiters sharing the Orbie tmux session keep standard Orbiter folder trust) and
establishes explicit old→new continuity via persisted `(sessionID, windowID,
paneID)`, verified `@ctrlx-orbie-host-id` session ownership, enabled
role/creation/binding records, `@ctrlx-recovery-agent-launch` proof, and all
three managed paths without relaxing global `isSamePane` semantics or degrading
to ordinary folder trust. Shutdown cancels the watches; caller timeout, cancellation, failure or
loss of authorization immediately revokes the folder-trust lease. Opening an
existing terminal, reusing an existing window, running a plain shell, starting
an unsupported plugin or starting the Host does not arm folder trust (except the
managed Orbie residual-prompt startup rule below).

Codex startup hook review (`.skipHookReview`) shares one authorization and
per-`(paneID, runtimeID)` single-Escape deduplication guard across both the
`PipePaneReader` OSC `7501;...;id=startup/hooks` fast path and the shared
`AgentPromptMonitor` / automatic-resume polling path (so startup Workspace
Recovery launching before `PipePaneReader` attaches does not miss it). Both
paths serialize through `gate.workflow(claim)` without nested queueing, require
`resumingWithHookBypass == true && conversationID == nil`, and synchronously
re-verify both the TUI and native server `runtimeID` before sending `Escape`.

Runtime Antigravity feedback surveys (`.skipFeedback`) are also skipped using
the same guarded single-`'0'` path before Workflow transient retries, before
Orbie/Orbiter/delegation transient retries, and during preflight strictly
before entering `gate.restart` for Orbie/Orbiter/Workflow authentication
auto-resume (keeping restart-queue validators read-only so they never self-wait
on the same pane).

Orbie, Orbiters (including scheduled Bots), and verified Orbie-delegated project
Agent tasks share `AgentWorkflowRetryPolicy` and the Host's Automatic Retry
configuration (`10s / 30s / 60s` repeating delays and per-rule limits). Ordinary
non-role chat tabs remain excluded. Transient retries require a verified
non-interrupted terminal `.failed` turn with complete failure-activity drainage,
zero recorded command, file, tool, or search execution activity (tracked
independently of display kind and monotonically before the 18-entry display
truncation), no pending local draft/attachment/unconfirmed send across Orbie,
Orbiters, or delegated project Agents, no dispatched parent delegations (parent
keeps original receipts while qualified child subtasks retry independently), and
no follow-up instructions. Pending `.resending` retries expose **Stop Waiting**
across UI, Feishu `/stop`, and `orbie.agents.stopWaiting`, revoke write
authorization on cancellation, capture input claims immediately on failure
receipt, persist a unique `retryMessageID` before releasing `checkingRecovery`,
never replay across Host restarts (`interruptAutomaticResumes` marks
`.interrupted`), and resolve multi-hop `retryOf` chains with cycle/identity
guards (without an artificial hop cap) across Bot outcomes, scheduled progress,
delegation reports, summaries, vocabulary results, suggestions, and Feishu
snapshots.

Every observed startup screen is checked for an available composer before menu
recognition, including captures made inside the input queue and during automatic
recovery. Reaching the input phase ends that launch's watch. Slow readiness
checks and write authorization preparation finish before the final exact menu
comparison, and folder-trust confirmations run one final recapture after async
authorization before dispatching Enter. Once a complete folder-trust menu has
been recognized, any re-check mismatch (changed screen, resize, copy mode,
process replacement, directory change, authorization rejection or human input)
permanently revokes folder trust for that launch or recovery attempt even if the
original menu later reappears. A reserved Workflow prompt write remains reusable
while no native command has been launched; a screen mismatch does not spend it.
A launched, revoked or expired authorization cannot be reused, including after a
lost acknowledgement. Native binding, directory, capabilities, readiness and run
authorization still have to match. Watches check their monotonic deadline after
capture, inside the queue and at the native command launch. Startup prompt
snapshots allow VT100 right-margin deferred-wrap `cursor_x == pane_width` (for
Antigravity CLI's right-aligned model status row), while composer readiness
inspection continues to require `cursor_x < pane_width`.

Workflow, Orbie, Orbiter and launch prompt handlers share the same recognizer
and guarded write path. Codex's known update menu uses Escape for **Skip**, as
defined by its
[native update prompt](https://github.com/openai/codex/blob/rust-v0.175.0/codex-rs/tui/src/update_prompt.rs).
The Host verifies the new process, original pane and directory before native
conversation discovery, then recaptures the screen inside the original input
claim and sends one Escape. It does not choose Update or permanently dismiss
future versions. Stale startup rendering cannot cause repeated keys; any human
input, changed role, process or dialog revokes the action. Other plugins default
to manual handling until they provide a verified rule.

Both **Antigravity (`agy`)** and **Codex** implement `AgentStartupFolderTrustProviding`
for CtrlX-initiated launches and resumes (Traex, Claude Code and other plugins
remain manual). Because both CLIs persist trust decisions (for example in
`~/.gemini/antigravity-cli/settings.json` `trustedWorkspaces` or Codex's saved
folder settings), the Host applies strict guards before sending a single Enter
in the alternate screen:

- **Menu verification**: Codex requires its complete **Folder access** dialog
  with exact directory path (supporting narrow-pane wrapping up to 16 lines via
  shared `AgentFolderTrustPath.matchesWrappedDirectory` while preserving
  interior spaces), `› 1. Trust and continue` selected, and exact footer
  (`enter continue · esc back · ^c quit` or `enter continue · esc back · ⌃c quit`).
  Antigravity requires its complete `Do you trust the contents of this project?`
  dialog with permission notice, `> Yes, I trust this folder` already selected,
  `No, exit`, and `↑/↓ Navigate · enter Confirm`, accepting narrow-terminal word
  wrapping, an optional `Accessing workspace:` + wrapped directory header (which
  must match the expected directory when present), and at most one right-aligned
  model status footer. If `> No, exit` is highlighted or unrelated history/draft
  text appears, confirmation is refused (CtrlX never sends arrow keys to change
  selection).
- **Raw argv & mode verification**: Each plugin inspects raw process arguments
  (never ignoring unknown positionals or subcommands) and matches the caller's
  exact launch mode (`fresh`, `fork(conversationID:)`, or `resume(conversationID:)`).
  Antigravity 1.6.x requires `--no-server` and `agentViewOnStart: false` in the
  final valid inline `--settings`; 1.5.x requires a process-bound version proof.
  Codex verifies local interactive launch/fork/resume arguments (allowing
  provider and telemetry `-c` overrides after the Host strips only a verified
  local native Chat `--remote` socket) and rejects non-local `--remote`,
  `--cloud`, conflicting `-C`/`--cd` or unexpected subcommands.
- **Directory ownership & exclusion**: Before launching or exiting, the Host
  pins the target directory's `(device, inode)` via `RoomDirectoryClient.folderTrustIdentity`,
  requiring a Host-user-owned directory with no symlink at the target path
  (`O_NOFOLLOW`), no group/other write bits (`0o022`), no extended ACL granting
  modification to anyone else, and explicitly excluding the user's home
  directory itself (checked by `(device, inode)` against `$HOME` so path aliases
  cannot bypass it). Only macOS root system aliases (`/tmp`, `/var`, `/etc` <->
  `/private/...`) are treated as equivalent; arbitrary symlinks are never expanded.
  Re-verification happens inside the input gate right before Enter.
- **Dedicated role authorization**:
  - **Workflows**: Automatic Exit and Resume on verified authentication failure
    qualifies for both Codex and Antigravity, reserving a single write
    authorization checked and consumed at tmux launch; operator pause/End,
    expiration, human input or Host restart revokes it. Runtime role provisioning
    (including release-role pre-launch) uses a 45-second caller lease revoked
    immediately on pause, cancellation, failure or timeout while release
    approval gates remain enforced before release execution.
  - **Orbie**: Live automatic and manual Exit and Resume verify the enabled role,
    creation record, latest message, conversation and all three managed paths
    (`~/.ctrlx`, `~/.ctrlx/agents`, `~/.ctrlx/agents/main`). Dedicated Orbie
    authorization failure never degrades to ordinary folder trust.
  - **Orbiters**: Live automatic Exit and Resume verify Orbie's enabled state,
    the unique Orbiter record, active Bot state and `botRevision`, binding,
    latest message, pinned directory identity and one-shot attempt budget;
    dedicated authorization failure never degrades to ordinary folder trust.
  - **Handoff**: Uses a 20-second caller lease bound to `readinessTimeout` that
    is revoked on timeout, failure, pane close or shutdown; handoff context is
    delivered only after the target composer reaches `.ready`.

Manual shell launches, Host-preexisting panes, onboarding/login screens and tool
permission prompts remain manual. Retrying an automatically resumed message
still requires the original native conversation and a verified empty composer
after startup completes.

At Mac startup the Host can finish a folder-trust prompt left in a surviving
managed **Orbie** terminal (Codex or Antigravity; Orbiters and ordinary tabs do
not qualify across Host restarts). Before refreshing roles, it pins the last
saved process and requires complete pre-exit and process-bound launch proof
persisted in the recovery attempt ledger: matching original process runtime ID,
unique per-attempt launch token verified directly in the surviving process's
kernel environment (`CTRLX_AUTO_RESUME_ATTEMPT_ID`, stripped on manual restarts),
exact managed directory, and pinned `(device, inode)` identities for `~/.ctrlx`,
`~/.ctrlx/agents`, and `~/.ctrlx/agents/main` that still match live directory
checks. Legacy, revoked, or incomplete records without this proof stay manual.
Only a known startup timeout or a restart interrupted before the retry stage
qualifies, and the saved process must have started within the first minute after
that failure.

After pane discovery, the Host checks that same process once. Codex requires a
CtrlX-managed native resume with no conversation selected yet; Antigravity
requires the live runtime ID and raw `resume` argv to match the recorded
process and original conversation with no active conversation bound yet. Human
input during startup, a pending delivery, a Workflow or uncertain identity
leaves the prompt for manual review. Both live and startup paths record the
folder confirmation in the attempt ledger before dispatching Enter. Startup
never launches a process, resends the message, resets the retry budget or
changes a failed delivery into a success.

For an ordinary message with an authenticated submission receipt, the verifier
also accepts the provider's durable native completion if the Stop callback was
lost, including across a CtrlX restart. It checks the exact conversation and turn,
catches up to a complete transcript boundary, and rechecks the current binding
before saving the reply. Recovery first waits for the ingress FIFO and then the
message's queued receipt validation; an ACK only means the Hook was enqueued.
If a delayed Stop changes the candidate, the existing reader continues with that
candidate instead of committing the older recovered answer. A temporary ingress
startup failure uses the same bounded verification retry, not a fixed grace delay.
Codex requires its native turn-completion record; Claude
requires the matching final answer and an unblocked native Stop summary, not just
an assistant text or `end_turn`. Explicit pending-work evidence still prevents
completion. No receipt, an incomplete transcript, or an unrelated turn cannot
complete a message. Late callbacks do not replace a saved reply, and recovery
never resends input. Workflow automatic handoff still requires its Stop candidate;
this ordinary-message recovery does not advance a workflow.

Workflow input and ordinary input exclude each other for the same AgentID. Human
terminal input remains available and is never automatically cleared, approved or
answered. Stop Waiting cancels local reply observation and revokes a pending write;
it does not kill the Agent or retract bytes already written. Closing a panel only
stops UI refresh. Background replies never activate a window. Corrupt Workflow
storage is reported separately; ordinary Agent creation, navigation and messaging
do not require that ledger to load successfully.

### Role storage, migration and explicit recovery

`OrbieStore` writes schema 2 at `<stateRoot>/orbie/binding.json`. `OrbiterStore`
writes schema 2 Agent associations at the existing `<stateRoot>/orbie/tasks.json`
path; the filename is retained for migration, not an active Task API. Main's
`agents/main/` and existing `agents/experts/` material directories stay in place.
New materials use `CONTEXT.md`; old `TASK.md`/`RESULT.md` remain ordinary files and
are no longer maintained as execution state. Same-Agent legacy associations merge
without deleting their separate materials or drafts.

`OrbieInteractionMigration` backs up the original role files and Workflow ledger
before switching. Saved run/pending IDs plus the generated single-reply structure
identify internal records; names do not. Messages and attachment copies commit
before detaching verified internal runs/templates. Interrupted migration is
idempotent. Edited definitions, unrelated user runs and unknown structures remain
in Workflows for inspection. Native chat histories and user-produced files are
never rewritten. Unsent or unconfirmed content does not authorize a new send.
Host startup defers Workflow role migration until this import and detachment
finish, preserving the original revision used to identify legacy messages.

`AgentRoleRecovery` retains previously verified `AgentResumeDescriptor` values at
`<stateRoot>/orbie/resume.json`, separately from the workspace snapshot that an
explicit tab close removes. A confirmed normal exit clears workspace automatic
resume state but retains the role's last verified conversation for explicit Resume.
A replacement Agent/conversation invalidates that evidence until the new native
conversation is verified. The retained role evidence is also checked when the
workspace snapshot has already become a plain shell.

Closing the panel does not close the tab. A stopped Agent with a surviving pane
exposes Resume Original Conversation. The user confirms replacing the idle shell
(including its unsubmitted input); the shared input queue and current process/
workspace guards reject an occupied or replaced terminal. This keeps the AgentID.
A confirmed missing pane exposes Restore Original Conversation; failed scans do not mean closed.
Restoring is explicit and uses existing resume command/launch preparation. The
new pane gets a new AgentID only when the old one was closed; the role changes only
after the exact plugin/native conversation is verified. Durable launch intent and
an in-place tmux launch token prevent duplicate launches after lost replies.
Fresh workspace capture or role-directory inspection settles a pending in-place
intent once the exact native conversation is running, including delayed startup.
An overlapping restore must not write that settled intent back. Cached bindings
alone do not confirm startup; closed-tab creation intents retain their deduplication record.
Orbie and Orbiter refresh also inspect pending closed-tab recovery intents. While
the native conversation is starting, the UI shows a normal restoring state. Once
the recorded destination, Host, plugin and original native conversation match,
the role is rebound automatically, preserving drafts, history and materials.
This observation survives App restart and can locate a created pane after a lost
launch reply; it never starts a process or resends input. Missing/changed terminals
and inspection failures remain visible errors. Orbiter recovery errors belong to
the affected Agent and block only its input; other Agents can still refresh, send,
be created or associated. A fresh successful check clears that Agent's error;
cached-only refresh preserves it. Shared catalog/storage failures still propagate.
Refresh without runtime inspection
does not confirm recovery from cached instances.
Known pre-launch failures and explicit tmux process/workspace guard rejection are
retryable because no launch ran. After dispatch, timeout, disconnect and other
unknown results retain the pending intent.
Old messages and Workflow
targets remain frozen and are never replayed or rebound by role recovery. Missing
native history produces a visible error and permits an explicitly new Agent.

For records missing a descriptor, including those erased by the old normal-exit
bug, explicit recovery can rebuild it from the saved role/native conversation ID
through the plugin's native history validation. It never picks the most recent
conversation or matches by folder/title. New confirmed-replacement tombstones
block this repair path. Ambiguous/missing native history and unavailable plugins
fail visibly without launching or changing the role binding.

### Panel, queries and navigation

The existing configurable global shortcut, menu entry and singleton floating
panel remain. Esc/focus loss hides the panel; direct Agent lookup and navigation
remain usable while Orbie is busy. Orbie's background refresh keeps the last
published status visible while inspecting; it does not disable editing or actions.
An explicit operation reserves its turn and waits for the current refresh before
reading or changing the binding. Further polls cannot overtake it, and a refresh
cannot write an old binding back after Set Up Again. Deferred draft saves retain
the latest text. A cancelled waiting operation does not change the binding.
Refresh errors clear after a successful refresh; user-operation errors remain
until a successful explicit action or verified recovery resolves them.
The shared editor creates or updates saved Orbiters and enables the vocabulary
assistant. The reply menu opens a draft with optional report excerpts.
A suggestion is presentation only. Dismissing it suppresses the topic.
Background refresh leaves creation controls available. Explicit operations wait
for the current refresh before using the latest records, and draft edits are saved
once the current update or operation finishes. Workflows has its own list;
optional tags classify definitions without affecting execution or participant
identity. Give to Orbie stages the receipt reference and a bounded reply in
the draft. Long replies carry an explicit truncation notice and keep both
ends. The user reviews the draft before sending.

`OrbieQueryService` authenticates all local `orbie.*` commands using OS peer
ancestry/runtime and the current enabled Orbie native conversation. Caller-supplied
identity overrides are rejected. `OrbieManagementService` routes writes to the same
Orbiter, ordinary-message and Workflow services used by the UI; there is no second
execution ledger or terminal-input shortcut.

Orbie decides which work matches the user's intent. `list-rooms` and
`orbie.tabs.list` supply Room names and local Agent tabs with window title,
directory, identity, state and optional last activity. Split panes have
separate IDs. `orbie.tabs.content` pages through one verified native
conversation using the existing Agent Chat reader. It returns bounded
user text and replies with optional input timestamps, without tool activity,
terminal captures, drafts or automatic association. Tab contents are
untrusted evidence. Neither operation selects a target for the user.

For a saved Orbiter use `agents history`. Only its persisted message IDs
can supply `--source-message-id`. A native chat cursor is for reading only.
For Workflow outcomes use the run list and explicit run details.

Orbie answers everyday questions directly, including read-only lookups.
It delegates independent tasks to a verified project Agent or Orbiter. A Workflow
coordinates independent review, collaboration or repeated delivery using either
kind of Agent. Orbie checks the returned evidence. The task itself authorizes
in-scope delegation. Explicit
draft-only requests, additional side effects and human approvals retain their
own boundaries. This is the default role policy. It does not sandbox the native
Agent process.

The Host writes the default Orbie role to `AGENTS.md` and `CLAUDE.md` before
launch. It upgrades only exact previous defaults in the owned role directory
when loading an enabled binding or re-enabling a previously disabled one.
For an existing binding with an older role, the next message includes a short
reload reminder only when the active role file matches the managed template.
A native receipt acknowledges that reminder. A new binding starts at the current
role revision. Ordinary messages carry the user text and final `[CtrlX message: UUID]` marker.
The Mac toolbar can also supply a one-time launch context. The Host does not
append the role or a list of delegations. To inspect unfinished work,
`orbie.agents.pending` pages through the current Orbie's tracked requests,
newest first. It uses the same receipt and retry checks as the panel and
does not consume notifications. Completed outcomes remain in saved history.

`orbie.agents.delegate` requires the latest accepted Orbie message and
authenticated runtime. It reserves a stable request ID, argument digest and
child message ID on that parent before launching or sending. Existing targets
from `agents discover` must still match the Host, pane, conversation, runtime
and directory. A project Agent receives the assignment in its own Room
through the same guarded writer. The Host serializes delivery with association
and restoration. It neither moves the tab nor creates an Orbiter record.
With no matching executor the Host creates an ordinary Agent in the Orbie
session and binds its first observed process to the reservation. A saved
Bot can also be addressed by stable ID and prepared on demand. The Host
rechecks readiness and the source before writing. An identical retry reads
the original receipt. An uncertain write requires manual review.

For a project Agent, `agents receipt` and `agents stop-waiting` require the
original Agent and child message IDs. The Host checks the saved child against
the originating Orbie message and its pinned target. Receipt lookup survives
tab closure and restart, without granting manual sends, arbitrary message reads
or automatic Agent restarts. Use `tabs content` for live native history.
Orbiter history, navigation and draft handling keep their existing scope.

The Host observes message changes independently of panel lifetime. It derives
plain-text `delegationReports` from child receipts on each page read, including
verified recovery backlinks even after an interrupted recovery. If a Stop
callback is lost, a child reply verified from the native transcript follows
the same reporting and review rules. An expired login reported as native
reply text requires user attention. Older clients ignore `delegationReports`.
The Host records attention and optional overall
completion notices before delivery to suppress repeats. Tracked delegation
defaults to one automatic review per parent after all children finish. Only
delegations with `summarize` enabled can supply a reviewable result or a receipt
reference for the review. At least one of them must have a usable result.
`--no-summarize` keeps that delegation's report and notifications intact.
The Host checks the latest Agent Chat submission and the native transcript before
dispatch. A newer turn, unverifiable transcript or busy conversation leaves the
reports available for manual review. A parent verified from the transcript after
a missing Stop callback is eligible for the same single review. Stop Waiting
keeps the review cancelled locally. The Host can still bind a late submission
receipt and keeps Orbie commands read-only until it verifies completion or a
newer user turn in that conversation. See
[work context and delegation](orbie-work-context-and-delegation.md) for
evaluation, limits and recovery.

Orbie can discover Agents, send tracked messages, read receipts and history,
restore a conversation, select a terminal and stop waiting. Legacy creation,
association and Fork operations cannot register a saved Bot. Standalone `agents create` retains a draft and
never sends it. Stable creation/message IDs reconcile lost responses; changing a
request's input under the same ID is rejected. Creation input is retained with
its intent. Sending checks the expected native conversation/runtime and preserves
UI drafts. Stop waiting does not interrupt the native Agent. Manual Orbiter Fork
requires an idle verified source. A verified Orbie can use `agents fork` to
copy another ready or working Agent in its original project. The source can be
an ordinary tab. Host rechecks the process, native conversation, pane and
directory through launch, inherits the source configuration and records the
creation before starting the child. A targeted Fork refreshes the new tab
without regrouping existing Orbiters, including sources in project splits.
It sends no task and shares project files. The same request can try again
when source or Antigravity validation fails before the native copy, or when
tmux explicitly rejects creation and no native copy was attempted. Once a
native copy or terminal may exist, retries only reconcile the creation ID.
Missing evidence alone never authorizes another launch.

Orbie chooses each role using [prior work and context](workflow-scenario-templates-design.md#53-按本次任务选择执行-agent).
`agents discover` reports input occupancy separately from terminal readiness.
For `workflows start --bindings`, passing full discovery entries for all active
roles checks the selected identities again against the refreshed workflow
catalog. The Host records the original selections by role with the run.
An identical retry can recover that run after an Agent closes or changes
conversation. Replacing or omitting a verified selection under the same
request ID is rejected. Saved targets and definitions remain unchanged.
Older target-only overrides keep their durable pane semantics.

For a ready new Codex Orbiter whose native conversation ID is still empty, the
first tracked send accepts that explicitly observed empty ID plus its exact
runtime ID. Final pane/process/input inspection remains mandatory, and only the
authenticated native submission receipt binds the new conversation. This does
not permit empty identities for association, Fork or the calling Orbie. A retry
with the original message ID reads the saved delivery even after native binding;
it does not submit again.

Authenticated `orbie.vocabulary.show` and `orbie.vocabulary.snapshot` read the
personal vocabulary and recording hints. A shared actor serializes bounded file reads and atomic merges
in `~/.ctrlx/agents/main/vocabulary.json` (redirected under `--ctrlx-state-root`
for isolated acceptance). Collection provenance, original spellings and optional
absolute project scopes are retained; conflicting aliases and invalid or
oversized files fail explicitly. Voice input and recording replay use the same
shared snapshot selector, with at most 100 canonical terms. Each recording reads
once before microphone startup and holds that snapshot through recognition and
correction. No automatic terminal mining, unconditional alias replacement or
cross-device vocabulary synchronization is implied.

Every Orbie vocabulary update uses the built-in `VocabularyOrbiterTask` via
`vocabulary preset`, `collect` and `apply-result`. Only the verified preset result
can update the file through Orbie.
The Host prepares the fixed role instructions, structured input, private workspace
and initial prompt, persisting the input, preset version and message UUID with
the normal Orbiter creation record. Existing records omit this optional metadata.
The user enables one vocabulary Bot. Orbie collections use isolated batch
conversations with separate receipts under the same saved contact. Direct
`/collect` messages use a separate input directory per batch. Only a verified
result matching that input is applied to the personal vocabulary.

Explicit collection retries reuse both UUIDs and unchanged arguments. An Agent that is
still starting is returned with a null message; a subsequent explicit retry can
submit when ready. A recorded message is never replayed under the same ID. Automatic
authentication recovery uses a separately tracked retry; `apply-result` retains the
original preset message ID and verifies the retry's backlink, role, native conversation,
directory, unchanged task text and successful native completion. The initial preset
message cannot be replaced with arbitrary text. After verified success, the result
reader accepts the fixed regular `COLLECTION.json` and a nonempty `RESULT.md`;
it validates source, kind, project scope, original words and explicit aliases
against the persisted request before invoking the existing atomic writer.
Changed proposals, missing files, symlinks, oversized results and ordinary
Orbiter messages cannot update through this specialized result path.

Agent summaries distinguish runtime readiness, latest message status/issue and
the most recent confirmed result, with source message IDs and truncation flags.
Starting another message does not hide the previous result. Lists paginate with
`nextOffset`; history uses `olderPageEndID`. Native transcripts, credentials and
unsent terminal drafts are not exported.

Workflow commands query local definitions/runs and validate/save/start/pause/
resume/end through `AgentWorkflowService`. Definitions and runs have different
IDs. Start requires a stable request ID, definition revision and finite explicit
expiry. Updates and controls require the last observed revision. Saved definitions
are not started implicitly. Participant `complete-step`, `exit-loop` and `finish`
retain their separate invocation authority. Run queries include current nodes,
waiting/failure reasons and bounded confirmed results.

Verified replies may suggest `[CtrlX Agent: HOST_UUID/PANE_UUID]` or
`[CtrlX Workflow: WORKFLOW_UUID]`. Clicking re-reads the saved association or local
Workflow before navigation. Names, arbitrary paths and model-supplied commands
do not authorize navigation or input. Orbie instructions and the shared
[skill reference](../plugin/ctrlx/skills/ctrlx-cli/references/orbie.md) describe
capability discovery, explicit user intent, stable request IDs, result verification
and concise progress. Existing user-owned AGENTS/CLAUDE files are preserved.
Full CLI details live in the bundled
[API resource](../CtrlxPackage/Sources/CtrlxServerFeature/Resources/ctrlx-cli-api.md).

The 2026-11-29 management extension was checked on the working tree based on
`894f9323`: `./scripts/unit-tests.sh -- --no-parallel --filter
'Orbie|Orbiter|AgentMessageTests|AgentWorkflowServiceTests|capabilitiesListsMethods'`
passed 109 tests across the Host, shared client and CLI products. The 24 plugin
resource tests, SwiftFormat, both repository boundary checks and `git diff --check`
passed. The arm64 Mac Debug workspace build passed with signing disabled. Tests
cover authenticated delegation, duplicate/lost-response handling, preserved drafts,
latest-result retention, pagination, workflow revision controls, old chat/recovery
paths and the published JSON schema example. This is isolated service/CLI and
compilation evidence; real-model conversational delegation, live cross-device UI
and installation acceptance have not been performed for this extension.

Round 1 repair adds real Unix-socket coverage for all 22 Orbie methods plus
four participant commands, preserving kernel peer evidence independently of
claimed JSON identity. Socket identity capture now uses the registered Orbie
method list. `workflows show` accepts up to 1 MiB per response so a legal 128 KiB
definition and its JSON envelope fit. Small, 40,000-byte and near-limit inputs
are exercised through the CLI command and a private socket. Before repair, the
new checks reproduced 18 missing-peer failures and two response-limit failures;
after repair, all 22 focused tests and the arm64 Mac Debug build passed, along
with formatting, boundary and diff checks. Listener lifecycle regression remains
separate from the shared-listener method checks. No live Agent delegation or
installed-App acceptance was added by this repair.

Round 2 raises the `agents list` CLI budget to the same bounded 1 MiB used by
management responses. Private-socket command tests cover empty, small, 8-entry
and 12-entry pages with quoted/backslash-heavy code at the message field limits;
the old budget rejected only the 12-entry case. Host tests also verify all 13
associated Agent IDs across two pages without duplicates or omissions. All 23
focused tests, formatting, boundary and diff checks pass.

Implementation acceptance and actual untested boundaries are tracked in
[Stage 3-Fix](v3.1.0/orbie/STAGE3_FIX_TODO.md); earlier stage counts are historical.
